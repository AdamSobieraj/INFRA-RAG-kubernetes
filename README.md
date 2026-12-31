# ISO Insight — Kubernetes Deployment

This repository is the **deployment layer** of the ISO Insight document-analysis
system. It composes the full system into a single Kubernetes cluster the way it
runs in production: the React frontend, the FastAPI/Celery backend, the
**5-service RAG stack** (MCP server, A2A agent, AG-UI adapter, and the two
on-demand ETL jobs), plus the shared data stores — wired together with a
namespace, services, persistent storage, scaling, and networking. A `local`
overlay targets Docker Desktop for a one-machine setup; a `prod` overlay targets
a real cluster.

---

## Part of the ISO Insight system

This project does not replace the application codebases; it is the layer that
**packages and orchestrates them**. It is built on top of **seven sibling
projects** in `~/projects/RAG-projects/`, each of which already ships its own
`Dockerfile`. This repo is where those same images get assembled into a cluster.

| Application | Source project | Image | Role in the cluster |
|---|---|---|---|
| Web UI | `REACT_RAG_Document_ui` | `iso-insight-ui` | React SPA served by nginx; reverse-proxies `/agent/*` and `/health` to the API |
| ISO Insight API + worker | `PYTHON_Document_Analyst_Copilot` | `iso-insight-api` | FastAPI entrypoint **and** the Celery worker (two roles, one image) |
| **RAG MCP server** | `PYTHON-RagMcpServer` | `rag-mcp-server` | the RAG "brain": FastMCP over HTTP at `rag-mcp:9000/mcp` — search, document tools, metrics |
| **A2A agent** | `PYTHON-AgentA2A` | `agent-a2a` | scenario B: A2A agent (`agent-a2a:10000`), calls rag-mcp as an internal MCP tool |
| **AG-UI adapter** | `PYTHON-AgUiAdapter` | `ag-ui-adapter` | scenario B: external A2A entry point (`ag-ui-adapter:10100`), forwards to agent-a2a |
| **Ingestion ETL** | `PYTHON-RagIngestion` | `rag-ingestion` | **Job**: markdown in S3 → chunk + embed → Qdrant |
| **Doc→Markdown ETL** | `document-to-markdown-pipeline` | `doc-to-md` | **Job**: raw office/PDF in S3 → markdown in S3 (via gotenberg + LLM) |

The **data tier** (Qdrant, MinIO, Postgres, Redis) and the **external LLM /
Atlassian endpoints** live here in `cluster/` rather than in the app repos,
because they are shared infrastructure for the whole system, not part of any
single application.

### The two runtime scenarios + the ETL pipeline

```
ETL (on-demand, NOT always-on):

  raw docs (docx/pdf/xlsx)
     │  operator uploads to bucket "docmd-incoming", prefix "general/"
     ▼
 [minio:9000]  ─── docmd Job (make job-docmd) ───▶  [minio:9000]
   docmd-incoming/                                     test-bucket/
   general/file.pdf                                    general_markdown/file.md
   (office via gotenberg:3000)                                 │
                                                               ▼
                                              [qdrant:6333]  ◀── rag-ingestion Job
                                               (vectors)         (make job-ingest)
                                                                 profile "dev":
                                                                 reads general_markdown,
                                                                 upserts iso20022_business
─────────────────────────────────────────────────────────────────────────────────────
Scenario A — the ISO Insight product:

  Browser ─▶ [iso-insight-ui :80] ─▶ [iso-insight-api :8000]
                                                 │ Celery task
                                                 ▼
                                        [iso-insight-worker ×N]
                                                 │ MCP tool calls
                                                 ▼
                                        [rag-mcp :9000 /mcp] ─▶ {qdrant, minio, postgres, LLM}

Scenario B — external A2A clients:

  A2A client ─▶ [ag-ui-adapter :10100] ─▶ [agent-a2a :10000] ─▶ [rag-mcp :9000 /mcp]
```

---

## What it deploys

Everything runs in a single namespace, `iso-insight`.

