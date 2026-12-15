# deploy/terraform/aws/traceroot.tf
# Helm release for the traceroot application
# All Helm values inline from Terraform outputs

locals {
  app_url = var.domain != "" ? "https://${var.domain}" : ""

  # Service ports passed to the chart; the MCP pods' security group (mcp_network.tf) opens the same ones.
  web_port  = 3000
  rest_port = 8000
  mcp_port  = 8200

  # Core application values
  traceroot_values = <<-EOT
serviceAccount:
  create: true
  name: traceroot
  annotations:
    eks.amazonaws.com/role-arn: ${aws_iam_role.traceroot_irsa.arn}

imagePullPolicy: IfNotPresent

web:
  image:
    repository: ${aws_ecr_repository.services["web"].repository_url}
    tag: ${var.image_tag}
  replicas: ${var.web_replicas}
  port: ${local.web_port}
  resources:
    requests:
      cpu: "250m"
      memory: "512Mi"
    limits:
      cpu: "1"
      memory: "1Gi"

rest:
  image:
    repository: ${aws_ecr_repository.services["rest"].repository_url}
    tag: ${var.image_tag}
  replicas: ${var.rest_replicas}
  port: ${local.rest_port}
  resources:
    requests:
      cpu: "1"
      memory: "2Gi"
    limits:
      cpu: "2"
      memory: "4Gi"

worker:
  image:
    repository: ${aws_ecr_repository.services["worker"].repository_url}
    tag: ${var.image_tag}
  replicas: ${var.worker_replicas}
  resources:
    requests:
      cpu: "${var.worker_resources.requests.cpu}"
      memory: "${var.worker_resources.requests.memory}"
    limits:
      cpu: "${var.worker_resources.limits.cpu}"
      memory: "${var.worker_resources.limits.memory}"

billing:
  image:
    repository: ${aws_ecr_repository.services["billing"].repository_url}
    tag: ${var.image_tag}
  replicas: 1
  resources:
    requests:
      cpu: "128m"
      memory: "256Mi"
    limits:
      cpu: "500m"
      memory: "512Mi"

agent:
  image:
    repository: ${aws_ecr_repository.services["agent"].repository_url}
    tag: ${var.image_tag}
  replicas: 1
  port: 8100
  resources:
    requests:
      cpu: "250m"
      memory: "512Mi"
    limits:
      cpu: "1"
      memory: "1Gi"

detector:
  image:
    repository: ${aws_ecr_repository.services["detector"].repository_url}
    tag: ${var.image_tag}
  replicas: 1
  resources:
    requests:
      cpu: "${var.detector_resources.requests.cpu}"
      memory: "${var.detector_resources.requests.memory}"
    limits:
      cpu: "${var.detector_resources.limits.cpu}"
      memory: "${var.detector_resources.limits.memory}"

migrations:
  postgres:
    image:
      repository: ${aws_ecr_repository.services["migrate-postgres"].repository_url}
      tag: ${var.image_tag}
  clickhouse:
    image:
      repository: ${aws_ecr_repository.services["migrate-clickhouse"].repository_url}
      tag: ${var.image_tag}

betterAuth:
  url: "${local.app_url}"

postgresql:
  host: "${aws_rds_cluster.postgres.endpoint}"
  database: "${local.database_name}"
  existingSecret: "traceroot"
  secretKeys:
    databaseUrl: "database-url"
    password: "postgres-password"

redis:
  existingSecret: "traceroot"
  secretKeys:
    url: "redis-url"

s3:
  bucket: "${aws_s3_bucket.traceroot.id}"
  region: "${var.aws_region}"
  endpoint: ""
  forcePathStyle: false

clickhouse:
  deploy: true
  image:
    repository: bitnamilegacy/clickhouse
  auth:
    username: default
    existingSecret: "traceroot"
    existingSecretKey: "clickhouse-password"
  replicaCount: ${var.clickhouse_replica_count}
  shards: 1
  zookeeper:
    enabled: false
  persistence:
    enabled: true
    size: ${var.clickhouse_storage_size}
    storageClass: "efs"
  resources:
    requests:
      cpu: "2"
      memory: "16Gi"
    limits:
      cpu: "2"
      memory: "16Gi"
  extraEnvVars:
    - name: MALLOC_CONF
      value: "background_thread:true,dirty_decay_ms:1000,muzzy_decay_ms:1000"

secrets:
  existingSecret: "traceroot"
  keys:
    betterAuthSecret: "better-auth-secret"
    internalApiSecret: "internal-api-secret"
    encryptionKey: "encryption-key"
EOT

  # Ingress values - conditional TLS
  ingress_values_https = <<-EOT
ingress:
  enabled: true
  className: alb
  host: "${var.domain}"
  annotations:
    alb.ingress.kubernetes.io/scheme: ${var.alb_scheme}
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP":80},{"HTTPS":443}]'
    alb.ingress.kubernetes.io/ssl-redirect: "443"
    alb.ingress.kubernetes.io/ssl-policy: ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09
    alb.ingress.kubernetes.io/certificate-arn: "${var.domain != "" ? join(",", compact([aws_acm_certificate.app[0].arn, local.mcp_certificate_arn])) : ""}"
EOT

  ingress_values_http = <<-EOT
ingress:
  enabled: true
  className: alb
  host: ""
  annotations:
    alb.ingress.kubernetes.io/scheme: ${var.alb_scheme}
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP":80}]'
EOT

  ingress_values = var.domain != "" ? local.ingress_values_https : local.ingress_values_http

  # Hosted MCP server (dns.tf): its hostname, image and directory-verification values.
  mcp_values = !local.mcp_enabled ? "" : <<-EOT
mcp:
  enabled: true
  host: ${jsonencode(var.mcp_domain)}
  image:
    repository: ${aws_ecr_repository.services["mcp"].repository_url}
    tag: ${var.image_tag}
  openaiAppsChallenge: ${jsonencode(var.mcp_openai_apps_challenge)}
  googleConnectedAppsTokens: ${jsonencode(var.mcp_google_connected_apps_tokens)}
%{if local.mcp_isolated~}
  port: ${local.mcp_port}
  securityGroupIds: ${jsonencode(aws_security_group.mcp[*].id)}
%{endif~}
EOT

  web_proxy_values = var.web_trusted_proxy_cidrs == "" ? "" : "web:\n  trustedProxyCidrs: ${jsonencode(var.web_trusted_proxy_cidrs)}"

  # GitHub secret reference (conditional)
  github_values = var.github_app_id != "" ? "github:\n  existingSecret: \"traceroot-github\"" : ""

  # LLM keys secret reference (conditional)
  llm_values = (var.anthropic_api_key != "" || var.openai_api_key != "") ? "llmKeys:\n  existingSecret: \"traceroot-llm-keys\"" : ""

  # Stripe secret reference (conditional)
  stripe_values = var.stripe_secret_key != "" ? "stripe:\n  existingSecret: \"traceroot-stripe\"" : ""

  # Slack secret reference (conditional). Condition MUST match the
  # `kubernetes_secret.slack` count in secrets.tf — otherwise the Helm chart
  # references `traceroot-slack` while the secret was never created and pods
  # crash at startup.
  slack_values = (
    var.slack_client_id != "" && var.slack_client_secret != "" && var.domain != ""
    ? "slack:\n  existingSecret: \"traceroot-slack\""
    : ""
  )

  # Google OAuth secret reference (conditional)
  google_oauth_values = var.google_oauth_client_id != "" ? "googleOAuth:\n  existingSecret: \"traceroot-google-oauth\"" : ""

  # AgentID OAuth secret reference (conditional)
  agentid_oauth_values = var.agentid_oauth_client_id != "" ? "agentidOAuth:\n  existingSecret: \"traceroot-agentid-oauth\"" : ""

  # SMTP secret reference (conditional)
  smtp_values = var.smtp_url != "" ? "smtp:\n  existingSecret: \"traceroot-smtp\"" : ""

  # Enterprise license secret reference (conditional)
  enterprise_values = var.enterprise_license_key != "" ? "enterprise:\n  existingSecret: \"traceroot-enterprise\"" : ""

  # Feature flags
  feature_values = "enableBilling: \"${var.enable_billing}\""

  # Additional env vars (escape hatch)
  additional_env_values = length(var.additional_env) == 0 ? "" : <<EOT
additionalEnv:
%{for env in var.additional_env~}
    - name: ${env.name}
%{if env.value != null~}
      value: "${env.value}"
%{endif~}
%{if env.valueFrom != null~}
      valueFrom:
%{if env.valueFrom.secretKeyRef != null~}
        secretKeyRef:
          name: ${env.valueFrom.secretKeyRef.name}
          key: ${env.valueFrom.secretKeyRef.key}
%{endif~}
%{if env.valueFrom.configMapKeyRef != null~}
        configMapKeyRef:
          name: ${env.valueFrom.configMapKeyRef.name}
          key: ${env.valueFrom.configMapKeyRef.key}
%{endif~}
%{endif~}
%{endfor~}
EOT

  # System-log tables grow unbounded; their merges OOM-kill ClickHouse on a
  # memory-capped box (#963). When disabled (default), drop the high-volume tables
  # and keep query_log/part_log/error_log for debugging.
  clickhouse_log_table_overrides = var.enable_clickhouse_log_tables ? "" : <<EOT
clickhouse:
  extraOverrides: |
      <clickhouse>
        <trace_log remove="1"/>
        <text_log remove="1"/>
        <opentelemetry_span_log remove="1"/>
        <asynchronous_metric_log remove="1"/>
        <metric_log remove="1"/>
        <latency_log remove="1"/>
      </clickhouse>
EOT

  # The public SQL gateway runs customer SQL as a dedicated least-privileged
  # ClickHouse user against curated views owned by a separate account, rather than
  # as the admin. Creating those identities and setting the views' definer needs
  # CREATE USER and SET DEFINER, which the bundled ClickHouse admin already holds
  # -- verified against the image the chart deploys -- so nothing has to be
  # granted here first, and no ClickHouse restart is involved in enabling this.
  sql_gateway_values = !var.enable_sql_gateway ? "" : <<EOT
sqlGateway:
  enabled: true
EOT

  # Chart version as one comparable number (1.1.3 -> 1001003); unreadable versions are not blocked.
  _chart_semver               = try(regex("^v?(\\d+)\\.(\\d+)\\.(\\d+)", var.traceroot_helm_chart_version), null)
  _chart_v                    = try(local._chart_semver[0] * 1000000 + local._chart_semver[1] * 1000 + local._chart_semver[2], null)
  chart_carries_sql_gateway   = try(local._chart_v >= 1001000, true)
  chart_carries_agentid_oauth = try(local._chart_v >= 1001003, true)
  chart_carries_mcp           = try(local._chart_v >= 1002000, true)
  chart_carries_mcp_sg_policy = try(local._chart_v >= 1002003, true)
}

