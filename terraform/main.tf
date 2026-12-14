terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "Rupaiya"
      Environment = var.environment
      ManagedBy   = "Terraform"
    }
  }
}

data "aws_caller_identity" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# ------------------------------------------------------------------------------
# Networking (VPC, Public Subnet, IGW, Route Table, Security Group)
# ------------------------------------------------------------------------------

resource "aws_vpc" "rupaiya" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "rupaiya-vpc-${var.environment}"
  }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.rupaiya.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = true

  tags = {
    Name = "rupaiya-public-subnet-${var.environment}"
  }
}

resource "aws_internet_gateway" "rupaiya" {
  vpc_id = aws_vpc.rupaiya.id

  tags = {
    Name = "rupaiya-igw-${var.environment}"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.rupaiya.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.rupaiya.id
  }

  tags = {
    Name = "rupaiya-public-rt-${var.environment}"
  }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_security_group" "rupaiya_ec2" {
  name        = "rupaiya-ec2-sg-${var.environment}"
  description = "Allow HTTP traffic to Rupaiya gateway; SSH port 22 intentionally closed (use AWS SSM)."
  vpc_id      = aws_vpc.rupaiya.id

  ingress {
    description = "Public HTTP access"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "Direct Flask/Gunicorn port 5000 access"
    from_port   = 5000
    to_port     = 5000
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "Outbound HTTPS/DNS for AWS SSM, CloudWatch, and package updates"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "rupaiya-ec2-sg-${var.environment}"
  }
}

# ------------------------------------------------------------------------------
# Encryption (KMS Key for CloudWatch Logs & SNS)
# ------------------------------------------------------------------------------

resource "aws_kms_key" "rupaiya" {
  description             = "KMS key for encrypting Rupaiya CloudWatch logs and SNS alerts"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableRootPermissions"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "AllowCloudWatchLogs"
        Effect    = "Allow"
        Principal = { Service = "logs.${var.aws_region}.amazonaws.com" }
        Action = [
          "kms:Encrypt*",
          "kms:Decrypt*",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:Describe*"
        ]
        Resource = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/rupaiya/${var.environment}/app-logs"
          }
        }
      },
      {
        Sid       = "AllowCloudWatchAlarmsToUseSNSKey"
        Effect    = "Allow"
        Principal = { Service = "cloudwatch.amazonaws.com" }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey*"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name = "rupaiya-kms-${var.environment}"
  }
}

resource "aws_kms_alias" "rupaiya" {
  name          = "alias/rupaiya-${var.environment}"
  target_key_id = aws_kms_key.rupaiya.key_id
}

# ------------------------------------------------------------------------------
# IAM Role & Instance Profile (Least Privilege: CloudWatch Agent + SSM)
# ------------------------------------------------------------------------------

resource "aws_iam_role" "ec2_role" {
  name = "rupaiya-ec2-role-${var.environment}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "cw_agent" {
  role       = aws_iam_role.ec2_role.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.ec2_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "ec2_sns_publish" {
  name = "rupaiya-ec2-sns-publish-${var.environment}"
  role = aws_iam_role.ec2_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = aws_sns_topic.alerts.arn
      },
      {
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey*"
        ]
        Resource = aws_kms_key.rupaiya.arn
      }
    ]
  })
}

resource "aws_iam_instance_profile" "ec2_profile" {
  name = "rupaiya-ec2-profile-${var.environment}"
  role = aws_iam_role.ec2_role.name
}

# ------------------------------------------------------------------------------
# CloudWatch Log Group
# ------------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "rupaiya" {
  name              = "/rupaiya/${var.environment}/app-logs"
  retention_in_days = 14
  kms_key_id        = aws_kms_key.rupaiya.arn
}

# ------------------------------------------------------------------------------
# EC2 Compute Instance
# ------------------------------------------------------------------------------

