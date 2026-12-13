#!/usr/bin/env bash
set -euo pipefail

# Rupaiya failure & load simulation script for live observability demos.
# Usage:
#   ./scripts/simulate_failure.sh lag    [TARGET_URL]
#   ./scripts/simulate_failure.sh refund [TARGET_URL]
#   ./scripts/simulate_failure.sh stress [TARGET_URL]

MODE="${1:-}"
TARGET_URL="${2:-${RUPAIYA_URL:-http://127.0.0.1}}"
TARGET_URL="${TARGET_URL%/}"

usage() {
  echo "Usage: $0 {lag|refund|stress} [TARGET_URL]"
  exit 1
}

if [ -z "${MODE}" ]; then
  usage
fi

case "${MODE}" in
  lag)
    echo "[Rupaiya] Sending 15 concurrent/rapid bank webhook lag requests (HTTP 504) to ${TARGET_URL}/pay ..."
    for i in $(seq 1 15); do
      curl -s -o /dev/null -w "Request #${i} -> HTTP %{http_code} (%{time_total}s)\n" \
        -X POST "${TARGET_URL}/pay" \
        -H "Content-Type: application/json" \
        -d "{\"upi_id\":\"demo.user${i}@okaxis\",\"bank\":\"HDFC\",\"amount\":450,\"simulate_bank_lag\":true}" &
    done
    wait
    echo "[Rupaiya] Lag simulation finished. Check Http5xxCount & SlowTxnCount in CloudWatch."
    ;;

  refund)
    echo "[Rupaiya] Triggering 5 stuck debit transactions (DEBIT_MISMATCH -> AUTO_REFUND_SUCCESS)..."
    for i in $(seq 1 5); do
      curl -s -w "\nRequest #${i} -> HTTP %{http_code}\n" \
        -X POST "${TARGET_URL}/pay" \
        -H "Content-Type: application/json" \
        -d "{\"upi_id\":\"refund.user${i}@okicici\",\"bank\":\"SBI\",\"amount\":299,\"simulate_stuck_debit\":true}"
    done
    echo "[Rupaiya] Wait ~6-8 seconds for the background worker to emit AUTO_REFUND_SUCCESS."
    ;;

  stress)
    echo "[Rupaiya] Launching CPU/Memory stress alongside live /pay traffic..."
    if ! command -v stress-ng >/dev/null 2>&1; then
      echo "Error: stress-ng is not installed on this host." >&2
      exit 1
    fi

    stress-ng --cpu 2 --vm 1 --vm-bytes 70% --timeout 90s &
    STRESS_PID=$!

    for i in $(seq 1 30); do
      curl -s -o /dev/null -w "Traffic #${i} -> HTTP %{http_code} (%{time_total}s)\n" \
        -X POST "${TARGET_URL}/pay" \
        -H "Content-Type: application/json" \
        -d "{\"upi_id\":\"load.user${i}@okaxis\",\"bank\":\"AXIS\",\"amount\":199}" || true
      sleep 2
    done

    wait "${STRESS_PID}" || true
    echo "[Rupaiya] Stress test finished."
    ;;

  *)
    usage
    ;;
esac
