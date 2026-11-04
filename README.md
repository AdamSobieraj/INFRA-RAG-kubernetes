# ISO Insight — Kubernetes Deployment

This repository is the **deployment layer** of the ISO Insight document-analysis
system. It composes the three applications that make up the system into a single
Kubernetes cluster the way they would run in production — a React frontend, the
FastAPI/Celery backend, and the MCP/RAG agent tier plus its data stores — wired
together with namespaces, services, persistent storage, scaling, and networking.
A `local` overlay targets Docker Desktop for a one-machine setup; a `prod`
overlay targets a real cluster.

---

## Part of the ISO Insight system

This project does not replace the application codebases; it is the layer that
**packages and orchestrates them**. It is built on top of three sibling projects,
each of which already ships its own `Dockerfile` (and a `docker-compose.yml` for
local development). This repo is where those same images get assembled into a
cluster.

| Application | Source project | Image | Role in the cluster |
|---|---|---|---|
| Web UI | `REACT_Document_ui/frontend` | `iso-insight-ui` | React SPA served by nginx; reverse-proxies `/agent/*` and `/health` to the API |
| ISO Insight API + worker | `PYTHON_Document_Analyst_Copilot` | `iso-insight-api` | FastAPI entrypoint **and** the Celery worker (two roles, one image) |
| MCP / A2A agent + RAG | `PYTHON-Agent-MCP` | `iso-insight-mcp` | MCP server (RAG over Qdrant/MinIO/Postgres), the optional A2A agent, and the Postgres DDL used by an init Job |

The **data tier** (Qdrant, MinIO, Postgres, Redis) and the **external LLM / Atlassian
endpoints** live here in `cluster/` rather than in the app repos, because they are
shared infrastructure for the whole system, not part of any single application.

The runtime call chain:

```
Browser
  │  GET /agent/...                      (relative URL — no CORS)
  ▼
[iso-insight-ui :80] ── nginx proxy_pass ──▶ [iso-insight-api :8000]
                                                   │  submit Celery task → 202 + task_id
                                                   ▼
                                          [iso-insight-worker ×N]
                                                   │  MCP tool calls + LLM
                     ┌─────────────────────────────┼───────────────────────┐
                     ▼                             ▼                       ▼
              [agent-mcp :9000 /mcp]         [redis :6379]           LLM (ExternalName)
                     │                          (broker/result)
        ┌────────────┼─────────────┐
        ▼            ▼             ▼
   [qdrant:6333]  [minio:9000]  [postgres:5432]
    (vectors)      (S3 files)    (RAG metrics)
```

---

## What it deploys

Everything runs in a single namespace, `iso-insight`.

| Component | Kind | Image | Port | Notes |
|---|---|---|---|---|
| `iso-insight-ui` | Deployment + Service | `iso-insight-ui` | 80 | `LoadBalancer` (local) / `Ingress` (prod) |
| `iso-insight-api` | Deployment + Service | `iso-insight-api` | 8000 | **1 replica** — the LangGraph checkpointer is in-process memory |
| `iso-insight-worker` | Deployment | `iso-insight-api` | — | Celery; 2 replicas, HPA 1–5 (prod) |
| `agent-mcp` | Deployment + Service | `iso-insight-mcp` | 9000 | MCP `streamable_http` at `/mcp`; HPA 1–3 (prod) |
| `agent-a2a` | Deployment + Service | `iso-insight-mcp` | 10004/10005/10006 | optional A2A agent (safe to omit) |
| `redis` | StatefulSet + Service + PVC | `redis:7-alpine` | 6379 | Celery broker/result backend, AOF persistence |
| `qdrant` | StatefulSet + Service + PVC | `qdrant/qdrant:latest` | 6333 | vector store |
| `minio` | StatefulSet + 2 Services + PVC | `minio/minio:latest` | 9000 (API) / 9001 (console) | S3; bucket init Job creates the buckets |
| `postgres` | StatefulSet + Service + PVC | `postgres:15-alpine` | 5432 | `rag_metrics` DB; DDL init Job |
| external LLM / Atlassian MCP | ExternalName Services | — | — | DNS aliases to hosts outside the cluster |