| Component | Kind | Image | Port | Notes |
|---|---|---|---|---|
| `iso-insight-ui` | Deployment + Service | `iso-insight-ui` | 80 | `LoadBalancer` (local) / `Ingress` (prod) |
| `iso-insight-api` | Deployment + Service | `iso-insight-api` | 8000 | **1 replica** — the LangGraph checkpointer is in-process memory |
| `iso-insight-worker` | Deployment | `iso-insight-api` | — | Celery; HPA 1–5 (prod) |
| `rag-mcp` | Deployment + Service | `rag-mcp-server` | 9000 | MCP `streamable_http` at `/mcp`; HPA 1–3 (prod) |
| `agent-a2a` | Deployment + Service | `agent-a2a` | 10000 (http) / 10001 (grpc) / 10002 (grpc-compat) | **1 replica** — in-memory rate limit + checkpoints |
| `ag-ui-adapter` | Deployment + Service | `ag-ui-adapter` | 10100 | **1 replica** — in-memory session store |
| `gotenberg` | Deployment + Service | `gotenberg/gotenberg:8.15.0` | 3000 | **disabled in base** — deployed together with the docmd Job |
| `docmd` | Job | `doc-to-md` | — | **disabled in base** — `make job-docmd` |
| `rag-ingestion` | Job | `rag-ingestion` | — | **disabled in base** — `make job-ingest` |
| `redis` | StatefulSet + Service + PVC | `redis:7-alpine` | 6379 | Celery broker/result backend, AOF persistence |
| `qdrant` | StatefulSet + Service + PVC | `qdrant/qdrant:latest` | 6333 | vector store |
| `minio` | StatefulSet + 2 Services + PVC | `minio/minio:latest` | 9000 (API) / 9001 (console) | S3; the init Job creates **both** buckets (`test-bucket`, `docmd-incoming`) |
| `postgres` | StatefulSet + Service + PVC | `postgres:15-alpine` | 5432 | `rag_metrics` DB; DDL init Job |
| external LLM / Atlassian MCP | ExternalName Services | — | — | DNS aliases to hosts outside the cluster |

Cross-cutting resources: **Namespace + ResourceQuota + LimitRange** (hard resource
ceiling for the namespace), **PodDisruptionBudgets** (min-available 1 for the
stateful and app tiers), **ConfigMaps** (all non-secret configuration) and
**Secrets** (credentials, created separately — see below).

---

## Repository layout

```
INFRA-RAG-kubernetes/
├── README.md                     # this file — operator's guide
├── Makefile                      # one-shot commands (GNU make, optional)
├── .gitignore                    # keeps real *.secrets.env out of source control
└── cluster/
    ├── iso-insight.secrets.env.example     # template  →  k8s Secret `iso-insight-secrets`
    ├── rag-stack.secrets.env.example       # template  →  k8s Secret `rag-stack-secrets`
    ├── base/
    │   ├── kustomization.yaml
    │   ├── 00-namespace.yaml               # Namespace + LimitRange + ResourceQuota
    │   ├── 10-configmap.yaml               # iso-insight-config + rag-stack-config
    │   ├── 20-externalname.yaml            # LLM / Atlassian MCP DNS aliases
    │   ├── 21-redis.yaml
    │   ├── 22-qdrant.yaml
    │   ├── 23-minio.yaml                   # StatefulSet + minio-init-buckets Job
    │   ├── 24-postgres.yaml
    │   ├── 25-postgres-init.yaml           # postgres-ddl-init Job (DDL ships in the rag-mcp image)
    │   ├── 30-rag-mcp.yaml
    │   ├── 31-agent-a2a.yaml
    │   ├── 32-ag-ui-adapter.yaml
    │   ├── 40-iso-insight-api.yaml
    │   ├── 41-iso-insight-worker.yaml
    │   ├── 50-iso-insight-ui.yaml
    │   └── 60-pdb.yaml
    ├── jobs/
    │   ├── docmd/                          # stage dir (shared): gotenberg + docmd Job
    │   │   ├── kustomization.yaml
    │   │   ├── 26-gotenberg.yaml           # office → PDF (stock, pinned image)
    │   │   └── 33-docmd.yaml               # raw docs → markdown Job
    │   ├── ingestion/                      # stage dir (shared): rag-ingestion Job
    │   │   ├── kustomization.yaml
    │   │   └── 34-rag-ingestion.yaml       # markdown → Qdrant vectors Job
    │   ├── local-docmd/
    │   │   └── kustomization.yaml          # wraps docmd/ with the :local image
    │   ├── local-ingestion/
    │   │   └── kustomization.yaml          # wraps ingestion/ with the :local image
    │   ├── prod-docmd/
    │   │   └── kustomization.yaml          # wraps docmd/ with a pinned registry image
    │   └── prod-ingestion/
    │       └── kustomization.yaml          # wraps ingestion/ with a pinned registry image
    └── overlays/
        ├── local/
        │   ├── kustomization.yaml          # re-tags all images to :local
        │   ├── local-ui-loadbalancer.yaml  # UI exposed as a LoadBalancer
        │   └── local-llm-endpoints.yaml    # LLM URLs → raw LAN IPs (CoreDNS can't CNAME to IPs)
        └── prod/
            ├── kustomization.yaml          # re-tags images to a pinned registry
            ├── hpa.yaml
            ├── ingress.yaml                # UI host + A2A (agents.*) host
            └── networkpolicies.yaml
```