resource "aws_instance" "rupaiya" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.public.id
  vpc_security_group_ids      = [aws_security_group.rupaiya_ec2.id]
  iam_instance_profile        = aws_iam_instance_profile.ec2_profile.name
  associate_public_ip_address = true
  user_data_replace_on_change = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  user_data_base64 = base64gzip(<<-EOF
#!/usr/bin/env bash
set -euo pipefail

mkdir -p /opt/rupaiya/templates /opt/aws/amazon-cloudwatch-agent/etc

cat <<'RUPAIYA_APP_EOF' > /opt/rupaiya/app.py
${file("${path.module}/../app/app.py")}
RUPAIYA_APP_EOF

cat <<'RUPAIYA_HTML_EOF' > /opt/rupaiya/templates/index.html
${file("${path.module}/../app/templates/index.html")}
RUPAIYA_HTML_EOF

cat <<'RUPAIYA_DASH_EOF' > /opt/rupaiya/templates/dashboard.html
${file("${path.module}/../app/templates/dashboard.html")}
RUPAIYA_DASH_EOF

cat <<'RUPAIYA_REQ_EOF' > /opt/rupaiya/requirements.txt
${file("${path.module}/../app/requirements.txt")}
RUPAIYA_REQ_EOF

cat <<'RUPAIYA_CW_EOF' > /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json
${file("${path.module}/../config/amazon-cloudwatch-agent.json")}
RUPAIYA_CW_EOF

cat <<RUPAIYA_ENV_EOF > /etc/rupaiya.env
RUPAIYA_SNS_TOPIC_ARN=${aws_sns_topic.alerts.arn}
AWS_DEFAULT_REGION=${var.aws_region}
RUPAIYA_ENV_EOF

${file("${path.module}/../scripts/user_data.sh")}
EOF
  )

  depends_on = [
    aws_cloudwatch_log_group.rupaiya,
    aws_iam_role_policy_attachment.cw_agent,
    aws_iam_role_policy_attachment.ssm_core,
    aws_iam_role_policy.ec2_sns_publish,
  ]

  tags = {
    Name = "rupaiya-gateway-${var.environment}"
  }
}

# ------------------------------------------------------------------------------
# CloudWatch Metric Filters
# ------------------------------------------------------------------------------

resource "aws_cloudwatch_log_metric_filter" "http_5xx" {
  name           = "Rupaiya-5xx-Errors"
  pattern        = "{ $.status >= 500 }"
  log_group_name = aws_cloudwatch_log_group.rupaiya.name

  metric_transformation {
    name          = "Http5xxCount"
    namespace     = "Rupaiya/App"
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_log_metric_filter" "high_latency" {
  name           = "Rupaiya-High-Latency"
  pattern        = "{ $.latency_ms > 2000 }"
  log_group_name = aws_cloudwatch_log_group.rupaiya.name

  metric_transformation {
    name          = "SlowTxnCount"
    namespace     = "Rupaiya/App"
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_log_metric_filter" "stuck_debits" {
  name           = "Rupaiya-Stuck-Debits"
  pattern        = "{ $.event = \"DEBIT_MISMATCH\" }"
  log_group_name = aws_cloudwatch_log_group.rupaiya.name

  metric_transformation {
    name          = "StuckDebitsCount"
    namespace     = "Rupaiya/Reconciliation"
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_log_metric_filter" "auto_refunds" {
  name           = "Rupaiya-Auto-Refunds"
  pattern        = "{ $.event = \"AUTO_REFUND_SUCCESS\" }"
  log_group_name = aws_cloudwatch_log_group.rupaiya.name

  metric_transformation {
    name          = "AutoRefundsCount"
    namespace     = "Rupaiya/Reconciliation"
    value         = "1"
    default_value = "0"
  }
}

# ------------------------------------------------------------------------------
# SNS Topic & Email Alerting
# ------------------------------------------------------------------------------

resource "aws_sns_topic" "alerts" {
  name              = "rupaiya-alerts-${var.environment}"
  kms_master_key_id = aws_kms_key.rupaiya.id
}

resource "aws_sns_topic_policy" "alerts" {
  arn = aws_sns_topic.alerts.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowCloudWatchAlarmsPublish"
        Effect    = "Allow"
        Principal = { Service = "cloudwatch.amazonaws.com" }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.alerts.arn
      }
    ]
  })
}

resource "aws_sns_topic_subscription" "email" {
  for_each  = toset(compact(concat(var.alert_email != "" ? [var.alert_email] : [], var.alert_emails)))
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = each.value
}

# ------------------------------------------------------------------------------
# CloudWatch Alarms & Composite Alarm
# ------------------------------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "high_5xx" {
  alarm_name          = "Rupaiya-Alarm-High-5xx"
  alarm_description   = "Triggers when HTTP 5xx errors reach >= 5 in 60 seconds."
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "Http5xxCount"
  namespace           = "Rupaiya/App"
  period              = 60
  statistic           = "Sum"
  threshold           = 5
  treat_missing_data  = "notBreaching"
}

