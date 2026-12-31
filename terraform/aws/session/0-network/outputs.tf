output "vpc_id" {
  description = "The session VPC. 1-cluster finds it by its Name tag (cluster_name)."
  value       = module.vpc.vpc_id
}

output "nat_gateway_id" {
  description = "The NAT gateway. The guard checks it is available before 1-cluster is applied."
  value       = module.vpc.natgw_ids[0]
}

output "bastion_public_ip" {
  description = "The bastion's public address (AWS's, new every session). The guard writes it into the session SSH config."
  value       = aws_instance.bastion.public_ip
}

output "bastion_instance_id" {
  description = "For Session Manager: aws ssm start-session --target <this> --profile syncright --region ap-southeast-2"
  value       = aws_instance.bastion.id
}

output "api_allowed_cidrs" {
  description = "Who may reach the bastion. See the list with: terraform output api_allowed_cidrs. Sensitive only so it is not printed at the end of every apply."
  value       = local.api_allowed_cidrs
  sensitive   = true
}
