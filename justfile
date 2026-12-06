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
