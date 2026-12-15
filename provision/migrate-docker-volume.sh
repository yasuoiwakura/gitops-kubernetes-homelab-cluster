#!/usr/bin/env bash
# Migrate a Docker bind-mount/volume directory into a Kubernetes PVC on the
# same node. Intended for single-node setups (Docker and k3s on the same host).
#
# The script:
#   1. optionally pauses Argo CD auto-sync for an Application (and its root app),
#   2. stops the source Docker container,
#   3. backs up the source directory as a tar.gz on the host,
#   4. scales the target Deployment to 0,
#   5. starts a short-lived helper pod with the host source (read-only) and the
#      target PVC mounted,
#   6. copies the data, verifies SHA-256 checksums and removes the helper pod,
#   7. scales the target Deployment back and restores Argo CD sync.
#
# It does NOT handle database dumps (MariaDB/PostgreSQL) or remote nodes.
# Use logical backups for databases. For multi-node clusters pin the helper pod
# with --node to the node that holds the Docker data.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  migrate-docker-volume.sh --discover --namespace NS --compose FILE
  migrate-docker-volume.sh --name NAME --namespace NS --pvc PVC --source HOST_PATH [options]

Discovery mode:
  -d, --discover         Show all Docker (compose) and Kubernetes (PVC/hostPath)
                         mounts in the namespace with file count and size,
                         and suggest matching pairs by container mount path.
  -c, --compose FILE     Path to the Docker Compose file. If omitted, the
                         script tries /docker/<namespace>/compose.yml (and
                         docker-compose.yml, compose.yaml).

Required for migration:
  --name NAME            Short app name (helper pod / backup name)
  -n, --namespace NS     Kubernetes namespace
  -p, --pvc PVC          Target PersistentVolumeClaim (same namespace)
  -s, --source PATH      Host directory with the Docker data
                         (e.g. /docker/mittag/untracked/data)

Options:
  --container NAME       Docker container to stop before copying
  --deployment NAME      Deployment to scale to 0 during the copy
  --pod-selector SEL     Label selector of the target pods
                         (default: app.kubernetes.io/name=NAME)
  --node NAME            Pin helper pod to this node (kubernetes.io/hostname)
  --image IMAGE          Helper image (default: alpine:3.20)
  --backup-dir DIR       Host backup directory (default: /root/migration-backups)
  --argocd-app NAME      Pause Argo CD auto-sync for this Application
  --argocd-root NAME     Also pause this root Application (app-of-apps)
  --replace              Clear the target PVC before copying (destructive)
  --keep-helper          Keep the helper pod for inspection
  --skip-backup          Do not create a tar.gz backup of the source
  --yes                  Do not ask interactively
  -h, --help             Show this help

Preconditions:
  - Run on the node that has the Docker data (same node as the k3s node).
  - The database/app using the source directory must not be writing; the
    script stops --container if given. Otherwise quiesce it yourself.
  - Argo CD auto-sync must be paused; use --argocd-app (and --argocd-root).
  - hostPath source is read-only in the helper pod.

Examples:
  # Show Docker and Kubernetes mounts + suggested matches:
  ./migrate-docker-volume.sh --discover -n mittag
  # or explicitly:
  ./migrate-docker-volume.sh --discover -n mittag -c /docker/mittag/compose.yml

  # Mittag (SQLite):
  ./migrate-docker-volume.sh \
    --name mittag --namespace mittag --pvc mittag-data \
    --source /docker/mittag/untracked/data \
    --container mittag-mittagstisch-1 \
    --deployment mittag \
    --argocd-app mittag --argocd-root root-vps25 \
    --replace
EOF
}

log() { printf '==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage_error() {
  printf 'ERROR: %s\n\n' "$*" >&2
  usage >&2
  exit 1
}

if [ "$#" -eq 0 ]; then
  usage >&2
  exit 1
fi

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

yaml_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

norm_path() {
  local p="$1"
  p="${p%/}"
  [ -n "$p" ] || p="/"
  printf '%s' "$p"
}

NAME=""
NAMESPACE=""
PVC=""
SOURCE=""
CONTAINER=""
DEPLOYMENT=""
POD_SELECTOR=""
NODE=""
IMAGE="alpine:3.20"
BACKUP_DIR="/root/migration-backups"
ARGOCD_APP=""
ARGOCD_ROOT=""
ARGOCD_NS="argocd"
DISCOVER=false
COMPOSE=""
DISCOVER_TMPDIR=""
REPLACE=false
KEEP_HELPER=false
SKIP_BACKUP=false
ASSUME_YES=false

