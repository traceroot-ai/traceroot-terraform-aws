# deploy/terraform/aws/rds.tf

resource "random_password" "postgres" {
  length  = 32
  special = false # Avoid bash parsing issues
}

resource "aws_db_subnet_group" "postgres" {
  name       = "${var.name}-postgres"
  subnet_ids = module.vpc.private_subnets
  tags       = local.tags
}

locals {
  # Sources allowed to reach Postgres and Redis (elasticache.tf uses these too).
  # They stay in each SG's inline ingress block, so a flip is an in-place rule
  # change. Don't add standalone rule resources to these SGs: the inline block
  # owns the rule set and would remove them.
  database_ingress_cidr_blocks = var.restrict_database_ingress_to_cluster ? [] : [var.vpc_cidr]
  database_ingress_security_group_ids = concat(
    var.restrict_database_ingress_to_cluster ? [module.eks.cluster_primary_security_group_id] : [],
    var.database_additional_ingress_security_group_ids,
  )
}

resource "aws_security_group" "postgres" {
  name_prefix = "${var.name}-postgres-"
  vpc_id      = module.vpc.vpc_id

  ingress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    cidr_blocks     = local.database_ingress_cidr_blocks
    security_groups = local.database_ingress_security_group_ids
  }

  tags = local.tags
}

resource "aws_rds_cluster" "postgres" {
  cluster_identifier = "${var.name}-postgres"
  engine             = "aurora-postgresql"
  engine_mode        = "provisioned"
  engine_version     = "17.7"
  database_name      = "traceroot"
  master_username    = "traceroot"
  master_password    = random_password.postgres.result

  db_subnet_group_name   = aws_db_subnet_group.postgres.name
  vpc_security_group_ids = [aws_security_group.postgres.id]

  storage_encrypted       = true
  backup_retention_period = 7
  skip_final_snapshot     = true # Simple for now

  serverlessv2_scaling_configuration {
    min_capacity = var.postgres_min_capacity
    max_capacity = var.postgres_max_capacity
  }

  # AWS auto-applies minor version upgrades; don't let Terraform revert them.
  lifecycle {
    ignore_changes = [engine_version]
  }

  tags = local.tags
}

resource "aws_rds_cluster_instance" "postgres" {
  identifier         = "${var.name}-postgres-1"
  cluster_identifier = aws_rds_cluster.postgres.id
  instance_class     = "db.serverless"
  engine             = aws_rds_cluster.postgres.engine
  engine_version     = aws_rds_cluster.postgres.engine_version

  lifecycle {
    ignore_changes = [engine_version]
  }

  tags = local.tags
}
