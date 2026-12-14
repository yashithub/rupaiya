"""Unit tests for Rupaiya payment processing, PII masking, and auto-refund logic."""

from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app import create_app, mask_upi_id  # noqa: E402


@pytest.fixture()
def client(tmp_path: Path):
    """Provide an isolated Flask test client backed by a temporary log file."""
    log_file = tmp_path / "rupaiya.log"
    flask_app = create_app(
        log_path=str(log_file),
        start_worker=False,
        refund_delay_seconds=0.0,
    )
    flask_app.config["TESTING"] = True
    flask_app.config["LOG_FILE"] = log_file
    with flask_app.test_client() as test_client:
        yield test_client, flask_app, log_file


def test_mask_upi_id_sanitizes_local_part() -> None:
    assert mask_upi_id("yash.pradeep@okicici") == "ya**********@okicici"
    assert mask_upi_id("rohan@okaxis") == "ro***@okaxis"
    assert mask_upi_id("ab@sbi") == "a*@sbi"


def test_health_endpoint(client) -> None:
    test_client, _, _ = client
    resp = test_client.get("/health")
    assert resp.status_code == 200
    body = resp.get_json()
    assert body["status"] == "healthy"
    assert body["service"] == "rupaiya"


def test_successful_payment_and_pii_log_masking(client) -> None:
    test_client, _, log_file = client
    raw_upi = "yash.pradeep@okicici"
    resp = test_client.post(
        "/pay",
        json={"upi_id": raw_upi, "bank": "ICICI", "amount": 499.50},
    )
    assert resp.status_code == 200
    data = resp.get_json()
    assert data["status"] == "SUCCESS"
    assert data["upi_id"] == "ya**********@okicici"

    log_text = log_file.read_text(encoding="utf-8")
    assert raw_upi not in log_text
    entry = json.loads(log_text.strip().splitlines()[-1])
    assert entry["event"] == "PAYMENT_SUCCESS"
    assert entry["upi_id"] == "ya**********@okicici"
    assert entry["status"] == 200


def test_bank_webhook_lag_returns_504(client, monkeypatch: pytest.MonkeyPatch) -> None:
    test_client, _, log_file = client
    slept: list[float] = []
    monkeypatch.setattr("app.time.sleep", lambda s: slept.append(s))

    resp = test_client.post(
        "/pay",
        json={
            "upi_id": "rohan@okaxis",
            "bank": "HDFC",
            "amount": 1200,
            "simulate_bank_lag": True,
        },
    )
    assert resp.status_code == 504
    assert 3.2 in slept
    data = resp.get_json()
    assert data["status"] == "FAILED_504"

    entry = json.loads(log_file.read_text(encoding="utf-8").strip().splitlines()[-1])
    assert entry["event"] == "BANK_WEBHOOK_TIMEOUT"
    assert entry["status"] == 504


def test_stuck_debit_and_auto_refund_reconciliation(client) -> None:
    test_client, flask_app, log_file = client
    resp = test_client.post(
        "/pay",
        json={
            "upi_id": "ananya@okhdfcbank",
            "bank": "SBI",
            "amount": 350,
            "simulate_stuck_debit": True,
        },
    )
    assert resp.status_code == 202
    data = resp.get_json()
    assert data["status"] == "FAILED_PENDING_REFUND"
    assert data["bank_debited"] is True
    assert data["merchant_received"] is False

    # Pausing worker prevents automatic reversal.
    test_client.post("/api/chaos", json={"pause_refund_worker": True})
    reconcile = flask_app.extensions["rupaiya_reconcile"]
    assert reconcile(force_immediate=False) == 0

    # Resuming worker reverses the stuck debit and logs AUTO_REFUND_SUCCESS.
    test_client.post("/api/chaos", json={"pause_refund_worker": False})
    assert reconcile(force_immediate=False) == 1

    txn_resp = test_client.get("/api/transactions")
    txns = txn_resp.get_json()["transactions"]
    assert txns[0]["status"] == "REFUNDED"

    events = [json.loads(line)["event"] for line in log_file.read_text(encoding="utf-8").splitlines()]
    assert "DEBIT_MISMATCH" in events
    assert "AUTO_REFUND_SUCCESS" in events


def test_dashboard_and_observability_apis(client) -> None:
    test_client, _, _ = client
    dash_resp = test_client.get("/dashboard")
    assert dash_resp.status_code == 200
    assert b"Rupaiya Live SRE Observability Dashboard" in dash_resp.data

    test_client.post("/pay", json={"upi_id": "sre.demo@okaxis", "bank": "AXIS", "amount": 150})
    metrics_resp = test_client.get("/api/metrics")
    assert metrics_resp.status_code == 200
    metrics_data = metrics_resp.get_json()
    assert metrics_data["metrics"]["total"] == 1
    assert metrics_data["metrics"]["success"] == 1
    assert metrics_data["alarms"]["composite"] is False

    logs_resp = test_client.get("/api/logs")
    assert logs_resp.status_code == 200
    logs_data = logs_resp.get_json()
    assert len(logs_data["logs"]) >= 1
    assert logs_data["logs"][0]["upi_id"] == "sr******@okaxis"


def test_stuck_debit_sends_sns_failure_and_refund_confirmation_emails(tmp_path: Path) -> None:
    sent_notifications: list[tuple[str, str]] = []
    flask_app = create_app(
        log_path=str(tmp_path / "sns.log"),
        start_worker=False,
        refund_delay_seconds=0.0,
        sns_publisher=lambda subject, body: sent_notifications.append((subject, body)),
    )
    flask_app.config["TESTING"] = True
    with flask_app.test_client() as test_client:
        resp = test_client.post(
            "/pay",
            json={
                "upi_id": "vaishnavi.test@okaxis",
                "bank": "HDFC",
                "amount": 500,
                "simulate_stuck_debit": True,
            },
        )
        assert resp.status_code == 202
        assert len(sent_notifications) == 1
        fail_subject, fail_body = sent_notifications[0]
        assert "Auto-Refund Initiated" in fail_subject
        assert "va************@okaxis" in fail_body
        assert "vaishnavi.test@okaxis" not in fail_body

        reconcile = flask_app.extensions["rupaiya_reconcile"]
        assert reconcile(force_immediate=False) == 1
        assert len(sent_notifications) == 2
        ok_subject, ok_body = sent_notifications[1]
        assert "Auto-Refund Confirmed" in ok_subject
        assert "va************@okaxis" in ok_body
        assert "REFUNDED" in ok_body


