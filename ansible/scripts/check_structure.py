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
      and bare vars are banned in any templated string (including copy
      content and vars | to_json).
  S2  lookup/query/q of pipe is allowed only in the three restore stdin
      tasks. env is allowed only for the literal ANSIBLE_DEBUG; file is
      allowed only for the existing public-key and earlier-dropins.sh
      uses. The first argument of lookup/query/q must be a plain allowed
      literal (pipe, env, file, or config, with or without the
      ansible.builtin/legacy prefix). Collection-prefixed and split names
      are refused.
  B1  the path pattern in restic_restore must end with \\Z, the
      clean_path filter file must exist, and loops/--include must use
      the cleaned lists.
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
LOOKUP_OPEN_RE = re.compile(
    r"(?:lookup|query|(?<![A-Za-z0-9_])q)\(\s*",
    re.I,
)
ALLOWED_LOOKUP_PLUGINS = {
    "pipe": "pipe",
    "ansible.builtin.pipe": "pipe",
    "ansible.legacy.pipe": "pipe",
    "env": "env",
    "ansible.builtin.env": "env",
    "ansible.legacy.env": "env",
    "file": "file",
    "ansible.builtin.file": "file",
    "ansible.legacy.file": "file",
    "config": "config",
    "ansible.builtin.config": "config",
    "ansible.legacy.config": "config",
}
HOSTVARS_RE = re.compile(r"(?<![A-Za-z0-9_])hostvars(?![A-Za-z0-9_])")
BARE_VARS_RE = re.compile(r"(?<![A-Za-z0-9_])vars(?![A-Za-z0-9_])")
RAW_PATH_LIST_RE = re.compile(
    r"(?<![A-Za-z0-9_])(restic_restore_paths|restic_hard_excludes)(?![A-Za-z0-9_])"
)
ALLOWED_PIPE_REGISTERS = frozenset({
    "restic_restore_list", "restic_restore_stats", "restic_restore_run",
})
# Direct fields: rc and stdout only. stderr, invocation and to_json are not listed.
# .results: only the rc projection, or the exact filtered stdout_lines expression
# used by the single "Show filtered restic stdout" debug. Never a loop source.
FILTERED_STDOUT_RESULTS = (
    r"\.results\s*\|\s*map\(\s*attribute\s*=\s*'stdout_lines'\s*\)"
    r"\s*\|\s*flatten\s*\|\s*reject\(\s*'search'\s*,\s*"
    r"'\(\?i\)\(s3:\|b2:\|rest:\|sftp:\|://\|repository\)'\s*\)"
    r"\s*\|\s*list"
)
ALLOWED_REG_AFTER = re.compile(
    r"^\.(?:rc|stdout|stdout_lines)\b"
    r"|^\['(?:rc|stdout|stdout_lines)'\]"
    r'|^\["(?:rc|stdout|stdout_lines)"\]'
    r"|^\.results\s*\|\s*map\(\s*attribute\s*=\s*['\"]rc['\"]\s*\)"
    r"|^" + FILTERED_STDOUT_RESULTS
)


def folded(s):
    return HELPER_FOLD_RE.sub("", s.lower())


def has_helper_name(s):
    return bool(HELPER_NAME_RE.search(folded(s)))


def helper_hits(s):
    return HELPER_NAME_RE.findall(folded(s))


def lookup_hits(s):
    """Yield (kind, rest_after_first_arg) for each lookup/query/q.

    kind is pipe, env, file, config, or 'disallowed'. The first argument
    must be a plain quoted literal on the allowlist; collection-prefixed
    or split names are refused.
    """
    if not s:
        return
    for m in LOOKUP_OPEN_RE.finditer(s):
        rest = s[m.end():]
        am = re.match(r"(['\"])([^'\"]+)\1", rest)
        if not am:
            yield "disallowed", rest
            continue
        kind = ALLOWED_LOOKUP_PLUGINS.get(am.group(2).lower())
        if kind is None:
            yield "disallowed", rest
            continue
        yield kind, rest[am.end():]


def has_pipe_lookup(s):
    return any(kind == "pipe" for kind, _ in lookup_hits(s))


def has_hostvars(s):
    return bool(s) and bool(HOSTVARS_RE.search(s))


def has_bare_vars_in_jinja(s):
    if not s:
        return False
    for a, b in JINJA_RE.findall(s):
        if BARE_VARS_RE.search(a or b or ""):
            return True
    return False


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

