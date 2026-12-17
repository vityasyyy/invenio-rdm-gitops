#!/usr/bin/env bash
# Validates monitoring dashboards (JSON + single folder + uid/title/tags),
# alert rules (exact group/rule contract and severity/summary/runbook/dashboard/
# for annotations), the native-Discord receiver CR (Watchdog must NOT route to
# Discord, issue #110; messages must render empty-annotation fallbacks), and the
# absence of the deleted bridge stack. Issue #105 adds: invenio-SM absence, matchers-only routing,
# and source-key pins for every new scrape (velero, cloudflared, minio,
# opensearch, traefik, argocd, postgres PodMonitor).
# Exit non-zero on violation.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MON="${REPO_ROOT}/k8s/infra/monitoring"

python3 - "$MON" <<'PY'
import json, os, subprocess, sys, tempfile, yaml

mon = sys.argv[1]
REPO_ROOT = mon.rstrip("/").removesuffix("/k8s/infra/monitoring")
errors = []
def err(msg):
    errors.append(msg)
    print(f"✗ {msg}")

dash_path = os.path.join(mon, "resources", "grafana-dashboards.yaml")
docs = [d for d in yaml.safe_load_all(open(dash_path)) if d]
panels_seen = 0
dashboard_exprs = []
dashboard_uids = set()
def _exprs(value):
    if isinstance(value, dict):
        for key, item in value.items():
            if key == "expr" and isinstance(item, str):
                yield item
            else:
                yield from _exprs(item)
    elif isinstance(value, list):
        for item in value:
            yield from _exprs(item)

for cm in docs:
    meta = cm.get("metadata", {})
    folder = ((meta.get("annotations") or {}).get("grafana_folder"))
    if folder != "InvenioRDM":
        err(f"ConfigMap {meta.get('name')}: grafana_folder is {folder!r}, want 'InvenioRDM'")
    for key, blob in (cm.get("data") or {}).items():
        try:
            d = json.loads(blob)
        except json.JSONDecodeError as e:
            err(f"{meta.get('name')}/{key}: invalid JSON: {e}")
            continue
        panels_seen += 1
        dashboard_exprs.extend(_exprs(d))
        dashboard_uids.add(d.get("uid"))
        for field in ("uid", "title", "tags"):
            if field not in d:
                err(f"{meta.get('name')}/{key}: missing {field!r}")
        if d.get("title", "")[:2] not in ("00", "01", "02", "03", "04", "05"):
            err(f"{meta.get('name')}/{key}: title {d.get('title')!r} must start with 00/01/02/03/04/05")
if panels_seen != 6:
    err(f"want exactly 6 dashboards, found {panels_seen}")
if "gitops-reconciliation" not in dashboard_uids:
    err("missing dashboard uid 'gitops-reconciliation' (05 GitOps & Reconciliation)")
if not any('up{job="argocd-metrics"}' in expr for expr in dashboard_exprs):
    err("GitOps dashboard must show argocd-metrics scrape health")
if any("velero_backup_timestamp" in expr for expr in dashboard_exprs):
    err("Grafana dashboard query uses nonexistent velero_backup_timestamp")
if not any("kube_customresource_velero_backup_completion_timestamp" in expr for expr in dashboard_exprs):
    err("Grafana dashboards must query required production completion timestamps")
if any("time() - velero_backup_last_successful_timestamp" in expr for expr in dashboard_exprs):
    err("Grafana dashboards must not derive freshness from the global success gauge")

rules = yaml.safe_load(open(os.path.join(mon, "resources", "alerts.yaml")))["spec"]["groups"]
rule_test_paths = sorted(
    os.path.join(mon, "tests", name)
    for name in os.listdir(os.path.join(mon, "tests"))
    if name.endswith(".test.yaml")
)
if not rule_test_paths:
    err("no Prometheus rule regression tests found under tests/")
