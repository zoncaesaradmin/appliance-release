variable "config" {
  description = "Non-secret regional configuration from the devhost role config."
  type = object({
    name       = string
    account_id = string
    region     = string
    vpc_cidr   = string
    zones = map(object({
      public_cidr  = string
      private_cidr = string
      ipv6_index   = number
    }))
    management_az_id        = string
    release_bucket          = string
    report_bucket           = string
    backup_bucket           = string
    certificate_arn         = string
    additional_certificates = optional(set(string), [])
    trust_store_arn         = string
    cloudflare_ipv6_cidrs   = set(string)
    cloudflare_ipv4_cidrs   = optional(set(string), [])
    ip_address_type         = optional(string, "dualstack-without-public-ipv4")
    idle_timeout            = optional(number, 300)
    egress                  = optional(string, "none")
  })
  validation {
    condition = (
      can(regex("^[a-z][a-z0-9-]{0,19}$", var.config.name)) &&
      can(regex("^[0-9]{12}$", var.config.account_id)) &&
      var.config.region == "ap-south-1" &&
      length(var.config.zones) == 3 &&
      contains(keys(var.config.zones), var.config.management_az_id) &&
      length(distinct([for zone in values(var.config.zones) : zone.ipv6_index])) == 3 &&
      alltrue([for zone in values(var.config.zones) : zone.ipv6_index >= 0 && zone.ipv6_index < 256]) &&
      length(distinct([var.config.release_bucket, var.config.report_bucket, var.config.backup_bucket])) == 3 &&
      contains(["dualstack-without-public-ipv4", "dualstack"], var.config.ip_address_type) &&
      contains(["none", "nat-per-az"], var.config.egress) &&
      length(var.config.cloudflare_ipv6_cidrs) > 0 &&
      alltrue([for cidr in var.config.cloudflare_ipv6_cidrs : can(cidrhost(cidr, 0)) && strcontains(cidr, ":") && cidr != "::/0"]) &&
      (var.config.ip_address_type == "dualstack" ? length(var.config.cloudflare_ipv4_cidrs) > 0 : length(var.config.cloudflare_ipv4_cidrs) == 0) &&
      alltrue([for cidr in var.config.cloudflare_ipv4_cidrs : can(cidrhost(cidr, 0)) && !strcontains(cidr, ":") && cidr != "0.0.0.0/0"]) &&
      startswith(var.config.certificate_arn, "arn:aws:acm:${var.config.region}:${var.config.account_id}:certificate/") &&
      alltrue([for arn in var.config.additional_certificates : startswith(arn, "arn:aws:acm:${var.config.region}:${var.config.account_id}:certificate/")]) &&
      startswith(var.config.trust_store_arn, "arn:aws:elasticloadbalancing:${var.config.region}:${var.config.account_id}:truststore/") &&
      var.config.idle_timeout >= 60 && var.config.idle_timeout <= 4000
    )
    error_message = "Use the approved Mumbai account, three distinct AZ IDs/IPv6 indices, private distinct buckets, scoped Cloudflare CIDRs and regional ACM and mTLS trust store ARNs."
  }
}
