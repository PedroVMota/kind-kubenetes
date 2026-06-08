#!/usr/bin/env bash
# =============================================================================
# bootstrap/bootstrap.sh — orchestrate the full platform bring-up
# -----------------------------------------------------------------------------
# Phase 0 (imperative, cli/):
#   istio -> dns -> argocd -> external Gitea integration -> push IaC
# Phase 1 (declarative, gitops/):
#   apply the ApplicationSet root app; ArgoCD then syncs everything else from
#   the EXTERNAL Gitea and re-adopts the foundation where practical.
#
# Assumes the substrate (kind cluster + Gitea reachability) is already up
# (the Makefile's `up` target ensures `install` ran first).
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/lib.sh"

need_cmd kubectl helm istioctl curl envsubst git docker

log "########## PHASE 0 — imperative foundation ##########"

log "--- istio ---";          bash "$REPO_ROOT/cli/istio/init.sh"
log "--- dns ---";            bash "$REPO_ROOT/cli/dns/init.sh"
log "--- argocd ---";         bash "$REPO_ROOT/cli/argocd/init.sh"
log "--- gitea-external ---"; bash "$REPO_ROOT/cli/gitea-external/init.sh"

log "--- pushing IaC to external Gitea ---"
git_init_remote
git_commit_all "platform: bootstrap IaC"
git_push

log "########## PHASE 1 — hand off to ArgoCD ##########"
log "applying root app (ApplicationSet) -> ${GITEA_REPO_URL}"
envsubst < "$REPO_ROOT/gitops/root-app.yaml" | kubectl apply -f -

log "waiting for ArgoCD to register the root ApplicationSet"
retry 30 2 -- kubectl -n argocd get applicationset root-app >/dev/null 2>&1

# Best-effort wait for generated Applications to reach Synced/Healthy. Non-fatal:
# first sync can take a while pulling images; inspect with the watch command below.
log "waiting (best-effort) for Applications to become Synced/Healthy"
deadline=$(( $(date +%s) + 300 ))
while (( $(date +%s) < deadline )); do
  apps="$(kubectl -n argocd get applications -o name 2>/dev/null || true)"
  if [[ -n "$apps" ]]; then
    notready="$(kubectl -n argocd get applications \
      -o jsonpath='{range .items[*]}{.status.sync.status}/{.status.health.status} {end}' 2>/dev/null \
      | tr ' ' '\n' | grep -vE '^Synced/Healthy$' | grep -v '^$' || true)"
    if [[ -z "$notready" ]]; then ok "all Applications Synced/Healthy"; break; fi
  fi
  sleep 5
done
[[ $(date +%s) -lt $deadline ]] || warn "timeout waiting for full sync (continuing) — check: kubectl -n argocd get applications"

ok "bootstrap complete."
log "ArgoCD UI : http://${ARGOCD_DOMAIN}"
log "DNS UI    : http://${DNS_DOMAIN}"
[[ "${ISTIO_INSTALL_KIALI}" == "true" ]] && log "Kiali UI  : http://${ISTIO_DOMAIN}"
log "Watch sync: kubectl -n argocd get applications -w"
