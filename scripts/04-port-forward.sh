#!/usr/bin/env bash
set -euo pipefail

# Stop only previous port-forward processes started for these lab ports.
for port in 3000 9090 9093 8080 8088; do
  pids="$(pgrep -f "kubectl port-forward.*${port}:" || true)"
  if [[ -n "$pids" ]]; then
    while read -r pid; do
      [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
    done <<< "$pids"
  fi
done

wait_for_service() {
  local ns="$1" svc="$2"
  for _ in $(seq 1 60); do
    if kubectl get svc "$svc" -n "$ns" >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  echo "ERROR: Service $ns/$svc was not found after waiting."
  kubectl get svc -n "$ns" || true
  return 1
}

echo "Waiting for services..."
wait_for_service monitoring monitoring-grafana
wait_for_service monitoring monitoring-kube-prometheus-prometheus
wait_for_service monitoring monitoring-kube-prometheus-alertmanager
wait_for_service argocd argocd-server
wait_for_service demo nginx

start_pf() {
  local ns="$1" svc="$2" mapping="$3" log="$4"
  nohup kubectl port-forward -n "$ns" "svc/$svc" "$mapping" \
    --address=127.0.0.1 >"$log" 2>&1 </dev/null &
  echo "$!" 
}

start_pf monitoring monitoring-grafana 3000:80 /tmp/kind-gitops-grafana.log
start_pf monitoring monitoring-kube-prometheus-prometheus 9090:9090 /tmp/kind-gitops-prometheus.log
start_pf monitoring monitoring-kube-prometheus-alertmanager 9093:9093 /tmp/kind-gitops-alertmanager.log
start_pf argocd argocd-server 8080:443 /tmp/kind-gitops-argocd.log
start_pf demo nginx 8088:80 /tmp/kind-gitops-nginx.log

sleep 3
echo
echo "Port-forward processes started. Check with: ss -lnt | grep -E '3000|9090|9093|8080|8088'"
echo "Grafana password:"
kubectl get secret monitoring-grafana -n monitoring \
  -o jsonpath='{.data.admin-password}' | base64 -d
echo
echo "Argo CD initial admin password:"
kubectl get secret argocd-initial-admin-secret -n argocd \
  -o jsonpath='{.data.password}' | base64 -d
echo
echo "On iMac, create SSH tunnels to this VM (see README.md)."
