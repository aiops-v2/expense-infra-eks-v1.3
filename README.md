# expense-infra-eks-v1.3

The Expense app on EKS with **one `terraform apply`**: cluster, ALB, workstation, the app with its exporter
sidecars, kube-prometheus-stack + blackbox, our monitoring objects and dashboards. On top of v1.2:
pod-health alerts for every namespace, **alert ownership** (platform team vs expense team), two Slack
channels, a Pod health dashboard and failure drills.

| Repo | Role |
| --- | --- |
| `aiops-v2/expense-infra-eks-v1.2` | Reference. Terraform for the cluster + `deploy/deploy.sh` for what runs on it |
| `aiops-v2/expense-infra-eks-v1.3` (this repo) | Terraform for **everything**, in the cluster too. No `deploy.sh`, no `helm`/`kubectl` install commands |

## What you edit: only `terraform/terraform.tfvars`

Domain, Slack webhooks, Gmail app password and alert e-mails all come from `terraform.tfvars` (git-ignored).
Files that need them are templates (`*.tftpl`, filled by `templatefile()`). There is nothing to edit in `k8s/`.

| Variable | What |
| --- | --- |
| `aws_region`, `domain_name`, `admin_principal_arn` | as in v1.2 (`terraform.tfvars.example`) |
| `admin_cidrs` *(optional)* | left out: your public IP `/32`, detected on every plan (`data.http.my_ip`). After an IP change, `terraform apply` updates the ALB rules, EKS API allow-list and SSH rule |
| `workstation_ami_name`, `workstation_ami_owner` *(optional)* | default: the JoinDevOps `Redhat-9-DevOps-Practice*` AMI of `973714476881`, found by `data.aws_ami.workstation` |
| `slack_webhook_expense` *(sensitive)* | incoming webhook of **#expense-alerts** |
| `slack_webhook_platform` *(sensitive)* | incoming webhook of **#platform-alerts** (may be the same URL if you have one channel: the `[expense]` / `[platform]` title prefix still shows the route) |
| `smtp_password` *(sensitive)* | Gmail **app password** of `alert_email_from` (Google account → Security → 2-Step Verification → App passwords) |
| `alert_email_from` | that Gmail account: sender of every alert e-mail and the SMTP login |
| `alert_email_expense` | gets critical expense alerts |
| `alert_email_platform` | gets critical platform alerts and `[INCIDENT]` e-mails |

The other passwords (MySQL, JWT, exporter, Grafana `admin / ExpenseLab@123`) are **fixed lab values committed
in Git** (`k8s/expense/app/secrets.yaml`, `k8s/platform/grafana-admin.yaml`).

## Install

**First destroy the v1.2 stack** (same names: cluster, ALB, target groups, DNS records). v1.3 starts from fresh
local state; it does not take over v1.2's state. In the v1.2 repo: remove what `deploy.sh` installed, then
`terraform destroy` (v1.2 README, "Cost and destroy").

```bash
# laptop (Git Bash), AWS CLI logged in as admin_principal_arn
git clone https://github.com/aiops-v2/expense-infra-eks-v1.3.git && cd expense-infra-eks-v1.3/terraform
cp terraform.tfvars.example terraform.tfvars      # fill in every value
terraform init
terraform apply                                   # from zero, no manual step (EKS alone takes ~15 min)
terraform plan                                    # must say: No changes
terraform output                                  # urls, grafana_login, workstation_ssh, drills
```

What the apply builds, in order (`terraform/k8s-platform.tf`, `terraform/k8s-expense.tf`):