# S2: env, file and password through lookup/query/q.
# env is allowed only for the literal ANSIBLE_DEBUG; file only for the
# existing public-key and earlier-dropins.sh uses; password is never allowed.
for pth, ds in docs.items():
    for d in ds:
        for s in strings(d):
            for kind, rest in lookup_hits(s):
                if kind == "disallowed":
                    err(pth, "lookup/query first argument must be an allowed literal")
                elif kind == "pipe":
                    continue  # already handled above
                elif kind == "config":
                    continue
                elif kind == "env":
                    if not re.match(r"\s*,\s*(['\"])ANSIBLE_DEBUG\1", rest):
                        err(pth, "lookup('env' is only allowed for the literal ANSIBLE_DEBUG")
                elif kind == "file":
                    ok_file = (
                        re.match(r"\s*,\s*(['\"])earlier-dropins\.sh\1", rest)
                        or re.match(r"\s*,\s*ssh_public_key_file\b", rest)
                    )
                    if not ok_file:
                        err(pth, "lookup('file' is only allowed for the public-key and earlier-dropins.sh uses")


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

# S3: hostvars in any YAML string; bare vars only inside Jinja ({{ }} / {% %}).
# YAML keys such as vars: / host_vars / group_vars are not scanned as strings.
for pth, ds in docs.items():
    for d in ds:
        for s in strings(d):
            if has_hostvars(s):
                err(pth, "hostvars in a templated string")
            if has_bare_vars_in_jinja(s):
                err(pth, "bare vars is banned in Jinja")

# B1: path pattern, filter file, cleaned lists, ancestor check.
role_root = ROOT / "roles" / "restic_restore"
filt = role_root / "filter_plugins" / "clean_path.py"
anc = role_root / "files" / "check-ancestors.sh"
main_yml = role_root / "tasks" / "main.yml"
restore_yml = role_root / "tasks" / "restore.yml"
if not filt.is_file():
    err("restic_restore", "filter file is missing")
elif "def restic_restore_clean_path" not in filt.read_text():
    err("restic_restore", "filter file does not define restic_restore_clean_path")
if not anc.is_file():
    err("restic_restore", "ancestor check script is missing")
main_text = main_yml.read_text() if main_yml.is_file() else ""
restore_text = restore_yml.read_text() if restore_yml.is_file() else ""
pm = re.search(r"reject\('match', '(\^/srv[^']+)'\)", main_text)
if not pm:
    err("restic_restore", "path pattern is missing")
elif not pm.group(1).endswith("\\Z"):
    err("restic_restore", "path pattern must end with \\Z")
if "map('restic_restore_clean_path')" not in main_text:
    err("restic_restore", "set_fact must map paths through restic_restore_clean_path")
if "src: check-ancestors.sh" not in main_text or "restic_restore_ancestor_check" not in main_text:
    err("restic_restore", "ancestor check must be copied and removed like the wrapper")
if "restic_restore_ancestor_check" not in restore_text:
    err("restic_restore", "restore must run the ancestor check on each cleaned path")


def raw_path_allowed(s):
    if "reject('match'" in s:
        return True
    if "map('restic_restore_clean_path')" in s:
        return True
    if re.search(r"(restic_restore_paths|restic_hard_excludes)\s*\|\s*length", s):
        return True
    return False


def walk_raw_paths(obj, in_fail, where):
    if isinstance(obj, dict):
        for k, v in obj.items():
            walk_raw_paths(v, in_fail or k == "fail_msg", where)
    elif isinstance(obj, list):
        for x in obj:
            walk_raw_paths(x, in_fail, where)
    elif isinstance(obj, str):
        if RAW_PATH_LIST_RE.search(obj) and not raw_path_allowed(obj) and not in_fail:
            err(where, "cleaned list is required")


for pth, ds in docs.items():
    if "restic_restore" not in pth.as_posix():
        continue
    for d in ds:
        walk_raw_paths(d, False, pth)

# Docker hold and ancestor-script structure (Malis follow-up on f06d362).
docker_tasks = ROOT / "roles" / "docker_engine" / "tasks" / "main.yml"
docker_defaults = ROOT / "roles" / "docker_engine" / "defaults" / "main.yml"
docker_text = docker_tasks.read_text() if docker_tasks.is_file() else ""
docker_def = docker_defaults.read_text() if docker_defaults.is_file() else ""
if "is match('^[1-9][0-9]*\\Z')" not in docker_text:
    err("docker_engine", "integer assert is missing")
