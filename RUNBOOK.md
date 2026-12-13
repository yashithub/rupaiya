# Rupaiya SRE Incident Response Runbook

This runbook provides diagnosis, mitigation, and verification procedures for production incidents detected by **Rupaiya** CloudWatch Alarms and SNS notifications.

---

## Playbook 1: High 5xx / Bank Webhook Lag

### Alert Trigger
- **Child Alarms:** `Rupaiya-Alarm-High-5xx` (`Http5xxCount >= 5` in 60s) and/or `Rupaiya-Alarm-High-Latency` (`SlowTxnCount >= 5` in 60s).
- **Composite Alarm:** `Rupaiya-Composite-Critical-Outage` transitions to `ALARM` and notifies SNS.

### CloudWatch Logs Insights Diagnosis Query
Run against Log Group `/rupaiya/prod/app-logs`:

```sql
fields @timestamp, txn_id, bank, amount, status, latency_ms, event
| filter status >= 500 or latency_ms > 2000
| stats count() as failed_txns, avg(latency_ms) as avg_latency_ms by bank, status
| sort failed_txns desc
```

### Exact CLI / Rollback Mitigation Steps
1. Open an SSH-free session via AWS SSM Session Manager:
   ```bash
   aws ssm start-session --target <EC2_INSTANCE_ID> --region ap-south-1
   ```
2. Verify whether the demo chaos toggle or a bad release is causing webhook delays:
   ```bash
   curl -s http://127.0.0.1/api/chaos
   ```
3. If `simulate_bank_lag` is enabled for testing, disable it:
   ```bash
   curl -s -X POST http://127.0.0.1/api/chaos \
     -H "Content-Type: application/json" \
     -d '{"simulate_bank_lag": false}'
   ```
4. If caused by a faulty application deployment, trigger an instant rollback via GitHub Actions (`workflow_dispatch` with `action=rollback`) or directly via AWS SSM:
   ```bash
   aws ssm send-command \
     --instance-ids <EC2_INSTANCE_ID> \
     --document-name "AWS-RunShellScript" \
     --parameters 'commands=["rm -rf /opt/rupaiya_failed && mv /opt/rupaiya /opt/rupaiya_failed && mv /opt/rupaiya_prev /opt/rupaiya && systemctl restart rupaiya.service"]'
   ```

### Verification
- Confirm `/health` returns `200`:
  ```bash
  curl -sf http://127.0.0.1/health
  ```
- Confirm `Rupaiya-Alarm-High-5xx`, `Rupaiya-Alarm-High-Latency`, and `Rupaiya-Composite-Critical-Outage` return to `OK` within 60 seconds:
  ```bash
  aws cloudwatch describe-alarms \
    --alarm-names Rupaiya-Alarm-High-5xx Rupaiya-Alarm-High-Latency Rupaiya-Composite-Critical-Outage \
    --query "CompositeAlarms[*].StateValue"
  ```

---

## Playbook 2: Unreconciled Stuck Debits

### Alert Trigger
- **Child Alarm:** `Rupaiya-Alarm-Unreconciled-Debits` using Metric Math `FILL(m1, 0) - FILL(m2, 0) > 0` (`StuckDebitsCount - AutoRefundsCount > 0` over 60s).
- **Composite Alarm:** `Rupaiya-Composite-Critical-Outage` notifies SNS.

### CloudWatch Logs Insights Diagnosis Query
Run against Log Group `/rupaiya/prod/app-logs`:

```sql
fields @timestamp, event, txn_id, upi_id, bank, amount, txn_status, refund_latency_ms
| filter event in ["DEBIT_MISMATCH", "AUTO_REFUND_SUCCESS", "CHAOS_CONFIG_UPDATED", "WORKER_ERROR"]
| sort @timestamp desc
| limit 25
```

### Exact CLI / Recovery Mitigation Steps
1. Check whether the background reconciliation worker is active or paused:
   ```bash
   aws ssm send-command \
     --instance-ids <EC2_INSTANCE_ID> \
     --document-name "AWS-RunShellScript" \
     --parameters 'commands=["curl -s http://127.0.0.1/health"]'
   ```
2. Resume the auto-refund worker if `refund_worker_paused` is `true`:
   ```bash
   aws ssm send-command \
     --instance-ids <EC2_INSTANCE_ID> \
     --document-name "AWS-RunShellScript" \
     --parameters 'commands=["curl -s -X POST http://127.0.0.1/api/chaos -H \"Content-Type: application/json\" -d '\''{\"pause_refund_worker\":false,\"simulate_stuck_debit\":false}'\''"]'
   ```
3. If the Gunicorn worker or background thread crashed, restart `rupaiya.service` (systemd also restarts automatically within 2s on process exit):
   ```bash
   aws ssm send-command \
     --instance-ids <EC2_INSTANCE_ID> \
     --document-name "AWS-RunShellScript" \
     --parameters 'commands=["systemctl restart rupaiya.service && sleep 2 && systemctl is-active rupaiya.service"]'
   ```

### Verification
- Tail `/var/log/rupaiya/app.log` via SSM and confirm `AUTO_REFUND_SUCCESS` events appear within 5–8 seconds:
  ```bash
  tail -n 20 /var/log/rupaiya/app.log
  ```
- Confirm `Rupaiya-Alarm-Unreconciled-Debits` and `Rupaiya-Composite-Critical-Outage` transition back to `OK`.

---

## Playbook 3: High CPU / Memory Exhaustion

### Alert Trigger
- **Dashboard Indicators:** `AWS/EC2` `CPUUtilization` or `CWAgent` `mem_used_percent` spikes above 80% on `Rupaiya-Observability-Dashboard` (e.g., during traffic floods or `stress-ng` runs).

### CloudWatch Logs Insights Diagnosis Query
Correlate high resource load with slow or failing payment requests in `/rupaiya/prod/app-logs`:

```sql
fields @timestamp, txn_id, bank, status, latency_ms, event
| stats count() as requests, max(latency_ms) as p100_latency_ms, avg(latency_ms) as avg_latency_ms by bin(1m)
| sort @timestamp desc
```

### Exact CLI / Recovery Mitigation Steps
1. Inspect top CPU/memory consumers and active `stress-ng` processes via AWS SSM:
   ```bash
   aws ssm start-session --target <EC2_INSTANCE_ID> --region ap-south-1
   ps aux --sort=-%mem | head -n 15
   ```
2. Terminate runaway stress/load processes if present and verify systemd service health:
   ```bash
   sudo pkill -f stress-ng || true
   sudo systemctl status rupaiya.service amazon-cloudwatch-agent.service
   ```
3. If legitimate traffic exceeds `t3.micro` capacity, scale up `instance_type` (e.g., to `t3.small`) via Terraform:
   ```bash
   cd terraform
   terraform apply -var="instance_type=t3.small" -auto-approve
   ```

### Verification
- Check host utilization and `rupaiya.service` health:
  ```bash
  free -m && uptime && curl -sf http://127.0.0.1/health
  ```
- Confirm `CPUUtilization` and `mem_used_percent` normalize on `Rupaiya-Observability-Dashboard`.
