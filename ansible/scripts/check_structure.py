#!/usr/bin/env python3
"""Structure checks for ansible/ (run by check.sh, so by `just check`).

Needs PyYAML on the workstation. Without it this script exits non-zero, so
check.sh fails closed rather than skipping the checks. Run from the repo
root. Stdlib plus PyYAML only. It reads files and touches no node.

Rules (Malis M3, F1, R2, re-review 3 and the commit 3 gate):
  P1  every play that becomes lists secret_preflight first, as a bare
      role entry (no other key) or, in a task-only play, as a bare
      import_role task. This follows task-level `become` in every task
      (block, rescue and always members too) and in every role used.
  P2  every YAML file under ansible/ with a top-level play (`hosts:`) is
      scanned, not only the imported ones; imports must resolve.
  P3  vars that set ansible_become_method, ansible_connection,
      ansible_pipelining or ansible_ssh_pipelining live only at the top
      level of inventory/group_vars/all.yml.
  S1  a secret-named variable never appears in copy content, template
      (any .j2 file), lineinfile line, blockinfile block, replace or
      ini_file value, and `environment:` never carries a secret-named
      key or value (Ansible prepends environment to the remote command
      line as VAR=value; see README).
  S2  the bws helper (and vault-pass.sh) may be called only inside `stdin:`
      of an ansible.builtin.command task that has `no_log: true`. The name
      is matched after folding quotes and concatenation, so a split
      'bws-' ~ 'get.sh' is still caught. lookup('pipe' is allowed only in
      the three restore stdin tasks (restic_restore_list/_stats/_run).
  S3  only .rc, .stdout, .stdout_lines, .stderr and .stderr_lines of a
      secret register may be referenced, in any module or keyword.
      set_fact may not be sourced from a secret register at all. hostvars
      is banned in msg, that, fail_msg and debug.
"""
import configparser
import pathlib
import re
import sys

try:
    import yaml
except ImportError:
    sys.stderr.write("check_structure: PyYAML is required (python3 -c 'import yaml'); "
                     "failing closed, nothing was checked\n")
    sys.exit(2)

ROOT = pathlib.Path("ansible")
PIN_KEYS = {"ansible_become_method", "ansible_connection", "ansible_pipelining", "ansible_ssh_pipelining"}
PIN_FILE = ROOT / "inventory" / "group_vars" / "all.yml"
PREFLIGHT = "secret_preflight"
SECRET_RE = re.compile(
    r"(?i)(secret|passw|passphrase|token|credential|(access|app|application|api|private)_?key|key_?id"
    r"|aws_|restic_(env|pass|repo)|bws|vault_pass)")
JINJA_RE = re.compile(r"\{\{(.*?)\}\}|\{%(.*?)%\}", re.S)
TASK_KEYWORDS = {
    "name", "when", "register", "no_log", "become", "become_user", "become_method", "become_flags",
    "environment", "vars", "tags", "loop", "loop_control", "with_items", "with_dict", "with_fileglob",
    "changed_when", "failed_when", "ignore_errors", "ignore_unreachable", "delegate_to", "delegate_facts",
    "run_once", "block", "rescue", "always", "notify", "listen", "check_mode", "diff", "retries", "delay",
    "until", "args", "any_errors_fatal", "connection", "remote_user", "throttle", "timeout", "async", "poll",
    "module_defaults", "collections", "debugger", "port", "action", "local_action",
}
WRITE_ARGS = {  # module short name -> args that end up as file content on the node
    "copy": ["content"], "lineinfile": ["line"], "blockinfile": ["block"],
    "replace": ["replace"], "ini_file": ["value"],
}

errors = []


def err(where, msg):
    errors.append("%s: %s" % (where, msg))


def truthy(v):
    if isinstance(v, bool):
        return v
    if isinstance(v, str):
        return v.strip().lower() not in ("", "false", "no", "off", "0")  # Jinja counts as true: fail closed
    return bool(v)


def short(mod):
    return mod.rsplit(".", 1)[-1]


def strings(node):
    if isinstance(node, str):
        yield node
    elif isinstance(node, dict):
        for k, v in node.items():
            yield from strings(k)
            yield from strings(v)
    elif isinstance(node, list):
        for v in node:
            yield from strings(v)


