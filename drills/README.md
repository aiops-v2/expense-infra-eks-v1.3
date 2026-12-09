# Drills: break something, watch the right team get the alert

Each drill breaks one thing on purpose. You check three things: the alert fires, it lands in
the **right channel** (the namespace's owner), and it resolves after the undo.

- Run them **by hand from the workstation**, in the repo root (`git clone` this repo there).
  Terraform never manages them: `terraform plan` stays clean, except drills 07/08, which change
  Terraform-managed objects on purpose.
- Drills 01-12 run in namespace `expense` (owner: expense team → `#expense-alerts`).
  13-14 create namespaces **without** an owner → `#platform-alerts`. 15 kills a node.
- Every object has the label `drill: "true"`, a name `drill-<nn>-<name>` and small requests,
  so the cleanup below finds them all.
- Times are from applying the file to the Slack message: the alert's `for:` + the
  Alertmanager `group_wait` (30s). Check them on your cluster and correct this table if they differ.

## What to expect

| Drill | What it does | Expected alert(s) | Channel | ≈ fires |
| --- | --- | --- | --- | --- |
| [01-crashloop.yaml](01-crashloop.yaml) | Deployment busybox: `echo starting; sleep 5; echo "FATAL: DB_URL not set"; exit 1` | PodCrashLooping (later also DeploymentReplicasMismatch) | #expense-alerts | 2–3 min |
| [02-image-pull.yaml](02-image-pull.yaml) | image `joindevops/expense-backend:no-such-tag` | PodImagePullFailing | #expense-alerts | 2–3 min |
| [03-oomkilled.yaml](03-oomkilled.yaml) | `polinux/stress --vm 1 --vm-bytes 150M --vm-hang 0`, limit 64Mi | PodOOMKilled, then PodCrashLooping | #expense-alerts | 1 / 3 min |
| [04-missing-secret-key.yaml](04-missing-secret-key.yaml) | env from Secret `mysql-credentials` key `DOES_NOT_EXIST` | PodContainerConfigError | #expense-alerts | 2–3 min |
| [05-unschedulable.yaml](05-unschedulable.yaml) | cpu request `16` | PodUnschedulable | #expense-alerts | 2–3 min |
| [06-readiness-fail.yaml](06-readiness-fail.yaml) | nginx ×2, readinessProbe `GET /not-here` | PodNotReady, DeploymentReplicasMismatch | #expense-alerts | 3–4 min |
| [07-scale-backend-zero.md](07-scale-backend-zero.md) | `kubectl -n expense scale deploy/backend --replicas=0` | DeploymentScaledToZero, BackendDown (critical → e-mail), ProbeFailed | #expense-alerts | 1–3 min |
| [08-mysql-down.md](08-mysql-down.md) | `kubectl -n expense scale statefulset/mysql --replicas=0` | StatefulSetScaledToZero, MySQLDown (critical), backend PodNotReady, DeploymentReplicasMismatch, ProbeFailed | #expense-alerts | 1–4 min |
| [09-job-failed.yaml](09-job-failed.yaml) | Job busybox `exit 1`, `backoffLimit: 1` | JobFailed | #expense-alerts | ~1 min |
| [10-pvc-pending.yaml](10-pvc-pending.yaml) | PVC `storageClassName: gp3-typo` + Deployment mounting it | PodUnschedulable, PVCPending (later also DeploymentReplicasMismatch) | #expense-alerts | 2–5 min |
| [11-cpu-throttled.yaml](11-cpu-throttled.yaml) | `polinux/stress --cpu 1`, cpu limit 100m | ContainerCPUThrottled | #expense-alerts | 6–7 min |
| [12-memory-near-limit.yaml](12-memory-near-limit.yaml) | `polinux/stress --vm 1 --vm-bytes 58M --vm-hang 0`, limit 64Mi | ContainerMemoryNearLimit | #expense-alerts | 6–7 min |
| [13-unowned-namespace.yaml](13-unowned-namespace.yaml) | Namespace `sandbox-a` **without** `team` + the 01 crash loop in it | NamespaceWithoutOwner, PodCrashLooping (no team) | #platform-alerts | 2–3 min |
| [14-cluster-wide.md](14-cluster-wide.md) | `01` + `13` + the same crash loop in a second unowned namespace `sandbox-b` ([14-sandbox-b.yaml](14-sandbox-b.yaml)) | each owner its own; then ClusterWideImpact `[INCIDENT]` + platform e-mail | #expense-alerts, #platform-alerts | +1–2 min |
| [15-node-down.md](15-node-down.md) | Terminate the worker node **not** running `mysql-0` | NodeNotReady `[INCIDENT]` + e-mail; pod alerts on that node inhibited; BackendDown / SLO to #expense-alerts **only if** the app is really hurt | #platform-alerts | 1–2 min; node replaced in 3–5 min |

Slack titles show the route: `[FIRING] [expense] PodCrashLooping` (expense team),
`[FIRING] [platform] PodCrashLooping (sandbox-a)` (platform), `[INCIDENT] [FIRING] ClusterWideImpact`.
Critical alerts also go by e-mail: expense ones to `alert_email_expense`, platform ones to `alert_email_platform`.

Not paged on purpose (inhibition, kps values): `PodNotReady` while the same pod is crash-looping,
can't pull its image, can't be created or can't be scheduled; and every `Pod*` / `Container*`
alert of a node that is `NodeNotReady`. Team `Down` / SLO alerts are never inhibited.

## Where to look

Grafana → folder **Platform** → **Pod health** (namespace `expense`; for 13/14 pick All).

| Drill | Pod health panel | Command that shows the cause |
| --- | --- | --- |
| 01 | Now → Containers waiting, by reason (CrashLoopBackOff); Restarts | `kubectl -n expense logs deploy/drill-01-crashloop --previous` |
| 02 | Now → Containers waiting, by reason (ImagePullBackOff) | `kubectl -n expense describe pod drill-02-image-pull` (Events) |
| 03 | Now → Last termination reason (OOMKilled); Restarts | `kubectl -n expense describe pod drill-03-oomkilled` (Last State) |
| 04 | Now → Containers waiting, by reason (CreateContainerConfigError) | `kubectl -n expense describe pod drill-04-missing-secret-key` (Events) |
| 05 | Workloads → Unschedulable pods | `kubectl -n expense describe pod drill-05-unschedulable` (FailedScheduling) |
| 06 | Workloads → Not-ready pods; Deployments desired vs available | `kubectl -n expense describe pod -l app.kubernetes.io/name=drill-06-readiness-fail` |
| 07 | Workloads → Deployments desired vs available (backend 0 / 0) | `kubectl -n expense describe deploy backend` |
| 08 | Workloads → StatefulSets desired vs ready; Not-ready pods | `kubectl -n expense get pods,pvc` |
| 09 | Jobs & storage → Failed Jobs | `kubectl -n expense logs job/drill-09-job-failed` |
| 10 | Jobs & storage → PVC phase; Workloads → Unschedulable pods | `kubectl -n expense describe pvc drill-10-data` |
| 11 | Resources → CPU throttled % | `kubectl -n expense top pod drill-11-cpu-throttled` |
| 12 | Resources → Memory working set / limit % | `kubectl -n expense top pod drill-12-memory-near-limit` |
| 13 | Ownership → Namespace owners (sandbox-a: unowned); Firing by team | `kubectl get namespace -L team` |
| 14 | Ownership → Firing by team; Now → Firing alerts | `kubectl get pods -A -o wide \| grep -v -E 'Running\|Completed'` |
| 15 | Ownership → Nodes not ready; Now → Firing alerts (node column) | `kubectl describe node <node>` |

Alertmanager UI (`https://alertmanager.<your domain>`) shows every alert with its labels
(`team`, `namespace`, `node`) and, with "Inhibited" ticked, the ones that were held back.

## Run one

```bash
kubectl apply -f drills/01-crashloop.yaml
kubectl -n expense get pods -l drill=true -w     # watch it break
# ... wait for the Slack message, look at the dashboard ...
kubectl delete -f drills/01-crashloop.yaml       # undo: the alert resolves ([RESOLVED] message)
```

## Clean up everything

```bash
kubectl -n expense delete deploy,job,pod,pvc -l drill=true
kubectl delete namespace sandbox-a sandbox-b --ignore-not-found
kubectl -n expense scale deploy/backend --replicas=2       # if drill 07 was left running
kubectl -n expense scale statefulset/mysql --replicas=1    # if drill 08 was left running
```

`terraform plan` (laptop) must say **No changes** afterwards.
