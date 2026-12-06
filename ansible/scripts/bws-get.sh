#!/usr/bin/env bash
# bws-get.sh NAME: print one secret's value from Bitwarden Secrets Manager.
#
# Runs on Rock's workstation only (bws 2.1.0, installed and verified by
# Rock). Same pattern as host/bootstrap.sh need_secrets/stage_secrets:
# the access token comes from a hidden /dev/tty prompt (or an already
# exported BWS_ACCESS_TOKEN; prefer the prompt), a throwaway config with
# state_opt_out, and a strict parser. On any failure it prints nothing on
# stdout and exits non-zero, so Ansible fails closed. Messages name
# secrets, never values.
set -euo pipefail
case $- in *x*) echo "bws-get.sh: refusing to run with xtrace (set -x)" >&2; exit 2 ;; esac
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077
ulimit -c 0

BWS_VERSION='bws 2.1.0'
BWS_SERVER_BASE=https://vault.bitwarden.com   # US cloud

die() { echo "bws-get.sh: $*" >&2; exit 1; }

[ $# -eq 1 ] || { echo "usage: bws-get.sh NAME" >&2; exit 2; }
name=$1
if ! [[ $name =~ ^(ANSIBLE_VAULT_PASSWORD|BACKREST_REPO_PASSWORD_(INFRASTRUCTURE|CORE)|RESTIC_ENV_[A-Z0-9_]+)$ ]]; then
  echo "bws-get.sh: secret name not on the allowlist" >&2
  exit 2
fi

command -v bws >/dev/null || die "bws not found on PATH"
[ "$(bws --version 2>/dev/null)" = "$BWS_VERSION" ] || die "expected $BWS_VERSION"

token=${BWS_ACCESS_TOKEN:-}
if [ -z "$token" ]; then
  { : </dev/tty; } 2>/dev/null || die "no terminal for the access token prompt"
  printf 'Bitwarden access token for %s (input hidden): ' "$name" >/dev/tty
  IFS= read -rs token </dev/tty || true
  echo >/dev/tty
fi
[ -n "$token" ] || die "empty access token"

cfgdir=$(mktemp -d)
trap 'rm -rf "$cfgdir"' EXIT
chmod 0700 "$cfgdir"
cat >"$cfgdir/bws.toml" <<CFG
[profiles.default]
server_base = "$BWS_SERVER_BASE"
state_opt_out = "true"
state_dir = "$cfgdir/state"
CFG

if ! out=$(BWS_ACCESS_TOKEN=$token BWS_CONFIG_FILE=$cfgdir/bws.toml \
    bws -p default secret list -o env --color no 2>/dev/null); then
  unset token
  die "bws secret list failed (token, network or project access)"
fi
unset token

value='' found=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if [[ $line =~ ^([A-Z0-9_]+)=\"([^\"\\]*)\"$ ]]; then
    if [ "${BASH_REMATCH[1]}" = "$name" ]; then
      found=$((found + 1))
      value=${BASH_REMATCH[2]}
    fi
  else
    die "unexpected line in bws output; refusing to guess"
  fi
done < <(printf '%s\n' "$out")
unset out

[ "$found" -eq 1 ] || die "$name found $found times (want exactly 1)"
[ -n "$value" ] || die "$name is empty"
printf '%s\n' "$value"
