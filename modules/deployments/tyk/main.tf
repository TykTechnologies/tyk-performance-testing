terraform {
  required_providers {
    kubectl = {
      source  = "alekc/kubectl"
      version = "2.2.0"
    }
  }
}

locals {
  pgsql-name = "tyk-database"
  pgsql-user = "tyk"
  pgsql-pass = "topsecretpassword"
  pgsql-port = "5432"
  redis-pass = "topsecretpassword"
  redis-port = "6379"
  # Pinned explicitly (chart default is the placeholder "CHANGEME") so
  # tests.tf's generateKeys() can talk to the Gateway's own admin API
  # directly when use_config_maps_for_apis=true bypasses the Dashboard.
  gateway-secret = "topsecretpassword"
  
  # GOMAXPROCS: an explicit go_max_procs wins. Otherwise it follows the CPU
  # limit (rounded up), so the Go scheduler never runs more threads than the
  # CFS quota allows: with GOMAXPROCS above the limit the threads use up the
  # quota early in each 100ms period and the whole process then stalls until
  # the next one, which shows up as a p95/p99 latency tail. No limit and no
  # explicit value leave GOMAXPROCS unset.
  cpu_limit = trimspace(var.resources.limits.cpu)
  cpu_limit_cores = local.cpu_limit == "" || local.cpu_limit == "0" ? 0 : (
    can(regex("m$", local.cpu_limit))
    ? ceil(tonumber(trimsuffix(local.cpu_limit, "m")) / 1000)
    : ceil(tonumber(local.cpu_limit))
  )
  go_max_procs = tonumber(var.go_max_procs) > 0 ? tonumber(var.go_max_procs) : local.cpu_limit_cores

  # Ensure LoadBalancer type when using Local traffic policy
  actual_service_type = var.external_traffic_policy == "Local" ? "LoadBalancer" : var.service_type

  # Build all Gateway extra envs as a single list to avoid sparse indices
  tyk_gateway_extra_envs_base = [
    { name = "GOGC", value = tostring(var.go_gc) },
    { name = "GOMAXPROCS", value = local.go_max_procs > 0 ? tostring(local.go_max_procs) : "" },
    { name = "GOMEMLIMIT", value = var.resources.limits.memory != "0" ? "${var.resources.limits.memory}B" : "" },
    { name = "TYK_GW_MAXIDLECONNSPERHOST", value = "1000" },
    { name = "TYK_GW_MAXCONNSPERHOST", value = "10000" },
    { name = "TYK_GW_ENABLEANALYTICS", value = tostring(var.analytics.database.enabled) },
    { name = "TYK_GW_ANALYTICSCONFIG_ENABLEMULTIPLEANALYTICSKEYS", value = "true" },
    { name = "TYK_GW_ANALYTICSCONFIG_SERIALIZERTYPE", value = "protobuf" },
    { name = "TYK_GW_STORAGE_MAXACTIVE", value = "10000" },
    { name = "TYK_GW_OPENTELEMETRY_TRACES_ENABLED", value = tostring(var.open_telemetry.enabled) },
    { name = "TYK_GW_OPENTELEMETRY_TRACES_EXPORTER", value = "grpc" },
    { name = "TYK_GW_OPENTELEMETRY_TRACES_ENDPOINT", value = "opentelemetry-collector.dependencies.svc:4317" },
    { name = "TYK_GW_OPENTELEMETRY_TRACES_SAMPLING_TYPE", value = "TraceIDRatioBased" },
    { name = "TYK_GW_OPENTELEMETRY_TRACES_SAMPLING_RATE", value = tostring(var.open_telemetry.sampling_ratio) },
    { name = "TYK_GW_OPENTELEMETRY_METRICS_ENABLED", value = tostring(var.open_telemetry.metrics_enabled) },
    { name = "TYK_GW_OPENTELEMETRY_METRICS_EXPORTER", value = "grpc" },
    { name = "TYK_GW_OPENTELEMETRY_METRICS_ENDPOINT", value = "opentelemetry-collector.dependencies.svc:4317" },
    { name = "TYK_GW_OPENTELEMETRY_METRICS_RUNTIMEMETRICS", value = tostring(var.open_telemetry.runtime_metrics) },
    { name = "TYK_GW_HTTPPROFILE", value = tostring(var.profiler.enabled) },
    # Aggressive timeouts for fast failure during node outages
    { name = "TYK_GW_HTTPSERVEROPTIONS_READTIMEOUT", value = "5" },
    # Per Tyk guidance, write_timeout should exceed proxy_default_timeout by >=1s
    # to avoid client-visible stalls when upstreams are unreachable
    { name = "TYK_GW_HTTPSERVEROPTIONS_WRITETIMEOUT", value = "6" },
    { name = "TYK_GW_PROXYDEFAULTTIMEOUT", value = "5" },
    { name = "TYK_GW_PROXYCLOSECONNECTIONS", value = "false" },  # Keep connection reuse enabled
  ]

  tyk_gateway_extra_envs_api_metrics = var.open_telemetry.api_metrics != "" ? [
    { name = "TYK_GW_OPENTELEMETRY_METRICS_APIMETRICS", value = var.open_telemetry.api_metrics },
  ] : []

  # POLICIES_POLICYPATH being non-empty routes the gateway's policy loader
  # (gateway/server.go) into LoadPoliciesFromDir(PolicyPath), which globs
  # *.json in that directory and decodes each file as one user.Policy - see
  # api-definitions.tf's policy_definitions for the corresponding one-
  # file-per-policy ConfigMap shape and why the "_id" field must be omitted.
  tyk_gateway_extra_envs_cfgmap = var.use_config_maps_for_apis ? [
    { name = "TYK_GW_APPPATH", value = "/opt/tyk-gateway/apps" },
    { name = "TYK_GW_POLICIES_POLICYPATH", value = "/opt/tyk-gateway/policies" },
    { name = "TYK_GW_POLICIES_POLICYSOURCE", value = "file" },
    { name = "TYK_GW_USEDBAPPCONFIGS", value = "false" },
  ] : []

  tyk_gateway_extra_envs = concat(local.tyk_gateway_extra_envs_base, local.tyk_gateway_extra_envs_api_metrics, local.tyk_gateway_extra_envs_cfgmap)
}

