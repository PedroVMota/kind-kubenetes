# =============================================================================
# Makefile — single entry point for the kind platform
# -----------------------------------------------------------------------------
# Two lifecycle layers, kept distinct:
#   SUBSTRATE (the kind cluster):  install / uninstall  = create / delete
#   PLATFORM  (workloads on it):   up / down / reset / purge
#
# All configuration lives in config.env. Scripts source lib/lib.sh which loads
# it. Recipes that need variables source config.env themselves.
# =============================================================================
# Use bash from PATH (falls back to /bin/bash). Recipes rely on pipefail.
SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.ONESHELL:
.DEFAULT_GOAL := help

ROOT := $(shell pwd)
# Load config the same way lib/lib.sh does: .env -> .env.local -> config.env
# (user files win; config.env only fills defaults). Used by recipes that echo
# or branch on variables; scripts source lib/lib.sh which does the same.
include_cfg = set -a; \
	[ -f $(ROOT)/.env ] && source $(ROOT)/.env; \
	[ -f $(ROOT)/.env.local ] && source $(ROOT)/.env.local; \
	source $(ROOT)/config.env; set +a

.PHONY: help
help: ## Show this help
	@echo "kind-platform — make targets"
	@echo ""
	@echo "SUBSTRATE (kind cluster):"
	@echo "  install     create the kind cluster + wire Gitea reachability + CoreDNS patch"
	@echo "  uninstall   delete the kind cluster"
	@echo ""
	@echo "PLATFORM (on the cluster):"
	@echo "  up          ensure cluster, then Phase 0 + Phase 1 (full bring-up)"
	@echo "  down        remove the platform, keep the cluster"
	@echo "  reset       down then up"
	@echo "  purge       down then uninstall (delete the cluster)"
	@echo ""
	@echo "HOST DNS (platform *.local only; NOT gitae.docker.local):"
	@echo "  hosts       write/refresh the managed /etc/hosts block (sudo)"
	@echo "  unhosts     remove the managed /etc/hosts block (sudo)"
	@echo ""
	@echo "OPS:"
	@echo "  status      cluster + mesh + ArgoCD status + external Gitea check"
	@echo "  ui-argocd   open/port-forward the ArgoCD dashboard"
	@echo "  ui-dns      open/port-forward the DNS dashboard"
	@echo "  password    print the initial ArgoCD admin password"
	@echo ""
	@echo "GIT (against the EXTERNAL Gitea):"
	@echo "  git-init            init repo + set remote (create remote repo via API if missing)"
	@echo "  commit MSG=\"...\"    add + commit"
	@echo "  push                push current branch to the external Gitea"

# ---------------------------------------------------------------------------
# SUBSTRATE
# ---------------------------------------------------------------------------
.PHONY: install
install: ## Create the kind cluster + wire Gitea reachability
	@bash $(ROOT)/cluster/create.sh

.PHONY: uninstall
uninstall: ## Delete the kind cluster
	@bash $(ROOT)/cluster/delete.sh

# ---------------------------------------------------------------------------
# PLATFORM
# ---------------------------------------------------------------------------
.PHONY: ensure-cluster
ensure-cluster:
	@$(include_cfg)
	@if ! kind get clusters 2>/dev/null | grep -qx "$$KIND_CLUSTER_NAME"; then \
		echo "cluster missing — running install first"; \
		bash $(ROOT)/cluster/create.sh; \
	else \
		echo "cluster '$$KIND_CLUSTER_NAME' present"; \
	fi

.PHONY: up
up: ensure-cluster ## Full platform bring-up (Phase 0 + Phase 1)
	@bash $(ROOT)/bootstrap/bootstrap.sh

.PHONY: down
down: ## Remove the platform, keep the cluster
	@bash $(ROOT)/bootstrap/teardown.sh

.PHONY: reset
reset: down up ## down then up

.PHONY: purge
purge: down uninstall ## down then delete the cluster

# ---------------------------------------------------------------------------
# HOST DNS (/etc/hosts) — requires sudo
# ---------------------------------------------------------------------------
.PHONY: hosts
hosts: ## Write/refresh the managed *.local block in /etc/hosts (sudo)
	@source $(ROOT)/lib/lib.sh; hosts_write

.PHONY: unhosts
unhosts: ## Remove the managed *.local block from /etc/hosts (sudo)
	@source $(ROOT)/lib/lib.sh; hosts_remove; echo "managed block removed"

# ---------------------------------------------------------------------------
# OPS
# ---------------------------------------------------------------------------
.PHONY: status
status: ## Cluster + mesh + ArgoCD status + external Gitea check
	@$(include_cfg)
	@echo "=== kind clusters ==="; kind get clusters || true
	@echo "=== nodes ==="; kubectl get nodes -o wide 2>/dev/null || echo "(no cluster context)"
	@echo "=== istio ==="; kubectl -n istio-system get pods 2>/dev/null || true
	@echo "=== gateway ==="; kubectl -n istio-system get gateway 2>/dev/null || true
	@echo "=== argocd applications ==="; kubectl -n argocd get applications,applicationsets 2>/dev/null || true
	@echo "=== dns ==="; kubectl -n dns get pods 2>/dev/null || true
	@echo "=== external Gitea (host) ==="
	@if curl -fsS -o /dev/null "$$GITEA_URL_HOST/api/v1/version"; then \
		echo "reachable: $$GITEA_URL_HOST"; \
	else \
		echo "NOT reachable: $$GITEA_URL_HOST"; \
	fi

.PHONY: ui-argocd
ui-argocd: ## Open the ArgoCD dashboard (via Istio if hosts set, else port-forward)
	@$(include_cfg)
	@echo "ArgoCD UI: http://$$ARGOCD_DOMAIN  (requires 'make hosts')"
	@echo "Fallback port-forward on http://localhost:8080 (Ctrl-C to stop)..."
	@kubectl -n argocd port-forward svc/argocd-server 8080:80

.PHONY: ui-dns
ui-dns: ## Open the DNS dashboard (via Istio if hosts set, else port-forward)
	@$(include_cfg)
	@echo "DNS UI: http://$$DNS_DOMAIN  (requires 'make hosts')"
	@echo "Fallback port-forward on http://localhost:5380 (Ctrl-C to stop)..."
	@kubectl -n dns port-forward svc/technitium 5380:5380

.PHONY: password
password: ## Print the initial ArgoCD admin password
	@kubectl -n argocd get secret argocd-initial-admin-secret \
		-o jsonpath='{.data.password}' | base64 -d; echo

# ---------------------------------------------------------------------------
# GIT against the EXTERNAL Gitea (Makefile detects .git)
# ---------------------------------------------------------------------------
.PHONY: git-init
git-init: ## Init repo + set remote (create remote repo via Gitea API if missing)
	@source $(ROOT)/lib/lib.sh; \
	gitea_reachable_host; \
	gitea_ensure_org; \
	gitea_ensure_repo; \
	git_init_remote

.PHONY: commit
commit: ## add + commit (use MSG="your message")
	@source $(ROOT)/lib/lib.sh; git_commit_all "$(MSG)"

.PHONY: push
push: ## Push current branch to the external Gitea remote
	@source $(ROOT)/lib/lib.sh; git_init_remote; git_push
