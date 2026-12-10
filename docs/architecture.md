# KIND GitOps Lab — Architecture

A home lab that runs a production-style platform on a single laptop:
**KIND** (Kubernetes in Docker) inside an Ubuntu VM on an iMac, managed entirely by **Argo CD (GitOps)**,
with **Envoy Gateway** (Gateway API) as the ingress, **Jenkins** as a stateful workload, and the
**kube-prometheus-stack** (Prometheus Operator, Prometheus, Alertmanager, Grafana) for monitoring.

> Diagrams are PNG images in [`images/`](images/), rendered from the Mermaid sources in [`diagrams/`](diagrams/). To regenerate one: `npx -y @mermaid-js/mermaid-cli -i diagrams/01-big-picture.mmd -o images/01-big-picture.png -s 2`

---

## 1. Big picture

![Big picture](images/01-big-picture.png)

**Key idea:** nothing in the cluster is exposed on the VM's network interface. Everything binds to
`127.0.0.1` inside the VM and is reached through SSH tunnels from the Mac. That's a deliberate security choice for a lab.

---

## 2. Port map

| Where | Port | What | Notes |
|---|---|---|---|
| Mac | `16443` | SSH tunnel → Kubernetes API | from `kind-mac-connect-mac.sh` |
| Mac | `3000 9090 9093 8080 8088 8081` | SSH tunnel → VM port-forwards | from the `ssh -N -L ...` command in README |
| VM | `22` | sshd | the only port the Mac connects to |
| VM `127.0.0.1` | `API_PORT` (random, e.g. 3xxxx) | KIND API server, published by Docker | read by `kind-mac-connect-ubuntu.sh` |
| VM `127.0.0.1` | `3000` | port-forward → `svc/monitoring-grafana:80` → pod `:3000` | Grafana UI |
| VM `127.0.0.1` | `9090` | port-forward → `svc/monitoring-kube-prometheus-prometheus:9090` | Prometheus UI / API |
| VM `127.0.0.1` | `9093` | port-forward → `svc/monitoring-kube-prometheus-alertmanager:9093` | Alertmanager UI |
| VM `127.0.0.1` | `8080` | port-forward → `svc/argocd-server:443` → pod `:8080` | Argo CD UI (self-signed TLS) |
| VM `127.0.0.1` | `8088` | port-forward → `svc/nginx:80` (ns demo) | nginx demo |
| VM `127.0.0.1` | `8081` | port-forward → Envoy Service `:80` → pod `:10080` | Jenkins via `jenkins.local` |
| Node | `6443` | kube-apiserver | |
| Node | `10250` | kubelet | port-forward / exec / logs / cAdvisor metrics go through it |
| Envoy Gateway controller | `18000` | xDS server (gRPC + mTLS) | Envoy proxies pull their config from here |
| Envoy Gateway controller | `19001` | controller metrics | |
| Envoy proxy pod | `10080` | HTTP listener for Gateway port `80` | privileged port 80 is remapped to 10080 |
| Envoy proxy pod | `19000` (localhost) / `19001` | admin / stats + readiness | `/stats/prometheus` |
| Jenkins pod | `8080` | web UI + `/prometheus/` metrics | |
| Jenkins pod | `50000` | inbound agent (JNLP) | |
| Prometheus pod | `9090` / `8080` | Prometheus / config-reloader sidecar | |
| Alertmanager pod | `9093` / `9094` | web / cluster gossip | |
| Grafana pod | `3000` | Grafana (Service port `80`) | |
| node-exporter | `9100` | node metrics (hostNetwork) | |
| kube-state-metrics | `8080` | object-state metrics | |
| Prometheus Operator | `10250` (Service `443`) | admission webhook + metrics | |
| argocd-server | `8080` (Service `80` and `443`) | UI, REST and gRPC API | |
| argocd-repo-server | `8081` | renders manifests (git, Helm, Kustomize) | |
| argocd-application-controller | `8082` | metrics | the reconcile loop |
| argocd-redis | `6379` | cache | |

---

## 3. How I connect from the Mac

There are **two separate tunnels**, because there are two different kinds of traffic.

### 3.1 kubectl from the Mac (Kubernetes API)

![kubectl tunnel from Mac](images/02-kubectl-tunnel.png)

