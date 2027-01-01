mock_provider "aws" {
  mock_data "aws_ami" {
    defaults = { root_device_name = "/dev/sda1" }
  }
  mock_data "aws_ec2_instance_type" {
    defaults = { supported_architectures = ["x86_64"], default_vcpus = 2, memory_size = 2048, hypervisor = "nitro", ebs_nvme_support = "required" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:ap-south-1:123456789012:targetgroup/first/abcd1234" }
  }
  mock_resource "aws_iam_instance_profile" {
    defaults = { arn = "arn:aws:iam::123456789012:instance-profile/first-runner" }
  }
}

variables {
  regional = {
    schema_version  = 1
    account_id      = "123456789012"
    region          = "ap-south-1"
    environment     = "zon-qual"
    vpc_id          = "vpc-00000000000000001"
    private_subnets = { aps1-az1 = "subnet-00000000000000001", aps1-az2 = "subnet-00000000000000002", aps1-az3 = "subnet-00000000000000003" }
    alb_dns_name    = "example.ap-south-1.elb.amazonaws.com"
    listener_arn    = "arn:aws:elasticloadbalancing:ap-south-1:123456789012:listener/app/example/abcd/1234"
    alb_sg          = "sg-00000000000000001"
    eice_id         = "eice-00000000000000001"
    eice_sg         = "sg-00000000000000002"
    s3_prefix_list  = "pl-00000000000000001"
    release_bucket  = "zon-qual-releases-example"
    report_bucket   = "zon-qual-reports-example"
    backup_bucket   = "zon-qual-backups-example"
    egress          = "none"
  }
  config = {
    name                = "first"
    architecture        = "amd64"
    node_ami_id         = "ami-00000000000000001"
    runner_ami_id       = "ami-00000000000000002"
    node_ssh_key_name   = "node-qualification"
    runner_ssh_key_name = "runner-qualification"
    nodes = {
      zon-1 = { az_id = "aps1-az1", instance_type = "t3.small", root_gib = 32, data_gib = 64, blob_gib = 32 }
      zon-2 = { az_id = "aps1-az2", instance_type = "t3.small", root_gib = 32, data_gib = 64, blob_gib = 32 }
      zon-3 = { az_id = "aps1-az3", instance_type = "t3.small", root_gib = 32, data_gib = 64, blob_gib = 32 }
    }
    bootstrap_slot       = "zon-1"
    app_hostname         = "first.example.test"
    hostnames            = ["first.example.test", "channels.first.example.test"]
    listener_priority    = 100
    runner_az_id         = "aps1-az1"
    runner_instance_type = "m6i.large"
    runner_disk_gib      = 40
  }
}

override_data {
  target = data.aws_ami.node
  values = { id = "ami-00000000000000001", root_device_name = "/dev/sda1" }
}
override_data {
  target = data.aws_ami.runner
  values = { id = "ami-00000000000000002", root_device_name = "/dev/sda1" }
}
override_data {
  target = data.aws_subnet.private["aps1-az1"]
  values = { availability_zone = "ap-south-1a", availability_zone_id = "aps1-az1", vpc_id = "vpc-00000000000000001" }
}
override_data {
  target = data.aws_subnet.private["aps1-az2"]
  values = { availability_zone = "ap-south-1b", availability_zone_id = "aps1-az2", vpc_id = "vpc-00000000000000001" }
}
override_data {
  target = data.aws_subnet.private["aps1-az3"]
  values = { availability_zone = "ap-south-1c", availability_zone_id = "aps1-az3", vpc_id = "vpc-00000000000000001" }
}

run "private_cluster" {
  command = plan
  assert {
    condition     = length(aws_instance.node) == 3 && length(aws_ebs_volume.data) == 3 && length(aws_ebs_volume.blob) == 3
    error_message = "Each stable node needs two separately retained EBS volumes."
  }
  assert {
    condition     = alltrue([for node in aws_instance.node : !node.associate_public_ip_address && node.disable_api_termination && node.metadata_options[0].http_tokens == "required" && !node.root_block_device[0].delete_on_termination])
    error_message = "Nodes must have private addresses, IMDSv2 and retained encrypted root storage."
  }
  assert {
    condition     = aws_lb_target_group.cluster.protocol == "HTTPS" && aws_lb_target_group.cluster.health_check[0].port == "8444" && aws_lb_target_group.cluster.health_check[0].matcher == "200"
    error_message = "ALB must send encrypted application traffic to a dedicated local readiness gate."
  }
  assert {
    condition     = length(aws_lb_target_group_attachment.node) == 3 && aws_lb_listener_rule.hostnames.priority == 100 && length(aws_vpc_security_group_egress_rule.node_external_https) == 0
    error_message = "Route this cluster by its own listener rule, with no general default egress."
  }
  assert {
    condition     = aws_launch_template.runner.network_interfaces[0].associate_public_ip_address == "false" && aws_launch_template.runner.metadata_options[0].http_tokens == "required"
    error_message = "Launch the ephemeral runner privately with IMDSv2."
  }
}

run "non_nvme_member_rejected" {
  command = plan
  override_data {
    target = data.aws_ec2_instance_type.node["zon-1"]
    values = { hypervisor = "xen", ebs_nvme_support = "unsupported" }
  }
  expect_failures = [aws_instance.node["zon-1"]]
}

run "duplicate_az_rejected" {
  command = plan
  variables {
    config = merge(var.config, { nodes = merge(var.config.nodes, { zon-3 = merge(var.config.nodes.zon-3, { az_id = "aps1-az2" }) }) })
  }
  expect_failures = [var.config]
}

run "below_minimum_memory_rejected" {
  command = plan
  variables {
    config = merge(var.config, { nodes = merge(var.config.nodes, { zon-1 = merge(var.config.nodes.zon-1, { instance_type = "t3.micro" }) }) })
  }
  override_data {
    target = data.aws_ec2_instance_type.node["zon-1"]
    values = { memory_size = 1024 }
  }
  expect_failures = [aws_instance.node["zon-1"]]
}

run "resize_baseline" {
  command = apply
}

run "resize_one_member_in_place" {
  command = plan
  variables {
    config = merge(var.config, { nodes = merge(var.config.nodes, { zon-1 = merge(var.config.nodes.zon-1, { instance_type = "t3.medium" }) }) })
  }
  override_data {
    target = data.aws_ec2_instance_type.node["zon-1"]
    values = { supported_architectures = ["x86_64"], default_vcpus = 2, memory_size = 4096, hypervisor = "nitro", ebs_nvme_support = "required" }
  }
  assert {
    condition     = aws_instance.node["zon-1"].instance_type == "t3.medium" && aws_instance.node["zon-2"].instance_type == "t3.small" && aws_instance.node["zon-3"].instance_type == "t3.small"
    error_message = "Resize only the selected member."
  }
  assert {
    condition     = output.cluster_receipt.nodes == run.resize_baseline.cluster_receipt.nodes
    error_message = "Resizing must preserve each EC2 member ID, private IP, AZ and both retained volume IDs."
  }
  assert {
    condition     = alltrue([for slot, attachment in aws_lb_target_group_attachment.node : attachment.target_id == run.resize_baseline.cluster_receipt.nodes[slot].instance_id])
    error_message = "Keep every member registered in the existing ALB target group."
  }
}
