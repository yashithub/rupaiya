"""Rupaiya UPI & Micro-Payment Gateway with PII masking and auto-reconciliation."""

from __future__ import annotations

import json
import logging
import os
import threading
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from flask import Flask, jsonify, render_template, request

DEFAULT_LOG_PATH = "/var/log/rupaiya/app.log"
FALLBACK_LOG_PATH = os.path.join(os.path.dirname(__file__), "logs", "app.log")
SUPPORTED_BANKS = ("SBI", "HDFC", "ICICI", "AXIS")


def mask_upi_id(upi_id: str) -> str:
    """Mask sensitive local-part characters of a UPI ID before logging or display."""
    if not upi_id or not isinstance(upi_id, str):
        return "***"
    cleaned = upi_id.strip()
    if "@" not in cleaned:
        visible = cleaned[:2]
        return f"{visible}{'*' * max(len(cleaned) - len(visible), 1)}"

    local_part, domain = cleaned.split("@", 1)
    if len(local_part) <= 2:
        masked_local = f"{local_part[0]}{'*' * max(len(local_part) - 1, 1)}" if local_part else "*"
    else:
        masked_local = f"{local_part[:2]}{'*' * (len(local_part) - 2)}"
    return f"{masked_local}@{domain}"


def resolve_log_path(preferred_path: str | None = None) -> str:
    """Return a writable log file path, falling back to ./logs/app.log locally."""
    candidates = [preferred_path or os.environ.get("RUPAIYA_LOG_PATH", DEFAULT_LOG_PATH), FALLBACK_LOG_PATH]
    for candidate in candidates:
        parent = Path(candidate).parent
        try:
            parent.mkdir(parents=True, exist_ok=True)
            with open(candidate, "a", encoding="utf-8"):
                pass
            return str(candidate)
        except OSError:
            continue
    return FALLBACK_LOG_PATH


class JsonLogWriter:
    """Thread-safe single-line structured JSON log writer with automatic PII masking."""

    def __init__(self, log_path: str) -> None:
        self.log_path = log_path
        self._lock = threading.Lock()

    def write(self, payload: dict[str, Any]) -> dict[str, Any]:
        """Sanitize PII fields and append one JSON line to the log file."""
        sanitized = dict(payload)
        if "upi_id" in sanitized:
            sanitized["upi_id"] = mask_upi_id(str(sanitized["upi_id"]))
        sanitized.setdefault("timestamp", datetime.now(timezone.utc).isoformat())
        sanitized.setdefault("service", "rupaiya-gateway")

        line = json.dumps(sanitized, separators=(",", ":"), default=str)
        with self._lock:
            Path(self.log_path).parent.mkdir(parents=True, exist_ok=True)
            with open(self.log_path, "a", encoding="utf-8") as fh:
                fh.write(line + "\n")
        return sanitized


def _parse_bool(value: Any, default: bool = False) -> bool:
    """Parse boolean values from JSON payloads, form values, or query strings."""
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    return str(value).strip().lower() in {"1", "true", "yes", "on"}


def _default_sns_publisher(subject: str, message: str) -> bool:
    """Publish an operational notification to AWS SNS when RUPAIYA_SNS_TOPIC_ARN is configured."""
    topic_arn = os.environ.get("RUPAIYA_SNS_TOPIC_ARN", "").strip()
    if not topic_arn:
        return False
    try:
        import boto3  # type: ignore[import-untyped]

        region = os.environ.get("AWS_DEFAULT_REGION", "ap-south-1")
        client = boto3.client("sns", region_name=region)
        client.publish(TopicArn=topic_arn, Subject=subject[:100], Message=message)
        return True
    except Exception:
        return False