for rule_test_path in rule_test_paths:
    try:
        with tempfile.TemporaryDirectory(prefix="monitoring-rules-") as tmp:
            rules_path = os.path.join(tmp, "alerts.yaml")
            test_path = os.path.join(tmp, os.path.basename(rule_test_path))
            with open(rules_path, "w") as fh:
                yaml.safe_dump({"groups": rules}, fh, sort_keys=False)
            rule_tests = yaml.safe_load(open(rule_test_path))
            rule_tests["rule_files"] = [rules_path]
            with open(test_path, "w") as fh:
                yaml.safe_dump(rule_tests, fh, sort_keys=False)
            result = subprocess.run(
                ["promtool", "test", "rules", test_path],
                text=True, capture_output=True,
            )
        if result.returncode:
            err(f"promtool tests failed for {os.path.basename(rule_test_path)}:\n{result.stdout}{result.stderr}")
        else:
            print(result.stdout.strip())
    except FileNotFoundError:
        err("promtool is required to run Prometheus rule regression tests")

n_alerts = 0
for group in rules:
    for rule in group.get("rules", []):
        if "alert" not in rule:
            continue
        n_alerts += 1
        name = rule["alert"]
        labels = rule.get("labels", {})
        ann = rule.get("annotations", {})
        if labels.get("severity") not in ("critical", "warning"):
            err(f"alert {name}: severity must be critical|warning")
        for field in ("summary", "description", "runbook_url", "dashboard"):
            if not ann.get(field):
                err(f"alert {name}: missing annotation {field!r}")
        if "for" not in rule:
            err(f"alert {name}: missing anti-flap 'for:'")
if n_alerts == 0:
    err("no alert rules found")

# Argo/GitOps alerts: pin the exact expressions, anti-flap windows and severity
# so a dashboard-only scrape cannot silently ship without actionable alerts.
argo_group = next((group for group in rules if group.get("name") == "argocd"), None)
if argo_group is None:
    err("alerts.yaml must define the argocd group")
else:
    expected_argo = {
        "ArgoCDAppNotSynced": ('argocd_app_info{sync_status!="Synced"} == 1', "10m", "warning"),
        "ArgoCDAppUnhealthy": ('argocd_app_info{health_status!="Healthy"} == 1', "10m", "warning"),
        "ArgoCDOperationStuck": ('argocd_app_info{operation="Running"} == 1', "20m", "warning"),
        "ArgoMetricsScrapeMissing": ('absent(up{job="argocd-metrics"}) or up{job="argocd-metrics"} == 0', "10m", "critical"),
    }
    argo_rules = {
        rule.get("alert"): rule
        for rule in argo_group.get("rules", [])
        if rule.get("alert")
    }
    if set(argo_rules) != set(expected_argo):
        err(f"argocd alert rules are {sorted(argo_rules)}, want {sorted(expected_argo)}")
    for name, (expr, duration, severity) in expected_argo.items():
        rule = argo_rules.get(name)
        if rule is None:
            continue
        if rule.get("expr") != expr:
            err(f"{name}: expr must be {expr!r}")
        if rule.get("for") != duration:
            err(f"{name}: for must be {duration!r}")
        if (rule.get("labels") or {}).get("severity") != severity:
            err(f"{name}: severity must be {severity!r}")
        description = (rule.get("annotations") or {}).get("description", "")
        if not name.startswith("ArgoMetrics") and "{{ $labels.name }}" not in description:
            err(f"{name}: description must name the application label")

values = yaml.safe_load(open(os.path.join(mon, "values.yaml")))
node_exporter_tolerations = (values.get("prometheus-node-exporter") or {}).get("tolerations") or []
if not any(t.get("operator") == "Exists" and t.get("effect") == "NoSchedule" for t in node_exporter_tolerations):
    err("prometheus-node-exporter.tolerations must preserve the NoSchedule toleration")
if not any(t.get("key") == "CriticalAddonsOnly" and t.get("operator") == "Exists" and t.get("effect") == "NoExecute" for t in node_exporter_tolerations):
    err("prometheus-node-exporter.tolerations must tolerate CriticalAddonsOnly:NoExecute")
if (values.get("nodeExporter") or {}).get("tolerations"):
    err("nodeExporter.tolerations is not the prometheus-node-exporter subchart key")

