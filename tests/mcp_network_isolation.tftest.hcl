# The MCP pods' own security group (mcp_network.tf). Plan only, against mocked
# providers: nothing here talks to AWS or a cluster. Needs Terraform 1.9+
# (override_during). Run with: terraform init -backend=false && terraform test

mock_provider "aws" {
  # Computed values (ids, the certificate's validation options) are known at
  # plan time, so for_each over them and the rendered Helm values can be checked.
  override_during = plan

  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b"]
    }
  }

  mock_data "aws_region" {
    defaults = {
      name = "us-east-1"
    }
  }

  mock_resource "aws_acm_certificate" {
    defaults = {
      arn    = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"
      status = "ISSUED"
      domain_validation_options = [{
        domain_name           = "app.example.com"
        resource_record_name  = "_x.app.example.com."
        resource_record_type  = "CNAME"
        resource_record_value = "_y.acm-validations.aws."
      }]
    }
  }

  mock_resource "aws_ecr_repository" {
    defaults = {
      repository_url = "123456789012.dkr.ecr.us-east-1.amazonaws.com/traceroot"
    }
  }

  # The rest of the Helm values, so the release's values are known at plan time.
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::123456789012:role/traceroot"
    }
  }

  mock_resource "aws_rds_cluster" {
    defaults = {
      endpoint = "traceroot.cluster-x.us-east-1.rds.amazonaws.com"
    }
  }

  mock_resource "aws_s3_bucket" {
    defaults = {
      id = "traceroot-bucket"
    }
  }

  mock_resource "aws_acm_certificate_validation" {
    defaults = {
      certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"
    }
  }

  mock_resource "aws_security_group" {
    defaults = {
      id = "sg-0123456789abcdef0"
    }
  }
}

mock_provider "kubernetes" {
  override_during = plan
}

mock_provider "helm" {
  override_during = plan
}

mock_provider "tls" {
  override_during = plan
}

# The upstream modules are not under test; their outputs stand in for them.
override_module {
  target          = module.eks
  override_during = plan
  outputs = {
    cluster_name                       = "traceroot"
    cluster_endpoint                   = "https://example.eks.amazonaws.com"
    cluster_certificate_authority_data = "Y2E="
    cluster_primary_security_group_id  = "sg-0c1c1c1c1c1c1c1c1"
    oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/X"
    oidc_provider                      = "oidc.eks.us-east-1.amazonaws.com/id/X"
    fargate_profiles                   = {}
  }
}

override_module {
  target          = module.vpc
  override_during = plan
  outputs = {
    vpc_id                  = "vpc-0123456789abcdef0"
    private_subnets         = ["subnet-0a", "subnet-0b"]
    public_subnets          = ["subnet-1a", "subnet-1b"]
    private_route_table_ids = ["rtb-0a"]
  }
}

override_module {
  target          = module.lb_controller_irsa
  override_during = plan
  outputs = {
    iam_role_arn = "arn:aws:iam::123456789012:role/traceroot-aws-lb-controller"
  }
}

variables {
  image_tag                    = "sha-test"
  domain                       = "app.example.com"
  mcp_domain                   = "mcp.app.example.com"
  traceroot_helm_chart_version = "1.2.3"
}

run "off_by_default" {
  command = plan

  assert {
    condition     = length(aws_security_group.mcp) == 0
    error_message = "No MCP security group unless mcp_network_isolation is set."
  }

  assert {
    condition = (
      length(aws_vpc_security_group_egress_rule.mcp) == 0 &&
      length(aws_vpc_security_group_ingress_rule.mcp) == 0 &&
      length(aws_vpc_security_group_ingress_rule.cluster_from_mcp) == 0
    )
    error_message = "No MCP security group rules unless mcp_network_isolation is set."
  }

  assert {
    condition     = !strcontains(local.mcp_values, "securityGroupIds")
    error_message = "The chart gets no security group ids when isolation is off."
  }

  assert {
    condition     = output.mcp_security_group_id == ""
    error_message = "mcp_security_group_id is empty when isolation is off."
  }
}

