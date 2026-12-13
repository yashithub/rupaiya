output "ec2_public_ip" {
  description = "Public IPv4 address of the Rupaiya EC2 instance."
  value       = aws_instance.rupaiya.public_ip
}

output "ec2_instance_id" {
  description = "EC2 Instance ID for AWS SSM Session Manager and GitHub Actions deployments."
  value       = aws_instance.rupaiya.id
}

output "app_url" {
  description = "Public URL for the Rupaiya UPI Checkout UI."
  value       = "http://${aws_instance.rupaiya.public_ip}"
}

output "cloudwatch_dashboard_url" {
  description = "Direct AWS Console URL for the Rupaiya CloudWatch Observability Dashboard."
  value       = "https://${var.aws_region}.console.aws.amazon.com/cloudwatch/home?region=${var.aws_region}#dashboards:name=${aws_cloudwatch_dashboard.rupaiya.dashboard_name}"
}

output "sns_topic_arn" {
  description = "ARN of the KMS-encrypted SNS topic for Rupaiya critical alerts."
  value       = aws_sns_topic.alerts.arn
}

output "cloudwatch_log_group_name" {
  description = "Name of the CloudWatch Log Group storing Rupaiya structured JSON logs."
  value       = aws_cloudwatch_log_group.rupaiya.name
}
