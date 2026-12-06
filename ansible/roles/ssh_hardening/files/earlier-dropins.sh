# Run as: sh -c "$(this file)" sh <our-drop-in-name>, with SSH_ALLOW set.
# Prints "<file>: <directive>" for every drop-in that sorts before ours and
# sets one of the eight directives to a different value. Never prints values.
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
      k = tolower($1)
      if (k in want) {
        v = $2
        for (i = 3; i <= NF; i++) v = v " " $i
        if (tolower(v) != tolower(want[k])) print file ": " k
      }
    }' "$f"
done
