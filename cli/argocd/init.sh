#!/usr/bin/env bash
# =============================================================================
# cli/argocd/init.sh — install ArgoCD (Phase 0); becomes self-managed in Phase 1
# -----------------------------------------------------------------------------
# Imperative foundation install. Idempotent.
#   - namespace 'argocd' (+ istio injection)
#   - ArgoCD via argo-helm (pinned ARGOCD_CHART_VERSION)
#   - VirtualService binding argocd.local -> argocd-server
# The external-Gitea repo secret is added by cli/gitea-external/init.sh.
# Log -> $REPO_ROOT/argocd.init.log
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
APP_NAME="argocd"
start_log "$APP_NAME"

need_cmd kubectl helm

# --- 1. namespace ----------------------------------------------------------
# Intentionally NOT istio-injected: ArgoCD's repo-server/redis/controller can
# stall behind sidecar startup ordering and mTLS. Injection is reserved for app
# namespaces (the 'apps' namespace is labeled by cli/istio/init.sh). ArgoCD is
# still reachable via the platform Gateway VirtualService below.
kube_ns "argocd"

# --- 2. install ArgoCD via helm -------------------------------------------
log "installing ArgoCD (chart ${ARGOCD_CHART_VERSION})"
helm repo add argo "$HELM_REPO_ARGO" >/dev/null 2>&1 || true
helm repo update argo >/dev/null
helm upgrade --install argocd argo/argo-cd \
  --version "$ARGOCD_CHART_VERSION" \
  --namespace argocd \
  -f "$REPO_ROOT/cli/argocd/values.yaml" \
  --wait --timeout "${WAIT_TIMEOUT}"

kube_wait_rollout deployment argocd-server argocd
kube_wait_rollout deployment argocd-repo-server argocd

# --- 3. VirtualService for argocd.local -----------------------------------
log "binding ${ARGOCD_DOMAIN} -> argocd-server"
cat <<EOF | kubectl apply -f -
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: argocd-server
  namespace: argocd
spec:
  hosts:
    - "${ARGOCD_DOMAIN}"
  gateways:
    - istio-system/platform-gateway
  http:
    - route:
        - destination:
            host: argocd-server.argocd.svc.cluster.local
            port:
              number: 80
EOF

ok "ArgoCD UI: http://${ARGOCD_DOMAIN}  (user: admin)"
log "admin password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
ok "===== argocd init complete ====="
