#!/usr/bin/env bash
# Deploy gate for the Bramble Mailbox stack. Read-only: it changes nothing and
# never prints the token. A FAIL means: stop the container (docker stop
# bramble-mailbox) and fix the cause before any client is pointed at the server.
#
# The container has no published host port. HTTP probes must go through Zoraxy:
#
#   Full gate, on the infrastructure node (needs sudo to read the token file):
#     sudo ./deploy-gate.sh https://<mailbox-host>
#   Probe only, from any tailnet or LAN device (no host checks):
#     ./deploy-gate.sh --probe-only https://<mailbox-host>
#
# Run both after every deploy and after every token change. See
# infrastructure/README.md, "Bramble Mailbox host setup (infrastructure)".
#
# Optional environment (defaults in brackets):
#   BRAMBLE_MAILBOX_DATA_DIR    [/srv/bramble-mailbox/data]
#   BRAMBLE_MAILBOX_DATA_IMG    [/srv/bramble-mailbox/data.img]
#   BRAMBLE_MAILBOX_TOKEN_FILE  [/srv/bramble-mailbox/secrets/mailbox-token]
#   BRAMBLE_MAILBOX_MAX_BYTES   [3221225472]  largest data volume accepted (3 GiB)
#   BRAMBLE_MAILBOX_CONTAINER   [bramble-mailbox]
#   BRAMBLE_MAILBOX_COMPOSE     [compose.yaml next to this script]
#   BRAMBLE_MAILBOX_OWNER       [bramble-mailbox]  expected token-file and data-dir owner
#   BRAMBLE_MAILBOX_IMG_OWNER   [root]             expected data.img owner
set -uo pipefail
umask 077

