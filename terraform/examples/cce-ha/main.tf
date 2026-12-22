module "naming" {
  source = "../../modules/naming"

  project_name = var.project_name
}

locals {
  names = module.naming.all

  # The international site does not support enterprise projects.
  eps_id = var.site_type == "international" ? "0" : var.enterprise_project_id

  common_tags = merge(
    {
      "project"     = var.project_name
      "environment" = var.environment
      "managed-by"  = "terraform"
      "component"   = "litellm-gateway"
      "exposure"    = "internal"
    },
    var.tags,
  )

  # Encryption: three branches (kms / dew / disabled) resolved once here so the
  # data modules never need to know which one the operator picked.
  kms_key_id = (
    var.encryption_mode == "kms" ? try(huaweicloud_kms_key.this[0].id, null) :
    var.encryption_mode == "dew" ? var.kms_key_id :
    null
  )
  encryption_enabled = var.encryption_mode != "disabled"
}

data "huaweicloud_availability_zones" "this" {}

locals {
  # Empty az_list means: use the first (up to) three zones of the region. The
  # data layer only needs two, the CCE control plane prefers three.
  az_count = min(3, length(data.huaweicloud_availability_zones.this.names))
  azs      = length(var.az_list) > 0 ? var.az_list : slice(data.huaweicloud_availability_zones.this.names, 0, local.az_count)
}

# -----------------------------------------------------------------------------
# Naming guard: every generated name must be a valid, short-enough identifier.
# -----------------------------------------------------------------------------

check "naming" {
  assert {
    condition     = module.naming.valid
    error_message = "A resource name generated from project_name \"${var.project_name}\" is invalid or too long (longest is ${module.naming.longest} chars)."
  }
}

# -----------------------------------------------------------------------------
# Secrets: generated here, stored in CSMS, never committed or passed via -var.
# -----------------------------------------------------------------------------

resource "random_password" "database" {
  length  = 24
  special = false
}

resource "random_password" "redis" {
  length  = 24
  special = false
}

resource "random_password" "node" {
  # CCE rejects a password that mixes fewer than three character classes, and
  # only accepts a small special set. Letters+digits alone fails with
  # "Unexpected initial node password format".
  length           = 20
  min_lower        = 1
  min_upper        = 1
  min_numeric      = 1
  min_special      = 1
  override_special = "!@$%^*-_=+"
}

resource "random_password" "master_key" {
  length  = 48
  special = false
}

resource "random_password" "salt_key" {
  length  = 48
  special = false

  lifecycle {
    # LITELLM_SALT_KEY encrypts provider credentials stored in the database.
    # Replacing it makes every stored credential unreadable, so Terraform must
    # never regenerate it implicitly. A full teardown has to lift this guard
    # deliberately (see docs/troubleshooting.md "Destroying a test stack").
    prevent_destroy = true
  }
}

resource "random_password" "bastion" {
  count = var.bastion_enabled ? 1 : 0

  length  = 20
  special = false
}

resource "random_password" "grafana_admin" {
  count = var.metric_backend == "aom" ? 1 : 0

  length  = 20
  special = false
}

locals {
  master_key = "sk-${random_password.master_key.result}"
  salt_key   = "sk-${random_password.salt_key.result}"
}

# Created only when the operator chose the "kms" branch. The "dew" branch reuses
# a key owned by the security team and the "disabled" branch creates nothing.
resource "random_integer" "kms_suffix" {
  # A destroy schedules the KMS key for deletion (7-day window) and does not
  # release the alias immediately. A two-digit suffix makes a re-created test
  # stack use a fresh alias instead of reusing a key in state 4 (pending
  # deletion), which the provider cannot wait into enabled.
  count = var.encryption_mode == "kms" ? 1 : 0

  min = 10
  max = 99
}

resource "huaweicloud_kms_key" "this" {
  count = var.encryption_mode == "kms" ? 1 : 0

  key_alias         = "${local.names["kms"]}-${random_integer.kms_suffix[0].result}"
  key_description   = "Encryption key for the LiteLLM gateway data stores and node disks"
  rotation_enabled  = true
  rotation_interval = 90

  tags = local.common_tags
}

# -----------------------------------------------------------------------------
# Infrastructure
# -----------------------------------------------------------------------------

module "network" {
  source = "../../modules/maas-network"

