#!/usr/bin/env bash
# =============================================================================
# cli/gitea-external/init.sh — integrate with the EXTERNAL Gitea (Phase 0)
# -----------------------------------------------------------------------------
# This script NEVER installs, deploys or manages the Gitea server lifecycle.
# It only INTEGRATES with the pre-existing Gitea container:
#   1. verify Gitea reachable from the HOST
#   2. verify Gitea reachable from INSIDE the cluster (proves the wiring)
#   3. create the org + IaC repo via the Gitea API if missing
#   4. register repo credentials as an ArgoCD repository secret
# Log -> $REPO_ROOT/gitea-external.init.log
#
# Requires: GITEA_TOKEN (preferred) or GITEA_PASSWORD in the environment.
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
APP_NAME="gitea-external"
start_log "$APP_NAME"

need_cmd curl kubectl docker

log "external Gitea target: ${GITEA_URL_HOST}  (repo: ${GITEA_ORG}/${GITEA_REPO})"

# --- 1. reachable from host -----------------------------------------------
gitea_reachable_host

# --- 2. reachable from inside the cluster (validates cross-network wiring) -
gitea_reachable_cluster

# --- 3. create org + repo via the Gitea API (idempotent) ------------------
gitea_ensure_org
gitea_ensure_repo

# --- 4. ArgoCD repository secret ------------------------------------------
argocd_repo_secret

ok "===== gitea-external integration complete ====="
log "ArgoCD will pull IaC from: ${GITEA_REPO_URL}"
