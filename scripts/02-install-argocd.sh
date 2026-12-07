#!/usr/bin/env bash
set -euo pipefail

kubectl cluster-info >/dev/null
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -

kubectl apply -n argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

echo "Waiting for Argo CD server deployment..."
kubectl rollout status deployment/argocd-server -n argocd --timeout=600s

echo
kubectl get pods -n argocd
echo
echo "Argo CD installed. Next run: ./scripts/03-bootstrap-gitops.sh"