if "already on a newer major than docker_engine_major" not in docker_text:
    err("docker_engine", "above-major assert is missing")
if not re.search(
    r"(?m)^docker_engine_pin_file: /etc/apt/preferences\.d/docker-ce-major$",
    docker_def,
):
    err("docker_engine", "pin-file dest name must be exactly /etc/apt/preferences.d/docker-ce-major")
if 'dest: "{{ docker_engine_pin_file }}"' not in docker_text:
    err("docker_engine", "pin task dest must be {{ docker_engine_pin_file }}")

restore_text = restore_yml.read_text() if restore_yml.is_file() else ""
# Ancestor assert must require rc == 0 and stdout ok, together
# (a later restic-success assert also uses item.rc == 0).
if "item.rc == 0" not in restore_text or not re.search(
    r"item\.rc == 0\n\s+- item\.stdout \| trim == 'ok'", restore_text
):
    err("restic_restore", "ancestor assert must check rc")
if "item.stdout | trim == 'ok'" not in restore_text:
    err("restic_restore", "ancestor assert must require stdout ok")

# always: must remove the ancestor check (and the wrapper).
always_m = re.search(r"(?ms)^  always:\n(.*)\Z", main_text)
always_blob = always_m.group(1) if always_m else ""
if "restic_restore_ancestor_check" not in always_blob:
    err("restic_restore", "always: must remove check-ancestors.sh")
if "restic_restore_wrapper" not in always_blob:
    err("restic_restore", "always: must remove the stdin wrapper")

# Script copy modes must not be world-writable (restic-stdin.sh, check-ancestors.sh).
SCRIPT_SRCS = frozenset({"restic-stdin.sh", "check-ancestors.sh"})


def copy_mode_world_writable(task):
    if not isinstance(task, dict):
        return
    mod = module_of(task)
    if not (mod and short(mod) == "copy"):
        return
    args = module_args(task, mod)
    src = args.get("src")
    if src not in SCRIPT_SRCS:
        return
    mode = str(args.get("mode") or "")
    try:
        world_write = bool(int(mode, 8) & 0o002)
    except ValueError:
        world_write = True
    if world_write or not mode:
        err("restic_restore", "script copy mode must not be world-writable")


for pth, ds in docs.items():
    if "restic_restore" not in getattr(pth, "as_posix", lambda: str(pth))():
        continue
    for d in ds:
        for task in iter_tasks(d if isinstance(d, list) else [d]):
            copy_mode_world_writable(task)

# Parent include is allowed only when under-include hard excludes are
# passed as --exclude from the cleaned used-exclude list. An include that
# is, or sits inside, a hard exclude is still refused.
if "restic_restore_excludes_used_clean" not in main_text:
    err("restic_restore", "must compute restic_restore_excludes_used_clean")
if "select('match', '^' ~ (item | regex_escape) ~ '(/|$)')" not in main_text:
    err("restic_restore", "must refuse an include that is or sits inside a hard exclude")

# B2: one argv per include in a set_fact; the command uses that fact
# unchanged. restic refuses --include and --exclude together, so the
# role uses snapshot:subfolder plus relative --exclude only.
EXCLUDE_MAP = (
    "restic_hard_excludes_clean | select('match', '^' ~ (item | regex_escape) ~ '/') "
    "| map('regex_replace', '^' ~ (item | regex_escape), '--exclude=') | list"
)
EXCLUDE_ASSERT = (
    "restic_hard_excludes_clean | select('match', '^' ~ (item.path | regex_escape) ~ '/') "
    "| map('regex_replace', '^' ~ (item.path | regex_escape), '--exclude=') "
    "| list | difference(item.argv)"
)
if EXCLUDE_MAP not in restore_text:
    err("restic_restore", "argv must add excludes from the hard-exclude list")
if EXCLUDE_ASSERT not in restore_text:
    err("restic_restore", "must assert every required exclude appears in the argv")
if '{{ item.argv }}' not in restore_text or not re.search(
    r'argv:\s*"\{\{\s*item\.argv\s*\}\}"', restore_text
):
    err("restic_restore", "restore command must use item.argv unchanged")
if 'loop: "{{ restic_restore_commands }}"' not in restore_text:
    err("restic_restore", "restore must loop restic_restore_commands unchanged")
