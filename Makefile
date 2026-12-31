# ==============================================================================
# ISO Insight — Kubernetes quick commands
# ==============================================================================
# Run from THIS directory (the INFRA-RAG-kubernetes root). GNU make is optional
# — every command below is also given as a plain command in README.md.
#
#   make up          # one shot: build + secrets + deploy + verify
#   make deploy-local / verify / destroy   # individual steps
#   make job-docmd / job-ingest / jobs     # the on-demand ETL pipeline
# ==============================================================================

NS      := iso-insight

# Source contexts — the sibling projects in ~/projects/RAG-projects/
# (relative to THIS directory; spaces are fine, they are quoted at the point of use).
UI_SRC     := ../REACT_RAG_Document_ui
API_SRC    := ../PYTHON_Document_Analyst_Copilot
RAGMCP_SRC := ../PYTHON-RagMcpServer
A2A_SRC    := ../PYTHON-AgentA2A
AGUI_SRC   := ../PYTHON-AgUiAdapter
INGEST_SRC := ../PYTHON-RagIngestion
DOCMD_SRC  := ../document-to-markdown-pipeline

# Local tags — the `local` overlay re-tags the base `:latest` images to these.
UI_IMAGE     := iso-insight-ui:local
API_IMAGE    := iso-insight-api:local
RAGMCP_IMAGE := rag-mcp-server:local
A2A_IMAGE    := agent-a2a:local
AGUI_IMAGE   := ag-ui-adapter:local
INGEST_IMAGE := rag-ingestion:local
DOCMD_IMAGE  := doc-to-md:local

KUSTO     := cluster/overlays/local
JOBS_DOCMD  := cluster/jobs/local-docmd.yaml
JOBS_INGEST := cluster/jobs/local-ingestion.yaml

.PHONY: help build build-ui build-api build-ragmcp build-a2a build-agui \
        build-ingest build-docmd secrets deploy-local job-docmd job-ingest jobs \
        verify destroy destroy-jobs shell up

help:
	@echo "ISO Insight — k8s quick commands (run from this repo root):"
	@echo ""
	@echo "  make build          build all 7 images (tags :local)"
	@echo "  make build-ui / build-api / build-ragmcp / build-a2a"
	@echo "  make build-agui / build-ingest / build-docmd    # single images"
	@echo "  make secrets        create/update the two k8s Secrets from cluster/*.secrets.env"
	@echo "  make deploy-local   kubectl apply -k $(KUSTO)"
	@echo "  make job-docmd      run the document-to-markdown ETL Job (waits for it to finish)"
	@echo "  make job-ingest     run the chunk+embed ingestion Job (waits for it to finish)"
	@echo "  make jobs           job-docmd then job-ingest (the full ETL chain)"
	@echo "  make verify         show pods / services / jobs in namespace $(NS)"
	@echo "  make shell          interactive debug pod inside the cluster (bash)"
	@echo "  make destroy        remove the local deployment (kubectl delete -k)"
	@echo "  make destroy-jobs   also remove the on-demand ETL tier (gotenberg + Jobs)"
	@echo "  make up             build + secrets + deploy-local, then verify"
	@echo ""
	@echo "First time only, before any of the above:"
	@echo "  cp cluster/iso-insight.secrets.env.example cluster/iso-insight.secrets.env"
	@echo "  cp cluster/rag-stack.secrets.env.example   cluster/rag-stack.secrets.env"
	@echo "  (then fill in real values)"

build: build-ui build-api build-ragmcp build-a2a build-agui build-ingest build-docmd

build-ui:
	@echo ">> docker build $(UI_IMAGE)   (context: $(UI_SRC))"
	docker build -t $(UI_IMAGE) "$(UI_SRC)"

build-api:
	@echo ">> docker build $(API_IMAGE)  (context: $(API_SRC))"
	docker build -t $(API_IMAGE) "$(API_SRC)"

build-ragmcp:
	@echo ">> docker build $(RAGMCP_IMAGE)  (context: $(RAGMCP_SRC))"
	docker build -t $(RAGMCP_IMAGE) "$(RAGMCP_SRC)"

build-a2a:
	@echo ">> docker build $(A2A_IMAGE)  (context: $(A2A_SRC))"
	docker build -t $(A2A_IMAGE) "$(A2A_SRC)"

build-agui:
	@echo ">> docker build $(AGUI_IMAGE)  (context: $(AGUI_SRC))"
	docker build -t $(AGUI_IMAGE) "$(AGUI_SRC)"

build-ingest:
	@echo ">> docker build $(INGEST_IMAGE)  (context: $(INGEST_SRC))"
	docker build -t $(INGEST_IMAGE) "$(INGEST_SRC)"

build-docmd:
	@echo ">> docker build $(DOCMD_IMAGE)  (context: $(DOCMD_SRC))"
	docker build -t $(DOCMD_IMAGE) "$(DOCMD_SRC)"

