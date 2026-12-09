#!/usr/bin/env bash
# Static checks of the monitoring config. Run on the workstation (Linux), from anywhere in the repo.
#
#   scripts/check.sh          no cluster needed (internet only, to fetch the kps chart):
#                               1. rules       promtool check rules + promtool test rules (both PrometheusRules)
#                               2. kps         helm template with the rendered values (sample domain/e-mails)
#                               3. alertmanager amtool check-config on the root config from that render
#                               4. routes      the six README route tests, against the root config with the
#                                              expense AlertmanagerConfig merged in the way the Operator does
#                               5. dashboards  every dashboard query parses (promtool)
#   scripts/check.sh --live   the six route tests against the config Alertmanager really runs
#                             (Secret alertmanager-kps-alertmanager-generated; needs kubectl access)
#
# Needs promtool, amtool, yq, jq, helm (the workstation userdata installs them); kubectl for --live.
# Exit code 0 only if every check passed; every failed check is listed at the end.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 2   # repo root

MODE="${1:-offline}"
case "$MODE" in
  offline | --live) ;;
  *) echo "usage: scripts/check.sh [--live]" >&2; exit 2 ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FAILED=()
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILED+=("$1"); }
# check <name> <command...>: runs it, shows its output only if it fails.
check() {
  local name="$1" out
  shift
  if out="$("$@" 2>&1)"; then pass "$name"; else printf '%s\n' "$out" | sed 's/^/      /'; fail "$name"; fi
}
section() { printf '\n==> %s\n' "$*"; }

need="amtool yq jq"
[ "$MODE" = offline ] && need="$need promtool helm"
[ "$MODE" = --live ] && need="$need kubectl"
for t in $need; do
  command -v "$t" >/dev/null || { echo "missing tool: $t (installed by the workstation userdata)" >&2; exit 2; }
done

# ---- The six route tests (README, "Verify the routing"). expected|labels --------
# "null" in a result means: stop, send nothing more. expense-slack,null = expense only.
ROUTE_TESTS='expense/expense-alerting/expense-slack,null|alertname=PodCrashLooping namespace=expense team=expense severity=warning
expense/expense-alerting/expense-critical,null|alertname=BackendDown namespace=expense team=expense severity=critical
platform|alertname=PodCrashLooping namespace=sandbox-a severity=warning
platform-incident|alertname=ClusterWideImpact team=platform severity=critical
platform-incident|alertname=NodeNotReady team=platform severity=critical node=x
expense/expense-alerting/expense-slack,platform|alertname=KubePersistentVolumeFillingUp team=platform namespace=expense severity=warning'

# route_tests <alertmanager config file> <label for the output>
route_tests() {
  local cfg="$1" tag="$2" expected labels got
  while IFS='|' read -r expected labels; do
    # shellcheck disable=SC2086 # labels are separate arguments on purpose
    got="$(amtool config routes test --config.file="$cfg" $labels 2>&1 | tr -d '\r')"
    if [ "$got" = "$expected" ]; then
      pass "$tag: $labels -> $got"
    else
      echo "      expected: $expected"
      echo "      got:      $got"
      fail "$tag: $labels"
    fi
  done <<<"$ROUTE_TESTS"
}

summary() {
  echo
  if [ "${#FAILED[@]}" -eq 0 ]; then
    echo "ALL CHECKS PASSED"
    exit 0
  fi
  echo "FAILED CHECKS (${#FAILED[@]}):"
  printf '  - %s\n' "${FAILED[@]}"
  exit 1
}

# ================================================================== --live
if [ "$MODE" = --live ]; then
  section "routes: the generated config in the cluster"
  if kubectl -n monitoring get secret alertmanager-kps-alertmanager-generated \
    -o jsonpath='{.data.alertmanager\.yaml\.gz}' | base64 -d | gunzip >"$WORK/am-live.yaml" 2>/dev/null &&
    [ -s "$WORK/am-live.yaml" ]; then
    pass "read Secret alertmanager-kps-alertmanager-generated"
    echo "      route order (top level): $(yq -o=json -I=0 '[.route.routes[] | .receiver + (select(.continue == true) | " (continue)" // "")]' "$WORK/am-live.yaml")"
    route_tests "$WORK/am-live.yaml" "live route"
  else
    fail "read Secret alertmanager-kps-alertmanager-generated (kubectl access? kps installed?)"
  fi
  summary
