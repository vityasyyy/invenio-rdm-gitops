"""Load rendered ArgoCD Applications from argocd/bootstrap/ (or legacy argocd/apps/)."""

from __future__ import annotations

from pathlib import Path, PurePosixPath
from typing import Any

import yaml


def _render_bootstrap_app(name: str, app: dict[str, Any], defaults: dict[str, Any]) -> dict[str, Any]:
    repo_url = defaults["repoURL"]
    target_revision = defaults["targetRevision"]
    dest_server = defaults["destinationServer"]
    default_sync = defaults["syncPolicy"]

    auto_sync = app.get("autoSync", True) is not False
    prune = app["prune"] if "prune" in app else default_sync["prune"]
    self_heal = app["selfHeal"] if "selfHeal" in app else default_sync["selfHeal"]
    sync_options = list(app.get("syncOptions") or default_sync["syncOptions"])

    gen_paths: list[str] = []
    for key in ("path", "sharedRefPath", "extraPath"):
        val = app.get(key)
        if val:
            gen_paths.append(f"/{val}")
    for vf in app.get("valueFiles") or []:
        parent = f"/{PurePosixPath(vf).parent}"
        if parent not in gen_paths:
            gen_paths.append(parent)

    annotations: dict[str, str] = {
        "argocd.argoproj.io/sync-wave": str(app.get("syncWave", "0")),
    }
    if gen_paths:
        annotations["argocd.argoproj.io/manifest-generate-paths"] = ";".join(gen_paths)

    metadata: dict[str, Any] = {
        "name": name,
        "namespace": "argocd",
        "annotations": annotations,
    }
    if app.get("labels"):
        metadata["labels"] = dict(app["labels"])

    spec: dict[str, Any] = {"project": app.get("project", "default")}
    if app.get("chart"):
        chart_source: dict[str, Any] = {
            "chart": app["chart"],
            "repoURL": app["chartRepo"],
            "targetRevision": str(app["chartVersion"]),
        }
        if app.get("valueFiles"):
            chart_source["helm"] = {"valueFiles": [f"$values/{vf}" for vf in app["valueFiles"]]}
        values_source: dict[str, Any] = {
            "repoURL": repo_url,
            "targetRevision": target_revision,
            "ref": "values",
        }
        if app.get("sharedRefPath"):
            values_source["path"] = app["sharedRefPath"]
        sources = [chart_source, values_source]
        if app.get("extraPath"):
            sources.append(
                {
                    "repoURL": repo_url,
                    "targetRevision": target_revision,
                    "path": app["extraPath"],
                }
            )
        spec["sources"] = sources
    else:
        spec["source"] = {
            "repoURL": repo_url,
            "targetRevision": target_revision,
            "path": app["path"],
        }

    spec["destination"] = {"server": dest_server, "namespace": app["namespace"]}
    if app.get("ignoreDifferences"):
        spec["ignoreDifferences"] = app["ignoreDifferences"]

    sync_policy: dict[str, Any] = {}
    if auto_sync:
        sync_policy["automated"] = {"prune": prune, "selfHeal": self_heal}
    sync_policy["syncOptions"] = sync_options
    if default_sync.get("retry"):
        sync_policy["retry"] = default_sync["retry"]
    spec["syncPolicy"] = sync_policy

    return {
        "apiVersion": "argoproj.io/v1alpha1",
        "kind": "Application",
        "metadata": metadata,
        "spec": spec,
    }


def load_applications(root: Path) -> list[dict[str, Any]]:
    """Return sorted ArgoCD Application dicts from argocd/bootstrap/values.yaml or argocd/apps/*.yaml."""
    bootstrap_values = root / "argocd" / "bootstrap" / "values.yaml"
    if bootstrap_values.is_file():
        data = yaml.safe_load(bootstrap_values.read_text()) or {}
        defaults = data.get("defaults") or {}
        apps = data.get("apps") or {}
        return [
            _render_bootstrap_app(name, cfg, defaults)
            for name, cfg in sorted(apps.items())
            if cfg.get("enabled", True) is not False
        ]

    apps_dir = root / "argocd" / "apps"
    if apps_dir.is_dir():
        return [yaml.safe_load(p.read_text()) for p in sorted(apps_dir.glob("*.yaml"))]

    raise FileNotFoundError(f"No argocd/bootstrap/values.yaml or argocd/apps/ found under {root}")


def load_application(root: Path, name: str) -> dict[str, Any]:
    for app in load_applications(root):
        if (app.get("metadata") or {}).get("name") == name:
            return app
    raise KeyError(f"ArgoCD Application {name!r} not found under {root}")
