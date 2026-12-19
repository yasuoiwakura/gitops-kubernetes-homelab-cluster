#!/usr/bin/env bash
#
# Manual k3s update by replacing the k3s binary.
#
# Unlike the k3s install script, this does NOT recreate the systemd unit or
# environment file, so the original install arguments are not needed. The
# existing config (/etc/rancher/k3s/config.yaml*, K3S_* env, unit) stays as is.
#
# It downloads the official release binary for the node's architecture,
# verifies its SHA-256 checksum, backs up the current binary with a timestamp,
# replaces it atomically, restarts k3s/k3s-agent and checks readiness. If the
# restart/readiness check fails, the backup is restored automatically.
#
# Based on: https://docs.k3s.io/upgrades/manual#upgrade-k3s-using-the-binary

set -euo pipefail

K3S_BIN="${K3S_BIN:-}"
BACKUP_DIR="${K3S_BACKUP_DIR:-/var/backups/k3s}"
WAIT_TIMEOUT="${K3S_WAIT_TIMEOUT:-180}"
CHANNEL_URL="https://update.k3s.io/v1-release/channels"
DOWNLOAD_BASE="https://github.com/k3s-io/k3s/releases/download"

REQUESTED_VERSION=""
REQUESTED_CHANNEL=""
DRY_RUN=false
SERVICE=""
ROLE=""
ARCH=""
ASSET_SUFFIX=""
TMP_BIN=""

die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARN:  %s\n' "$*" >&2; }
info() { printf '==> %s\n' "$*"; }

usage() {
  cat <<'EOF'
Usage: k3s-update.sh [--version VERSION | --channel CHANNEL] [--dry-run]

Updates k3s on this node by replacing the k3s binary. Existing systemd unit,
environment file and k3s config files are not touched.

Options:
  --version VERSION   Install this exact k3s release (e.g. v1.36.8+k3s1).
  --channel CHANNEL   Resolve the release from a channel (default: stable).
                      Examples: stable, latest, v1.36
  --dry-run           Show what would be done; do not download or change anything.
  -h, --help          Show this help.

Environment:
  K3S_BIN             Path to the k3s binary (default: k3s from PATH, usually
                      /usr/local/bin/k3s).
  K3S_BACKUP_DIR      Backup directory (default: /var/backups/k3s).
  K3S_WAIT_TIMEOUT    Seconds to wait for the service to become ready
                      (default: 180).

Notes:
  - Run as root on the target node (server or agent).
  - Upgrades may only move one Kubernetes minor version per run; skipping
    minors is refused. Run the script step by step instead.
  - The current binary is backed up as
    <backup-dir>/k3s-<old-version>-<YYYYMMDDTHHMMSSZ>.
  - A failed restart/readiness check rolls back automatically.
EOF
}

cleanup() {
  if [[ -n "${TMP_BIN:-}" && -e "$TMP_BIN" ]]; then
    rm -f -- "$TMP_BIN"
  fi
}
trap cleanup EXIT

while (($#)); do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      [[ -z "$REQUESTED_CHANNEL" ]] || die "Use either --version or --channel, not both"
      REQUESTED_VERSION="$2"
      shift 2
      ;;
    --channel)
      [[ $# -ge 2 ]] || die "--channel requires a value"
      [[ -z "$REQUESTED_VERSION" ]] || die "Use either --version or --channel, not both"
      REQUESTED_CHANNEL="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (try --help)"
      ;;
  esac
done

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

need_cmd curl
need_cmd awk
need_cmd sed
need_cmd sha256sum
need_cmd systemctl
need_cmd uname

[[ "$WAIT_TIMEOUT" =~ ^[0-9]+$ ]] || die "K3S_WAIT_TIMEOUT must be a number of seconds: $WAIT_TIMEOUT"

if [[ "$DRY_RUN" != true && "${EUID:-$(id -u)}" -ne 0 ]]; then
  die "Run as root (sudo bash $0 ...)"
fi

# Locate the k3s binary.
if [[ -z "$K3S_BIN" ]]; then
  K3S_BIN="$(command -v k3s 2>/dev/null || true)"
fi
if [[ -z "$K3S_BIN" && -x /usr/local/bin/k3s ]]; then
  K3S_BIN="/usr/local/bin/k3s"
fi
[[ -n "$K3S_BIN" && -x "$K3S_BIN" ]] || die "k3s binary not found (set K3S_BIN or use PATH)"
if [[ -L "$K3S_BIN" ]]; then
  K3S_BIN="$(readlink -f -- "$K3S_BIN")"
fi
BIN_DIR="$(dirname -- "$K3S_BIN")"

# Detect the systemd unit: server (k3s) or agent (k3s-agent).
if systemctl is-active --quiet k3s 2>/dev/null; then
  SERVICE="k3s"
elif systemctl is-active --quiet k3s-agent 2>/dev/null; then
  SERVICE="k3s-agent"
elif systemctl cat k3s.service >/dev/null 2>&1; then
  SERVICE="k3s"
elif systemctl cat k3s-agent.service >/dev/null 2>&1; then
  SERVICE="k3s-agent"
else
  die "No k3s.service or k3s-agent.service found"
fi
if [[ "$SERVICE" == "k3s-agent" ]]; then
  ROLE="agent"
else
  ROLE="server"
fi

# Architecture/asset mapping (same names as the official k3s release assets).
case "$(uname -m)" in
  x86_64|amd64)  ARCH="amd64"; ASSET_SUFFIX="" ;;
  aarch64|arm64) ARCH="arm64"; ASSET_SUFFIX="-arm64" ;;
  s390x)         ARCH="s390x"; ASSET_SUFFIX="-s390x" ;;
  arm*)          ARCH="arm";   ASSET_SUFFIX="-armhf" ;;
  *) die "Unsupported architecture: $(uname -m)" ;;