fi

# ================================================================== offline
# Sample values for the .tftpl files (Terraform fills in the real ones from terraform.tfvars).
SAMPLE_DOMAIN="example.com"
SAMPLE_FROM="lab.sender@gmail.com"
SAMPLE_PLATFORM="platform-team@example.com"
SAMPLE_EXPENSE="expense-team@example.com"

# render <file.tftpl> <out>: what templatefile() does for our variables. Fails on any other
# ${...}; afterwards undoes Terraform's escapes ($${ -> ${, %%{ -> %{).
render() {
  sed -e "s/\${domain}/$SAMPLE_DOMAIN/g" \
    -e "s/\${alert_email_from}/$SAMPLE_FROM/g" \
    -e "s/\${alert_email_platform}/$SAMPLE_PLATFORM/g" \
    -e "s/\${alert_email_expense}/$SAMPLE_EXPENSE/g" "$1" >"$2.tmp" || return 1
  if grep -n '\(^\|[^$]\)\${' "$2.tmp"; then
    echo "$1: unknown template variable (above)"
    return 1
  fi
  sed -e 's/\$\${/${/g' -e 's/%%{/%{/g' "$2.tmp" >"$2" && rm -f "$2.tmp"
}

# ---- 1. rules -------------------------------------------------------------------
section "1. rules (promtool)"
mkdir -p monitoring/tests/rendered   # git-ignored; the *-test.yml files read it
check "rules: extract .spec of both PrometheusRules" bash -c '
  yq ".spec" k8s/expense/monitoring/rules/expense-rules.yaml >monitoring/tests/rendered/expense-rules.yaml &&
  yq ".spec" k8s/platform/rules/pod-health.yaml >monitoring/tests/rendered/pod-health.yaml'
check "rules: promtool check rules" promtool check rules \
  monitoring/tests/rendered/expense-rules.yaml monitoring/tests/rendered/pod-health.yaml
check "rules: promtool test rules (expense-rules-test.yml, pod-health-test.yml)" bash -c \
  'cd monitoring/tests && promtool test rules expense-rules-test.yml pod-health-test.yml'

# ---- 2. kps: render + helm template ----------------------------------------------
section "2. kube-prometheus-stack (helm template)"
KPS_VERSION="$(awk '/^variable "kps_chart_version"/ { f = 1 } f && $1 == "default" { gsub(/"/, "", $3); print $3; exit }' terraform/variables.tf)"
check "kps: render kps-values.yaml.tftpl (sample values)" render k8s/platform/kps-values.yaml.tftpl "$WORK/kps-values.yaml"
check "kps: helm template kube-prometheus-stack ${KPS_VERSION:-?} (version from terraform/variables.tf)" bash -c "
  [ -n '$KPS_VERSION' ] &&
  helm template kps kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
    --version '$KPS_VERSION' -n monitoring -f '$WORK/kps-values.yaml' >'$WORK/kps.yaml'"

# expect <name> <yq expression over ALL documents of the rendered chart> <expected output>
expect() {
  local got
  got="$(yq ea "$2" "$WORK/kps.yaml" 2>&1 | tr -d '\r' | grep -v '^---$')"
  if [ "$got" = "$3" ]; then pass "$1"; else echo "      expected: $3"; echo "      got:      $got"; fail "$1"; fi
}
if [ -s "$WORK/kps.yaml" ]; then
  expect "kps: Prometheus enforcedNamespaceLabel = namespace" 'select(.kind == "Prometheus") | .spec.enforcedNamespaceLabel' "namespace"
  expect "kps: Alertmanager selects AlertmanagerConfigs labelled release=kps" 'select(.kind == "Alertmanager") | .spec.alertmanagerConfigSelector.matchLabels.release' "kps"
  expect "kps: Alertmanager matcher strategy OnNamespace" 'select(.kind == "Alertmanager") | .spec.alertmanagerConfigMatcherStrategy.type' "OnNamespace"
  expect "kps: no kubernetes-apps default rules" '[select(.kind == "PrometheusRule" and .metadata.name == "kps-kubernetes-apps")] | length' "0"
  expect "kps: KSM exports the namespace label team" 'select(.kind == "Deployment" and .metadata.name == "kps-kube-state-metrics") | .spec.template.spec.containers[0].args[] | select(test("labels-allowlist"))' "--metric-labels-allowlist=namespaces=[team]"