# Fold quotes and Jinja concatenation so 'bws-' ~ 'get.sh' still reads as bws-get.sh.
HELPER_FOLD_RE = re.compile(r"[\s'\"`~+,|\[\]()]+")
HELPER_NAME_RE = re.compile(r"bws-get(?:[.]sh)?|vault-pass(?:[.]sh)?")
PIPE_LOOKUP_RE = re.compile(r"lookup\(\s*(['\"])(?:ansible[.]builtin[.])?pipe\1", re.I)
ALLOWED_PIPE_REGISTERS = frozenset({
    "restic_restore_list", "restic_restore_stats", "restic_restore_run",
})
ALLOWED_REG_AFTER = re.compile(
    r"^\.(?:rc|stdout|stdout_lines|stderr|stderr_lines)\b"
    r"|^\['(?:rc|stdout|stdout_lines|stderr|stderr_lines)'\]"
    r'|^\[\"(?:rc|stdout|stdout_lines|stderr|stderr_lines)\"\]'
)


def folded(s):
    return HELPER_FOLD_RE.sub("", s.lower())


def has_helper_name(s):
    return bool(HELPER_NAME_RE.search(folded(s)))


def helper_hits(s):
    return HELPER_NAME_RE.findall(folded(s))


def has_pipe_lookup(s):
    return bool(PIPE_LOOKUP_RE.search(s))


def forbidden_reg_refs(s, name):
    """Mentions of a secret register other than the five allowed fields."""
    out = []
    pat = re.compile(r"(?<![A-Za-z0-9_])" + re.escape(name) + r"(?![A-Za-z0-9_])")
    for m in pat.finditer(s):
        if not ALLOWED_REG_AFTER.match(s[m.end():]):
            out.append(m.group(0) + s[m.end():m.end() + 24])
    return out


def iter_tasks(items):
    for t in items or []:
        if not isinstance(t, dict):
            continue
        yield t
        for k in ("block", "rescue", "always"):
            if isinstance(t.get(k), list):
                yield from iter_tasks(t[k])


def module_of(task):
    for k in task:
        if k not in TASK_KEYWORDS:
            return k
    return None


def module_args(task, mod):
    a = {}
    v = task.get(mod)
    if isinstance(v, dict):
        a.update(v)
    if isinstance(task.get("args"), dict):
        a.update(task["args"])
    return a


def walk_keys(node, depth=0):
    if isinstance(node, dict):
        for k, v in node.items():
            yield k, v, depth
            yield from walk_keys(v, depth + 1)
    elif isinstance(node, list):
        for v in node:
            yield from walk_keys(v, depth)


def role_name(entry):
    if isinstance(entry, str):
        return entry
    if isinstance(entry, dict):
        return entry.get("role") or entry.get("name")
    return None


def import_role_of(task):
    for key in ("ansible.builtin.import_role", "import_role", "ansible.builtin.include_role", "include_role"):
        v = task.get(key)
        if isinstance(v, dict):
            return v.get("name")
        if isinstance(v, str):
            return v
    return None


cfg = configparser.ConfigParser(interpolation=None)
cfg.read(ROOT / "ansible.cfg")
default_become = cfg.getboolean("privilege_escalation", "become", fallback=False)

docs = {}
for p in sorted(ROOT.rglob("*")):
    if p.suffix in (".yml", ".yaml") and p.is_file():
        try:
            docs[p] = list(yaml.safe_load_all(p.read_text()))
        except Exception as exc:  # noqa: BLE001
            err(p, "YAML parse failed: %s" % exc)

# Role task files: which roles use task-level become anywhere.
role_tasks = {}  # role -> list of task dicts
for p, ds in docs.items():
    parts = p.relative_to(ROOT).parts
    if len(parts) >= 4 and parts[0] == "roles" and parts[2] in ("tasks", "handlers"):
        for d in ds:
            if isinstance(d, list):
                role_tasks.setdefault(parts[1], []).extend(iter_tasks(d))
roles_with_become = {r for r, ts in role_tasks.items() if any("become" in t and truthy(t["become"]) for t in ts)}

# P3: connection and become pins are set in exactly one place.
for p, ds in docs.items():
    for d in ds:
        for k, _v, depth in walk_keys(d):
            if k in PIN_KEYS and not (p == PIN_FILE and depth == 0):
                err(p, "%s is set outside the top level of %s" % (k, PIN_FILE))

# P2: every file with a top-level play.
play_files = {}
for p, ds in docs.items():
    for d in ds:
        if isinstance(d, list) and any(isinstance(x, dict) and ("hosts" in x or "import_playbook" in x
                                                                  or "ansible.builtin.import_playbook" in x) for x in d):
            play_files[p] = d