if re.search(r'loop:\s*"\{\{\s*restic_restore_commands\s*\[', restore_text):
    err("restic_restore", "restore must loop restic_restore_commands unchanged")
if re.search(r"""(?:--include=|['\"]--include['\"]|map\([^\n]*'--include=')""", restore_text):
    err("restic_restore", "restore must not pass --include")

COUNT_ASSERT = (
    "restic_restore_commands | length == restic_restore_paths_clean | length"
)
PATHS_ASSERT = (
    "restic_restore_commands | map(attribute='path') | list == restic_restore_paths_clean"
)
if COUNT_ASSERT not in restore_text or PATHS_ASSERT not in restore_text:
    err("restic_restore", "must assert one argv per include")


# Route A: normal install is present; latest only when docker_engine_upgrade.
if "docker_engine_upgrade: false" not in docker_def:
    err("docker_engine", "docker_engine_upgrade must default to false")
if not re.search(
    r"state:\s*present\n(?:.*\n){0,8}\s*when:\s*not \(docker_engine_upgrade \| bool\)",
    docker_text,
):
    err("docker_engine", "normal install must be state: present unless upgrading")
if not re.search(
    r"state:\s*latest\n(?:.*\n){0,8}\s*when:\s*docker_engine_upgrade \| bool",
    docker_text,
):
    err("docker_engine", "upgrade install must be state: latest only when upgrading")
upg_path = ROOT / "playbooks" / "upgrade-docker.yml"
upg_text = upg_path.read_text() if upg_path.is_file() else ""
if "docker_engine_upgrade: true" not in upg_text:
    err("upgrade-docker.yml", "must set docker_engine_upgrade: true")
for name in ("playbooks/docker.yml", "playbooks/base.yml", "site.yml"):
    pth = ROOT / name
    txt = pth.read_text() if pth.is_file() else ""
    if "docker_engine_upgrade: true" in txt:
        err(name, "must not enable docker_engine_upgrade")


# The count assert must be unconditional, and must sit before the restore command.
def _restore_tasks():
    out = []
    for pth, ds in docs.items():
        if not pth.as_posix().endswith("restic_restore/tasks/restore.yml"):
            continue
        for d in ds:
            out.extend(iter_tasks(d if isinstance(d, list) else [d]))
    return out

_rt = _restore_tasks()
_count_i = _restore_i = None
for i, task in enumerate(_rt):
    name = task.get("name", "")
    if name == "Assert one restic argv per include, in the same order":
        _count_i = i
        if "when" in task:
            err("restic_restore", "one-argv-per-include assert must be unconditional")
    if name == "Restore (dry run lists what would change; a real run writes to disk)":
        _restore_i = i
if _count_i is None:
    err("restic_restore", "must assert one argv per include")
elif _restore_i is not None and _count_i > _restore_i:
    err("restic_restore", "one-argv-per-include assert must run before the restore command")


# Exact pin filename also in the copy dest if someone inlines it, and
# above-major assert must be the real comparison, unconditional, and
# before the pin rewrite. docker_engine_upgrade: true only in the upgrade playbook.
ABOVE = (
    "docker_ce_installed.rc != 0 or docker_ce_installed.stdout | trim | length == 0 or "
    "(docker_ce_installed.stdout | trim | regex_replace('^[0-9]+:', '')).split('.')[0] | int "
    "<= docker_engine_major | int"
)

def _docker_tasks():
    out = []
    for pth, ds in docs.items():
        if not pth.as_posix().endswith("roles/docker_engine/tasks/main.yml"):
            continue
        for d in ds:
            if isinstance(d, list):
                out.extend(iter_tasks(d))
    return out

_dt = _docker_tasks()
_above_i = _pin_i = None
for i, task in enumerate(_dt):
    name = task.get("name", "")
    if name == "Assert the installed docker-ce major is not above docker_engine_major":
        _above_i = i
        if "when" in task:
            err("docker_engine", "above-major assert must be unconditional")
        conds = task.get("ansible.builtin.assert", {}).get("that", [])
        if isinstance(conds, str):
            conds = [conds]
        joined = " ".join(str(c) for c in conds)
        if ABOVE not in joined or " or true" in joined.lower():
            err("docker_engine", "above-major assert is missing or neutered")
    if name == "Write the Docker Engine major hold (rewritten every run)":
        _pin_i = i
        dest = task.get("ansible.builtin.copy", {}).get("dest")
        if dest != "{{ docker_engine_pin_file }}":
            err("docker_engine", "pin task dest must be {{ docker_engine_pin_file }}")
