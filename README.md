# Rupaiya — UPI & Micro-Payment Gateway Observability & Auto-Reconciliation Platform

**Rupaiya** is a production-grade fintech DevOps platform built with **Python Flask**, **Terraform**, **AWS CloudWatch**, **SNS**, **IAM**, and **GitHub Actions**.

## 1. Problem Statement & Value Proposition

In UPI micro-payment systems, silent failures are far more damaging than server crashes:
- **Bank Webhook Slowdowns (`HTTP 504`)** stall checkout without spiking EC2 CPU, leaving traditional CPU-only alarms blind.
- **Stuck Debits (`bank_debited: true`, `merchant_received: false`)** deduct money from a user's bank account while merchant confirmation fails, creating angry customers and support tickets before ops teams even notice.

**Rupaiya** solves this end-to-end:
1. Emits **PII-masked structured JSON logs** (`mask_upi_id`) to `/var/log/rupaiya/app.log`.
2. Ships host metrics (`cpu_usage_active`, `mem_used_percent`, `disk_used_percent`) and application logs via the **Amazon CloudWatch Agent**.
3. Detects `HTTP 5xx`, slow latency (`> 2000 ms`), and unreconciled debits (`Metric Math: StuckDebitsCount - AutoRefundsCount > 0`) using **CloudWatch Metric Filters** and a **Composite Alarm** within 60 seconds.
4. Automatically reverses stuck debits via a background **Auto-Refund Reconciliation Worker** (`AUTO_REFUND_SUCCESS`).
5. Supports zero-SSH operations and instant `< 15s` rollback via **AWS SSM** and **GitHub Actions**.

---

## 2. Architecture Diagram

```text
+-----------------------------------------------------------------------------------+
|                                  AWS VPC (10.0.0.0/16)                            |
|                        Public Subnet (10.0.1.0/24) + IGW                          |
|                                                                                   |
|  Users / curl / simulate_failure.sh                                               |
|         |  HTTP :80 / :5000 (No SSH Port 22)                                      |
|         v                                                                         |
|  +-----------------------------------------------------------------------------+  |
|  | EC2 (Amazon Linux 2023, t3.micro) + IAM Instance Profile (CWAgent + SSM)    |  |
|  |                                                                             |  |
|  |  [systemd: rupaiya.service (Restart=always)]                                |  |
|  |     |-- Gunicorn + Flask (app/app.py)                                       |  |
|  |     |-- PII Masking Middleware: mask_upi_id()                               |  |
|  |     |-- Background Auto-Refund Thread (5s cycle)                            |  |
|  |     v                                                                       |  |
|  |  /var/log/rupaiya/app.log  --->  [Amazon CloudWatch Agent]                  |  |
|  +----------------------------------------+------------------------------------+  |
|                                           |                                       |
+-------------------------------------------|---------------------------------------+
                                            v (TLS + KMS Encrypted)
                     +----------------------------------------------+
                     | CloudWatch Log Group: /rupaiya/prod/app-logs |
                     +----------------------+-----------------------+
                                            |
           +--------------------------------+--------------------------------+
           |                                |                                |
           v                                v                                v
  Metric Filter: 5xx             Metric Filter: Latency           Metric Filters: Debits
  (Http5xxCount >= 5)            (SlowTxnCount >= 5)              (Stuck - Refunded > 0)
           |                                |                                |
           +--------------------------------+--------------------------------+
                                            |
                                            v
                    +-----------------------------------------------+
                    | Composite Alarm: Rupaiya-Composite-Critical   |
                    +-----------------------+-----------------------+
                                            | ALARM / OK
                                            v
                    +-----------------------------------------------+
                    | AWS SNS Topic (KMS Encrypted) -> Email Alert  |
                    +-----------------------------------------------+

  CI/CD: GitHub Push -> Pytest -> AWS SSM send-command -> /opt/rupaiya (+ _prev backup)
```

---

## 3. Repository Structure

```text
Rupaiya/
├── app/
│   ├── app.py                        # Flask backend + PII masking + background auto-refund worker
│   ├── templates/
│   │   └── index.html                # Responsive UPI checkout UI + Live Demo Chaos Controls
│   ├── tests/
│   │   └── test_app.py               # Pytest unit tests for payment, PII masking, and refund logic
│   └── requirements.txt              # Flask, gunicorn, pytest
├── config/
│   └── amazon-cloudwatch-agent.json  # CloudWatch Agent config (CPU, mem, disk + /var/log/rupaiya/app.log)
├── terraform/
│   ├── main.tf                       # VPC, Subnet, IGW, SG, IAM, EC2, KMS, SNS, CloudWatch
│   ├── variables.tf                  # Region, instance_type, alert_email, environment
│   └── outputs.tf                    # EC2 Public IP, App URL, Dashboard URL, SNS Topic ARN
├── scripts/
│   ├── user_data.sh                  # EC2 bootstrap: Python, systemd, stress-ng, CloudWatch Agent
│   └── simulate_failure.sh           # Load & chaos script (lag, refund, stress)
├── .github/
│   └── workflows/
│       └── deploy.yml                # GitHub Actions CI/CD: test -> SSM deploy -> manual rollback
├── RUNBOOK.md                        # SRE Incident Response Runbook
└── README.md                         # Project documentation
```