resource "kubernetes_namespace" "tyk" {
  metadata {
    name = var.namespace
  }
}

resource "helm_release" "tyk" {
  name       = "tyk"
  repository = "https://helm.tyk.io/public/helm/charts"
  chart      = "tyk-stack"

  namespace = var.namespace
  atomic    = false

  # Provide extraEnvs as a single list to Helm to avoid null/empty entries
  values = [
    yamlencode({
      "tyk-gateway" = {
        gateway = {
          extraEnvs = local.tyk_gateway_extra_envs
        }
      }
    })
  ]

  set {
    name  = "global.adminUser.email"
    value = "default@example.com"
  }

  set {
    name  = "global.adminUser.password"
    value = "topsecretpassword"
  }

  set {
    name  = "global.secrets.APISecret"
    value = local.gateway-secret
  }

  set {
    name  = "global.storageType"
    value = "postgres"
  }

  set {
    name  = "global.license.dashboard"
    value = var.license
  }

  set {
    name  = "global.license.operator"
    value = var.license
  }

  set {
    name  = "global.postgres.host"
    value = "${helm_release.tyk-pgsql.name}-postgresql"
  }

  set {
    name  = "global.postgres.port"
    value = local.pgsql-port
  }

  set {
    name  = "global.postgres.database"
    value = local.pgsql-name
  }

  set {
    name  = "global.postgres.password"
    value = local.pgsql-pass
  }

  set {
    name  = "global.postgres.sslmode"
    value = "disable"
  }

  set {
    name  = "global.redis.addrs[0]"
    value = "${helm_release.tyk-redis.name}-redis-cluster.${var.namespace}.svc:${local.redis-port}"
  }

  set {
    name  = "global.redis.pass"
    value = local.redis-pass
  }

  set {
    name  = "global.redis.enableCluster"
    value = true
  }

  set {
    name  = "tyk-gateway.gateway.image.tag"
    value = var.gateway_version
  }

  set {
    name  = "tyk-gateway.gateway.kind"
    value = var.deployment_type
  }

  set {
    name  = "tyk-gateway.gateway.service.type"
    value = local.actual_service_type
  }

  set {
    name  = "tyk-gateway.gateway.replicaCount"
    value = var.replica_count
  }

  set {
    name  = "tyk-gateway.gateway.service.externalTrafficPolicy"
    value = var.external_traffic_policy
  }

  set {
    name  = "tyk-gateway.gateway.resources.requests.cpu"
    value = var.resources.requests.cpu
  }

  set {
    name  = "tyk-gateway.gateway.resources.requests.memory"
    value = var.resources.requests.memory
  }

  set {
    name  = "tyk-gateway.gateway.resources.limits.cpu"
    value = var.resources.limits.cpu
  }

  set {
    name  = "tyk-gateway.gateway.resources.limits.memory"
    value = var.resources.limits.memory
  }


  # Mount API definitions ConfigMap
  dynamic "set" {
    for_each = var.use_config_maps_for_apis ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumes[0].name"
      value = "api-definitions"
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumes[0].configMap.name"
      value = "tyk-api-definitions"
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumes[0].configMap.defaultMode"
      value = 420
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumeMounts[0].name"
      value = "api-definitions"
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumeMounts[0].mountPath"
      value = "/opt/tyk-gateway/apps"
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumeMounts[0].readOnly"
      value = "true"
    }
  }

  # Mount policy definitions ConfigMap if policies are enabled
  dynamic "set" {
    for_each = var.use_config_maps_for_apis && (var.auth.enabled || var.rate_limit.enabled || var.quota.enabled) ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumes[1].name"
      value = "policy-definitions"
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis && (var.auth.enabled || var.rate_limit.enabled || var.quota.enabled) ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumes[1].configMap.name"
      value = "tyk-policy-definitions"
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis && (var.auth.enabled || var.rate_limit.enabled || var.quota.enabled) ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumes[1].configMap.defaultMode"
      value = 420
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis && (var.auth.enabled || var.rate_limit.enabled || var.quota.enabled) ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumeMounts[1].name"
      value = "policy-definitions"
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis && (var.auth.enabled || var.rate_limit.enabled || var.quota.enabled) ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumeMounts[1].mountPath"
      value = "/opt/tyk-gateway/policies"
    }
  }

  dynamic "set" {
    for_each = var.use_config_maps_for_apis && (var.auth.enabled || var.rate_limit.enabled || var.quota.enabled) ? [1] : []
    content {
      name  = "tyk-gateway.gateway.extraVolumeMounts[1].readOnly"
      value = "true"
    }
  }

  set {
    name  = "tyk-gateway.gateway.nodeSelector.node"
    value = var.label
  }

  set {
    name  = "tyk-dashboard.dashboard.nodeSelector.node"
    value = var.resources-label
  }

  # Add tolerations for faster pod eviction during node failures (30s instead of 300s default)
  set {
    name  = "tyk-gateway.gateway.tolerations[0].key"
    value = "node.kubernetes.io/not-ready"
  }

  set {
    name  = "tyk-gateway.gateway.tolerations[0].operator"
    value = "Exists"
  }

  set {
    name  = "tyk-gateway.gateway.tolerations[0].effect"
    value = "NoExecute"
  }

  set {
    name  = "tyk-gateway.gateway.tolerations[0].tolerationSeconds"
    value = "30"
  }

  set {
    name  = "tyk-gateway.gateway.tolerations[1].key"
    value = "node.kubernetes.io/unreachable"
  }

  set {
    name  = "tyk-gateway.gateway.tolerations[1].operator"
    value = "Exists"
  }

  set {
    name  = "tyk-gateway.gateway.tolerations[1].effect"
    value = "NoExecute"
  }

  set {
    name  = "tyk-gateway.gateway.tolerations[1].tolerationSeconds"
    value = "30"
  }

  set {
    name  = "global.components.pump"
    value = var.analytics.database.enabled || var.analytics.prometheus.enabled
  }

  set {
    name  = "tyk-pump.pump.backend[0]"
    value = var.analytics.database.enabled ? "postgres" : ""
  }

  set {
    name  = "tyk-pump.pump.backend[1]"
    value = var.analytics.prometheus.enabled ? "prometheus" : ""
  }

  set {
    name  = "tyk-pump.pump.nodeSelector.node"
    value = var.resources-label
  }

  depends_on = [kubernetes_namespace.tyk, helm_release.tyk-redis, helm_release.tyk-pgsql]
}
