#!/usr/bin/env bash
#
# Simple ArgoCD install/update for an existing Kubernetes cluster.
#
# It always runs:
#   helm upgrade --install <release> argo/argo-cd -f <values.yaml>
# then registers the Git repository and applies the root Application.
#
# Run the same command again to update ArgoCD. There is no install/reuse mode:
# Helm decides whether it is an install or an upgrade.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARN:  %s\n' "$*" >&2; }
info() { printf '==> %s\n' "$*"; }

usage() {
  cat <<'EOF'
Usage: argocd.sh [--config FILE] [CONFIG_FILE]

The config file is a shell file with ARGOCD_* variables. A positional
CONFIG_FILE is accepted as well.

Required variables:
  ARGOCD_REPO_URL          Git repository URL (ssh:// or https://).
  ARGOCD_ROOT_APP_FILE     Path to the root Application YAML.

Common optional variables:
  ARGOCD_VALUES_FILE       Helm values YAML (default: provision/bootstrap/example-argocd-values.yaml).
  ARGOCD_HELM_RELEASE      Helm release name (default: argocd).
  ARGOCD_NAMESPACE         Namespace (default: argocd).
  ARGOCD_CHART_VERSION     argo-cd Helm chart (default: 10.11.6).
  ARGOCD_REPO_KEY          SSH private key path (for ssh:// repos).
  ARGOCD_REPO_USERNAME     HTTPS username.
  ARGOCD_REPO_PASSWORD     HTTPS password/token.
  ARGOCD_REPO_SECRET_NAME  ArgoCD repository Secret name.
  ARGOCD_ROOT_APP_NAME     Root Application name (default: root).
  ARGOCD_WAIT_TIMEOUT      Rollout timeout (default: 600s).
  ARGOCD_SYNC_TIMEOUT      Seconds to wait for the root app sync (default: 300).

Edit ARGOCD_VALUES_FILE to change ArgoCD itself (service type, --insecure,
--rootpath, ...). The script itself has no install/update modes.
EOF
}

CONFIG_FILE=""
TEMP_FILES=()
cleanup() {
  if ((${#TEMP_FILES[@]})); then
    rm -f -- "${TEMP_FILES[@]}"
  fi
}
trap cleanup EXIT

mktemp_file() {
  local file
  file="$(mktemp)"
  TEMP_FILES+=("$file")
  printf '%s' "$file"
}

while (($#)); do
  case "$1" in
    --config)
      [[ $# -ge 2 ]] || die "--config requires a file"
      CONFIG_FILE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      die "Unknown option: $1 (try --help)"
      ;;
    *)
      [[ -z "$CONFIG_FILE" ]] || die "Multiple config files: $CONFIG_FILE and $1"
      CONFIG_FILE="$1"
      shift
      ;;
  esac
done

if [[ -n "$CONFIG_FILE" ]]; then
  [[ -f "$CONFIG_FILE" ]] || die "Config file not found: $CONFIG_FILE"
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

: "${ARGOCD_HELM_RELEASE:=argocd}"
: "${ARGOCD_NAMESPACE:=argocd}"
: "${ARGOCD_CHART_VERSION:=10.11.6}"
: "${ARGOCD_VALUES_FILE:=provision/bootstrap/example-argocd-values.yaml}"
: "${ARGOCD_REPO_SECRET_NAME:=repo-k8s-apps}"
: "${ARGOCD_ROOT_APP_NAME:=root}"
: "${ARGOCD_WAIT_TIMEOUT:=600s}"
: "${ARGOCD_SYNC_TIMEOUT:=300}"

: "${ARGOCD_REPO_URL:?ARGOCD_REPO_URL is required (set it in the config file)}"
: "${ARGOCD_ROOT_APP_FILE:?ARGOCD_ROOT_APP_FILE is required (set it in the config file)}"

resolve_path() {
  local value="$1"
  if [[ "$value" == /* ]]; then
    printf '%s' "$value"
  else
    printf '%s' "$REPO_ROOT/$value"
  fi
}

ARGOCD_VALUES_FILE="$(resolve_path "$ARGOCD_VALUES_FILE")"
ARGOCD_ROOT_APP_FILE="$(resolve_path "$ARGOCD_ROOT_APP_FILE")"
if [[ -n "${ARGOCD_REPO_KEY:-}" ]]; then
  ARGOCD_REPO_KEY="$(resolve_path "$ARGOCD_REPO_KEY")"
fi

[[ -f "$ARGOCD_VALUES_FILE" ]] || die "Values file not found: $ARGOCD_VALUES_FILE"
[[ -f "$ARGOCD_ROOT_APP_FILE" ]] || die "Root Application file not found: $ARGOCD_ROOT_APP_FILE"
if [[ -n "${ARGOCD_REPO_KEY:-}" ]]; then
  [[ -f "$ARGOCD_REPO_KEY" ]] || die "SSH key not found: $ARGOCD_REPO_KEY"
fi

command -v kubectl >/dev/null 2>&1 || die "kubectl is required"
command -v helm >/dev/null 2>&1 || die "helm is required"
kubectl version --client >/dev/null 2>&1 || die "kubectl is not working"
kubectl get ns >/dev/null 2>&1 || die "Cannot access the cluster with the current kubeconfig"

info "Kubernetes context: $(kubectl config current-context 2>/dev/null || echo unknown)"

if kubectl -n "$ARGOCD_NAMESPACE" get deploy argocd-server >/dev/null 2>&1; then
  if ! helm status "$ARGOCD_HELM_RELEASE" -n "$ARGOCD_NAMESPACE" >/dev/null 2>&1; then
    die "ArgoCD exists in namespace $ARGOCD_NAMESPACE but Helm release '$ARGOCD_HELM_RELEASE' was not found. Refusing to overwrite it. Use kubectl patch or adopt the release first."
  fi
  info "Existing Helm release '$ARGOCD_HELM_RELEASE' found; running helm upgrade"
else
  info "No ArgoCD server found; running helm install"
fi

# Parse ssh:// URLs for known_hosts. Explicit ARGOCD_REPO_HOST/PORT win.
if [[ "$ARGOCD_REPO_URL" == ssh://* ]]; then
  rest="${ARGOCD_REPO_URL#ssh://}"
  rest="${rest%%/*}"
  if [[ "$rest" == *"@"* ]]; then
    rest="${rest##*@}"
  fi
  if [[ "$rest" == *":"* ]]; then
    REPO_HOST="${rest%%:*}"
    REPO_PORT="${rest##*:}"
  else
    REPO_HOST="$rest"
    REPO_PORT=22
  fi
  : "${ARGOCD_REPO_HOST:=$REPO_HOST}"
  : "${ARGOCD_REPO_PORT:=$REPO_PORT}"
fi

KNOWN_HOSTS_FILE=""
if [[ "$ARGOCD_REPO_URL" == ssh://* ]]; then
  KNOWN_HOSTS_FILE="$(mktemp_file)"
  if command -v ssh-keyscan >/dev/null 2>&1; then
    if ssh-keyscan -p "$ARGOCD_REPO_PORT" "$ARGOCD_REPO_HOST" >"$KNOWN_HOSTS_FILE" 2>/dev/null && [[ -s "$KNOWN_HOSTS_FILE" ]]; then
      info "SSH host key captured for ${ARGOCD_REPO_HOST}:${ARGOCD_REPO_PORT}"
    else
      warn "ssh-keyscan failed for ${ARGOCD_REPO_HOST}:${ARGOCD_REPO_PORT}"
    fi
  else
    warn "ssh-keyscan is not installed; SSH host key verification may fail"
  fi
fi

info "Running helm upgrade --install ${ARGOCD_HELM_RELEASE} (chart ${ARGOCD_CHART_VERSION})"
helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
helm_args=(
  upgrade --install "$ARGOCD_HELM_RELEASE" argo/argo-cd
  --namespace "$ARGOCD_NAMESPACE"
  --create-namespace
  --version "$ARGOCD_CHART_VERSION"
  -f "$ARGOCD_VALUES_FILE"
)
if [[ -n "$KNOWN_HOSTS_FILE" && -s "$KNOWN_HOSTS_FILE" ]]; then
  helm_args+=(--set-file "configs.ssh.knownHosts=$KNOWN_HOSTS_FILE")
fi
helm "${helm_args[@]}"

info "Waiting for ArgoCD workloads"
kubectl -n "$ARGOCD_NAMESPACE" rollout status "deploy/argocd-server" --timeout="$ARGOCD_WAIT_TIMEOUT"
kubectl -n "$ARGOCD_NAMESPACE" rollout status "deploy/argocd-repo-server" --timeout="$ARGOCD_WAIT_TIMEOUT"
if kubectl -n "$ARGOCD_NAMESPACE" get statefulset argocd-application-controller >/dev/null 2>&1; then
  kubectl -n "$ARGOCD_NAMESPACE" rollout status "statefulset/argocd-application-controller" --timeout="$ARGOCD_WAIT_TIMEOUT"
else
  kubectl -n "$ARGOCD_NAMESPACE" rollout status "deploy/argocd-application-controller" --timeout="$ARGOCD_WAIT_TIMEOUT"
fi

info "Registering repository ${ARGOCD_REPO_URL}"
repo_secret_args=(
  create secret generic "$ARGOCD_REPO_SECRET_NAME"
  --namespace "$ARGOCD_NAMESPACE"
  --from-literal=type=git
  --from-literal=url="$ARGOCD_REPO_URL"
  --dry-run=client -o yaml
)

if [[ "$ARGOCD_REPO_URL" == ssh://* ]]; then
  [[ -n "${ARGOCD_REPO_KEY:-}" ]] || die "ARGOCD_REPO_KEY is required for ssh:// repositories"
  repo_secret_args+=(--from-file=sshPrivateKey="$ARGOCD_REPO_KEY")
else
  if [[ -n "${ARGOCD_REPO_USERNAME:-}" || -n "${ARGOCD_REPO_PASSWORD:-}" ]]; then
    [[ -n "${ARGOCD_REPO_USERNAME:-}" && -n "${ARGOCD_REPO_PASSWORD:-}" ]] || \
      die "ARGOCD_REPO_USERNAME and ARGOCD_REPO_PASSWORD must be set together"
    repo_secret_args+=(--from-literal=username="$ARGOCD_REPO_USERNAME")
    repo_secret_args+=(--from-literal=password="$ARGOCD_REPO_PASSWORD")
  fi
fi

kubectl "${repo_secret_args[@]}" | kubectl apply -f - >/dev/null
kubectl label secret "$ARGOCD_REPO_SECRET_NAME" -n "$ARGOCD_NAMESPACE" \
  argocd.argoproj.io/secret-type=repository --overwrite >/dev/null

kubectl -n "$ARGOCD_NAMESPACE" rollout restart "deploy/argocd-repo-server" >/dev/null
kubectl -n "$ARGOCD_NAMESPACE" rollout status "deploy/argocd-repo-server" --timeout="$ARGOCD_WAIT_TIMEOUT"

if ! grep -Fq "$ARGOCD_REPO_URL" "$ARGOCD_ROOT_APP_FILE"; then
  warn "The root Application file does not contain the configured repo URL:"
  warn "  $ARGOCD_REPO_URL"
  warn "Check $ARGOCD_ROOT_APP_FILE before syncing."
fi

info "Applying root Application ${ARGOCD_ROOT_APP_NAME}"
kubectl apply -f "$ARGOCD_ROOT_APP_FILE"

sync_status=""
health_status=""
deadline=$((SECONDS + ARGOCD_SYNC_TIMEOUT))
while ((SECONDS < deadline)); do
  sync_status="$(kubectl -n "$ARGOCD_NAMESPACE" get application "$ARGOCD_ROOT_APP_NAME" \
    -o jsonpath='{.status.sync.status}' 2>/dev/null || true)"
  health_status="$(kubectl -n "$ARGOCD_NAMESPACE" get application "$ARGOCD_ROOT_APP_NAME" \
    -o jsonpath='{.status.health.status}' 2>/dev/null || true)"
  [[ "$sync_status" == "Synced" ]] && break
  sleep 10
done

info "ArgoCD service:"
kubectl -n "$ARGOCD_NAMESPACE" get service argocd-server

cat <<EOF

ArgoCD admin password:
  kubectl -n $ARGOCD_NAMESPACE get secret argocd-initial-admin-secret \\
    -o jsonpath='{.data.password}' | base64 -d

UI (port-forward):
  kubectl -n $ARGOCD_NAMESPACE port-forward svc/argocd-server 8080:443
  open https://localhost:8080

Root Application: $ARGOCD_ROOT_APP_NAME
  sync:   ${sync_status:-unknown}
  health: ${health_status:-unknown}

Update: edit $ARGOCD_VALUES_FILE and rerun this command.
EOF