resource "helm_release" "traceroot" {
  name = "traceroot"

  # Published from github.com/traceroot-ai/traceroot-k8s via chart-releaser.
  # Pinned by version so an environment upgrades deliberately, never by drift.
  repository = var.traceroot_helm_chart_repository
  chart      = "traceroot"
  version    = var.traceroot_helm_chart_version

  namespace = kubernetes_namespace.app.metadata[0].name

  values = compact([
    local.traceroot_values,
    local.ingress_values,
    local.github_values,
    local.llm_values,
    local.stripe_values,
    local.slack_values,
    local.google_oauth_values,
    local.agentid_oauth_values,
    local.smtp_values,
    local.enterprise_values,
    local.feature_values,
    local.additional_env_values,
    local.clickhouse_log_table_overrides,
    local.sql_gateway_values,
    local.mcp_values,
    local.web_proxy_values,
  ])

  # Ensure global.security.allowInsecureImages is set for bitnamilegacy images
  set {
    name  = "global.security.allowInsecureImages"
    value = "true"
  }

  lifecycle {
    # Older charts have no sqlGateway key. Helm silently drops values a chart does
    # not declare, so without this the flag would appear to apply while delivering
    # no gateway at all -- having granted access management and written two unused
    # passwords on the way.
    precondition {
      condition     = !var.enable_sql_gateway || local.chart_carries_sql_gateway
      error_message = "enable_sql_gateway requires a traceroot chart that provides the provisioning hooks (1.1.0 or later); ${var.traceroot_helm_chart_version} would silently ignore it."
    }
    precondition {
      condition     = var.mcp_domain == "" || var.domain != ""
      error_message = "mcp_domain needs domain: the OAuth issuer and the MCP certificate are derived from the app's own hostname."
    }
    precondition {
      condition     = var.mcp_domain == "" || var.mcp_domain != var.domain
      error_message = "mcp_domain must differ from domain: the MCP server takes every path on its own hostname."
    }
    precondition {
      condition     = !local.mcp_enabled || local.chart_carries_mcp
      error_message = "mcp_domain requires traceroot chart 1.2.0 or later; ${var.traceroot_helm_chart_version} would silently ignore it."
    }
    precondition {
      condition     = !var.mcp_network_isolation || local.mcp_enabled
      error_message = "mcp_network_isolation needs the MCP server deployed (mcp_domain and domain set); without it there are no pods to isolate."
    }
    precondition {
      condition     = !var.mcp_network_isolation || local.chart_carries_mcp_sg_policy
      error_message = "mcp_network_isolation requires traceroot chart 1.2.3 or later; ${var.traceroot_helm_chart_version} would silently ignore the security group, leaving the MCP pods on the cluster security group."
    }
    precondition {
      condition     = var.agentid_oauth_client_id == "" || local.chart_carries_agentid_oauth
      error_message = "agentid_oauth_client_id requires traceroot chart 1.1.3 or later; ${var.traceroot_helm_chart_version} would silently ignore it."
    }
  }

  depends_on = [
    kubernetes_namespace.app,
    aws_iam_role.traceroot_irsa,
    aws_iam_role_policy.traceroot_s3_access,
    kubernetes_persistent_volume.clickhouse_data,
    helm_release.aws_lb_controller,
    kubernetes_secret.app,
    kubernetes_storage_class.efs,
    aws_acm_certificate_validation.app,
    # The pods' DNS and their calls to rest and web need these before the policy moves them.
    aws_vpc_security_group_egress_rule.mcp,
    aws_vpc_security_group_ingress_rule.mcp,
    aws_vpc_security_group_ingress_rule.cluster_from_mcp,
  ]
}
