data "aws_ami" "node" {
  owners = [var.regional.account_id, "099720109477"]
  filter {
    name   = "image-id"
    values = [var.config.node_ami_id]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

data "aws_ami" "runner" {
  owners = [var.regional.account_id]
  filter {
    name   = "image-id"
    values = [var.config.runner_ami_id]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

data "aws_ec2_instance_type" "node" {
  for_each      = var.config.nodes
  instance_type = each.value.instance_type
}

data "aws_ec2_instance_type" "runner" {
  instance_type = var.config.runner_instance_type
}

data "aws_subnet" "private" {
  for_each = var.regional.private_subnets
  id       = each.value
}

resource "aws_security_group" "node" {
  name_prefix = "${var.config.name}-node-"
  vpc_id      = var.regional.vpc_id
}

resource "aws_security_group" "runner" {
  name_prefix = "${var.config.name}-runner-"
  vpc_id      = var.regional.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "peer" {
  security_group_id            = aws_security_group.node.id
  referenced_security_group_id = aws_security_group.node.id
  ip_protocol                  = "-1"
}

resource "aws_vpc_security_group_egress_rule" "peer" {
  security_group_id            = aws_security_group.node.id
  referenced_security_group_id = aws_security_group.node.id
  ip_protocol                  = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "alb" {
  for_each                     = toset(["443", "8444"])
  security_group_id            = aws_security_group.node.id
  referenced_security_group_id = var.regional.alb_sg
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.value)
  to_port                      = tonumber(each.value)
}

resource "aws_vpc_security_group_ingress_rule" "node_ssh" {
  for_each                     = { runner = aws_security_group.runner.id, eice = var.regional.eice_sg }
  security_group_id            = aws_security_group.node.id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
}

resource "aws_vpc_security_group_ingress_rule" "runner_ssh" {
  security_group_id            = aws_security_group.runner.id
  referenced_security_group_id = var.regional.eice_sg
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
}

resource "aws_vpc_security_group_egress_rule" "runner_to_nodes" {
  for_each                     = toset(["22", "443", "8444"])
  security_group_id            = aws_security_group.runner.id
  referenced_security_group_id = aws_security_group.node.id
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.value)
  to_port                      = tonumber(each.value)
}

resource "aws_vpc_security_group_egress_rule" "runner_s3" {
  security_group_id = aws_security_group.runner.id
  prefix_list_id    = var.regional.s3_prefix_list
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "node_s3" {
  security_group_id = aws_security_group.node.id
  prefix_list_id    = var.regional.s3_prefix_list
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "node_external_https" {
  count             = var.regional.egress == "nat-per-az" ? 1 : 0
  security_group_id = aws_security_group.node.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_ebs_volume" "data" {
  for_each          = var.config.nodes
  availability_zone = data.aws_subnet.private[each.value.az_id].availability_zone
  encrypted         = true
  type              = "gp3"
  size              = each.value.data_gib
  tags              = { Name = "${var.config.name}-${each.key}-data", ZonSlot = each.key }
  lifecycle { prevent_destroy = true }
}

resource "aws_ebs_volume" "blob" {
  for_each          = var.config.nodes
  availability_zone = data.aws_subnet.private[each.value.az_id].availability_zone
  encrypted         = true
  type              = "gp3"
  size              = each.value.blob_gib
  tags              = { Name = "${var.config.name}-${each.key}-blob", ZonSlot = each.key }
  lifecycle { prevent_destroy = true }
}

resource "aws_instance" "node" {
  for_each                    = var.config.nodes
  ami                         = data.aws_ami.node.id
  instance_type               = each.value.instance_type
  subnet_id                   = var.regional.private_subnets[each.value.az_id]
  associate_public_ip_address = false
  disable_api_termination     = true
  key_name                    = var.config.node_ssh_key_name
  vpc_security_group_ids      = [aws_security_group.node.id]
  user_data = templatefile("${path.module}/node-init.sh.tftpl", {
    data_volume   = aws_ebs_volume.data[each.key].id
    blob_volume   = aws_ebs_volume.blob[each.key].id
    app_host      = var.config.app_hostname
    health_script = base64encode(file("${path.module}/node-health.py"))
    disk_script   = base64encode(file("${path.module}/node-disks.sh"))
  })
  user_data_replace_on_change = false
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  root_block_device {
    volume_type           = "gp3"
    volume_size           = each.value.root_gib
    encrypted             = true
    delete_on_termination = false
  }
  tags = { Name = "${var.config.name}-${each.key}", ZonSlot = each.key }
  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = data.aws_subnet.private[each.value.az_id].availability_zone_id == each.value.az_id && data.aws_subnet.private[each.value.az_id].vpc_id == var.regional.vpc_id && contains(data.aws_ec2_instance_type.node[each.key].supported_architectures, "x86_64") && data.aws_ec2_instance_type.node[each.key].hypervisor == "nitro" && data.aws_ec2_instance_type.node[each.key].ebs_nvme_support == "required" && data.aws_ec2_instance_type.node[each.key].default_vcpus >= 2 && data.aws_ec2_instance_type.node[each.key].memory_size >= 2048
      error_message = "Each slot needs a regional AZ subnet, AMD64 Nitro with NVMe EBS, at least two vCPUs and nominal 2 GiB memory for initial qualification."
    }
  }
}

resource "aws_volume_attachment" "data" {
  for_each    = aws_instance.node
  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.data[each.key].id
  instance_id = each.value.id
}

resource "aws_volume_attachment" "blob" {
  for_each    = aws_instance.node
  device_name = "/dev/sdg"
  volume_id   = aws_ebs_volume.blob[each.key].id
  instance_id = each.value.id
}

resource "aws_lb_target_group" "cluster" {
  name                 = "${var.config.name}-https"
  vpc_id               = var.regional.vpc_id
  port                 = 443
  protocol             = "HTTPS"
  target_type          = "instance"
  ip_address_type      = "ipv4"
  deregistration_delay = 60
  health_check {
    protocol            = "HTTP"
    port                = "8444"
    path                = "/ready"
    matcher             = "200"
    timeout             = 5
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
  lifecycle { prevent_destroy = true }
}

resource "aws_lb_target_group_attachment" "node" {
  for_each         = aws_instance.node
  target_group_arn = aws_lb_target_group.cluster.arn
  target_id        = each.value.id
  port             = 443
}

resource "aws_lb_listener_rule" "hostnames" {
  listener_arn = var.regional.listener_arn
  priority     = var.config.listener_priority
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.cluster.arn
  }
  condition {
    host_header { values = sort(tolist(var.config.hostnames)) }
  }
}

resource "aws_iam_role" "runner" {
  name_prefix = "zon-${var.config.name}-runner-"
  assume_role_policy = jsonencode({
    Version = "2012-10-17", Statement = [{ Effect = "Allow", Principal = { Service = "ec2.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy" "runner" {
  role = aws_iam_role.runner.id
  policy = jsonencode({
    Version = "2012-10-17", Statement = [
      { Effect = "Allow", Action = ["s3:GetObject", "s3:GetObjectVersion"], Resource = "arn:aws:s3:::${var.regional.release_bucket}/clusters/${var.config.name}/*" }
    ]
  })
}

resource "aws_iam_instance_profile" "runner" {
  name_prefix = "zon-${var.config.name}-runner-"
  role        = aws_iam_role.runner.name
}

resource "aws_launch_template" "runner" {
  name_prefix   = "zon-${var.config.name}-runner-"
  image_id      = data.aws_ami.runner.id
  instance_type = var.config.runner_instance_type
  key_name      = var.config.runner_ssh_key_name
  iam_instance_profile { arn = aws_iam_instance_profile.runner.arn }
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  network_interfaces {
    associate_public_ip_address = false
    security_groups             = [aws_security_group.runner.id]
    subnet_id                   = var.regional.private_subnets[var.config.runner_az_id]
    delete_on_termination       = true
  }
  block_device_mappings {
    device_name = data.aws_ami.runner.root_device_name
    ebs {
      volume_size           = var.config.runner_disk_gib
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }
  tag_specifications {
    resource_type = "instance"
    tags          = { ZonCluster = var.config.name, ZonEnvironment = var.regional.environment, ZonPurpose = "deployment-runner" }
  }
  lifecycle {
    precondition {
      condition     = contains(keys(var.regional.private_subnets), var.config.runner_az_id) && contains(data.aws_ec2_instance_type.runner.supported_architectures, "x86_64")
      error_message = "Runner needs an AMD64 instance type and a regional private subnet."
    }
  }
}
