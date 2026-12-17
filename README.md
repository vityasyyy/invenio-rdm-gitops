# InvenioRDM GitOps Infrastructure

[![Validate Infrastructure](https://github.com/vityasyyy/invenio-rdm-gitops/actions/workflows/validate-infra.yaml/badge.svg)](https://github.com/vityasyyy/invenio-rdm-gitops/actions/workflows/validate-infra.yaml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Single-cluster GitOps repository managing the UGM InvenioRDM research data repository and its supporting platform stack on RKE2 via ArgoCD (App-of-Apps). Public traffic enters exclusively through Cloudflare Tunnel, so the cluster exposes no inbound firewall ports.

> **Start here:** Read [`AGENTS.md`](AGENTS.md) for quick commands and repository invariants, [`docs/architecture-guide.md`](docs/architecture-guide.md) for system internals and failure boundaries, [`docs/repository-map.md`](docs/repository-map.md) for component ownership, and [`docs/operations.md`](docs/operations.md) for runbooks and triage.

## Architecture

```mermaid
flowchart TD
    Users[Users and API clients] --> CF[Cloudflare edge]
    CF --> Tunnel[cloudflared]
    Tunnel --> Traefik[Traefik]
    Traefik --> Web[invenio-web]
    Traefik --> ArgoUI[ArgoCD UI]
    Traefik --> Grafana[Grafana]
    Traefik --> MinIOUI[MinIO console]

    Web --> PG[(PostgreSQL / CNPG)]
    Web --> Redis[(Redis)]
    Web --> Search[(OpenSearch)]
    Web --> Files[(MinIO S3)]
    Worker[invenio-worker] --> PG
    Worker --> Redis
    Worker --> Search
    Worker --> Files
    Beat[invenio-scheduler] --> Redis
    Velero[Velero] --> Backups[(MinIO backup buckets)]
    CNPG[CNPG] --> Backups
```

All stateful services and MinIO back onto a shared `btd-nfs` StorageClass; see [`docs/architecture-guide.md`](docs/architecture-guide.md) for storage and recovery boundaries.

## Repository Layout

```text
invenio-rdm-gitops/
├── AGENTS.md                        # Authoritative guide & invariants (CLAUDE.md -> AGENTS.md)
├── Taskfile.yaml                    # Standard local validation and operations tasks
├── argocd/
│   ├── root.yaml                    # Root App-of-Apps Application (prune + selfHeal)
│   └── bootstrap/                   # Bootstrap Helm chart (single values.yaml registry for 17 apps)
├── k8s/
│   ├── apps/invenio/                # InvenioRDM Kustomization, resources, config, image-pin/
│   ├── dependencies/                # PostgreSQL (CNPG), Redis, OpenSearch
│   └── infra/                       # ArgoCD, monitoring, Loki, Alloy, MinIO, Velero, Traefik, security
├── external-lb/                     # Cloudflare Tunnel Terraform and bootstrap scripts
├── app/                             # Custom InvenioRDM container image build context (Dockerfile, site, assets)
├── scripts/                         # CI validators, renderers, bootstrap, and unittest suite
├── docs/                            # Architecture guide, repository map, operations runbooks
└── .github/workflows/               # Validate Infrastructure, Build Image, Deploy Verify
```

## Quick Start & Common Commands

Install [`go-task`](https://taskfile.dev/) (`brew install go-task`) and run:

```bash
task validate-all         # Full local CI gate (lint, velero, unittest, monitoring, kustomize)
task lint                 # yamllint argocd/ k8s/
task test                 # python3 -m unittest discover -s scripts/tests
task render               # Render all Kustomize/Helm manifests locally
task validate-monitoring  # promtool + amtool + dashboard/alert contract checks
task argocd-status        # Live ArgoCD Application sync/health overview
```

For clean-cluster bootstrap (`./scripts/bootstrap-infra.sh`), secret rotation (`./scripts/generate-sealed-secrets.sh`), and incident triage commands, see [`docs/operations.md`](docs/operations.md).

## Delivery & Validation

```mermaid
flowchart LR
    PR[Pull Request] --> CI[Validate Infrastructure]
    CI --> Merge[Squash Merge to main]
    Merge --> Argo[ArgoCD Reconciles]
    Merge -->|image inputs changed| Build[Build & Push GHCR]
    Argo --> Verify[Deploy Verify + /ping smoke]
```

- **PR gate (`Validate Infrastructure`):** enforces `yamllint`, Velero ownership and Python unit tests, Kustomize/Helm rendering, selector & SealedSecret checks, `kube-linter`, ArgoCD path/AppProject validation, sync-wave ordering, `gitleaks`, and Prometheus/Alertmanager rule tests.
- **Post-merge (`Deploy Verify`):** confirms all tracked Applications report `Synced` and `Healthy` at the triggering commit across three consecutive samples, then verifies `https://invenio.vityasy.me/ping`.
- **Secrets:** only `SealedSecret` ciphertext is committed; plaintext stays under gitignored `secrets/`.

## Public Endpoints

| Service | Endpoint | Notes |
|---|---|---|
| InvenioRDM UI & API | `https://invenio.vityasy.me`, `https://api-invenio.vityasy.me` | Routed to `invenio-web:8000` |
| ArgoCD UI | `https://argocd.vityasy.me` | Control plane UI/API |
| Grafana | `https://grafana.vityasy.me` | Prometheus & Loki dashboards |
| MinIO Console | `https://minio-console.vityasy.me` | Object & backup storage |

## Contributing

1. Open an issue or reference an existing one, then branch from `main`.
2. Run `task validate-all` locally before opening a pull request.
3. Wait for `Validate Infrastructure` to pass, squash-merge, and confirm `Deploy Verify` succeeds.

## License

MIT