esac

CURRENT_VERSION="$("$K3S_BIN" --version | awk 'NR==1 {print $3}')"
[[ "$CURRENT_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] \
  || die "Could not parse installed k3s version: $CURRENT_VERSION"

# Resolve the target version.
if [[ -n "$REQUESTED_VERSION" ]]; then
  TARGET_VERSION="$REQUESTED_VERSION"
  [[ "$TARGET_VERSION" == v* ]] || TARGET_VERSION="v$TARGET_VERSION"
  [[ "$TARGET_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+-][A-Za-z0-9.+-]+)?$ ]] \
    || die "Invalid version: $TARGET_VERSION (expected e.g. v1.36.8+k3s1)"
else
  REQUESTED_CHANNEL="${REQUESTED_CHANNEL:-stable}"
  info "Resolving k3s channel '${REQUESTED_CHANNEL}'..."
  if ! TARGET_VERSION="$(curl -fsSL -o /dev/null -w '%{url_effective}' "${CHANNEL_URL}/${REQUESTED_CHANNEL}" | sed 's|.*/||')"; then
    die "Could not resolve channel '${REQUESTED_CHANNEL}' from ${CHANNEL_URL}"
  fi
  [[ "$TARGET_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+-][A-Za-z0-9.+-]+)?$ ]] \
    || die "Unexpected version for channel '${REQUESTED_CHANNEL}': $TARGET_VERSION"
fi

version_parts() {
  local value="$1"
  [[ "$value" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+) ]] || return 1
  printf '%s %s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
}

read -r cur_major cur_minor cur_patch < <(version_parts "$CURRENT_VERSION") \
  || die "Could not parse installed version: $CURRENT_VERSION"
read -r tgt_major tgt_minor tgt_patch < <(version_parts "$TARGET_VERSION") \
  || die "Could not parse target version: $TARGET_VERSION"

if (( tgt_major == cur_major && tgt_minor == cur_minor && tgt_patch == cur_patch )) \
   && [[ "$TARGET_VERSION" == "$CURRENT_VERSION" ]]; then
  info "k3s is already at $CURRENT_VERSION"
  exit 0
fi

if (( tgt_major < cur_major )) \
   || (( tgt_major == cur_major && tgt_minor < cur_minor )) \
   || (( tgt_major == cur_major && tgt_minor == cur_minor && tgt_patch < cur_patch )); then
  die "Target $TARGET_VERSION is older than installed $CURRENT_VERSION; downgrades are not supported here"
fi

if (( tgt_major != cur_major || tgt_minor > cur_minor + 1 )); then
  next_channel="v${cur_major}.$((cur_minor + 1))"
  die "Refusing to skip Kubernetes minor versions: $CURRENT_VERSION -> $TARGET_VERSION. Upgrade one minor at a time (e.g. --channel ${next_channel})."
fi

VERSION_URLSAFE="${TARGET_VERSION//+/%2B}"
BIN_URL="${DOWNLOAD_BASE}/${VERSION_URLSAFE}/k3s${ASSET_SUFFIX}"
HASH_URL="${DOWNLOAD_BASE}/${VERSION_URLSAFE}/sha256sum-${ARCH}.txt"

info "k3s binary: $K3S_BIN"
info "Service:    $SERVICE ($ROLE)"
info "Installed:  $CURRENT_VERSION"
info "Target:     $TARGET_VERSION ($ARCH)"

if [[ "$DRY_RUN" == true ]]; then
  info "[dry-run] Binary URL:   $BIN_URL"
  info "[dry-run] Checksum URL: $HASH_URL"
  info "[dry-run] Backup dir:   $BACKUP_DIR"
  exit 0
fi

OLD_HASH="$(sha256sum "$K3S_BIN" | awk '{print $1}')"

TMP_BIN="$(mktemp "${BIN_DIR}/.k3s.new.XXXXXX")"
info "Downloading $BIN_URL"
if ! curl -fsSL --retry 3 --retry-delay 2 -o "$TMP_BIN" "$BIN_URL"; then
  die "Download failed: $BIN_URL"
fi

info "Verifying SHA-256 checksum"
if ! HASH_CONTENT="$(curl -fsSL --retry 3 --retry-delay 2 "$HASH_URL")"; then
  die "Could not download checksum: $HASH_URL"
fi
EXPECTED_HASH="$(printf '%s\n' "$HASH_CONTENT" | awk -v name="k3s${ASSET_SUFFIX}" '$2 == name {print $1; exit}')"
[[ "$EXPECTED_HASH" =~ ^[0-9a-fA-F]{64}$ ]] \
  || die "Checksum for k3s${ASSET_SUFFIX} not found in $HASH_URL"
ACTUAL_HASH="$(sha256sum "$TMP_BIN" | awk '{print $1}')"
if [[ "${ACTUAL_HASH,,}" != "${EXPECTED_HASH,,}" ]]; then
  die "Checksum mismatch: expected $EXPECTED_HASH, got $ACTUAL_HASH"
fi

if [[ ! -d "$BACKUP_DIR" ]]; then
  mkdir -p -- "$BACKUP_DIR"
  chmod 0750 -- "$BACKUP_DIR"
fi
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_FILE="${BACKUP_DIR}/k3s-${CURRENT_VERSION}-${TIMESTAMP}"
if [[ -e "$BACKUP_FILE" ]]; then
  BACKUP_FILE="${BACKUP_FILE}-$$"
fi

info "Backing up current binary to $BACKUP_FILE"
cp -p -- "$K3S_BIN" "$BACKUP_FILE" || die "Backup failed; nothing changed"
if [[ "$(sha256sum "$BACKUP_FILE" | awk '{print $1}')" != "$OLD_HASH" ]]; then
  rm -f -- "$BACKUP_FILE"
  die "Backup checksum verification failed; nothing changed"
fi

rollback() {
  warn "Restoring $CURRENT_VERSION from $BACKUP_FILE"
  local rb
  rb="$(mktemp "${BIN_DIR}/.k3s.rollback.XXXXXX")" || {
    warn "Could not create rollback file; restore manually: cp -p '$BACKUP_FILE' '$K3S_BIN' && systemctl restart $SERVICE"
    return 1
  }
  if cp -p -- "$BACKUP_FILE" "$rb" && chmod 0755 -- "$rb" && mv -f -- "$rb" "$K3S_BIN"; then
    rm -f -- "$rb" 2>/dev/null || true
    if systemctl restart "$SERVICE"; then
      info "Rolled back to $CURRENT_VERSION (backup kept at $BACKUP_FILE)"
    else
      warn "Rollback restart failed; restore manually: cp -p '$BACKUP_FILE' '$K3S_BIN' && systemctl restart $SERVICE"
    fi
  else
    rm -f -- "$rb" 2>/dev/null || true
    warn "Automatic rollback failed; restore manually: cp -p '$BACKUP_FILE' '$K3S_BIN' && systemctl restart $SERVICE"
  fi
}

wait_ready() {
  local deadline=$((SECONDS + WAIT_TIMEOUT))
  local kubeconfig="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
  while (( SECONDS < deadline )); do
    if systemctl is-failed --quiet "$SERVICE"; then
      return 1
    fi
    if systemctl is-active --quiet "$SERVICE"; then
      if [[ "$ROLE" == "agent" ]]; then
        sleep 2
        systemctl is-active --quiet "$SERVICE" && return 0
        return 1
      fi
      if "$K3S_BIN" kubectl --kubeconfig "$kubeconfig" --request-timeout=5s get --raw=/readyz >/dev/null 2>&1; then
        return 0
      fi
    fi
    sleep 2
  done
  return 1
}

info "Installing $TARGET_VERSION and restarting $SERVICE"
chmod 0755 -- "$TMP_BIN"
chown root:root -- "$TMP_BIN" 2>/dev/null || true
if ! mv -f -- "$TMP_BIN" "$K3S_BIN"; then
  die "Could not replace $K3S_BIN; original binary unchanged"
fi
TMP_BIN=""

if ! systemctl restart "$SERVICE"; then
  rollback || true
  die "Update failed: $SERVICE did not restart (backup: $BACKUP_FILE)"
fi

if ! wait_ready; then
  rollback || true
  die "Update failed: $SERVICE did not become ready within ${WAIT_TIMEOUT}s (backup: $BACKUP_FILE)"
fi

info "Update complete: $CURRENT_VERSION -> $TARGET_VERSION"
info "Backup kept at: $BACKUP_FILE"
"$K3S_BIN" --version | awk 'NR==1 {print "==> Running binary: " $0}'
