#!/bin/bash
# check-ancestors.sh PATH [ROOT]: print "ok", "symlink" or "undetermined".
# Walks PATH and every ancestor down to ROOT (default /srv), lexically.
# Refuses a symlink at the target or on any ancestor. Missing names are
# skipped (a restore may create the leaf). Any unexpected test status
# fails closed. Prints no paths. Used by the restic_restore role; constant
# text, no secret. Copied for one run and removed afterwards.
set -u
case $- in *x*) echo undetermined; exit 2 ;; esac
p=${1-}
root=${2:-/srv}
[ -n "$p" ] || { echo undetermined; exit 2; }
# Reject traversal and empty segments. Require an absolute path under ROOT
# (default /srv). Lexical only; do not resolve the path.
case $p in
  *..*|*//*) echo undetermined; exit 2 ;;
esac
case $root in
  *..*|*//*) echo undetermined; exit 2 ;;
esac
case $p in
  /*) ;;
  *) echo undetermined; exit 2 ;;
esac
case $root in
  /*) ;;
  *) echo undetermined; exit 2 ;;
esac
case $p in
  "$root"|"$root"/*) ;;
  *) echo undetermined; exit 2 ;;
esac
while :; do
  err=0
  if [ -L "$p" ] 2>/dev/null; then
    echo symlink
    exit 1
  else
    err=$?
  fi
  # bash/test: 0 = true (is a link, already handled), 1 = not a link or
  # does not exist, 2+ = cannot determine.
  if [ "$err" -ge 2 ]; then
    echo undetermined
    exit 2
  fi
  if [ "$p" = "$root" ]; then
    echo ok
    exit 0
  fi
  next=${p%/*}
  if [ -z "$next" ] || [ "$next" = "$p" ]; then
    echo undetermined
    exit 2
  fi
  p=$next
done