The base is the canonical, environment-independent set of manifests. Overlays only
**transform** the base (image tags, service type, add HPA/Ingress/NetworkPolicy) —
they never redefine a resource. The `jobs/` tree is a different kind of opt-in:
the shared stage dirs (`docmd/`, `ingestion/`) hold the on-demand ETL
manifests, and the env wrappers (`local-*` / `prod-*`) add the image tag. You
apply those on demand (`make job-docmd` / `make job-ingest`) instead of as part
of the main deploy, so the Jobs only run when you feed them a corpus.

---

## Prerequisites

- **A cluster.** Either Docker Desktop with the Kubernetes engine enabled (local
  path), or a real cluster such as k3s / EKS / GKE (production path).
- **`kubectl`** configured with a working context, **`docker`** for the image
  builds, and GNU `make` if you want the shortcuts (optional — every command is
  also shown in plain form).
- **The seven source repos** as siblings of this one (all in
  `~/projects/RAG-projects/`):

  | Project | Docker build |
  |---|---|
  | `REACT_RAG_Document_ui` | `docker build -t iso-insight-ui:local .` |
  | `PYTHON_Document_Analyst_Copilot` | `docker build -t iso-insight-api:local .` |
  | `PYTHON-RagMcpServer` | `docker build -t rag-mcp-server:local .` |
  | `PYTHON-AgentA2A` | `docker build -t agent-a2a:local .` |
  | `PYTHON-AgUiAdapter` | `docker build -t ag-ui-adapter:local .` |
  | `PYTHON-RagIngestion` | `docker build -t rag-ingestion:local .` |
  | `document-to-markdown-pipeline` | `docker build -t doc-to-md:local .` |

  (`make build` runs all seven from this directory.)
- **External services reachable from the cluster** (edit `base/20-externalname.yaml`
  and the ConfigMaps to point at yours):
  - LM Studio chat endpoint — default `192.168.50.113:1234` (ISO Insight API/worker)
  - LM Studio embedding + chat endpoint — default `192.168.50.127:1234` (RAG stack)
  - Atlassian MCP (Jira/Confluence) — default `host.docker.internal:9002`
    (resolves in Docker Desktop only; use a real address on a real cluster)

---

## Quick start — local

### 0. Build the seven images

```bash
make build
# or per image:  make build-ragmcp && make build-a2a && ...
```

The `:local` tags match what the `local` overlay expects; `imagePullPolicy:
IfNotPresent` plus the shared Docker daemon means the cluster uses these local
images without any registry.

### 1. Create the Secrets

Copy the two templates and fill in real values (empty values are fine for
self-hosted / no-auth setups):

```bash
cp cluster/iso-insight.secrets.env.example cluster/iso-insight.secrets.env
cp cluster/rag-stack.secrets.env.example   cluster/rag-stack.secrets.env
# edit both files in your editor
```

Two consistency rules that matter (both in `rag-stack.secrets.env`):
- **`METRICS_DB_PASSWORD` must equal `POSTGRES_PASSWORD`** (the apps connect as
  user `postgres` with that password).
- The S3 credentials (`S3_AKID`/`S3_SK`) should match the MinIO root account
  (`MINIO_ROOT_USER`/`MINIO_ROOT_PASSWORD`).

