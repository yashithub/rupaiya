variable "aws_region" {
  description = "AWS region in which to deploy Rupaiya infrastructure."
  type        = string
  default     = "ap-south-1"
}

variable "instance_type" {
  description = "EC2 instance type for the Rupaiya payment gateway host."
  type        = string
  default     = "t3.micro"
}

variable "alert_email" {
  description = "Optional single email address subscribed to the SNS topic for Rupaiya CloudWatch alerts."
  type        = string
  default     = ""
}

variable "alert_emails" {
  description = "List of email addresses subscribed to the SNS topic for Rupaiya CloudWatch alerts."
  type        = list(string)
  default     = ["yashpradeep2005@gmail.com", "vaishnavii.15405@gmail.com"]
}

variable "environment" {
  description = "Deployment environment name (e.g., prod, staging)."
  type        = string
  default     = "prod"
}
