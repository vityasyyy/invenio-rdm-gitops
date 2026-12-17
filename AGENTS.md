# invenio-rdm-gitops

Single-cluster GitOps repository managing InvenioRDM and its supporting platform
stack on RKE2 (`btd`) via ArgoCD (App-of-Apps).

## Directory Map

| Path | Role |
|---|---|
| `argocd/root.yaml` | Root `apps` Application (`prune: true`, `selfHeal: true`) |
| `argocd/bootstrap/` | Bootstrap Helm App-of-Apps chart (`values.yaml` registry for all 17 child Applications, sync-wave ordered, centralized `syncPolicy`/`retry` & `manifest-generate-paths`) |
| `k8s/apps/invenio/` | InvenioRDM Deployments, Config, HPA, IngressRoutes, PostSync hook, `image-pin/` |
| `k8s/dependencies/` | Stateful data layer: `postgresql` (CNPG), `opensearch`, `redis` |
| `k8s/infra/` | Platform stack: `argocd`, `argocd-image-updater`, `alloy`, `cloudflared`, `loki`, `minio`, `monitoring`, `sealed-secrets`, `security`, `traefik`, `velero` |
| `external-lb/` | External Cloudflare Tunnel Terraform + credential bootstrap (not K8s manifests) |
| `scripts/` & `scripts/tests/` | CI validators, manifest renderers, `deployment-verifier.py`, and contract test suite |
| `app/` | InvenioRDM custom container image build context (`Dockerfile`, `Pipfile`, `site/`, `templates/`, `static/`, `assets/`, `app_data/`, `translations/`) built by `.github/workflows/build-image.yaml` |

## Common Commands

Use `Taskfile.yaml` (`brew install go-task`, then `task --list`) or run the underlying commands directly:

```bash
task lint                 # yamllint argocd/ k8s/
task test                 # python3 -m unittest discover -s scripts/tests
task validate-monitoring  # promtool + amtool + dashboard/alert contract checks
task validate-all         # core local CI gate (lint + velero + unittest + monitoring + kustomize)
task render               # bash scripts/ci-render-manifests.sh
task rotate-ghcr          # seal GHCR pull & image-updater secrets via kubeseal
task argocd-status        # live ArgoCD Application sync/health table
task alerts-active        # live Alertmanager active alerts
```

## Rules & Invariants

- **Never commit plaintext secrets.** Keep local material under gitignored `secrets/`; seal with `scripts/generate-sealed-secrets.sh` (`kubeseal`) and commit only `SealedSecret` YAML.
- **Never push directly to `main`.** Open a PR; branch protection requires `Validate Infrastructure` checks. After merge, verify post-merge `Deploy Verify`.
- **Keep `k8s/` and `argocd/` paths stable.** Live ArgoCD runs `prune: true`, contract tests pin manifest paths, and thesis experiments reference `k8s/apps/invenio` and `k8s/infra/argocd`.
- **Image pinning:** Application workloads inherit an immutable `@sha256:` digest via `k8s/apps/invenio/image-pin/kustomization.yaml`.
- **Monitoring changes:** Always update/run `k8s/infra/monitoring/tests/*.test.yaml` (`promtool test rules`) and `scripts/ci-validate-monitoring.sh`.
- **Scheduler safety:** `invenio-scheduler` is a singleton (`replicas: 1`, `strategy: Recreate`); never scale or switch to RollingUpdate.

## Docs

- Operational runbooks and triage: [README.md](README.md) and [docs/operations.md](docs/operations.md).