- `kind-mac-connect-ubuntu.sh` (on the VM) exports the kubeconfig and the random host port that Docker published for the API server.
- `kind-mac-connect-mac.sh` (on the Mac) copies them over, rewrites only the `server:` field to `https://127.0.0.1:16443`, and starts a background SSH tunnel (`ServerAliveInterval=30`, PID saved to `~/.kind-ubuntu-vm-tunnel.pid`).
- **Why TLS still works after rewriting the address:** KIND's API server certificate includes `127.0.0.1` / `localhost` as SANs, so the client certificate and CA in the kubeconfig stay valid.
- The kubeconfig contains admin credentials. It's stored with `chmod 600` and never committed to Git.

### 3.2 Web UIs (Grafana, Prometheus, Argo CD, Jenkins)

1. On the VM, `scripts/04-port-forward.sh` starts `kubectl port-forward --address=127.0.0.1` for each service.
2. On the Mac, `ssh -N -L 3000:127.0.0.1:3000 -L 9090:... -L 8081:127.0.0.1:8081 ubuntu@VM_IP` forwards the same ports.

**How `kubectl port-forward` works:**

![How kubectl port-forward works](images/03-port-forward.png)

- `port-forward svc/X` **does not use the Service's ClusterIP or kube-proxy**. kubectl resolves the Service to **one** backing pod and tunnels to that pod's `targetPort` through the API server and the kubelet. There's no load balancing, and if that pod restarts the forward dies.
- In production you'd replace this with a `LoadBalancer` Service (for example the AWS Load Balancer Controller creating an NLB or ALB) in front of the Envoy Service.

---

## 4. GitOps with Argo CD

### 4.1 Components

| Component | Port | Role |
|---|---|---|
| `argocd-server` | 8080 | UI, REST and gRPC API, auth |
| `argocd-repo-server` | 8081 | clones Git, runs `helm template` / `kustomize build`, returns plain manifests |
| `argocd-application-controller` | 8082 (metrics) | **the reconcile loop**: compares desired vs live state, syncs, self-heals |
| `argocd-redis` | 6379 | caches rendered manifests and app state |
| `argocd-dex-server` | 5556–5558 | SSO (not used in this lab) |

### 4.2 App-of-apps

![Argo CD app-of-apps](images/04-argocd-app-of-apps.png)

- `root-app.yaml` is the **only** thing applied by hand (`scripts/03-bootstrap-gitops.sh`). It points at `clusters/kind/`, whose `kustomization.yaml` lists the child `Application` manifests.
- Child apps mix sources: **Git paths** (my own YAML) and **Helm charts** (an HTTP repo for kube-prometheus-stack, an OCI registry for Envoy Gateway).
- Argo CD renders Helm with `helm template` and applies the result itself. It's **not** a Helm release, so `helm ls` shows nothing.

### 4.3 Reconcile loop

![Argo CD reconcile loop](images/05-argocd-reconcile.png)

- **No webhook:** the cluster is behind NAT, so GitHub can't reach it. Argo CD **polls** about every 3 minutes. To force it: `kubectl -n argocd annotate application root-app argocd.argoproj.io/refresh=normal --overwrite`.
- **`selfHeal: true`**: if someone runs `kubectl scale` by hand, Argo CD reverts it to what Git says (README section 5 demonstrates this).
- **`prune: true`**: deleting a file from Git deletes the resource from the cluster.

### 4.4 Sync options used, and why

| Option | Where | Why |
|---|---|---|
| `CreateNamespace=true` | all apps | Argo CD creates the target namespace |
| `ServerSideApply=true` | monitoring, envoy-gateway | Prometheus and Gateway API CRDs are too big for client-side apply's `last-applied` annotation (262,144-byte limit) |
| `SkipDryRunOnMissingResource=true` | HTTPRoute, gateway app | the CRD comes from another app and may not exist yet on first sync |
| `retry` with backoff | gateway, jenkins | app-of-apps doesn't wait for child health, so apps that depend on CRDs from another app retry until those CRDs exist |

---

## 5. Ingress with Envoy Gateway (Gateway API)

### 5.1 Control plane vs data plane

![Envoy Gateway control plane and data plane](images/06-envoy-control-data-plane.png)