if _above_i is None:
    err("docker_engine", "above-major assert is missing")
elif _pin_i is not None and _above_i > _pin_i:
    err("docker_engine", "above-major assert must run before the pin rewrite")

# docker_engine_upgrade enabled only in playbooks/upgrade-docker.yml.
_upgrade_files = [pth for pth in ROOT.rglob("*") if pth.is_file()]
_jf = ROOT.parent / "justfile"
if _jf.is_file():
    _upgrade_files.append(_jf)
for pth in _upgrade_files:
    if pth.suffix not in {".yml", ".yaml", ".cfg"} and pth.name != "justfile":
        continue
    if "scripts" in pth.parts and pth.name.startswith("check"):
        continue
    try:
        rel = pth.relative_to(ROOT).as_posix()
    except ValueError:
        rel = pth.name
    text = pth.read_text(errors="replace")
    for n, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        if "docker_engine_upgrade" not in line:
            continue
        if rel == "playbooks/upgrade-docker.yml" and "docker_engine_upgrade: true" in line:
            continue
        if rel == "roles/docker_engine/defaults/main.yml" and "docker_engine_upgrade: false" in line:
            continue
        if rel == "roles/docker_engine/tasks/main.yml" and "when:" in line:
            continue
        if re.search(r"docker_engine_upgrade\s*[:=]\s*true", line) or "-e" in line and "docker_engine_upgrade" in line:
            err(rel, "docker_engine_upgrade may be true only in playbooks/upgrade-docker.yml")


# Low-severity mutation gaps (Malis review of 3316528, appendix):
# neutered exclude assert, target/subfolder drift, --overwrite never,
# --no-lock, pin-file mode, first-stanza rootless-extras.

def _restore_tasks():
    pth = ROOT / "roles" / "restic_restore" / "tasks" / "restore.yml"
    if not pth.is_file():
        return []
    data = yaml.safe_load(pth.read_text())
    if not isinstance(data, list):
        return []
    return list(iter_tasks(data))

_EXCL_NAME = "Assert every required exclude for each include appears in its argv"
_excl = [t for t in _restore_tasks() if t.get("name") == _EXCL_NAME]
if not _excl:
    err("restic_restore", "exclude assert task is missing")
else:
    task = _excl[0]
    if "when" in task:
        err("restic_restore", "exclude assert must be unconditional")
    conds = (task.get("ansible.builtin.assert") or {}).get("that", [])
    if isinstance(conds, str):
        conds = [conds]
    joined = "\n".join(str(c) for c in conds)
    if " or true" in joined.lower():
        err("restic_restore", "exclude assert is neutered")
    if not any(EXCLUDE_ASSERT in str(c) and str(c).rstrip().endswith("| length == 0") for c in conds):
        err("restic_restore", "exclude assert must fail when a required exclude is missing")
    for needle, msg in (
        ("item.argv[2] == (restic_restore_snapshot ~ ':' ~ item.path)",
         "exclude assert must require snapshot:subfolder equal to the include path"),
        ("item.argv[3] == '--target'",
         "exclude assert must require argv --target"),
        ("item.argv[4] == item.path",
         "exclude assert must require --target equal to the include path"),
        ("item.argv | select('match', '^--include') | list | length == 0",
         "exclude assert must reject --include"),
    ):
        if needle not in joined:
            err("restic_restore", msg)

_build = [t for t in _restore_tasks() if t.get("name") == "Build one restic argv per include"]
_argv_blob = ""
if _build:
    _argv_blob = "\n".join(strings(_build[0]))
if "'--target', item," not in _argv_blob:
    err("restic_restore", "built argv must set --target to the include path")
if "restic_restore_snapshot ~ ':' ~ item" not in _argv_blob:
    err("restic_restore", "built argv must use snapshot:subfolder for the include path")
if "'--overwrite', 'never'" not in _argv_blob:
    err("restic_restore", "built argv must pass --overwrite never")
if "'--no-lock'" not in _argv_blob:
    err("restic_restore", "built argv must pass --no-lock")

