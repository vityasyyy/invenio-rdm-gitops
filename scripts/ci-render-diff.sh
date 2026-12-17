#!/usr/bin/env bash
set -euo pipefail

# Render ArgoCD bootstrap Applications and compare against a git base ref (default: origin/main).
BASE_REF="${1:-origin/main}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

helm template apps "$REPO_ROOT/argocd/bootstrap" > "$TMP_DIR/head.yaml"

if git -C "$REPO_ROOT" show "$BASE_REF:argocd/bootstrap/Chart.yaml" >/dev/null 2>&1; then
  git -C "$REPO_ROOT" archive "$BASE_REF" argocd/bootstrap | tar -x -C "$TMP_DIR"
  helm template apps "$TMP_DIR/argocd/bootstrap" > "$TMP_DIR/base.yaml"
elif git -C "$REPO_ROOT" ls-tree -d "$BASE_REF" argocd/apps >/dev/null 2>&1; then
  git -C "$REPO_ROOT" archive "$BASE_REF" argocd/apps | tar -x -C "$TMP_DIR"
  for f in "$TMP_DIR"/argocd/apps/*.yaml; do
    echo "---"
    cat "$f"
  done > "$TMP_DIR/base.yaml"
else
  echo "Base ref $BASE_REF has no argocd/bootstrap or argocd/apps; showing rendered head only."
  wc -l "$TMP_DIR/head.yaml"
  exit 0
fi

diff -u "$TMP_DIR/base.yaml" "$TMP_DIR/head.yaml" || true
