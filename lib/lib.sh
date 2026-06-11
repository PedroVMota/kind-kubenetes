#!/usr/bin/env bash
# =============================================================================
# lib/lib.sh — shared bash library
# -----------------------------------------------------------------------------
# Sourced by every script. Provides: logging, command checks, kube waits,
# /etc/hosts editing, Gitea API helpers, ArgoCD repo secret, CoreDNS patching,
# cross-network wiring to the external Gitea, and git helpers.
#
# Usage in a script:
#   set -euo pipefail
#   source "$(dirname "${BASH_SOURCE[0]}")/../lib/lib.sh"   # adjust depth
# =============================================================================

# Resolve the repository root no matter where we are sourced from.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

# Load configuration exactly once.
# Order (later overrides earlier for plain vars; config.env only fills defaults
# via ${VAR:-...} so user files always WIN):
#   1. .env        — your machine-specific overrides (git-ignored)
#   2. .env.local  — secrets / personal overrides (git-ignored)
#   3. config.env  — defaults + derived values (committed)
if [[ -z "${__CONFIG_LOADED:-}" ]]; then
  set -a
  # shellcheck disable=SC1091
  [[ -f "$REPO_ROOT/.env" ]]       && source "$REPO_ROOT/.env"
  # shellcheck disable=SC1091
  [[ -f "$REPO_ROOT/.env.local" ]] && source "$REPO_ROOT/.env.local"
  # shellcheck disable=SC1091
  source "$REPO_ROOT/config.env"
  set +a
  __CONFIG_LOADED=1
fi

# ----------------------------------------------------------------------------
# Logging (timestamped, colorized when attached to a TTY)
# ----------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RESET="\033[0m"; C_BLUE="\033[34m"; C_GREEN="\033[32m"
  C_YELLOW="\033[33m"; C_RED="\033[31m"
else
  C_RESET=""; C_BLUE=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi

_ts() { date "+%Y-%m-%dT%H:%M:%S%z"; }
log()  { echo -e "${C_BLUE}[$(_ts)] [INFO]${C_RESET}  $*"; }
ok()   { echo -e "${C_GREEN}[$(_ts)] [ OK ]${C_RESET}  $*"; }
warn() { echo -e "${C_YELLOW}[$(_ts)] [WARN]${C_RESET}  $*" >&2; }
err()  { echo -e "${C_RED}[$(_ts)] [FAIL]${C_RESET}  $*" >&2; }
die()  { err "$*"; exit 1; }

# ----------------------------------------------------------------------------
# start_log <app-name>
#   Tee all stdout/stderr to <REPO_ROOT>/<app-name>.init.log per the contract.
# ----------------------------------------------------------------------------
start_log() {
  local app="$1"
  exec > >(tee -a "$REPO_ROOT/${app}.init.log") 2>&1
  log "===== ${app} init started ====="
}

# ----------------------------------------------------------------------------
# need_cmd <cmd...>  — assert required binaries are on PATH
# ----------------------------------------------------------------------------
need_cmd() {
  local missing=0 c
  for c in "$@"; do
    if ! command -v "$c" >/dev/null 2>&1; then
      err "required command not found: $c"; missing=1
    fi
  done
  [[ "$missing" -eq 0 ]] || die "install the missing prerequisites and retry"
}

# ----------------------------------------------------------------------------
# retry <attempts> <sleep-base-seconds> -- <command...>
#   Exponential backoff retry (base, 2x, 4x, 8x...).
# ----------------------------------------------------------------------------
retry() {
  local attempts="$1" base="$2"; shift 2
  [[ "$1" == "--" ]] && shift
  local n=1 delay="$base"
  until "$@"; do
    if (( n >= attempts )); then
      err "command failed after ${attempts} attempts: $*"; return 1
    fi
    warn "attempt ${n}/${attempts} failed; retrying in ${delay}s: $*"
    sleep "$delay"; delay=$(( delay * 2 )); n=$(( n + 1 ))
  done
}

# ----------------------------------------------------------------------------
# Kubernetes waits
# ----------------------------------------------------------------------------
kube_ns() { kubectl get namespace "$1" >/dev/null 2>&1 || kubectl create namespace "$1"; }

kube_label_injection() {
  local ns="$1"
  kube_ns "$ns"
  kubectl label namespace "$ns" istio-injection=enabled --overwrite
}

