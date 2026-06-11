#!/usr/bin/env bash
# =============================================================================
# gitops/apps/whoami/init.sh — PREREQS ONLY for the whoami GitOps app
# -----------------------------------------------------------------------------
# Per the init.sh contract, GitOps app init scripts handle ONLY imperative
# prerequisites (namespaces, injection labels, secrets, CRDs). They MUST NOT
# deploy the workload — ArgoCD does that from the external Gitea.
#
# whoami needs nothing beyond the istio-injected 'apps' namespace (already
# created/labeled by cli/istio/init.sh). This script is idempotent and exists
# to demonstrate the contract; extend it if your app needs secrets/CRDs.
# Log -> $REPO_ROOT/whoami.init.log
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../../lib/lib.sh"
APP_NAME="whoami"
start_log "$APP_NAME"

need_cmd kubectl

# Ensure the target namespace exists with sidecar injection (idempotent).
kube_label_injection "apps"

ok "===== whoami prereqs ready (workload is deployed by ArgoCD) ====="