# Issue #139: required backup freshness needs Velero Backup/Schedule status,
# not CR creation timestamps (storage resync recreates old CRs).
ksm = values.get("kube-state-metrics") or {}
crs = ksm.get("customResourceState") or {}
if crs.get("enabled") is not True:
    err("kube-state-metrics.customResourceState.enabled must be true")
else:
    crs_config = crs.get("config") or {}
    crs_resources = {
        item.get("groupVersionKind", {}).get("kind"): item
        for item in (crs_config.get("spec") or {}).get("resources", [])
    }
    backup_metrics = {
        metric.get("name")
        for metric in (crs_resources.get("Backup") or {}).get("metrics", [])
    }
    schedule_metrics = {
        metric.get("name")
        for metric in (crs_resources.get("Schedule") or {}).get("metrics", [])
    }
    if not {"velero_backup_creation_timestamp",
            "velero_backup_start_timestamp",
            "velero_backup_completion_timestamp"} <= backup_metrics:
        err("KSM Backup custom metrics must expose creation, start and completion timestamps")
    if "velero_schedule_status_last_backup_timestamp" not in schedule_metrics:
        err("KSM Schedule custom metrics must expose status.lastBackup")
    extra_rules = (ksm.get("rbac") or {}).get("extraRules") or []
    if not any(
        "velero.io" in rule.get("apiGroups", [])
        and {"backups", "schedules"} <= set(rule.get("resources", []))
        for rule in extra_rules
    ):
        err("KSM RBAC must allow list/watch on velero.io backups and schedules")
try:
    cr = yaml.safe_load(open(os.path.join(mon, "resources", "discord-receivers.yaml")))
except FileNotFoundError:
    err("discord-receivers.yaml missing")
    cr = None
if cr is None:
    cr_receivers = set()
elif cr.get("kind") != "AlertmanagerConfig":
    err("discord-receivers.yaml kind must be AlertmanagerConfig")
    cr = None
    cr_receivers = set()
else:
    cr_receivers = {r.get("name") for r in cr.get("spec", {}).get("receivers", [])}
route = values["alertmanager"]["config"]["route"]
receivers = {r.get("name") for r in values["alertmanager"]["config"].get("receivers", [])}
# Base Secret must be valid standalone: root-only route, base receivers only.
if route.get("receiver") != "null":
    err(f"base root receiver is {route.get('receiver')!r}, want 'null'")
if route.get("routes"):
    err("base route must be root-only — tier sub-routes live in the AlertmanagerConfig CR")
if "discord-critical" in receivers or "discord-warning" in receivers:
    err("base receivers must be [null] only — discord receivers live in the AlertmanagerConfig CR")
if not values["alertmanager"]["config"].get("inhibit_rules"):
    err("alertmanager config has no inhibit_rules")
# Matcher strategy None keeps the CR route cluster-wide (default OnNamespace
# would gate it to namespace=monitoring and drop cross-namespace alerts).
strat = ((values.get("alertmanager") or {}).get("alertmanagerSpec") or {}).get("alertmanagerConfigMatcherStrategy") or {}
if strat.get("type") != "None":
    err(f"alertmanagerConfigMatcherStrategy.type is {strat.get('type')!r}, want 'None'")

def _matchers(route):
    return {m.get("name"): m.get("value") for m in route.get("matchers", [])}

