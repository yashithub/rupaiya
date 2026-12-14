#!/usr/bin/env bash
set -euo pipefail

# Rupaiya EC2 bootstrap script for Amazon Linux 2023.
# Installs Python runtime, stress-ng, CloudWatch Agent, and systemd service.

APP_DIR="/opt/rupaiya"
LOG_DIR="/var/log/rupaiya"
CW_CONFIG_PATH="/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json"

dnf update -y
dnf install -y python3 python3-pip amazon-cloudwatch-agent stress-ng || {
  dnf install -y python3 python3-pip amazon-cloudwatch-agent
}

mkdir -p "${APP_DIR}/templates" "${LOG_DIR}"
touch "${LOG_DIR}/app.log"
chmod 755 "${APP_DIR}" "${LOG_DIR}"
chmod 644 "${LOG_DIR}/app.log"

if [ -f "${APP_DIR}/requirements.txt" ]; then
  pip3 install --no-cache-dir -r "${APP_DIR}/requirements.txt"
else
  pip3 install --no-cache-dir Flask==3.1.0 gunicorn==23.0.0 boto3==1.35.99
fi

rm -rf /opt/rupaiya_prev
cp -a "${APP_DIR}" /opt/rupaiya_prev

GUNICORN_BIN="$(command -v gunicorn || echo /usr/local/bin/gunicorn)"

cat <<EOF >/etc/systemd/system/rupaiya.service
[Unit]
Description=Rupaiya UPI & Micro-Payment Gateway
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${APP_DIR}
EnvironmentFile=-/etc/rupaiya.env
Environment=RUPAIYA_LOG_PATH=${LOG_DIR}/app.log
Environment=PYTHONUNBUFFERED=1
ExecStart=${GUNICORN_BIN} --workers 1 --threads 4 --bind 0.0.0.0:80 --access-logfile - --error-logfile - app:app
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable rupaiya.service
systemctl restart rupaiya.service

if [ -f "${CW_CONFIG_PATH}" ]; then
  /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
    -a fetch-config \
    -m ec2 \
    -s \
    -c "file:${CW_CONFIG_PATH}"
fi
