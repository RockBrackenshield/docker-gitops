# Lexical path cleaning used by the restic_restore role's overlap guards.
# restic prepares include patterns with Go filepath.Clean (restic v0.18.0
# internal/filter preparePattern). Comparing raw strings lets /./ and //
# around a hard-excluded path, and /srv/., past the guards (Malis B1).
# This is the Unix rules of Go path/filepath.Clean (Go 1.23 filepathlite),
# which is what restic uses on the nodes. No ansible import, so the tests
# can load it with the stdlib only.
from __future__ import annotations


def restic_restore_clean_path(value):
    if not isinstance(value, str):
        raise TypeError("restic_restore_clean_path expects a string")
    return _go_filepath_clean(value)


def _go_filepath_clean(path: str) -> str:
    # Unix: no volume name. Empty input becomes ".".
    if path == "":
        return "."
    rooted = path.startswith("/")
    out: list[str] = []
    for seg in path.split("/"):
        if seg == "" or seg == ".":
            continue
        if seg == "..":
            if out and out[-1] != "..":
                out.pop()
            elif not rooted:
                out.append("..")
            continue
        out.append(seg)
    if rooted:
        return "/" + "/".join(out) if out else "/"
    return "/".join(out) if out else "."


class FilterModule:
    def filters(self):
        return {"restic_restore_clean_path": restic_restore_clean_path}