if cr is not None:
    crspec = cr.get("spec", {})
    if cr_receivers != {"discord-critical", "discord-warning", "blackhole"}:
        err(f"CR receivers are {cr_receivers}, want exactly discord-critical + discord-warning + blackhole")
    cr_route = crspec.get("route") or {}
    if not cr_route.get("routes"):
        err("CR spec.route must carry the tier sub-routes")
    else:
        # Heartbeats to blackhole by design (issues #110, #123): Watchdog and
        # InfoInhibitor carry severity `none`, which matches neither tier
        # sub-route — but the CR root route has no matchers, so without
        # explicit blackhole routes they land in discord-warning (InfoInhibitor
        # reached Discord live 2026-09-15). A heartbeat route to any Discord
        # receiver reintroduces channel spam. Silence is covered by
        # NotificationsFailing, the pipecheck hook, and up-based target alerts.
        # The receiver is named `blackhole` (not `null`) because the base
        # Secret already owns `null` and duplicate names are invalid.
        for hb in ("Watchdog", "InfoInhibitor"):
            hbr = [r for r in cr_route["routes"] if _matchers(r).get("alertname") == hb]
            if not hbr:
                err(f"{hb} must route to the blackhole receiver (no route found)")
            elif hbr[0].get("receiver") != "blackhole":
                err(f"{hb} must not route to Discord (found receiver {hbr[0].get('receiver')!r})")
        info_routes = [r for r in cr_route["routes"] if _matchers(r).get("severity") == "info"]
        if not info_routes or info_routes[0].get("receiver") != "blackhole":
            err("severity=info alerts must route to the blackhole receiver so info noise does not fall through to discord-warning")
        for r in cr_route["routes"]:
            if r.get("receiver") not in cr_receivers:
                err(f"CR route references unknown receiver {r.get('receiver')!r}")
    for r in crspec.get("receivers", []):
        if r.get("name") == "blackhole":
            if r.get("discordConfigs") or r.get("webhookConfigs"):
                err("CR receiver blackhole must stay empty (blackhole)")
            continue
        dcs = r.get("discordConfigs", [])
        if not dcs:
            err(f"CR receiver {r.get('name')}: no discordConfigs")
        for dc in dcs:
            url = (dc.get("apiURL") or {})
            if url.get("name") != "alertmanager-discord-webhook" or not url.get("key"):
                err(f"CR receiver {r.get('name')}: apiURL must keyRef the sealed alertmanager-discord-webhook Secret")
            message = str(dc.get("message", ""))
            if "No description available." not in message or ".Labels.alertname" not in message:
                err(f"CR receiver {r.get('name')}: message must provide useful annotation fallbacks")

for dead in ("alertmanager-discord-deployment.yaml",
             "alertmanager-discord-service.yaml",
             "alertmanager-discord-netpol.yaml"):
    if os.path.exists(os.path.join(mon, dead)):
        err(f"bridge file {dead} must be deleted")

kus = open(os.path.join(mon, "kustomization.yaml")).read()
if "discord-receivers.yaml" not in kus:
    err("kustomization.yaml must list discord-receivers.yaml")
if "alertmanager-egress-netpol.yaml" not in kus:
    err("kustomization.yaml must list alertmanager-egress-netpol.yaml")
if "pipecheck-egress-netpol.yaml" not in kus:
    err("kustomization.yaml must list pipecheck-egress-netpol.yaml")
for dead in ("alertmanager-discord-deployment.yaml",
             "alertmanager-discord-service.yaml",
             "alertmanager-discord-netpol.yaml"):
    if dead in kus:
        err(f"kustomization.yaml must not list {dead}")

grafana_flag = values.get("grafana", {}).get("defaultDashboardsEnabled", True)
if grafana_flag is not False:
    err("grafana.defaultDashboardsEnabled must be false (drop chart-bundled dashboard noise)")

# Issue #105: no old-style Alertmanager routing keys remain (match:/match_re: in
# routes, source/target_match(_re): in inhibit rules). Anchored exact-key match
# so matchNames/matchLabels/matchers never trip it.
import re
_old_route_key = re.compile(r"(?m)^\s*(match|match_re|source_match|source_match_re|target_match|target_match_re)\s*:")
for fname in ("values.yaml", "resources/discord-receivers.yaml"):
    body = open(os.path.join(mon, fname)).read()
    for m in _old_route_key.finditer(body):
        err(f"{fname}: old-style routing key {m.group(1)!r} — use matchers: (issue #105)")

# Issue #105: invenio-web ServiceMonitor is deleted (endpoint serves nothing).
if os.path.exists(os.path.join(mon, "invenio-servicemonitor.yaml")):
    err("invenio-servicemonitor.yaml must be deleted (endpoint serves nothing)")
if "invenio-servicemonitor.yaml" in kus:
    err("kustomization.yaml must not list invenio-servicemonitor.yaml")

# Verify every required scrape target is wired in source so regressions fail CI.
def _load(rel):
    with open(os.path.join(REPO_ROOT, rel)) as fh:
        return yaml.safe_load(fh)