fi

# ---- 3. alertmanager root config ---------------------------------------------------
section "3. Alertmanager root config (amtool)"
check "alertmanager: extract the root config from Secret alertmanager-kps-alertmanager" bash -c "
  yq 'select(.kind == \"Secret\" and .metadata.name == \"alertmanager-kps-alertmanager\") | .data[\"alertmanager.yaml\"]' '$WORK/kps.yaml' |
    tr -d '\r' | grep -v '^---\$' | base64 -d >'$WORK/am-root.yaml' && [ -s '$WORK/am-root.yaml' ]"
check "alertmanager: amtool check-config (root config)" amtool check-config "$WORK/am-root.yaml"

# ---- 4. routes: emulated Operator merge ------------------------------------------
# The Operator puts each AlertmanagerConfig's route IN FRONT of the root routes, with a
# namespace="<its namespace>" matcher (OnNamespace) and continue: true; receivers are
# renamed <namespace>/<name>/<receiver>. Built here from the rendered expense file, so the
# emulation follows that file. The real result: scripts/check.sh --live.
section "4. routes (root config + expense AlertmanagerConfig, merged like the Operator)"
check "routes: render alertmanagerconfig.yaml.tftpl (sample values)" \
  render k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl "$WORK/amc.yaml"
check "routes: build the emulated generated config" bash -c "
  export AMC_PREFIX=\"\$(yq '.metadata.namespace + \"/\" + .metadata.name + \"/\"' '$WORK/amc.yaml')\" &&
  export TEAM_ROUTE=\"\$(yq -o=json -I=0 '{
      \"receiver\": strenv(AMC_PREFIX) + .spec.route.receiver,
      \"matchers\": [\"namespace=\\\"\" + .metadata.namespace + \"\\\"\"],
      \"continue\": true,
      \"routes\": [.spec.route.routes[] | {
        \"receiver\": strenv(AMC_PREFIX) + .receiver,
        \"matchers\": [.matchers[] | .name + (.matchType // \"=\") + \"\\\"\" + .value + \"\\\"\"]}]
    }' '$WORK/amc.yaml')\" &&
  export TEAM_RECEIVERS=\"\$(yq -o=json -I=0 '[.spec.receivers[] | {\"name\": strenv(AMC_PREFIX) + .name}]' '$WORK/amc.yaml')\" &&
  yq '.route.routes = [env(TEAM_ROUTE)] + .route.routes | .receivers += env(TEAM_RECEIVERS)' '$WORK/am-root.yaml' >'$WORK/am-emulated.yaml' &&
  amtool check-config '$WORK/am-emulated.yaml'"
if [ -s "$WORK/am-emulated.yaml" ]; then
  route_tests "$WORK/am-emulated.yaml" "route"
else
  fail "route tests skipped: no emulated config"
fi

# ---- 5. dashboards ------------------------------------------------------------------
# Every "expr" of every dashboard, Grafana variables replaced ($__rate_interval -> 5m,
# $__range -> 1h, $__interval -> 1m, any other $var -> .*), checked as recording rules.
section "5. dashboard queries (promtool)"
check "dashboards: valid JSON" bash -c 'for f in k8s/*/dashboards/*.json; do jq empty "$f" || { echo "$f"; exit 1; }; done'
check "dashboards: every query parses" bash -c "
  jq -s '{groups: [{name: \"dashboards\", rules: ([.[] | .. | objects | select(has(\"expr\")) | .expr | strings]
      | map(gsub(\"\\\\\$__rate_interval\"; \"5m\") | gsub(\"\\\\\$__range\"; \"1h\") | gsub(\"\\\\\$__interval\"; \"1m\")
            | gsub(\"\\\\\$[A-Za-z_][A-Za-z0-9_]*\"; \".*\"))
      | to_entries | map({record: (\"dashboard:query\" + (.key | tostring)), expr: .value}))}]}' \
    k8s/*/dashboards/*.json >'$WORK/dashboard-queries.json' &&
  echo \"\$(jq '.groups[0].rules | length' '$WORK/dashboard-queries.json') queries\" &&
  promtool check rules '$WORK/dashboard-queries.json'"

summary