  names              = local.names
  vpc_cidr           = var.vpc_cidr
  access_subnet_cidr = var.access_subnet_cidr
  app_subnet_cidr    = var.app_subnet_cidr
  data_subnet_cidr   = var.data_subnet_cidr
  ops_subnet_cidr    = var.ops_subnet_cidr
  vpce_subnet_cidr   = var.vpce_subnet_cidr
  create_vpce_subnet = var.vpce_enabled
  availability_zone  = local.azs[0]
  pod_cidr           = var.pod_cidr
  # Tunnel mode hides pod IPs behind VXLAN: the node source-NATs pod traffic,
  # so only the app subnet (node addresses) may reach PostgreSQL/Redis.
  pod_cidr_ingress_enabled = var.cce_container_network_type != "overlay_l2"
  client_cidrs             = var.allowed_client_cidrs
  admin_cidrs              = var.admin_access_cidrs
  bastion_ssh_cidrs        = var.bastion_enabled ? var.bastion_ssh_cidrs : []
  # NAT exists only for public model APIs (model_endpoint_mode = nat). The
  # default intranet design has NO public egress for nodes: images arrive via
  # bastion -> SWR, models via VPCEP or in-VPC endpoints.
  enable_nat_gateway     = var.enable_nat_gateway
  nat_eip_bandwidth_size = var.nat_eip_bandwidth_size
  enterprise_project_id  = local.eps_id
  tags                   = local.common_tags
}

module "postgres" {
  source = "../../modules/postgres"

  names                 = local.names
  vpc_id                = module.network.vpc_id
  subnet_id             = module.network.data_subnet_id
  security_group_id     = module.network.data_security_group_id
  availability_zones    = slice(local.azs, 0, 2)
  flavor                = var.rds_flavor
  engine_version        = var.rds_pg_version
  volume_size           = var.rds_volume_size
  backup_keep_days      = var.rds_backup_keep_days
  password              = random_password.database.result
  kms_key_id            = local.kms_key_id
  charging_mode         = var.charging_mode
  period                = var.period
  period_unit           = var.period_unit
  enterprise_project_id = local.eps_id
  tags                  = local.common_tags
}

module "redis" {
  source = "../../modules/redis"

  names                 = local.names
  vpc_id                = module.network.vpc_id
  subnet_id             = module.network.data_subnet_id
  security_group_id     = module.network.data_security_group_id
  availability_zones    = slice(local.azs, 0, 2)
  engine_version        = var.dcs_redis_version
  capacity              = var.dcs_capacity
  flavor                = var.dcs_flavor
  password              = random_password.redis.result
  ssl_enable            = var.dcs_ssl_enable
  charging_mode         = var.charging_mode
  period                = var.period
  period_unit           = var.period_unit
  enterprise_project_id = local.eps_id
  tags                  = local.common_tags
}

module "cce" {
  source = "../../modules/cce"

  names                  = local.names
  vpc_id                 = module.network.vpc_id
  subnet_id              = module.network.app_subnet_id
  ops_cidr               = module.network.ops_subnet_cidr
  container_network_cidr = var.pod_cidr
  container_network_type = var.cce_container_network_type
  cluster_flavor         = var.cce_cluster_flavor
  cluster_version        = var.cce_cluster_version
  availability_zones     = local.azs
  node_flavor            = var.cce_node_flavor
  node_count_per_az      = var.cce_node_count_per_az
  node_password          = random_password.node.result
  root_volume_size       = var.cce_node_root_volume_size
  data_volume_size       = var.cce_node_data_volume_size
  # Off by default: encrypting worker disks needs the cluster's agency
  # (cce_admin_trust) to hold KMS access. Without it CCE returns
  #   "Invalid cmkid ... get Agency's token failed" (EVS.2264)
  # even though the key is valid. See docs/permissions.md.
  kms_key_id            = var.encrypt_node_volumes ? local.kms_key_id : null
  charging_mode         = var.charging_mode
  period                = var.period
  period_unit           = var.period_unit
  enterprise_project_id = local.eps_id
  tags                  = local.common_tags
}

resource "huaweicloud_cce_addon" "envoy_gateway" {
  # Gateway mode needs the Envoy Gateway add-on. Installing it here (instead of
  # a post-apply API call or a console click) keeps the cluster and its data
  # plane in one apply: Terraform creates the cluster, then the add-on, because
  # cluster_id is an implicit dependency. `values` is left at the template
  # defaults on purpose - the ELB is not created by the add-on install; the
  # plugin's webhook creates it from the Gateway/EnvoyProxy annotations when the
  # chart's Gateway appears.
  count = var.elb_mode == "gateway" ? 1 : 0

  cluster_id    = module.cce.cluster_id
  template_name = "envoy-gateway"
  version       = var.envoy_gateway_version

  depends_on = [module.cce]
}

