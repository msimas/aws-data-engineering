output "state_machine_arn" {
  value = aws_sfn_state_machine.pipeline.arn
}

output "role_arn" {
  description = "Step Functions execution role (also needs Lake Formation read grants for the smoke test)."
  value       = aws_iam_role.sfn.arn
}
