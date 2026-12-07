#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

for cmd in git gh sed; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "ERROR: '$cmd' is required. Install it before continuing."
    exit 1
  }
done

gh auth status >/dev/null 2>&1 || {
  echo "ERROR: GitHub CLI is not authenticated. Run: gh auth login"
  exit 1
}

GH_USER="$(gh api user --jq .login)"
REPO_NAME="kind-gitops-lab"
REPO_URL="https://github.com/${GH_USER}/${REPO_NAME}.git"

if gh repo view "${GH_USER}/${REPO_NAME}" >/dev/null 2>&1; then
  echo "ERROR: ${GH_USER}/${REPO_NAME} already exists."
  echo "This script will not overwrite an existing repository."
  exit 1
fi

# Replace the placeholder in the two Argo CD Git sources.
sed -i "s|REPLACE_GITHUB_USER|${GH_USER}|g" \
  root-app.yaml \
  clusters/kind/nginx-app.yaml

git init
git branch -M main
git add .
git -c user.name="${GH_USER}" -c user.email="$(gh api user --jq .email // empty)" \
  commit -m "Initial KIND GitOps lab"

gh repo create "$REPO_NAME" --public --source=. --remote=origin --push

echo
echo "Repository created: https://github.com/${GH_USER}/${REPO_NAME}"
echo "The repository is public so Argo CD can clone it without credentials."
