# deploy/terraform/aws/outputs.tf

output "environment" {
  description = "Active environment"
  value       = var.environment
}

output "aws_region" {
  description = "AWS region"
  value       = var.aws_region
}

output "cluster_name" {
  description = "EKS cluster name"
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "EKS cluster endpoint"
  value       = module.eks.cluster_endpoint
}

output "namespace" {
  description = "Kubernetes namespace for this environment"
  value       = local.namespace
}

output "ecr_repositories" {
  description = "ECR repository URLs"
  # Derived from the repositories themselves. A hand-written map dropped
  # detector after that repository was added, so pushes from this output
  # never published the detector image.
  value = {
    for name, repo in aws_ecr_repository.services : name => repo.repository_url
  }
}

output "rds_endpoint" {
  description = "RDS cluster endpoint"
  value       = aws_rds_cluster.postgres.endpoint
}

output "redis_endpoint" {
  description = "ElastiCache endpoint"
  value       = aws_elasticache_replication_group.redis.primary_endpoint_address
}

output "s3_bucket" {
  description = "S3 bucket name"
  value       = aws_s3_bucket.traceroot.id
}

# EFS for ClickHouse storage (static provisioning - no CSI controller needed)
output "efs_file_system_id" {
  description = "EFS file system ID for ClickHouse storage"
  value       = aws_efs_file_system.traceroot.id
}

output "clickhouse_pv_names" {
  description = "Pre-provisioned PersistentVolume names for ClickHouse"
  value       = [for pv in kubernetes_persistent_volume.clickhouse_data : pv.metadata[0].name]
}

output "irsa_role_arn" {
  description = "IRSA role ARN for application pods (S3 access)"
  value       = aws_iam_role.traceroot_irsa.arn
}

output "app_url" {
  description = "Application URL (custom domain or ALB)"
  value       = var.domain != "" ? "https://${var.domain}" : "See ALB URL via: kubectl get ingress -n ${local.namespace}"
}

output "nameservers" {
  description = "Route53 nameservers — point your domain registrar here"
  value       = var.domain != "" ? aws_route53_zone.app[0].name_servers : []
}

output "image_tag" {
  description = "Docker image tag deployed by Terraform; null for external releases"
  value       = var.manage_app_release ? var.image_tag : null
}

output "helm_release_status" {
  description = "Terraform-managed Helm release status; null for external releases"
  value       = one(helm_release.traceroot[*].status)
}

# These documents are ordered, as in the Helm provider's values argument.
# additionalEnv can carry literal secrets; never expose these values as a public output.
output "external_helm_values" {
  description = "Ordered Helm YAML value documents for bootstrapping an external release; null when Terraform manages the release. Treat as sensitive."
  sensitive   = true
  value = var.manage_app_release ? null : concat(local.traceroot_helm_values, [
    yamlencode({ global = { security = { allowInsecureImages = true } } }),
  ])

  precondition {
    condition     = var.manage_app_release || length(local.app_release_configuration_errors) == 0
    error_message = join("\n", local.app_release_configuration_errors)
  }
}

output "mcp_url" {
  description = "URL AI assistants connect to; empty when the MCP server is not deployed"
  value       = local.mcp_enabled ? "https://${var.mcp_domain}/mcp" : ""
}

output "mcp_dns_records" {
  description = "Records to add by hand where mcp_domain's zone lives, when it is outside the app's zone: the certificate validation record, then the hostname pointing at the load balancer. Apply again once the certificate is issued."
  value = local.mcp_enabled && !local.mcp_in_app_zone ? {
    certificate_validation = [
      for dvo in aws_acm_certificate.mcp[0].domain_validation_options : {
        name  = dvo.resource_record_name
        type  = dvo.resource_record_type
        value = dvo.resource_record_value
      }
    ]
    endpoint = {
      name  = var.mcp_domain
      type  = "CNAME"
      value = try(data.aws_lb.ingress[0].dns_name, "")
    }
    certificate_issued = try(aws_acm_certificate.mcp[0].status, "") == "ISSUED"
  } : null
}
