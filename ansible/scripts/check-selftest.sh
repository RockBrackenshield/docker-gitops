#!/usr/bin/env bash
# check-selftest.sh: proves check.sh catches what it claims to. It copies the
# tree to a scratch directory, injects one failure at a time, and requires
# check.sh to fail with the expected message. Touches only the scratch copy.
# Needs python3 and PyYAML, like check.sh. Run by `just check-selftest`.
set -euo pipefail
cd "$(dirname "$0")/../.."
pristine=$(mktemp -d)
work=$(mktemp -d)
trap 'rm -rf "$pristine" "$work"' EXIT
cp -a ansible host justfile "$pristine"/
find "$pristine" -name __pycache__ -type d -prune -exec rm -rf {} +

pass=0 failed=0
run_check() { (cd "$work" && bash ansible/scripts/check.sh 2>&1) || true; }
reset() { rm -rf "$work"; mkdir -p "$work"; cp -a "$pristine"/. "$work"/; }

expect_fail() {   # name, expected substring; the mutation was already applied to $work
  local name=$1 want=$2 out
  out=$(cd "$work" && bash ansible/scripts/check.sh 2>&1) && { echo "FAIL  $name: check.sh passed"; failed=$((failed + 1)); return; }
  if grep -qF -- "$want" <<<"$out"; then echo "ok    $name"; pass=$((pass + 1))
  else echo "FAIL  $name: no message containing [$want]"; sed 's/^/        /' <<<"$out"; failed=$((failed + 1)); fi
}

reset
if out=$(cd "$work" && bash ansible/scripts/check.sh 2>&1); then echo "ok    baseline passes"; pass=$((pass + 1))
else echo "FAIL  baseline"; echo "$out"; failed=$((failed + 1)); fi

play() {   # file, then the play YAML on stdin
  mkdir -p "$work/$(dirname "$1")"; cat >"$work/$1"
}

reset; python3 - "$work" <<'EOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1], "ansible/playbooks/base.yml"); t = p.read_text()
p.write_text(t.replace("    - secret_preflight\n    - common\n", "    - common\n    - secret_preflight\n"))
EOF
expect_fail "P1 preflight not first" "first role entry must be a bare secret_preflight"

reset; python3 - "$work" <<'EOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1], "ansible/playbooks/docker.yml"); t = p.read_text()
p.write_text(t.replace("    - secret_preflight\n", "    - role: secret_preflight\n      when: false\n"))
EOF
expect_fail "P1 first role carries a when" "first role entry must be a bare secret_preflight"

reset; python3 - "$work" <<'EOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1], "ansible/playbooks/docker.yml"); t = p.read_text()
p.write_text(t.replace("    - secret_preflight\n", "    - role: secret_preflight\n      tags: [never]\n"))
EOF
expect_fail "P1 first role carries tags" "first role entry must be a bare secret_preflight"

reset; python3 - "$work" <<'EOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1], "ansible/playbooks/nfs-enable.yml"); t = p.read_text()
p.write_text(t.replace("        name: secret_preflight\n", "        name: secret_preflight\n      when: false\n"))
EOF
expect_fail "P1 task-only play: preflight import has a when" "first task must be a bare import_role"

reset; play ansible/playbooks/extra.yml <<'EOF'
- name: Task-level become only
  hosts: docker_hosts
  become: false
  tasks:
    - name: Do something as root
      become: true
      ansible.builtin.command: id
      changed_when: false
EOF
expect_fail "P1 task-level become: true (play become false)" "first task must be a bare import_role"

reset; play ansible/playbooks/extra.yml <<'EOF'
- name: Become inside a block's rescue
  hosts: docker_hosts
  become: false
  tasks:
    - name: Wrapper
      block:
        - name: Harmless
          ansible.builtin.debug:
            msg: hi
      rescue:
        - name: Root in rescue
          become: true
          ansible.builtin.command: id
          changed_when: false
EOF
expect_fail "P1 become in a rescue member" "first task must be a bare import_role"

reset; play ansible/misc/orphan.yml <<'EOF'
- name: Nothing imports this file
  hosts: docker_hosts
  roles:
    - common
EOF
expect_fail "P2 unimported play file is scanned" "first role entry must be a bare secret_preflight"

reset; play ansible/playbooks/extra.yml <<'EOF'
- name: Bad import
  ansible.builtin.import_playbook: does-not-exist.yml
EOF
expect_fail "P2 import must resolve" "does not resolve to a file"

reset; printf '\nansible_become_method: sudo\n' >>"$work/ansible/inventory/host_vars/pi-a.yml"
expect_fail "P3 pin set in host_vars" "is set outside the top level of"

reset; printf 'ansible_pipelining: false\n' >>"$work/ansible/roles/common/defaults/main.yml"
expect_fail "P3 pin set in role defaults" "is set outside the top level of"