Cross-cutting resources: **Namespace + ResourceQuota + LimitRange** (hard resource
ceiling for the namespace), **PodDisruptionBudgets** (min-available 1 for the stateful
and app tiers), **ConfigMaps** (all non-secret configuration) and **Secrets**
(credentials, created separately — see below).

---

## Repository layout

```
KUBERNETES_RAC_CLUSTER/
├── README.md                     # this file — operator's guide
├── Makefile                      # one-shot commands (Git Bash + GNU make, optional)
├── .gitignore                    # keeps real *.secrets.env out of source control
└── cluster/
    ├── iso-insight.secrets.env.example     # template  →  k8s Secret `iso-insight-secrets`
    ├── agent-mcp.secrets.env.example       # template  →  k8s Secret `agent-mcp-secrets`
    ├── base/
    │   ├── kustomization.yaml
    │   ├── 00-namespace.yaml               # Namespace + LimitRange + ResourceQuota
    │   ├── 10-configmap.yaml               # iso-insight-config, agent-mcp-config
    │   ├── 20-externalname.yaml            # LLM / Atlassian MCP DNS aliases
    │   ├── 21-redis.yaml
    │   ├── 22-qdrant.yaml
    │   ├── 23-minio.yaml                   # StatefulSet + minio-init-buckets Job
    │   ├── 24-postgres.yaml
    │   ├── 25-postgres-init.yaml           # postgres-ddl-init Job
    │   ├── 30-agent-mcp.yaml
    │   ├── 31-agent-a2a.yaml               # optional
    │   ├── 40-iso-insight-api.yaml
    │   ├── 41-iso-insight-worker.yaml
    │   ├── 50-iso-insight-ui.yaml
    │   └── 60-pdb.yaml
    └── overlays/
        ├── local/
        │   ├── kustomization.yaml          # re-tags images to :local
        │   └── local-ui-loadbalancer.yaml  # UI exposed as a LoadBalancer
        └── prod/
            ├── kustomization.yaml          # re-tags images to a pinned registry
            ├── hpa.yaml
            ├── ingress.yaml
            └── networkpolicies.yaml
```

The base is the canonical, environment-independent set of manifests. Overlays only
**transform** the base (image tags, service type, add HPA/Ingress/NetworkPolicy) —
they never redefine a resource.

---

## Prerequisites

- **A cluster.** Either Docker Desktop with the Kubernetes engine enabled (local
  path), or a real cluster such as k3s / EKS / GKE (production path).
- **`kubectl`** configured with a working context.
- **GNU `make` + Git Bash** — optional convenience only. Every command below is also
  shown in plain form for PowerShell.
- **The three source repos** on this machine at their build paths, if you intend to
  build the images here:
  - `H:\PROJEKTY VS CODE\REACT_Document_ui\frontend`
  - `E:\PROJEKTY\PYTHON_Document_Analyst_Copilot`
  - `E:\PROJEKTY\PYTHON-Agent-MCP`
- **External services reachable from the cluster** (edit `base/20-externalname.yaml`
  to point at yours):
  - LM Studio chat endpoint — default `192.168.50.113:1234`
  - LM Studio embedding + chat endpoint — default `192.168.50.127:1234`
  - Atlassian MCP (Jira/Confluence) — default `host.docker.internal:9002`
    (resolves in Docker Desktop only; use a real address on a real cluster)

---

## Quick start — local (Docker Desktop)

### 0. Enable the Kubernetes engine

Docker Desktop's built-in cluster is **off by default**. Without it, every `kubectl`
command fails with no cluster to talk to.

1. Docker Desktop → **Settings → Kubernetes** → **Enable Kubernetes** → **Apply & Restart**.
2. Wait for "Kubernetes is running", then confirm:

   ```powershell
   kubectl config use-context docker-desktop
   kubectl get nodes
   ```

   Docker Desktop ships metrics-server, so HPA will work locally.

### 1. Build the three images

```powershell
docker build -t iso-insight-ui:local  "H:\PROJEKTY VS CODE\REACT_Document_ui\frontend"
docker build -t iso-insight-api:local "E:\PROJEKTY\PYTHON_Document_Analyst_Copilot"
docker build -t iso-insight-mcp:local "E:\PROJEKTY\PYTHON-Agent-MCP"
```

