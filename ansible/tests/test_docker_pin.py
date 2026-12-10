#!/usr/bin/env python3
"""Render the docker_engine apt pin template and check stanza shape. Stdlib only."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
TASKS = REPO / "ansible/roles/docker_engine/tasks/main.yml"
PACKAGES = ("docker-ce", "docker-ce-cli", "docker-ce-rootless-extras")


def render_pin(major="28") -> str:
    text = TASKS.read_text()
    hold = text.find("Write the Docker Engine major hold")
    if hold < 0:
        raise AssertionError("docker major hold task not found")
    marker = "    content: |\n"
    start = text.find(marker, hold)
    if start < 0:
        raise AssertionError("pin-file content block not found in docker_engine tasks")
    body = []
    for line in text[start + len(marker):].splitlines():
        if line.startswith("      "):
            body.append(line[6:])
        elif line.strip() == "":
            body.append("")
        else:
            break
    if not any("Pin-Priority" in x for x in body):
        raise AssertionError("pin-file content had no Pin-Priority lines")
    return "\n".join(body).replace("{{ docker_engine_major }}", major)


def stanzas(pin: str):
    """Return (package_line, pin_line, priority) in file order."""
    recs = []
    pkg = pin_line = prio = None
    for line in pin.splitlines():
        if line.startswith("Package:"):
            if pkg is not None:
                recs.append((pkg, pin_line, prio))
            pkg, pin_line, prio = line, None, None
        elif line.startswith("Pin:"):
            pin_line = line
        elif line.startswith("Pin-Priority:"):
            prio = line
    if pkg is not None:
        recs.append((pkg, pin_line, prio))
    return recs


class DockerPin(unittest.TestCase):
    def test_rendered_pin_order_priority_and_packages(self):
        pin = render_pin("28")
        recs = stanzas(pin)
        self.assertEqual(len(recs), 2, pin)
        first, second = recs
        self.assertIn("Pin: version 5:28.*", first[1])
        self.assertIn("Pin-Priority: 990", first[2])
        self.assertNotIn("1001", pin)
        self.assertIn("Pin: version *", second[1])
        self.assertIn("Pin-Priority: -1", second[2])
        # First match wins: the 5:<major>.* stanza must come first.
        self.assertLess(pin.find("Pin: version 5:28.*"), pin.find("Pin: version *"))
        self.assertLess(pin.find("Pin-Priority: 990"), pin.find("Pin-Priority: -1"))
        for pkg_line, _, _ in recs:
            names = pkg_line.split(":", 1)[1].split()
            for name in PACKAGES:
                self.assertIn(name, names, pkg_line)

    def test_major_is_the_only_substitution(self):
        self.assertIn("5:9.*", render_pin("9"))
        self.assertNotIn("{{", render_pin("9"))


if __name__ == "__main__":
    unittest.main()
