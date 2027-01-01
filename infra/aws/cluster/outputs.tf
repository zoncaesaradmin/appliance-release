output "cluster_receipt" {
  value = {
    schema_version          = 1
    account_id              = var.regional.account_id
    region                  = var.regional.region
    environment             = var.regional.environment
    cluster_id              = var.config.name
    bootstrap_slot          = var.config.bootstrap_slot
    architecture            = var.config.architecture
    app_hostname            = var.config.app_hostname
    hostnames               = sort(tolist(var.config.hostnames))
    alb_dns_name            = var.regional.alb_dns_name
    listener_arn            = var.regional.listener_arn
    listener_rule_arn       = aws_lb_listener_rule.hostnames.arn
    eice_id                 = var.regional.eice_id
    vpc_id                  = var.regional.vpc_id
    private_subnets         = var.regional.private_subnets
    runner_az_id            = var.config.runner_az_id
    release_bucket          = var.regional.release_bucket
    report_bucket           = var.regional.report_bucket
    backup_bucket           = var.regional.backup_bucket
    target_group_arn        = aws_lb_target_group.cluster.arn
    runner_template_id      = aws_launch_template.runner.id
    runner_template_version = aws_launch_template.runner.latest_version
    nodes = { for slot, node in aws_instance.node : slot => {
      instance_id = node.id
      private_ip  = node.private_ip
      az_id       = var.config.nodes[slot].az_id
      data_volume = aws_ebs_volume.data[slot].id
      blob_volume = aws_ebs_volume.blob[slot].id
      ssh_user    = "ubuntu"
    } }
  }
  depends_on = [aws_volume_attachment.data, aws_volume_attachment.blob, aws_lb_target_group_attachment.node]
}
