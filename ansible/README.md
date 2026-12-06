# ansible/: host prep and restore for the two nodes

Rock runs everything here from his own workstation. No bot runs Ansible, just,
shellcheck or any other tool in this section; bots only read and edit the files.
Nothing here has been executed yet: the code was written and structure-checked
(`just check`) without ansible-core, just, shellcheck, restic or a node to run
against. Treat the first run as a test (see [First run, in this order](#first-run-in-this-order)).

Ansible gets a freshly flashed node to the point where
[`host/bootstrap.sh`](../host/README.md) can run: OS settings, SSH hardening,
Docker Engine, the repo clone, bind-mount directories, bws and the firewall
files. It starts no container and no Docker network. `bootstrap.sh`, Dockhand,
and the Backrest backups are still the way the stacks run; the only addition
that touches data is the restore play (below).

## Workstation prerequisites

Versions are not recorded yet. TODO(rock): fill these in with the output of the
version commands, so the PR and this file name what was actually tested.

| Tool | Needed for | Minimum |
|---|---|---|
| ansible-core | every recipe except `render`, `validate`, `stage`, `check` | 2.15 (`deb822_repository`, `systemd_service`) |
| just | the recipes in the [justfile](../justfile) | 1.17 (`[confirm]`) |
| bws | the vault password and the restore secrets | 2.1.0, as in `host/README.md` |
| python3 with PyYAML | `just check` and `just check-selftest` | any recent 3.x. **`check.sh` fails closed without PyYAML:** the structure check exits non-zero rather than being skipped |
| ansible-lint, yamllint, shellcheck | optional lint pass, configs in `ansible/.ansible-lint` and `ansible/.yamllint` | shellcheck is run by Rock himself, never by a bot |

SSH aliases `pi-a` (infrastructure) and `pi-b` (core) must resolve through
`~/.ssh/config`; the inventory holds no addresses
([`inventory/hosts.yml`](inventory/hosts.yml)). Identifiers (admin user name, LAN
address, public-key path) live in `inventory/group_vars/all/vault.yml`, which is
gitignored and Ansible-Vault encrypted; start from `vault.example.yml` next to it.

## Recipes

Run from the repo root. After `just finalize`, every recipe that becomes asks for the
sudo password (`-K`).

| Recipe | What it runs | Become | When |
|---|---|---|---|
| `just ping HOST` | `ansible -m ping` | n/a | after the host-key check below, before first-run |
| `just first-run HOST COMMIT` | `site.yml` (base, docker, host) | no `-K` (cloud-init's NOPASSWD is still in place) | once, after first boot |
| `just set-sudo-password HOST` | interactive `passwd`, then a `su` proof | n/a | after first-run, before finalize |
| `just finalize HOST` | `playbooks/finalize.yml` | `-K`, asks to confirm | once; keep a second SSH session open |
| `just base HOST` / `just site HOST COMMIT` | `playbooks/base.yml` / `site.yml` | `-K` | day 2, after finalize |
| `just nfs-enable pi-b` | `playbooks/nfs-enable.yml` | `-K` | core only, after `bootstrap.sh` applied the firewall |
| `just restore-list HOST` | `playbooks/restore.yml`, mode `list` | `-K` | after finalize |
| `just restore-dry-run HOST SNAPSHOT` | same, mode `dry-run` | `-K` | after a successful list |
| `just restore HOST SNAPSHOT CONFIRM` | same, mode `restore` | `-K`, asks to confirm | after a dry run you have read; retype the snapshot id as CONFIRM, no default |
| `just check` / `just check-selftest` | structure and drift checks, and a proof they catch injected failures | n/a | any time; touches no node |

`COMMIT` is the full 40-hex commit to clone onto the node; branch names are
refused. Do not run `base` or `site` before finalize; use `first-run`.

## First run, in this order

1. **Record versions:** `ansible --version`, `just --version`, `bws --version`,
   and (if you lint) `ansible-lint --version`, `yamllint --version`,
   `shellcheck --version`.
2. **Lint:** `just --list`; `shellcheck -x ansible/scripts/*.sh ansible/roles/restic_restore/files/restic-stdin.sh host/bootstrap.sh`;
   then in `ansible/`: `yamllint -c .yamllint .` and `ansible-lint -c .ansible-lint`.
3. **Check:** `just check`, then `just check-selftest`.
4. **Syntax and task lists, no connection needed:** in `ansible/`,
   `ansible-playbook --syntax-check site.yml playbooks/finalize.yml playbooks/restore.yml`,
   `ansible-inventory --graph` (shows `pi-a` and `pi-b` only) and
   `ansible-playbook site.yml --list-tasks`.
5. **A real run on a spare SD card or a node you were going to rebuild anyway,
   not a live node:** verify the new SSH host key out of band, remove the stale
   `known_hosts` entry, then `just ping`, `just first-run`, `just set-sudo-password`,
   `just finalize`, then `bootstrap.sh` as in [`host/README.md`](../host/README.md#rebuild-with-ansible).
6. Only after step 5 works: re-runs on a live node (`just base`/`just site`,
   which fail on firewall drift instead of overwriting it).

## Host key after a re-flash

A re-flashed node has a new SSH host key and `host_key_checking` is on. Verify the
new key out of band (fingerprint on the node's console), delete the old
`known_hosts` line for that alias, and only then run `just ping`. Accepting the key on
first contact over the LAN is a risk you take knowingly.

## Sessions, sudo and lockouts

- **SSH hardening and finalize can lock you out.** Keep a second SSH session open
  until the play ends. The roles schedule a timed revert (a `systemd-run
  --on-active` timer) that is cancelled only after a fresh connection works.
- Ansible never sets, hashes or stores the sudo password: `just set-sudo-password`
  does it on the node. With `-K`, Ansible holds the become password in memory for
  the length of the run.
- `become_method` is `sudo`, never `su`; the structure check refuses `su` anywhere.

## Secrets

- Nothing secret is in Git. The vault file holds identifiers only; credentials
  come from Bitwarden Secrets Manager at run time through
  [`scripts/bws-get.sh`](scripts/bws-get.sh) (access token typed at a hidden
  prompt; do not export `BWS_ACCESS_TOKEN`).
- Every play starts with `secret_preflight`: become is sudo, the connection is
  ssh, pipelining is on, remote files are not kept, verbosity is at most 1 and
  `ANSIBLE_DEBUG` is unset. Never run with `-vvv`, `ANSIBLE_DEBUG` or
  `ANSIBLE_KEEP_REMOTE_FILES`.
- `just check` fails if a secret-named variable appears in `copy` content, a
  template or `environment:` (Ansible turns `environment:` into `VAR=value` on the
  remote command line), or if the bws helper is used anywhere but the `stdin:` of
  a `no_log` command task.

## Restore to disk

`just restore-list`, `restore-dry-run` and `restore` install restic from the distro
apt repo (role `restic_restore`, pinned in `restic_apt_version`, a `TODO(rock)`
until you set it) and restore a Backblaze B2 snapshot in place. They start
nothing and need neither Tailscale nor the infrastructure join. Four Bitwarden
secrets are read at run time (names in `restic_secret_names`, placeholders you
create or change): the repository string, the B2 keyID, the B2 applicationKey and
the repository password. They reach restic over stdin. The full procedure,
guards and verify steps are in
[`docs/runbooks/backrest-backup-restore.md`, Part E](../docs/runbooks/backrest-backup-restore.md#part-e-whole-node-restore-rebuilding-a-node-step-5).

Host restic sits next to Backrest only so a restore can run before Backrest
exists. Backrest stays the Docker SOP for scheduled backups.

## Layout

| Path | What |
|---|---|
| `ansible.cfg`, `.yamllint`, `.ansible-lint` | settings (no log file, no fact cache, host keys checked, pipelining on) |
| `inventory/` | aliases only; group_vars carry pins and path lists; the vault file is gitignored |
| `site.yml`, `playbooks/` | `site.yml` imports base, docker, host; `finalize.yml`, `nfs-enable.yml` and `restore.yml` are separate on purpose |
| `roles/` | one role per concern; every role that touches a node is reached through a play that starts with `secret_preflight` |
| `scripts/` | `bws-get.sh`, `vault-pass.sh`, `check.sh`, `check_structure.py`, `check-selftest.sh` |
