param(
    [Parameter(Position = 0)]
    [ValidateSet("deploy", "urls", "lag", "refund", "alarms", "heal", "stress", "reset", "destroy", "help")]
    [string]$Action = "help"
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$TfDir = Join-Path $RepoRoot "terraform"

function Get-TerraformBin {
    $cmd = Get-Command terraform -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $fallback = "C:\Users\Yash Pradeep\OneDrive\Documents\Downloads\terraform_1.14.7_windows_amd64\terraform.exe"
    if (Test-Path $fallback) { return $fallback }
    throw "terraform.exe not found in PATH or $fallback"
}

function Get-TfOutput([string]$Name) {
    $tf = Get-TerraformBin
    $val = (& $tf -chdir="$TfDir" output -raw $Name 2>$null)
    if (-not $val) { throw "Terraform output '$Name' unavailable. Run '.\scripts\demo.ps1 deploy' first." }
    return $val.Trim()
}

switch ($Action) {
    "deploy" {
        $tf = Get-TerraformBin
        & $tf -chdir="$TfDir" init
        & $tf -chdir="$TfDir" apply -auto-approve
        & $tf -chdir="$TfDir" output
    }

    "urls" {
        $ip = Get-TfOutput "ec2_public_ip"
        $cw = Get-TfOutput "cloudwatch_dashboard_url"
        $id = Get-TfOutput "ec2_instance_id"
        Write-Host "Tab 1 (Website)   : http://$ip/" -ForegroundColor Cyan
        Write-Host "Tab 2 (Dashboard) : http://$ip/dashboard" -ForegroundColor Cyan
        Write-Host "CloudWatch        : $cw" -ForegroundColor Green
        Write-Host "EC2 Instance ID   : $id" -ForegroundColor Yellow
    }

    "lag" {
        $ip = Get-TfOutput "ec2_public_ip"
        Write-Host "[Rupaiya] Sending 6 concurrent HTTP 504 requests to http://$ip/pay ..." -ForegroundColor Yellow
        $jobs = 1..6 | ForEach-Object {
            Start-Job -ScriptBlock {
                param($targetIp, $idx)
                try {
                    Invoke-WebRequest -Method Post -Uri "http://$targetIp/pay" -ContentType "application/json" `
                        -Body "{`"upi_id`":`"demo$idx@okaxis`",`"bank`":`"HDFC`",`"amount`":450,`"simulate_bank_lag`":true}" `
                        -UseBasicParsing | Out-Null
                } catch {
                    $_.Exception.Response.StatusCode.value__
                }
            } -ArgumentList $ip, $_
        }
        $codes = $jobs | Wait-Job | Receive-Job
        $jobs | Remove-Job
        Write-Host "HTTP Responses: $($codes -join ', ')" -ForegroundColor Red
        Write-Host "Check CloudWatch alarms in ~60s with: .\scripts\demo.ps1 alarms"
    }

    "refund" {
        $ip = Get-TfOutput "ec2_public_ip"
        Write-Host "[Rupaiya] Triggering stuck debit (bank debited, merchant failed) ..." -ForegroundColor Yellow
        $res = Invoke-RestMethod -Method Post -Uri "http://$ip/pay" -ContentType "application/json" `
            -Body '{"upi_id":"rohan@okicici","bank":"SBI","amount":299,"simulate_bank_lag":false,"simulate_stuck_debit":true}'
        $res | Format-List txn_id, upi_id, status, bank_debited, merchant_received, message
        Write-Host "Watch Tab 2 (/dashboard): if worker is active, it auto-refunds in ~5-8s." -ForegroundColor Green
    }

    "alarms" {
        aws cloudwatch describe-alarms --alarm-types CompositeAlarm MetricAlarm `
            --alarm-names Rupaiya-Alarm-High-5xx Rupaiya-Alarm-High-Latency Rupaiya-Alarm-Unreconciled-Debits Rupaiya-Composite-Critical-Outage `
            --query "[MetricAlarms,CompositeAlarms][].{Name:AlarmName,State:StateValue,Reason:StateReason}" `
            --output table
    }

    "heal" {
        $id = Get-TfOutput "ec2_instance_id"
        Write-Host "[Rupaiya] Killing gunicorn via AWS SSM to prove systemd self-healing ..." -ForegroundColor Yellow
        $cmdId = aws ssm send-command --instance-ids $id --document-name "AWS-RunShellScript" `
            --parameters 'commands=["pkill -9 gunicorn || true","sleep 3","systemctl is-active rupaiya.service","curl -sf http://127.0.0.1/health","grep WORKER_RECOVERED /var/log/rupaiya/app.log | tail -n 1"]' `
            --query "Command.CommandId" --output text
        aws ssm wait command-executed --command-id $cmdId --instance-id $id
        aws ssm get-command-invocation --command-id $cmdId --instance-id $id --query "StandardOutputContent" --output text
    }

    "stress" {
        $id = Get-TfOutput "ec2_instance_id"
        Write-Host "[Rupaiya] Starting 45s CPU/RAM stress via AWS SSM ..." -ForegroundColor Yellow
        $cmdId = aws ssm send-command --instance-ids $id --document-name "AWS-RunShellScript" `
            --parameters 'commands=["nohup stress-ng --cpu 2 --vm 1 --vm-bytes 70% --timeout 45s >/dev/null 2>&1 &"]' `
            --query "Command.CommandId" --output text
        aws ssm wait command-executed --command-id $cmdId --instance-id $id
        Write-Host "Stress started on $id. Watch CPU & Memory on CloudWatch Dashboard." -ForegroundColor Green
    }

    "reset" {
        $ip = Get-TfOutput "ec2_public_ip"
        Invoke-RestMethod -Method Post -Uri "http://$ip/api/chaos" -ContentType "application/json" `
            -Body '{"simulate_bank_lag":false,"simulate_stuck_debit":false,"pause_refund_worker":false}' | ConvertTo-Json
    }

    "destroy" {
        $tf = Get-TerraformBin
        & $tf -chdir="$TfDir" destroy -auto-approve
    }

    default {
        Write-Host @"
Rupaiya Live Demo Helper
Usage: .\scripts\demo.ps1 <action>

Actions:
  deploy   - Run terraform init & apply to launch AWS stack
  urls     - Print Website, Synced Dashboard, CloudWatch URLs & Instance ID
  lag      - Send 6 concurrent HTTP 504 lag requests (triggers 5xx & Latency alarms)
  refund   - Trigger a stuck debit (shows DEBIT_MISMATCH -> AUTO_REFUND_SUCCESS)
  alarms   - Show live CloudWatch Metric & Composite Alarm states
  heal     - Kill gunicorn via SSM and verify systemd restarts it in 2s
  stress   - Run 45s stress-ng CPU/RAM load via SSM
  reset    - Reset all chaos toggles to false
  destroy  - Tear down all AWS resources with terraform destroy
"@
    }
}
