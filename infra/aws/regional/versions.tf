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
  region              = var.config.region
  allowed_account_ids = [var.config.account_id]
  default_tags {
    tags = { ZonEnvironment = var.config.name, ManagedBy = "zon-terraform" }
  }
}
