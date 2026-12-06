# Run as: sh -c "$(this file)" sh <our-drop-in-name>, with SSH_ALLOW set.
# Prints "<file>: <directive>" for every drop-in that sorts before ours and
# sets one of the eight directives to a different value. Never prints values.
# Accepts both "Key value" and "Key=value" (Malis F5).
set -eu
ours=$1
for f in /etc/ssh/sshd_config.d/*.conf; do
  [ -e "$f" ] || continue
  b=$(basename "$f")
  [ "$b" \< "$ours" ] || continue
  awk -v file="$b" '
    BEGIN {
      want["passwordauthentication"] = "no"
      want["kbdinteractiveauthentication"] = "no"
      want["permitrootlogin"] = "no"
      want["allowusers"] = ENVIRON["SSH_ALLOW"]
      want["authenticationmethods"] = "publickey"
      want["allowagentforwarding"] = "no"
      want["x11forwarding"] = "no"
      want["allowtcpforwarding"] = "local"
    }
    /^[[:space:]]*(#|$)/ { next }
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (match(line, /[=[:space:]]/)) {
        k = tolower(substr(line, 1, RSTART - 1))
        v = substr(line, RSTART + 1)
        sub(/^[=[:space:]]+/, "", v)
        sub(/[[:space:]]+$/, "", v)
      } else {
        k = tolower(line)
        v = ""
      }
      if (k in want) {
        if (tolower(v) != tolower(want[k])) print file ": " k
      }
    }' "$f"
done
