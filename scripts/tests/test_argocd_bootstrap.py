import importlib.util
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from argocd_apps import load_applications


def _load_verifier():
    spec = importlib.util.spec_from_file_location(
        "deployment_verifier_bootstrap_test", ROOT / "scripts/deployment-verifier.py"
    )
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


class ArgoCDBootstrapTests(unittest.TestCase):
    def test_bootstrap_chart_matches_python_loader_exactly(self):
        if not shutil.which("helm"):
            self.skipTest("helm is not installed")
        rendered = subprocess.check_output(
            ["helm", "template", "apps", str(ROOT / "argocd/bootstrap")],
            text=True,
        )
        helm_apps = {d["metadata"]["name"]: d for d in yaml.safe_load_all(rendered) if d}
        py_apps = {d["metadata"]["name"]: d for d in load_applications(ROOT)}
        self.assertEqual(helm_apps, py_apps)
        self.assertEqual(len(helm_apps), 17)

    def test_every_application_sets_manifest_generate_paths_and_retry(self):
        for app in load_applications(ROOT):
            name = app["metadata"]["name"]
            annotations = app["metadata"].get("annotations") or {}
            gen_paths = annotations.get("argocd.argoproj.io/manifest-generate-paths", "")
            self.assertTrue(gen_paths.startswith("/"), f"{name}: missing manifest-generate-paths")
            retry = (app["spec"].get("syncPolicy") or {}).get("retry") or {}
            self.assertGreaterEqual(retry.get("limit", 0), 1, f"{name}: missing syncPolicy.retry")

    def test_autosync_false_disables_automated_sync_policy(self):
        if not shutil.which("helm"):
            self.skipTest("helm is not installed")
        rendered = subprocess.check_output(
            [
                "helm",
                "template",
                "apps",
                str(ROOT / "argocd/bootstrap"),
                "--set",
                "apps.invenio-bootstrap.autoSync=false",
            ],
            text=True,
        )
        apps = {d["metadata"]["name"]: d for d in yaml.safe_load_all(rendered) if d}
        self.assertNotIn("automated", apps["invenio-bootstrap"]["spec"]["syncPolicy"])

    def test_deployment_verifier_discovers_all_bootstrap_apps_plus_root(self):
        verifier = _load_verifier()
        inventory = verifier.load_expected_inventory(ROOT)
        expected = sorted([a["metadata"]["name"] for a in load_applications(ROOT)] + ["apps"])
        self.assertEqual(inventory, expected)

    def test_bootstrap_parser_ignores_nested_enabled_and_honors_direct_enabled_false(self):
        import tempfile

        verifier = _load_verifier()
        sample = """
defaults:
  repoURL: https://example.com/repo.git
apps: # comment
  active-app:
    nested:
      enabled: false
    path: k8s/a
  disabled-app:
    enabled: false
    path: k8s/b
  quoted-disabled:
    enabled: "false"
    path: k8s/c
"""
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "values.yaml"
            p.write_text(sample)
            self.assertEqual(verifier._bootstrap_app_names(p), ["active-app"])


if __name__ == "__main__":
    unittest.main()
