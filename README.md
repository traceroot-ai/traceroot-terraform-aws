# traceroot-terraform-aws

Terraform module to deploy [traceroot](https://github.com/traceroot-ai/traceroot) on AWS.

Provisions the VPC, EKS cluster, RDS (PostgreSQL), ElastiCache (Redis), ECR, S3, EFS, ACM and
ALB ingress, then installs the
[traceroot Helm chart](https://github.com/traceroot-ai/traceroot-k8s) into the cluster.

## Usage

```hcl
module "traceroot" {
  source = "github.com/traceroot-ai/traceroot-terraform-aws?ref=v1.7.0"

  environment = "production"
  name        = "traceroot-production"
  aws_region  = "us-east-1"
  vpc_cidr    = "10.0.0.0/16"
  domain      = "traceroot.example.com"
  image_tag   = "sha-1a321eb"

  traceroot_helm_chart_version = "1.1.2"
}
```

Pin `ref` to a tag rather than tracking `main`, so environments upgrade deliberately.

See [`examples/quickstart`](examples/quickstart) for a runnable example and
[`variables.tf`](variables.tf) for every input.

## Externally managed application releases (GitOps)

For **new environments**, set `manage_app_release = false` to provision the AWS infrastructure,
application namespace and (by default) Kubernetes Secrets without installing the application
Helm release. The AWS Load Balancer Controller remains Terraform-managed.

Existing deployments need no changes: `manage_app_release` defaults to `true`. The module
includes a `moved` block for the change to the Helm resource's state address.

> **Do not toggle `manage_app_release` to `false` on an existing Terraform-managed release.**
> Terraform would plan to destroy the release. Transferring a live release (and any existing
> Secrets) to another controller requires a separate, reviewed state and ownership migration.
> Do not apply a plan that destroys the existing application, DNS records or storage.

### 1. Provision infrastructure before the application

Using the same module inputs as the normal quickstart, set:

```hcl
manage_app_release         = false
external_app_ingress_ready = false
```

Keep your pinned `image_tag` and `traceroot_helm_chart_version` for the initial chart configuration.
Review the Terraform plan before applying it. A custom domain's DNS zone and certificate are still
provisioned, but ALB lookup, DNS aliases and ALB alarms wait until the external ingress exists.

### 2. Pass the chart values to your release controller

The module's `external_helm_values` output contains the same ordered YAML documents as the
Terraform-managed release, including its global image override. If consuming this as a child
module, expose the output in your root configuration:

```hcl
output "external_helm_values" {
  value     = module.traceroot.external_helm_values
  sensitive = true
}
```

The output may contain secrets (for example, literal `additional_env` values). Treat it as
sensitive and never commit the raw output or rendered manifests to Git. To inspect the initial
configuration locally, export to a private temporary directory and render the pinned chart:

```bash
# Bash; run from the Terraform root after provisioning the new infrastructure.
set -euo pipefail
umask 077
values_dir=$(mktemp -d)
trap 'rm -rf "$values_dir"' EXIT
terraform output -json external_helm_values | python3 -c '
import json, pathlib, sys
for i, document in enumerate(json.load(sys.stdin)):
    pathlib.Path(sys.argv[1], f"values-{i:02}.yaml").write_text(document)
' "$values_dir"

value_args=()
for file in "$values_dir"/values-*.yaml; do
  value_args+=(-f "$file")
done
# Substitute your configured chart repository (traceroot_helm_chart_repository),
# chart version (traceroot_helm_chart_version), and application namespace.
# The values below are examples.
helm template traceroot traceroot \
  --repo https://traceroot-ai.github.io/traceroot-k8s \
  --version 1.1.2 --namespace traceroot-staging \
  "${value_args[@]}" > "$values_dir/rendered.yaml"
```

Configure your external Helm controller (such as Flux) to use this same chart and release name
(`traceroot`), namespace and ordered values. Preserve the namespace and release name because the
pre-provisioned ClickHouse PVs and ALB target group discovery depend on the existing names. Store
non-secret settings in your GitOps repository, and reference Kubernetes Secrets or an encrypted
secret source for sensitive values. Do not re-export Terraform values on every deploy; the external
controller now owns image tags and application settings. Keep the chart version compatible with
any enabled features (such as the SQL gateway or hosted MCP server).

### 3. Enable DNS aliases and ALB monitoring

Once the external controller has installed the chart and the ALB and both application target
groups exist, set `external_app_ingress_ready = true` and review an updated Terraform plan.
With a custom domain, this enables ALB discovery, Route53 aliases (including an in-zone MCP
hostname if configured) and ALB alarms. It does not re-enable the application Helm release.
Without a custom domain, the flag has no effect. For externally managed releases,
`helm_release_status` and `image_tag` are absent/null rather than reporting an unowned deployment.

This option is a first step toward GitOps, not a complete Flux/Argo CD installation. Secrets remain
Terraform-managed unless `manage_app_secrets = false` is configured separately; that mode requires
providing the chart's expected Secrets externally before installing the chart. Controller bootstrap,
secret migration, image automation and moving existing release ownership are not part of this option.
The external deploy pipeline must also maintain the ECR `deployed` image tags described below.

## Secrets

This module **generates** the application's internal secrets (session signing, internal API,
database and cache passwords) with `random_password`, and writes them into Kubernetes Secrets.
Values you supply — Stripe, GitHub App, LLM provider keys — are passed as variables.

Terraform state therefore contains secret material. Use a remote backend with encryption at
rest, and never commit `.tfvars` or state files.

## S3 lifecycle

The bucket's lifecycle rules expire staged and failed ingest batches. The prefixes, windows and
defaults are in the `ingest_*_expiration_days` inputs in [`variables.tf`](variables.tf).

S3 keeps one lifecycle configuration per bucket, so applying the module replaces any lifecycle
rule set outside Terraform. To keep a custom rule, add it to
`aws_s3_bucket_lifecycle_configuration.traceroot` in `s3.tf`.

## ECR lifecycle

Each repository keeps the last `ecr_image_retention_count` tagged builds and expires untagged
manifests that no kept build references. The count is by push, not by deploy, so the policy also
never expires the build tagged `deployed`, even after newer pushes overtake it.

The module does not set that tag. Your deploy pipeline must move `deployed` onto the image it
rolled out, in every repository, after each successful deploy (traceroot-infra's `deploy.yml`
does this). Without the tag, a few pushes that are not deployed can expire the running image, and
pods that restart cannot pull it.

## Worker resources

`worker_resources` sets the CPU and memory requests and limits of each worker pod. Raise the
memory limit if worker pods are restarted with `OOMKilled`:

```hcl
module "traceroot" {
  # ...

  worker_resources = {
    limits = { memory = "2Gi" }
  }
}
```

In a `.tfvars` file, put the same assignment at the top level. The defaults and accepted values
are in [`variables.tf`](variables.tf).

## Detector resources

`detector_resources` sets the CPU and memory requests and limits of the detector pod. The
detector is a Node.js process whose default heap size follows the container's memory, so raise
the memory if detector pods crash with `JavaScript heap out of memory`. On Fargate, a pod is sized
from its requests, so raise the requests along with the limits:

```hcl
module "traceroot" {
  # ...

  detector_resources = {
    requests = { cpu = "1", memory = "3Gi" }
    limits   = { cpu = "1", memory = "3Gi" }
  }
}
```

In a `.tfvars` file, put the same assignment at the top level. The defaults and accepted values
are in [`variables.tf`](variables.tf).

## Verify the SQL gateway

To verify the read-only account before deploying the tenant-checked public views, upgrade the chart with your existing application and migration images and set these module inputs:

```hcl
traceroot_helm_chart_version = "1.2.3"
enable_sql_gateway           = true
verify_sql_gateway           = true
```

The verification hook checks the effective settings for the gateway account and confirms the query-cache lock in its settings profile. A failed check fails the Helm install or upgrade. The hook is opt-in.

## Hosted MCP server

`mcp_domain` deploys the MCP server that AI assistants (Claude, ChatGPT, Cursor, Gemini) connect
to at `https://<mcp_domain>/mcp`, on the app's load balancer under its own hostname. Users sign in
with the app and pick one project; the server only reads. It needs `domain` and chart 1.2.0 or
later:

```hcl
module "traceroot" {
  # ...

  traceroot_helm_chart_version = "1.2.0"
  mcp_domain                   = "mcp.app.example.com"
  web_trusted_proxy_cidrs      = "10.0.0.0/16" # vpc_cidr: the load balancer's range
}
```

A name under `domain` gets its certificate and DNS record in the app's zone. Any other name gets a
certificate whose validation record, and the hostname's own record, are in the `mcp_dns_records`
output: add them where that name's zone lives, then apply again to attach the certificate once it
is issued. `mcp_openai_apps_challenge` and `mcp_google_connected_apps_tokens` serve the
domain-verification files that the ChatGPT and Gemini app directories check.

## Requirements

| | |
|---|---|
| Terraform | >= 1.5 |
| AWS provider | >= 5.0 |
| Permissions | ability to create VPC, EKS, RDS, ElastiCache, ECR, S3, EFS, IAM, ACM, Route53 |
