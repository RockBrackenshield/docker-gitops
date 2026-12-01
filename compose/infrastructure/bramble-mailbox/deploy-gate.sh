#!/usr/bin/env bash
# Deploy gate for the Bramble Mailbox stack. Read-only: it changes nothing and
# never prints the token. A FAIL means: stop the container (docker stop
# bramble-mailbox) and fix the cause before any client is pointed at the server.
#
#   Full gate, on the infrastructure node (needs sudo to read the token file):
#     sudo ./deploy-gate.sh http://<INFRA_LAN_IP>:7401
#   Probe only, from any tailnet device (no host checks):
#     ./deploy-gate.sh --probe-only https://<TAILNET_NAME>:8443
#
# Run the probe against BOTH the LAN address and the Tailscale HTTPS URL after
# every deploy and after every token change. See infrastructure/README.md,
# "Bramble Mailbox host setup (infrastructure)".
#
# Optional environment (defaults in brackets):
#   BRAMBLE_MAILBOX_DATA_DIR   [/srv/bramble-mailbox/data]
#   BRAMBLE_MAILBOX_TOKEN_FILE [/srv/bramble-mailbox/secrets/mailbox-token]
#   BRAMBLE_MAILBOX_MAX_BYTES  [3221225472]  largest data volume accepted (3 GiB)
#   BRAMBLE_MAILBOX_CONTAINER  [bramble-mailbox]
set -uo pipefail
umask 077

usage() {
  echo "usage: $0 [--probe-only] <base-url, no trailing slash>" >&2
  exit 2
}

probe_only=0
if [ "${1:-}" = "--probe-only" ]; then probe_only=1; shift; fi
url=${1:-}
[ -n "$url" ] && [ $# -eq 1 ] || usage
case "$url" in
  http://*|https://*) ;;
  *) usage ;;
esac
url=${url%/}

data_dir=${BRAMBLE_MAILBOX_DATA_DIR:-/srv/bramble-mailbox/data}
token_file=${BRAMBLE_MAILBOX_TOKEN_FILE:-/srv/bramble-mailbox/secrets/mailbox-token}
max_bytes=${BRAMBLE_MAILBOX_MAX_BYTES:-3221225472}
container=${BRAMBLE_MAILBOX_CONTAINER:-bramble-mailbox}

failed=0
ok()  { echo "OK    $*"; }
bad() { echo "FAIL  $*" >&2; failed=1; }

body=$(mktemp) || { echo "FAIL  cannot create a temp file" >&2; exit 1; }
trap 'rm -f "$body"' EXIT

# --- Host checks (skipped with --probe-only) ---------------------------------
if [ "$probe_only" -eq 0 ]; then
  # 1. Token file: present, 0400 or 0600, exactly one line of 32+ characters
  #    from A-Z a-z 0-9 _ - (what the server accepts). The value is never printed.
  if [ ! -f "$token_file" ]; then
    bad "token file is missing"
  elif [ ! -r "$token_file" ]; then
    bad "token file is not readable by this user (run with sudo)"
  else
    mode=$(stat -c '%a' "$token_file")
    case "$mode" in
      400|600) ok "token file mode is $mode" ;;
      *) bad "token file mode is $mode, expected 400 or 600" ;;
    esac
    lines=$(grep -c '' "$token_file")
    if [ "$lines" = "1" ] && LC_ALL=C grep -Eqx '[A-Za-z0-9_-]{32,}' "$token_file"; then
      ok "token file is one line of 32+ allowed characters"
    else
      bad "token file must be one line of 32+ characters from A-Z a-z 0-9 _ -"
    fi
  fi

  # 2. Data directory is a mount of its own, and the volume is size-limited.
  if mountpoint -q "$data_dir"; then
    size=$(df -B1 --output=size "$data_dir" | tail -n 1 | tr -d ' ')
    if [ -n "$size" ] && [ "$size" -gt 0 ] && [ "$size" -le "$max_bytes" ]; then
      ok "data directory is its own mount, $size bytes (limit $max_bytes)"
    else
      bad "data volume size ${size:-unknown} is not within 1..$max_bytes bytes"
    fi
  else
    bad "data directory is not a mount point (writes would land on the root filesystem)"
  fi

  # 3. The clock is NTP-synchronised (the signature window is 5 minutes).
  if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
    ok "system clock is NTP-synchronised"
  else
    bad "system clock is not NTP-synchronised"
  fi

  # 4. The port is published on one address, not on every interface.
  if command -v docker >/dev/null 2>&1 && docker inspect "$container" >/dev/null 2>&1; then
    ports=$(docker port "$container" 7401/tcp 2>/dev/null)
    if [ -z "$ports" ]; then
      bad "port 7401 is not published"
    elif printf '%s\n' "$ports" | grep -Eq '^(0\.0\.0\.0|\[?::\]?):'; then
      bad "port 7401 is published on all interfaces"
    else
      ok "port 7401 is published on one address only"
    fi
  else
    bad "container '$container' not found (or docker not available to this user)"
  fi
fi

# --- HTTP probes (always) -----------------------------------------------------
# curl -w prints only the status code; the body goes to a 0600 temp file.
http_status() { # $1 = path
  local c
  c=$(curl -sS --max-time 10 -o "$body" -w '%{http_code}' "$url$1" 2>/dev/null) || c=000
  echo "$c"
}

code=$(http_status /health)
if [ "$code" = "200" ] && [ "$(cat "$body")" = "ok" ]; then
  ok "GET /health is 200 ok"
else
  bad "GET /health returned $code (expected 200 ok)"
fi

code=$(http_status /v1/)
if [ "$code" = "403" ] && grep -Eq '"error"[[:space:]]*:[[:space:]]*"token_required"' "$body"; then
  ok "unauthenticated GET /v1/ is 403 token_required (token is enforced)"
else
  bad "unauthenticated GET /v1/ returned $code (expected 403 token_required). Treat the token as NOT enforced: stop the container."
fi

if [ "$failed" -ne 0 ]; then
  echo "GATE FAILED: do not point any client at this server. Stop it with: docker stop $container" >&2
  exit 1
fi
echo "GATE PASSED"