---

## 4. AWS Well-Architected Framework Alignment

| Pillar | Implementation in Rupaiya |
| :--- | :--- |
| **Operational Excellence** | Structured JSON logging, CloudWatch Logs Insights dashboard widget, automated Metric Filters, SRE `RUNBOOK.md`, and zero-downtime SSM deployments/rollbacks. |
| **Security** | Zero SSH port 22 exposure (AWS SSM Session Manager only), IMDSv2 enforced (`http_tokens = "required"`), least-privilege IAM role, KMS encryption with rotation for CloudWatch Logs & SNS, and automatic PII masking (`mask_upi_id`). |
| **Reliability** | `systemd` `Restart=always` (`RestartSec=2`) self-heals crashed processes, background daemon worker reconciles stuck debits automatically, and `/opt/rupaiya_prev` enables `< 15s` rollback. |
| **Cost Optimization** | Runs on Free Tier-eligible `t3.micro`, 14-day CloudWatch log retention, 60-second metric granularity only for critical KPIs, and full `terraform destroy` cleanup. |

---

## 5. Monthly AWS Cost Estimate

Estimated monthly cost using **AWS Pricing Calculator** assumptions (`ap-south-1` / `us-east-1`, 1× `t3.micro` running 730 hrs/month, ~1 GB logs/month, 4 custom metrics, 4 alarms, 1 KMS key):

| AWS Service | Usage Assumption | Estimated Monthly Cost (USD) |
| :--- | :--- | :--- |
| **EC2 (`t3.micro`)** | 730 hrs on-demand (Free Tier eligible for 12 mos) | \$0.00 (Free Tier) / ~\$7.59 |
| **CloudWatch Custom Metrics & Alarms** | 4 custom metrics + 3 metric alarms + 1 composite alarm | ~\$1.90 |
| **CloudWatch Logs (Ingest + Storage)** | ~1 GB/month ingested, 14-day retention | ~\$0.55 |
| **AWS KMS** | 1 customer-managed key + API requests | ~\$1.00 |
| **AWS SNS & SSM** | Email notifications (<1,000/mo) + SSM Session Manager | \$0.00 |
| **Total Estimated Cost** | **Free Tier / Standard On-Demand** | **~\$3.45 (Free Tier) – \$11.04 / month** |

---

## 6. Deployment & Live Demo Walkthrough

### Prerequisites
- Terraform `>= 1.5.0`
- AWS CLI v2 configured (`aws configure`)
- Python 3.10+ (for local unit testing)

### Step 1: Run Local Unit Tests
```bash
pip install -r app/requirements.txt
pytest app/tests/test_app.py -v
```

### Step 2: Provision Infrastructure with Terraform
```bash
cd terraform
terraform init
terraform plan -var="alert_email=you@example.com"
terraform apply -var="alert_email=you@example.com" -auto-approve
```
Confirm the SNS subscription email sent to `alert_email` so alarm emails are delivered.

### Step 3: Live Demo Scenarios
1. **Open Checkout UI:** Visit `app_url` from Terraform outputs and submit a normal UPI payment. Verify masked UPI ID in `/var/log/rupaiya/app.log` and the UI table.
2. **Simulate Bank Webhook Lag (HTTP 504):**
   - Enable `Simulate Bank Webhook Lag` in the Chaos Control Panel or run:
     ```bash
     ./scripts/simulate_failure.sh lag http://<EC2_PUBLIC_IP>
     ```
   - Watch `Rupaiya-Alarm-High-5xx` and `Rupaiya-Alarm-High-Latency` fire `Rupaiya-Composite-Critical-Outage` within 60 seconds while EC2 CPU stays near baseline.
3. **Simulate Stuck Debit & Auto-Refund:**
   - Run `./scripts/simulate_failure.sh refund http://<EC2_PUBLIC_IP>` to see `DEBIT_MISMATCH` (`FAILED_PENDING_REFUND`) automatically reconcile to `AUTO_REFUND_SUCCESS` (`REFUNDED`) in ~5–8 seconds.
   - Toggle **Pause Auto-Refund Worker** in the UI and submit a stuck debit to trigger `Rupaiya-Alarm-Unreconciled-Debits` (`Metric Math: m1 - m2 > 0`).
4. **Simulate CPU/Memory Stress:**
   - Inside SSM session: `./scripts/simulate_failure.sh stress http://127.0.0.1`
5. **Test Self-Healing & Rollback:**
   - Kill Gunicorn via SSM (`sudo pkill -9 gunicorn`) and verify `systemd` restarts it in 2 seconds and logs `WORKER_RECOVERED`.
   - Trigger GitHub Actions `workflow_dispatch` with `action: rollback` to restore `/opt/rupaiya_prev` in `< 15s`.

### Step 4: Teardown / Cleanup
```bash
cd terraform
terraform destroy -var="alert_email=you@example.com" -auto-approve
```