> Git Bash + make: `make build`. The `:local` tag matches what the `local` overlay
> expects; `imagePullPolicy: IfNotPresent` plus Docker Desktop's shared Docker
> daemon means the cluster uses these local images without any registry.

### 2. Create the Secrets

Copy the two templates and fill in real values (empty values are fine for
self-hosted / no-auth setups):

```powershell
Copy-Item cluster\iso-insight.secrets.env.example cluster\iso-insight.secrets.env
Copy-Item cluster\agent-mcp.secrets.env.example   cluster\agent-mcp.secrets.env
# edit both files in your editor
```

Two consistency rules that matter:
- In `agent-mcp.secrets.env`, **`METRICS_DB_PASSWORD` must equal `POSTGRES_PASSWORD`**
  (the app connects as user `postgres` with that password).
- The S3 credentials (`S3_AKID`/`S3_SK`) should match the MinIO root account
  (`MINIO_ROOT_USER`/`MINIO_ROOT_PASSWORD`).

Then build the Secrets (idempotent upsert — re-run freely after editing):

```powershell
# Git Bash + make:  make secrets
```

The raw equivalent (no `make`), for each file, strips comment/blank lines and
upserts the Secret:

```powershell
kubectl get namespace iso-insight 2>$null | Out-Null; if (-not $?) { kubectl create namespace iso-insight }

# iso-insight-secrets
Get-Content cluster\iso-insight.secrets.env | Where-Object { $_ -match '^[\w]+=' } | Set-Content .tmp-iso.env
kubectl -n iso-insight create secret generic iso-insight-secrets --from-env-file=.tmp-iso.env --dry-run=client -o yaml | kubectl apply -f -
Remove-Item .tmp-iso.env

# agent-mcp-secrets
Get-Content cluster\agent-mcp.secrets.env | Where-Object { $_ -match '^[\w]+=' } | Set-Content .tmp-mcp.env
kubectl -n iso-insight create secret generic agent-mcp-secrets --from-env-file=.tmp-mcp.env --dry-run=client -o yaml | kubectl apply -f -
Remove-Item .tmp-mcp.env
```

### 3. Apply the manifests

```powershell
kubectl apply -k cluster/overlays/local
```

> Git Bash + make: `make deploy-local`.

One command applies the namespace, quotas, ConfigMaps, ExternalName services, the
whole data tier (StatefulSets + PVCs), both init Jobs, all Deployments, the PDBs,
and the patch that makes the UI a `LoadBalancer`.

### 4. Verify

```powershell
kubectl -n iso-insight get jobs      # both should reach "Complete" (1/1)
kubectl -n iso-insight get pods -o wide
kubectl -n iso-insight get svc
```

Watch for: both Jobs `Complete` (if `Failed`, read
`kubectl -n iso-insight logs job/<name>`); the data-tier pods `1/1 Running`; and
`iso-insight-api` at `1/1` READY — its readiness probe hits `/health`, which only
passes once the broker is reachable, so a ready API means the chain is connected.

Optional rollout waits:

```powershell
kubectl -n iso-insight rollout status deploy/iso-insight-api
kubectl -n iso-insight rollout status deploy/agent-mcp
```

### 5. Open the UI

Most reliable (independent of the LoadBalancer):

```powershell
kubectl -n iso-insight port-forward svc/iso-insight-ui 5173:80
```

Then open **http://localhost:5173**.

Alternatively, the `LoadBalancer` created by the `local` overlay:

```powershell
kubectl -n iso-insight get svc iso-insight-ui
```

In Docker Desktop the `EXTERNAL-IP` is `localhost`; open the port it shows (if it's
80 you may need admin rights to bind the host port — which is why `port-forward` is
the easier path).

### 6. Tear down

```powershell
kubectl delete -k cluster/overlays/local
# or remove the whole namespace:
kubectl delete namespace iso-insight
```

> Git Bash + make: `make destroy`. (Docker images remain on disk.)

### One-shot (Git Bash + make)

```bash
cp cluster/iso-insight.secrets.env.example cluster/iso-insight.secrets.env
cp cluster/agent-mcp.secrets.env.example   cluster/agent-mcp.secrets.env
# fill in both files, then:
make up        # build + secrets + deploy-local, then verify
```

---

## Configuration & secrets

