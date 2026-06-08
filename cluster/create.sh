#!/usr/bin/env bash
# =============================================================================
# cluster/create.sh — create the kind cluster (SUBSTRATE) and wire reachability
# -----------------------------------------------------------------------------
#   1. render kind-config.yaml (node image, workers, extraPortMappings)
#   2. create the kind cluster (idempotent — skip if it already exists)
#   3. connect cross-network reachability to the external Gitea
#   4. patch CoreDNS so pods resolve gitae.docker.local
# Requires Docker access. Does NOT touch the external Gitea lifecycle.
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/lib.sh"

need_cmd kind kubectl docker envsubst

render_config() {
  local out="$REPO_ROOT/cluster/.kind-config.rendered.yaml"
  log "rendering kind config (${KIND_WORKERS} workers, image ${KIND_NODE_IMAGE})"
  envsubst '${KIND_NODE_IMAGE} ${ISTIO_HTTP_NODEPORT} ${ISTIO_HTTPS_NODEPORT}' \
    < "$REPO_ROOT/cluster/kind-config.yaml" > "$out"
  # Append worker nodes.
  local i
  for (( i=1; i<=KIND_WORKERS; i++ )); do
    {
      echo "  - role: worker"
      echo "    image: ${KIND_NODE_IMAGE}"
    } >> "$out"
  done
  echo "$out"
}

create_cluster() {
  if kind get clusters 2>/dev/null | grep -qx "$KIND_CLUSTER_NAME"; then
    ok "kind cluster '${KIND_CLUSTER_NAME}' already exists — skipping create"
    return 0
  fi
  local cfg; cfg="$(render_config)"
  log "creating kind cluster '${KIND_CLUSTER_NAME}'"
  kind create cluster --name "$KIND_CLUSTER_NAME" --config "$cfg" --wait "${WAIT_TIMEOUT}"
  ok "kind cluster created"
}

main() {
  create_cluster
  kubectl config use-context "kind-${KIND_CLUSTER_NAME}" >/dev/null
  log "waiting for cluster nodes to be Ready"
  kubectl wait --for=condition=Ready nodes --all --timeout="${WAIT_TIMEOUT}"

  # Cross-network reachability to the external Gitea (the hard part).
  wire_gitea_reachability

  ok "substrate ready: cluster up + Gitea reachability wired"
}

main "$@"
