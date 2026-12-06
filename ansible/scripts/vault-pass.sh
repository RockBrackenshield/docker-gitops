#!/usr/bin/env bash
# Ansible Vault password client: fetches the vault password from Bitwarden
# Secrets Manager at run time. Nothing is written to disk.
exec "$(dirname "$0")/bws-get.sh" ANSIBLE_VAULT_PASSWORD
