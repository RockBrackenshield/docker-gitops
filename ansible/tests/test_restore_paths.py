#!/usr/bin/env python3
"""B1 regression tests for restic_restore path guards. Stdlib only.

Run from the repo root (check.sh does). Reads the path pattern from the
role file rather than duplicating it. Covers Go filepath.Clean cases,
the listed bypasses, parent/child overlap, and every group_vars default.
"""
from __future__ import annotations

import importlib.util
import os
import re
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ROLE = REPO / "ansible/roles/restic_restore"
GV = REPO / "ansible/inventory/group_vars"


def role_pattern() -> str:
    text = (ROLE / "tasks/main.yml").read_text()
    m = re.search(r"reject\('match', '(\^/srv[^']+)'\)", text)
    if not m:
        raise AssertionError("path pattern not found in main.yml")
    return m.group(1)


def load_filter():
    path = ROLE / "filter_plugins/clean_path.py"
    if not path.is_file():
        raise AssertionError("filter file missing: %s" % path)
    spec = importlib.util.spec_from_file_location("clean_path", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.restic_restore_clean_path


def yaml_scalar_list(path: Path, key: str) -> list[str]:
    """Read a simple YAML list of scalars under key, stdlib only."""
    lines = path.read_text().splitlines()
    out: list[str] = []
    in_block = False
    for line in lines:
        if re.match(r"^%s:\s*$" % re.escape(key), line):
            in_block = True
            continue
        if not in_block:
            continue
        if line.startswith("#"):
            continue
        m = re.match(r"^  - (/srv/\S+)\s*$", line)
        if m:
            out.append(m.group(1))
            continue
        if line.startswith("  "):
            continue
        break
    return out


def overlaps(path: str, others: list[str]) -> bool:
    return any(path == e or path.startswith(e + "/") or e.startswith(path + "/") for e in others)


def include_inside_exclude(path: str, excludes: list[str]) -> bool:
    return any(path == e or path.startswith(e + "/") for e in excludes)


def excludes_beneath(path: str, excludes: list[str]) -> list[str]:
    return [e for e in excludes if e.startswith(path + "/")]


def parent_include_allowed(path: str, excludes: list[str], used_excludes: list[str]) -> bool:
    if include_inside_exclude(path, excludes):
        return False
    return all(e in used_excludes for e in excludes_beneath(path, excludes))


def relative_excludes(path: str, excludes: list[str]) -> list[str]:
    return ["--exclude=" + e[len(path):] for e in excludes_beneath(path, excludes)]


# The four bypasses Malis listed for B1, plus /srv/./ which Cleans to /srv.
B1_EVASIONS = [
    "/srv/homelab/./tailscale/state",
    "/srv/homelab//tailscale/state",
    "/srv/.",
    "/srv/./",
]


class RestorePaths(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pattern = role_pattern()
        cls.rx = re.compile(cls.pattern)
        # Stored on the class via a plain dict so it is not bound as a method.
        cls.fn = {"clean": load_filter()}
        cls.excludes = yaml_scalar_list(GV / "docker_hosts.yml", "restic_hard_excludes")
        cls.defaults = []
        for name in ("infrastructure", "core"):
            cls.defaults.extend(yaml_scalar_list(GV / f"{name}.yml", "restic_restore_paths"))

    def test_pattern_is_read_from_the_role_and_ends_with_z(self):
        self.assertTrue(self.pattern.endswith(r"\Z"), self.pattern)
        self.assertIn(r"(?!", self.pattern)

    def test_go_filepath_clean_cases(self):
        cases = {
            "": ".",
            ".": ".",
            "/": "/",
            "//srv": "/srv",
            "/srv/./a": "/srv/a",
            "/srv/a/../../etc": "/etc",
            "/srv/homelab/": "/srv/homelab",
            "/srv/..": "/",
            "/..": "/",
            "/../a": "/a",
            "//a//b": "/a/b",
            "/srv/.": "/srv",
            "/srv/homelab/./tailscale/state": "/srv/homelab/tailscale/state",
            "/srv/homelab//tailscale/state": "/srv/homelab/tailscale/state",
            "a/b/../c": "a/c",
            "a/b/../../..": "..",
            "../x": "../x",
            "x/..": ".",
        }
        for raw, want in cases.items():
            self.assertEqual(self.fn["clean"](raw), want, raw)

    def test_every_default_path_is_accepted_and_already_clean(self):
        self.assertEqual(self.defaults, ["/srv/homelab", "/srv/homelab", "/srv/romm/dump"])
        self.assertGreater(len(self.excludes), 0)
        for p in self.defaults:
            self.assertIsNotNone(self.rx.match(p), p)
            self.assertEqual(self.fn["clean"](p), p, p)
        for e in self.excludes:
            self.assertEqual(self.fn["clean"](e), e, e)

    def test_defaults_allow_parent_include_with_under_excludes(self):
        cleaned_ex = [self.fn["clean"](e) for e in self.excludes]
        used = []
        for p in {self.fn["clean"](d) for d in self.defaults}:
            used.extend(excludes_beneath(p, cleaned_ex))
        for p in self.defaults:
            cleaned = self.fn["clean"](p)
            self.assertFalse(include_inside_exclude(cleaned, cleaned_ex), p)
            self.assertTrue(parent_include_allowed(cleaned, cleaned_ex, used), p)
        self.assertIn("/srv/homelab/tailscale", used)
        self.assertIn("/srv/homelab/dockhand", used)
        self.assertIn("/srv/homelab/paperless/consume", used)
        self.assertNotIn("/srv/backrest", used)
        self.assertNotIn("/srv/paperless", used)
        self.assertNotIn("/srv/romm/db", used)
        self.assertFalse(parent_include_allowed("/srv/homelab", cleaned_ex, []))
        self.assertFalse(parent_include_allowed("/srv/homelab/tailscale", cleaned_ex, used))

    def test_relative_excludes_for_snapshot_subfolder(self):
        cleaned_ex = [self.fn["clean"](e) for e in self.excludes]
        self.assertEqual(
            set(relative_excludes("/srv/homelab", cleaned_ex)),
            {"--exclude=/tailscale", "--exclude=/dockhand", "--exclude=/paperless/consume"},
        )
        self.assertEqual(relative_excludes("/srv/romm/dump", cleaned_ex), [])
        self.assertEqual(relative_excludes("/srv/romm", cleaned_ex), ["--exclude=/db"])

    def test_romm_dump_is_allowed_and_romm_parent_is_refused_without_db_exclude(self):
        cleaned_ex = [self.fn["clean"](e) for e in self.excludes]
        self.assertIn("/srv/romm/db", cleaned_ex)
        dump = self.fn["clean"]("/srv/romm/dump")
        parent = self.fn["clean"]("/srv/romm")
        self.assertFalse(include_inside_exclude(dump, cleaned_ex))
        self.assertTrue(parent_include_allowed(dump, cleaned_ex, []))
        self.assertFalse(include_inside_exclude(parent, cleaned_ex))
        self.assertEqual(excludes_beneath(parent, cleaned_ex), ["/srv/romm/db"])
        self.assertFalse(parent_include_allowed(parent, cleaned_ex, []))
        self.assertTrue(parent_include_allowed(parent, cleaned_ex, ["/srv/romm/db"]))
        # Defaults include the dump, not the parent.
        self.assertIn("/srv/romm/dump", self.defaults)
        self.assertNotIn("/srv/romm", self.defaults)

    def test_parent_child_overlap(self):
        cleaned_ex = [self.fn["clean"](e) for e in self.excludes]
        self.assertTrue(overlaps("/srv/homelab/tailscale/state", cleaned_ex))
        self.assertTrue(overlaps("/srv/backrest/cache", cleaned_ex))
        self.assertTrue(overlaps("/srv/homelab/paperless", cleaned_ex))  # contains consume
        self.assertTrue(overlaps("/srv/romm", cleaned_ex))  # contains /srv/romm/db
        self.assertTrue(overlaps("/srv", cleaned_ex))
        self.assertFalse(overlaps("/srv/homelab/adguard", cleaned_ex))

    def test_b1_bypasses_and_extra_evasions_are_rejected(self):
        extras = [
            "/srv/a/..",
            "//",
            "/srv/homelab/",  # trailing slash
            "/srv/homelab/adguard/",
            "/srv/homelab\n",  # $ would accept this; \Z must not
            "/srv/homelab/%2e/tailscale",
            "/srv/homelab/\u0441",  # Cyrillic es, not ASCII c
            "/srv/homelab/\uff0e",  # fullwidth full stop
            "/srv/homelab/\uff0ftailscale",  # fullwidth solidus would be a slash lookalike in a segment
        ]
        old = re.compile(r"^/srv/[A-Za-z0-9._/-]+$")
        for p in B1_EVASIONS + extras:
            with self.subTest(p=p):
                self.assertIsNone(self.rx.match(p), p)
        for p in B1_EVASIONS:
            self.assertIsNotNone(old.match(p), p)
            self.assertTrue(overlaps(self.fn["clean"](p), [self.fn["clean"](e) for e in self.excludes]), p)

    def test_ancestor_script_refuses_symlinked_ancestors(self):
        import subprocess

        script = ROLE / "files/check-ancestors.sh"
        self.assertTrue(script.is_file())
        tmp = Path(tempfile.mkdtemp())
        try:
            root = tmp / "srv"
            real = root / "real"
            leaf = real / "adguard"
            leaf.mkdir(parents=True)
            os.symlink(real, root / "homelab")
            os.symlink(leaf, real / "link")
            os.symlink(real / "missing", real / "dangling")

            def run(path):
                r = subprocess.run(
                    ["bash", str(script), str(path), str(root)],
                    capture_output=True, text=True, check=False,
                )
                return r.returncode, r.stdout.strip()

            self.assertEqual(run(leaf), (0, "ok"))
            rc, out = run(root / "homelab" / "adguard")
            self.assertEqual(out, "symlink")
            self.assertNotEqual(rc, 0)
            rc, out = run(real / "link")
            self.assertEqual(out, "symlink")
            self.assertNotEqual(rc, 0)
            rc, out = run(real / "dangling")
            self.assertEqual(out, "symlink")
            self.assertNotEqual(rc, 0)
            self.assertEqual(run(real / "newdir"), (0, "ok"))
            rc, out = run(tmp / "other")
            self.assertEqual(out, "undetermined")
            self.assertNotEqual(rc, 0)
            r = subprocess.run(["bash", str(script)], capture_output=True, text=True, check=False)
            self.assertEqual(r.stdout.strip(), "undetermined")
            self.assertNotEqual(r.returncode, 0)
        finally:
            subprocess.run(["rm", "-rf", str(tmp)], check=False)


    def test_ancestor_script_rejects_dotdot_slashslash_and_relative(self):
        import subprocess

        script = ROLE / "files/check-ancestors.sh"

        def run(*args):
            r = subprocess.run(
                ["bash", str(script), *args],
                capture_output=True, text=True, check=False,
            )
            return r.returncode, r.stdout.strip()

        # Default ROOT is /srv; these must fail closed without walking.
        for args in (
            ("/srv/../etc",),
            ("/srv/foo//bar",),
            ("srv/foo",),
            ("/etc/passwd",),
            ("/srv/foo/..",),
            ("//srv/foo",),
        ):
            with self.subTest(args=args):
                rc, out = run(*args)
                self.assertEqual(out, "undetermined", args)
                self.assertNotEqual(rc, 0)

        # Custom ROOT: still reject .. and // in the path.
        tmp = Path(tempfile.mkdtemp())
        try:
            root = tmp / "srv"
            root.mkdir()
            rc, out = run(str(root) + "/../x", str(root))
            self.assertEqual(out, "undetermined")
            self.assertNotEqual(rc, 0)
            rc, out = run(str(root) + "/a//b", str(root))
            self.assertEqual(out, "undetermined")
            self.assertNotEqual(rc, 0)
        finally:
            subprocess.run(["rm", "-rf", str(tmp)], check=False)



if __name__ == "__main__":
    unittest.main()
