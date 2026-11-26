# Platform layer for ShortLink on the OrbStack Kubernetes cluster.
# Everything this project owns is prefixed "pv-" because the cluster is shared.
# Helm charts are vendored in infra/charts: fetching the remote repository indexes made
# every plan take about 5 minutes on this network.
# State stays local and git-ignored because it contains the generated DB password.

terraform {
  required_version = ">= 1.8"
  required_providers {
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 3.5" }
    helm       = { source = "hashicorp/helm", version = "~> 3.3" }
    random     = { source = "hashicorp/random", version = "~> 3.9" }
  }
}

variable "kube_context" {
  type    = string
  default = "orbstack"
}

provider "kubernetes" {
  config_path    = "~/.kube/config"
  config_context = var.kube_context
}

provider "helm" {
  kubernetes = {
    config_path    = "~/.kube/config"
    config_context = var.kube_context
  }
}

locals {
  app_ns = "pv-shortlink"
  mon_ns = "pv-monitoring"
  labels = { "app.kubernetes.io/part-of" = "shortlink-platform", "owner" = "pv" }
}

# ---------------------------------------------------------------- namespaces and guard rails

resource "kubernetes_namespace_v1" "app" {
  metadata {
    name = local.app_ns
    labels = merge(local.labels, {
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
    })
  }
}

resource "kubernetes_namespace_v1" "monitoring" {
  metadata {
    name   = local.mon_ns
    labels = merge(local.labels, { "pod-security.kubernetes.io/warn" = "baseline" })
  }
}

resource "kubernetes_resource_quota_v1" "app" {
  metadata {
    name      = "pv-shortlink-quota"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"           = "2"
      "requests.memory"        = "2Gi"
      "limits.cpu"             = "6"
      "limits.memory"          = "4Gi"
      "pods"                   = "25"
      "persistentvolumeclaims" = "4"
      "requests.storage"       = "6Gi"
      "services.loadbalancers" = "2"
    }
  }
}

resource "kubernetes_limit_range_v1" "app" {
  metadata {
    name      = "pv-shortlink-defaults"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  spec {
    limit {
      type            = "Container"
      default_request = { cpu = "50m", memory = "64Mi" }
      default         = { cpu = "500m", memory = "256Mi" }
      max             = { cpu = "1", memory = "1Gi" }
    }
  }
}

# ---------------------------------------------------------------- secrets (generated, never in Git)

resource "random_password" "db" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "db" {
  metadata {
    name      = "shortlink-db"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    labels    = local.labels
  }
  data = {
    POSTGRES_USER     = "shortlink"
    POSTGRES_PASSWORD = random_password.db.result
    PGUSER            = "shortlink"
    PGPASSWORD        = random_password.db.result
    # used by the postgres exporter sidecar
    DATA_SOURCE_NAME = "postgresql://shortlink:${random_password.db.result}@127.0.0.1:5432/shortlink?sslmode=disable"
  }
}

resource "random_password" "grafana" {
  length  = 24
  special = false
}

resource "kubernetes_secret_v1" "grafana_admin" {
  metadata {
    name      = "pv-grafana-admin"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }
  data = {
    admin-user     = "admin"
    admin-password = random_password.grafana.result
  }
}

# ---------------------------------------------------------------- monitoring and logging stack

resource "helm_release" "prometheus" {
  name      = "pv-prometheus"
  namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  chart     = "${path.module}/../charts/prometheus-30.0.1.tgz" # vendored, pinned prometheus 30.0.1
  values = [
    file("${path.module}/../../monitoring/prometheus-values.yaml"),
    yamlencode({ serverFiles = { "alerting_rules.yml" = yamldecode(file("${path.module}/../../monitoring/alert-rules.yaml")) } }),
  ]
  wait    = true
  timeout = 600
}

resource "helm_release" "loki" {
  name      = "pv-loki"
  namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  chart     = "${path.module}/../charts/loki-7.7.0.tgz" # vendored, pinned loki 7.7.0
  values    = [file("${path.module}/../../monitoring/loki-values.yaml")]
  wait      = true
  timeout   = 600
}

resource "helm_release" "fluent_bit" {
  name       = "pv-fluent-bit"
  namespace  = kubernetes_namespace_v1.monitoring.metadata[0].name
  chart      = "${path.module}/../charts/fluent-bit-0.58.3.tgz" # vendored, pinned fluent-bit 0.58.3
  values     = [file("${path.module}/../../monitoring/fluent-bit-values.yaml")]
  depends_on = [helm_release.loki]
}

resource "helm_release" "grafana" {
  name      = "pv-grafana"
  namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  chart     = "${path.module}/../charts/grafana-10.5.15.tgz" # vendored, pinned grafana 10.5.15
  values = [
    file("${path.module}/../../monitoring/grafana-values.yaml"),
    yamlencode({
      admin      = { existingSecret = kubernetes_secret_v1.grafana_admin.metadata[0].name }
      dashboards = { shortlink = { shortlink = { json = file("${path.module}/../../monitoring/grafana-dashboard.json") } } }
    }),
  ]
  depends_on = [helm_release.prometheus, helm_release.loki]
}

output "db_secret" {
  value = "${local.app_ns}/${kubernetes_secret_v1.db.metadata[0].name}"
}

resource "kubernetes_manifest" "alert_sink" {
  for_each   = { for m in provider::kubernetes::manifest_decode_multi(file("${path.module}/../../monitoring/alert-sink.yaml")) : "${m.kind}/${m.metadata.name}" => m }
  manifest   = each.value
  depends_on = [kubernetes_namespace_v1.monitoring]
}
