#!/usr/bin/env python3
"""Render, validate and stage the minimal cloud-init files for one node.

Standard library only (PyYAML is used for an extra parse check when present).

    render.py render      --node NODE           # .out/NODE/{user-data,network-config}
    render.py validate    --node NODE           # re-check the rendered files
    render.py stage-check --node NODE --mount M # all checks, writes nothing
    render.py stage       --node NODE --mount M # checks again, then writes

Inputs come from the environment (a gitignored .env via `just` is fine):
    HOMELAB_ADMIN_USER       admin login name
    HOMELAB_SSH_PUBKEY_FILE  path to ONE SSH public key (never a private key)
    STAGE_NETWORK=0          stage user-data only

Rendered files live only in the gitignored .out/ (dir 0700, files 0600).
Nothing here prints the user name or key; output lists file names and sizes.
`stage` never leaves copies on the card: a backup of the card's existing
files goes to .out/NODE/card-backup/<time>/ instead, and it refuses a card
whose existing files hold credential-shaped keys (Malis review B2).
"""
from __future__ import annotations

import argparse
import base64
import datetime as _dt
import os
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
OUT_DIR = REPO / ".out"
NODES = ("infrastructure", "core")
FILES = ("user-data", "network-config")

USER_RE = re.compile(r"^[a-z_][a-z0-9_-]{0,30}$")
RESERVED_USERS = {"root", "daemon", "bin", "sys", "sync", "nobody", "pi"}
KEY_TYPES = {
    "ssh-ed25519",
    "sk-ssh-ed25519@openssh.com",
    "ecdsa-sha2-nistp256",
    "ecdsa-sha2-nistp384",
    "ecdsa-sha2-nistp521",
    "sk-ecdsa-sha2-nistp256@openssh.com",
    "ssh-rsa",
}
RSA_MIN_BITS = 3072
ALLOWED_TOP_KEYS = {
    "hostname", "manage_etc_hosts", "enable_ssh", "ssh_pwauth", "disable_root",
    "users", "package_update", "packages",
}
# YAML keys that would put a credential or Wi-Fi key into a rendered file.
SECRET_KEY_RE = re.compile(
    r"^\s*(?:-\s*)?(plain_text_passwd|hashed_passwd|passwd|password|passphrase|wpa_psk|psk|chpasswd|wifis)\s*:",
    re.MULTILINE | re.IGNORECASE,
)
# Words that mark an existing card file as holding a credential. IGNORECASE
# catches PASSWD:/Password:/PSK:. Word boundaries still keep lock_passwd and
# NOPASSWD from matching: "_" and "O" are word characters, so there is no
# boundary before the "passwd" substring (Malis F5). passphrase and wpa_psk
# were added in the R3 widening; the same boundaries leave lock_passwd and
# NOPASSWD alone.
CARD_SECRET_RE = re.compile(
    r"\b(plain_text_passwd|hashed_passwd|passwd|password|passphrase|wpa_psk|psk|chpasswd)\b",
    re.IGNORECASE,
)
PLACEHOLDER_RE = re.compile(r"@[A-Z_]+@|<[a-z][a-z0-9-]*>")


class Refuse(Exception):
    """A check failed; the message never contains user values."""


def die(msg: str) -> None:
    print(f"render.py: {msg}", file=sys.stderr)
    raise SystemExit(1)


# --- inputs -------------------------------------------------------------------

def check_node(node: str) -> str:
    if node not in NODES:
        raise Refuse(f"node must be one of {', '.join(NODES)}")
    return node


def read_admin_user() -> str:
    user = os.environ.get("HOMELAB_ADMIN_USER", "")
    if not user:
        raise Refuse("HOMELAB_ADMIN_USER is not set")
    if not USER_RE.fullmatch(user) or user in RESERVED_USERS:
        raise Refuse("HOMELAB_ADMIN_USER is not a valid, non-reserved login name")
    return user


def _read_ssh_string(blob: bytes, off: int) -> tuple[bytes, int]:
    if off + 4 > len(blob):
        raise Refuse("SSH public key blob is truncated")
    (n,) = struct.unpack(">I", blob[off:off + 4])
    off += 4
    if off + n > len(blob):
        raise Refuse("SSH public key blob is truncated")
    return blob[off:off + n], off + n


