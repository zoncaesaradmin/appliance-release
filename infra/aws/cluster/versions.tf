terraform {
  required_version = ">= 1.10.0, < 2.0.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  backend "s3" {}
}

provider "aws" {
  region              = var.regional.region
  allowed_account_ids = [var.regional.account_id]
  default_tags {
    tags = { ZonEnvironment = var.regional.environment, ZonCluster = var.config.name, ManagedBy = "zon-terraform" }
  }
}