vel = _load("k8s/infra/velero/resources/velero-servicemonitor.yaml")
if vel.get("kind") != "ServiceMonitor" or (vel.get("metadata", {}).get("labels") or {}).get("release") != "monitoring":
    err("velero-servicemonitor.yaml must be a ServiceMonitor labelled release: monitoring")
elif vel["spec"]["endpoints"][0].get("port") != "http-monitoring":
    err("velero ServiceMonitor must scrape port http-monitoring (:8085)")

cf_svc = _load("k8s/infra/cloudflared/resources/cloudflared-service.yaml")
cf_sm = _load("k8s/infra/cloudflared/resources/cloudflared-servicemonitor.yaml")
if [p.get("port") for p in cf_svc["spec"].get("ports", [])] != [8080]:
    err("cloudflared Service must expose port 8080")
if cf_sm.get("kind") != "ServiceMonitor" or (cf_sm.get("metadata", {}).get("labels") or {}).get("release") != "monitoring":
    err("cloudflared-servicemonitor.yaml must be a ServiceMonitor labelled release: monitoring")
elif cf_sm["spec"]["endpoints"][0].get("port") != "metrics":
    err("cloudflared ServiceMonitor must scrape port name metrics")

mino = _load("k8s/infra/minio/values.yaml")["metrics"]["serviceMonitor"]
if mino.get("includeNode") is not True:
    err("minio metrics.serviceMonitor.includeNode must be true (else only an unselected Probe renders)")
if (mino.get("additionalLabels") or {}).get("release") != "monitoring":
    err("minio metrics.serviceMonitor.additionalLabels.release must be monitoring")

for rel in ("k8s/dependencies/opensearch/values.yaml",):
    osv = _load(rel)
    if "metricsExporter" in osv:
        err(f"{rel}: stale metricsExporter key (chart 2.32.0 has no such key)")
    if osv.get("serviceMonitor", {}).get("enabled") is not False:
        err(f"{rel}: chart ServiceMonitor must be disabled; the local monitor owns deduplication")
    if not (osv.get("plugins", {}).get("installList") or []):
        err(f"{rel}: plugins.installList must carry the verified exporter zip")
from pathlib import Path
sys.path.insert(0, os.path.join(REPO_ROOT, "scripts"))
from argocd_apps import load_application
argo_os = load_application(Path(REPO_ROOT), "invenio-opensearch")
if argo_os["spec"]["sources"][0].get("helm") != {"valueFiles": ["$values/k8s/dependencies/opensearch/values.yaml"]}:
    err("OpenSearch must consume its authoritative values file without inline overrides")
os_monitor = _load("k8s/dependencies/opensearch/resources/servicemonitor.yaml")
if os_monitor["metadata"]["name"] != "opensearch-cluster-master-service-monitor":
    err("OpenSearch ServiceMonitor identity must remain stable")
if os_monitor["metadata"].get("labels", {}).get("release") != "monitoring":
    err("OpenSearch ServiceMonitor must be selected by monitoring")
if os_monitor["spec"]["endpoints"][0].get("relabelings") != [{
    "sourceLabels": ["__meta_kubernetes_service_name"], "action": "keep", "regex": "opensearch-cluster-master"
}]:
    err("OpenSearch must scrape only the ordinary Service, not the duplicate headless endpoint")

trm = _load("k8s/infra/traefik/values.yaml")["metrics"]["prometheus"]
if (trm.get("service") or {}).get("enabled") is not True:
    err("traefik metrics.prometheus.service.enabled must be true")
if (trm.get("serviceMonitor") or {}).get("enabled") is not True:
    err("traefik metrics.prometheus.serviceMonitor.enabled must be true")
if ((trm.get("serviceMonitor") or {}).get("additionalLabels") or {}).get("release") != "monitoring":
    err("traefik serviceMonitor.additionalLabels.release must be monitoring")

pgc_docs = list(yaml.safe_load_all(open(os.path.join(REPO_ROOT, "k8s/dependencies/postgresql/resources/cluster.yaml"))))
pgc = next(d for d in pgc_docs if d and d.get("kind") == "Cluster")
if "enablePodMonitor" in (pgc["spec"].get("monitoring") or {}):
    err("postgresql cluster.yaml must not set monitoring.enablePodMonitor (kept the app OutOfSync; manual PodMonitor owns the scrape)")