Then build the Secrets (idempotent upsert — re-run freely after editing):

```bash
make secrets
```

The raw equivalent (no `make`), for each file, strips comment/blank lines and
upserts the Secret:

```bash
kubectl get namespace iso-insight 2>/dev/null || kubectl create namespace iso-insight

grep -E '^[A-Za-z_][A-Za-z0-9_]*=' cluster/iso-insight.secrets.env | tr -d '\r' > .tmp-iso.env
kubectl -n iso-insight create secret generic iso-insight-secrets --from-env-file=.tmp-iso.env --dry-run=client -o yaml | kubectl apply -f -
rm -f .tmp-iso.env

grep -E '^[A-Za-z_][A-Za-z0-9_]*=' cluster/rag-stack.secrets.env | tr -d '\r' > .tmp-rag.env
kubectl -n iso-insight create secret generic rag-stack-secrets --from-env-file=.tmp-rag.env --dry-run=client -o yaml | kubectl apply -f -
rm -f .tmp-rag.env
```

### 2. Apply the manifests

```bash
kubectl apply -k cluster/overlays/local
# or:  make deploy-local
```

One command applies the namespace, quotas, ConfigMaps, ExternalName services, the
whole data tier (StatefulSets + PVCs), both init Jobs, all Deployments, and the
PDBs, plus the patches that make the UI a `LoadBalancer` and point the LLM
endpoints at the raw LAN IPs. (The ETL tier is **not** in this set — it is
on-demand, see the next section.)

### 3. Verify

```bash
kubectl -n iso-insight get jobs      # minio-init-buckets + postgres-ddl-init → "Complete"
kubectl -n iso-insight get pods -o wide
kubectl -n iso-insight get svc
```

Watch for: both Jobs `Complete` (if `Failed`, read
`kubectl -n iso-insight logs job/<name>`); the data-tier pods `1/1 Running`; the
RAG-stack pods (`rag-mcp`, `agent-a2a`, `ag-ui-adapter`) ready; and
`iso-insight-api` at `1/1` READY — its readiness probe hits `/health`, which only
passes once the broker is reachable, so a ready API means the chain is connected.

Optional rollout waits:

```bash
kubectl -n iso-insight rollout status deploy/iso-insight-api
kubectl -n iso-insight rollout status deploy/rag-mcp
```

### 4. Open the UI

Most reliable (independent of the LoadBalancer):

```bash
kubectl -n iso-insight port-forward svc/iso-insight-ui 5173:80
```

Then open **http://localhost:5173**.

Alternatively, the `LoadBalancer` created by the `local` overlay:

```bash
kubectl -n iso-insight get svc iso-insight-ui
```

### 5. Tear down

```bash
kubectl delete -k cluster/overlays/local
# or remove the whole namespace:
kubectl delete namespace iso-insight
# or:  make destroy        (make destroy-jobs for the ETL tier too)
```

### One-shot

```bash
cp cluster/iso-insight.secrets.env.example cluster/iso-insight.secrets.env
cp cluster/rag-stack.secrets.env.example   cluster/rag-stack.secrets.env
# fill in both files, then:
make up        # build + secrets + deploy-local, then verify
```

---

## Feeding the RAG stack — the ETL pipeline (on-demand)

The RAG stack ships **empty**: Qdrant has no vectors and `test-bucket` has no
markdown until you run the two ETL Jobs. The chain is:

```
raw docs → docmd-incoming/general/   →  docmd Job   →  test-bucket/general_markdown/
                                            (gotenberg for office)
test-bucket/general_markdown/        →  rag-ingestion Job  →  qdrant: iso20022_business
```

### 1. Upload raw documents

The `minio-init-buckets` Job created both buckets. Put your source documents
(`.pdf`, `.docx`, `.xlsx`, `.pptx`) into **`docmd-incoming`**, prefix
**`general/`** (e.g. `docmd-incoming/general/spec.pdf`). Any S3 client works —
minio `mc`, the web console (minio-console:9001), rclone, the AWS CLI…

### 2. Run the docmd Job (raw → markdown)

```bash
make job-docmd
```

This applies `cluster/jobs/local-docmd` (the local wrapper around the shared
`docmd/` stage dir) — which deploys **gotenberg**
(office → PDF) and the **docmd** Job together — then **waits** for the Job to
finish and prints its tail logs. The Job reads every file under
`docmd-incoming/general/` and writes `test-bucket/general_markdown/<name>.md`.

