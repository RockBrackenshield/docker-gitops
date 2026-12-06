# docker-gitops workstation recipes. Rock runs these on his own computer;
# bots never run them.
#
# Needs just >= 1.17 (for [confirm]). TODO(rock): record the exact just
# version you use. Inputs come from the environment or a gitignored .env:
#   HOMELAB_ADMIN_USER       admin login name for the nodes
#   HOMELAB_SSH_PUBKEY_FILE  path to your SSH public key (.pub)
#   STAGE_NETWORK=0          stage user-data only, keep the card's network-config

set shell := ["bash", "-euo", "pipefail", "-c"]
set dotenv-load

render_py := justfile_directory() / "host/cloud-init/render.py"

# List recipes
default:
    @{{ just_executable() }} --justfile {{ quote(justfile()) }} --list

# Render the minimal cloud-init for NODE (infrastructure|core) into .out/NODE/
render node:
    python3 {{ quote(render_py) }} render --node {{ quote(node) }}

# Re-check the rendered files in .out/NODE/
validate node:
    python3 {{ quote(render_py) }} validate --node {{ quote(node) }}

# Render, check the mounted boot partition, then ask before writing to it
stage node mount:
    python3 {{ quote(render_py) }} render --node {{ quote(node) }}
    python3 {{ quote(render_py) }} stage-check --node {{ quote(node) }} --mount {{ quote(mount) }}
    {{ just_executable() }} --justfile {{ quote(justfile()) }} _stage-write {{ quote(node) }} {{ quote(mount) }}

# Writes user-data (and network-config) to the card; checks run again first
[confirm]
_stage-write node mount:
    python3 {{ quote(render_py) }} stage --node {{ quote(node) }} --mount {{ quote(mount) }}

# --- Ansible host prep (ansible/) -------------------------------------------
# Needs ansible-core >= 2.15 (Rock tested with 2.22.1; not a pin) and
# bws 2.1.0 on this workstation. Hosts are the inventory aliases pi-a
# (infrastructure) and pi-b (core), resolved through ~/.ssh/config.
# The vault password comes from Bitwarden at run time (scripts/vault-pass.sh
# prompts for the access token on the terminal). BWS_ACCESS_TOKEN is never
# exported here; don't export it in your shell either.
# Order on a fresh node: stage -> ping -> first-run -> set-sudo-password ->
# finalize -> bootstrap.sh -> nfs-enable (core). After finalize, every
# recipe that becomes asks for the sudo password (-K).

ansible_dir := justfile_directory() / "ansible"
ansible_env := "ANSIBLE_VAULT_PASSWORD_FILE=scripts/vault-pass.sh"

[private]
_host host:
    @[[ {{ quote(host) }} =~ ^pi-[ab]$ ]] || { echo "host must be pi-a or pi-b" >&2; exit 2; }

# Reach HOST over SSH (TOFU / accept-new on first connect; do it on your LAN)
ping host: (_host host)
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} ansible {{ quote(host) }} -m ansible.builtin.ping -e ansible_become=false

# Once, right after first boot: site.yml with cloud-init's NOPASSWD still in place (no -K)
first-run host commit: (_host host)
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} ansible-playbook site.yml --limit {{ quote(host) }} -e homelab_repo_commit={{ quote(commit) }}

# Day 2, after finalize: base OS, admin user check, SSH hardening (-K)
base host: (_host host)
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} ansible-playbook playbooks/base.yml --limit {{ quote(host) }} --ask-become-pass

# Day 2, after finalize: full re-converge, no finalize (-K). Does not upgrade Docker.
site host commit: (_host host)
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} ansible-playbook site.yml --limit {{ quote(host) }} -e homelab_repo_commit={{ quote(commit) }} --ask-become-pass

# Upgrade Docker Engine packages to latest within the major hold (not part of site).
# Restarts the daemon if apt upgrades docker-ce or containerd.io. Confirm first.
[confirm]
upgrade-docker host: (_host host)
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} ansible-playbook playbooks/upgrade-docker.yml --limit {{ quote(host) }} --ask-become-pass

# Set the admin user's password yourself (NOPASSWD still works), then prove it with su
set-sudo-password host: (_host host)
    ssh -t {{ quote(host) }} 'sudo passwd "$(id -un)"'
    @echo "Now type that password once more to prove it works (su as yourself):"
    ssh -t {{ quote(host) }} 'su - "$(id -un)" -c true && echo "password ok"'