reset; play ansible/playbooks/extra.yml <<'EOF'
- name: Play vars
  hosts: docker_hosts
  vars:
    ansible_connection: local
  roles:
    - secret_preflight
EOF
expect_fail "P3 pin set in play vars" "is set outside the top level of"

reset; python3 - "$work" <<'EOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1], "justfile"); p.write_text(p.read_text() + "\n# x\nbad:\n    ansible-playbook x.yml -e ansible_ssh_pipelining=false\n")
EOF
expect_fail "P3 justfile -e override" "justfile touches a pinned connection/become variable"

reset; printf '\nprobe: "{{ x | default (1) }}"\n' >>"$work/ansible/inventory/group_vars/all.yml"
expect_fail "default with a space" "uses default() or | d()"

reset; printf '\nprobe: "{{ x | d (1) }}"\n' >>"$work/ansible/inventory/group_vars/all.yml"
expect_fail "| d with a space" "uses default() or | d()"

reset; printf '\nprobe: "{{ x |d(1) }}"\n' >>"$work/ansible/inventory/group_vars/all.yml"
expect_fail "|d without a space" "uses default() or | d()"

reset; printf '\nprobe: "su"\nbecome_method: "su"\n' >>"$work/ansible/roles/common/defaults/main.yml"
expect_fail "su with quotes" "forbidden pattern"

reset; play ansible/roles/common/tasks/envleak.yml <<'EOF'
- name: Env leak
  ansible.builtin.command:
    argv: [true]
  environment:
    RESTIC_PASSWORD: "{{ anything }}"
  changed_when: false
EOF
expect_fail "S1 environment with a secret-named key" "environment: carries a secret-named key or value"

reset; play ansible/roles/common/tasks/envleak.yml <<'EOF'
- name: Env leak by value
  ansible.builtin.command:
    argv: [true]
  environment:
    SOMETHING: "{{ vault_app_token }}"
  changed_when: false
EOF
expect_fail "S1 environment with a secret-named value" "environment: carries a secret-named key or value"

reset; play ansible/roles/common/tasks/copyleak.yml <<'EOF'
- name: Copy a secret
  ansible.builtin.copy:
    dest: /tmp/x
    content: "{{ restic_password }}"
    mode: "0600"
EOF
expect_fail "S1 copy content with a secret-named var" "secret-named variable in copy content"

reset; play ansible/roles/common/tasks/lineleak.yml <<'EOF'
- name: Line with a secret
  ansible.builtin.lineinfile:
    path: /tmp/x
    line: "KEY={{ some_api_key }}"
EOF
expect_fail "S1 lineinfile with a secret-named var" "secret-named variable in lineinfile line"

reset; printf 'x={{ aws_secret }}\n' >"$work/ansible/roles/ssh_hardening/templates/leak.conf.j2"
expect_fail "S1 template with a secret-named var" "secret-named variable in a template"

reset; play ansible/roles/common/tasks/bws1.yml <<'EOF'
- name: Secret in shell
  ansible.builtin.shell: "echo {{ lookup('ansible.builtin.pipe', 'x/bws-get.sh A') }}"
  no_log: true
EOF
expect_fail "S2 bws helper in a shell task" "may only appear in stdin of an ansible.builtin.command task"

reset; play ansible/roles/common/tasks/bws2.yml <<'EOF'
- name: Secret without no_log
  ansible.builtin.command:
    argv: [true]
    stdin: "{{ lookup('ansible.builtin.pipe', 'x/bws-get.sh A') }}"
EOF
expect_fail "S2 bws helper without no_log" "may only appear in stdin of an ansible.builtin.command task"

reset; play ansible/roles/common/tasks/bws3.yml <<'EOF'
- name: Secret in argv
  ansible.builtin.command:
    argv: [true, "{{ lookup('ansible.builtin.pipe', 'x/bws-get.sh A') }}"]
    stdin: "{{ lookup('ansible.builtin.pipe', 'x/bws-get.sh A') }}"
  no_log: true
EOF
expect_fail "S2 bws helper also in argv" "may only appear in stdin of an ansible.builtin.command task"

reset; play ansible/roles/common/tasks/bws4.yml <<'EOF'
- name: Secret in environment
  ansible.builtin.command:
    argv: [true]
  environment:
    X: "{{ lookup('ansible.builtin.pipe', 'x/bws-get.sh A') }}"
  no_log: true
EOF
expect_fail "S2 bws helper in environment" "may only appear in stdin of an ansible.builtin.command task"

reset; printf '\nprobe: "{{ lookup(\x27ansible.builtin.pipe\x27, \x27x/bws-get.sh A\x27) }}"\n' >>"$work/ansible/roles/common/defaults/main.yml"
expect_fail "S2 bws helper in role defaults" "referenced outside a valid stdin"

reset; play ansible/roles/common/tasks/bws5.yml <<'EOF'
- name: Print everything
  ansible.builtin.debug:
    var: restic_restore_list
EOF
expect_fail "S3 debug var of a secret register" "debug var prints the whole register"

