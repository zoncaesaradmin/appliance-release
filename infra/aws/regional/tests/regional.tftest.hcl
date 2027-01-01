mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { zone_ids = ["aps1-az1", "aps1-az2", "aps1-az3"] }
  }
}

variables {
  config = {
    name       = "zon-qual"
    account_id = "123456789012"
    region     = "ap-south-1"
    vpc_cidr   = "10.40.0.0/16"
    zones = {
      aps1-az1 = { public_cidr = "10.40.0.0/24", private_cidr = "10.40.10.0/24", ipv6_index = 1 }
      aps1-az2 = { public_cidr = "10.40.1.0/24", private_cidr = "10.40.11.0/24", ipv6_index = 2 }
      aps1-az3 = { public_cidr = "10.40.2.0/24", private_cidr = "10.40.12.0/24", ipv6_index = 3 }
    }
    management_az_id      = "aps1-az1"
    release_bucket        = "zon-qual-releases-example"
    report_bucket         = "zon-qual-reports-example"
    backup_bucket         = "zon-qual-backups-example"
    certificate_arn       = "arn:aws:acm:ap-south-1:123456789012:certificate/example"
    trust_store_arn       = "arn:aws:elasticloadbalancing:ap-south-1:123456789012:truststore/example/1234"
    cloudflare_ipv6_cidrs = ["2400:cb00::/32"]
  }
}

run "three_az_private_default" {
  command = plan
  assert {
    condition     = length(aws_subnet.private) == 3 && length(aws_subnet.public) == 3 && length(aws_nat_gateway.outbound) == 0 && length(aws_route.private_egress) == 0
    error_message = "Default configuration must use three public ALB subnets and three private subnets without NAT."
  }
  assert {
    condition     = alltrue([for subnet in aws_subnet.private : !subnet.map_public_ip_on_launch]) && alltrue([for subnet in aws_subnet.public : !subnet.map_public_ip_on_launch])
    error_message = "Subnets may not automatically assign public node addresses."
  }
  assert {
    condition     = aws_lb.regional.ip_address_type == "dualstack-without-public-ipv4" && aws_lb.regional.preserve_host_header && aws_lb.regional.enable_deletion_protection
    error_message = "Shared ALB must preserve hostnames, use the selected address type and protect its lifecycle."
  }
  assert {
    condition     = aws_lb_listener.https.mutual_authentication[0].mode == "verify" && aws_lb_listener.https.default_action[0].fixed_response[0].status_code == "404"
    error_message = "Require origin authentication and reject unmatched hostnames."
  }
  assert {
    condition     = aws_vpc_endpoint.s3.vpc_endpoint_type == "Gateway" && length(aws_s3_bucket.storage) == 3 && !aws_ec2_instance_connect_endpoint.management.preserve_client_ip
    error_message = "Use a gateway endpoint, separate private buckets and scoped EICE access."
  }
}

run "explicit_egress" {
  command = plan
  variables {
    config = merge(var.config, { egress = "nat-per-az" })
  }
  assert {
    condition     = length(aws_nat_gateway.outbound) == 3 && length(aws_route.private_egress) == 3
    error_message = "Explicit external HTTPS egress must have independent AZ routes."
  }
}
