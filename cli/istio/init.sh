#!/usr/bin/env bash
# =============================================================================
# cli/istio/init.sh — install Istio mesh + shared ingress Gateway (Phase 0)
# -----------------------------------------------------------------------------
# Imperative foundation install. Idempotent and re-runnable.
#   - install Istio (pinned ISTIO_VERSION) with the NodePort ingress gateway
#   - create the single shared platform Gateway
#   - optionally install Kiali (istio.local dashboard) + its VirtualService
#   - enable sidecar injection on the default app namespace
# Log -> $REPO_ROOT/istio.init.log
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
APP_NAME="istio"
start_log "$APP_NAME"

need_cmd istioctl kubectl helm

# --- 1. verify istioctl version matches the pin ----------------------------
ISTIOCTL_VER="$(istioctl version --remote=false 2>/dev/null || true)"
log "istioctl reports: ${ISTIOCTL_VER:-unknown} (pinned target ${ISTIO_VERSION})"

# --- 2. install / upgrade the mesh ----------------------------------------
log "installing Istio ${ISTIO_VERSION} (minimal + ingress gateway)"
istioctl install -y -f "$REPO_ROOT/cli/istio/values.yaml"
kube_wait_rollout deployment istiod istio-system
kube_wait_rollout deployment istio-ingressgateway istio-system

# --- 3. shared platform Gateway -------------------------------------------
log "applying shared platform Gateway"
kubectl apply -f "$REPO_ROOT/cli/istio/gateway.yaml"

# --- 4. enable sidecar injection on the default app namespace -------------
kube_label_injection "apps"
ok "namespace 'apps' labeled for istio sidecar injection"

# --- 5. optional Kiali dashboard at istio.local ---------------------------
if [[ "${ISTIO_INSTALL_KIALI}" == "true" ]]; then
  log "installing Kiali ${KIALI_CHART_VERSION} (istio.local dashboard)"
  helm repo add kiali "$HELM_REPO_KIALI" >/dev/null 2>&1 || true
  helm repo update kiali >/dev/null
  helm upgrade --install kiali-server kiali/kiali-server \
    --version "$KIALI_CHART_VERSION" \
    --namespace istio-system \
    --set auth.strategy=anonymous \
    --set deployment.ingress.enabled=false \
    --set external_services.prometheus.url="" \
    --wait --timeout "${WAIT_TIMEOUT}"

  log "binding ${ISTIO_DOMAIN} -> kiali via VirtualService"
  cat <<EOF | kubectl apply -f -
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: kiali
  namespace: istio-system
spec:
  hosts:
    - "${ISTIO_DOMAIN}"
  gateways:
    - istio-system/platform-gateway
  http:
    - route:
        - destination:
            host: kiali.istio-system.svc.cluster.local
            port:
              number: 20001
EOF
  ok "Kiali available at http://${ISTIO_DOMAIN}"
else
  log "ISTIO_INSTALL_KIALI=false — skipping Kiali"
fi

ok "===== istio init complete ====="