| Step | What | Owner |
| --- | --- | --- |
| 0 | v1.2's stack: VPC, EKS, ALB + 4 target groups, ACM, Route 53, LB controller, EBS CSI + `gp3`, metrics-server, workstation | platform |
| 1 | Namespaces `monitoring` (`team: platform`), `expense` (`team: expense`); label `team: platform` on `kube-system` | platform |
| 2 | Secrets: `alertmanager-secrets` (monitoring), `alerting-secrets` (expense) from tfvars; `grafana-admin`; app Secrets | both |
| 3 | `helm_release.kps`: kube-prometheus-stack 94.5.0 (values from `kps-values.yaml.tftpl`) | platform |
| 4 | `helm_release.blackbox`: prometheus-blackbox-exporter 12.1.0 | platform |
| 5 | MySQL → backend → frontend → PDBs → frontend TargetGroupBinding (each waits for its rollout) | expense |
| 6 | Pod-health rules, Grafana/Prometheus/Alertmanager TGBs; expense ServiceMonitors, ScrapeConfigs, rules, AlertmanagerConfig | both |
| 7 | Dashboards: folder **Platform** (Pod health, Nodes), folder **Expense App** (3) | both |

Check after the apply:

- `https://expense.<domain>` answers 200 (the ALB gives 503 for about a minute until pod IPs are healthy).
- `https://grafana.<domain>` (`admin / ExpenseLab@123`), `https://prometheus.<domain>`, `https://alertmanager.<domain>`
  open from an `admin_cidrs` IP. Prometheus → Status → Targets: backend 2, frontend 2, mysql 1, blackbox up; `mysql_up` = 1.
- Enforcement did not hide platform metrics: `count by (namespace) (kube_pod_info)` lists every namespace and
  `container_memory_working_set_bytes{namespace="expense"}` returns series.
- Prometheus → Rules: groups `ownership`, `pod_health`, `platform` and the expense groups; no `kubernetes-apps`.
- Grafana → Platform → Pod health → "Namespace owners": `monitoring`, `kube-system` → platform, `expense` → expense.

## Teams and alert ownership

| | Platform team | Expense team |
| --- | --- | --- |
| Owns | the cluster and the monitoring stack (`monitoring`, `kube-system`) | namespace `expense` |
| Writes | kps values (root Alertmanager config), generic pod-health rules (`k8s/platform/`) | its app, its rules, its probes, **its own receiver** (`k8s/expense/`) |
| Slack | `#platform-alerts`: platform alerts, unowned namespaces, `[INCIDENT]` | `#expense-alerts`: everything about namespace `expense` |
| E-mail (critical) | `alert_email_platform` | `alert_email_expense` |

**A namespace's owner is its label `team`.** kube-state-metrics exports it (`kube_namespace_labels{label_team}`), the
recording rule `namespace:team:info` turns it into a `team` label, and the generic pod-health rules (written once by
the platform, no namespace filter) attach `team` and `node` to every pod alert. So a crash loop in `expense` is an
expense alert, the same crash loop in an unlabelled namespace is a platform alert.

**Each team declares its own receiver** in its own namespace (`AlertmanagerConfig`,
`k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl`). The platform owns only the root route and never lists a team's
channel:

```text
alert ──► [expense AlertmanagerConfig]  namespace="expense" (added by the Operator), continue: true
          └─► #expense-alerts (+ e-mail if critical)
      ──► root routes, in order (kps values):
          1. Watchdog | InfoInhibitor                    → null
          2. team set and team != platform               → null   (the team's own route delivered it)
          3. NodeNotReady | ClusterWideImpact | KubeAPIDown | KubeAPIErrorBudgetBurn | KubeletDown | CoreDNSDown
                                                         → platform-incident  [INCIDENT] #platform-alerts + e-mail
          4. severity = critical                         → platform-critical  #platform-alerts + e-mail
          5. everything else                             → platform           #platform-alerts
```

Route 5 is written out on purpose: after a team route has matched, Alertmanager no longer falls back to the root
receiver, so without it a platform alert from a team namespace (e.g. `KubePersistentVolumeFillingUp` in `expense`)
would reach only the team. With it, that alert goes to **both** (the team's disk, the platform's storage).

