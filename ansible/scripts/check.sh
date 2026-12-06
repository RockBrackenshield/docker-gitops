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


# 8. F1/R2: no default() or | d() in ansible YAML/Jinja. An undefined
#    value must fail, not pass. Comments are ignored.
hits=$(grep -RInE --include='*.yml' --include='*.yaml' --include='*.j2' 'default\(|\|\s*d\(' ansible/ \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
[ -z "$hits" ] || bad "ansible/ uses default() or | d(); an undefined value would pass:"$'\n'"$hits"

# 9. R2: every become play (including the ansible.cfg default) lists
#    secret_preflight first. Follows site.yml import_playbook plus the
#    playbooks/ tree (finalize, nfs-enable, and any later restore play).
python3 -c '
import configparser, pathlib, sys
import yaml

root = pathlib.Path("ansible")
cfg = configparser.ConfigParser()
cfg.read(root / "ansible.cfg")
default_become = cfg.getboolean("privilege_escalation", "become", fallback=False)

def load_plays(path):
    data = yaml.safe_load(path.read_text())
    if data is None:
        return []
    if isinstance(data, list):
        return data
    if isinstance(data, dict):
        return [data]
    raise TypeError("%s: unexpected YAML type %s" % (path, type(data).__name__))

def role_name(item):
    if isinstance(item, str):
        return item
    if isinstance(item, dict):
        return item.get("role") or item.get("name")
    return None

def import_role_name(task):
    if not isinstance(task, dict):
        return None
    for key in (
        "ansible.builtin.import_role", "import_role",
        "ansible.builtin.include_role", "include_role",
    ):
        val = task.get(key)
        if isinstance(val, dict):
            return val.get("name")
        if isinstance(val, str):
            return val
    return None

def becomes(play):
    if "become" in play:
        return bool(play["become"])
    return default_become

seen = set()
queue = []
playbooks_dir = root / "playbooks"
queue.append(root / "site.yml")
for pth in sorted(playbooks_dir.glob("*.yml")) + sorted(playbooks_dir.glob("*.yaml")):
    queue.append(pth)

errors = []
while queue:
    path = queue.pop(0)
    path = path.resolve()
    if path in seen:
        continue
    if not path.is_file():
        errors.append("%s: playbook file is missing" % path)
        continue
    seen.add(path)
    try:
        plays = load_plays(path)
    except Exception as exc:
        errors.append("%s: YAML parse failed: %s" % (path, exc))
        continue
    for i, play in enumerate(plays, 1):
        if not isinstance(play, dict):
            errors.append("%s: play %d is not a mapping" % (path, i))
            continue
        imported = play.get("ansible.builtin.import_playbook") or play.get("import_playbook")
        if imported:
            queue.append((path.parent / imported).resolve())
            continue
        if not becomes(play):
            continue
        label = play.get("name") or ("play %d" % i)
        pre = play.get("pre_tasks") or []
        if pre:
            errors.append("%s: %r has pre_tasks before secret_preflight" % (path, label))
            continue
        roles = play.get("roles")
        if roles:
            first = role_name(roles[0]) if roles else None
            if first != "secret_preflight":
                errors.append("%s: %r first role is %r, not secret_preflight" % (path, label, first))
            continue
        tasks = play.get("tasks") or []
        if not tasks:
            errors.append("%s: %r is a become play with no roles or tasks" % (path, label))
            continue
        first = import_role_name(tasks[0])
        if first != "secret_preflight":
            errors.append("%s: %r first task is %r, not import/include of secret_preflight" % (path, label, first))

if errors:
    sys.stderr.write("\n".join(errors) + "\n")
    sys.exit(1)
' || bad "secret_preflight is missing or not first on a become play"

if [ "$fail" -ne 0 ]; then echo "check: FAILED" >&2; exit 1; fi
echo "check: ok"