if os.path.exists(os.path.join(REPO_ROOT, "k8s/dependencies/postgresql/resources/postgres-podmonitor.yaml")):
    err("postgres-podmonitor.yaml must not exist (name collides with the CNPG-operator-owned object; use postgres-metrics-podmonitor.yaml)")
pgm = _load("k8s/dependencies/postgresql/resources/postgres-metrics-podmonitor.yaml")
if pgm.get("kind") != "PodMonitor" or (pgm.get("metadata", {}).get("labels") or {}).get("release") != "monitoring":
    err("postgres-metrics-podmonitor.yaml must be a PodMonitor labelled release: monitoring")
elif (pgm["spec"].get("selector", {}).get("matchLabels") or {}).get("cnpg.io/cluster") != "postgres":
    err("postgres-metrics PodMonitor must select matchLabels cnpg.io/cluster: postgres")

# Issue #112: standalone traefik scrape (the chart SM drops every target).
trsm = _load("k8s/infra/monitoring/resources/traefik-servicemonitor.yaml")
if trsm.get("kind") != "ServiceMonitor" or (trsm.get("metadata", {}).get("labels") or {}).get("release") != "monitoring":
    err("traefik-servicemonitor.yaml must be a ServiceMonitor labelled release: monitoring")
elif (trsm["spec"].get("selector", {}).get("matchLabels") or {}).get("app.kubernetes.io/component") != "metrics":
    err("traefik ServiceMonitor must select the dedicated metrics Service (app.kubernetes.io/component: metrics)")
if "traefik-servicemonitor.yaml" not in kus:
    err("kustomization.yaml must list traefik-servicemonitor.yaml")

# ArgoCD application-controller scrape. The selector uses the live Service
# labels: the kustomize labels transformer owns `name: argocd`, while ArgoCD's
# tracking label supplies `instance: argocd-self`.
argosm = _load("k8s/infra/monitoring/resources/argocd-servicemonitor.yaml")
if argosm.get("kind") != "ServiceMonitor" or (argosm.get("metadata", {}).get("labels") or {}).get("release") != "monitoring":
    err("argocd-servicemonitor.yaml must be a ServiceMonitor labelled release: monitoring")
else:
    argo_spec = argosm.get("spec", {})
    if (argo_spec.get("selector", {}).get("matchLabels") or {}) != {
        "app.kubernetes.io/component": "metrics",
        "app.kubernetes.io/name": "argocd",
        "app.kubernetes.io/instance": "argocd-self",
    }:
        err("argocd ServiceMonitor selector must match the argocd-metrics Service labels")
    if (argo_spec.get("namespaceSelector", {}).get("matchNames") or []) != ["argocd"]:
        err("argocd ServiceMonitor namespaceSelector.matchNames must be [argocd]")
    endpoints = argo_spec.get("endpoints") or []
    if not endpoints:
        err("argocd ServiceMonitor must define the metrics endpoint")
    else:
        endpoint = endpoints[0]
        if endpoint.get("port") != "metrics" or endpoint.get("path") != "/metrics":
            err("argocd ServiceMonitor must scrape port metrics at /metrics")
        if endpoint.get("interval") != "30s" or endpoint.get("scrapeTimeout") != "10s":
            err("argocd ServiceMonitor must use interval 30s and scrapeTimeout 10s")
        if endpoint.get("relabelings") != [{
            "action": "replace",
            "targetLabel": "job",
            "replacement": "argocd-metrics",
        }]:
            err("argocd ServiceMonitor must pin job=argocd-metrics for scrape-missing alerting")
if "argocd-servicemonitor.yaml" not in kus:
    err("kustomization.yaml must list argocd-servicemonitor.yaml")

# Issue #112: scrape ingress allows (default-deny namespaces).
velkus = open(os.path.join(REPO_ROOT, "k8s/infra/velero/kustomization.yaml")).read()
if "velero-scrape-netpol.yaml" not in velkus:
    err("velero kustomization must list velero-scrape-netpol.yaml")