reset; play ansible/roles/common/tasks/bws6.yml <<'EOF'
- name: Print the invocation
  ansible.builtin.debug:
    msg: "{{ restic_restore_list.invocation }}"
EOF
expect_fail "S3 debug msg of a secret register field" "other than .rc/.stdout/.stderr"

# The same rules against the real restic_restore role files.
reset; sed -i '/^  no_log: true$/d' "$work/ansible/roles/restic_restore/tasks/list.yml"
expect_fail "restic role: list.yml without no_log" "may only appear in stdin of an ansible.builtin.command task"

reset; sed -i 's/^    stdin: /    chdir: /' "$work/ansible/roles/restic_restore/tasks/restore.yml"
expect_fail "restic role: bws helper moved out of stdin" "may only appear in stdin of an ansible.builtin.command task"

reset; python3 - "$work" <<'EOF2'
import sys, pathlib
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml"); t = p.read_text()
p.write_text(t.replace("  register: restic_restore_free\n", "  register: restic_restore_free\n  environment:\n    RESTIC_PASSWORD: placeholder\n", 1))
EOF2
expect_fail "restic role: environment with a secret-named key" "environment: carries a secret-named key or value"

reset; python3 - "$work" <<'EOF2'
import sys, pathlib
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/list.yml"); t = p.read_text()
p.write_text(t.replace("msg: \"{{ restic_restore_list.stdout_lines }}\"", "var: restic_restore_list"))
EOF2
expect_fail "restic role: debug prints the whole register" "debug var prints the whole register"


# N1 (Malis): 13 probes the previous S3 missed. Use the role's existing
# secret registers; a new pipe lookup would itself fail the three-site rule.
reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Persist the register
  ansible.builtin.set_fact:
    leaked: "{{ restic_restore_list }}"
EOF
expect_fail "N1 set_fact from a secret register" "set_fact is sourced from secret register"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Persist the register, then print it
  ansible.builtin.set_fact:
    leaked: "{{ restic_restore_list }}"
- name: Print the fact
  ansible.builtin.debug:
    var: leaked
EOF
expect_fail "N1 set_fact from a secret register, then a debug" "set_fact is sourced from secret register"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Assert with invocation in the message
  ansible.builtin.assert:
    that: restic_restore_list.rc == 0
    fail_msg: "{{ restic_restore_list.invocation }}"
    quiet: true
EOF
expect_fail "N1 .invocation in an assert fail_msg" "other than .rc/.stdout/.stderr"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Assert on the invocation
  ansible.builtin.assert:
    that: restic_restore_list.invocation is defined
    quiet: true
EOF
expect_fail "N1 .invocation in an assert that" "other than .rc/.stdout/.stderr"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Fail with the invocation
  ansible.builtin.fail:
    msg: "{{ restic_restore_list.invocation }}"
EOF
expect_fail "N1 .invocation in a fail msg" "other than .rc/.stdout/.stderr"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Copy the register
  ansible.builtin.copy:
    dest: /tmp/x
    content: "{{ restic_restore_list }}"
    mode: "0600"
EOF
expect_fail "N1 copy content from a secret register" "other than .rc/.stdout/.stderr"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Print hostvars
  ansible.builtin.debug:
    var: hostvars
EOF
expect_fail "N1 debug var hostvars" "hostvars in a templated string"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Print hostvars in a message
  ansible.builtin.debug:
    msg: "{{ hostvars[inventory_hostname] }}"
EOF
expect_fail "N1 debug msg hostvars" "hostvars in a templated string"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Assert using hostvars
  ansible.builtin.assert:
    that: hostvars[inventory_hostname].ansible_user is defined
    fail_msg: "missing user in {{ hostvars }}"
    quiet: true
EOF
expect_fail "N1 hostvars in an assert that or fail_msg" "hostvars in"

reset; printf '\nprobe: "{{ lookup(\x27ansible.builtin.pipe\x27, \x27x/\x27 ~ \x27bws-\x27 ~ \x27get.sh A\x27) }}"\n' >>"$work/ansible/roles/common/defaults/main.yml"
expect_fail "N1 bws helper name split by concatenation" "referenced outside a valid stdin"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Vault password via pipe
  ansible.builtin.command:
    argv: [true]
    stdin: "{{ lookup('ansible.builtin.pipe', 'ansible/scripts/vault-pass.sh') }}"
  no_log: true
EOF
expect_fail "N1 vault-pass.sh through a pipe lookup" "vault-pass.sh must not be used through a pipe lookup"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: A fourth pipe lookup
  ansible.builtin.command:
    argv: [true]
    stdin: "{{ lookup('ansible.builtin.pipe', 'x/bws-get.sh A') }}"
  register: extra_secret
  no_log: true
  changed_when: false
EOF
expect_fail "N1 lookup pipe outside the three stdin tasks" "lookup('pipe' is only allowed in the three restore stdin tasks"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Secret field in failed_when
  ansible.builtin.command:
    argv: [true]
  changed_when: false
  failed_when: restic_restore_list.stdin is defined
