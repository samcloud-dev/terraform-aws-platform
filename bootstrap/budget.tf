# How much I'm willing to spend per month before AWS warns me
variable "budget_limit_usd" {
  description = "Monthly AWS budget in USD; raise it before the trial week"
  type        = number
  default     = 5
}

# Who gets the warning email (set in the git-ignored terraform.tfvars)
variable "budget_alert_email" {
  description = "Email address that receives budget alerts"
  type        = string
  sensitive   = true
}

# The spending alarm: emails me, but does not stop anything
resource "aws_budgets_budget" "monthly" {
  name         = "terraform-aws-platform-monthly"
  budget_type  = "COST"
  time_unit    = "MONTHLY"
  limit_amount = tostring(var.budget_limit_usd)
  limit_unit   = "USD"

  # Ignore credits, so I see what I really use
  cost_types {
    include_credit = false
  }

  # Half of the budget is already spent
  notification {
    notification_type          = "ACTUAL"
    comparison_operator        = "GREATER_THAN"
    threshold                  = 50
    threshold_type             = "PERCENTAGE"
    subscriber_email_addresses = [var.budget_alert_email]
  }

  # 80% is already spent
  notification {
    notification_type          = "ACTUAL"
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    subscriber_email_addresses = [var.budget_alert_email]
  }

  # AWS predicts I will pass 100% by month end
  notification {
    notification_type          = "FORECASTED"
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    subscriber_email_addresses = [var.budget_alert_email]
  }
}