- **Control plane:** the controller watches GatewayClass, Gateway, HTTPRoute and EndpointSlices, translates them into Envoy config, and **pushes it over xDS** (gRPC with mTLS on port 18000). Envoy reloads dynamically, with no restart and no dropped connections.
- **Data plane:** the Envoy pods carry the actual traffic. The controller never sees a request.
- **Role separation (the main Gateway API idea):**
  - *Infrastructure provider:* `GatewayClass` (which implementation to use)
  - *Platform team:* `Gateway` and `EnvoyProxy` (`apps/gateway/`)
  - *App team:* `HTTPRoute` (`apps/jenkins/httproute.yaml`)

### 5.2 A request to Jenkins, hop by hop

![Request to Jenkins hop by hop](images/07-jenkins-request.png)

Notes:
- **Routing is by the `Host` header.** The IP only gets the packet into the tunnel. You can test without `/etc/hosts`: `curl -H 'Host: jenkins.local' http://127.0.0.1:8081/login`.
- **Envoy sends traffic straight to pod IPs** from EndpointSlices, not to the ClusterIP. That gives Envoy real L7 load balancing, retries and health checking instead of relying on kube-proxy.
- **Why 10080:** the Envoy container runs as non-root, so Envoy Gateway maps the privileged listener port 80 to 10080 inside the pod. The Service still exposes `:80`.
- **Why ClusterIP:** KIND has no cloud load balancer, so `EnvoyProxy` sets the Service type to ClusterIP and I use port-forward.
- **Why not ingress-nginx:** the community ingress-nginx controller was retired in March 2026 (no more security patches). Gateway API is the recommended successor.

---

## 6. Monitoring: kube-prometheus-stack

### 6.1 Components

![kube-prometheus-stack components](images/08-prometheus-stack.png)

| Component | What it measures or does |
|---|---|
| **Prometheus Operator** | Watches the CRDs and turns them into running Prometheus/Alertmanager instances and their config. You never edit `prometheus.yml` by hand. |
| **Prometheus** | Pull-based time-series database. Scrapes `/metrics` endpoints, evaluates alert rules. |
| **Alertmanager** | Receives alerts from Prometheus, then groups, deduplicates, silences and routes them (email, Slack, PagerDuty). |
| **Grafana** | Dashboards. Its datasource is `http://monitoring-kube-prometheus-prometheus.monitoring:9090`. |
| **kube-state-metrics** | State of Kubernetes *objects*: desired vs available replicas, pod phase, restarts. |
| **node-exporter** | *Node* metrics: CPU, memory, disk, network. |
| **kubelet / cAdvisor** | *Container* resource usage. |

Lab-specific choices:
- `retention: 2d` and **no persistent volume**, so metrics reset when the Prometheus pod restarts. Fine for a lab; production would use a PVC plus long-term storage (Thanos, Mimir or a managed service).
- Resource requests are trimmed so everything fits in a laptop VM.
- **Known KIND quirk:** the targets for etcd, kube-scheduler, kube-controller-manager and kube-proxy often show **DOWN** because KIND binds those components to `127.0.0.1` inside the node. That's expected in KIND and isn't a Prometheus problem.

### 6.2 Grafana dashboards from Git

`clusters/kind/monitoring-app.yaml` sets `grafana.dashboardProviders` and `grafana.dashboards`:
- At pod start, an init container **`download-dashboards`** fetches dashboard **9964** ("Jenkins: Performance and Health Overview") from grafana.com.
- It replaces the `${DS_PROMETHEUS}` input with the `Prometheus` datasource.
- Grafana loads it from `/var/lib/grafana/dashboards/jenkins` into the **Jenkins** folder.

So dashboards are code too: rebuilding the cluster brings them back automatically.

---

## 7. How Jenkins metrics reach Prometheus and Grafana

![Jenkins metrics to Prometheus and Grafana](images/09-jenkins-metrics.png)

The objects involved (all in Git):

| Object | Key setting | Why it matters |
|---|---|---|
| Jenkins plugin **Prometheus metrics** | path `prometheus`, namespace prefix `default`, job label `jenkins_job` | creates `/prometheus/` with metric names `default_jenkins_*` |
| plugin setting `useAuthenticatedEndpoint` | **false** in the lab | if true, Prometheus gets **403** (it scrapes without credentials) |
| `apps/jenkins/service.yaml` | `metadata.labels.app: jenkins`, port name `http` | a ServiceMonitor selects **Services by their own labels** (not pod labels) and refers to the port **by name** |
| `apps/jenkins/servicemonitor.yaml` | label `release: monitoring` | kube-prometheus-stack's Prometheus only picks up ServiceMonitors with this label |
| `apps/jenkins/servicemonitor.yaml` | `path: /prometheus/` | without the trailing slash Jenkins answers **302**, and the scrape fails |
| resulting target | `job="jenkins-service"`, `namespace="jenkins"` | `job` defaults to the Service name |

