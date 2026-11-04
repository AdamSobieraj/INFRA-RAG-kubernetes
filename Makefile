# ==============================================================================
# ISO Insight — Kubernetes quick commands
# ==============================================================================
# Run from THIS directory (the KUBERNETES_RAC_CLUSTER root), in Git Bash
# (the bundled bash from Git for Windows). GNU make is optional — every command
# below is also given as a plain command in README.md, so you can drive the
# whole thing from PowerShell without make.
#
#   make up          # one shot: build + secrets + deploy + verify
#   make deploy-local / verify / destroy   # individual steps
# ==============================================================================

NS      := iso-insight

# Source contexts (spaces are fine — they are quoted at the point of use).
UI_SRC  := H:/PROJEKTY VS CODE/REACT_Document_ui/frontend
API_SRC := E:/PROJEKTY/PYTHON_Document_Analyst_Copilot
MCP_SRC := E:/PROJEKTY/PYTHON-Agent-MCP

# Local tags — the `local` overlay re-tags the base `:latest` images to these.
UI_IMAGE  := iso-insight-ui:local
API_IMAGE := iso-insight-api:local
MCP_IMAGE := iso-insight-mcp:local

KUSTO     := cluster/overlays/local

.PHONY: help build build-ui build-api build-mcp secrets deploy-local verify destroy up

help:
	@echo "ISO Insight — k8s quick commands (run from repo root, in Git Bash):"
	@echo ""
	@echo "  make build          build all 3 images (tags :local)"
	@echo "  make build-ui       build only the UI image"
	@echo "  make build-api      build only the API/worker image"
	@echo "  make build-mcp      build only the agent-mcp image"
	@echo "  make secrets        create/update the two k8s Secrets from cluster/*.secrets.env"
	@echo "  make deploy-local   kubectl apply -k $(KUSTO)"
	@echo "  make verify         show pods / services / jobs in namespace $(NS)"
	@echo "  make destroy        remove the local deployment (kubectl delete -k)"
	@echo "  make up             build + secrets + deploy-local, then verify"
	@echo ""
	@echo "First time only, before any of the above:"
	@echo "  cp cluster/iso-insight.secrets.env.example  cluster/iso-insight.secrets.env"
	@echo "  cp cluster/agent-mcp.secrets.env.example    cluster/agent-mcp.secrets.env"
	@echo "  (then fill in real values)"

build: build-ui build-api build-mcp

build-ui:
	@echo ">> docker build $(UI_IMAGE)   (context: $(UI_SRC))"
	docker build -t $(UI_IMAGE) "$(UI_SRC)"

build-api:
	@echo ">> docker build $(API_IMAGE)  (context: $(API_SRC))"
	docker build -t $(API_IMAGE) "$(API_SRC)"

build-mcp:
	@echo ">> docker build $(MCP_IMAGE)  (context: $(MCP_SRC))"
	docker build -t $(MCP_IMAGE) "$(MCP_SRC)"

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
	@echo ">> agent-mcp-secrets"
	@test -f cluster/agent-mcp.secrets.env || { echo "  ERROR: cluster/agent-mcp.secrets.env not found."; echo "  Copy it first:  cp cluster/agent-mcp.secrets.env.example cluster/agent-mcp.secrets.env"; echo "  Fill in your values, then re-run:  make secrets"; exit 1; }
	@grep -E '^[A-Za-z_][A-Za-z0-9_]*=' cluster/agent-mcp.secrets.env | tr -d '\r' > .tmp-agent-mcp.secrets.env
	@kubectl -n $(NS) create secret generic agent-mcp-secrets --from-env-file=.tmp-agent-mcp.secrets.env --dry-run=client -o yaml | kubectl apply -f -
	@rm -f .tmp-agent-mcp.secrets.env
	@echo ">> secrets up to date"

deploy-local:
	@kubectl apply -k $(KUSTO)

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

destroy:
	@echo ">> removing the local deployment (built docker images are NOT removed)"
	@kubectl delete -k $(KUSTO) --ignore-not-found

up: build secrets deploy-local
	@echo ""
	@echo ">> giving Pods a moment to schedule, then showing status"
	@$(MAKE) verify