kube_wait_rollout() {
  local kind="$1" name="$2" ns="$3"
  log "waiting for ${kind}/${name} in ${ns} ..."
  kubectl -n "$ns" rollout status "$kind/$name" --timeout="${WAIT_TIMEOUT}"
}

kube_wait_pods() {
  local ns="$1" selector="${2:-}"
  log "waiting for pods Ready in ${ns} ${selector:+($selector)} ..."
  if [[ -n "$selector" ]]; then
    kubectl -n "$ns" wait --for=condition=Ready pods -l "$selector" --timeout="${WAIT_TIMEOUT}"
  else
    kubectl -n "$ns" wait --for=condition=Ready pods --all --timeout="${WAIT_TIMEOUT}"
  fi
}

kube_wait_crd() {
  local crd="$1"
  log "waiting for CRD ${crd} ..."
  retry 30 2 -- kubectl get crd "$crd" >/dev/null 2>&1
}

# ----------------------------------------------------------------------------
# /etc/hosts management (requires sudo). Only platform *.local domains —
# NEVER gitae.docker.local (external infra).
# ----------------------------------------------------------------------------
HOSTS_BEGIN="# >>> kind-platform managed block >>>"
HOSTS_END="# <<< kind-platform managed block <<<"

hosts_write() {
  local entries_file="$REPO_ROOT/hosts/entries"
  [[ -f "$entries_file" ]] || die "missing $entries_file"
  log "refreshing managed block in /etc/hosts (sudo required)"
  hosts_remove
  {
    echo "$HOSTS_BEGIN"
    grep -vE '^\s*#' "$entries_file" | grep -vE '^\s*$'
    echo "$HOSTS_END"
  } | sudo tee -a /etc/hosts >/dev/null
  ok "/etc/hosts updated"
}

hosts_remove() {
  if grep -qF "$HOSTS_BEGIN" /etc/hosts 2>/dev/null; then
    log "removing existing managed block from /etc/hosts (sudo required)"
    sudo sed -i.bak "/$(printf '%s' "$HOSTS_BEGIN" | sed 's/[][\.*^$/]/\\&/g')/,/$(printf '%s' "$HOSTS_END" | sed 's/[][\.*^$/]/\\&/g')/d" /etc/hosts
  fi
}

# ============================================================================
# CROSS-NETWORK REACHABILITY TO THE EXTERNAL GITEA
# ============================================================================

# kind_network_gateway — gateway IP (the host) of the kind Docker network.
kind_network_gateway() {
  docker network inspect "$KIND_NETWORK" \
    -f '{{ range .IPAM.Config }}{{ if .Gateway }}{{ .Gateway }}{{ end }}{{ end }}' \
    | awk '{print $1; exit}'
}

# gitea_container_ip_on_kind — Gitea container IP on the kind network.
gitea_container_ip_on_kind() {
  docker inspect "$GITEA_CONTAINER_NAME" \
    --format "{{ with index .NetworkSettings.Networks \"$KIND_NETWORK\" }}{{ .IPAddress }}{{ end }}"
}

# wire_gitea_reachability — make gitae.docker.local routable+resolvable from pods.
#   Half 1 (network path) + Half 2 (name resolution via CoreDNS).
wire_gitea_reachability() {
  need_cmd docker kubectl
  local target_ip
  case "$GITEA_RESOLUTION_MODE" in
    host-gateway)
      target_ip="$(kind_network_gateway)"
      [[ -n "$target_ip" ]] || die "could not determine kind network gateway"
      log "resolution mode=host-gateway → ${GITEA_HOST_DOMAIN} -> ${target_ip} (host)"
      log "ensure the Gitea reverse proxy is reachable on the host at port ${GITEA_HTTP_PORT_HOST}"
      ;;
    container)
      if ! docker ps --format '{{.Names}}' | grep -qx "$GITEA_CONTAINER_NAME"; then
        die "Gitea container '$GITEA_CONTAINER_NAME' not running; cannot use container mode"
      fi
      log "connecting Gitea container '${GITEA_CONTAINER_NAME}' to network '${KIND_NETWORK}'"
      docker network connect "$KIND_NETWORK" "$GITEA_CONTAINER_NAME" 2>/dev/null \
        || log "(already connected)"
      target_ip="$(gitea_container_ip_on_kind)"
      [[ -n "$target_ip" ]] || die "could not determine Gitea container IP on ${KIND_NETWORK}"
      log "resolution mode=container → ${GITEA_HOST_DOMAIN} -> ${target_ip} (container)"
      warn "container mode reaches the INTERNAL port (${GITEA_INTERNAL_HTTP_PORT});"
      warn "set GITEA_HTTP_PORT_HOST=${GITEA_INTERNAL_HTTP_PORT} in config.env for this mode."
      ;;
    *)
      die "unknown GITEA_RESOLUTION_MODE='${GITEA_RESOLUTION_MODE}' (host-gateway|container)"
      ;;
  esac
  coredns_add_host "$GITEA_HOST_DOMAIN" "$target_ip"
}