run "on_creates_group_and_rules" {
  command = plan

  variables {
    mcp_network_isolation = true
  }

  assert {
    condition     = length(aws_security_group.mcp) == 1
    error_message = "One MCP security group."
  }

  # Inline rules would strip the load balancer controller's own rule on every apply.
  assert {
    condition     = length(aws_security_group.mcp[0].ingress) == 0 && length(aws_security_group.mcp[0].egress) == 0
    error_message = "The MCP security group must have no inline rules."
  }

  assert {
    condition     = !contains(keys(aws_security_group.mcp[0].tags), "kubernetes.io/cluster/traceroot")
    error_message = "The MCP security group must not carry the cluster tag."
  }

  # Egress: exactly these, keyed by name -> "protocol/port/peer".
  assert {
    condition = {
      for k, r in aws_vpc_security_group_egress_rule.mcp :
      k => "${r.ip_protocol}/${r.from_port}-${r.to_port}/${coalesce(r.referenced_security_group_id, r.cidr_ipv4)}"
      } == {
      dns_udp       = "udp/53-53/sg-0c1c1c1c1c1c1c1c1"
      dns_tcp       = "tcp/53-53/sg-0c1c1c1c1c1c1c1c1"
      rest          = "tcp/8000-8000/sg-0c1c1c1c1c1c1c1c1"
      web           = "tcp/3000-3000/sg-0c1c1c1c1c1c1c1c1"
      control_plane = "tcp/443-443/sg-0c1c1c1c1c1c1c1c1"
      https         = "tcp/443-443/0.0.0.0/0"
    }
    error_message = "MCP egress rules differ from the expected set."
  }

  assert {
    condition = {
      for k, r in aws_vpc_security_group_ingress_rule.mcp :
      k => "${r.ip_protocol}/${r.from_port}-${r.to_port}/${r.referenced_security_group_id}"
      } == {
      probes  = "tcp/8200-8200/sg-0c1c1c1c1c1c1c1c1"
      kubelet = "tcp/10250-10250/sg-0c1c1c1c1c1c1c1c1"
    }
    error_message = "MCP ingress rules differ from the expected set."
  }

  # The far side, on the cluster security group, from the MCP group.
  assert {
    condition = {
      for k, r in aws_vpc_security_group_ingress_rule.cluster_from_mcp :
      k => "${r.security_group_id}<-${r.ip_protocol}/${r.from_port}-${r.to_port}/${r.referenced_security_group_id}"
      } == {
      dns_udp       = "sg-0c1c1c1c1c1c1c1c1<-udp/53-53/sg-0123456789abcdef0"
      dns_tcp       = "sg-0c1c1c1c1c1c1c1c1<-tcp/53-53/sg-0123456789abcdef0"
      rest          = "sg-0c1c1c1c1c1c1c1c1<-tcp/8000-8000/sg-0123456789abcdef0"
      web           = "sg-0c1c1c1c1c1c1c1c1<-tcp/3000-3000/sg-0123456789abcdef0"
      control_plane = "sg-0c1c1c1c1c1c1c1c1<-tcp/443-443/sg-0123456789abcdef0"
    }
    error_message = "Cluster security group rules from MCP differ from the expected set."
  }

  # Never a database or ClickHouse port, nor an all-ports rule, anywhere.
  assert {
    condition = alltrue([
      for r in concat(
        values(aws_vpc_security_group_egress_rule.mcp),
        values(aws_vpc_security_group_ingress_rule.cluster_from_mcp),
      ) :
      r.ip_protocol != "-1" && !contains([5432, 6379, 8123, 9000], r.from_port)
    ])
    error_message = "MCP must not be able to reach Postgres, Redis or ClickHouse."
  }

  assert {
    condition     = strcontains(local.mcp_values, "securityGroupIds: [\"sg-0123456789abcdef0\"]")
    error_message = "The chart's mcp block carries the security group id."
  }

  assert {
    condition     = strcontains(local.mcp_values, "port: 8200")
    error_message = "The chart's mcp port is pinned to the one the group opens."
  }

  assert {
    condition     = contains(helm_release.traceroot.values, local.mcp_values)
    error_message = "The mcp values reach the Helm release."
  }

  assert {
    condition     = output.mcp_security_group_id == "sg-0123456789abcdef0"
    error_message = "mcp_security_group_id is the group's id."
  }
}

run "old_chart_fails" {
  command = plan

  variables {
    mcp_network_isolation        = true
    traceroot_helm_chart_version = "1.2.2"
  }

  expect_failures = [helm_release.traceroot]
}

run "needs_mcp_deployed" {
  command = plan

  variables {
    mcp_network_isolation = true
    mcp_domain            = ""
  }

  expect_failures = [helm_release.traceroot]
}
