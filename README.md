# KIND GitOps Lab: Argo CD + Prometheus + Grafana + Jenkins

> **Architecture (diagrams, ports, data flows):** [docs/architecture.md](docs/architecture.md)

A ready-to-push GitOps lab for an **existing KIND cluster** running inside an Ubuntu VM.
The iMac host reaches the web UIs through SSH local port forwarding.

## Architecture

- GitHub repository: Kubernetes desired state
- Argo CD: watches `clusters/kind` and manages child Applications
- Nginx demo: deployed from `apps/nginx`
- Envoy Gateway: Gateway API controller, installed by Argo CD from the `gateway-helm` OCI chart
- Shared Gateway `eg` (GatewayClass + EnvoyProxy + Gateway): deployed from `apps/gateway`
- Jenkins: deployed from `apps/jenkins` (Deployment + PVC + Service + HTTPRoute on `jenkins.local`)
- kube-prometheus-stack: installed by Argo CD from the Prometheus Community Helm repository
- Grafana / Prometheus / Alertmanager / Argo CD: reached from the iMac through SSH tunnels

## Requirements

On Ubuntu VM:
- Existing KIND cluster and working `kubectl` context
- `git`, `gh`, `curl`, `jq`
- Helm is optional (Argo CD installs the Helm chart)
- GitHub CLI authenticated with `gh auth login`
- SSH access from iMac to the Ubuntu VM

Check the cluster first:

```bash
kind get clusters
kubectl get nodes
kubectl cluster-info
```

> The GitHub repository is created **public** by default so Argo CD can clone it without credentials.
> Do not put secrets, passwords, kubeconfigs, or private data in this repository.

## 1. Create and push the GitHub repository

Extract this ZIP on Ubuntu VM, then:

```bash
cd kind-gitops-lab
chmod +x scripts/*.sh
./scripts/01-create-github-repo.sh
```

The script:
- uses your authenticated GitHub CLI identity
- creates a public repository named `kind-gitops-lab`
- fills in the GitHub URL in the Argo CD Application YAML
- commits and pushes the project to `main`

If the repository name already exists under your account, the script stops rather than overwriting it.

## 2. Install Argo CD and bootstrap GitOps

```bash
./scripts/02-install-argocd.sh
./scripts/03-bootstrap-gitops.sh
```

The first script installs Argo CD into the existing cluster. The second applies `root-app.yaml`.
Argo CD then creates:
- `nginx-demo` Application
- `monitoring` Application
- `envoy-gateway` Application
- `gateway` Application
- `jenkins` Application

Initial image pulls and Prometheus Operator CRD installation can take several minutes.

Watch progress:

```bash
kubectl get applications -n argocd -w
kubectl get pods -A -w
```

Useful checks:

```bash
kubectl get applications -n argocd
kubectl get pods -n monitoring
kubectl get pods -n demo
kubectl get svc -n monitoring
```

## 3. Start port-forwards inside Ubuntu VM

```bash
./scripts/04-port-forward.sh
```

