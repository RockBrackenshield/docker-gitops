#!/bin/bash
# restic-stdin.sh VERB [ARGS...]: run /usr/bin/restic with its repository and
# credentials read from stdin. Nothing secret reaches argv, a file, a log or
# the caller's environment. The restic_restore role installs this file for
# one run and removes it afterwards. It is constant text and holds no secret.
#
# stdin is exactly four lines, in this order:
#   1  repository      s3:[https://]HOST/BUCKET/PATH   (Backblaze B2 S3 API)
#   2  access key id   (B2 keyID)
#   3  secret key      (B2 applicationKey)
#   4  repository password
#
# Ansible's command module sends those lines inside the module payload over
# the SSH connection's stdin (pipelining is required, and the role's
# secret_preflight asserts it), so they are not in `ps` output either.
set -euo pipefail
case $- in *x*) echo "restic-stdin.sh: refusing to run with xtrace (set -x)" >&2; exit 2 ;; esac
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
ulimit -c 0

RESTIC_BIN=/usr/bin/restic

die() { echo "restic-stdin.sh: $*" >&2; exit 1; }

[ $# -ge 1 ] || { echo "usage: restic-stdin.sh snapshots|stats|restore [ARGS...]" >&2; exit 2; }
case $1 in
  snapshots | stats | restore) ;;
  *) echo "restic-stdin.sh: verb not allowed" >&2; exit 2 ;;
esac
# Connection settings come from stdin only; refuse anything that would
# redirect or weaken them.
for arg in "$@"; do
  case $arg in
    -r | -r=* | --repo | --repo=* | --repository-file | --repository-file=* | \
    --password-file | --password-file=* | --password-command | --password-command=* | \
    --cacert | --cacert=* | --tls-client-cert | --tls-client-cert=* | \
    -o | -o=* | --option | --option=* | --insecure-tls | --key-hint | --key-hint=*)
      echo "restic-stdin.sh: option not allowed" >&2; exit 2 ;;
  esac
done

IFS= read -r repo || die "stdin: line 1 (repository) missing"
IFS= read -r key_id || die "stdin: line 2 (access key id) missing"
IFS= read -r secret || die "stdin: line 3 (secret key) missing"
IFS= read -r password || [ -n "$password" ] || die "stdin: line 4 (password) missing"
if IFS= read -r _extra || [ -n "$_extra" ]; then die "stdin: more than four lines"; fi
unset _extra

for v in "$repo" "$key_id" "$secret" "$password"; do
  [ -n "$v" ] || die "stdin: an empty value"
  [[ $v != *[[:cntrl:]]* ]] || die "stdin: a value has control characters"
done
[[ $repo =~ ^s3:(https://)?([A-Za-z0-9.-]+)(:[0-9]+)?/[A-Za-z0-9._/-]+$ ]] \
  || die "line 1 is not an s3: repository over HTTPS with a bucket and path"
host=${BASH_REMATCH[2]}
getent hosts "$host" >/dev/null || die "cannot resolve the repository host (is DNS working?)"
region=''
if [[ $host =~ ^s3\.([a-z0-9-]+)\.backblazeb2\.com$ ]]; then region=${BASH_REMATCH[1]}; fi

# Drop anything inherited that restic or its S3 client would pick up.
for name in $(compgen -e); do
  case $name in
    RESTIC_* | AWS_* | B2_* | AZURE_* | GOOGLE_* | OS_* | ST_* | RCLONE_*) unset "$name" ;;
  esac
done

export RESTIC_REPOSITORY=$repo AWS_ACCESS_KEY_ID=$key_id AWS_SECRET_ACCESS_KEY=$secret RESTIC_PASSWORD=$password
[ -z "$region" ] || export AWS_DEFAULT_REGION=$region
unset repo key_id secret password host region v
exec "$RESTIC_BIN" "$@" </dev/null