EOF
expect_fail "N1 secret register field in failed_when" "other than .rc/.stdout/.stderr"


# Hostvars in copy content (was only checked in debug/msg/that/fail_msg).
reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Copy hostvars
  ansible.builtin.copy:
    dest: /tmp/x
    content: "{{ hostvars[inventory_hostname] }}"
    mode: "0600"
EOF
expect_fail "hostvars in copy content" "hostvars in a templated string"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Dump vars
  ansible.builtin.debug:
    msg: "{{ vars | to_json }}"
EOF
expect_fail "bare vars to_json in debug" "bare vars is banned in Jinja"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: Vars in a message
  ansible.builtin.fail:
    msg: "{{ vars['restic_restore_mode'] }}"
EOF
expect_fail "bare vars in a fail msg" "bare vars is banned in Jinja"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: query pipe
  ansible.builtin.command:
    argv: [true]
    stdin: "{{ query('ansible.builtin.pipe', 'x/bws-get.sh A') }}"
  no_log: true
  changed_when: false
EOF
expect_fail "query pipe outside the three stdin tasks" "lookup('pipe' is only allowed in the three restore stdin tasks"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: q pipe
  ansible.builtin.command:
    argv: [true]
    stdin: "{{ q('pipe', 'x/bws-get.sh A') }}"
  no_log: true
  changed_when: false
EOF
expect_fail "q pipe outside the three stdin tasks" "lookup('pipe' is only allowed in the three restore stdin tasks"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: env lookup not allowlisted
  ansible.builtin.debug:
    msg: "{{ lookup('env', 'HOME') }}"
EOF
expect_fail "lookup env other than ANSIBLE_DEBUG" "lookup('env' is only allowed for the literal ANSIBLE_DEBUG"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: file lookup not allowlisted
  ansible.builtin.debug:
    msg: "{{ lookup('file', '/etc/hostname') }}"
EOF
expect_fail "lookup file not allowlisted" "lookup('file' is only allowed for the public-key and earlier-dropins.sh uses"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: password lookup
  ansible.builtin.debug:
    msg: "{{ lookup('password', '/tmp/pw') }}"
EOF
expect_fail "lookup password is banned" "lookup/query first argument must be an allowed literal"

# B1 structure reverts: pattern, filter file, raw loops.
reset; python3 - "$work" <<'EOF'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/main.yml")
t = p.read_text()
t2, n = re.subn(r"\+\\Z'\)", "+$')", t, count=1)
if n != 1:
    raise SystemExit("failed to revert path pattern: %s" % n)
p.write_text(t2)
EOF
expect_fail "B1 revert path pattern to dollar" "path pattern must end with"

reset; rm -f "$work/ansible/roles/restic_restore/filter_plugins/clean_path.py"
expect_fail "B1 delete filter file" "filter file is missing"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
t2 = t.replace("restic_restore_paths_clean", "restic_restore_paths")
if t2 == t:
    raise SystemExit("failed to revert cleaned loops")
p.write_text(t2)
EOF
expect_fail "B1 raw loops instead of cleaned lists" "cleaned list is required"


# Version policy (Docker major hold, unpinned restic).
reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/inventory/group_vars/docker_hosts.yml")
t = p.read_text()
p.write_text(t + "\ndocker_engine_versions:\n  docker-ce: \"1.0\"\n")
EOF
expect_fail "old docker_engine_versions dict returns" "old exact-version vars must stay gone"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/inventory/group_vars/docker_hosts.yml")
t = p.read_text()
p.write_text(t + "\nrestic_apt_version: \"0.18.0-1\"\n")
EOF
expect_fail "old restic_apt_version returns" "old exact-version vars must stay gone"

reset; python3 - "$work" <<'EOF'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1], "ansible/inventory/group_vars/docker_hosts.yml")
t = p.read_text()
t2, n = re.subn(r"^docker_engine_major:.*\n", "", t, count=1, flags=re.M)
if n != 1:
    raise SystemExit("failed to drop docker_engine_major")
p.write_text(t2)
EOF
expect_fail "docker_engine_major missing" "docker_engine_major is missing"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/tasks/main.yml")
t = p.read_text()
t2 = t.replace("Pin: version 5:", "Pin: version 0:")
if t2 == t:
    raise SystemExit("failed to break the pin line")
p.write_text(t2)
EOF
expect_fail "docker pin line not 5:<major>" "apt preferences file with Pin: version 5:"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/main.yml")
t = p.read_text()
needle = "    name: restic\n    state: latest\n"
if needle not in t:
    raise SystemExit("restic state: latest task not found")
t2 = t.replace(needle, "    name: restic\n    state: present\n", 1)
p.write_text(t2)
EOF
expect_fail "restic install not latest" "restic_restore must install restic with state: latest"


reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: collection-prefixed lookup
  ansible.builtin.debug:
    msg: "{{ lookup('community.general.dig', 'example') }}"
EOF
expect_fail "community.general lookup is refused" "lookup/query first argument must be an allowed literal"

reset; play ansible/roles/common/tasks/n1.yml <<'EOF'
- name: split plugin name
  ansible.builtin.debug:
    msg: "{{ lookup('ansible.builtin.' ~ 'pipe', 'true') }}"
EOF
expect_fail "split lookup plugin name is refused" "lookup/query first argument must be an allowed literal"

# Malis follow-up mutations on the Docker pin and ancestor guards.
reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/tasks/main.yml")
t = p.read_text()
a = "      Pin: version 5:{{ docker_engine_major }}.*\n      Pin-Priority: 990\n"
b = "      Pin: version *\n      Pin-Priority: -1\n"
if a not in t or b not in t:
    raise SystemExit("pin stanzas not found")
# Swap the two Pin/Pin-Priority pairs, keep Package lines.
t2 = t.replace(a, "@@HOLD@@", 1).replace(b, a, 1).replace("@@HOLD@@", b, 1)
p.write_text(t2)
EOF
expect_fail "pin stanza order swapped" "docker pin tests failed"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/tasks/main.yml")
t = p.read_text()
t2 = t.replace("Pin-Priority: 990", "Pin-Priority: 1", 1)
if t2 == t:
    raise SystemExit("failed to change priority")
p.write_text(t2)
EOF
expect_fail "pin priority changed to 1" "docker pin tests failed"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/tasks/main.yml")
t = p.read_text()
needle = "      - docker_engine_major | string is match('^[1-9][0-9]*\\Z')\n"
if needle not in t:
    raise SystemExit("integer assert line not found")
p.write_text(t.replace(needle, "", 1))
EOF
expect_fail "integer assert deleted" "integer assert is missing"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/defaults/main.yml")
t = p.read_text()
t2 = t.replace(
    "docker_engine_pin_file: /etc/apt/preferences.d/docker-ce-major",
    "docker_engine_pin_file: /etc/apt/preferences.d/docker-engine",
)
if t2 == t:
    raise SystemExit("failed to rename pin file")
p.write_text(t2)
EOF
expect_fail "pin file dest renamed" "pin-file dest name must be"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
t2 = t.replace("      - item.rc == 0\n", "", 1)
if t2 == t:
    raise SystemExit("failed to drop rc check")
p.write_text(t2)
EOF
expect_fail "ancestor assert ignores rc" "ancestor assert must check rc"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/main.yml")
t = p.read_text()
# The ancestor copy is the second mode: "0755" after check-ancestors.sh.
# Flip every 0755 on those two copy tasks by targeting both, first fail is enough.
t2 = t.replace('src: check-ancestors.sh\n        dest: "{{ restic_restore_ancestor_check }}"\n        owner: root\n        group: root\n        mode: "0755"',
               'src: check-ancestors.sh\n        dest: "{{ restic_restore_ancestor_check }}"\n        owner: root\n        group: root\n        mode: "0777"')
if t2 == t:
    raise SystemExit("failed to set 0777 on ancestor copy")
p.write_text(t2)
EOF
expect_fail "ancestor copy mode 0777" "script copy mode must not be world-writable"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/main.yml")
t = p.read_text()
t2 = t.replace('src: restic-stdin.sh\n        dest: "{{ restic_restore_wrapper }}"\n        owner: root\n        group: root\n        mode: "0755"',
               'src: restic-stdin.sh\n        dest: "{{ restic_restore_wrapper }}"\n        owner: root\n        group: root\n        mode: "0777"')
if t2 == t:
    raise SystemExit("failed to set 0777 on wrapper copy")
p.write_text(t2)
EOF
expect_fail "wrapper copy mode 0777" "script copy mode must not be world-writable"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/main.yml")
t = p.read_text()
t2 = t.replace('        - "{{ restic_restore_ancestor_check }}"\n', "", 1)
if t2 == t:
    raise SystemExit("failed to drop always removal")
p.write_text(t2)
EOF
expect_fail "always removal of check-ancestors.sh dropped" "always: must remove check-ancestors.sh"

# Route A, under-include --exclude, and SSH TOFU.
reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/tasks/main.yml")
t = p.read_text()
needle = "    state: present\n    update_cache: true\n    cache_valid_time: 3600\n    install_recommends: false\n  when: not (docker_engine_upgrade | bool)\n"
if needle not in t:
    raise SystemExit("present install task not found")
p.write_text(t.replace(needle, needle.replace("state: present", "state: latest", 1), 1))
EOF
expect_fail "normal Docker install flipped to latest" "normal install must be state: present unless upgrading"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
needle = "restic_hard_excludes_clean | select('match', '^' ~ (item | regex_escape) ~ '/') | map('regex_replace', '^' ~ (item | regex_escape), '--exclude=') | list"
if needle not in t:
    raise SystemExit("exclude map not found")