mina = open(os.path.join(REPO_ROOT, "k8s/infra/security/resources/network-policies/minio-allow.yaml")).read()
if "kubernetes.io/metadata.name: monitoring" not in mina:
    err("minio-allow.yaml must admit the monitoring namespace (Prometheus scrape :9000)")

# Issue #117: Prometheus egress allowlist must cover every scraped port, and
# traefik ns must admit the scrape. Missing ports fail closed with timeouts.
# Issue #119: infra scrapes add pod ports (coredns :9153, operator :10250)
# plus a host-subnet ipBlock for targets no namespaceSelector can match
# (kubelet :10250, node-exporter :9100 hostNetwork, controller :10257,
# scheduler :10259, etcd :2381). Kube-proxy :10249 deliberately absent — no
# live targets observed (least-privilege: add only on evidence).
monallow = open(os.path.join(REPO_ROOT, "k8s/infra/security/resources/network-policies/monitoring-allow.yaml")).read()
for port in ("8082", "8085", "9000", "9100", "9153", "10250", "10257", "10259", "2381"):
    if f"port: {port}" not in monallow:
        err(f"monitoring-allow.yaml allow-prometheus-egress must include port {port}")
if "10.17.117.0/24" not in monallow:
    err("monitoring-allow.yaml allow-prometheus-egress must carry the node-subnet ipBlock (issue #119)")

argocd_policies = {
    doc["metadata"]["name"]: doc
    for doc in yaml.safe_load_all(open(os.path.join(
        REPO_ROOT,
        "k8s/infra/security/resources/network-policies/argocd-allow.yaml",
    )))
    if doc
}
argo_metrics_policy = argocd_policies.get("allow-monitoring-to-argocd-metrics")
if argo_metrics_policy is None:
    err("argocd-allow.yaml must define allow-monitoring-to-argocd-metrics")
else:
    argo_spec = argo_metrics_policy.get("spec") or {}
    if (argo_spec.get("podSelector", {}).get("matchLabels") or {}).get(
        "app.kubernetes.io/name"
    ) != "argocd-application-controller":
        err("argocd metrics policy must select app.kubernetes.io/name: argocd-application-controller")
    if argo_spec.get("policyTypes") != ["Ingress"]:
        err("argocd metrics policy must be Ingress-only")
    ingress = (argo_spec.get("ingress") or [{}])[0]
    source = (ingress.get("from") or [{}])[0]
    if (source.get("namespaceSelector", {}).get("matchLabels") or {}).get(
        "kubernetes.io/metadata.name"
    ) != "monitoring":
        err("argocd metrics policy must admit the monitoring namespace")
    if (source.get("podSelector", {}).get("matchLabels") or {}).get(
        "app.kubernetes.io/name"
    ) != "prometheus":
        err("argocd metrics policy must admit only the Prometheus pod")
    if ingress.get("ports") != [{"port": 8082, "protocol": "TCP"}]:
        err("argocd metrics policy must allow only TCP 8082")

# Issue #123: RKE2 binds controller-manager :10257, scheduler :10259 and etcd
# :2381 to localhost (live `connection refused` 2026-09-15) — the chart must
# not create those monitors, or their TargetDown warnings spam Discord
# forever. The matching alert rules are already off in values.yaml.
for comp in ("kubeEtcd", "kubeScheduler", "kubeControllerManager"):
    block = values.get(comp) or {}
    if block.get("enabled", True):
        err(f"values.yaml {comp}.enabled must be false (RKE2 localhost-only, issue #123)")
seckus = open(os.path.join(REPO_ROOT, "k8s/infra/security/kustomization.yaml")).read()
if "network-policies/traefik-allow.yaml" not in seckus:
    err("security kustomization must list network-policies/traefik-allow.yaml")

if errors:
    print(f"\nFAILED: {len(errors)} violation(s)")
    sys.exit(1)
print(f"OK: {panels_seen} dashboards, {n_alerts} alerts, native-Discord routing valid")
PY

python3 "${REPO_ROOT}/scripts/tests/test_monitoring_alerts.py"