Configuration is split the same way the applications already split their `.env`
files — with the one change that **hosts are replaced by in-cluster service names**
(`host.docker.internal:8011` → `agent-mcp:9000`, `localhost:6333` → `qdrant:6333`,
etc.).

- **ConfigMaps** (`iso-insight-config`, `agent-mcp-config`) — everything that is not
  secret: URLs, model names, timeouts, Celery settings, collection names. Defined in
  `base/10-configmap.yaml`.
- **Secrets** (`iso-insight-secrets`, `agent-mcp-secrets`) — API keys, MCP bearer
  tokens, and passwords. **Not** part of the kustomize build; created from the
  gitignored `cluster/*.secrets.env` files by `make secrets`. Only the `.example`
  templates are tracked.

Both are injected into their workloads via `envFrom`. The two Secrets feed:
- `iso-insight-secrets` → `iso-insight-api`, `iso-insight-worker`
- `agent-mcp-secrets` → `agent-mcp`, `agent-a2a`, and the `minio`/`postgres`
  containers + init Jobs (via `secretKeyRef` for their root credentials)

---

## Production

The `prod` overlay already layers on the parts that distinguish a real deployment:

- **Image pinning** — base uses `:latest`; the prod overlay re-tags to a pinned
  registry path (`registry.home.arpa/executeit/...:1.0.0`). Always push versioned
  images before a prod apply; never run `:latest` in production.
- **HorizontalPodAutoscaler** — `iso-insight-worker` 1–5 and `agent-mcp` 1–3 on CPU.
  The API and the data tier are deliberately not scaled.
- **Ingress + TLS** — `iso-insight` Ingress (nginx class) with a cert-manager issuer
  and a TLS host. Set your real host and issuer.
- **NetworkPolicy** — default-deny-ingress plus the minimal allowed paths. (Not
  applied in `local`, because Docker Desktop's CNI does not enforce NetworkPolicy.)

Before a production rollout, also handle:

1. **Cluster** — point `kubectl` at the real cluster; the manifests do not change.
2. **`host.docker.internal`** — it will not resolve; retarget `atlassian-mcp-external`
   (and the LLM ExternalNames) at real addresses.
3. **Ingress auth** — no layer authenticates inbound traffic today; add OIDC /
   mTLS at the edge, and fill in the (currently empty) `RAG_*_MCP_TOKEN` values.
4. **Storage** — set a real `storageClassName` and sizes on the PVCs; plan backups
   for Qdrant / Postgres / MinIO.
5. **LLM on GPU** — for scale, replace the LM Studio endpoints with an in-cluster
   serving deployment (e.g. vLLM) and drop the ExternalNames.
6. **Langfuse (optional)** — tracing is a NoOp while its keys/host are empty.
7. **GitOps** — track `cluster/` in git and drive deploys with ArgoCD instead of
   manual `kubectl apply`.
8. **Monitoring** — metrics-server (for HPA) is the floor; add Prometheus + Grafana.

---

## Troubleshooting

```powershell
kubectl -n iso-insight get pods -w                       # watch live
kubectl -n iso-insight describe pod <pod>                # ImagePull / CrashLoop / probe causes
kubectl -n iso-insight logs -l app.kubernetes.io/name=iso-insight-api --tail=80
kubectl -n iso-insight logs job/postgres-ddl-init        # why the DDL didn't apply
kubectl -n iso-insight exec -it qdrant-0 -- sh           # enter a pod
kubectl -n iso-insight port-forward svc/iso-insight-api 8000:8000
curl http://localhost:8000/agent/health
kubectl -n iso-insight get events --sort-by=.lastTimestamp
```

Symptoms:

- **`ImagePullBackOff`** — the image isn't built or the tag is wrong:
  `docker images | Select-String iso-insight`.
- **`CreateContainerConfigError`** (api/worker/mcp) — a Secret is missing; redo step 2.
- **`iso-insight-api` stuck `0/1` READY** — `/health` isn't passing; usually the
  broker (redis) isn't up yet. Check the API logs.
- **A Job `Failed`** — `kubectl -n iso-insight logs job/<job>` (most often the DDL
  or the bucket init).
- **UI loads but analyses never finish** — worker/agent-mcp can't reach an external
  service; confirm the cluster can reach the LM Studio hosts and the Atlassian MCP.