# coredns_add_host <domain> <ip>
#   Inject an idempotent, marker-guarded hosts{} block into the CoreDNS Corefile
#   so pods resolve <domain> to <ip>.
coredns_add_host() {
  local domain="$1" ip="$2"
  log "patching CoreDNS: ${domain} -> ${ip}"
  local cf tmp newcf block
  cf="$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')"

  # Strip any previous managed block for idempotency.
  cf="$(printf '%s\n' "$cf" | awk '
    /# BEGIN gitea-hosts/ {skip=1}
    skip!=1 {print}
    /# END gitea-hosts/ {skip=0}')"

  block=$(cat <<EOF
    # BEGIN gitea-hosts
    hosts {
        ${ip} ${domain}
        fallthrough
    }
    # END gitea-hosts
EOF
)
  # Insert the block right after the first server block opener ".:53 {".
  newcf="$(printf '%s\n' "$cf" | awk -v blk="$block" '
    {print}
    /\.:53[[:space:]]*\{/ && !done {print blk; done=1}')"

  tmp="$(mktemp)"; printf '%s\n' "$newcf" > "$tmp"
  kubectl -n kube-system create configmap coredns \
    --from-file=Corefile="$tmp" --dry-run=client -o yaml | kubectl apply -f -
  rm -f "$tmp"
  kubectl -n kube-system rollout restart deployment coredns
  kubectl -n kube-system rollout status deployment coredns --timeout="${WAIT_TIMEOUT}"
  ok "CoreDNS patched and restarted"
}

# ============================================================================
# GITEA API HELPERS (integration only — never lifecycle)
# ============================================================================

# _gitea_auth_header — prefer token, fall back to basic auth.
_gitea_auth_curl() {
  # usage: _gitea_auth_curl <curl-args...>
  if [[ -n "${GITEA_TOKEN:-}" ]]; then
    curl -fsSL -H "Authorization: token ${GITEA_TOKEN}" "$@"
  elif [[ -n "${GITEA_PASSWORD:-}" ]]; then
    curl -fsSL -u "${GITEA_USER}:${GITEA_PASSWORD}" "$@"
  else
    die "no Gitea credentials: export GITEA_TOKEN (preferred) or GITEA_PASSWORD"
  fi
}

# gitea_reachable_host — verify the external Gitea API answers from the HOST.
gitea_reachable_host() {
  log "verifying Gitea reachable from host: ${GITEA_URL_HOST}"
  retry 5 2 -- curl -fsS -o /dev/null "${GITEA_URL_HOST}/api/v1/version"
  ok "Gitea reachable from host"
}

# gitea_reachable_cluster — verify the external Gitea is reachable from a POD.
gitea_reachable_cluster() {
  log "verifying Gitea reachable from inside the cluster"
  local name="gitea-reach-$RANDOM"
  if kubectl run "$name" --rm -i --restart=Never \
        --image=curlimages/curl:8.11.1 --command -- \
        sh -c "curl -fsS -o /dev/null -w '%{http_code}' ${GITEA_URL_HOST}/api/v1/version" \
        | grep -qE '^(200|401|403)'; then
    ok "Gitea reachable from inside the cluster"
  else
    err "Gitea NOT reachable from inside the cluster."
    err "Check: docker network wiring, CoreDNS patch, GITEA_RESOLUTION_MODE."
    return 1
  fi
}

# gitea_ensure_org — create the org if missing (idempotent).
gitea_ensure_org() {
  log "ensuring Gitea org '${GITEA_ORG}' exists"
  if _gitea_auth_curl -o /dev/null "${GITEA_URL_HOST}/api/v1/orgs/${GITEA_ORG}" 2>/dev/null; then
    ok "org '${GITEA_ORG}' already exists"
    return 0
  fi
  _gitea_auth_curl -X POST \
    -H "Content-Type: application/json" \
    -d "{\"username\":\"${GITEA_ORG}\"}" \
    "${GITEA_URL_HOST}/api/v1/orgs" >/dev/null \
    && ok "org '${GITEA_ORG}' created" \
    || die "failed to create org '${GITEA_ORG}'"
}

# gitea_ensure_repo — create the IaC repo under the org if missing (idempotent).
gitea_ensure_repo() {
  log "ensuring Gitea repo '${GITEA_ORG}/${GITEA_REPO}' exists"
  if _gitea_auth_curl -o /dev/null \
        "${GITEA_URL_HOST}/api/v1/repos/${GITEA_ORG}/${GITEA_REPO}" 2>/dev/null; then
    ok "repo already exists"
    return 0
  fi
  _gitea_auth_curl -X POST \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"${GITEA_REPO}\",\"private\":false,\"auto_init\":false,\"default_branch\":\"main\"}" \
    "${GITEA_URL_HOST}/api/v1/orgs/${GITEA_ORG}/repos" >/dev/null \
    && ok "repo created" \
    || die "failed to create repo '${GITEA_ORG}/${GITEA_REPO}'"
}

# ============================================================================
# ARGOCD repository secret so ArgoCD can pull from the external Gitea.
# ============================================================================
argocd_repo_secret() {
  local ns="argocd"
  kube_ns "$ns"
  local cred
  if [[ -n "${GITEA_TOKEN:-}" ]]; then
    cred="$GITEA_TOKEN"
  elif [[ -n "${GITEA_PASSWORD:-}" ]]; then
    cred="$GITEA_PASSWORD"
  else
    die "no Gitea credentials for ArgoCD repo secret"
  fi
  log "registering external Gitea repo with ArgoCD"
  kubectl -n "$ns" create secret generic gitea-repo \
    --from-literal=type=git \
    --from-literal=url="${GITEA_REPO_URL}" \
    --from-literal=username="${GITEA_USER}" \
    --from-literal=password="${cred}" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n "$ns" label secret gitea-repo \
    argocd.argoproj.io/secret-type=repository --overwrite
  ok "ArgoCD repository secret 'gitea-repo' configured"
}

# ============================================================================
# GIT helpers against the EXTERNAL Gitea
# ============================================================================

# _git_remote_with_creds — embed credentials in the push URL (never committed).
_git_remote_with_creds() {
  local cred
  if [[ -n "${GITEA_TOKEN:-}" ]]; then cred="${GITEA_USER}:${GITEA_TOKEN}"
  elif [[ -n "${GITEA_PASSWORD:-}" ]]; then cred="${GITEA_USER}:${GITEA_PASSWORD}"
  else echo "${GITEA_REPO_URL}"; return; fi
  echo "http://${cred}@${GITEA_HOST_DOMAIN}:${GITEA_HTTP_PORT_HOST}/${GITEA_ORG}/${GITEA_REPO}.git"
}

git_init_remote() {
  cd "$REPO_ROOT"
  if [[ ! -d .git ]]; then
    log "no .git found — initializing repository"
    git init -q
    git checkout -q -B main
  fi
  if git remote | grep -qx gitea; then
    git remote set-url gitea "$(_git_remote_with_creds)"
  else
    git remote add gitea "$(_git_remote_with_creds)"
  fi
  ok "git remote 'gitea' -> ${GITEA_REPO_URL}"
}

git_commit_all() {
  local msg="${1:-platform: update IaC}"
  cd "$REPO_ROOT"
  git add -A
  if git diff --cached --quiet; then
    log "nothing to commit"
  else
    git -c user.name="${GIT_AUTHOR_NAME:-platform-bot}" \
        -c user.email="${GIT_AUTHOR_EMAIL:-platform-bot@local}" \
        commit -q -m "$msg"
    ok "committed: $msg"
  fi
}

git_push() {
  cd "$REPO_ROOT"
  local branch; branch="$(git rev-parse --abbrev-ref HEAD)"
  log "pushing '${branch}' to external Gitea"
  retry 4 2 -- git push -u gitea "$branch":main
  ok "pushed to ${GITEA_REPO_URL}"
}