This binds the ports to `127.0.0.1` inside the VM (not to the VM's public/network interface).

Default endpoints inside the VM:
- Grafana: `127.0.0.1:3000`
- Prometheus: `127.0.0.1:9090`
- Alertmanager: `127.0.0.1:9093`
- Argo CD: `127.0.0.1:8080` (HTTPS)
- Nginx demo: `127.0.0.1:8088`
- Envoy Gateway (Jenkins via `jenkins.local`): `127.0.0.1:8081`

Get credentials:

```bash
# Grafana username is admin
kubectl get secret monitoring-grafana -n monitoring \
  -o jsonpath='{.data.admin-password}' | base64 -d; echo

# Argo CD username is admin
kubectl get secret argocd-initial-admin-secret -n argocd \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

## 4. Open the iMac SSH tunnel

Find the Ubuntu VM IP:

```bash
hostname -I
```

On the **iMac host Terminal**, replace `ubuntu` and `VM_IP` as appropriate:

```bash
ssh -N \
  -L 3000:127.0.0.1:3000 \
  -L 9090:127.0.0.1:9090 \
  -L 9093:127.0.0.1:9093 \
  -L 8080:127.0.0.1:8080 \
  -L 8088:127.0.0.1:8088 \
  -L 8081:127.0.0.1:8081 \
  ubuntu@VM_IP
```

Keep that Terminal window open. Then use the iMac browser:

| Service | URL |
|---|---|
| Grafana | http://localhost:3000 |
| Prometheus | http://localhost:9090 |
| Alertmanager | http://localhost:9093 |
| Argo CD | https://localhost:8080 |
| Nginx demo | http://localhost:8088 |
| Jenkins | http://jenkins.local:8081 |

The Argo CD endpoint uses a self-signed certificate; accept the browser warning for this local lab.

## Jenkins

Traffic path:

```
Mac browser  http://jenkins.local:8081
  -> SSH tunnel -> VM 127.0.0.1:8081 (kubectl port-forward)
  -> Envoy Gateway: Gateway "eg" + HTTPRoute (host-based routing on jenkins.local)
  -> jenkins-service:8080
  -> Jenkins Deployment (replicas: 1)
  -> PVC jenkins-home (jobs, plugins, credentials)
```

On the **iMac**, map the hostname to the tunnel once:

```bash
echo "127.0.0.1 jenkins.local" | sudo tee -a /etc/hosts
```

Then open http://jenkins.local:8081 and unlock Jenkins with the initial admin password:

```bash
kubectl exec -n jenkins deploy/jenkins -- cat /var/jenkins_home/secrets/initialAdminPassword
```

Checks:

```bash
kubectl get pods,svc,pvc,httproute -n jenkins
kubectl get gatewayclass
kubectl get gateway -n envoy-gateway-system      # PROGRAMMED should be True
kubectl get pods,svc -n envoy-gateway-system
curl -H 'Host: jenkins.local' http://127.0.0.1:8081/login -o /dev/null -w '%{http_code}\n'   # inside the VM
```

Notes:
- Jenkins data lives on the PVC, so deleting the pod keeps jobs and plugins. Deleting the `jenkins` namespace (or `prune` removing the PVC) deletes them.
- The Deployment uses `strategy: Recreate` because the volume is ReadWriteOnce.
- Gateway API roles: `GatewayClass` (which controller), `Gateway` (the shared entry point, owned by the platform team), `HTTPRoute` (per-app routing, owned by the app team). New apps only need their own HTTPRoute.
- The Envoy data-plane Service is ClusterIP (set in `apps/gateway/envoyproxy.yaml`) because KIND has no LoadBalancer. Its name is generated, so `04-port-forward.sh` finds it by label.
- On first sync, `gateway` and `jenkins` may show sync errors until `envoy-gateway` has installed the Gateway API CRDs; both Applications retry automatically.
- If you see `OCI` or `chart not found` errors for `envoy-gateway`, add an Argo CD Helm repository for `docker.io/envoyproxy` with OCI enabled, then refresh.

## Jenkins monitoring (Prometheus + Grafana)

1. In Jenkins: **Manage Jenkins -> Plugins -> Available**, install **Prometheus metrics**, then restart Jenkins. The plugin lives on the PVC, so it survives pod restarts.
2. Argo CD applies `apps/jenkins/servicemonitor.yaml`; Prometheus scrapes `jenkins-service:8080/prometheus/` every 30s.
3. Grafana imports dashboard **9964 "Jenkins: Performance and Health Overview"** into the **Jenkins** folder (configured in `clusters/kind/monitoring-app.yaml`).

Checks:

```bash
# Metrics endpoint answers (inside the VM)
kubectl exec -n jenkins deploy/jenkins -- curl -s localhost:8080/prometheus/ | grep -m5 '^default_jenkins'
# Prometheus target is UP: open http://localhost:9090/targets and look for serviceMonitor/jenkins/jenkins
```

## 5. Verify GitOps self-healing

After the first sync completes, change Nginx replicas from 2 to 4:

```bash
sed -i 's/replicas: 2/replicas: 4/' apps/nginx/deployment.yaml
git add apps/nginx/deployment.yaml
git commit -m "Scale nginx to four replicas"
git push origin main
```

Wait for Argo CD to sync, then:

```bash
kubectl get deployment nginx -n demo
kubectl get pods -n demo
```

Expected: `4/4` desired/available replicas.

Test self-healing by manually scaling it down:

```bash
kubectl scale deployment nginx -n demo --replicas=1
```

Because the Application has automated sync and `selfHeal: true`, Argo CD should restore the Git-declared replica count (4).

## Troubleshooting

### `kubectl get nodes` fails
Make sure your existing KIND cluster is running and the current kubeconfig context points to it:

```bash
kubectl config current-context
kind get clusters
```

### Argo CD cannot clone the repo
This lab creates a public repo. Check that the repository URL in `root-app.yaml` and `clusters/kind/nginx-app.yaml` is correct and the repository is public.

### Monitoring pods remain Pending / OOMKilled
The stack is resource-intensive. Allocate preferably 8–12 GB RAM to the Ubuntu VM, check:

```bash
kubectl describe pods -n monitoring
kubectl top nodes
kubectl top pods -A
```

If metrics-server is not installed, `kubectl top` may not work; that does not mean Prometheus is broken.

### Port-forward service names
The script discovers the Prometheus stack service names from the Helm release defaults. If a port-forward fails:

```bash
kubectl get svc -n monitoring
kubectl get svc -n argocd
```

Restart port-forwards with `./scripts/04-port-forward.sh`.

## Cleanup

Delete the GitOps root Application (this stops managing child apps):

```bash
kubectl delete -f root-app.yaml
```

Then, if you want to remove Argo CD itself:

```bash
kubectl delete namespace argocd
```

To remove monitoring and demo resources manually:

```bash
kubectl delete namespace monitoring demo jenkins envoy-gateway-system
```

This lab is for local learning, not production. Pin chart and container versions, configure authentication/TLS, and review resource limits before using a similar setup in production.