for p, plays in sorted(play_files.items()):
    for i, play in enumerate(plays, 1):
        if not isinstance(play, dict):
            err(p, "play %d is not a mapping" % i)
            continue
        imp = play.get("ansible.builtin.import_playbook") or play.get("import_playbook")
        if imp:
            target = (p.parent / imp)
            if not target.is_file():
                err(p, "import_playbook %r does not resolve to a file" % imp)
            continue
        label = play.get("name") or "play %d" % i
        where = "%s: %r" % (p, label)
        used = set()
        task_become = False
        for r in play.get("roles") or []:
            n = role_name(r)
            if n:
                used.add(n)
            if isinstance(r, dict) and "become" in r and truthy(r["become"]):
                task_become = True
        every = list(iter_tasks(play.get("pre_tasks"))) + list(iter_tasks(play.get("tasks"))) \
            + list(iter_tasks(play.get("post_tasks"))) + list(iter_tasks(play.get("handlers")))
        for t in every:
            if "become" in t and truthy(t["become"]):
                task_become = True
            n = import_role_of(t)
            if n:
                used.add(n)
        if used & roles_with_become:
            task_become = True
        play_become = truthy(play["become"]) if "become" in play else default_become
        if not (play_become or task_become):
            continue
        # P1
        if play.get("pre_tasks"):
            err(where, "has pre_tasks before secret_preflight")
            continue
        roles = play.get("roles")
        if roles:
            e = roles[0]
            ok = (isinstance(e, str) and e == PREFLIGHT) or \
                 (isinstance(e, dict) and set(e) == {"role"} and e["role"] == PREFLIGHT)
            if not ok:
                err(where, "first role entry must be a bare %s (no when, tags or other key); got %r" % (PREFLIGHT, e))
            continue
        tasks = play.get("tasks") or []
        if not tasks:
            err(where, "becomes but has no roles or tasks")
            continue
        t = tasks[0]
        mod = next((k for k in t if k in ("ansible.builtin.import_role", "import_role")), None)
        extra = set(t) - {"name", mod} if mod else set(t)
        if not mod or extra or (t[mod] != {"name": PREFLIGHT} and t[mod] != PREFLIGHT):
            err(where, "first task must be a bare import_role of %s (only name and import_role keys); got keys %s"
                % (PREFLIGHT, sorted(t)))

# Every task list: plays, and role task and handler files.
all_task_groups = []
for p, plays in play_files.items():
    for play in plays:
        if isinstance(play, dict):
            all_task_groups.append((p, list(iter_tasks(play.get("pre_tasks"))) + list(iter_tasks(play.get("tasks")))
                                    + list(iter_tasks(play.get("post_tasks"))) + list(iter_tasks(play.get("handlers")))))
for r, ts in role_tasks.items():
    all_task_groups.append((ROOT / "roles" / r, ts))

secret_regs = set()
valid_bws = {}  # file -> occurrences accounted for
for where, ts in all_task_groups:
    for t in ts:
        tname = t.get("name", "<unnamed>")
        mod = module_of(t)
        args = module_args(t, mod) if mod else {}
        # S1: file-content modules
        if mod and short(mod) in WRITE_ARGS:
            for a in WRITE_ARGS[short(mod)]:
                for s in strings(args.get(a)):
                    for m in JINJA_RE.finditer(s):
                        if SECRET_RE.search(m.group(0)):
                            err("%s: task %r" % (where, tname), "secret-named variable in %s %s" % (short(mod), a))
        if mod and short(mod) == "template":
            for s in strings(t.get("vars")):
                if SECRET_RE.search(s):
                    err("%s: task %r" % (where, tname), "secret-named value passed to a template")
        # S2: helper name (folded) only in stdin of a no_log command.
        hits = [s for s in strings(t) if has_helper_name(s)]
        if hits:
            stdin_hits = [s for s in strings(args.get("stdin")) if has_helper_name(s)]
            only_stdin = len(stdin_hits) == len(hits)
            if not (mod and short(mod) == "command" and only_stdin and t.get("no_log") is True):
                err("%s: task %r" % (where, tname),
                    "the bws helper may only appear in stdin of an ansible.builtin.command task with no_log: true")
            else:
                valid_bws[where] = valid_bws.get(where, 0) + len(stdin_hits)
                if t.get("register"):
                    secret_regs.add(t["register"])
            if t.get("environment") is not None:
                err("%s: task %r" % (where, tname), "a secret-bearing task must not set environment")

# S1: environment: anywhere in any YAML (play, block, task, vars).
for p, ds in docs.items():
    for d in ds:
        for k, v, _depth in walk_keys(d):
            if k == "environment" and v is not None:
                for s in strings(v):
                    if SECRET_RE.search(s):
                        err(p, "environment: carries a secret-named key or value (Ansible puts it on the "
                               "remote command line as VAR=value); use stdin")
                        break

