output "regional_receipt" {
  value = {
    schema_version  = 1
    account_id      = var.config.account_id
    region          = var.config.region
    environment     = var.config.name
    vpc_id          = aws_vpc.zon.id
    private_subnets = { for zone, subnet in aws_subnet.private : zone => subnet.id }
    alb_dns_name    = aws_lb.regional.dns_name
    listener_arn    = aws_lb_listener.https.arn
    alb_sg          = aws_security_group.alb.id
    eice_id         = aws_ec2_instance_connect_endpoint.management.id
    eice_sg         = aws_security_group.eice.id
    s3_prefix_list  = aws_vpc_endpoint.s3.prefix_list_id
    release_bucket  = aws_s3_bucket.storage["release"].id
    report_bucket   = aws_s3_bucket.storage["reports"].id
    backup_bucket   = aws_s3_bucket.storage["backups"].id
    egress          = var.config.egress
  }
}
