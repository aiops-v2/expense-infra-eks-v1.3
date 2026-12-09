# Everything the EXPENSE team runs inside the cluster: the app (MySQL, backend,
# frontend), its target group binding, and its own monitoring (ServiceMonitors,
# blackbox probe jobs, rules, alert routing, dashboards). Namespace expense, owner label
# team: expense. Same pattern and order as k8s-platform.tf; the YAML is in ../k8s/expense/.

# ---- Step 2: Secrets ----------------------------------------------------------

# Real secrets, from terraform.tfvars. Read by the expense AlertmanagerConfig
# (k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl).
resource "kubernetes_secret_v1" "alerting" {
  metadata {
    name      = "alerting-secrets"
    namespace = "expense"
    labels = {
      "app.kubernetes.io/name"    = "expense-alerting"
      "app.kubernetes.io/part-of" = "expense"
    }
  }

  data = {
    "slack-webhook-url" = var.slack_webhook_expense # #expense-alerts
    "smtp-password"     = var.smtp_password
  }

  depends_on = [kubectl_manifest.namespaces]
}

# Lab values (MySQL, JWT, exporter), committed on purpose.
data "kubectl_file_documents" "expense_secrets" {
  content = file("${local.k8s_dir}/expense/app/secrets.yaml")
}

resource "kubectl_manifest" "expense_secrets" {
  for_each = data.kubectl_file_documents.expense_secrets.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.namespaces]
}

# ---- Step 5: the app, in order: MySQL -> backend -> frontend -> PDBs -> TGB -------
# kubectl_manifest waits for the rollout of each StatefulSet / Deployment
# (wait_for_rollout, default true), so the backend starts against a ready database.

data "kubectl_file_documents" "mysql" {
  content = file("${local.k8s_dir}/expense/app/mysql.yaml")
}

resource "kubectl_manifest" "mysql" {
  for_each = data.kubectl_file_documents.mysql.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.expense_secrets, kubernetes_storage_class_v1.gp3]
}

data "kubectl_file_documents" "backend" {
  content = file("${local.k8s_dir}/expense/app/backend.yaml")
}

resource "kubectl_manifest" "backend" {
  for_each = data.kubectl_file_documents.backend.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.mysql]
}

data "kubectl_file_documents" "frontend" {
  content = file("${local.k8s_dir}/expense/app/frontend.yaml")
}

resource "kubectl_manifest" "frontend" {
  for_each = data.kubectl_file_documents.frontend.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.backend]
}

data "kubectl_file_documents" "pdb" {
  content = file("${local.k8s_dir}/expense/app/pdb.yaml")
}

resource "kubectl_manifest" "pdb" {
  for_each = data.kubectl_file_documents.pdb.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [kubectl_manifest.frontend]
}

data "kubectl_file_documents" "frontend_tgb" {
  content = file("${local.k8s_dir}/expense/app/targetgroupbinding.yaml")
}

resource "kubectl_manifest" "frontend_tgb" {
  for_each = data.kubectl_file_documents.frontend_tgb.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true # destroy: the LB controller deregisters the pods, then removes its finalizer

  depends_on = [kubectl_manifest.pdb, helm_release.lb_controller]
}

# ---- Step 6: the team's monitoring --------------------------------------------

data "kubectl_file_documents" "servicemonitors" {
  content = file("${local.k8s_dir}/expense/monitoring/servicemonitors.yaml")
}

resource "kubectl_manifest" "servicemonitors" {
  for_each = data.kubectl_file_documents.servicemonitors.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRDs
}

data "kubectl_file_documents" "expense_rules" {
  content = file("${local.k8s_dir}/expense/monitoring/rules/expense-rules.yaml")
}

resource "kubectl_manifest" "expense_rules" {
  for_each = data.kubectl_file_documents.expense_rules.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps] # CRD + admission webhook
}

data "kubectl_file_documents" "alertmanagerconfig" {
  content = templatefile("${local.k8s_dir}/expense/monitoring/alertmanagerconfig.yaml.tftpl", {
    alert_email_expense = var.alert_email_expense
    alert_email_from    = var.alert_email_from
  })
}

resource "kubectl_manifest" "alertmanagerconfig" {
  for_each = data.kubectl_file_documents.alertmanagerconfig.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  # The Operator skips an AlertmanagerConfig whose Secret is missing.
  depends_on = [helm_release.kps, kubernetes_secret_v1.alerting]
}

data "kubectl_file_documents" "scrapeconfigs" {
  content = templatefile("${local.k8s_dir}/expense/monitoring/scrapeconfigs.yaml.tftpl", {
    domain = var.domain_name
  })
}

resource "kubectl_manifest" "scrapeconfigs" {
  for_each = data.kubectl_file_documents.scrapeconfigs.manifests

  yaml_body         = each.value
  server_side_apply = true
  wait              = true

  depends_on = [helm_release.kps, helm_release.blackbox] # the prober must exist
}

# ---- Step 7: the team's dashboards (folder "Expense App", namespace expense) ----

resource "kubernetes_config_map_v1" "expense_dashboards" {
  for_each = fileset("${local.k8s_dir}/expense/dashboards", "*.json")

  metadata {
    name      = "dash-${trimsuffix(each.value, ".json")}"
    namespace = "expense"
    labels = {
      grafana_dashboard           = "1"
      "app.kubernetes.io/part-of" = "expense"
    }
    annotations = {
      grafana_folder = "Expense App"
    }
  }

  data = {
    (each.value) = file("${local.k8s_dir}/expense/dashboards/${each.value}")
  }

  depends_on = [helm_release.kps]
}