while [ "$#" -gt 0 ]; do
  case "$1" in
    -d|--discover) DISCOVER=true; shift ;;
    -c|--compose) COMPOSE="${2:?}"; shift 2 ;;
    --name) NAME="${2:?}"; shift 2 ;;
    -n|--namespace) NAMESPACE="${2:?}"; shift 2 ;;
    -p|--pvc) PVC="${2:?}"; shift 2 ;;
    -s|--source) SOURCE="${2:?}"; shift 2 ;;
    --container) CONTAINER="${2:?}"; shift 2 ;;
    --deployment) DEPLOYMENT="${2:?}"; shift 2 ;;
    --pod-selector) POD_SELECTOR="${2:?}"; shift 2 ;;
    --node) NODE="${2:?}"; shift 2 ;;
    --image) IMAGE="${2:?}"; shift 2 ;;
    --backup-dir) BACKUP_DIR="${2:?}"; shift 2 ;;
    --argocd-app) ARGOCD_APP="${2:?}"; shift 2 ;;
    --argocd-root) ARGOCD_ROOT="${2:?}"; shift 2 ;;
    --replace) REPLACE=true; shift ;;
    --keep-helper) KEEP_HELPER=true; shift ;;
    --skip-backup) SKIP_BACKUP=true; shift ;;
    --yes) ASSUME_YES=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage_error "unknown option: $1" ;;
  esac
done

