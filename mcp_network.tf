# deploy/terraform/aws/mcp_network.tf
# Own security group for the hosted MCP server's pods (mcp_network_isolation).
#
# Every pod runs on Fargate with the EKS cluster security group, which lets each
# pod reach every other one and everything the VPC CIDR is allowed into
# (Postgres, Redis, ClickHouse). The chart's SecurityGroupPolicy gives the MCP
# pods this group INSTEAD of the cluster group, so it has to carry everything a
# Fargate pod needs to run, and nothing more:
#   - DNS to CoreDNS, which has the cluster group;
#   - rest and web, the only services the MCP server calls;
#   - the control plane (443 out, kubelet 10250 in), whose ENIs carry the cluster group;
#   - HTTPS to anywhere: image pulls from ECR through the NAT gateway (no ECR VPC
#     endpoints), plus the server's own outbound webhooks and telemetry;
#   - its own port from the cluster group, for the probes.
# The cluster group only admits itself, so each path into it also needs a rule there.
#
# Every rule is its own resource, never an inline block: the AWS Load Balancer
# Controller adds an ingress rule from its backend security group to this group,
# and inline rules would make Terraform remove it on every apply. No
# kubernetes.io/cluster tag either: the pods carry this one group, so the
# controller does not need one tagged.
#
# The cluster-group rules open a port to the MCP group on every pod that has the
# cluster group, not just the one service: whatever else listens on 53, 443,
# rest's or web's port is reachable from MCP too.

locals {
  mcp_isolated = local.mcp_enabled && var.mcp_network_isolation

  # Out of the MCP pods. The peer is the cluster security group unless cidr is set.
  mcp_egress_rules = {
    dns_udp       = { port = 53, protocol = "udp", cidr = null, description = "DNS to CoreDNS" }
    dns_tcp       = { port = 53, protocol = "tcp", cidr = null, description = "DNS to CoreDNS" }
    rest          = { port = local.rest_port, protocol = "tcp", cidr = null, description = "rest" }
    web           = { port = local.web_port, protocol = "tcp", cidr = null, description = "web" }
    control_plane = { port = 443, protocol = "tcp", cidr = null, description = "Kubernetes API (control plane ENIs)" }
    https         = { port = 443, protocol = "tcp", cidr = "0.0.0.0/0", description = "HTTPS out: ECR image pulls via NAT, webhooks, telemetry" }
  }

  # Into the MCP pods, from the cluster security group. The load balancer's rule is
  # added by its controller, not here.
  mcp_ingress_rules = {
    probes  = { port = local.mcp_port, protocol = "tcp", description = "MCP port: kubelet probes" }
    kubelet = { port = 10250, protocol = "tcp", description = "kubelet API from the control plane (logs, exec)" }
  }

  # Into the cluster security group, from the MCP pods: the far side of each
  # egress rule above that targets it.
  cluster_from_mcp_rules = {
    for k, r in local.mcp_egress_rules : k => r if r.cidr == null
  }
}

resource "aws_security_group" "mcp" {
  count = local.mcp_isolated ? 1 : 0

  name_prefix = "${var.name}-mcp-pods-"
  description = "Hosted MCP server pods: rest, web, DNS, control plane and HTTPS out only"
  vpc_id      = module.vpc.vpc_id

  tags = merge(local.tags, {
    Name = "${var.name}-mcp-pods"
  })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_egress_rule" "mcp" {
  for_each = { for k, r in local.mcp_egress_rules : k => r if local.mcp_isolated }

  security_group_id            = aws_security_group.mcp[0].id
  description                  = each.value.description
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.port
  to_port                      = each.value.port
  cidr_ipv4                    = each.value.cidr
  referenced_security_group_id = each.value.cidr == null ? module.eks.cluster_primary_security_group_id : null

  tags = local.tags
}

resource "aws_vpc_security_group_ingress_rule" "mcp" {
  for_each = { for k, r in local.mcp_ingress_rules : k => r if local.mcp_isolated }

  security_group_id            = aws_security_group.mcp[0].id
  description                  = each.value.description
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.port
  to_port                      = each.value.port
  referenced_security_group_id = module.eks.cluster_primary_security_group_id

  tags = local.tags
}

# On the cluster security group, which EKS creates and this module does not own:
# standalone rules only.
resource "aws_vpc_security_group_ingress_rule" "cluster_from_mcp" {
  for_each = { for k, r in local.cluster_from_mcp_rules : k => r if local.mcp_isolated }

  security_group_id            = module.eks.cluster_primary_security_group_id
  description                  = "From the MCP pods: ${each.value.description}"
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.port
  to_port                      = each.value.port
  referenced_security_group_id = aws_security_group.mcp[0].id

  tags = local.tags
}
