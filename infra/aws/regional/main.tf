data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

locals {
  zones         = var.config.zones
  buckets       = { release = var.config.release_bucket, reports = var.config.report_bucket, backups = var.config.backup_bucket }
  nat_zones     = var.config.egress == "nat-per-az" ? local.zones : {}
  private_cidrs = [for zone in values(local.zones) : zone.private_cidr]
}

resource "aws_vpc" "zon" {
  cidr_block                       = var.config.vpc_cidr
  assign_generated_ipv6_cidr_block = true
  enable_dns_support               = true
  enable_dns_hostnames             = true
  tags                             = { Name = var.config.name }
  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = alltrue([for zone in keys(local.zones) : contains(data.aws_availability_zones.available.zone_ids, zone)])
      error_message = "All three AZ IDs must be available in this account and region."
    }
  }
}

resource "aws_internet_gateway" "public" {
  vpc_id = aws_vpc.zon.id
  tags   = { Name = "${var.config.name}-public" }
}

resource "aws_subnet" "public" {
  for_each                        = local.zones
  vpc_id                          = aws_vpc.zon.id
  availability_zone_id            = each.key
  cidr_block                      = each.value.public_cidr
  ipv6_cidr_block                 = cidrsubnet(aws_vpc.zon.ipv6_cidr_block, 8, each.value.ipv6_index)
  map_public_ip_on_launch         = false
  assign_ipv6_address_on_creation = false
  tags                            = { Name = "${var.config.name}-${each.key}-alb" }
}

resource "aws_subnet" "private" {
  for_each                = local.zones
  vpc_id                  = aws_vpc.zon.id
  availability_zone_id    = each.key
  cidr_block              = each.value.private_cidr
  map_public_ip_on_launch = false
  tags                    = { Name = "${var.config.name}-${each.key}-private" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.zon.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.public.id
  }
  route {
    ipv6_cidr_block = "::/0"
    gateway_id      = aws_internet_gateway.public.id
  }
}

resource "aws_route_table_association" "public" {
  for_each       = aws_subnet.public
  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "private" {
  for_each = local.zones
  vpc_id   = aws_vpc.zon.id
  tags     = { Name = "${var.config.name}-${each.key}-private" }
}

resource "aws_route_table_association" "private" {
  for_each       = aws_subnet.private
  subnet_id      = each.value.id
  route_table_id = aws_route_table.private[each.key].id
}

# Optional explicit egress for selected external integrations. Each AZ has its
# own NAT when chosen; the default S3-only network has no NAT resources.
resource "aws_eip" "nat" {
  for_each = local.nat_zones
  domain   = "vpc"
}

resource "aws_nat_gateway" "outbound" {
  for_each      = local.nat_zones
  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id
  depends_on    = [aws_internet_gateway.public]
}

resource "aws_route" "private_egress" {
  for_each               = aws_nat_gateway.outbound
  route_table_id         = aws_route_table.private[each.key].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = each.value.id
}

resource "aws_s3_bucket" "storage" {
  for_each      = local.buckets
  bucket        = each.value
  force_destroy = false
  lifecycle { prevent_destroy = true }
}

resource "aws_s3_bucket_public_access_block" "storage" {
  for_each                = aws_s3_bucket.storage
  bucket                  = each.value.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "storage" {
  for_each = aws_s3_bucket.storage
  bucket   = each.value.id
  rule { object_ownership = "BucketOwnerEnforced" }
}

resource "aws_s3_bucket_versioning" "storage" {
  for_each = aws_s3_bucket.storage
  bucket   = each.value.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "storage" {
  for_each = aws_s3_bucket.storage
  bucket   = each.value.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_policy" "storage" {
  for_each = aws_s3_bucket.storage
  bucket   = each.value.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([{
      Sid       = "RequireTLS", Effect = "Deny", Principal = "*", Action = "s3:*",
      Resource  = [each.value.arn, "${each.value.arn}/*"],
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
      }, {
      Sid       = "RequireConditionalJobWrite", Effect = "Deny", Principal = "*", Action = "s3:PutObject",
      Resource  = "${each.value.arn}/clusters/*",
      Condition = { Null = { "s3:if-none-match" = "true" } }
      }], each.key == "reports" ? [{
      Sid    = "ALBAccessLogs", Effect = "Allow", Principal = { Service = "logdelivery.elasticloadbalancing.amazonaws.com" },
      Action = "s3:PutObject", Resource = "${each.value.arn}/alb/AWSLogs/${var.config.account_id}/*"
      }] : [], each.key == "reports" ? [{
      Sid       = "RequireConditionalLeaseDelete", Effect = "Deny", Principal = "*", Action = "s3:DeleteObject",
      Resource  = "${each.value.arn}/clusters/*/leases/*",
      Condition = { Null = { "s3:if-match" = "true" } }
    }] : [])
  })
  depends_on = [aws_s3_bucket_public_access_block.storage]
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.zon.id
  service_name      = "com.amazonaws.${var.config.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [for table in aws_route_table.private : table.id]
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow", Principal = "*",
      Action   = ["s3:GetObject", "s3:GetObjectVersion"],
      Resource = flatten([for bucket in aws_s3_bucket.storage : [bucket.arn, "${bucket.arn}/*"]])
    }]
  })
}

resource "aws_security_group" "alb" {
  name_prefix = "${var.config.name}-alb-"
  vpc_id      = aws_vpc.zon.id
}

resource "aws_vpc_security_group_ingress_rule" "cloudflare_ipv6" {
  for_each          = var.config.cloudflare_ipv6_cidrs
  security_group_id = aws_security_group.alb.id
  cidr_ipv6         = each.value
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "cloudflare_ipv4" {
  for_each          = var.config.cloudflare_ipv4_cidrs
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "alb_targets" {
  for_each          = toset(local.private_cidrs)
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "alb_health" {
  for_each          = toset(local.private_cidrs)
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 8444
  to_port           = 8444
}

resource "aws_lb" "regional" {
  name                       = "${var.config.name}-alb"
  internal                   = false
  load_balancer_type         = "application"
  ip_address_type            = var.config.ip_address_type
  subnets                    = [for subnet in aws_subnet.public : subnet.id]
  security_groups            = [aws_security_group.alb.id]
  preserve_host_header       = true
  drop_invalid_header_fields = true
  enable_deletion_protection = true
  idle_timeout               = var.config.idle_timeout
  access_logs {
    bucket  = aws_s3_bucket.storage["reports"].id
    prefix  = "alb"
    enabled = true
  }
  depends_on = [aws_s3_bucket_policy.storage]
  lifecycle { prevent_destroy = true }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.regional.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.config.certificate_arn
  mutual_authentication {
    mode                             = "verify"
    trust_store_arn                  = var.config.trust_store_arn
    ignore_client_certificate_expiry = false
  }
  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      status_code  = "404"
      message_body = "Unknown host"
    }
  }
}

resource "aws_lb_listener_certificate" "additional" {
  for_each        = var.config.additional_certificates
  listener_arn    = aws_lb_listener.https.arn
  certificate_arn = each.value
}

resource "aws_security_group" "eice" {
  name_prefix = "${var.config.name}-eice-"
  vpc_id      = aws_vpc.zon.id
}

resource "aws_vpc_security_group_egress_rule" "eice_ssh" {
  for_each          = toset(local.private_cidrs)
  security_group_id = aws_security_group.eice.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_ec2_instance_connect_endpoint" "management" {
  subnet_id          = aws_subnet.private[var.config.management_az_id].id
  security_group_ids = [aws_security_group.eice.id]
  preserve_client_ip = false
  tags               = { Name = "${var.config.name}-management" }
}
