output "ebs_csi_driver_iam_role_arn" {
  value = aws_iam_role.ebs_csi_driver.arn
}

output "ebs_csi_driver_iam_role_name" {
  value = aws_iam_role.ebs_csi_driver.name
}
