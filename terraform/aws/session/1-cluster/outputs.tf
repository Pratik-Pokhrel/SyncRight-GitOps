output "cluster_name" {
  description = "Name of the EKS cluster. 2-platform finds the cluster by this name."
  value       = module.eks.cluster_name
}

output "kubernetes_version" {
  description = "Kubernetes version the cluster runs."
  value       = module.eks.cluster_version
}

output "vpc_id" {
  description = "The session VPC (made by 0-network). 2-platform reads it from the cluster and gives it to the load balancer controller."
  value       = data.aws_vpc.session.id
}

output "api_allowed_cidrs" {
  description = "Who may reach the cluster API. Sensitive only so it is not printed at the end of every apply; the guard reads it to check your IP at stop."
  value       = local.api_allowed_cidrs
  sensitive   = true
}