def check_public_key(text: str) -> str:
    if "PRIVATE KEY" in text:
        raise Refuse("HOMELAB_SSH_PUBKEY_FILE holds a PRIVATE key; point it at the .pub file")
    lines = [ln.strip() for ln in text.splitlines() if ln.strip() and not ln.lstrip().startswith("#")]
    if len(lines) != 1:
        raise Refuse("HOMELAB_SSH_PUBKEY_FILE must hold exactly one public key line")
    line = lines[0]
    if '"' in line or "\\" in line or any(ord(c) < 0x20 for c in line):
        raise Refuse("public key line contains characters that are not allowed")
    parts = line.split(None, 2)
    if len(parts) < 2 or parts[0] not in KEY_TYPES:
        raise Refuse(f"public key type must be one of: {', '.join(sorted(KEY_TYPES))}")
    try:
        blob = base64.b64decode(parts[1], validate=True)
    except ValueError as exc:
        raise Refuse("public key body is not valid base64") from exc
    inner, off = _read_ssh_string(blob, 0)
    if inner.decode("ascii", "replace") != parts[0]:
        raise Refuse("public key type does not match the key body")
    if parts[0] == "ssh-rsa":
        _e, off = _read_ssh_string(blob, off)
        n, off = _read_ssh_string(blob, off)
        bits = len(n.lstrip(b"\x00")) * 8
        if bits < RSA_MIN_BITS:
            raise Refuse(f"RSA keys must be at least {RSA_MIN_BITS} bits")
    return line


def read_public_key() -> str:
    path = os.environ.get("HOMELAB_SSH_PUBKEY_FILE", "")
    if not path:
        raise Refuse("HOMELAB_SSH_PUBKEY_FILE is not set")
    p = Path(path).expanduser()
    if not p.is_file():
        raise Refuse("HOMELAB_SSH_PUBKEY_FILE does not point to a file")
    return check_public_key(p.read_text(encoding="utf-8", errors="replace"))


# --- render and validate ----------------------------------------------------

def render_text(node: str, user: str, key: str) -> str:
    tmpl = (HERE / "user-data.tmpl").read_text(encoding="utf-8")
    return tmpl.replace("@NODE@", node).replace("@ADMIN_USER@", user).replace("@SSH_PUBLIC_KEY@", key)


def network_text() -> str:
    return (HERE / "network-config.tmpl").read_text(encoding="utf-8")


def _yaml_load(text: str):
    try:
        import yaml  # type: ignore
    except ImportError:
        return None, None
    try:
        return yaml.safe_load(text), None
    except yaml.YAMLError as exc:
        mark = getattr(exc, "problem_mark", None)
        where = f" (line {mark.line + 1})" if mark else ""
        return None, f"YAML does not parse{where}"


def validate_user_data(text: str, node: str, user: str) -> list[str]:
    errs: list[str] = []
    if not text.startswith("#cloud-config\n"):
        errs.append("first line must be #cloud-config")
    if PLACEHOLDER_RE.search(text):
        errs.append("a placeholder was left unfilled")
    for m in SECRET_KEY_RE.finditer(text):
        errs.append(f"forbidden key '{m.group(1)}'")
    top = set(re.findall(r"^([A-Za-z_][A-Za-z0-9_]*)\s*:", text, re.MULTILINE))
    for k in sorted(top - ALLOWED_TOP_KEYS):
        errs.append(f"unexpected top-level key '{k}' (the minimal file allows only {sorted(ALLOWED_TOP_KEYS)})")
    if re.findall(r"^hostname:\s*(\S+)\s*$", text, re.MULTILINE) != [node]:
        errs.append("hostname does not match the node")
    if re.findall(r"^\s+-\s+name:\s*(\S+)\s*$", text, re.MULTILINE) != [user]:
        errs.append("users must list exactly the admin user")
    data, yerr = _yaml_load(text)
    if yerr:
        errs.append(yerr)
    elif data is not None:
        users = data.get("users") if isinstance(data, dict) else None
        if not (isinstance(users, list) and len(users) == 1 and isinstance(users[0], dict)):
            errs.append("users must be a list with one entry")
        else:
            u = users[0]
            if u.get("lock_passwd") is not True:
                errs.append("the admin user must have lock_passwd: true")
            keys = u.get("ssh_authorized_keys")
            if not (isinstance(keys, list) and len(keys) == 1):
                errs.append("the admin user must have exactly one SSH key")
            else:
                try:
                    check_public_key(str(keys[0]))
                except Refuse as exc:
                    errs.append(str(exc))
        if data.get("ssh_pwauth") is not False:
            errs.append("ssh_pwauth must be false")
    return errs


def validate_network(text: str) -> list[str]:
    errs: list[str] = []
    for m in CARD_SECRET_RE.finditer(text):
        errs.append(f"forbidden word '{m.group(1)}'")
    if re.search(r"^\s*wifis\s*:", text, re.MULTILINE):
        errs.append("network-config must not contain a wifis block")
    data, yerr = _yaml_load(text)
    if yerr:
        errs.append(yerr)
    elif data is not None:
        net = data.get("network") if isinstance(data, dict) else None
        if not isinstance(net, dict) or net.get("version") != 2:
            errs.append("network-config must be netplan version 2")
    return errs


