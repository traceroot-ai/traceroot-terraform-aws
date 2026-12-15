# Who may reach Postgres (5432) and Redis (6379). Plans only, against mocked
# providers: no AWS credentials needed and nothing is created.
#
#   terraform init -backend=false && terraform test

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b"]
    }
  }

  # IAM roles and policies are planned from these documents; the provider
  # rejects the mock's default random string as a policy.
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

mock_provider "random" {}
mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "tls" {}
mock_provider "null" {}
mock_provider "time" {}
mock_provider "cloudinit" {}

# The EKS module's own graph is too deep to mock resource by resource, so stand
# in for its outputs. cluster_primary_security_group_id gets a known ID so the
# rules can be compared against it.
override_module {
  target = module.eks
  outputs = {
    cluster_name                       = "traceroot-test"
    cluster_endpoint                   = "https://example.eks.amazonaws.com"
    cluster_certificate_authority_data = "dGVzdA=="
    cluster_primary_security_group_id  = "sg-0c1u5te7"
    oidc_provider                      = "oidc.eks.us-east-1.amazonaws.com/id/TEST"
    oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/TEST"
    fargate_profiles                   = {}
  }
}

variables {
  name      = "traceroot-test"
  vpc_cidr  = "10.0.0.0/16"
  image_tag = "sha-0000000"
}

run "default_allows_the_whole_vpc" {
  command = plan

  assert {
    condition     = one(aws_security_group.postgres.ingress).cidr_blocks == tolist(["10.0.0.0/16"])
    error_message = "By default Postgres must accept vpc_cidr."
  }

  assert {
    condition     = length(one(aws_security_group.postgres.ingress).security_groups) == 0
    error_message = "By default Postgres must not add security group sources."
  }

  assert {
    condition     = one(aws_security_group.redis.ingress).cidr_blocks == tolist(["10.0.0.0/16"])
    error_message = "By default Redis must accept vpc_cidr."
  }

  assert {
    condition     = length(one(aws_security_group.redis.ingress).security_groups) == 0
    error_message = "By default Redis must not add security group sources."
  }
}

run "restricted_allows_only_the_cluster_security_group" {
  command = plan

  variables {
    restrict_database_ingress_to_cluster = true
  }

  assert {
    condition     = length(one(aws_security_group.postgres.ingress).cidr_blocks) == 0
    error_message = "Restricted Postgres must not accept any CIDR."
  }

  assert {
    condition     = one(aws_security_group.postgres.ingress).security_groups == toset(["sg-0c1u5te7"])
    error_message = "Restricted Postgres must accept only the cluster primary security group."
  }

  assert {
    condition     = length(one(aws_security_group.redis.ingress).cidr_blocks) == 0
    error_message = "Restricted Redis must not accept any CIDR."
  }

  assert {
    condition     = one(aws_security_group.redis.ingress).security_groups == toset(["sg-0c1u5te7"])
    error_message = "Restricted Redis must accept only the cluster primary security group."
  }
}

run "restricted_with_additional_security_groups" {
  command = plan

  variables {
    restrict_database_ingress_to_cluster           = true
    database_additional_ingress_security_group_ids = ["sg-0ba5710b"]
  }

  assert {
    condition     = one(aws_security_group.postgres.ingress).security_groups == toset(["sg-0c1u5te7", "sg-0ba5710b"])
    error_message = "Postgres must accept the cluster security group and the additional ones."
  }

  assert {
    condition     = one(aws_security_group.redis.ingress).security_groups == toset(["sg-0c1u5te7", "sg-0ba5710b"])
    error_message = "Redis must accept the cluster security group and the additional ones."
  }

  assert {
    condition     = length(one(aws_security_group.postgres.ingress).cidr_blocks) == 0 && length(one(aws_security_group.redis.ingress).cidr_blocks) == 0
    error_message = "Additional security groups must not reopen vpc_cidr."
  }
}

run "default_with_additional_security_groups" {
  command = plan

  variables {
    database_additional_ingress_security_group_ids = ["sg-0ba5710b"]
  }

  assert {
    condition     = one(aws_security_group.postgres.ingress).cidr_blocks == tolist(["10.0.0.0/16"]) && one(aws_security_group.postgres.ingress).security_groups == toset(["sg-0ba5710b"])
    error_message = "Without the restriction, Postgres must keep vpc_cidr and add the extra security group."
  }
}

run "rejects_a_non_security_group_id" {
  command = plan

  variables {
    database_additional_ingress_security_group_ids = ["10.0.0.5/32"]
  }

  expect_failures = [var.database_additional_ingress_security_group_ids]
}