# Replace NOPASSWD with password-required sudo. Keep a second SSH session open.
[confirm]
finalize host: (_host host)
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} ansible-playbook playbooks/finalize.yml --limit {{ quote(host) }} --ask-become-pass

# core only, after bootstrap.sh applied the firewall and wrote the export
nfs-enable host: (_host host)
    @[ {{ quote(host) }} = pi-b ] || { echo "nfs-enable is for pi-b (core) only" >&2; exit 2; }
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} ansible-playbook playbooks/nfs-enable.yml --limit {{ quote(host) }} --ask-become-pass

# --- Restore to disk (restic from the distro repo; Backblaze B2 over S3) ------
# Run after finalize, so each uses -K. The repository string, B2 keyID,
# applicationKey and repository password come from Bitwarden at run time and
# reach restic over stdin; nothing is typed into this terminal but the Bitwarden
# access token (hidden prompt: once for the vault password, once per restic
# step) and the sudo password. Pipelining must stay on and remote files off,
# so these export both; ANSIBLE_DEBUG must be unset (it can print secrets).
# In place, no staging: see docs/runbooks/backrest-backup-restore.md Part E.
restore_env := "ANSIBLE_PIPELINING=1 ANSIBLE_KEEP_REMOTE_FILES=0"

[private]
_restore-guard:
    @case "${ANSIBLE_DEBUG:-}" in ""|0|false|False) ;; *) echo "unset ANSIBLE_DEBUG first (it can print secrets)" >&2; exit 2 ;; esac

[private]
_snapshot snapshot:
    @[[ {{ quote(snapshot) }} =~ ^[0-9a-f]{8,64}$ ]] || { echo "snapshot must be a hex snapshot id from restore-list (8 to 64 characters; 'latest' is refused)" >&2; exit 2; }

[private]
_bool name value:
    @[[ {{ quote(value) }} =~ ^(true|false)$ ]] || { echo "{{ name }} must be true or false" >&2; exit 2; }

# List the snapshots in HOST's repository (changes nothing but installs restic)
restore-list host: (_host host) _restore-guard
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} {{ restore_env }} ansible-playbook playbooks/restore.yml --limit {{ quote(host) }} --ask-become-pass -e restic_restore_mode=list

# Show what restoring SNAPSHOT would write; writes nothing (restic >= 0.17)
restore-dry-run host snapshot space_check="true": (_host host) _restore-guard (_snapshot snapshot) (_bool "space_check" space_check)
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} {{ restore_env }} ansible-playbook playbooks/restore.yml --limit {{ quote(host) }} --ask-become-pass -e restic_restore_mode=dry-run -e restic_restore_snapshot={{ quote(snapshot) }} -e restic_restore_space_check={{ quote(space_check) }}

# Restore SNAPSHOT to disk, in place. Starts nothing. Dry-run it first.
# Retype the snapshot id as CONFIRM (no default). The recipe refuses a
# mismatch; just's yes/no prompt is not a substitute. force=true adds
# missing files to a target that already holds some.
[private]
_confirm-same snapshot confirm:
    @[[ {{ quote(snapshot) }} = {{ quote(confirm) }} ]] || { echo "confirm must be the same snapshot id retyped (no default)" >&2; exit 2; }

[confirm]
restore host snapshot confirm force="false" space_check="true": (_host host) _restore-guard (_snapshot snapshot) (_snapshot confirm) (_confirm-same snapshot confirm) (_bool "force" force) (_bool "space_check" space_check)
    cd {{ quote(ansible_dir) }} && {{ ansible_env }} {{ restore_env }} ansible-playbook playbooks/restore.yml --limit {{ quote(host) }} --ask-become-pass -e restic_restore_mode=restore -e restic_restore_snapshot={{ quote(snapshot) }} -e restic_restore_confirm={{ quote(confirm) }} -e restic_restore_force={{ quote(force) }} -e restic_restore_space_check={{ quote(space_check) }}

# Local structure and drift checks (touches no node). Needs python3 and PyYAML:
# without PyYAML it fails instead of skipping the structure checks.
check:
    bash {{ quote(ansible_dir / "scripts/check.sh") }}

# Proves the checks above catch injected failures (works on a scratch copy)
check-selftest:
    bash {{ quote(ansible_dir / "scripts/check-selftest.sh") }}