resource "tls_private_key" "bastion" {
  # Generated only when the operator brings no key. The public half goes to the
  # keypair below; the private half is exposed as a sensitive output and written
  # to .local/bastion_key by `./scripts/deploy.sh bastion-key`.
  #
  # RSA, not ED25519: the platform's keypair injection is documented for RSA and
  # an Ed25519 key registered fine through the API but never reached the guest.
  count     = var.bastion_enabled && var.bastion_public_key == "" ? 1 : 0
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "huaweicloud_compute_keypair" "bastion" {
  # Key auth is mandatory here: this image refuses root password login, and the
  # keypair only takes effect on a newly created instance - attaching a key to a
  # running one is accepted by the API and silently ignored by the guest.
  count      = var.bastion_enabled ? 1 : 0
  name       = "${local.names["bastion"]}-key"
  public_key = var.bastion_public_key != "" ? var.bastion_public_key : tls_private_key.bastion[0].public_key_openssh
}

module "bastion" {
  source = "../../modules/bastion"
  count  = var.bastion_enabled ? 1 : 0

  names                 = local.names
  vpc_id                = module.network.vpc_id
  subnet_id             = module.network.ops_subnet_id
  security_group_id     = module.network.bastion_security_group_id
  availability_zone     = local.azs[0]
  flavor_id             = var.bastion_flavor
  image_name            = var.bastion_image_name
  admin_password        = random_password.bastion[0].result
  key_pair              = one(huaweicloud_compute_keypair.bastion[*].name) != null ? one(huaweicloud_compute_keypair.bastion[*].name) : ""
  ssh_public_key        = var.bastion_public_key != "" ? var.bastion_public_key : tls_private_key.bastion[0].public_key_openssh
  eip_enabled           = var.bastion_eip_enabled
  eip_bandwidth_size    = var.bastion_eip_bandwidth_size
  eip_charge_mode       = var.bastion_eip_charge_mode
  enterprise_project_id = local.eps_id
  tags                  = local.common_tags
}

module "elb" {
  source = "../../modules/elb"
  # Ingress mode: the CCE Ingress controller creates the ELB from the
  # kubernetes.io/elb.autocreate annotation, so Terraform must not create one.
  count = var.elb_mode == "standalone" ? 1 : 0

  names  = local.names
  vpc_id = module.network.vpc_id
  # ELB v3 resolves the frontend subnet by neutron id; the VPC subnet id is rejected
  # as "could not be found". See the data source note in maas-network.
  subnet_id           = module.network.app_subnet_neutron_id
  availability_zones  = slice(local.azs, 0, 2)
  l7_flavor_id        = var.elb_l7_flavor_id
  vip_address         = var.elb_vip_address
  deletion_protection = var.elb_deletion_protection
  # Internal by design: this reference architecture must not expose the gateway
  # to the internet.
  internal              = true
  certificate_id        = var.certificate_id
  enable_https          = var.enable_https
  charging_mode         = var.charging_mode
  enterprise_project_id = local.eps_id
  tags                  = local.common_tags
}

module "observability" {
  source = "../../modules/observability"

  names                 = local.names
  enable_lts            = var.enable_lts_logs
  log_retention_days    = var.lts_log_ttl_days
  enable_smn            = var.alarm_email != ""
  alarm_email           = var.alarm_email
  alarms                = local.alarms
  stream_names          = { elb = local.names["lts_elb"], app = local.names["lts_app"] }
  enterprise_project_id = local.eps_id
  tags                  = local.common_tags
}

module "vpn" {
  source = "../../modules/vpn"
  count  = var.vpn_enabled ? 1 : 0

  names                 = local.names
  vpc_id                = module.network.vpc_id
  connect_subnet_id     = module.network.app_subnet_id
  local_subnets         = [var.vpc_cidr]
  customer_gateway_ip   = var.customer_gateway_ip
  enterprise_project_id = local.eps_id
  tags                  = local.common_tags
}

module "vpcep" {
  source = "../../modules/vpcep"
  count  = var.vpce_enabled ? 1 : 0

  names      = local.names
  service_id = var.modelarts_vpce_service_id
  vpc_id     = module.network.vpc_id
  subnet_id  = module.network.vpce_subnet_id
  tags       = local.common_tags
}

resource "huaweicloud_elb_log" "this" {
  # Standalone: Terraform owns the ELB, so the binding is created with it.
  count = var.enable_lts_logs && var.elb_mode == "standalone" ? 1 : 0

  loadbalancer_id = module.elb[0].loadbalancer_id
  log_group_id    = module.observability.log_group_id
  log_topic_id    = module.observability.log_stream_id
}

# Ingress: the CCE Ingress controller creates the ELB after `deploy-app`, so the
# first apply cannot see it. Its name is fixed (local.names["elb"], passed to
# the autocreate annotation), so look it up by name: the first apply finds
# nothing and binds nothing; `./scripts/deploy.sh elb-logs` after the Ingress
# exists finds it and binds it. Every later plan keeps the binding, and a
# re-created Ingress (new ELB ID) is re-bound by the next apply.
#
# Gateway mode has no ELB access log: the add-on creates a layer-4 ELB and ELB
# access logs exist only for HTTP/HTTPS listeners. Envoy's own access log goes
# to stdout and reaches LTS through huaweicloud_lts_cce_access below.
data "huaweicloud_elb_loadbalancers" "ingress" {
  count = var.enable_lts_logs && var.elb_mode == "ingress" ? 1 : 0

  name = local.names["elb"]
}

locals {
  ingress_elbs = flatten(data.huaweicloud_elb_loadbalancers.ingress[*].loadbalancers)
}

resource "huaweicloud_elb_log" "ingress" {
  count = length(local.ingress_elbs) > 0 ? 1 : 0

  loadbalancer_id = local.ingress_elbs[0].id
  log_group_id    = module.observability.log_group_id
  log_topic_id    = module.observability.log_stream_id

  lifecycle {
    precondition {
      condition     = length(local.ingress_elbs) == 1 && local.ingress_elbs[0].vpc_id == module.network.vpc_id
      error_message = "Expected exactly one ELB named ${local.names["elb"]} in this VPC, found ${length(local.ingress_elbs)} with that name. Delete or rename the stray one, then re-run ./scripts/deploy.sh elb-logs."
    }
  }
}

# Container stdout/stderr of every namespace -> LTS app stream. LTS collects
# through ICAgent and only from hosts in the cluster's custom-identifier host
# group, named k8s-log-<cluster ID> by convention (the console's "auto repair"
# creates exactly this group). Creating it here keeps the rule effective
# without a console step.
resource "huaweicloud_lts_host_group" "cce" {
  count = var.enable_lts_logs ? 1 : 0

  name              = "k8s-log-${module.cce.cluster_id}"
  type              = "linux"
  agent_access_type = "LABEL"
  labels            = ["k8s-log-${module.cce.cluster_id}"]
  tags              = local.common_tags
}

resource "huaweicloud_lts_cce_access" "stdout" {
  count = var.enable_lts_logs ? 1 : 0

  name           = replace("${local.names["lts_app"]}-stdout", "-", "_")
  log_group_id   = module.observability.log_group_id
  log_stream_id  = module.observability.app_log_stream_id
  cluster_id     = module.cce.cluster_id
  host_group_ids = [huaweicloud_lts_host_group.cce[0].id]

  access_config {
    # Empty name_space_regex = every namespace (litellm, the Envoy data plane
    # in gateway mode, kube-system). Narrow it here to cut LTS volume.
    path_type = "container_stdout"
    stdout    = true
    stderr    = true

    single_log_format {
      mode = "system"
    }
  }
}

# -----------------------------------------------------------------------------
# Alarms (opt-in)
# -----------------------------------------------------------------------------

locals {
  alarms = var.enable_alarms && var.elb_mode == "standalone" ? [
    {
      name                = "${local.names["smn"]}-elb-unhealthy"
      namespace           = "SYS.ELB"
      metric_name         = "m9_abnormal_servers"
      dimension_name      = "lbaas_instance_id"
      dimension_value     = module.elb[0].loadbalancer_id
      comparison_operator = ">"
      value               = 0
      count               = 3
      period              = 300
      filter              = "average"
      level               = 2
      description         = "The LiteLLM gateway load balancer reports unhealthy backend servers."
    },
  ] : []
}

# -----------------------------------------------------------------------------
# Secret Manager (CSMS) - single source of truth for the application secrets
# -----------------------------------------------------------------------------

resource "huaweicloud_csms_secret" "master_key" {
  name        = local.names["secret_master_key"]
  description = "LiteLLM proxy master key (Admin UI + admin API)"
  secret_text = local.master_key
  tags        = local.common_tags
}

resource "huaweicloud_csms_secret" "salt_key" {
  name        = local.names["secret_salt_key"]
  description = "LiteLLM salt key (encrypts provider credentials at rest). Never rotate after models exist."
  secret_text = local.salt_key
  tags        = local.common_tags
}

resource "huaweicloud_csms_secret" "database" {
  name        = local.names["secret_db"]
  description = "Password of the LiteLLM PostgreSQL administrator"
  secret_text = random_password.database.result
  tags        = local.common_tags
}

resource "huaweicloud_csms_secret" "redis" {
  name        = local.names["secret_redis"]
  description = "Password of the LiteLLM Redis instance"
  secret_text = random_password.redis.result
  tags        = local.common_tags
}

resource "huaweicloud_csms_secret" "bastion" {
  count = var.bastion_enabled ? 1 : 0

  name        = local.names["secret_bastion"]
  description = "Admin password of the operator bastion"
  secret_text = random_password.bastion[0].result
  tags        = local.common_tags
}

resource "huaweicloud_csms_secret" "grafana" {
  count = var.metric_backend == "aom" ? 1 : 0

  name        = local.names["secret_grafana"]
  description = "Admin password for the on-premises Grafana (dashboards are kept there, not in the cloud)"
  secret_text = random_password.grafana_admin[0].result
  tags        = local.common_tags
}

# -----------------------------------------------------------------------------
# AOM: the managed metrics backend that the on-premises Grafana queries.
# -----------------------------------------------------------------------------

resource "huaweicloud_aom_prom_instance" "this" {
  count = var.metric_backend == "aom" ? 1 : 0

  prom_name             = local.names["aom"]
  prom_type             = "CCE"
  enterprise_project_id = local.eps_id

  prom_limits {
    compactor_blocks_retention_period = var.aom_retention
  }
}

# -----------------------------------------------------------------------------
# Input consistency
# -----------------------------------------------------------------------------

check "nat_requires_public_models" {
  assert {
    condition     = !var.enable_nat_gateway || var.model_endpoint_mode == "nat"
    error_message = "enable_nat_gateway = true but model_endpoint_mode != nat. The intranet design has no public egress for nodes; images come in via the bastion -> SWR path. Set model_endpoint_mode = nat only if the model APIs are genuinely on the public internet."
  }
}

check "ingress_owns_the_vip" {
  assert {
    condition     = var.elb_mode != "ingress" || var.elb_vip_address == ""
    error_message = "elb_vip_address only applies to elb_mode = standalone. With elb_mode = ingress the CCE Ingress controller allocates the ELB private IP from the access (frontend) subnet."
  }
}

# Gateway mode HTTPS (optional): the certificate and key come from a CSMS secret
# the operator created; deploy-app turns them into a kubernetes.io/tls Secret.
data "huaweicloud_csms_secret_version" "gateway_tls" {
  count = var.elb_mode == "gateway" && var.gateway_tls_csms_secret_name != "" ? 1 : 0

  secret_name = var.gateway_tls_csms_secret_name
}

locals {
  gateway_tls = length(data.huaweicloud_csms_secret_version.gateway_tls) > 0 ? jsondecode(data.huaweicloud_csms_secret_version.gateway_tls[0].secret_text) : null
}

check "gateway_tls_secret_shape" {
  assert {
    condition     = local.gateway_tls == null || (can(local.gateway_tls.certificate) && can(local.gateway_tls.private_key))
    error_message = "CSMS secret ${var.gateway_tls_csms_secret_name} must be JSON with the keys certificate and private_key (PEM)."
  }
}

check "gateway_tls_only_in_gateway_mode" {
  assert {
    condition     = var.gateway_tls_csms_secret_name == "" || var.elb_mode == "gateway"
    error_message = "gateway_tls_csms_secret_name applies only to elb_mode = gateway; ingress and standalone use certificate_id on the ELB."
  }
}

check "tls_has_certificate" {
  assert {
    condition     = var.tls_mode == "none" || var.certificate_id != ""
    error_message = "tls_mode = ${var.tls_mode} requires certificate_id (upload the certificate to SCM/ELB first)."
  }
}

check "dew_has_key" {
  assert {
    condition     = var.encryption_mode != "dew" || try(var.kms_key_id != null, false)
    error_message = "encryption_mode = dew requires kms_key_id (the existing DEW/KMS key)."
  }
}

check "vpcep_has_service" {
  assert {
    condition     = !var.vpce_enabled || var.modelarts_vpce_service_id != ""
    error_message = "vpce_enabled = true requires modelarts_vpce_service_id."
  }
}
