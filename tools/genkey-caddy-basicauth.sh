#!/usr/bin/env bash
#
# Generate a credential for Caddy basic auth / HTTP Basic authentication.
#
# Outputs:
#   - username and plaintext password (once)
#   - Authorization header value (base64 of "username:password")
#   - Caddyfile snippet with basic_auth and a bcrypt password hash
#
# Note: Caddy does NOT accept the raw password or its base64 encoding in the
# Caddyfile. It expects a password hash (bcrypt by default). The base64 value
# is only for the HTTP "Authorization: Basic ..." request header.
#
# Usage:
#   ./tools/genkey-caddy-basicauth.sh [-u USER] [-l LEN] [-n SNIPPETNAME]
#   ./tools/genkey-caddy-basicauth.sh -u fed -n basicauth-fed
#   ./tools/genkey-caddy-basicauth.sh -u compass -l 48 --readpass
#   printf '%s\n' 'my-secret' | ./tools/genkey-caddy-basicauth.sh -u compass --readpass
#
set -euo pipefail

USERNAME="federation"
LENGTH=32
READPASS=0
SNIPPETNAME="basicauth"

usage() {
  cat <<'EOF'
Usage: genkey-caddy-basicauth.sh [OPTIONS]

Generate a random API key/password (or read one) and print:
  - user and password
  - base64 value for "Authorization: Basic <value>"
  - Caddyfile snippet with basic_auth and the bcrypt password hash

Options:
  -u, --user USER          Username for the basic auth account (default: federation)
  -l, --len LEN            Random password length, 8..72 (default: 32)
  -n, --snippetname NAME   Caddyfile snippet name, e.g. basicauth-fed
                           (default: basicauth)
      --readpass           Read the password from stdin / hidden prompt instead of
                           generating a random one
  -h, --help               Show this help

Password hash generation uses the first available of:
  caddy hash-password, htpasswd, docker (caddy:2.9-alpine)
EOF
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -u|--user)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      USERNAME=$2
      shift 2
      ;;
    --user=*)
      USERNAME=${1#*=}
      shift
      ;;
    -l|--len)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      LENGTH=$2
      shift 2
      ;;
    --len=*)
      LENGTH=${1#*=}
      shift
      ;;
    -n|--snippetname)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      SNIPPETNAME=$2
      shift 2
      ;;
    --snippetname=*)
      SNIPPETNAME=${1#*=}
      shift
      ;;
    --readpass)
      READPASS=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    *)
      die "Unknown argument: $1 (use --help)"
      ;;
  esac
done

[[ -n "$USERNAME" ]] || die "Username must not be empty"
[[ "$USERNAME" =~ ^[^:[:space:]]+$ ]] || die "Username must not contain ':' or whitespace"
[[ -n "$SNIPPETNAME" ]] || die "Snippet name must not be empty"
[[ "$SNIPPETNAME" =~ ^[A-Za-z0-9_-]+$ ]] || die "Snippet name may only contain letters, digits, '_' and '-'"
[[ "$LENGTH" =~ ^[0-9]+$ ]] || die "Length must be a number"
if (( LENGTH < 8 || LENGTH > 72 )); then
  die "Length must be between 8 and 72 (bcrypt limit)"
fi

generate_password() {
  local len=$1
  if command -v openssl >/dev/null 2>&1; then
    # URL-safe alphabet; avoid characters that need shell/YAML escaping.
    openssl rand -base64 $((len * 2)) \
      | tr -d '\r\n=' \
      | tr '+/' '-_' \
      | cut -c "1-${len}"
  else
    head -c $((len * 2 + 16)) /dev/urandom \
      | base64 \
      | tr -d '\r\n=' \
      | tr '+/' '-_' \
      | cut -c "1-${len}"
  fi
}

if [[ $READPASS -eq 1 ]]; then
  if [[ -t 0 ]]; then
    printf 'Password: ' >&2
    IFS= read -r -s PASSWORD || true
    printf '\n' >&2
  else
    IFS= read -r PASSWORD || true
  fi
  [[ -n "$PASSWORD" ]] || die "Empty password"
else
  PASSWORD=$(generate_password "$LENGTH")
  [[ -n "$PASSWORD" ]] || die "Failed to generate password"
fi

# bcrypt only uses the first 72 bytes; keep behaviour explicit.
if (( $(printf '%s' "$PASSWORD" | wc -c) > 72 )); then
  die "Password is longer than 72 bytes (bcrypt limit)"
fi

hash_password() {
  local pass=$1 hash=""

  if command -v caddy >/dev/null 2>&1; then
    hash=$(caddy hash-password --plaintext "$pass" 2>/dev/null | tr -d '\r' | tail -n1) || hash=""
    if [[ -n "$hash" ]]; then
      printf '%s\n' "$hash"
      return 0
    fi
  fi

  if command -v htpasswd >/dev/null 2>&1; then
    hash=$(htpasswd -bnBC 14 "" "$pass" 2>/dev/null | tr -d ':\r\n') || hash=""
    if [[ -n "$hash" ]]; then
      # Go's bcrypt accepts 2a/2b; normalize Apache's 2y prefix.
      hash=${hash/\$2y\$/\$2a\$}
      printf '%s\n' "$hash"
      return 0
    fi
  fi

  if command -v docker >/dev/null 2>&1; then
    hash=$(docker run --rm --entrypoint caddy caddy:2.9-alpine \
      hash-password --plaintext "$pass" 2>/dev/null | tr -d '\r' | tail -n1) || hash=""
    if [[ -n "$hash" ]]; then
      printf '%s\n' "$hash"
      return 0
    fi
  fi

  die "No hash tool found. Need 'caddy', 'htpasswd' (apache2-utils) or 'docker'."
}

HASH=$(hash_password "$PASSWORD")
[[ -n "$HASH" ]] || die "Failed to generate password hash"

B64=$(printf '%s:%s' "$USERNAME" "$PASSWORD" | base64 | tr -d '\r\n')

cat <<EOF
User: ${USERNAME}
Password: ${PASSWORD}

Authorization header:
Authorization: Basic ${B64}

Caddyfile snippet:
(${SNIPPETNAME}) {
    basic_auth {
        ${USERNAME} ${HASH}
    }
}
EOF