usage() {
  echo "usage: $0 [--probe-only] <https://mailbox-host, no trailing slash>" >&2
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
data_img=${BRAMBLE_MAILBOX_DATA_IMG:-/srv/bramble-mailbox/data.img}
token_file=${BRAMBLE_MAILBOX_TOKEN_FILE:-/srv/bramble-mailbox/secrets/mailbox-token}
max_bytes=${BRAMBLE_MAILBOX_MAX_BYTES:-3221225472}
container=${BRAMBLE_MAILBOX_CONTAINER:-bramble-mailbox}
compose=${BRAMBLE_MAILBOX_COMPOSE:-}
if [ -z "$compose" ]; then
  compose="$(cd "$(dirname "$0")" && pwd)/compose.yaml"
fi
owner=${BRAMBLE_MAILBOX_OWNER:-bramble-mailbox}
img_owner=${BRAMBLE_MAILBOX_IMG_OWNER:-root}
zero_digest=sha256:0000000000000000000000000000000000000000000000000000000000000000

failed=0
ok()  { echo "OK    $*"; }
bad() { echo "FAIL  $*" >&2; failed=1; }

body=$(mktemp) || { echo "FAIL  cannot create a temp file" >&2; exit 1; }
trap 'rm -f "$body"' EXIT

# --- Host checks (skipped with --probe-only) ---------------------------------
if [ "$probe_only" -eq 0 ]; then
  # 1. Token file: present, 0400 or 0600, owned by the dedicated user, exactly
  #    one line of 32+ characters from A-Z a-z 0-9 _ -. The value is never printed.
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
    got=$(stat -c '%U:%G' "$token_file")
    if [ "$got" = "$owner:$owner" ]; then
      ok "token file owner is $got"
    else
      bad "token file owner is $got, expected $owner:$owner"
    fi
    lines=$(grep -c '' "$token_file")
    if [ "$lines" = "1" ] && LC_ALL=C grep -Eqx '[A-Za-z0-9_-]{32,}' "$token_file"; then
      ok "token file is one line of 32+ allowed characters"
    else
      bad "token file must be one line of 32+ characters from A-Z a-z 0-9 _ -"
    fi
  fi

  # 2. Data directory is a mount of its own, size-limited, owned by the user.
  if mountpoint -q "$data_dir"; then
    size=$(df -B1 --output=size "$data_dir" | tail -n 1 | tr -d ' ')
    if [ -n "$size" ] && [ "$size" -gt 0 ] && [ "$size" -le "$max_bytes" ]; then
      ok "data directory is its own mount, $size bytes (limit $max_bytes)"
    else
      bad "data volume size ${size:-unknown} is not within 1..$max_bytes bytes"
    fi
    if [ -d "$data_dir" ]; then
      got=$(stat -c '%U:%G' "$data_dir")
      if [ "$got" = "$owner:$owner" ]; then
        ok "data directory owner is $got"
      else
        bad "data directory owner is $got, expected $owner:$owner"
      fi
    fi
  else
    bad "data directory is not a mount point (writes would land on the root filesystem)"
  fi

  # 3. The loop file itself is 0600 and not world-readable (the 0700 mount
  #    does not protect the image file).
  if [ ! -f "$data_img" ]; then
    bad "data image file is missing"
  else
    mode=$(stat -c '%a' "$data_img")
    if [ "$mode" = "600" ]; then
      ok "data image mode is 600"
    else
      bad "data image mode is $mode, expected 600"
    fi
    got=$(stat -c '%U:%G' "$data_img")
    if [ "$got" = "$img_owner:$img_owner" ]; then
      ok "data image owner is $got"
    else
      bad "data image owner is $got, expected $img_owner:$img_owner"
    fi
  fi

  # 4. The clock is NTP-synchronised (the signature window is 5 minutes).
  if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
    ok "system clock is NTP-synchronised"
  else
    bad "system clock is not NTP-synchronised"
  fi

  # 5. The compose pin is a real digest (not the all-zero placeholder), and the
  #    running container's image ID or repo digest matches it. No host port is
  #    published, and the container is on infra_internal.
  pinned=""
  if [ ! -f "$compose" ]; then
    bad "compose file is missing: $compose"
  else
    # First uncommented image: line only. Do not use jq or docker compose.
    img_line=$(grep -E '^[[:space:]]*image:[[:space:]]*' "$compose" | grep -v '^[[:space:]]*#' | head -n 1 || true)
    pinned=$(printf '%s\n' "$img_line" | grep -oE 'sha256:[0-9a-f]{64}' | head -n 1 || true)
    if [ -z "$pinned" ]; then
      bad "could not read a sha256 pin from $compose"
    elif [ "$pinned" = "$zero_digest" ]; then
      bad "compose.yaml still has the all-zero placeholder digest; do not deploy"
    else
      ok "compose pin is $pinned"
    fi
  fi

  if command -v docker >/dev/null 2>&1 && docker inspect "$container" >/dev/null 2>&1; then
    if [ -n "$pinned" ] && [ "$pinned" != "$zero_digest" ]; then
      running=$(docker inspect -f '{{.Image}}' "$container" 2>/dev/null || true)
      repo_ids=$(docker image inspect "$running" --format '{{.Id}} {{range .RepoDigests}}{{.}} {{end}}' 2>/dev/null || true)
      if printf '%s %s\n' "$running" "$repo_ids" | grep -Fq "$pinned"; then
        ok "running image matches the compose pin"
      else
        bad "running image does not match the compose pin (running=${running:-unknown})"
      fi
    fi
    ports=$(docker port "$container" 2>/dev/null || true)
    if [ -n "$ports" ]; then
      bad "container publishes host ports (expected none; Zoraxy should reach it on infra_internal)"
    else
      ok "container publishes no host ports"
    fi
    nets=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$container" 2>/dev/null || true)
    case " $nets " in
      *" infra_internal "*) ok "container is on infra_internal" ;;
      *) bad "container is not on infra_internal (networks: ${nets:-none})" ;;
    esac
  else
    bad "container '$container' not found (or docker not available to this user)"
  fi
fi

# --- HTTP probes (always), through the Zoraxy URL -----------------------------
# curl -w prints only the status code; the body goes to a 0600 temp file.
# No token is sent. Do not use curl -v or --trace.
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