def create_app(
    log_path: str | None = None,
    start_worker: bool = True,
    refund_delay_seconds: float = 5.0,
    worker_interval_seconds: float = 5.0,
    sns_publisher: Any | None = None,
) -> Flask:
    """Application factory for the Rupaiya Flask service."""
    app = Flask(__name__, template_folder="templates")
    resolved_log_path = resolve_log_path(log_path)
    json_logger = JsonLogWriter(resolved_log_path)

    # Suppress noisy Werkzeug banner in structured log environments while keeping errors visible.
    logging.getLogger("werkzeug").setLevel(logging.WARNING)

    state_lock = threading.Lock()
    transactions: list[dict[str, Any]] = []
    chaos_config: dict[str, bool] = {
        "simulate_bank_lag": False,
        "simulate_stuck_debit": False,
        "pause_refund_worker": False,
    }

    app.extensions["rupaiya_state"] = {
        "lock": state_lock,
        "transactions": transactions,
        "chaos": chaos_config,
        "logger": json_logger,
        "refund_delay_seconds": refund_delay_seconds,
        "worker_running": False,
    }

    def _notify_ops(subject: str, message: str) -> None:
        if sns_publisher is not None:
            sns_publisher(subject, message)
            return

        def _send() -> None:
            sent = _default_sns_publisher(subject, message)
            if os.environ.get("RUPAIYA_SNS_TOPIC_ARN"):
                json_logger.write(
                    {
                        "event": "SNS_NOTIFY_SENT" if sent else "SNS_NOTIFY_FAILED",
                        "status": 200 if sent else 500,
                        "subject": subject,
                    }
                )

        threading.Thread(target=_send, daemon=True, name="rupaiya-sns-notify").start()

    def reconcile_once(force_immediate: bool = False) -> int:
        """Scan transactions for unreconciled debits and issue automatic refunds."""
        with state_lock:
            if chaos_config["pause_refund_worker"] and not force_immediate:
                return 0
            now_mono = time.monotonic()
            candidates = [
                txn
                for txn in transactions
                if txn["bank_debited"]
                and not txn["merchant_received"]
                and txn["txn_status"] == "FAILED_PENDING_REFUND"
                and (force_immediate or (now_mono - txn["created_mono"]) >= refund_delay_seconds)
            ]

        refunded_count = 0
        for txn in candidates:
            refund_latency_ms = round((time.monotonic() - txn["created_mono"]) * 1000, 2)
            with state_lock:
                if txn["txn_status"] != "FAILED_PENDING_REFUND":
                    continue
                txn["txn_status"] = "REFUNDED"
                txn["refunded_at"] = datetime.now(timezone.utc).isoformat()
                txn["refund_latency_ms"] = refund_latency_ms

            json_logger.write(
                {
                    "event": "AUTO_REFUND_SUCCESS",
                    "txn_id": txn["txn_id"],
                    "upi_id": txn["masked_upi_id"],
                    "bank": txn["bank"],
                    "amount": txn["amount"],
                    "status": 200,
                    "txn_status": "REFUNDED",
                    "bank_debited": True,
                    "merchant_received": False,
                    "refund_latency_ms": refund_latency_ms,
                    "latency_ms": refund_latency_ms,
                }
            )
            _notify_ops(
                f"[Rupaiya] Auto-Refund Confirmed: {txn['txn_id']}",
                (
                    f"Auto-refund completed successfully.\n"
                    f"Transaction ID: {txn['txn_id']}\n"
                    f"Masked UPI ID: {txn['masked_upi_id']}\n"
                    f"Bank: {txn['bank']}\n"
                    f"Amount Refunded: INR {txn['amount']:.2f}\n"
                    f"Status: REFUNDED\n"
                    f"Refund Latency: {refund_latency_ms} ms\n"
                    f"Timestamp: {txn['refunded_at']}\n"
                ),
            )
            refunded_count += 1
        return refunded_count

    app.extensions["rupaiya_reconcile"] = reconcile_once

    def _refund_worker_loop() -> None:
        json_logger.write(
            {
                "event": "WORKER_RECOVERED",
                "status": 200,
                "pid": os.getpid(),
                "message": "Auto-refund reconciliation worker active",
            }
        )
        while True:
            try:
                reconcile_once()
            except Exception as exc:  # pragma: no cover - defensive guard
                json_logger.write(
                    {
                        "event": "WORKER_ERROR",
                        "status": 500,
                        "error": str(exc),
                    }
                )
            time.sleep(worker_interval_seconds)

    if start_worker:
        worker = threading.Thread(target=_refund_worker_loop, daemon=True, name="rupaiya-refund-worker")
        worker.start()
        app.extensions["rupaiya_state"]["worker_running"] = True

    @app.get("/")
    def index() -> str:
        return render_template("index.html", banks=SUPPORTED_BANKS)

    @app.get("/dashboard")
    def dashboard() -> str:
        return render_template("dashboard.html")

    @app.get("/health")
    def health() -> tuple[Any, int]:
        with state_lock:
            paused = chaos_config["pause_refund_worker"]
        worker_active = app.extensions["rupaiya_state"]["worker_running"] and not paused
        return (
            jsonify(
                {
                    "status": "healthy",
                    "service": "rupaiya",
                    "refund_worker_active": worker_active,
                    "refund_worker_paused": paused,
                }
            ),
            200,
        )

    @app.get("/api/transactions")
    def list_transactions() -> tuple[Any, int]:
        with state_lock:
            recent = [
                {
                    "txn_id": t["txn_id"],
                    "upi_id": t["masked_upi_id"],
                    "bank": t["bank"],
                    "amount": t["amount"],
                    "status": t["txn_status"],
                    "latency_ms": t["latency_ms"],
                    "refund_latency_ms": t.get("refund_latency_ms"),
                    "bank_debited": t["bank_debited"],
                    "merchant_received": t["merchant_received"],
                    "created_at": t["created_at"],
                }
                for t in reversed(transactions[-50:])
            ]
            chaos_snapshot = dict(chaos_config)

        return jsonify({"transactions": recent, "chaos": chaos_snapshot}), 200

    @app.route("/api/chaos", methods=["GET", "POST"])
    def manage_chaos() -> tuple[Any, int]:
        if request.method == "POST":
            data = request.get_json(silent=True) or request.form.to_dict() or {}
            with state_lock:
                for key in ("simulate_bank_lag", "simulate_stuck_debit", "pause_refund_worker"):
                    if key in data:
                        chaos_config[key] = _parse_bool(data[key])
                snapshot = dict(chaos_config)
            json_logger.write({"event": "CHAOS_CONFIG_UPDATED", "status": 200, **snapshot})
            return jsonify({"chaos": snapshot}), 200

        with state_lock:
            snapshot = dict(chaos_config)
        return jsonify({"chaos": snapshot}), 200

    @app.get("/api/metrics")
    def get_metrics() -> tuple[Any, int]:
        with state_lock:
            total = len(transactions)
            success = sum(1 for t in transactions if t["txn_status"] == "SUCCESS")
            http_5xx = sum(1 for t in transactions if t["txn_status"] == "FAILED_504")
            slow_txns = sum(1 for t in transactions if t["latency_ms"] > 2000)
            stuck_debits = sum(1 for t in transactions if t["bank_debited"] and not t["merchant_received"])
            auto_refunded = sum(1 for t in transactions if t["txn_status"] == "REFUNDED")
            unreconciled_gap = max(stuck_debits - auto_refunded, 0)
            avg_latency_ms = round(sum(t["latency_ms"] for t in transactions) / total, 1) if total else 0.0
            chaos_snapshot = dict(chaos_config)
            worker_active = app.extensions["rupaiya_state"]["worker_running"] and not chaos_snapshot["pause_refund_worker"]

        alarms = {
            "high_5xx": http_5xx >= 5,
            "high_latency": slow_txns >= 5,
            "unreconciled_debits": unreconciled_gap > 0,
        }
        alarms["composite"] = any(alarms.values())

        return (
            jsonify(
                {
                    "metrics": {
                        "total": total,
                        "success": success,
                        "http_5xx": http_5xx,
                        "slow_txns": slow_txns,
                        "stuck_debits": stuck_debits,
                        "auto_refunded": auto_refunded,
                        "unreconciled_gap": unreconciled_gap,
                        "avg_latency_ms": avg_latency_ms,
                    },
                    "alarms": alarms,
                    "chaos": chaos_snapshot,
                    "refund_worker_active": worker_active,
                    "log_path": resolved_log_path,
                }
            ),
            200,
        )

    @app.get("/api/logs")
    def get_logs() -> tuple[Any, int]:
        entries: list[dict[str, Any]] = []
        log_file = Path(resolved_log_path)
        if log_file.exists():
            with json_logger._lock:
                lines = log_file.read_text(encoding="utf-8").splitlines()[-25:]
            for line in reversed(lines):
                try:
                    entries.append(json.loads(line))
                except json.JSONDecodeError:
                    continue
        return jsonify({"logs": entries, "log_path": resolved_log_path}), 200

    @app.route("/pay", methods=["GET", "POST"])
    def process_payment() -> tuple[Any, int]:
        start_time = time.perf_counter()
        if request.method == "POST":
            payload = request.get_json(silent=True) or request.form.to_dict() or {}
        else:
            payload = request.args.to_dict()

        upi_id = str(payload.get("upi_id", "demo.user@okaxis")).strip()
        bank = str(payload.get("bank", "SBI")).strip().upper()
        raw_amount = payload.get("amount", 199.0)

        try:
            amount = round(float(raw_amount), 2)
        except (TypeError, ValueError):
            return jsonify({"error": "Invalid payment amount"}), 400

        if not upi_id or amount <= 0:
            return jsonify({"error": "upi_id and positive amount are required"}), 400

        if bank not in SUPPORTED_BANKS:
            bank = "SBI"

        with state_lock:
            bank_lag = (
                _parse_bool(payload.get("simulate_bank_lag"))
                if "simulate_bank_lag" in payload
                else chaos_config["simulate_bank_lag"]
            )
            stuck_debit = (
                _parse_bool(payload.get("simulate_stuck_debit"))
                if "simulate_stuck_debit" in payload
                else chaos_config["simulate_stuck_debit"]
            )

        txn_id = f"TXN-{uuid.uuid4().hex[:10].upper()}"
        masked_upi = mask_upi_id(upi_id)
        created_at = datetime.now(timezone.utc).isoformat()

        if bank_lag:
            time.sleep(3.2)
            latency_ms = round((time.perf_counter() - start_time) * 1000, 2)
            record = {
                "txn_id": txn_id,
                "masked_upi_id": masked_upi,
                "bank": bank,
                "amount": amount,
                "txn_status": "FAILED_504",
                "latency_ms": latency_ms,
                "bank_debited": False,
                "merchant_received": False,
                "created_at": created_at,
                "created_mono": time.monotonic(),
            }
            with state_lock:
                transactions.append(record)

            json_logger.write(
                {
                    "event": "BANK_WEBHOOK_TIMEOUT",
                    "txn_id": txn_id,
                    "upi_id": upi_id,
                    "bank": bank,
                    "amount": amount,
                    "status": 504,
                    "txn_status": "FAILED_504",
                    "bank_debited": False,
                    "merchant_received": False,
                    "latency_ms": latency_ms,
                }
            )
            return (
                jsonify(
                    {
                        "txn_id": txn_id,
                        "upi_id": masked_upi,
                        "bank": bank,
                        "amount": amount,
                        "status": "FAILED_504",
                        "http_status": 504,
                        "latency_ms": latency_ms,
                        "message": "Upstream bank webhook timed out (HTTP 504)",
                    }
                ),
                504,
            )

        if stuck_debit:
            time.sleep(0.05)
            latency_ms = round((time.perf_counter() - start_time) * 1000, 2)
            record = {
                "txn_id": txn_id,
                "masked_upi_id": masked_upi,
                "bank": bank,
                "amount": amount,
                "txn_status": "FAILED_PENDING_REFUND",
                "latency_ms": latency_ms,
                "bank_debited": True,
                "merchant_received": False,
                "created_at": created_at,
                "created_mono": time.monotonic(),
            }
            with state_lock:
                transactions.append(record)

            json_logger.write(
                {
                    "event": "DEBIT_MISMATCH",
                    "txn_id": txn_id,
                    "upi_id": upi_id,
                    "bank": bank,
                    "amount": amount,
                    "status": 202,
                    "txn_status": "FAILED_PENDING_REFUND",
                    "bank_debited": True,
                    "merchant_received": False,
                    "latency_ms": latency_ms,
                }
            )
            _notify_ops(
                f"[Rupaiya] Payment Failed - Auto-Refund Initiated: {txn_id}",
                (
                    f"A stuck debit payment was detected and auto-refund has been initiated.\n"
                    f"Transaction ID: {txn_id}\n"
                    f"Masked UPI ID: {masked_upi}\n"
                    f"Bank: {bank}\n"
                    f"Amount: INR {amount:.2f}\n"
                    f"Status: FAILED_PENDING_REFUND (bank_debited=True, merchant_received=False)\n"
                    f"Timestamp: {created_at}\n"
                ),
            )
            return (
                jsonify(
                    {
                        "txn_id": txn_id,
                        "upi_id": masked_upi,
                        "bank": bank,
                        "amount": amount,
                        "status": "FAILED_PENDING_REFUND",
                        "bank_debited": True,
                        "merchant_received": False,
                        "latency_ms": latency_ms,
                        "message": "Bank debited user, merchant confirmation failed; queued for auto-refund",
                    }
                ),
                202,
            )

        time.sleep(0.04)
        latency_ms = round((time.perf_counter() - start_time) * 1000, 2)
        record = {
            "txn_id": txn_id,
            "masked_upi_id": masked_upi,
            "bank": bank,
            "amount": amount,
            "txn_status": "SUCCESS",
            "latency_ms": latency_ms,
            "bank_debited": True,
            "merchant_received": True,
            "created_at": created_at,
            "created_mono": time.monotonic(),
        }
        with state_lock:
            transactions.append(record)

        json_logger.write(
            {
                "event": "PAYMENT_SUCCESS",
                "txn_id": txn_id,
                "upi_id": upi_id,
                "bank": bank,
                "amount": amount,
                "status": 200,
                "txn_status": "SUCCESS",
                "bank_debited": True,
                "merchant_received": True,
                "latency_ms": latency_ms,
            }
        )
        return (
            jsonify(
                {
                    "txn_id": txn_id,
                    "upi_id": masked_upi,
                    "bank": bank,
                    "amount": amount,
                    "status": "SUCCESS",
                    "latency_ms": latency_ms,
                    "message": "Payment settled successfully",
                }
            ),
            200,
        )

    return app


app = create_app()

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "5000")), debug=False)