# S1: any template file.
for p in sorted(ROOT.rglob("*.j2")):
    for m in JINJA_RE.finditer(p.read_text()):
        if SECRET_RE.search(m.group(0)):
            err(p, "secret-named variable in a template")

# S2: the helper nowhere outside a valid stdin (same folded name match).
for p, ds in docs.items():
    total = sum(1 for d in ds for s in strings(d) if has_helper_name(s))
    ok = 0
    for where, n in valid_bws.items():
        if str(where) == str(p) or str(p).startswith(str(where) + "/"):
            ok += n
    if total > ok:
        err(p, "the bws helper is referenced outside a valid stdin: of a no_log command task")

# S2: lookup('pipe' only in the three restore stdin tasks; never vault-pass.sh.
pipe_sites = []
for where, ts in all_task_groups:
    for t in ts:
        tname = t.get("name", "<unnamed>")
        mod = module_of(t)
        args = module_args(t, mod) if mod else {}
        task_pipe = [s for s in strings(t) if has_pipe_lookup(s)]
        if not task_pipe:
            continue
        stdin_pipe = [s for s in strings(args.get("stdin")) if has_pipe_lookup(s)]
        reg = t.get("register")
        allowed = (
            mod and short(mod) == "command" and t.get("no_log") is True
            and len(stdin_pipe) == len(task_pipe) and reg in ALLOWED_PIPE_REGISTERS
        )
        if not allowed:
            err("%s: task %r" % (where, tname),
                "lookup('pipe' is only allowed in the three restore stdin tasks")
        else:
            pipe_sites.append(reg)
        for s in task_pipe:
            if "vault-pass" in folded(s):
                err("%s: task %r" % (where, tname),
                    "vault-pass.sh must not be used through a pipe lookup")
for p, ds in docs.items():
    for d in ds:
        for s in strings(d):
            if has_pipe_lookup(s) and "vault-pass" in folded(s):
                err(p, "vault-pass.sh must not be used through a pipe lookup")
            if has_pipe_lookup(s):
                # Catch a pipe lookup in vars/defaults/group_vars, not only tasks.
                in_allowed_task = any(
                    has_pipe_lookup(x)
                    for where, ts in all_task_groups
                    for t in ts
                    for x in strings(module_args(t, module_of(t)).get("stdin") if module_of(t) else {})
                    if t.get("register") in ALLOWED_PIPE_REGISTERS and x == s
                )
                if not in_allowed_task:
                    err(p, "lookup('pipe' is only allowed in the three restore stdin tasks")
if set(pipe_sites) != ALLOWED_PIPE_REGISTERS:
    err("restic_restore", "the three restore stdin tasks (restic_restore_list, "
        "restic_restore_stats, restic_restore_run) must each contain a lookup('pipe'; "
        "found registers %s" % sorted(set(pipe_sites)))

# S3: only the five allowed fields of a secret register, in any module.
# set_fact may not be sourced from a secret register at all.
for where, ts in all_task_groups:
    for t in ts:
        tname = t.get("name", "<unnamed>")
        mod = module_of(t)
        args = module_args(t, mod) if mod else {}
        loc = "%s: task %r" % (where, tname)
        if mod and short(mod) == "set_fact":
            blob = " ".join(strings(args))
            for name in secret_regs:
                if re.search(r"\b%s\b" % re.escape(name), blob):
                    err(loc, "set_fact is sourced from secret register %s" % name)
        if mod and short(mod) == "debug":
            for s in list(strings(args.get("var"))) + list(strings(args.get("msg"))) + list(strings(args.get("that"))):
                if re.search(r"\bhostvars\b", s):
                    err(loc, "hostvars in debug")
        for key in ("msg", "that", "fail_msg"):
            for s in list(strings(args.get(key))) + list(strings(t.get(key))):
                if re.search(r"\bhostvars\b", s):
                    err(loc, "hostvars in %s" % key)
        # Any mention of a secret register outside the allowed fields.
        # Skip the secret task's own `register:` key (it is a name, not a use).
        use = dict(t)
        use.pop("register", None)
        for s in strings(use):
            for name in secret_regs:
                refs = forbidden_reg_refs(s, name)
                if not refs:
                    continue
                if mod and short(mod) == "debug" and args.get("var") == name:
                    err(loc, "debug var prints the whole register %s" % name)
                else:
                    err(loc, "uses %s other than .rc/.stdout/.stderr" % name)

if errors:
    sys.stderr.write("\n".join(errors) + "\n")
    sys.exit(1)