### 3. Run the ingestion Job (markdown → vectors)

```bash
make job-ingest
```

This applies `cluster/jobs/local-ingestion` (the local wrapper around the
shared `ingestion/` stage dir). The Job (profile `dev`) reads
`test-bucket/general_markdown/`, chunks the documents, embeds them with the
`EMBEDDING_*` endpoint and upserts into the Qdrant collection
**`iso20022_business`**.

**Skip guard:** if the collection is already non-empty (and the profile does not
force-refresh), the Job logs `SKIP: Database not empty. Ingestion skipped.` and
exits 0 — re-running it is safe. To force a re-ingest, drop the collection first
(`qdrant` API: DELETE /collections/iso20022_business) and run again.

### 4. Query

Now the UI (scenario A) or an A2A client (scenario B) can ask questions — rag-mcp
searches the collection and the document tools read the markdown from
`test-bucket`.

```bash
make jobs        # both stages in order, if you prefer one command
```

---

## RagClient (dev tool, not deployed)

`PYTHON-RagClient` is a developer CLI for poking rag-mcp directly (single queries,
metric checks). It is **not** part of the cluster. For in-cluster debugging use
the debug shell instead:

```bash
make shell       # bash pod with MCP_HOST=rag-mcp / MCP_PORT=9000, from inside the cluster
```

---

## Configuration & secrets

Configuration is split the same way the applications already split their `.env`
files — with the one change that **hosts are replaced by in-cluster service names**
(`localhost:6333` → `qdrant:6333`, `localhost:9000` → `minio:9000`, etc.).

- **ConfigMaps** — everything that is not secret: URLs, model names, timeouts,
  collection names, Celery settings.
  - `iso-insight-config` → the ISO Insight API/worker (scenario A), including the
    MCP URLs (`RAG_DEFAULT_MCP_URL` etc. → `http://rag-mcp:9000/mcp`).
  - `rag-stack-config` → **the union of non-secret config for the five RAG
    services**: S3/MinIO (buckets, prefix), Qdrant, embeddings, chat, metrics DB,
    the A2A/adapter wiring (`A2A_AGENT_URL`, `ADAPTER_*`), gotenberg, and
    service-specific `APP__*` overrides for rag-mcp/rag-ingestion.
  - Defined in `base/10-configmap.yaml`; the local overlay patches the LLM URLs
    to raw LAN IPs (`local-llm-endpoints.yaml`).
- **Secrets** — API keys and passwords. **Not** part of the kustomize build;
  created from the gitignored `cluster/*.secrets.env` files by `make secrets`.
  Only the `.example` templates are tracked. **Never commit the real files.**

Both are injected into their workloads via `envFrom`:
- `iso-insight-secrets` → `iso-insight-api`, `iso-insight-worker`
- `rag-stack-secrets` → `rag-mcp`, `agent-a2a`, the `docmd` + `rag-ingestion`
  Jobs, and the `minio`/`postgres` containers + init Jobs (via `secretKeyRef`
  for their root credentials). `ag-ui-adapter` takes **no** secret at all.

Deliberately **no global `APP_PROFILE`**: "profile" means different things in each
service, so service-specific values are set with explicit `APP__*` keys in
`rag-stack-config` (rag-mcp) or passed as CLI flags (the ingestion Job runs
`--profile dev`).

---

## Production

The `prod` overlay already layers on the parts that distinguish a real deployment:

- **Image pinning** — base uses `:latest`; the prod overlay re-tags all seven
  images to a pinned registry path (`registry.home.arpa/executeit/...:1.0.0`).
  Always push versioned images before a prod apply; never run `:latest` in
  production. The ETL Jobs get the same treatment via `cluster/jobs/prod-docmd`
  and `cluster/jobs/prod-ingestion`.
- **HorizontalPodAutoscaler** — `iso-insight-worker` 1–5 and `rag-mcp` 1–3 on
  CPU. The API, agent-a2a and ag-ui-adapter are deliberately pinned to 1 replica
  (in-process state), and the data tier is not scaled.