p.write_text(t.replace(needle, "restic_hard_excludes_clean | select('match', '^' ~ (item | regex_escape) ~ '/') | map('regex_replace', '^' ~ (item | regex_escape), '--exclude=') | reject('equalto', '--exclude=/tailscale') | list", 1))
EOF
expect_fail "restore drops one required exclude" "argv must add excludes from the hard-exclude list"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
needle = '  loop: "{{ restic_restore_commands }}"\n  loop_control:\n    label: "{{ item.path }}"\n  register: restic_restore_run\n'
if needle not in t:
    raise SystemExit("restore loop not found")
p.write_text(t.replace(needle, '  loop: "{{ restic_restore_commands[:0] }}"\n  loop_control:\n    label: "{{ item.path }}"\n  register: restic_restore_run\n', 1))
EOF
expect_fail "restore command loop sliced empty" "restore must loop restic_restore_commands unchanged"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
needle = '    argv: "{{ item.argv }}"\n'
if needle not in t:
    raise SystemExit("item.argv not found")
p.write_text(t.replace(needle, "    argv: >-\n      {{ [restic_restore_wrapper, 'restore', restic_restore_snapshot, '--target', '/', '--overwrite', 'never', '--no-cache', '--no-lock'] + (restic_restore_paths_clean | map('regex_replace', '^', '--include=') | list) + (restic_restore_excludes_used_clean | map('regex_replace', '^', '--exclude=') | list) }}\n", 1))
EOF
expect_fail "restore reverts to --include plus --exclude" "restore must not pass --include"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
needle = '    argv: "{{ item.argv }}"\n'
if needle not in t:
    raise SystemExit("item.argv not found")
p.write_text(t.replace(needle, "    argv: >-\n      {{ [restic_restore_wrapper, 'restore', restic_restore_snapshot ~ ':' ~ item.path, '--target', item.path, '--overwrite', 'never', '--no-cache', '--no-lock'] }}\n", 1))
EOF
expect_fail "restore task builds its own argv" "restore command must use item.argv unchanged"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/ansible.cfg")
t = p.read_text()
t2 = t.replace(" -o StrictHostKeyChecking=accept-new", "", 1)
if t2 == t:
    raise SystemExit("failed to drop accept-new from ansible.cfg")
p.write_text(t2)
EOF
expect_fail "ansible.cfg missing accept-new" "ansible.cfg must set StrictHostKeyChecking=accept-new"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/ansible.cfg")
t = p.read_text()
t2 = t.replace("host_key_checking = True", "host_key_checking = False", 1)
if t2 == t:
    raise SystemExit("failed to turn host_key_checking off")
p.write_text(t2)
EOF
expect_fail "host_key_checking turned off" "host_key_checking must be True in ansible.cfg"

reset; mkdir -p "$work/stub"; printf 'raise ImportError("blocked for the selftest")\n' >"$work/stub/yaml.py"
out=$(cd "$work" && PYTHONPATH="$work/stub" bash ansible/scripts/check.sh 2>&1) && { echo "FAIL  PyYAML missing: check.sh passed"; failed=$((failed + 1)); } || {
  if grep -qF "PyYAML is required" <<<"$out"; then echo "ok    PyYAML missing fails closed"; pass=$((pass + 1))
  else echo "FAIL  PyYAML missing: no message"; echo "$out"; failed=$((failed + 1)); fi; }

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
needle = "      - restic_restore_commands | length == restic_restore_paths_clean | length\n"
if needle not in t:
    raise SystemExit("count assert not found")
p.write_text(t.replace(needle, "", 1))
EOF
expect_fail "one-argv-per-include count assert removed" "must assert one argv per include"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
t += """
- name: probe leak results
  ansible.builtin.debug:
    msg: "{{ restic_restore_run.results }}"
"""
p.write_text(t)
EOF
expect_fail "debug prints secret register .results" "uses restic_restore_run other than .rc/.stdout/.stderr"


reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/defaults/main.yml")
t = p.read_text()
t2 = t.replace("docker-ce-major", "docker-ce-major.bak", 1)
if t2 == t:
    raise SystemExit("pin name not found")
p.write_text(t2)
EOF
expect_fail "pin filename .bak in defaults" "pin-file dest name must be exactly"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/tasks/main.yml")
t = p.read_text()
t2 = t.replace("install_recommends: false", "install_recommends: true", 1)
if t2 == t:
    raise SystemExit("install_recommends not found")
p.write_text(t2)
EOF
expect_fail "install_recommends true" "install_recommends"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/tasks/main.yml")
t = p.read_text()
t2 = t.replace("<= docker_engine_major | int", "<= docker_engine_major | int or true", 1)
if t2 == t:
    raise SystemExit("above-major comparison not found")
