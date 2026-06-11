#!/usr/bin/env bash
# =============================================================================
# cluster/delete.sh — delete the kind cluster (SUBSTRATE uninstall)
# -----------------------------------------------------------------------------
# Deletes ONLY the kind cluster. If the Gitea container was connected to the
# kind network (container mode), we detach it but NEVER stop/remove Gitea.
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/lib.sh"

need_cmd kind docker

if ! kind get clusters 2>/dev/null | grep -qx "$KIND_CLUSTER_NAME"; then
  ok "kind cluster '${KIND_CLUSTER_NAME}' does not exist — nothing to delete"
  exit 0
fi

# In container mode, detach the EXTERNAL Gitea from the kind network first so the
# network can be torn down cleanly. We only disconnect; we never touch Gitea.
if [[ "${GITEA_RESOLUTION_MODE}" == "container" ]]; then
  if docker network inspect "$KIND_NETWORK" >/dev/null 2>&1 \
     && docker network inspect "$KIND_NETWORK" -f '{{range .Containers}}{{.Name}} {{end}}' \
        | grep -qw "$GITEA_CONTAINER_NAME"; then
    log "detaching external Gitea from kind network (Gitea itself is untouched)"
    docker network disconnect "$KIND_NETWORK" "$GITEA_CONTAINER_NAME" || true
  fi
fi

log "deleting kind cluster '${KIND_CLUSTER_NAME}'"
kind delete cluster --name "$KIND_CLUSTER_NAME"
ok "kind cluster deleted (external Gitea left running)"