def card_file_findings(text: str) -> list[str]:
    """Line numbers and words only; never the values."""
    found = []
    for i, line in enumerate(text.splitlines(), 1):
        for m in CARD_SECRET_RE.finditer(line):
            found.append(f"line {i}: '{m.group(1)}'")
    return found


def _schema_check(path: Path) -> None:
    exe = shutil.which("cloud-init")
    if not exe:
        print("note: cloud-init not installed here; schema check skipped", file=sys.stderr)
        return
    res = subprocess.run([exe, "schema", "--config-file", str(path)],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    if res.returncode != 0:
        raise Refuse(f"`cloud-init schema` rejected {path.name}; run it by hand to see why")


def _write_private(path: Path, data: str) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(data)
    os.chmod(path, 0o600)


def _private_dir(path: Path) -> None:
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path, 0o700)


def node_out(node: str) -> Path:
    return OUT_DIR / node


def cmd_render(node: str) -> None:
    user = read_admin_user()
    key = read_public_key()
    ud = render_text(node, user, key)
    nc = network_text()
    errs = validate_user_data(ud, node, user) + validate_network(nc)
    if errs:
        raise Refuse("rendered files failed validation: " + "; ".join(errs))
    _private_dir(OUT_DIR)
    out = node_out(node)
    _private_dir(out)
    _write_private(out / "user-data", ud)
    _write_private(out / "network-config", nc)
    _schema_check(out / "user-data")
    for name in FILES:
        print(f"rendered .out/{node}/{name} ({(out / name).stat().st_size} bytes)")


def cmd_validate(node: str) -> None:
    out = node_out(node)
    for name in FILES:
        if not (out / name).is_file():
            raise Refuse(f".out/{node}/{name} is missing; run `just render {node}` first")
    user = read_admin_user()
    errs = validate_user_data((out / "user-data").read_text(encoding="utf-8"), node, user)
    errs += validate_network((out / "network-config").read_text(encoding="utf-8"))
    if errs:
        raise Refuse(f".out/{node} failed validation: " + "; ".join(errs))
    print(f".out/{node}: ok")


def stage_names() -> tuple[str, ...]:
    return ("user-data",) if os.environ.get("STAGE_NETWORK", "1") == "0" else FILES


def cmd_stage_check(node: str, mount: str) -> Path:
    cmd_validate(node)
    m = Path(mount).expanduser().resolve()
    if not m.is_dir() or not os.path.ismount(str(m)):
        raise Refuse("the mount argument is not a mounted filesystem")
    for marker in ("cmdline.txt", "config.txt"):
        if not (m / marker).is_file():
            raise Refuse(f"no {marker} at the mount: this is not a Raspberry Pi boot partition")
    if not (m / "user-data").is_file():
        raise Refuse("no user-data on the card: flash it with Raspberry Pi Imager (Trixie, cloud-init) first")
    problems = []
    for name in FILES:
        p = m / name
        if p.is_file():
            hits = card_file_findings(p.read_text(encoding="utf-8", errors="replace"))
            problems += [f"{name} {h}" for h in hits]
    if problems:
        raise Refuse(
            "the card's existing files hold credential-shaped entries ("
            + ", ".join(problems)
            + "). Reflash without a password or Wi-Fi in Imager, or remove them yourself; nothing was written."
        )
    print(f"stage-check: ok ({', '.join(stage_names())} -> boot partition)")
    return m


def cmd_stage(node: str, mount: str) -> None:
    m = cmd_stage_check(node, mount)
    names = stage_names()
    stamp = _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    backup = node_out(node) / "card-backup" / stamp
    existing = [n for n in FILES if (m / n).is_file()]
    if existing:
        _private_dir(backup.parent)
        _private_dir(backup)
        for n in existing:
            _write_private(backup / n, (m / n).read_text(encoding="utf-8", errors="replace"))
        print(f"backed up {', '.join(existing)} to .out/{node}/card-backup/{stamp}/")
    out = node_out(node)
    for n in names:
        data = (out / n).read_bytes()
        with open(m / n, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        print(f"wrote {n} ({len(data)} bytes)")
    os.sync()
    print("synced; unmount the card before removing it")


def main(argv: list[str] | None = None) -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("command", choices=["render", "validate", "stage-check", "stage"])
    ap.add_argument("--node", required=True)
    ap.add_argument("--mount")
    a = ap.parse_args(argv)
    try:
        node = check_node(a.node)
        if a.command in ("stage-check", "stage") and not a.mount:
            raise Refuse("--mount is required")
        if a.command == "render":
            cmd_render(node)
        elif a.command == "validate":
            cmd_validate(node)
        elif a.command == "stage-check":
            cmd_stage_check(node, a.mount)
        else:
            cmd_stage(node, a.mount)
    except Refuse as exc:
        die(str(exc))


if __name__ == "__main__":
    main()