resource "aws_cloudwatch_metric_alarm" "high_latency" {
  alarm_name          = "Rupaiya-Alarm-High-Latency"
  alarm_description   = "Triggers when slow transactions (>2000ms) reach >= 5 in 60 seconds."
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "SlowTxnCount"
  namespace           = "Rupaiya/App"
  period              = 60
  statistic           = "Sum"
  threshold           = 5
  treat_missing_data  = "notBreaching"
}

resource "aws_cloudwatch_metric_alarm" "unreconciled_debits" {
  alarm_name          = "Rupaiya-Alarm-Unreconciled-Debits"
  alarm_description   = "Triggers via Metric Math if stuck debits exceed auto-refunds (m1 - m2 > 0)."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  threshold           = 0
  treat_missing_data  = "notBreaching"

  metric_query {
    id          = "e1"
    expression  = "FILL(m1, 0) - FILL(m2, 0)"
    label       = "UnreconciledDebits"
    return_data = true
  }

  metric_query {
    id = "m1"
    metric {
      metric_name = "StuckDebitsCount"
      namespace   = "Rupaiya/Reconciliation"
      period      = 60
      stat        = "Sum"
    }
  }

  metric_query {
    id = "m2"
    metric {
      metric_name = "AutoRefundsCount"
      namespace   = "Rupaiya/Reconciliation"
      period      = 60
      stat        = "Sum"
    }
  }
}

resource "aws_cloudwatch_composite_alarm" "critical_outage" {
  alarm_name        = "Rupaiya-Composite-Critical-Outage"
  alarm_description = "Unified outage alarm combining 5xx errors, webhook latency, and unreconciled debits."
  alarm_rule        = "ALARM(\"${aws_cloudwatch_metric_alarm.high_5xx.alarm_name}\") OR ALARM(\"${aws_cloudwatch_metric_alarm.high_latency.alarm_name}\") OR ALARM(\"${aws_cloudwatch_metric_alarm.unreconciled_debits.alarm_name}\")"

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}

# ------------------------------------------------------------------------------
# CloudWatch Unified Dashboard (Metrics + Embedded Logs Insights)
# ------------------------------------------------------------------------------

resource "aws_cloudwatch_dashboard" "rupaiya" {
  dashboard_name = "Rupaiya-Observability-Dashboard"

  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "metric"
        x      = 0
        y      = 0
        width  = 12
        height = 6
        properties = {
          title   = "EC2 CPU Utilization (%)"
          region  = var.aws_region
          stat    = "Average"
          period  = 60
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.rupaiya.id]
          ]
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 0
        width  = 12
        height = 6
        properties = {
          title   = "Host Memory Utilization (%)"
          region  = var.aws_region
          stat    = "Average"
          period  = 60
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["CWAgent", "mem_used_percent", "InstanceId", aws_instance.rupaiya.id]
          ]
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 6
        width  = 12
        height = 6
        properties = {
          title   = "Payment Gateway HTTP 5xx Errors"
          region  = var.aws_region
          stat    = "Sum"
          period  = 60
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["Rupaiya/App", "Http5xxCount"]
          ]
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 6
        width  = 12
        height = 6
        properties = {
          title   = "Slow Transactions (> 2000 ms)"
          region  = var.aws_region
          stat    = "Sum"
          period  = 60
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["Rupaiya/App", "SlowTxnCount"]
          ]
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 12
        width  = 24
        height = 6
        properties = {
          title   = "Reconciliation: Stuck Debits vs Auto-Refunds"
          region  = var.aws_region
          stat    = "Sum"
          period  = 60
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["Rupaiya/Reconciliation", "StuckDebitsCount", { label = "Stuck Debits (DEBIT_MISMATCH)" }],
            ["Rupaiya/Reconciliation", "AutoRefundsCount", { label = "Auto-Refunds (AUTO_REFUND_SUCCESS)" }]
          ]
        }
      },
      {
        type   = "log"
        x      = 0
        y      = 18
        width  = 24
        height = 6
        properties = {
          title  = "Live Payment Failures & Auto-Refund Events (Logs Insights)"
          region = var.aws_region
          view   = "table"
          query  = "SOURCE '${aws_cloudwatch_log_group.rupaiya.name}' | fields @timestamp, txn_id, bank, amount, status, latency_ms | filter status >= 500 or event in [\"DEBIT_MISMATCH\", \"AUTO_REFUND_SUCCESS\"] | sort @timestamp desc | limit 15"
        }
      }
    ]
  })
}
