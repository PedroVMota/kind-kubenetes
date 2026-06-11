#!/usr/bin/env bash
# =============================================================================
# bootstrap/teardown.sh — remove the PLATFORM but keep the kind cluster
# -----------------------------------------------------------------------------
# Reverses Phase 1 then Phase 0. NEVER touches the external Gitea.
#   - delete the root ApplicationSet + all ArgoCD Applications (prunes apps)
#   - delete app namespaces/workloads
#   - uninstall argocd, dns, kiali, istio
# Idempotent: missing pieces are skipped.
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/lib.sh"

need_cmd kubectl

log "removing root ApplicationSet (stops generating apps)"
kubectl -n argocd delete applicationset root-app --ignore-not-found

log "deleting all ArgoCD Applications (prunes their workloads)"
kubectl -n argocd delete applications --all --ignore-not-found || true

log "deleting app namespace 'apps'"
kubectl delete namespace apps --ignore-not-found

log "uninstalling ArgoCD"
helm uninstall argocd -n argocd 2>/dev/null || true
kubectl delete namespace argocd --ignore-not-found

log "uninstalling DNS server"
kubectl delete namespace dns --ignore-not-found

if [[ "${ISTIO_INSTALL_KIALI}" == "true" ]]; then
  log "uninstalling Kiali"
  helm uninstall kiali-server -n istio-system 2>/dev/null || true
fi

log "uninstalling Istio"
if command -v istioctl >/dev/null 2>&1; then
  istioctl uninstall --purge -y 2>/dev/null || true
fi
kubectl delete namespace istio-system --ignore-not-found

ok "platform removed — kind cluster '${KIND_CLUSTER_NAME}' left running"
log "the external Gitea was not modified."
