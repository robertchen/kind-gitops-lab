#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if ! kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
  echo "ERROR: Argo CD Application CRD not found. Run scripts/02-install-argocd.sh first."
  exit 1
fi

if grep -q 'REPLACE_GITHUB_USER' root-app.yaml; then
  echo "ERROR: GitHub URL placeholder remains. Run scripts/01-create-github-repo.sh first."
  exit 1
fi

kubectl apply -f root-app.yaml

echo
echo "Root Application applied. Argo CD will create child Applications."
echo "Watch with: kubectl get applications -n argocd -w"