discover() {
  DISCOVER_TMPDIR="$(mktemp -d)"
  local tmpdir="$DISCOVER_TMPDIR"
  trap 'rm -rf "$DISCOVER_TMPDIR"' EXIT

  docker compose version >/dev/null 2>&1 \
    || die "docker compose v2 is required for --discover"
  if ! docker compose -f "$COMPOSE" config --format json \
      >"$tmpdir/compose.json" 2>"$tmpdir/compose.err"; then
    cat "$tmpdir/compose.err" >&2
    die "docker compose config failed for $COMPOSE"
  fi
  local project
  project="$(jq -r '.name // empty' "$tmpdir/compose.json")"
  [ -n "$project" ] || project="$(basename "$(dirname "$COMPOSE")")"

  jq -r '
    .services // {} | to_entries[] as $svc |
    ($svc.value.volumes // [])[] |
    select((.type // "volume") != "tmpfs") |
    [$svc.key, (.type // "volume"), (.source // ""), (.target // "")] | @tsv
  ' "$tmpdir/compose.json" > "$tmpdir/docker-raw.tsv"

  : > "$tmpdir/docker-rows.tsv"
  printf '\n=== Docker mounts (%s) ===\n' "$COMPOSE"
  printf '%-16s %-8s %-44s %-16s %8s %8s\n' \
    "SERVICE" "TYPE" "HOST_SOURCE" "MOUNT" "FILES" "SIZE"

  local service type source target host vol declared files size
  while IFS=$'\t' read -r service type source target; do
    [ -n "$target" ] || continue
    host="$source"
    if [ "$type" = "bind" ]; then
      case "$host" in
        /*) ;;
        *) host="$(cd "$(dirname "$COMPOSE")" && pwd)/${host#./}" ;;
      esac
      host="$(realpath -m "$host" 2>/dev/null || printf '%s' "$host")"
    elif [ "$type" = "volume" ]; then
      vol="$source"
      declared="$(jq -r --arg v "$vol" '.volumes[$v].name // empty' "$tmpdir/compose.json")"
      [ -n "$declared" ] && vol="$declared"
      if ! docker volume inspect "$vol" >/dev/null 2>&1; then
        if docker volume inspect "${project}_${vol}" >/dev/null 2>&1; then
          vol="${project}_${vol}"
        fi
      fi
      host="$(docker volume inspect -f '{{.Mountpoint}}' "$vol" 2>/dev/null || true)"
      [ -n "$host" ] || host="(volume missing: $vol)"
    else
      host="(type $type)"
    fi
    if [ -d "$host" ]; then
      files="$(find "$host" -type f 2>/dev/null | wc -l | tr -d ' ')"
      size="$(du -sh "$host" 2>/dev/null | awk '{print $1}')"
    else
      files="-"
      size="-"
    fi
    printf '%-16s %-8s %-44s %-16s %8s %8s\n' \
      "$service" "$type" "$host" "$target" "$files" "$size"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$service" "$type" "$source" "$target" "$host" "$files" "$size" \
      >> "$tmpdir/docker-rows.tsv"
  done < "$tmpdir/docker-raw.tsv"

  kubectl -n "$NAMESPACE" get pvc -o json > "$tmpdir/pvc.json" 2>/dev/null \
    || die "cannot list PVCs in namespace $NAMESPACE"
  kubectl -n "$NAMESPACE" get deploy -o json > "$tmpdir/deploy.json" 2>/dev/null \
    || printf '{"items":[]}' > "$tmpdir/deploy.json"
  kubectl -n "$NAMESPACE" get sts -o json > "$tmpdir/sts.json" 2>/dev/null \
    || printf '{"items":[]}' > "$tmpdir/sts.json"
  kubectl -n "$NAMESPACE" get ds -o json > "$tmpdir/ds.json" 2>/dev/null \
    || printf '{"items":[]}' > "$tmpdir/ds.json"
  jq -s '{items: [.[].items[]?]}' \
    "$tmpdir/deploy.json" "$tmpdir/sts.json" "$tmpdir/ds.json" \
    > "$tmpdir/workloads.json"

  jq -r '
    .items[] as $w |
    ($w.spec.template.spec.volumes // [])[] as $v |
    select($v.persistentVolumeClaim.claimName != null) |
    ($v.persistentVolumeClaim.claimName) as $pvc |
    ($w.spec.template.spec.containers // [])[] as $c |
    ($c.volumeMounts // [])[] as $vm |
    select($vm.name == $v.name) |
    [$pvc, ($w.kind // "Workload"), $w.metadata.name, $vm.mountPath,
     ($vm.subPath // "-")] | @tsv
  ' "$tmpdir/workloads.json" > "$tmpdir/k8s-mounts.tsv"

  jq -r '
    .items[] |
    [ .metadata.name,
      (.status.phase // "-"),
      (.spec.storageClassName // "-"),
      (.status.capacity.storage // .spec.resources.requests.storage // "-"),
      (.spec.volumeName // "-")
    ] | @tsv
  ' "$tmpdir/pvc.json" > "$tmpdir/pvcs.tsv"

  : > "$tmpdir/k8s-rows.tsv"
  printf '\n=== Kubernetes PVC mounts (namespace %s) ===\n' "$NAMESPACE"
  printf '%-20s %-14s %-22s %-10s %8s %8s %-8s %s\n' \
    "PVC" "MOUNT" "WORKLOAD" "CAPACITY" "FILES" "SIZE" "PHASE" "HOST_PATH"

  local pvc phase _sc cap pvol pv_json host_path mounts kpvc kind workload mount subpath
  while IFS=$'\t' read -r pvc phase _sc cap pvol; do
    [ -n "$pvc" ] || continue
    host_path=""
    if [ -n "$pvol" ] && [ "$pvol" != "-" ]; then
      pv_json="$(kubectl get pv "$pvol" -o json 2>/dev/null || true)"
      host_path="$(printf '%s' "$pv_json" \
        | jq -r '.spec.hostPath.path // .spec.local.path // empty' 2>/dev/null || true)"
    fi
    if [ -n "$host_path" ] && [ -d "$host_path" ]; then
      files="$(find "$host_path" -type f 2>/dev/null | wc -l | tr -d ' ')"
      size="$(du -sh "$host_path" 2>/dev/null | awk '{print $1}')"
    else
      files="-"
      size="-"
      [ -n "$host_path" ] || host_path="(no hostPath)"
    fi
    mounts="$(awk -F '\t' -v p="$pvc" '$1==p' "$tmpdir/k8s-mounts.tsv" || true)"
    if [ -z "$mounts" ]; then
      printf '%-20s %-14s %-22s %-10s %8s %8s %-8s %s\n' \
        "$pvc" "(not mounted)" "-" "$cap" "$files" "$size" "$phase" "$host_path"
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$pvc" "-" "-" "-" "$host_path" "$files" "$size" "$cap" \
        >> "$tmpdir/k8s-rows.tsv"
    else
      while IFS=$'\t' read -r kpvc kind workload mount subpath; do
        if [ "$subpath" = "-" ]; then
          disp_mount="$mount"
        else
          disp_mount="$mount(sub:$subpath)"
        fi
        printf '%-20s %-14s %-22s %-10s %8s %8s %-8s %s\n' \
          "$pvc" "$disp_mount" "$kind/$workload" "$cap" "$files" "$size" \
          "$phase" "$host_path"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$pvc" "$kind" "$workload" "$mount" "$host_path" "$files" "$size" "$cap" \
          >> "$tmpdir/k8s-rows.tsv"
      done <<< "$mounts"
    fi
  done < "$tmpdir/pvcs.tsv"

  jq -r '
    .items[] as $w |
    ($w.spec.template.spec.volumes // [])[] as $v |
    select($v.hostPath.path != null) |
    ($w.spec.template.spec.containers // [])[] as $c |
    ($c.volumeMounts // [])[] as $vm |
    select($vm.name == $v.name) |
    [$v.hostPath.path, ($w.kind // "Workload"), $w.metadata.name,
     $vm.mountPath] | @tsv
  ' "$tmpdir/workloads.json" > "$tmpdir/hostpath-mounts.tsv"

  if [ -s "$tmpdir/hostpath-mounts.tsv" ]; then
    printf '\n=== Kubernetes hostPath mounts (namespace %s) ===\n' "$NAMESPACE"
    printf '%-44s %-24s %-16s %8s %8s\n' \
      "HOST_PATH" "WORKLOAD" "MOUNT" "FILES" "SIZE"
    local hpath
    while IFS=$'\t' read -r hpath kind workload mount; do
      if [ -d "$hpath" ]; then
        files="$(find "$hpath" -type f 2>/dev/null | wc -l | tr -d ' ')"
        size="$(du -sh "$hpath" 2>/dev/null | awk '{print $1}')"
      else
        files="-"
        size="-"
      fi
      printf '%-44s %-24s %-16s %8s %8s\n' \
        "$hpath" "$kind/$workload" "$mount" "$files" "$size"
    done < "$tmpdir/hostpath-mounts.tsv"
  fi

  printf '\n=== Suggested matches (same container mount path) ===\n'
  local found=0 d_norm k_norm cid cname app_hint deploy_hint container_hint
  while IFS=$'\t' read -r service type source target host files size; do
    d_norm="$(norm_path "$target")"
    while IFS=$'\t' read -r kpvc kind workload mount khost kfiles ksize kcap; do
      [ "$mount" != "-" ] || continue
      k_norm="$(norm_path "$mount")"
      if [ "$d_norm" = "$k_norm" ]; then
        found=1
        printf '\nMatch on %s\n' "$d_norm"
        printf '  Docker: service=%s source=%s host=%s (%s files, %s)\n' \
          "$service" "$source" "$host" "$files" "$size"
        printf '  K8s:    pvc=%s workload=%s/%s host=%s (%s files, %s, cap %s)\n' \
          "$kpvc" "$kind" "$workload" "$khost" "$kfiles" "$ksize" "$kcap"
        cid="$(docker compose -f "$COMPOSE" ps -aq "$service" 2>/dev/null | head -n1 || true)"
        cname=""
        if [ -n "$cid" ]; then
          cname="$(docker inspect -f '{{.Name}}' "$cid" 2>/dev/null | sed 's#^/##')"
        fi
        if [ -n "$cname" ]; then
          container_hint="--container $cname"
        else
          container_hint='--container "<container>"'
        fi
        deploy_hint=""
        if [ "$kind" = "Deployment" ]; then
          deploy_hint=" --deployment $workload"
        fi
        if kubectl -n "$ARGOCD_NS" get application "$NAMESPACE" >/dev/null 2>&1; then
          app_hint="--argocd-app $NAMESPACE"
        else
          app_hint='--argocd-app "<application>"'
        fi
        printf '  Migrate:\n'
        printf '    bash provision/migrate-docker-volume.sh --name %s --namespace %s --pvc %s --source "%s" %s%s %s --argocd-root "<root-app>" --replace\n' \
          "$NAMESPACE" "$NAMESPACE" "$kpvc" "$host" "$container_hint" \
          "$deploy_hint" "$app_hint"
      fi
    done < "$tmpdir/k8s-rows.tsv"
  done < "$tmpdir/docker-rows.tsv"
  if [ "$found" -eq 0 ]; then
    printf '  (no exact mount-path match)\n'
  fi
  printf '\nNOTE: Sizes are computed on this host (node). For multi-node clusters\n'
  printf '      verify the PV/PVC is actually local to this node.\n'
}

need_cmd kubectl
if [ "$DISCOVER" = true ]; then
  [ -n "$NAMESPACE" ] || usage_error "--namespace/-n is required with --discover"
  if [ -z "$COMPOSE" ]; then
    for candidate in \
      "/docker/$NAMESPACE/compose.yml" \
      "/docker/$NAMESPACE/docker-compose.yml" \
      "/docker/$NAMESPACE/compose.yaml" \
      "/docker/$NAMESPACE/docker-compose.yaml"; do
      if [ -f "$candidate" ]; then
        COMPOSE="$candidate"
        break
      fi
    done
  fi
  if [ -z "$COMPOSE" ]; then
    usage_error "compose file not found for namespace '$NAMESPACE'; pass --compose/-c FILE"
  fi
  [ -f "$COMPOSE" ] || usage_error "compose file not found: $COMPOSE"
  need_cmd docker
  need_cmd jq
  log "Using compose file: $COMPOSE"
  discover
  exit 0
fi

missing=()
[ -n "$NAME" ] || missing+=("--name")
[ -n "$NAMESPACE" ] || missing+=("-n/--namespace")
[ -n "$PVC" ] || missing+=("-p/--pvc")
[ -n "$SOURCE" ] || missing+=("-s/--source")
if [ "${#missing[@]}" -gt 0 ]; then
  usage_error "missing required migration option(s): ${missing[*]}"
fi

[ -d "$SOURCE" ] || die "source directory not found: $SOURCE"

if [ -n "$CONTAINER" ]; then
  need_cmd docker
fi
if [ -n "$ARGOCD_APP" ]; then
  need_cmd jq
fi

[ -n "$POD_SELECTOR" ] || POD_SELECTOR="app.kubernetes.io/name=$NAME"

kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 \
  || die "namespace not found: $NAMESPACE"
kubectl -n "$NAMESPACE" get pvc "$PVC" >/dev/null 2>&1 \
  || die "PVC not found: $NAMESPACE/$PVC"

if [ -n "$DEPLOYMENT" ]; then
  kubectl -n "$NAMESPACE" get deployment "$DEPLOYMENT" >/dev/null 2>&1 \
    || die "deployment not found: $NAMESPACE/$DEPLOYMENT"
fi

if [ -n "$NODE" ]; then
  kubectl get node "$NODE" >/dev/null 2>&1 \
    || die "node not found: $NODE"
fi

NODE_COUNT="$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [ "${NODE_COUNT:-0}" -gt 1 ] && [ -z "$NODE" ]; then
  die "multi-node cluster: pass --node <node-with-docker-data>"
fi

TS="$(date +%Y%m%d%H%M%S)"
SAFE_NAME="$(printf '%s' "$NAME" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed 's/^-//; s/-$//')"
[ -n "$SAFE_NAME" ] || die "name has no usable characters: $NAME"
POD="migrate-${SAFE_NAME:0:37}-${TS}"

POD_CREATED=false
DEPLOYMENT_SCALED=false
ARGOCD_PAUSED=false
SUCCESS=false
ORIG_REPLICAS=""
APP_SYNC_SAVED=""
ROOT_SYNC_SAVED=""
POD_MANIFEST="$(mktemp)"
trap 'rm -f "$POD_MANIFEST"' EXIT

cleanup() {
  local rc=$?
  if [ "$POD_CREATED" = true ] && [ "$KEEP_HELPER" != true ]; then
    kubectl -n "$NAMESPACE" delete pod "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
  if [ "$rc" -ne 0 ] && [ "$SUCCESS" != true ]; then
    printf '\n' >&2
    warn "migration failed; helper pod cleanup attempted"
    if [ "$DEPLOYMENT_SCALED" = true ]; then
      warn "deployment $NAMESPACE/$DEPLOYMENT remains scaled to 0 (original replicas: ${ORIG_REPLICAS:-unknown})"
    fi
    if [ "$ARGOCD_PAUSED" = true ]; then
      warn "Argo CD auto-sync remains paused for $ARGOCD_APP${ARGOCD_ROOT:+ and $ARGOCD_ROOT}"
    fi
    if [ -n "$CONTAINER" ]; then
      warn "Docker container $CONTAINER was stopped and remains stopped"
    fi
    if [ "$KEEP_HELPER" = true ] && [ "$POD_CREATED" = true ]; then
      warn "helper pod kept: $NAMESPACE/$POD"
    fi
  fi
}
trap 'cleanup; rm -f "$POD_MANIFEST"' EXIT

restore_sync_policy() {
  local app="$1" saved="$2"
  if [ -z "$app" ]; then
    return 0
  fi
  if [ "$saved" = "null" ]; then
    kubectl -n "$ARGOCD_NS" patch application "$app" --type=merge \
      -p '{"spec":{"syncPolicy":null}}' >/dev/null
  else
    kubectl -n "$ARGOCD_NS" patch application "$app" --type=merge \
      -p "{\"spec\":{\"syncPolicy\":$saved}}" >/dev/null
  fi
}

pause_argocd() {
  if [ -z "$ARGOCD_APP" ]; then
    return 0
  fi
  kubectl -n "$ARGOCD_NS" get application "$ARGOCD_APP" >/dev/null 2>&1 \
    || die "Argo CD Application not found: $ARGOCD_NS/$ARGOCD_APP"
  if [ -n "$ARGOCD_ROOT" ]; then
    kubectl -n "$ARGOCD_NS" get application "$ARGOCD_ROOT" >/dev/null 2>&1 \
      || die "Argo CD root Application not found: $ARGOCD_NS/$ARGOCD_ROOT"
    ROOT_SYNC_SAVED="$(kubectl -n "$ARGOCD_NS" get application "$ARGOCD_ROOT" -o json | jq -c '.spec.syncPolicy // null')"
  fi
  APP_SYNC_SAVED="$(kubectl -n "$ARGOCD_NS" get application "$ARGOCD_APP" -o json | jq -c '.spec.syncPolicy // null')"

  if ! printf '%s' "$APP_SYNC_SAVED" | jq -e '.automated != null' >/dev/null 2>&1; then
    die "Argo CD Application $ARGOCD_APP has no automated sync policy (already paused?). Restore it first (e.g. kubectl apply -f argocd/vps25/mittag.yaml) or omit --argocd-app."
  fi
  if [ -n "$ARGOCD_ROOT" ] \
      && ! printf '%s' "$ROOT_SYNC_SAVED" | jq -e '.automated != null' >/dev/null 2>&1; then
    die "Argo CD root Application $ARGOCD_ROOT has no automated sync policy (already paused?). Restore it first (e.g. kubectl apply -f argocd/root.vps25.yaml) or omit --argocd-root."
  fi

  if [ -n "$ARGOCD_ROOT" ]; then
    kubectl -n "$ARGOCD_NS" patch application "$ARGOCD_ROOT" --type=merge \
      -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
  fi
  kubectl -n "$ARGOCD_NS" patch application "$ARGOCD_APP" --type=merge \
    -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
  ARGOCD_PAUSED=true
  log "Argo CD auto-sync paused ($ARGOCD_APP${ARGOCD_ROOT:+, $ARGOCD_ROOT})"
}

restore_argocd() {
  if [ "$ARGOCD_PAUSED" != true ]; then
    return 0
  fi
  restore_sync_policy "$ARGOCD_APP" "$APP_SYNC_SAVED"
  if [ -n "$ARGOCD_ROOT" ]; then
    restore_sync_policy "$ARGOCD_ROOT" "$ROOT_SYNC_SAVED"
  fi
  ARGOCD_PAUSED=false
  log "Argo CD sync policy restored"
}

if [ "$ASSUME_YES" != true ]; then
  cat <<EOF
About to migrate:
  source:      $SOURCE
  namespace:   $NAMESPACE
  PVC:         $PVC
  deployment:  ${DEPLOYMENT:-<none>}
  container:   ${CONTAINER:-<none, quiesce manually>}
  Argo CD app: ${ARGOCD_APP:-<none>}${ARGOCD_ROOT:+ (root: $ARGOCD_ROOT)}
  replace PVC: $REPLACE
EOF
  read -r -p "Continue? [y/N] " answer
  case "$answer" in
    y|Y|yes|YES) ;;
    *) die "aborted" ;;
  esac
fi

if [ -z "$ARGOCD_APP" ]; then
  warn "no --argocd-app given; ensure Argo CD auto-sync is disabled manually"
fi

pause_argocd

if [ -n "$CONTAINER" ]; then
  state="$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)"
  if [ "$state" = "true" ]; then
    log "Stopping Docker container $CONTAINER"
    docker stop "$CONTAINER" >/dev/null
  elif [ "$state" = "false" ]; then
    log "Docker container $CONTAINER is already stopped"
  else
    die "Docker container not found: $CONTAINER"
  fi
else
  warn "no --container given; make sure the source directory is not being written"
fi

if [ "$SKIP_BACKUP" != true ]; then
  mkdir -p "$BACKUP_DIR"
  BACKUP_FILE="$BACKUP_DIR/${SAFE_NAME}-${TS}.tar.gz"
  log "Backing up source to $BACKUP_FILE"
  tar -C "$SOURCE" -czf "$BACKUP_FILE" .
else
  warn "skipping source backup (--skip-backup)"
fi

if [ -n "$DEPLOYMENT" ]; then
  ORIG_REPLICAS="$(kubectl -n "$NAMESPACE" get deployment "$DEPLOYMENT" -o jsonpath='{.spec.replicas}')"
  log "Scaling deployment $NAMESPACE/$DEPLOYMENT to 0 (was $ORIG_REPLICAS)"
  kubectl -n "$NAMESPACE" scale deployment "$DEPLOYMENT" --replicas=0 >/dev/null
  DEPLOYMENT_SCALED=true

  target_pods="$(kubectl -n "$NAMESPACE" get pods -l "$POD_SELECTOR" -o name 2>/dev/null || true)"
  if [ -n "$target_pods" ]; then
    log "Waiting for target pods to terminate"
    kubectl -n "$NAMESPACE" wait --for=delete pod -l "$POD_SELECTOR" --timeout=180s >/dev/null 2>&1 || true
  fi

  sleep 3
  now="$(kubectl -n "$NAMESPACE" get deployment "$DEPLOYMENT" -o jsonpath='{.spec.replicas}')"
  if [ "$now" != "0" ]; then
    die "deployment was scaled back to replicas=$now; Argo CD auto-sync is still active"
  fi
fi

if [ -z "$DEPLOYMENT" ]; then
  running_pods="$(kubectl -n "$NAMESPACE" get pods -l "$POD_SELECTOR" \
    --field-selector=status.phase=Running -o name 2>/dev/null || true)"
  if [ -n "$running_pods" ]; then
    warn "target pods are still running; stop them before copying: $running_pods"
  fi
fi

TARGET_HOST_PATH=""
PVC_VOLUME="$(kubectl -n "$NAMESPACE" get pvc "$PVC" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
if [ -n "$PVC_VOLUME" ]; then
  TARGET_HOST_PATH="$(kubectl get pv "$PVC_VOLUME" -o jsonpath='{.spec.hostPath.path}' 2>/dev/null || true)"
  if [ -z "$TARGET_HOST_PATH" ]; then
    TARGET_HOST_PATH="$(kubectl get pv "$PVC_VOLUME" -o jsonpath='{.spec.local.path}' 2>/dev/null || true)"
  fi
fi

if [ -n "$TARGET_HOST_PATH" ] && [ -d "$TARGET_HOST_PATH" ]; then
  log "Target PVC is a local hostPath: $TARGET_HOST_PATH"
  log "Copying directly on host (no helper pod, no PodSecurity issue)"
  src_real="$(realpath -m "$SOURCE" 2>/dev/null || printf '%s' "$SOURCE")"
  tgt_real="$(realpath -m "$TARGET_HOST_PATH" 2>/dev/null || printf '%s' "$TARGET_HOST_PATH")"
  case "$tgt_real" in
    "$src_real"|"$src_real"/*) die "target hostPath is inside source; refusing" ;;
  esac
  case "$src_real" in
    "$tgt_real"|"$tgt_real"/*) die "source is inside target hostPath; refusing" ;;
  esac

  if [ -n "$(ls -A "$TARGET_HOST_PATH" 2>/dev/null || true)" ]; then
    if [ "$REPLACE" != true ]; then
      ls -la "$TARGET_HOST_PATH" >&2
      die "target hostPath not empty; pass --replace to clear it"
    fi
    log "Clearing target hostPath contents (--replace)"
    find "$TARGET_HOST_PATH" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  fi

  log "Copying data"
  cp -a "$SOURCE"/. "$TARGET_HOST_PATH"/
  sync

  log "Comparing SHA-256 checksums"
  SRC_SUM="$(cd "$SOURCE" && find . -type f -exec sha256sum {} \; | sort)"
  TGT_SUM="$(cd "$TARGET_HOST_PATH" && find . -type f -exec sha256sum {} \; | sort)"
  if [ "$SRC_SUM" != "$TGT_SUM" ]; then
    mkdir -p "$BACKUP_DIR"
    printf '%s\n' "$SRC_SUM" > "$BACKUP_DIR/${SAFE_NAME}-${TS}.source.sha256"
    printf '%s\n' "$TGT_SUM" > "$BACKUP_DIR/${SAFE_NAME}-${TS}.target.sha256"
    die "checksum mismatch; see $BACKUP_DIR/${SAFE_NAME}-${TS}.*.sha256"
  fi
  FILE_COUNT="$(printf '%s\n' "$SRC_SUM" | grep -c . || true)"
  log "Checksums OK ($FILE_COUNT files)"
  ls -la "$TARGET_HOST_PATH"
else
log "Creating helper pod $NAMESPACE/$POD (image $IMAGE)"
SOURCE_YAML="$(yaml_escape "$SOURCE")"
{
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $POD
  namespace: $NAMESPACE
  labels:
    app.kubernetes.io/name: data-migration
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 5
EOF
  if [ -n "$NODE" ]; then
    cat <<EOF
  nodeSelector:
    kubernetes.io/hostname: "$(yaml_escape "$NODE")"
EOF
  fi
  cat <<EOF
  containers:
    - name: copy
      image: "$(yaml_escape "$IMAGE")"
      command: ["sh", "-c", "sleep 3600"]
      securityContext:
        runAsUser: 0
        runAsGroup: 0
      volumeMounts:
        - name: source
          mountPath: /source
          readOnly: true
        - name: target
          mountPath: /target
  volumes:
    - name: source
      hostPath:
        path: "$SOURCE_YAML"
        type: Directory
    - name: target
      persistentVolumeClaim:
        claimName: "$(yaml_escape "$PVC")"
EOF
} > "$POD_MANIFEST"

kubectl apply -f "$POD_MANIFEST" >/dev/null
POD_CREATED=true
kubectl -n "$NAMESPACE" wait --for=condition=Ready "pod/$POD" --timeout=180s >/dev/null

target_contents="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c 'ls -A /target' || true)"
if [ -n "$target_contents" ]; then
  if [ "$REPLACE" != true ]; then
    echo "Target PVC is not empty:" >&2
    kubectl -n "$NAMESPACE" exec "$POD" -- ls -la /target >&2
    die "target PVC not empty; pass --replace to clear it (after checking the contents)"
  fi
  log "Clearing target PVC contents (--replace)"
  kubectl -n "$NAMESPACE" exec "$POD" -- sh -eu -c \
    'rm -rf /target/* /target/.[!.]* /target/..?* 2>/dev/null || true'
fi

log "Copying data into PVC"
kubectl -n "$NAMESPACE" exec "$POD" -- sh -eu -c '
  mkdir -p /target
  cp -a /source/. /target/
  sync
'

log "Comparing SHA-256 checksums"
SRC_SUM="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c 'cd /source && find . -type f -exec sha256sum {} \; | sort')"
TGT_SUM="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c 'cd /target && find . -type f -exec sha256sum {} \; | sort')"
if [ "$SRC_SUM" != "$TGT_SUM" ]; then
  mkdir -p "$BACKUP_DIR"
  printf '%s\n' "$SRC_SUM" > "$BACKUP_DIR/${SAFE_NAME}-${TS}.source.sha256"
  printf '%s\n' "$TGT_SUM" > "$BACKUP_DIR/${SAFE_NAME}-${TS}.target.sha256"
  die "checksum mismatch; see $BACKUP_DIR/${SAFE_NAME}-${TS}.*.sha256"
fi
FILE_COUNT="$(printf '%s\n' "$SRC_SUM" | grep -c . || true)"
log "Checksums OK ($FILE_COUNT files)"

kubectl -n "$NAMESPACE" exec "$POD" -- ls -la /target
fi

if [ "$POD_CREATED" = true ]; then
  if [ "$KEEP_HELPER" != true ]; then
    log "Deleting helper pod $NAMESPACE/$POD"
    kubectl -n "$NAMESPACE" delete pod "$POD" --wait=true >/dev/null
    POD_CREATED=false
  else
    warn "helper pod kept: $NAMESPACE/$POD"
  fi
fi

if [ -n "$DEPLOYMENT" ]; then
  if [ -n "$ORIG_REPLICAS" ] && [ "$ORIG_REPLICAS" != "0" ]; then
    log "Scaling deployment $NAMESPACE/$DEPLOYMENT back to $ORIG_REPLICAS"
    kubectl -n "$NAMESPACE" scale deployment "$DEPLOYMENT" --replicas="$ORIG_REPLICAS" >/dev/null
    kubectl -n "$NAMESPACE" rollout status deployment/"$DEPLOYMENT" --timeout=180s
    DEPLOYMENT_SCALED=false
  else
    log "Original deployment replicas was 0; leaving it scaled to 0"
  fi
fi

restore_argocd
SUCCESS=true

log "Migration finished"
if [ -n "$CONTAINER" ]; then
  log "Old Docker container $CONTAINER is stopped; remove/disable it after verifying the Kubernetes app"
fi