- **Ingress + TLS** — two hosts on the nginx class: `iso-insight.example.com`
  (UI, scenario A) and `agents.iso-insight.example.com` (ag-ui-adapter, scenario
  B), with a cert-manager issuer. Set your real hosts and issuer.
- **NetworkPolicy** — default-deny-ingress plus the minimal allowed paths for
  both scenarios and both ETL Jobs. (Not applied in `local`, because Docker
  Desktop's CNI does not enforce NetworkPolicy.)

Before a production rollout, also handle:

1. **Cluster** — point `kubectl` at the real cluster; the manifests do not change.
2. **`host.docker.internal`** — it will not resolve; retarget
   `atlassian-mcp-external` (and the LLM ExternalNames) at real addresses.
3. **Ingress auth** — no layer authenticates inbound traffic today; add OIDC /
   mTLS at the edge, and fill in the (currently empty) `RAG_*_MCP_TOKEN` values.
4. **Storage** — set a real `storageClassName` and sizes on the PVCs; plan backups
   for Qdrant / Postgres / MinIO.
5. **ETL scale** — the Jobs are CPU-bound on the LLM/remote endpoints; if a corpus
   is huge, split it across several `general/` prefixes or raise
   `activeDeadlineSeconds` (both Jobs already allow 6h/12h per attempt).
6. **LLM on GPU** — for scale, replace the LM Studio endpoints with an in-cluster
   serving deployment (e.g. vLLM) and drop the ExternalNames.
7. **Langfuse (optional)** — tracing is a NoOp while its keys/host are empty.
8. **GitOps** — track `cluster/` in git and drive deploys with ArgoCD instead of
   manual `kubectl apply` (including the on-demand ETL Jobs via
   `cluster/jobs/prod-docmd` / `cluster/jobs/prod-ingestion`).
9. **Monitoring** — metrics-server (for HPA) is the floor; add Prometheus +
   Grafana. The `rag_metrics` Postgres DB already captures per-query metrics.

---

## Troubleshooting

```bash
kubectl -n iso-insight get pods -w                       # watch live
kubectl -n iso-insight describe pod <pod>                # ImagePull / CrashLoop / probe causes
kubectl -n iso-insight logs -l app.kubernetes.io/name=rag-mcp --tail=80
kubectl -n iso-insight logs job/postgres-ddl-init        # why the DDL didn't apply
kubectl -n iso-insight logs job/docmd                    # which doc failed to convert
kubectl -n iso-insight logs job/rag-ingestion            # SKIP / chunk / embed progress
kubectl -n iso-insight exec -it qdrant-0 -- sh           # enter a pod
kubectl -n iso-insight port-forward svc/iso-insight-api 8000:8000
curl http://localhost:8000/agent/health
kubectl -n iso-insight get events --sort-by=.lastTimestamp
# quick MCP smoke test from inside the cluster:
kubectl -n iso-insight run --rm -it sh --image=rag-mcp-server:local --restart=Never -- bash
```

Symptoms:

- **`ImagePullBackOff`** — the image isn't built or the tag is wrong:
  `docker images | grep -E 'rag-|agent-a2a|ag-ui|doc-to-md|iso-insight'`.
- **`CreateContainerConfigError`** (rag-mcp / agent-a2a / a Job) — the
  `rag-stack-secrets` Secret is missing; redo the secrets step.
- **`iso-insight-api` stuck `0/1` READY** — `/health` isn't passing; usually the
  broker (redis) isn't up yet. Check the API logs.
- **A Job `Failed`** — `kubectl -n iso-insight logs job/<job>` (most often the DDL
  or the bucket init; for the ETL Jobs: the initContainer waits, so a timeout
  means gotenberg/minio/qdrant/the LLM host was unreachable from the cluster).
- **rag-ingestion exits 0 but Qdrant is unchanged** — the skip guard: the
  collection was already non-empty. Drop the collection and re-run.
- **UI loads but analyses never finish** — worker/rag-mcp can't reach an external
  service; confirm the cluster can reach the LM Studio hosts and the Atlassian MCP.
- **ag-ui-adapter `/readyz` returns 503** — `A2A_AGENT_URL` is unset or
  agent-a2a is down; check `kubectl -n iso-insight get pod -l app.kubernetes.io/name=agent-a2a`.