**Enforced namespace label** (kps values): every series scraped by, and every rule from, an object in a team's
namespace gets `namespace="<that namespace>"`, so even `BackendDown` (an `absent(...)`, which has no labels of its own)
reaches the expense team. The platform's objects in `monitoring` are excluded and keep each pod's real namespace.

**Known risk**: an alert that has a `team` label, but whose team has **no** AlertmanagerConfig, is dropped by root
route 2. A new team must ship its AlertmanagerConfig together with its namespace label.

Inhibition (one root cause, one page): critical silences warning of the same alert and namespace; a pod that
crash-loops / can't pull / can't be created / can't be scheduled does not also page `PodNotReady`; a `NodeNotReady`
node silences every `Pod*` / `Container*` alert on it. Team `Down` / SLO alerts are never inhibited.

### Verify the routing on the live cluster

The Operator merges the root config and every AlertmanagerConfig into one generated config. Test what really runs,
from the workstation (`git clone` this repo there; the userdata installs `amtool`, `yq` and `jq`):

```bash
scripts/check.sh --live
```

It reads the Secret `alertmanager-kps-alertmanager-generated`, prints the top-level route order (where the team route
sits, and whether it has `continue: true`), then runs these six tests. The exit code is non-zero if any of them fails.

| Alert labels | Expected receivers |
|---|---|
| `alertname=PodCrashLooping namespace=expense team=expense severity=warning` | `expense/expense-alerting/expense-slack,null` |
| `alertname=BackendDown namespace=expense team=expense severity=critical` | `expense/expense-alerting/expense-critical,null` |
| `alertname=PodCrashLooping namespace=sandbox-a severity=warning` | `platform` |
| `alertname=ClusterWideImpact team=platform severity=critical` | `platform-incident` |
| `alertname=NodeNotReady team=platform severity=critical node=x` | `platform-incident` |
| `alertname=KubePersistentVolumeFillingUp team=platform namespace=expense severity=warning` | `expense/expense-alerting/expense-slack,platform` |

`null` in a result means "stop, send nothing more": `expense-slack,null` = expense only. The expected results come
from the offline check (`scripts/check.sh`, below), which emulates the Operator's merge (team route first, with
`namespace="expense"` and `continue: true`). Write the real order down here after the first live run; if the Operator
places the team route differently, adjust the root routes until `--live` passes.

## Drills

Failure drills, applied by hand with `kubectl` from the workstation, never by Terraform: [drills/README.md](drills/README.md)
(15 drills: crash loop, image pull, OOM, missing Secret key, unschedulable, readiness, scaled to zero, MySQL down,
failed Job, pending PVC, CPU throttling, memory near limit, unowned namespace, cluster-wide incident, node down).

```bash
ssh ec2-user@<workstation_public_ip>        # terraform output drills
git clone https://github.com/aiops-v2/expense-infra-eks-v1.3.git && cd expense-infra-eks-v1.3
kubectl apply -f drills/01-crashloop.yaml   # PodCrashLooping in #expense-alerts after 2-3 min
kubectl delete -f drills/01-crashloop.yaml
```

## Load test

k6 Jobs (`k8s/expense/loadtest/k6-{smoke,steady,spike,mixed}.yaml`) call the frontend Service inside the cluster
(`http://frontend.expense.svc.cluster.local`, no domain). Not applied by Terraform:

```bash
kubectl apply -f k8s/expense/loadtest/k6-smoke.yaml
kubectl -n expense logs -f job/k6-smoke
kubectl -n expense delete job k6-smoke      # before running the same profile again
```

The Jobs are generated from `monitoring/loadtest/expense-load.js`: after changing the script run
`python3 monitoring/loadtest/gen-k6-manifests.py` and commit the four files.

## Changing something

Edit the file in `k8s/` (or the variable in `terraform.tfvars`), then `terraform plan` / `terraform apply`. That is the
only way in: a `kubectl edit` on a Terraform-managed object shows up as drift in the next `terraform plan`.

