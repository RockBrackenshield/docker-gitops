#!/usr/bin/env bash
# check.sh: local structure and drift checks for ansible/ (`just check`).
# Bash and grep, plus check_structure.py (python3 and PyYAML) and the stdlib
# path and Docker pin tests in ansible/tests/. Runs on the workstation
# or in review. Touches no node. Without PyYAML the structure check fails, so
# this script fails closed instead of skipping it.
set -euo pipefail
cd "$(dirname "$0")/../.."   # repo root
fail=0
bad() { echo "check: $*" >&2; fail=1; }

# grep the ansible tree, ignoring comment lines
agrep() { grep -rnE --include='*.yml' --include='*.yaml' --include='*.j2' --include='*.cfg' --include='*.sh' "$1" ansible/ \
  | grep -vE '^ansible/scripts/check[^:]*:' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true; }

# 1. Start nothing: no docker/compose commands, no community.docker.
hits=$(agrep '(\bdocker[[:space:]]+(compose|run|start|network|exec|pull|up)\b|community\.docker|docker_compose|docker_container)')
[ -z "$hits" ] || bad "docker/compose use found:"$'\n'"$hits"

# 2. Hard constraints: no su become, no async, no shadow reads, no cached
#    facts, no SSH passwords, no addresses, no host-key checking off, no log file.
for pat in 'become_method[[:space:]]*[:=][[:space:]]*["'"'"']?su\b' '^[[:space:]]*async[[:space:]]*:' '^[[:space:]]*poll[[:space:]]*:' \
           'getent[[:space:]]+shadow|database:[[:space:]]*shadow|/etc/shadow' 'cacheable' 'ansible_(ssh_)?pass(word)?\b' \
           'ansible_host[[:space:]]*:' 'StrictHostKeyChecking[[:space:]]*=?[[:space:]]*no\b' 'UserKnownHostsFile[[:space:]]*=?[[:space:]]*/dev/null' 'install_recommends[[:space:]]*:[[:space:]]*true\b' 'host_key_checking[[:space:]]*=[[:space:]]*(False|false|no|off|0)' '^[[:space:]]*log_path' 'callbacks_enabled'; do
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
  for d in $(sed -nE '/^host_dirs_[a-z_]+:/,/^[a-z]/s/^  - (\/srv\/[^ ]+)$/\1/p' ansible/inventory/group_vars/$node.yml) \
           $(sed -nE '/^host_dirs_(common|private):/,/^[a-z]/s/^  - (\/srv\/[^ ]+)$/\1/p' "$gv"); do
    grep -qE "(^|[[:space:]])$d([[:space:]]|\\\\|$)" host/$node/user-data || bad "$d is not in host/$node/user-data"
  done
done


# 8. F1/R2: no default() or | d() in ansible YAML/Jinja, with or without a
#    space before the parenthesis. An undefined value must fail, not pass.
#    Comment lines are ignored.
hits=$(grep -RInE --include='*.yml' --include='*.yaml' --include='*.j2' 'default[[:space:]]*\(|\|[[:space:]]*d[[:space:]]*\(' ansible/ \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
[ -z "$hits" ] || bad "ansible/ uses default() or | d(); an undefined value would pass:"$'\n'"$hits"

# 9. Connection and become pins are variables set in one file only; the
#    justfile must not override them with -e either.
hits=$(grep -nE 'ansible_(become_method|connection|pipelining|ssh_pipelining)' justfile | grep -vE '^[0-9]+:[[:space:]]*#' || true)
[ -z "$hits" ] || bad "justfile touches a pinned connection/become variable:"$'\n'"$hits"

# 9b. SSH TOFU: host_key_checking on, accept-new in ansible.cfg and inventory,
#     never StrictHostKeyChecking=no (already grepped above).
grep -qE '^host_key_checking[[:space:]]*=[[:space:]]*True$' ansible/ansible.cfg \
  || bad "host_key_checking must be True in ansible.cfg"
grep -q 'StrictHostKeyChecking=accept-new' ansible/ansible.cfg \
  || bad "ansible.cfg must set StrictHostKeyChecking=accept-new"
grep -q 'StrictHostKeyChecking=accept-new' ansible/inventory/group_vars/all.yml \
  || bad "inventory must set StrictHostKeyChecking=accept-new"

# 10. Play and secret-handling structure (needs PyYAML; see the header).
python3 "$(dirname "$0")/check_structure.py" || bad "structure check failed (see above; PyYAML is required)"

# 11. B1 regression and Docker pin-file shape (stdlib only).
python3 ansible/tests/test_restore_paths.py || bad "restore path tests failed"
python3 ansible/tests/test_docker_pin.py || bad "docker pin tests failed"

# 12. Docker major hold and unpinned restic: the old exact-version vars must
#     stay gone; docker_engine_major and the apt preferences file must exist.
#     The integer is set from the nodes (currently 29). The role fails
#     closed at runtime if it is unset or not an integer.
hits=$(agrep 'docker_engine_versions|restic_apt_version')
[ -z "$hits" ] || bad "old exact-version vars must stay gone:"$'
'"$hits"
grep -q '^docker_engine_major:' ansible/inventory/group_vars/docker_hosts.yml   || bad "docker_engine_major is missing from group_vars/docker_hosts.yml"
grep -rq 'preferences.d' ansible/roles/docker_engine/ && grep -q 'Pin: version 5:' ansible/roles/docker_engine/tasks/main.yml || bad "docker_engine role must write an apt preferences file with Pin: version 5:<major>.*"
python3 -c "import pathlib,sys; t=pathlib.Path('ansible/roles/restic_restore/tasks/main.yml').read_text(); sys.exit(0 if 'name: restic\n    state: latest\n' in t else 1)"   || bad "restic_restore must install restic with state: latest"
grep -q "version('0.17.0', '>=')" ansible/roles/restic_restore/tasks/main.yml   || bad "restic_restore must keep the >= 0.17.0 assert"

if [ "$fail" -ne 0 ]; then echo "check: FAILED" >&2; exit 1; fi
echo "check: ok"