for task in _docker_tasks():
    if task.get("name") != "Write the Docker Engine major hold (rewritten every run)":
        continue
    copy = task.get("ansible.builtin.copy") or {}
    if str(copy.get("mode")) != "0644":
        err("docker_engine", "pin copy mode must be 0644")
    content = str(copy.get("content") or "")
    stanzas = re.findall(r"(?m)^Package:.*$", content)
    if not stanzas or "docker-ce-rootless-extras" not in stanzas[0]:
        err("docker_engine", "first pin stanza must name docker-ce-rootless-extras")
    if len(stanzas) < 2 or any("docker-ce-rootless-extras" not in s for s in stanzas):
        err("docker_engine", "every pin stanza must name docker-ce-rootless-extras")


# Non-blocking items from Malis's review of 18675c7.

_STDOUT_NAME = "Show filtered restic stdout"
_STDOUT_MSG = (
    "{{ restic_restore_run.results | map(attribute='stdout_lines') | flatten "
    "| reject('search', '(?i)(s3:|b2:|rest:|sftp:|://|repository)') | list }}"
)
_rt = _restore_tasks()
_stdout_tasks = [t for t in _rt if t.get("name") == _STDOUT_NAME]
if len(_stdout_tasks) != 1:
    err("restic_restore", "exactly one filtered stdout debug is required")
else:
    st = _stdout_tasks[0]
    if "loop" in st:
        err("restic_restore", "filtered stdout debug must not loop")
    if st.get("no_log") is True:
        err("restic_restore", "filtered stdout debug must not be no_log")
    dbg = st.get("ansible.builtin.debug") or {}
    if dbg.get("msg") != _STDOUT_MSG:
        err("restic_restore", "filtered stdout debug must use the pinned stdout_lines filter")

# The filtered projection may appear only in that one debug task.
_filtered_hits = 0
for tsk in _rt:
    for s in strings(tsk):
        if re.search(FILTERED_STDOUT_RESULTS, s):
            if tsk.get("name") != _STDOUT_NAME:
                err("restic_restore", "filtered stdout projection is only allowed in the filtered stdout debug")
            _filtered_hits += 1
if _stdout_tasks and _filtered_hits == 0:
    err("restic_restore", "filtered stdout debug must use the pinned stdout_lines filter")

_SUCCESS_NAME = "Assert restic succeeded"
_RESTORE_NAME = "Restore (dry run lists what would change; a real run writes to disk)"
_SUCCESS_COND = (
    "restic_restore_run.results | map(attribute='rc') | reject('equalto', 0) | list | length == 0"
)
_names = [t.get("name") for t in _rt]
_succ = [t for t in _rt if t.get("name") == _SUCCESS_NAME]
if len(_succ) != 1:
    err("restic_restore", "success assert is missing")
else:
    task = _succ[0]
    if "when" in task:
        err("restic_restore", "success assert must be unconditional")
    if "ignore_errors" in task:
        err("restic_restore", "success assert must not set ignore_errors")
    if "failed_when" in task:
        err("restic_restore", "success assert must not set failed_when")
    if "loop" in task:
        err("restic_restore", "success assert must not loop")
    conds = (task.get("ansible.builtin.assert") or {}).get("that", [])
    if isinstance(conds, str):
        conds = [conds]
    if not any(str(c).strip() == _SUCCESS_COND for c in conds):
        err("restic_restore", "success assert must end in | length == 0 over the non-zero rc list")
    if _RESTORE_NAME in _names and _names.index(_SUCCESS_NAME) < _names.index(_RESTORE_NAME):
        err("restic_restore", "success assert must come after the restore")

if _excl:
    task = _excl[0]
    if task.get("loop") != "{{ restic_restore_commands }}":
        err("restic_restore", "exclude assert must loop restic_restore_commands unchanged")
    if "ignore_errors" in task:
        err("restic_restore", "exclude assert must not set ignore_errors")
    if "failed_when" in task:
        err("restic_restore", "exclude assert must not set failed_when")

# --overwrite never and --no-lock must be literals in the unconditional base
# argv, before the dry-run branch, with no toggle.
_base = ""
if _build:
    blob = "\n".join(strings(_build[0]))
    m = re.search(r"'argv':\s*\[(.*?)\]\s*\+\s*\(", blob, re.S)
    if m:
        _base = m.group(1)
if "'--overwrite', 'never'" not in _base:
    err("restic_restore", "base argv must contain the literal --overwrite never")
if "'--no-lock'" not in _base:
    err("restic_restore", "base argv must contain the literal --no-lock")

if errors:
    sys.stderr.write("\n".join(errors) + "\n")
    sys.exit(1)
