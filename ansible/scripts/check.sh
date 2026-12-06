#!/usr/bin/env bash
# check.sh: local structure and drift checks for ansible/ (`just check`).
# Plain bash/grep; runs on the workstation or in review. Touches no node.
set -euo pipefail
cd "$(dirname "$0")/../.."   # repo root
fail=0
bad() { echo "check: $*" >&2; fail=1; }

# grep the ansible tree, ignoring comment lines
agrep() { grep -rnE --include='*.yml' --include='*.yaml' --include='*.j2' --include='*.cfg' --include='*.sh' "$1" ansible/ \
  | grep -v '^ansible/scripts/check\.sh:' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true; }

# 1. Start nothing: no docker/compose commands, no community.docker.
hits=$(agrep '(\bdocker[[:space:]]+(compose|run|start|network|exec|pull|up)\b|community\.docker|docker_compose|docker_container)')
[ -z "$hits" ] || bad "docker/compose use found:"$'\n'"$hits"

# 2. Hard constraints: no su become, no async, no shadow reads, no cached
#    facts, no SSH passwords, no addresses, no host-key bypass, no log file.
for pat in 'become_method[[:space:]]*[:=][[:space:]]*su\b' '^[[:space:]]*async[[:space:]]*:' '^[[:space:]]*poll[[:space:]]*:' \
           'getent[[:space:]]+shadow|database:[[:space:]]*shadow|/etc/shadow' 'cacheable' 'ansible_(ssh_)?pass(word)?\b' \
           'ansible_host[[:space:]]*:' 'StrictHostKeyChecking|accept-new' '^[[:space:]]*log_path' 'callbacks_enabled'; do
  hits=$(agrep "$pat")
  [ -z "$hits" ] || bad "forbidden pattern /$pat/:"$'\n'"$hits"
done

# 3. Never restart the early firewall unit (Requires= would restart Docker).
hits=$(grep -rnE -A3 'homelab-firewall-early' ansible/ --include='*.yml' | grep -E 'restarted|reloaded|started' || true)
[ -z "$hits" ] || bad "a task starts or restarts homelab-firewall-early"

# 4. No real vault file tracked; the example holds placeholders only.
if git ls-files --error-unmatch ansible >/dev/null 2>&1; then
  tracked=$(git ls-files ansible | grep -E '(^|/)vault[^/]*\.ya?ml$' | grep -v 'vault\.example\.yml$' || true)
  [ -z "$tracked" ] || bad "vault file tracked in Git: $tracked"
fi
ex=ansible/inventory/group_vars/all/vault.example.yml
while IFS= read -r line; do
  [[ $line =~ ^vault_[a-z0-9_]+:[[:space:]]*\"\<[a-z0-9-]+\>\"$ ]] || bad "$ex: non-placeholder line: ${line%%:*}"
done < <(grep -vE '^[[:space:]]*(#|$)' "$ex")

# 5. finalize and restore stay out of site.yml.
grep -vE '^[[:space:]]*#' ansible/site.yml | grep -qE 'finalize|restore' && bad "site.yml imports finalize or restore"

# 6. Tasks that call the bws helper must be no_log.
for f in $(grep -rlE 'bws-get\.sh|lookup\(.pipe' ansible/roles ansible/playbooks 2>/dev/null || true); do
  grep -q 'no_log: true' "$f" || bad "$f calls the bws helper without no_log"
done

# 7. Drift against the path without Ansible (host/*/user-data, bootstrap.sh).
gv=ansible/inventory/group_vars/docker_hosts.yml
fp=$(sed -nE 's/^docker_apt_key_fingerprint: *//p' "$gv")
for ud in host/infrastructure/user-data host/core/user-data; do
  grep -q "want=$fp" "$ud" || bad "Docker key fingerprint differs from $ud"
done
for v in BWS_BIN_SHA256:bws_bin_sha256; do
  a=$(sed -nE "s/^${v%%:*}=([0-9a-f]+).*/\1/p" host/bootstrap.sh)
  b=$(sed -nE "s/^${v##*:}: *//p" "$gv")
  [ -n "$a" ] && [ "$a" = "$b" ] || bad "${v##*:} differs from host/bootstrap.sh"
done
zip=$(sed -nE 's/^bws_zip_sha256: *//p' "$gv")
grep -q "sha256 $zip" host/bootstrap.sh || bad "bws_zip_sha256 differs from host/bootstrap.sh"
for q in 9.9.9.9 149.112.112.112; do
  grep -q "$q" ansible/roles/dns_fallback/tasks/main.yml || bad "Quad9 $q missing from dns_fallback"
done
for node in infrastructure core; do
  for d in $(sed -nE 's/^  - (\/srv\/[^ ]+)$/\1/p' ansible/inventory/group_vars/$node.yml) \
           $(sed -nE '/^host_dirs_(common|private):/,/^[a-z]/s/^  - (\/srv\/[^ ]+)$/\1/p' "$gv"); do
    grep -qE "(^|[[:space:]])$d([[:space:]]|\\\\|$)" host/$node/user-data || bad "$d is not in host/$node/user-data"
  done
done


# 8. F1: the secret preflight must not use default() (an undefined value
#    must fail, not pass). The old vacuous default('sudo') must stay gone.
hits=$(grep -RInE --include='*.yml' 'default\(' ansible/roles/secret_preflight | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
[ -z "$hits" ] || bad "secret_preflight uses default(); an undefined value would pass:"$'\n'"$hits"
hits=$(grep -RInE --include='*.yml' "default\('sudo'\)|default\(\"sudo\"\)" ansible/roles/sudo_finalize | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
[ -z "$hits" ] || bad "sudo_finalize still has default('sudo') on the become-method check:"$'\n'"$hits"

if [ "$fail" -ne 0 ]; then echo "check: FAILED" >&2; exit 1; fi
echo "check: ok"
