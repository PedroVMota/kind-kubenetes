#!/usr/bin/env bash
# =============================================================================
# cli/dns/init.sh — deploy Technitium DNS server + dashboard (Phase 0)
# -----------------------------------------------------------------------------
# Imperative foundation install. Idempotent.
#   - namespace 'dns' with istio sidecar injection
#   - admin password secret (generated if absent; never committed)
#   - Technitium Deployment + Service + VirtualService (dns.local)
# Log -> $REPO_ROOT/dns.init.log
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
APP_NAME="dns"
start_log "$APP_NAME"

need_cmd kubectl envsubst

# --- 1. namespace + sidecar injection -------------------------------------
kube_label_injection "dns"

# --- 2. admin password secret (idempotent; generated once) ----------------
if ! kubectl -n dns get secret technitium-admin >/dev/null 2>&1; then
  pw="$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 20 || true)"
  [[ -n "$pw" ]] || pw="ChangeMe-$(date +%s)"
  kubectl -n dns create secret generic technitium-admin --from-literal=password="$pw"
  ok "generated Technitium admin password (stored in secret dns/technitium-admin)"
  log "retrieve it with: kubectl -n dns get secret technitium-admin -o jsonpath='{.data.password}' | base64 -d"
else
  ok "Technitium admin secret already exists"
fi

# --- 3. render + apply manifests ------------------------------------------
log "deploying Technitium ${TECHNITIUM_VERSION} (dashboard at http://${DNS_DOMAIN})"
envsubst '${TECHNITIUM_VERSION} ${DNS_DOMAIN}' \
  < "$REPO_ROOT/cli/dns/manifests.yaml" | kubectl apply -f -

kube_wait_rollout deployment technitium dns
ok "===== dns init complete — dashboard: http://${DNS_DOMAIN} ====="