p.write_text(t2)
EOF
expect_fail "above-major assert neutered" "above-major assert is missing or neutered"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/inventory/group_vars/docker_hosts.yml")
p.write_text(p.read_text() + "\ndocker_engine_upgrade: true\n")
EOF
expect_fail "docker_engine_upgrade true in group_vars" "docker_engine_upgrade may be true only in playbooks/upgrade-docker.yml"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "justfile")
t = p.read_text()
needle = "ansible-playbook site.yml --limit {{ quote(host) }} -e homelab_repo_commit={{ quote(commit) }} --ask-become-pass"
if needle not in t:
    raise SystemExit("site recipe not found")
p.write_text(t.replace(needle, needle.replace("--ask-become-pass", "-e docker_engine_upgrade=true --ask-become-pass"), 1))
EOF
expect_fail "docker_engine_upgrade=true on just site" "docker_engine_upgrade may be true only in playbooks/upgrade-docker.yml"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/ansible.cfg")
t = p.read_text()
t2 = t.replace("StrictHostKeyChecking=accept-new", "StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null", 1)
if t2 == t:
    raise SystemExit("ssh_args not found")
p.write_text(t2)
EOF
expect_fail "UserKnownHostsFile=/dev/null" "UserKnownHostsFile"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/ansible.cfg")
t = p.read_text()
t2 = t.replace("StrictHostKeyChecking=accept-new", "StrictHostKeyChecking no", 1)
if t2 == t:
    raise SystemExit("accept-new not found")
p.write_text(t2)
EOF
expect_fail "StrictHostKeyChecking space no" "StrictHostKeyChecking"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/inventory/group_vars/all.yml")
t = p.read_text()
t2 = t.replace("StrictHostKeyChecking=accept-new", "StrictHostKeyChecking=no", 1)
if t2 == t:
    raise SystemExit("inventory accept-new not found")
p.write_text(t2)
EOF
expect_fail "StrictHostKeyChecking=no in inventory" "StrictHostKeyChecking"


reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
p.write_text(p.read_text() + """
- name: probe loop results no label
  ansible.builtin.debug:
    msg: "{{ item.rc }}"
  loop: "{{ restic_restore_run.results }}"
  no_log: true
""")
EOF
expect_fail "loop over secret .results, missing label" "uses restic_restore_run other than .rc/.stdout/.stderr"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
p.write_text(p.read_text() + """
- name: probe loop results no no_log
  ansible.builtin.debug:
    msg: "{{ item.rc }}"
  loop: "{{ restic_restore_run.results }}"
  loop_control:
    label: "{{ item.item.path }}"
""")
EOF
expect_fail "loop over secret .results, missing no_log" "uses restic_restore_run other than .rc/.stdout/.stderr"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
p.write_text(p.read_text() + """
- name: probe loop results label and no_log
  ansible.builtin.debug:
    msg: ok
  loop: "{{ restic_restore_run.results }}"
  loop_control:
    label: "{{ item.item.path }}"
  no_log: true
""")
EOF
expect_fail "loop over secret .results even with label and no_log" "uses restic_restore_run other than .rc/.stdout/.stderr"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "      - (restic_hard_excludes_clean | select('match', '^' ~ (item.path | regex_escape) ~ '/') | map('regex_replace', '^' ~ (item.path | regex_escape), '--exclude=') | list | difference(item.argv)) | length == 0\n"
if old not in t:
    raise SystemExit("exclude cond missing")
p.write_text(t.replace(old, old.rstrip("\n") + " or true\n", 1))
EOF
expect_fail "exclude assert neutered with or true" "exclude assert is neutered"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "- name: Assert every required exclude for each include appears in its argv\n"
if old not in t:
    raise SystemExit("exclude task missing")
p.write_text(t.replace(old, old + "  when: false\n", 1))
EOF
expect_fail "exclude assert skipped with when false" "exclude assert must be unconditional"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "      - item.argv[4] == item.path\n"
if old not in t:
    raise SystemExit("target assert missing")
p.write_text(t.replace(old, "      - item.argv[4] == '/'\n", 1))
EOF
expect_fail "target assert drifted from include path" "exclude assert must require --target equal to the include path"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "'--target', item,"
if old not in t:
    raise SystemExit("built target missing")
p.write_text(t.replace(old, "'--target', '/',", 1))
EOF
expect_fail "built --target drifted from include path" "built argv must set --target to the include path"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = ", '--overwrite', 'never'"
if old not in t:
    raise SystemExit("overwrite missing")
p.write_text(t.replace(old, "", 1))
EOF
expect_fail "built argv drops --overwrite never" "built argv must pass --overwrite never"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = ", '--no-lock'"
# first --no-lock may be stats. replace restore builder occurrence only
idx = t.find("Build one restic argv per include")
if idx < 0:
    raise SystemExit("builder missing")
head, tail = t[:idx], t[idx:]
if old not in tail:
    raise SystemExit("no-lock missing in builder")