Prometheus scrapes the **pod IP** directly (from EndpointSlices), not the ClusterIP. If there were several replicas, each would be scraped separately.

Quick checks:
```bash
# endpoint answers 200 (not 302/403)
kubectl exec -n jenkins deploy/jenkins -- curl -s -o /dev/null -w '%{http_code}\n' localhost:8080/prometheus/
# Prometheus sees the target: http://localhost:9090/targets  ->  serviceMonitor/jenkins/jenkins/0  UP
# PromQL
up{job="jenkins-service"}
```

---

## 8. Jenkins as a stateful workload

| Setting | Value | Reason |
|---|---|---|
| Image | `jenkins/jenkins:lts-jdk21` | LTS line (pin an exact version in production) |
| Replicas | 1 | the Jenkins controller isn't horizontally scalable |
| Strategy | `Recreate` | the PVC is ReadWriteOnce, so the old pod must release it before the new one mounts it |
| Storage | PVC `jenkins-home` 5Gi, StorageClass `standard` (KIND local-path) | jobs, plugins, credentials and config survive pod restarts |
| Security context | `runAsUser/fsGroup 1000` | the image's `jenkins` user can write the volume |
| Probes | startup on `/login` (up to 5 min), plus readiness and liveness | first boot unpacks the WAR and is slow |
| Ports | 8080 HTTP, 50000 agents | |
| Jenkins URL | `http://jenkins.local:8081/` | must match the browser URL, or Jenkins shows the "reverse proxy is broken" warning |

---

## 9. Troubleshooting notes

| Symptom | Root cause | Fix |
|---|---|---|
| Ingress controller choice | community ingress-nginx retired in March 2026 | moved to **Gateway API with Envoy Gateway** |
| CRD sync fails with "annotation too long" | client-side apply stores the full object in `last-applied-configuration` | `ServerSideApply=true` |
| HTTPRoute fails on first sync | its CRD is installed by another Argo CD app | `SkipDryRunOnMissingResource` plus `retry` |
| Jenkins: "reverse proxy setup is broken" | Jenkins URL setting didn't match the browser URL (host/port) | set Jenkins URL to `http://jenkins.local:8081/` |
| Prometheus target missing | ServiceMonitor selects **Service** labels and the Service had none; also needs `release: monitoring` | added labels |
| Target UP but no data, or 403 | plugin endpoint required authentication | disabled auth in the lab; in production use a token in a Secret and `basicAuth` in the ServiceMonitor |
| Pods in CrashLoopBackOff after VM reboot | inotify limits (`max_user_instances`) back to defaults; every pod shares the VM kernel | persisted settings in `/etc/sysctl.d/99-kind.conf` |
| UIs unreachable after VM reboot | port-forward processes and SSH tunnels don't survive a reboot | re-run `04-port-forward.sh` and the Mac scripts |

---

## 10. What I'd change for production

| Lab | Production |
|---|---|
| KIND on a laptop VM | managed Kubernetes (EKS/GKE/AKS), multiple nodes and zones |
| port-forward + SSH tunnels | `LoadBalancer` Service or cloud load balancer (for example NLB → Envoy Gateway, or ALB via the AWS Load Balancer Controller) + DNS (external-dns) |
| HTTP only | TLS with cert-manager / ACM; HTTPS listener on the Gateway |
| Argo CD polling, admin password | Git webhook, SSO through Dex/OIDC, RBAC, AppProjects per team |
| No secrets in Git | Sealed Secrets or External Secrets Operator with AWS Secrets Manager or Vault |
| Prometheus 2d, no PVC | PVC + remote write to Thanos/Mimir/AMP; HA Prometheus and Alertmanager |
| Jenkins plugins installed in the UI | custom image or `jenkins-plugin-cli` + **JCasC** (Configuration as Code); ephemeral Kubernetes agents |
| `targetRevision: "*"` for charts | pin chart versions and upgrade them through pull requests |