- `k8s/expense/app/frontend.yaml` ConfigMap: after the apply also `kubectl -n expense rollout restart deploy/frontend`
  (subPath mounts never reload).
- MySQL passwords and the exporter user are read only on the first start of an empty volume. Every apply from zero
  starts empty; on a running stack a change needs a new PVC (`kubectl -n expense delete pvc data-mysql-0`, then
  restart `mysql-0`: the database starts empty).
- A new chart version: `kps_chart_version` / `blackbox_chart_version`, after checking the values keys (`monitoring/versions.md`).
  Helm installs CRDs on first install only.

## Tests

Terraform, on the laptop:

```bash
cd terraform && terraform fmt -check -recursive && terraform init -backend=false && terraform validate && cd ..
```

Monitoring config, on the workstation (no cluster needed, only internet to fetch the kps chart):

```bash
scripts/check.sh
```

| Check | What it does |
|---|---|
| 1. rules | extracts `.spec` from both PrometheusRules (promtool can't read the object) → `promtool check rules` + `promtool test rules` (`monitoring/tests/*-test.yml`) |
| 2. kps | `helm template` of kube-prometheus-stack (version from `terraform/variables.tf`) with `kps-values.yaml.tftpl` rendered with sample domain/e-mails; asserts the namespace enforcement, AlertmanagerConfig selector, `OnNamespace` matcher, no `kubernetesApps` rules, KSM `team` label allowlist |
| 3. alertmanager | extracts the Alertmanager config from that render → `amtool check-config` |
| 4. routes | merges the expense AlertmanagerConfig into the root config the way the Operator does → `amtool check-config` + the six route tests above |
| 5. dashboards | every dashboard query (Grafana variables replaced) parses with promtool |

It prints `PASS`/`FAIL` per check, lists the failed ones at the end and exits non-zero if any failed.

`pod-health-test.yml` fires every pod-health alert and checks its `team` and `node` labels, plus the negative cases
(a Succeeded pod is not "not ready", spec = available is quiet, an unlabelled namespace gives alerts without `team`).

## Destroy

```bash
cd terraform && terraform destroy     # one run, nothing to remove by hand first
```

Terraform removes it in reverse: our manifests (target group bindings deregister their pods while the LB controller
still runs) → Helm releases → namespaces (PVCs with their EBS volumes, while the EBS CSI driver still runs; then a
60 s pause for the volume deletions) → LB controller → cluster. MySQL, Prometheus and Alertmanager PVCs are deleted
with their StatefulSets (`persistentVolumeClaimRetentionPolicy: whenDeleted: Delete`).

Drill leftovers are deleted with their namespaces. If a destroy ever hangs on a namespace in `Terminating`, a
finalizer is waiting for a controller that is already gone; find it with
`kubectl get targetgroupbindings,prometheuses,alertmanagers -A` and report it (the ordering above is meant to make
this impossible). After the destroy: no EBS volumes tagged with the cluster, no ENIs of the VPC, no Route 53 records
`<host>.<domain>` left.

Cost: about USD 0.31/hour while it runs (EKS control plane, NAT, nodes, ALB, workstation). Destroy after every class.

## Layout

```text
terraform/        v1.2's infrastructure + k8s-platform.tf, k8s-expense.tf (everything inside the cluster)
k8s/platform/     namespaces, Grafana login, kps + blackbox values, pod-health rules, UI target group bindings, dashboards
k8s/expense/      app (MySQL, backend, frontend, PDBs, TGB, lab Secrets), monitoring (ServiceMonitors, ScrapeConfigs,
                  rules, AlertmanagerConfig), dashboards, k6 load test Jobs
drills/           15 failure drills (by hand, kubectl)
monitoring/       rule unit tests, k6 script and generator, pinned versions
scripts/          check.sh: static checks of rules, kps values, Alertmanager routing, dashboards (--live: real routing)
```
