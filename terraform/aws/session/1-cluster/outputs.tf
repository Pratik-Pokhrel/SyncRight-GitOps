output "cluster_name" {
  description = "Name of the EKS cluster. 2-platform finds the cluster by this name."
  value       = module.eks.cluster_name
}

output "kubernetes_version" {
  description = "Kubernetes version the cluster runs."
  value       = module.eks.cluster_version
}

output "vpc_id" {
  description = "The session VPC. 2-platform reads it from the cluster and gives it to the load balancer controller."
  value       = module.vpc.vpc_id
}