p.write_text(head + tail.replace(old, "", 1))
EOF
expect_fail "built argv drops --no-lock" "built argv must pass --no-lock"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/tasks/main.yml")
t = p.read_text()
old = '    mode: "0644"\n'
# pin copy is the one before content managed by docker_engine
idx = t.find("Write the Docker Engine major hold")
if idx < 0:
    raise SystemExit("pin task missing")
head, tail = t[:idx], t[idx:]
if old not in tail:
    raise SystemExit("mode missing")
p.write_text(head + tail.replace(old, '    mode: "0666"\n', 1))
EOF
expect_fail "pin copy mode not 0644" "pin copy mode must be 0644"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/docker_engine/tasks/main.yml")
t = p.read_text()
old = "      Package: docker-ce docker-ce-cli docker-ce-rootless-extras\n"
if t.count(old) < 1:
    raise SystemExit("package line missing")
p.write_text(t.replace(old, "      Package: docker-ce docker-ce-cli\n", 1))
EOF
expect_fail "first pin stanza drops rootless-extras" "first pin stanza must name docker-ce-rootless-extras"


reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "map(attribute='stdout_lines')"
if old not in t:
    raise SystemExit("stdout projection missing")
p.write_text(t.replace(old, "map(attribute='stderr_lines')", 1))
EOF
expect_fail "filtered stdout debug swapped to stderr_lines" "filtered stdout debug must use the pinned stdout_lines filter"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = " | reject('search', '(?i)(s3:|b2:|rest:|sftp:|://|repository)')"
if old not in t:
    raise SystemExit("filter missing")
p.write_text(t.replace(old, "", 1))
EOF
expect_fail "filtered stdout debug drops the repository filter" "filtered stdout debug must use the pinned stdout_lines filter"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
start = t.find("- name: Show filtered restic stdout\n")
if start < 0:
    raise SystemExit("stdout task missing")
p.write_text(t[:start])
EOF
expect_fail "filtered stdout debug deleted" "exactly one filtered stdout debug is required"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "- name: Show filtered restic stdout\n"
p.write_text(t.replace(old, old + "  loop: \"{{ restic_restore_commands }}\"\n", 1))
EOF
expect_fail "filtered stdout debug loops" "filtered stdout debug must not loop"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
start = t.find("- name: Assert restic succeeded\n")
end = t.find("- name: Show each restore path and restic rc\n")
if start < 0 or end < 0:
    raise SystemExit("success assert bounds missing")
p.write_text(t[:start] + t[end:])
EOF
expect_fail "success assert deleted" "success assert is missing"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "- name: Assert restic succeeded\n"
p.write_text(t.replace(old, old + "  when: false\n", 1))
EOF
expect_fail "success assert when false" "success assert must be unconditional"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "- name: Assert restic succeeded\n"
p.write_text(t.replace(old, old + "  ignore_errors: true\n", 1))
EOF
expect_fail "success assert ignore_errors" "success assert must not set ignore_errors"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "reject('equalto', 0) | list | length == 0"
if old not in t:
    raise SystemExit("success cond missing")
p.write_text(t.replace(old, "reject('equalto', 0) | list | length >= 0", 1))
EOF
expect_fail "success assert length >= 0" "success assert must end in | length == 0 over the non-zero rc list"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "- name: Assert every required exclude for each include appears in its argv\n"
# replace its loop
idx = t.find(old)
if idx < 0:
    raise SystemExit("exclude task missing")
head, tail = t[:idx], t[idx:]
needle = '  loop: "{{ restic_restore_commands }}"\n'
if needle not in tail:
    raise SystemExit("exclude loop missing")
p.write_text(head + tail.replace(needle, "  loop: []\n", 1))
EOF
expect_fail "exclude assert loop emptied" "exclude assert must loop restic_restore_commands unchanged"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "- name: Assert every required exclude for each include appears in its argv\n"
p.write_text(t.replace(old, old + "  ignore_errors: true\n", 1))
EOF
expect_fail "exclude assert ignore_errors" "exclude assert must not set ignore_errors"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = "- name: Assert every required exclude for each include appears in its argv\n"
p.write_text(t.replace(old, old + "  failed_when: false\n", 1))
EOF
expect_fail "exclude assert failed_when false" "exclude assert must not set failed_when"

reset; python3 - "$work" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1], "ansible/roles/restic_restore/tasks/restore.yml")
t = p.read_text()
old = ", '--overwrite', 'never', '--no-cache', '--no-lock'] + (['--dry-run', '-vv'] if restic_restore_mode == 'dry-run' else [])"
new = ", '--no-cache'] + (['--dry-run', '-vv', '--overwrite', 'never', '--no-lock'] if restic_restore_mode == 'dry-run' else [])"
if old not in t:
    raise SystemExit("base flags missing")
p.write_text(t.replace(old, new, 1))
EOF
expect_fail "no-lock and overwrite never only in dry-run branch" "base argv must contain the literal"

echo "check-selftest: $pass ok, $failed failed"
[ "$failed" -eq 0 ]