# Idempotent: builds a Secret from the KEY=VALUE lines of the .secrets.env file
# (comments/blank lines stripped) and upserts it with --dry-run=client | apply.
secrets:
	@echo ">> ensuring namespace $(NS) exists"
	@kubectl get namespace $(NS) >/dev/null 2>&1 || kubectl create namespace $(NS)
	@echo ">> iso-insight-secrets"
	@test -f cluster/iso-insight.secrets.env || { echo "  ERROR: cluster/iso-insight.secrets.env not found."; echo "  Copy it first:  cp cluster/iso-insight.secrets.env.example cluster/iso-insight.secrets.env"; echo "  Fill in your values, then re-run:  make secrets"; exit 1; }
	@grep -E '^[A-Za-z_][A-Za-z0-9_]*=' cluster/iso-insight.secrets.env | tr -d '\r' > .tmp-iso-insight.secrets.env
	@kubectl -n $(NS) create secret generic iso-insight-secrets --from-env-file=.tmp-iso-insight.secrets.env --dry-run=client -o yaml | kubectl apply -f -
	@rm -f .tmp-iso-insight.secrets.env
	@echo ">> rag-stack-secrets"
	@test -f cluster/rag-stack.secrets.env || { echo "  ERROR: cluster/rag-stack.secrets.env not found."; echo "  Copy it first:  cp cluster/rag-stack.secrets.env.example cluster/rag-stack.secrets.env"; echo "  Fill in your values, then re-run:  make secrets"; exit 1; }
	@grep -E '^[A-Za-z_][A-Za-z0-9_]*=' cluster/rag-stack.secrets.env | tr -d '\r' > .tmp-rag-stack.secrets.env
	@kubectl -n $(NS) create secret generic rag-stack-secrets --from-env-file=.tmp-rag-stack.secrets.env --dry-run=client -o yaml | kubectl apply -f -
	@rm -f .tmp-rag-stack.secrets.env
	@echo ">> secrets up to date"

deploy-local:
	@kubectl apply -k $(KUSTO)

# --- On-demand ETL (the corpus pipeline) --------------------------------------
# Jobs are immutable once created: delete the old Job before re-applying the
# new spec. The docmd stage deploys gotenberg together with the Job.
job-docmd:
	@echo ">> running the docmd Job (raw docs -> markdown)"
	@kubectl -n $(NS) delete job docmd --ignore-not-found
	@kubectl apply -f $(JOBS_DOCMD)
	@kubectl -n $(NS) wait --for=condition=Complete job/docmd --timeout=7200s
	@kubectl -n $(NS) logs job/docmd --tail=20

job-ingest:
	@echo ">> running the rag-ingestion Job (markdown -> Qdrant vectors)"
	@kubectl -n $(NS) delete job rag-ingestion --ignore-not-found
	@kubectl apply -f $(JOBS_INGEST)
	@kubectl -n $(NS) wait --for=condition=Complete job/rag-ingestion --timeout=43200s
	@kubectl -n $(NS) logs job/rag-ingestion --tail=20

jobs: job-docmd job-ingest

# --- Verify / teardown ---------------------------------------------------------
verify:
	@echo ">> Pods"
	@kubectl -n $(NS) get pods -o wide
	@echo ""
	@echo ">> Services (note the UI LoadBalancer IP)"
	@kubectl -n $(NS) get svc
	@echo ""
	@echo ">> Jobs (minio-init-buckets, postgres-ddl-init should finish 'Complete')"
	@kubectl -n $(NS) get jobs
	@echo ""
	@echo "Watch live:   kubectl -n $(NS) get pods -w"
	@echo "Logs a pod:   kubectl -n $(NS) logs -l app.kubernetes.io/name=iso-insight-api --tail=50"

# Interactive debug pod inside the cluster (reuses the locally built image,
# which already has the S3/Qdrant/LLM env — handy to curl the MCP endpoint).
shell:
	@kubectl -n $(NS) run --rm -it rag-client-shell --restart=Never \
		--image=$(RAGMCP_IMAGE) \
		--env MCP_HOST=rag-mcp --env MCP_PORT=9000 \
		--command -- bash

destroy:
	@echo ">> removing the local deployment (built docker images are NOT removed)"
	@kubectl delete -k $(KUSTO) --ignore-not-found

destroy-jobs:
	@echo ">> removing the on-demand ETL tier (gotenberg + the two Jobs)"
	@kubectl -n $(NS) delete job docmd rag-ingestion --ignore-not-found
	@kubectl delete -f $(JOBS_DOCMD) --ignore-not-found
	@kubectl delete -f $(JOBS_INGEST) --ignore-not-found

up: build secrets deploy-local
	@echo ""
	@echo ">> giving Pods a moment to schedule, then showing status"
	@$(MAKE) verify
