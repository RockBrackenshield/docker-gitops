# Infrastructure

This directory contains the configuration, documentation, and automation for the infrastructure **underneath Docker Compose**.

The guiding principle is:

> **Docker Compose defines the Docker environment. Infrastructure defines the host and external environment that Docker depends upon.**

This separation is intentional. The goal is to keep the Docker nodes simple and avoid the abstraction and indirection of a Kubernetes-style setup.

The environment is two Raspberry Pi 4B nodes running Docker:

* `infrastructure`: DNS, reverse proxy, remote access, deployment and backups (`compose/infrastructure/`)
* `core`: applications (`compose/core/`)

---

## Purpose

The `infrastructure/` directory answers questions such as:

* What storage does each Docker node provide?
* Where is persistent application data stored?
* How is the host network arranged?
* What DNS, VLAN, routing, and firewall infrastructure does the environment depend upon?
* How are backups performed?
* How can an underlying node be rebuilt?
* What external infrastructure must exist before the Compose environment can operate?

It **does not** define how individual containers are run.

That responsibility belongs to `/compose`.

---

## Directory Structure

The intended structure is below. Today only `README.md` exists; the rest is added when there is something real to document.

Host setup that runs on the nodes (cloud-init, `bootstrap.sh`, the host firewall) lives in the top-level [`host/`](../host/README.md) directory, not under `infrastructure/`, so the nodes run it straight from their clone at `/srv/homelab/docker-gitops/host/`.

```text
infrastructure/
├── README.md
│
├── networking/
│   ├── dns/
│   ├── addressing.md
│   └── firewall.md
│
├── storage/
│   ├── disks.md
│   ├── mounts.md
│   └── layout.md
│
└── backup/
    ├── backrest.md
    ├── policies.md
    └── restore.md
```

Not every directory needs to contain files immediately. The structure should grow only when there is a real infrastructure concern to document or automate.

---

# Relationship to the Rest of the Repository

The repository has several distinct responsibilities:

```text
docker-gitops/
│
├── compose/
│   └── How Docker runs applications (compose/<node>/<stack>/compose.yaml)
│
├── infrastructure/
│   └── The environment underneath Docker
│
├── .github/workflows/
│   └── CI: compose-validate
│
├── renovate.json
│   └── Image and GitHub Actions updates
│
└── AGENTS.md
    └── Rules for agents working in the repository
```

Plaintext secrets are not stored in the repository. Dockhand injects them at deploy time from Bitwarden Secrets Manager, and compose files reference them as `${VAR}`. The one exception is SOPS/age-encrypted `secrets.sops.env` files for the outage-critical stacks named in [Guiding Principles §5](#5-secrets-bitwarden-is-the-source-of-truth-sops-ciphertext-for-named-stacks); Dockhand decrypts those locally.

The dependency relationship is approximately:

```text
                    Git Repository
                         │
             ┌───────────┴───────────┐
             │                       │
      Infrastructure              Compose
             │                       │
             ▼                       ▼
        Docker Nodes            Containers
             │                  ┌────┴────┐
             │                  │         │
             ▼               Networks   Volumes
      Host Filesystems
             │
             ▼
       /srv/homelab
```

Infrastructure establishes the environment that Compose consumes.

Compose does not need to import infrastructure configuration to function; instead, both are descriptions of different layers of the same system.

---

# What Belongs Here?

## Infrastructure belongs here when it exists independently of Docker

A useful test is:

> **Could this infrastructure exist even if Docker were completely removed from the machine?**

If the answer is yes, it probably belongs under `infrastructure/`.

Examples include:

* Physical disks
* Filesystems
* Mount points
* Host firewall configuration
* Host packages
* VLAN configuration
* IP addressing
* Routing
* DNS infrastructure
* External reverse-proxy dependencies
* Backup repositories
* Backrest repositories and plans
* Host-level system services
* OS configuration
* Hardware-specific considerations

---

# What Does Not Belong Here?

Docker-specific resources should generally remain in `/compose`.

Examples:

* Docker networks
* Docker volumes
* Container definitions
* Container ports
* Container environment variables
* Container health checks
* Container resource limits
* Container restart policies
* Container-to-container dependencies
* Bind mounts from the host into containers

For example, this belongs in Compose:

```yaml
services:
  adguard:
    volumes:
      - /srv/homelab/adguard/work:/opt/adguardhome/work
      - /srv/homelab/adguard/conf:/opt/adguardhome/conf
```

The Compose file is responsible for telling Docker:

> Mount these host directories into this container.

Infrastructure storage documentation is responsible for explaining what those host directories are and where they come from.

---

# Storage

Storage is a good example of the separation between infrastructure and Compose.

Infrastructure might document:

```text
Physical disk
    ↓
Partition
    ↓
Filesystem
    ↓
/srv/homelab
    ↓
Application directories
```

For example:

```text
/srv/homelab/
├── adguard/
├── backrest/
├── romm/
└── ...
```

The infrastructure layer establishes `/srv/homelab`.

Compose consumes it:

```yaml
services:
  <app>:
    volumes:
      - /srv/homelab/<app>/data:/data
```

The actual application data is **not** stored in Git.

Git stores the definition of how that data is mounted; the host filesystem stores the data itself.

Compared with a Kubernetes storage chain:

```text
Kubernetes:

PVC
 ↓
StorageClass
 ↓
Longhorn
 ↓
Volume
 ↓
Node disk
```

this is deliberately simpler:

```text
Docker:

Container
 ↓
Bind mount / Docker volume
 ↓
Host filesystem
 ↓
Physical storage
```

---

# Networking

The same distinction applies to networking.

## Compose owns Docker networking

For example:

```yaml
networks:
  proxy:
    driver: bridge
```

This belongs in Compose because it creates and manages a Docker network.

Likewise:

```yaml
services:
  adguard:
    networks:
      - proxy
```

belongs in Compose.

## Infrastructure owns the external network

Infrastructure networking documentation might describe:

```text
LAN
  <LAN_CIDR>

Docker nodes
  <NODE_IP>

Router
  <ROUTER_IP>

DNS
  AdGuard
  Tailscale
```

It may also document:

* VLANs
* Subnets
* DHCP
* Static reservations
* Routing
* Firewall rules
* DNS architecture
* External load balancers
* External reverse proxies
* Network dependencies

The important distinction is:

> **Compose manages Docker's network. Infrastructure manages the network Docker is connected to.**

## DNS resilience on the infrastructure node

The infrastructure node runs the LAN's DNS (AdGuard) and remote access (Tailscale), and UniFi hands the node its own address as DNS. So:

- **Host DNS fallback:** the node's own lookups go to its AdGuard first, then Quad9 ([`host/README.md`](../host/README.md#dns-fallback-infrastructure)).
- **AdGuard healthcheck:** a real DNS query to `127.0.0.1:53` with the image's busybox `nslookup`, answered by a local rewrite rule, so it doesn't go unhealthy just because the upstream internet is down. **Add the rule before deploying this healthcheck**, or AdGuard turns unhealthy: in AdGuard → Filters → Custom filtering rules, add

  ```text
  ||healthcheck.home.arpa^$dnsrewrite=NOERROR;A;127.0.0.1
  ```

  and confirm it with Filters → "Check the filtering" for `healthcheck.home.arpa`. The rule lives in AdGuard's config on the host (backed up by Backrest), not in Git. Check: `docker inspect -f '{{.State.Health.Status}}' adguard-home` = `healthy`; a negative test, `docker exec adguard-home nslookup -timeout=2 healthcheck.home.arpa 192.0.2.1` (TEST-NET, unreachable), exits 1.
- **Tailscale healthcheck:** containerboot's `/healthz` (`TS_ENABLE_HEALTH_CHECK=true`), bound to `TS_LOCAL_ADDR_PORT=127.0.0.1:9002`, polled with the image's busybox `wget`. It's healthy once the node has a tailnet IP. That address persists from state, so the check stays healthy through an internet outage and doesn't detect a control-plane outage. Check that `sudo ss -ltnp | grep ':9002 '` shows only `127.0.0.1:9002`, and that `<infra-lan-ip>:9002` is refused or times out from another LAN host.
- Docker doesn't restart an unhealthy container; health is for visibility (Dockhand status), not self-healing.
- **`TS_ROUTES` is required** (`${TS_ROUTES:?…}`). In Dockhand v1.0.58, Restart, Restart → Recreate and Stop resolve the secret provider best-effort: if it fails (Bitwarden unreachable, or SOPS can't decrypt), Dockhand logs `Provider secret resolution failed, proceeding without provider secrets` and falls back to the values on disk (the stack's `.env`) and the stack variables stored in Dockhand. Before, a Recreate in that state started Tailscale with an empty `TS_ROUTES`, which silently withdraws the subnet routes. Now Compose refuses with `TS_ROUTES is not set`, and the running container is left as it was until the provider works again.
- **During an outage**, never use Deploy or Sync in Dockhand: they re-clone from GitHub first and fail with `Git clone failed` (containers are left alone). Use the stack's Start or Restart → Recreate, or on the host `docker start <container>` / `docker restart <container>`, which reuse the container's stored configuration. `docker compose -p tailscale …` commands run by hand need `TS_ROUTES` set in the environment.
- Both containers come back on their own after a reboot (`restart: always`), in no guaranteed order. They stay separate stacks: `depends_on` wouldn't apply at reboot or daemon restart anyway, and making Tailscale wait for a healthy AdGuard would block remote access when AdGuard is broken.

---

# External Docker Resources

There may occasionally be Docker resources that are intentionally managed outside an individual Compose application.

For example, a shared network could be created independently:

```bash
docker network create proxy
```

and consumed by Compose:

```yaml
networks:
  proxy:
    external: true
```

This is valid, but it should be used deliberately.

Before creating an external Docker resource, ask:

> **Who is responsible for creating and maintaining this resource?**

If Compose owns it, define it in Compose.

If host-level automation owns it, document or automate it under `infrastructure/`.

Avoid creating an additional abstraction layer solely to allow infrastructure YAML files to be "imported" into Compose.

---

# Host

The top-level [`host/`](../host/README.md) directory contains configuration required by the underlying operating system: the cloud-init `user-data` per node, `bootstrap.sh`, and the host firewall (`host/firewall/`). See [Rebuilding a node](#rebuilding-a-node).

Other host concerns that may be documented there later:

### `host/mounts/`

* `/etc/fstab`
* Mount definitions
* Filesystem mount options
* External disk requirements

### `host/packages/`

* Required host packages
* Docker Engine and the Compose plugin
* Bitwarden Secrets Manager CLI (used by Dockhand)
* Supporting utilities

### `host/firewall/`

* firewalld configuration
* Required inbound ports
* Required outbound connectivity
* Host-level security policy

If host configuration is ever automated, this is also a natural location for that automation.

---

# Backup

Backups are an infrastructure concern because they protect the persistent state beneath the applications.

For example:

```text
infrastructure/backup/
├── backrest.md
├── policies.md
└── restore.md
```

This should describe:

* What is backed up
* What is intentionally excluded
* Where backups are stored
* Retention policies
* Encryption
* Repository configuration
* Restore procedures
* Disaster recovery procedures

Backrest runs as a Compose stack on each node (`compose/infrastructure/backrest`, `compose/core/backrest`) and reads the host data it protects read-only.

The important architectural distinction is:

```text
Git
 ↓
Desired configuration

Backrest
 ↓
Persistent runtime data
```

Neither replaces the other.

A Git repository can reconstruct the application configuration, while Backrest can reconstruct the application's persistent state.

---

# Paperless-ngx host setup (core)

The Paperless stack (`compose/core/paperless`) needs a few things on the `core` host that Compose can't do itself. Everything here is a manual step on the host, the router or the Tailscale admin console. Values in `<angle brackets>` are placeholders; the real values never go in this repository.

## 1. Variables (pre-deploy checklist)

The stack's values live in a **dedicated Bitwarden Secrets Manager project for Paperless**, and the Dockhand machine-account token for this stack has access to that project only. Dockhand injects the whole project into the deploy environment, so nothing unrelated should sit in it.

The compose file uses plain `${VAR}`: an unset variable becomes an empty string rather than stopping the deploy. `CORE_LAN_IP` is the exception, because Compose rejects an empty port `host_ip`. CI validates with placeholder values from `.github/ci.env`, which are never deployed. Before every first deploy (and after editing the project), check:

| Variable | Required | Notes |
|---|---|---|
| `PAPERLESS_SECRET_KEY` | yes | Generate with `python3 -c "import secrets; print(secrets.token_urlsafe(64))"`. Paperless won't start without it. |
| `PAPERLESS_DB_PASSWORD` | yes | Used by the webserver, db and db-backup. Only applied when the database is first created; to change it later, run `ALTER USER paperless WITH PASSWORD '...'` in the db first. |
| `PAPERLESS_URL` | **yes** | The `https://` URL Zoraxy serves, without a trailing slash. **Empty fails open**: allowed hosts become `*` and no CSRF origin is set. |
| `CORE_LAN_IP` | **yes** | Core's LAN address. Ports 8000 and 445 bind to it. **Empty fails closed**: Compose rejects the empty `host_ip` ("invalid ip address") and the stack doesn't deploy. |
| `SMB_HOSTS_ALLOW` | **yes, in practice** | The printer's address(es). Optional for Compose, but **empty fails open**: Samba then allows every host. |
| `SMB_PASSWORD` | yes | Password for the Samba user `scanner`. |
| `PAPERLESS_UID`, `PAPERLESS_GID` | yes | Owner of `/srv/homelab/paperless`. Samba and NFS write as this UID. |
| `PAPERLESS_ADMIN_USER`, `PAPERLESS_ADMIN_PASSWORD` | first start only | Create the first superuser, then clear both (see section 9). |
| `PAPERLESS_TRUSTED_PROXIES` | after section 4 | The Zoraxy node's address. Leave empty until the firewall allowlist is in place. |

After deploying, `docker inspect paperless paperless-samba` should show ports 8000 and 445 bound to `<core-lan-ip>`, not `0.0.0.0` or `::`.

## 2. Old volumes

Paperless starts fresh; there's no old data to migrate. Before the first deploy, run `docker volume ls --filter name=paperless` once. Leave anything it lists alone and don't prune it without reviewing it first.

## 3. Directories and permissions

```bash
sudo mkdir -p /srv/homelab/paperless/{data,media,export,dump,consume/smb,consume/nfs} /srv/paperless/{db,broker}
sudo chown -R <PAPERLESS_UID>:<PAPERLESS_GID> /srv/homelab/paperless
sudo chmod 0750 /srv/homelab/paperless/{data,media,export,dump}
sudo chmod 2770 /srv/homelab/paperless/consume /srv/homelab/paperless/consume/smb /srv/homelab/paperless/consume/nfs
```

- `consume/smb` is the printer's drop folder (Samba) and `consume/nfs` is the laptop's (NFS). Paperless watches `consume` recursively and tags each document with its subfolder name (`smb` or `nfs`). It doesn't delete the subfolders.
- The setgid bit (`2770`) gives new files the Paperless group, whoever writes them.
- `/srv/paperless/db` is chowned by the Postgres container on first start.
- Check that nothing else on core listens on 445: `sudo ss -ltnp 'sport = :445'`.

## 4. Host firewall allowlist

Docker-published ports are DNATed before the host's INPUT rules, so ufw or firewalld zones don't restrict them. Filter them in the `DOCKER-USER` chain, matching the original destination port, for IPv4 and IPv6:

```bash
# 8000 (Paperless) only from the Zoraxy node; 445 (Samba) only from the printer
sudo iptables  -I DOCKER-USER -p tcp -m conntrack --ctdir ORIGINAL --ctorigdstport 8000 ! -s <zoraxy-node-ip> -j DROP
sudo iptables  -I DOCKER-USER -p tcp -m conntrack --ctdir ORIGINAL --ctorigdstport 445  ! -s <printer-ip>     -j DROP
# IPv6: the same rules with the IPv6 addresses, or drop these ports entirely if IPv6 isn't used for them
sudo ip6tables -I DOCKER-USER -p tcp -m conntrack --ctdir ORIGINAL --ctorigdstport 8000 ! -s <zoraxy-node-ipv6> -j DROP
sudo ip6tables -I DOCKER-USER -p tcp -m conntrack --ctdir ORIGINAL --ctorigdstport 445  ! -s <printer-ipv6>     -j DROP
```

NFS (2049) is served by the host, not Docker, so it goes in the host's own input rules:

```bash
sudo iptables  -A INPUT -p tcp --dport 2049 ! -s <laptop-ip> -j DROP
sudo ip6tables -A INPUT -p tcp --dport 2049 -j DROP   # unless the laptop uses IPv6 for NFS
```

- `--ctdir ORIGINAL` keeps the replies to allowed clients from being dropped.
- `host/firewall/` applies these rules and keeps them across reboots (see [`host/README.md`](../host/README.md#firewall)): an early unit loads raw `PREROUTING` rules for 8000 and 445 and the `INPUT` rule for 2049 **before** Docker starts and fails closed (`RequiredBy=docker.service`), and a second unit adds the `DOCKER-USER` layer above after Docker starts. Both cover IPv6. The commands above show what the rules do; don't also add them by hand.
- On the router: UPnP **off**, and **no port forwards** for 445, 8000 or 2049.

## 5. Tailnet access

The Tailscale subnet router (on the infrastructure node) translates tailnet traffic so that it arrives on core *from the infrastructure node's address*, which is also Zoraxy's. The firewall in section 4 can't tell the two apart.

In the Tailscale admin console, make sure the tailnet policy **doesn't grant** tailnet sources access to `<core-lan-ip>` on ports 445, 8000 or 2049. Tailscale policies are allow-lists, so if the policy has a broad rule (such as all sources to all destinations), replace it with explicit grants that leave these ports out. Reach Paperless from the tailnet through Zoraxy instead. Changing the subnet router itself is a separate change.

## 6. NFS export for the laptop (NFSv4 only)

On core (Raspberry Pi OS):

```bash
sudo apt install nfs-kernel-server
```

In `/etc/nfs.conf`, turn off NFSv3, which needs rpcbind and extra ports:

```ini
[nfsd]
vers3=n
```

```bash
sudo systemctl mask --now rpcbind.service rpcbind.socket rpc-statd.service
```

Add this to `/etc/exports`:

```text
/srv/homelab/paperless/consume/nfs <laptop-ip>(rw,sync,sec=sys,secure,no_subtree_check,root_squash,all_squash,anonuid=<PAPERLESS_UID>,anongid=<PAPERLESS_GID>)
```

```bash
sudo exportfs -ra && sudo exportfs -v
sudo systemctl restart nfs-server
```

Never export to the infrastructure node's address: tailnet traffic arrives from it.

On the laptop (Fedora):

```bash
sudo dnf install nfs-utils
sudo mkdir -p /mnt/paperless-consume
```

Add this to `/etc/fstab`:

```text
<core-host>:/srv/homelab/paperless/consume/nfs  /mnt/paperless-consume  nfs4  rw,noauto,x-systemd.automount,x-systemd.idle-timeout=600,_netdev  0 0
```

Things to know:

- `sec=sys` trusts the client's address: anyone holding `<laptop-ip>` can write to the drop folder. `all_squash` maps every write to the Paperless UID/GID, so client user IDs don't matter.
- With `no_subtree_check` on a subdirectory export, a client that guesses file handles could reach other files on the same filesystem. Putting `consume` on its own filesystem (a separate partition or subvolume) removes that.
- For tighter isolation, the NFS and Samba writers could squash to a separate ingest UID that has write access only to `consume/*`, with `data`, `media`, `export` and `dump` set to `0700`. That's more moving parts; it isn't the default.

## 7. Printer (scan to folder)

- Share: `\\<core-host>\consume`. User: `scanner`, with the password from `SMB_PASSWORD`.
- The printer must support **SMB 2.1 or newer with signing**. Samba refuses SMB1, guest access and unsigned connections.
- If the printer can't connect for that reason, stop and decide what to do; don't weaken the Samba settings.
- Samba applies its settings once, when the container is created. After changing `SMB_PASSWORD` or `SMB_HOSTS_ALLOW`, recreate the container (`docker compose up -d --force-recreate samba`).
- The compose file drops all Linux capabilities for Samba and adds back a minimal set. If smbd fails to start, check its log and add back only the capability the error names.

## 8. Backups and restore

- Core's Backrest already backs up `/srv/homelab` read-only, which covers `paperless/{data,media,export,dump}`. Exclude `paperless/consume` in the Backrest plan (it's transient), and schedule the snapshot after the daily dump.
- `/srv/paperless/db` (live database files) and `/srv/paperless/broker` (task queue) are deliberately not backed up. `paperless-db-backup` writes a daily custom-format dump to `paperless/dump` and keeps the newest three.

Restore:

```bash
docker compose stop webserver db-backup
# restore /srv/homelab/paperless from Backrest, then:
docker compose up -d db
docker compose exec -T db pg_restore --clean --if-exists --no-owner -U paperless -d paperless < /srv/homelab/paperless/dump/paperless-<timestamp>.dump
docker compose up -d
```

## 9. After the first start

- Clear `PAPERLESS_ADMIN_USER` and `PAPERLESS_ADMIN_PASSWORD` in the Bitwarden project and redeploy. They only create the first superuser.
- Turn on TOTP two-factor authentication for the superuser.
- Use a separate non-superuser account day to day.

## 10. Zoraxy

Zoraxy terminates TLS and proxies `https://<paperless-host>` to `http://<core-lan-ip>:8000`. It must set or overwrite `X-Forwarded-Proto`: Paperless trusts that header (`PAPERLESS_PROXY_SSL_HEADER`), which is only safe because section 4 lets nothing but Zoraxy reach port 8000. Traffic between Zoraxy and core is plain HTTP on the LAN.

---

# ntfy host setup (infrastructure)

The ntfy stack (`compose/infrastructure/ntfy`) is the homelab's notification server. Backrest sends failure alerts to it now, and Gatus and Beszel will later. It needs a few things on the `infrastructure` host, in Zoraxy's UI and in the Tailscale admin console that Compose can't do itself. Everything here is a manual step. Values in `<angle brackets>` are placeholders; the real values never go in this repository.

Order for the first rollout:

1. Sections 1–3 (variables, directory, firewall), then deploy the ntfy stack.
2. Sections 4–6 (tailnet policy, Zoraxy, users and tokens).
3. Section 7.1 (the Backrest secret file) on **both** nodes, **before** redeploying either Backrest stack.
4. Section 7.2 (the hook in each Backrest UI) and the tests in 7.3.
5. Sections 8–10 (clients, relay, backups).

## 1. Variables (pre-deploy checklist)

The stack's values live in a **dedicated Bitwarden Secrets Manager project for ntfy**. That project holds **no tokens**: the ntfy server never needs one. The stack is configured only with `NTFY_*` environment variables; there's no `server.yml`.

| Variable | Required | Notes |
|---|---|---|
| `NTFY_BASE_URL` | **yes** | The `https://` URL Zoraxy serves for ntfy, no trailing slash. **Empty fails closed**: ntfy refuses to start, because the attachment cache needs a base URL. Also goes in each Backrest stack's project (section 7). |
| `INFRA_LAN_IP` | **yes** | The infrastructure node's LAN address. Port 2586 binds to it. **Empty fails closed**: Compose rejects the empty `host_ip` ("invalid ip address") and the stack doesn't deploy. CI uses a TEST-NET placeholder from `.github/ci.env`. |
| `NTFY_UID`, `NTFY_GID` | **yes** | The dedicated `ntfy` system user from section 2. Empty values make `user: ":"`, which Docker rejects. |

`NTFY_UPSTREAM_BASE_URL` is committed as an empty value on purpose (section 9). After deploying, `docker inspect ntfy` should show port 2586 bound to `<infra-lan-ip>`, not `0.0.0.0` or `::`.

## 2. Dedicated user and data directory

```bash
# Dedicated system UID/GID for ntfy, not shared with any human group.
sudo groupadd --system ntfy && sudo useradd --system --no-create-home --shell /usr/sbin/nologin -g ntfy ntfy
id ntfy                                   # put these numbers in Bitwarden as NTFY_UID / NTFY_GID
sudo install -d -m 0700 -o ntfy -g ntfy /srv/homelab/ntfy
sudo install -d -m 0700 -o ntfy -g ntfy /srv/homelab/ntfy/attachments
```

`/srv/homelab/ntfy/user.db` holds password hashes (bcrypt) **and access tokens in plaintext**, so the directory is `0700`. Backrest runs as root with `/srv/homelab` mounted read-only, so it can still back it up.

## 3. Host firewall (infrastructure node)

Only Zoraxy should reach `<infra-lan-ip>:2586`. Clients use `https://<ntfy-host>` through Zoraxy.

**Why `DOCKER-USER` alone isn't enough on this node.** Tailscale runs here with `network_mode: host` as the subnet router. In iptables mode it inserts `-j ts-forward` at **position 1** of `filter/FORWARD` whenever that jump is missing, and `ts-forward` **accepts** every packet that arrived on `tailscale0` (`util/linuxfw/iptables_runner.go` in Tailscale v1.104.4). Docker also puts its `-j DOCKER-USER` jump at the top of FORWARD when it starts. So the order depends on which inserted last, and it changes at runtime: a Tailscale container restart (for example after a Renovate bump) re-inserts its jump. When `ts-forward` comes first, tailnet traffic to port 2586 is accepted before `DOCKER-USER` sees it.

**Primary rule (order-independent): `raw PREROUTING`.** This chain runs before conntrack, Docker's DNAT and every FORWARD chain, whatever order the jumps are in. Neither Docker nor Tailscale manages user rules in it. It matches the original destination:

```bash
# Allow 2586 on the LAN address only from Zoraxy's source network; drop everything else,
# including traffic arriving on tailscale0 and from LAN hosts.
sudo iptables -t raw -I PREROUTING -p tcp -d <infra-lan-ip> --dport 2586 ! -s <zoraxy-source-cidr> -j DROP
```

**Second layer, as for Paperless: `DOCKER-USER`.**

```bash
sudo iptables -I DOCKER-USER -p tcp -m conntrack --ctdir ORIGINAL --ctorigdstport 2586 ! -s <zoraxy-source-cidr> -j DROP
```

**Finding `<zoraxy-source-cidr>`.** Zoraxy is on two Docker networks, `infra_edge` and `infra_internal`. Its source address toward `<infra-lan-ip>` comes from the network that holds its default route:

```bash
docker exec zoraxy ip route get <infra-lan-ip>            # note the "src" address
docker network inspect <that-network> --format '{{(index .IPAM.Config 0).Subnet}}'
```

Use that subnet. Every other container on that Docker network can also get through, so keep it to containers that need it.

- **Persistence:** `host/firewall/` applies these rules and keeps them across reboots (see [`host/README.md`](../host/README.md#firewall)): an early unit loads the raw `PREROUTING` rule for 2586 **before** Docker starts and fails closed (`RequiredBy=docker.service`), and a second unit adds the `DOCKER-USER` layer after Docker starts. Both cover IPv6. Neither Docker nor Tailscale flushes `raw PREROUTING`, so a Tailscale restart doesn't undo the primary rule. If the early unit fails at boot, Docker (and so ntfy) doesn't start, so port 2586 isn't published until it's fixed over SSH; check `systemctl status homelab-firewall-early` after every reboot. The commands above show what the rules do; don't also add them by hand.
- **Checks:** `sudo iptables -t raw -S PREROUTING` shows the rule; `sudo iptables -S FORWARD | head -5` shows the current jump order (informational only). `http://<infra-lan-ip>:2586` must **time out** from a tailnet device and from a LAN host, including after `docker restart tailscale`.
- **IPv6:** `host_ip` is an IPv4 address, so nothing is published on IPv6.
- **nftables mode:** if Tailscale runs in nftables mode (`TS_DEBUG_FIREWALL_MODE`), the `raw PREROUTING` rule (priority −300) still runs before any forward hook.
- On the router: UPnP **off**, and **no port forwards** for 2586 or for Zoraxy.

## 4. Tailnet access

In the Tailscale admin console, make sure the tailnet policy **doesn't grant** tailnet sources access to `<infra-lan-ip>` on port 2586. Reach ntfy from the tailnet through Zoraxy on 443 instead. This is a backstop; the raw rule in section 3 is what enforces it.

## 5. Zoraxy

Set up in Zoraxy's UI (Zoraxy's config is host data, not Git):

- **Proxy rule:** `https://<ntfy-host>` → `http://<infra-lan-ip>:2586`. The certificate is publicly trusted. `<ntfy-host>` resolves only on the LAN and the tailnet.
- WebSockets **on**, no response buffering and no short timeouts (subscriptions are long-lived).
- `X-Forwarded-For` set. ntfy runs with `NTFY_BEHIND_PROXY=true` and uses it for rate limiting.
- **Access rule:** Zoraxy listens on 80/443 on all interfaces. On the `<ntfy-host>` rule, add an allow-list that admits **only** `<lan-cidr>` and the tailnet range, and denies everything else. Test from outside the network: `curl -H "Host: <ntfy-host>" https://<wan-address>/v1/health` must fail.

## 6. Users, access and tokens

Default access is `deny-all`, login is required and signup is off, so nothing works until these exist.

| User | Role | Access | Tokens (labels) | Used by |
|---|---|---|---|---|
| `<admin-user>` | admin | all topics | `fedora`, `android`, `ios`, each `--expires=365d` | Rock's web app and devices |
| `backrest` | user | `homelab-backrest` write-only | `backrest-infrastructure`, `backrest-core` | Backrest Command hooks (section 7) |
| `gatus` | user | `homelab-gatus` write-only | `gatus` | Gatus (later) |
| `beszel` | user | `homelab-beszel` write-only | `beszel` | Beszel (later) |

`docker exec` inherits the container's environment, so `NTFY_AUTH_FILE` is already set. Passwords are only ever typed at the prompt.

```bash
docker exec -it ntfy ntfy user add --role=admin <admin-user>        # password from Bitwarden

for u in backrest gatus beszel; do docker exec -it ntfy ntfy user add "$u"; done   # long random password, discarded
docker exec ntfy ntfy access backrest homelab-backrest write-only
docker exec ntfy ntfy access gatus    homelab-gatus    write-only
docker exec ntfy ntfy access beszel   homelab-beszel   write-only

# Each prints the full tk_... once: copy it straight into Bitwarden, then clear the terminal/scrollback.
docker exec ntfy ntfy token add --label=backrest-infrastructure backrest
docker exec ntfy ntfy token add --label=backrest-core           backrest
docker exec ntfy ntfy token add --label=gatus                   gatus
docker exec ntfy ntfy token add --label=beszel                  beszel
docker exec ntfy ntfy token add --expires=365d --label=fedora  <admin-user>
docker exec ntfy ntfy token add --expires=365d --label=android <admin-user>
docker exec ntfy ntfy token add --expires=365d --label=ios     <admin-user>

# Review. `token list` prints FULL token values, so always mask:
docker exec ntfy ntfy access
docker exec ntfy ntfy token list | sed -E 's/tk_[A-Za-z0-9_-]+/tk_<masked>/g'
```

**Where the values go (Bitwarden):**

| Value | Where |
|---|---|
| Admin password, device tokens | Password-manager items |
| Backrest tokens | Password-manager items `ntfy backrest-infrastructure` and `ntfy backrest-core`. Not in Secrets Manager: nothing injects them, they're written to a host file by hand (section 7.1). |
| Gatus and Beszel tokens | Each in its consumer's own Secrets Manager project (their own PRs) |

No secret, token, hash, real URL or address goes into Git, commit messages or PR text.

**What a token can do (ntfy v2.37.2).** Tokens are stored **in plaintext** in `user.db`. Any token can **mint more tokens for its own user that never expire** (`POST /v1/account/token`) and delete that user's other tokens. It can't delete the account or change its password; both need the current password.

- **Publisher tokens** can publish to their one topic, mint and delete their own user's tokens, and nothing else.
- **Admin device tokens** are full admin credentials over HTTP: they can publish to and read every topic, list any non-admin user's tokens in plaintext, mint tokens and reset passwords for those users, and add or delete users and access rules. This is an accepted risk (Rock's choice); keep the device tokens per device and at 365 days.

**Revoking.** A leaked token may already have minted more, so remove **every** token of that user:

- Publisher: `docker exec ntfy ntfy user del <user>`, then re-run that user's `user add`, `access` and `token add` lines, and update the consumer (for Backrest, the secret file in section 7.1).
- Lost device: delete and recreate the admin user, which removes **all** of its tokens (including any the lost token minted) without typing a token anywhere: `docker exec -it ntfy ntfy user del <admin-user>`, then `docker exec -it ntfy ntfy user add --role=admin <admin-user>` with a new password from Bitwarden. Re-issue a token for each remaining device (section 6), and **rotate every publisher token** too.
- **Yearly:** rotate the publisher tokens, and re-issue device tokens before they expire.
- **Watch for minted tokens:** compare the masked `token list` count per user with the table above. Any extra means a token was minted.

The declarative `NTFY_AUTH_USERS` / `NTFY_AUTH_TOKENS` settings aren't used, so no secret is ever in the container's configuration.

## 7. Backrest failure alerts (both nodes)

Each node's Backrest runs a **Command hook** that posts to the `homelab-backrest` topic when any operation fails. The Backrest compose files carry only non-secret values (`NTFY_URL`, `NTFY_BACKREST_TOPIC`, `NTFY_BACKREST_NODE`) and a file-sourced Compose secret, `ntfy_backrest_token`, mounted read-only at `/run/secrets/ntfy_backrest_token`. The hook itself lives in each node's Backrest UI (its `config.json`), not in Git, and contains no secret.

Add `NTFY_BASE_URL` (the same value as section 1) to **each Backrest stack's** Secrets Manager project. An empty value makes the hook fail with a message and send nothing.

### 7.1 The secret file (pre-deploy, on each node)

Create it **before** redeploying that node's Backrest stack. If the file is missing, Compose can't create the container, so **the whole Backrest stack won't start and backups stop** until it's fixed.

```bash
sudo install -d -m 0700 -o root -g root /srv/backrest/secrets
sudo sh -c 'umask 077; cat > /srv/backrest/secrets/ntfy-token'
# paste the node's token from the Bitwarden item "ntfy backrest-<node>", press Enter, then Ctrl-D
sudo stat -c '%U:%G %a %s' /srv/backrest/secrets/ntfy-token   # expect: root:root 600 33 (32-char token + newline)
```

- The token never goes on a command line or into shell history. The trailing newline doesn't matter.
- `/srv/backrest/secrets` sits next to `/srv/backrest/{cache,tmp}`, outside `/srv/homelab`, so it's never in a restic snapshot. Bitwarden is its backup.
- The directory is `0700 root:root` and the file `0600 root:root`. Backrest runs as root in its container, so it can read it. Outside Swarm, Compose ignores `uid`/`gid`/`mode` on file secrets, so the host permissions are what count.
- `docker inspect backrest` shows only the source path, never the value. No environment variable holds the token.
- An **empty** file lets the stack start, but the hook fails with a message and sends no alert.

### 7.2 The hook (Backrest UI, identical on both nodes)

In Backrest: **Repo → Hooks → Add → Command**, on each node's **repo** (repo hooks run for every plan on it; don't add a second copy to a plan, or it fires twice).

- **Conditions:** `CONDITION_ANY_ERROR` only. It covers snapshot, prune, check and forget errors and setup failures. `CONDITION_SNAPSHOT_WARNING` stays off, so partial backups don't alert.
- **On error:** `ON_ERROR_IGNORE`.
- **Command:**

```bash
#!/bin/bash
# ntfy failure alert (Backrest Command hook, Malis A3 pattern).
# Token: Compose secret file /run/secrets/ntfy_backrest_token, read at runtime only.
# Never paste a token here; never use set -x, curl -v/--trace, or echo the token.
TOKEN_FILE=/run/secrets/ntfy_backrest_token
if [ -z "${NTFY_URL:-}" ] || [ -z "${NTFY_BACKREST_TOPIC:-}" ] || [ ! -s "$TOKEN_FILE" ]; then
  echo "ntfy hook: NTFY_URL/NTFY_BACKREST_TOPIC empty or $TOKEN_FILE missing/empty; no alert sent" >&2
  exit 1
fi
MSG={{ .ShellEscape .Summary }}
MSG="${MSG:0:3800}"
TITLE="Backrest ${NTFY_BACKREST_NODE:-unknown}: "{{ .ShellEscape (.EventName .Event) }}
printf 'Authorization: Bearer %s\n' "$(cat "$TOKEN_FILE")" \
  | curl -fsS -o /dev/null --max-time 20 --retry 2 -H @- \
      -H "Title: ${TITLE}" -H "Priority: high" -H "Tags: warning,backrest" \
      --data-binary "$MSG" "${NTFY_URL}/${NTFY_BACKREST_TOPIC}"
```

Rules for this script: never paste a token into it, never add `set -x`, `curl -v` or `--trace`, and never echo the token.

- Backrest renders the text as a Go template and logs the rendered script and its output. The token isn't a template input: the log shows the literal `"$(cat "$TOKEN_FILE")"`, never the value.
- The token reaches curl on **stdin** (`-H @-`), so it's not in any process's arguments. The URL, title and body that are on curl's arguments are non-secret.
- On success the script prints nothing.
- Message text is inserted with `ShellEscape`, so quotes, `$(…)` and backticks in an error message stay literal.
- On each Backrest version bump, re-check that the Command hook still logs only the rendered script and output, and rerun step 4 below.

### 7.3 Test (each node)

1. **Token access**, on the node itself, reading the token from the root-only secret file (section 7.1). The token is piped to curl on stdin, the same way the hook does it, so it never appears on a command line, in `ps` or in shell history. Never echo it, and don't add `-v` or `--trace`.

   ```bash
   TOKEN_FILE=/srv/backrest/secrets/ntfy-token
   # Publish with the Backrest token: expect 200
   printf 'Authorization: Bearer %s\n' "$(sudo cat "$TOKEN_FILE")" \
     | curl -sS -o /dev/null -w '%{http_code}\n' -H @- \
         -d "test from <node>" "https://<ntfy-host>/homelab-backrest"
   # Read with the Backrest token (write-only user): expect 403
   printf 'Authorization: Bearer %s\n' "$(sudo cat "$TOKEN_FILE")" \
     | curl -sS -o /dev/null -w '%{http_code}\n' -H @- \
         "https://<ntfy-host>/homelab-backrest/json?poll=1"
   # Anonymous publish: expect 403
   curl -sS -o /dev/null -w '%{http_code}\n' -d "anon test" "https://<ntfy-host>/homelab-backrest"
   ```

   `printf` is a bash builtin, so the token is only ever in the shell's memory and curl's stdin.
2. **Secret mounted** (prints metadata only):
   - `docker exec backrest sh -c 'test -s /run/secrets/ntfy_backrest_token && echo present || echo MISSING'`
   - `docker exec backrest printenv | grep -c NTFY_BACKREST_TOKEN` prints `0`.
3. **Forced failure:** add a temporary plan `ntfy-test` on the repo with the single path `/srv/homelab/does-not-exist-ntfy-test` and click **Backup now**. A high-priority "Backrest <node>: …" alert should arrive. Delete the plan afterwards.
4. **Nothing in the log:** the hook operation's `[script]` shows `"$(cat "$TOKEN_FILE")"` and its `[output]` is empty. On the host, `sudo grep -rl 'tk_' /srv/homelab/backrest/data /srv/homelab/backrest/config` prints **no files** (it prints file names only, never a token).
5. **Guard path (optional):** move the secret file aside and run `docker compose up -d --force-recreate backrest`; the stack should refuse to start. Put the file back and redeploy. To test the empty-file guard instead, truncate the file with `: >`, recreate the container, repeat step 3, then restore the file.

## 8. Clients

All clients use the admin account, with one 365-day token per device (section 6).

- **Fedora:** the web app at `https://<ntfy-host>/` (Web Push is off, so an installed PWA gets no background push). For desktop popups, `ntfy subscribe` with `~/.config/ntfy/client.yml` holding `default-host`, `default-token: <fedora-token>` and `command: notify-send "$t" "$m"`, run with `systemctl --user enable --now ntfy-client`. `chmod 600 ~/.config/ntfy/client.yml`, since it holds an admin token.
- **Android:** the ntfy app with **instant delivery** on (self-hosted servers don't use Firebase) and the android token. Keep Tailscale connected.
- **iOS:** the ntfy app with the ios token. Delivery is delayed while the relay is off (section 9), and Tailscale must be connected.
- **Web Push**, if it's ever turned on: the browser vendor sees the endpoint, the VAPID email address, the server's IP and the timing. Use an email alias.

## 9. iOS relay (off)

`NTFY_UPSTREAM_BASE_URL=` is committed empty, so nothing goes to ntfy.sh, Firebase or APNs. Turning it on is a reviewed change. If it's ever on, every message posts `sha256(<base-url>/<topic>)` and a poll ID to ntfy.sh, which reveals the timing and the server's public IP. Because the certificate is publicly trusted, `<ntfy-host>` is in Certificate Transparency logs and the topic names are guessable, so the hash could be reversed and would show *when* backups fail. If the relay is enabled, give the topics random suffixes at the same time.

## 10. Backups and restore

- In the infrastructure node's Backrest plan UI, **exclude `/srv/homelab/ntfy/cache.db*`** (the 24h message cache). `user.db` is the part that matters.
- **Restoring an old `user.db` brings back revoked tokens.** After any restore, redo every revocation made since that snapshot, and check the masked `token list`.
- After restarting ntfy, users, tokens and the last 24 hours of messages should still be there.

---

# Secret providers for Tailscale and AdGuard (infrastructure)

During an outage the infrastructure node can lose DNS and Bitwarden at the same time, and a Bitwarden-bound stack then can't be started from Dockhand. So the two stacks that matter most in an outage don't use Bitwarden at deploy time:

- **Tailscale** uses Dockhand's **SOPS (age)** provider with the encrypted `compose/infrastructure/tailscale/secrets.sops.env` (`TS_AUTHKEY`, `TS_ROUTES`). Decryption is local, so it needs no network. `TS_AUTHKEY` is still injected on every deploy (Rock's choice, Nov 20, 2026).
- **AdGuard** uses **no provider**. Its `compose.yaml` references no `${VAR}`, so it needs no secrets, and with no provider bound no lifecycle action calls Bitwarden for it.

Bitwarden Secrets Manager stays the source of truth for the values ([Guiding Principles §5](#5-secrets-bitwarden-is-the-source-of-truth-sops-ciphertext-for-named-stacks)). Key generation, storage, rotation and recovery are in [`host/README.md`](../host/README.md#sops-age-keys-infrastructure).

## 1. The encrypted file (Rock, workstation, after the guards are on `main`)

1. Fill in both age public keys in `.sops.yaml` (see `host/README.md`).
2. `git config core.hooksPath .githooks` in your clone.
3. From the repository root: `sops edit compose/infrastructure/tailscale/secrets.sops.env`, and enter `TS_AUTHKEY=` and `TS_ROUTES=` with the values from Bitwarden.
4. `bash scripts/check-sops-files.sh --all`, then commit and push through a pull request.

## 2. Dockhand provider (Settings → Secrets)

Add a provider of type **SOPS (age)**, named `sops-infrastructure`, and paste the **Dockhand** age identity (the private key from the Bitwarden vault item "age dockhand-infrastructure"). Never paste the offline recovery key.

## 3. Tailscale stack

In the stack's settings:

1. **Secret provider** = `sops-infrastructure`. A stack has one provider, so this replaces Bitwarden.
2. **Env file** = `compose/infrastructure/tailscale/secrets.sops.env`. It must be inside the stack's compose directory.
3. Delete the stack's `DOCKHAND_SECRET_SELECTOR` variable if one is set. With SOPS bound it only logs a warning, but it's confusing.
4. Delete any `TS_AUTHKEY` or `TS_ROUTES` **stack variable** in Dockhand. A stack variable with the same name wins over the decrypted value.
5. **Deploy once while online.** The deploy copies the encrypted file into the local stack directory, which is what Start and Recreate read later without the network.

## 4. AdGuard stack

**Secret provider** = none, and delete any `DOCKHAND_SECRET_SELECTOR` variable. No env file.

## 5. Check the binding after every deploy

An unbound stack deploys the raw `ENC[…]` strings with only a log warning. `${VAR:?}` doesn't catch that: an `ENC[…]` string isn't empty. The same would happen in the unlikely case that a best-effort Restart/Recreate fails to decrypt locally while the encrypted file is the env file Compose reads. After each deploy (and any Recreate) of the tailscale stack:

- `docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' tailscale | grep -c 'ENC\[AES256_GCM'` prints `0` (a count only, never values).
- The deploy log shows `SOPS (age) decrypted 2 secret(s) from the env file`, and not `The env file is SOPS-encrypted but no SOPS secret provider is bound to this stack`.
- `docker exec tailscale tailscale status` is logged in, and the subnet routes are advertised (admin console).

## 6. During a network outage

What each Dockhand action does when GitHub, DNS or the internet is down (Dockhand v1.0.58):

| Action | Touches git? | Secret provider |
|---|---|---|
| **Deploy**, **Sync**, webhook, scheduled sync | Yes: it deletes its clone and clones again **before** anything else, so it fails with `Git clone failed`. Running containers are left alone. | Not reached |
| **Start** | No: it uses the local stack directory from the last successful deploy | Required. SOPS decrypts locally and works. A Bitwarden-bound stack fails with `Failed to load secrets from provider`. |
| **Restart**, **Restart → Recreate**, **Stop** | No | Best effort. If the provider fails (Bitwarden unreachable, or SOPS can't decrypt), Dockhand logs `Provider secret resolution failed, proceeding without provider secrets` and carries on with only the values on disk (the stack's `.env`) and the stack variables stored in Dockhand. Any value only the provider supplies is then unset for that run. |
| Container start/restart (container page), `docker start`/`docker restart` on the host, reboot | No | None: Docker reuses the container's stored configuration |

So, during an outage:

- **Never use Deploy or Sync.** They fail at the clone.
- Use the stack's **Start** or **Restart → Recreate**, or on the host `docker start <container>` / `docker restart <container>`.
- After a Recreate of the tailscale stack, check the routes are still advertised (`docker exec tailscale tailscale status`, admin console). Prefer Start when unsure: it fails instead of running without values.
- Don't **Down** or `docker compose down` an outage-critical stack: bringing it back needs the local stack directory and a working provider.

# Bramble Mailbox host setup (infrastructure)

> **Status: draft, nothing here is deployed.** The stack in `compose/infrastructure/bramble-mailbox/` references an image that does not exist yet. Section 2 is the operator sequence for building the image on the infrastructure node (pins, commands, checks and cleanup). The digest in `compose.yaml` is an all-zero placeholder and must be replaced with the real digest after that build, before merge. Steps marked **UNVERIFIED** have not been run on a live node.

Bramble Mailbox is a store-and-forward sync server for the Bramble password manager. It holds only ciphertext and metadata (device public keys, message sizes, timestamps, delivery rows). Server licence AGPL-3.0-only. It is built from a pinned upstream commit, because upstream publishes no image. There is **no published host port**. The container joins the existing `infra_internal` Docker network, and Zoraxy proxies `https://<mailbox-host>` to `http://bramble-mailbox:7401` by container name. Reach it from the LAN and the tailnet through Zoraxy on 443, the same way as ntfy. There is no port forward, no Funnel and no public DNS name.

This is stricter than REPORT-v2, which published port 7401 on the infrastructure LAN address. It also differs from a later loopback-plus-Tailscale-Serve proposal: Serve is unused (Rock prefers Zoraxy; Serve has not been tested here). 7401 is not on the host at all, so there is no host-firewall change.

What the server can still do to you, so you can judge the risk (from the Bramble feasibility review, verified in code at the pinned commit):

* A request signature is valid for 5 minutes and is neither remembered nor bound to this host. Anyone who can read one request on the wire can replay it during that window. Tailscale's WireGuard plus HTTPS in front covers that on the way in; the shared token (below) is the second lock.
* Removing a device does **not** rotate the vault key. A removed or lost device can still decrypt any ciphertext it already holds or can still fetch. Rotating the token and wiping the server data limits what it can fetch; it cannot take back what it already has. See [the removed-device runbook](../docs/runbooks/bramble-mailbox-removed-device.md).
* There is no rate limiting on the self-hosted Node server, and CORS allows any origin. Both are why 7401 is not published on the host and why Zoraxy's allow-list (section 5) must stay tight.
* The token gate has one built-in bypass, `/v1/accounts/*`. The self-hosted entry point registers no such route (only the hosted one does), so it answers 404. Do not "fix" that by running the hosted entry point.

## 1. Variables (pre-deploy checklist)

The stack's values live in a **dedicated Bitwarden Secrets Manager project for Bramble Mailbox**. It holds **no token**: the access token is a host file (section 3). There is no host-IP variable: the stack publishes no port.

| Variable | Required | Notes |
|---|---|---|
| `BRAMBLE_MAILBOX_UID`, `BRAMBLE_MAILBOX_GID` | **yes** | The dedicated `bramble-mailbox` system user from section 3. Compose uses `${VAR:?}`, so an unset or empty value fails closed (the stack does not deploy). |

The image runs as uid 1000 by default. `compose.yaml` overrides it with the dedicated user (the ntfy pattern), so the data volume and the token file belong to that user and nobody else. **UNVERIFIED:** that the application runs correctly as that uid with a read-only root filesystem. The pilot (section 8) is the test; if it fails, the fix is a reviewed change, not `privileged` or root.

## 2. Image: operator steps (run on the infrastructure node)

There is no registry image. You build it on the infrastructure node from one pinned upstream commit, never from a branch name. The steps below are the complete, ordered sequence: pins, commands, what to check, and how to clean up. Nothing here has been run on a live node; steps marked **UNVERIFIED** need a check the first time through.

Do not run anything from the Bramble tree except the `docker build` in step 3 (it uses the tree only as a build context). Do not `docker run` the built image until the host setup in sections 3–5 is done and you are ready to deploy through Dockhand. Use `--pull=false` on the build so Docker does not fetch a newer `node` tag.

**Pins recorded 1 Dec 2026** (read-only registry and GitHub checks; layer blobs were not downloaded). If upstream has moved, stop and re-check before using a different digest or commit.

### Node security-release note

The base image is Node **24.22.3**. [24.22.3](https://nodejs.org/en/blog/release/v24.22.3) (11 November 2026) is itself labelled a security release: it is the 24.x build from the [11 November 2026 advisory](https://nodejs.org/en/blog/vulnerability/november-2026-security-releases), which was still the latest entry on [the vulnerability blog](https://nodejs.org/en/blog/vulnerability/) as of 1 December 2026 (no December 2026 security-release post). [24.23.0](https://nodejs.org/en/blog/release/v24.23.0) (30 November 2026) is a regular LTS minor, not a security release. Its only CVE mention is a documentation commit listing CVE-2026-106072 in the v24 changelog; that CVE was fixed earlier, in 24.22.1 (21 October 2026). So 24.23.0 does not claim to fix anything that still affects 24.22.3. The `24-trixie-slim` tag has since moved to 24.23.0; this pin stays on 24.22.3, which is what upstream tested, and the registry still serves that digest by hash.

Renovate is disabled for this stack (`renovate.json`); there is no registry to watch. **Watch Node.js security releases by hand** on the vulnerability blog and the 24.x LTS line. A later 24.x security release is a reviewed pin bump, passed into the build as `NODE_IMAGE` (the Dockerfile's `ARG`) or by bumping the pin in a reviewed upstream commit. An upgrade of the mailbox itself is a new pinned commit and a fresh look at the lockfile.

### 2.1 Pull the base image

```bash
docker pull node:24-trixie-slim@sha256:4d00acb4bcc42c454c4eb801526f7ad7f772ea3bd4fd168c5cc2e384abcbb9d4
docker image inspect node:24-trixie-slim@sha256:4d00acb4bcc42c454c4eb801526f7ad7f772ea3bd4fd168c5cc2e384abcbb9d4 \
  --format '{{.Id}} {{.Os}}/{{.Architecture}}/{{.Variant}} {{.RepoDigests}}'
```

**Verify:** the second command prints `linux/arm64/v8`, and an Id equal to either the config digest `sha256:c49618901efcf05dd8e6344f9726a645ba7bc75c65ed5ecec9c53695341a9f76` (classic image store) or the arm64 manifest digest `sha256:629460a37a6998cb0c884021fee010c4af081115a2af984c85a09cd9e3de572e` (containerd image store). `RepoDigests` contains `node@sha256:4d00acb4bcc42c454c4eb801526f7ad7f772ea3bd4fd168c5cc2e384abcbb9d4`. Any other value: stop and remove the image (step 2.6). About 83 MB compressed (five arm64 layers); allow a few hundred MB unpacked. This is a pull only: no container is created.

The pin is the OCI index digest, exactly as on line 13 of `services/mailbox/Dockerfile` at the commit in step 2.2. Docker resolves it to the arm64 child manifest `sha256:629460a37a6998cb0c884021fee010c4af081115a2af984c85a09cd9e3de572e`. There is no image signature (no cosign tag, empty referrers list); the guarantee is the digest pin plus Docker Hub's official-image provenance.

### 2.2 Check out the pinned source

Put the tree in a scratch directory **outside `/srv/homelab`**, so no Backrest plan can see it. Do not run `npm`, `pnpm`, `node`, or any script from it.

```bash
sudo install -d -m 0755 /srv/bramble-mailbox/src
sudo chown "$USER:$USER" /srv/bramble-mailbox/src
git clone https://github.com/bramble-sh/bramble.git /srv/bramble-mailbox/src
git -C /srv/bramble-mailbox/src checkout --detach 1cb47264b89335a2e09b7d94748e009da2468183
git -C /srv/bramble-mailbox/src rev-parse HEAD
```

**Verify:** `rev-parse` prints `1cb47264b89335a2e09b7d94748e009da2468183` exactly. The Dockerfile is `services/mailbox/Dockerfile`. On 1 December 2026 this commit was still the head of `main` and GitHub showed it as GPG-verified; a later `main` is not what you build.

### 2.3 Build the mailbox image

From the checkout root (BuildKit; Docker's default builder). `--pull=false` keeps the base you just verified.

```bash
cd /srv/bramble-mailbox/src
docker build --pull=false -f services/mailbox/Dockerfile -t bramble-mailbox:1cb47264b893 .
```

The Dockerfile runs `corepack enable`, then `pnpm install --frozen-lockfile --prod --ignore-scripts --filter bramble-mailbox-server`. That is expected to fetch:

* `pnpm@10.33.0` (from the npm registry, via corepack). Integrity `sha512-EFaLtKavtYyes2MNqQzJUWQXq+vT+rvmc58K55VyjaFJHp21pUTHatjrdXD1xLs9bGN7LLQb/c20f6gjyGSTGQ==`. It declares no dependencies. The repo's `packageManager` field has no hash, so corepack trusts the registry.
* The production npm closure, ten packages, integrities from `pnpm-lock.yaml` at this commit (each also matched the npm registry, read-only, on 1 December 2026). None of them declares an install script. `better-sqlite3` ships its own arm64 `.node` binary; install scripts are not run (`--ignore-scripts`).

  | Package | Integrity |
  |---|---|
  | `hono@4.13.18` | `sha512-H9q/E1XizaWstJxUW881dmLxEj+t/TrGGnyxINkm4+sK0qUwsMtFdo2BWI9Vs3cIS19MU6b6iCijoUoEf4f3DA==` |
  | `@hono/node-server@2.1.8` | `sha512-jdf7FHh6A1lzjpHHQUgxsg2GeER2vMetnAOfeActzcoli6jamlK+NAwL6Dsr5Fl3BS3tYUQzCdtZjU8Qxv7bEA==` |
  | `@hono/zod-validator@0.9.1` | `sha512-iiv6w0qrIc0arfvCtUqBWsvl4fXjzaTcQcCJTTtCnkawF9HHGE+KjEl0ox3gQJ6rKZEgE3mLExlQCF72M+mNuw==` |
  | `better-sqlite3@13.0.3` | `sha512-RbOBxmLBG8uvFUc15X9+9SFemKcQ0WBuISBVkpuiaUB2qblC8UWlHEjdWVoZ8AdhSwmoEgsiXKfopX0CQxaACQ==` |
  | `drizzle-orm@0.45.4` | `sha512-NiM1YZpJ2UxyeE67DpDDZ+Tsw4YLX3trSlkNT7Tm9eKoUNb1LvaAaQzXgYQsWs+AQ9TUmmwMmBOCXuqqxUWKKQ==` |
  | `zod@4.6.7` | `sha512-g8W2D2kU6a8untc053fX1uVBKzM7yqAxW/3zwk83+6RyF2+SKOuV+c0wBDhUwzV1PaGapmZH+rmcUzPf+3CGwg==` |
  | `node-addon-api@8.9.2` | `sha512-VijLXbi3UACN69I0JVXJsX4tjACjNoQDgv2gTF6sx2wWEi8tkSg2eX8p5gSIFi8z2+DL3oHmY6OyKce38SDolg==` |
  | `@types/better-sqlite3@9.6.0` | `sha512-ZEEwBSgMu7GYJOynoagg5X9JbxfL6dTJDsgViJIqh67jV44kyOr9RXfmFjLK5rzC4MWssP06t9hu/JwGDnUbCg==` |
  | `@types/node@24.13.3` | `sha512-Dh8vAsV36ig5wa9OX4pXvMc9D3Veibfw2wix0CUwYODLD8nkj9UsLjASr49nPg+2eKzxhBV+v7L8pXvT4e639Q==` |
  | `undici-types@7.18.2` | `sha512-AsuCzffGHJybSaRrmr5eHr81mwJU3kjw6M+uprWvCXiNeN9SOGwQ3Jn8jb8m3Z6izVgknn1R0FTCEAP2QrLY/w==` |

**Verify:** the build finishes without error. If the build output names any package that is not in the table (and is not `pnpm` itself), stop and do not run the image; that is a different closure than the one reviewed. The type-only packages may or may not be installed; either is fine if nothing else appears. Do not start a container yet.

### 2.4 Record the image ID in the compose pin

```bash
docker image inspect bramble-mailbox:1cb47264b893 --format '{{.Id}} {{json .RepoDigests}} {{.Os}}/{{.Architecture}}'
```

**UNVERIFIED** on this node: a locally built image often has an Id (the config digest on a classic store, sometimes the manifest digest on containerd) and no `RepoDigests` entry, because it was never pushed. Take the 64 hex characters of `.Id` (the part after `sha256:`) and replace the all-zero placeholder in `compose/infrastructure/bramble-mailbox/compose.yaml` so the line reads:

```yaml
image: bramble-mailbox:1cb47264b893@sha256:<64-hex-from-Id>
```

Leave `pull_policy: never` as it is. Then check that Docker can resolve the pinned reference:

```bash
docker image inspect bramble-mailbox:1cb47264b893@sha256:<64-hex-from-Id> --format '{{.Id}}'
```

**Verify:** that inspect prints the same Id. If it cannot resolve the pin, do not invent a registry push; stop and use a node-local variable for the gate to check, which needs a reviewed compose change. Commit the replaced pin on `logos/bramble-mailbox` (or a follow-up) before merge. CI's existing pin regex accepts all-zero, so also run `rg 'sha256:0{64}' compose/infrastructure/bramble-mailbox/compose.yaml` and confirm it finds nothing. The deploy gate fails if the placeholder is still there, and it compares the running container's image to this pin.

### 2.5 After the pin is in place

Finish sections 3–5 (user, volume, token, Zoraxy rule) if they are not done, deploy the stack from Dockhand, then run the deploy gate in section 6 against `https://<mailbox-host>`. Do not point a client at the server until the gate prints `GATE PASSED`.

### 2.6 Cleanup (if you stop or the inspect in 2.1 does not match)

Do not run `docker image prune` or `docker system prune`.

```bash
docker image rm bramble-mailbox:1cb47264b893 || true
docker image rm node:24-trixie-slim@sha256:4d00acb4bcc42c454c4eb801526f7ad7f772ea3bd4fd168c5cc2e384abcbb9d4
docker image ls --digests 'bramble-mailbox' ; docker image ls --digests node
sudo rm -rf /srv/bramble-mailbox/src
```

If the trial later continues, leave the base image and the source tree in place and only remove them when the stack itself is removed (section 12).

## 3. Dedicated user, size-limited data volume, token file

Everything lives under `/srv/bramble-mailbox`, **outside `/srv/homelab`**, so no Backrest plan can see it (section 10).

```bash
# Dedicated system user, not shared with any human group.
sudo groupadd --system bramble-mailbox && sudo useradd --system --no-create-home --shell /usr/sbin/nologin -g bramble-mailbox bramble-mailbox
id bramble-mailbox                        # put these numbers in Bitwarden as BRAMBLE_MAILBOX_UID / BRAMBLE_MAILBOX_GID
sudo install -d -m 0755 /srv/bramble-mailbox
sudo install -d -m 0700 -o bramble-mailbox -g bramble-mailbox /srv/bramble-mailbox/secrets
```

**Size-limited data volume (the global disk cap).** `QUOTA_BYTES` is per mailbox, not global, so the real cap is a fixed-size loop file system. 2 GiB is the starting size; allocate it for real (not sparse) so the cap is a reservation. The image file itself must be `0600` and not world-readable: the 0700 mount does not protect a `0644` file next to it.

```bash
sudo fallocate -l 2G /srv/bramble-mailbox/data.img
sudo chown root:root /srv/bramble-mailbox/data.img && sudo chmod 0600 /srv/bramble-mailbox/data.img
sudo mkfs.ext4 -q -m 0 -L bramble-mbx /srv/bramble-mailbox/data.img
sudo install -d -m 0755 /srv/bramble-mailbox/data
# Make the empty mount point immutable BEFORE mounting, so that if the mount is ever
# missing, the container cannot write onto the root file system underneath.
sudo chattr +i /srv/bramble-mailbox/data
echo '/srv/bramble-mailbox/data.img /srv/bramble-mailbox/data ext4 loop,nofail,nodev,nosuid,noexec 0 2' | sudo tee -a /etc/fstab
sudo systemctl daemon-reload && sudo mount /srv/bramble-mailbox/data
sudo chown bramble-mailbox:bramble-mailbox /srv/bramble-mailbox/data && sudo chmod 0700 /srv/bramble-mailbox/data
sudo stat -c '%U:%G %a' /srv/bramble-mailbox/data.img   # expect root:root 600
findmnt /srv/bramble-mailbox/data         # must show the loop mount; df -h shows the 2G size
```

`nofail` keeps a missing image from blocking boot (and with it DNS on this node). The fstab mount is ordered before Docker starts, because local mounts come before `local-fs.target`. **UNVERIFIED:** confirm after the first reboot that the mount is present before the container starts (`findmnt`, then `docker ps`). If the mount is missing, the container fails to start on the immutable empty directory, which is the intended fail-closed behaviour.

**Token file.** Create the token in Bitwarden (generator: 40 characters, upper and lower case letters and digits only, no symbols; the server accepts only `A-Z a-z 0-9 _ -`, at least 16, and this stack requires 32). Then create the file by pasting it, never on a command line (the same procedure as section 7.1 of the ntfy setup):

```bash
sudo -s
umask 077
cat > /srv/bramble-mailbox/secrets/mailbox-token
# paste the token from the Bitwarden item "bramble-mailbox token", press Enter, then Ctrl-D
chown bramble-mailbox:bramble-mailbox /srv/bramble-mailbox/secrets/mailbox-token && chmod 0400 /srv/bramble-mailbox/secrets/mailbox-token
exit
sudo stat -c '%U:%G %a' /srv/bramble-mailbox/secrets/mailbox-token   # expect bramble-mailbox:bramble-mailbox 400
```

The server reads the token once at start. To change it, change the file and restart the container (the removed-device runbook has the whole sequence, app first then the server). The token is never in the compose file, in `docker inspect`, or in Bitwarden project variables the stack reads. Bitwarden is its backup.

## 4. Host firewall

There is **no published host port**, so there is no 7401 to allow or drop, and **no change to `host/firewall/`**. (Rock, 1 Dec 2026: keep the firewall as it is for now.) Do not add a `ports:` mapping later without a reviewed firewall change to go with it. The deploy gate fails if the container suddenly publishes a port.

The control that remains is Zoraxy's access list (section 5) and the tailnet policy: they must not let the world reach `<mailbox-host>` on 443.

## 5. Zoraxy (HTTPS for phones and desktops)

Phones and desktop apps need HTTPS to a name they trust. Zoraxy already terminates TLS for ntfy and Paperless. This stack uses the same path. Set up in Zoraxy's UI (Zoraxy's config is host data, not Git):

- **Proxy rule:** `https://<mailbox-host>` → `http://bramble-mailbox:7401`. The backend is the container name on `infra_internal` (the network Zoraxy already joins). Do not point Zoraxy at a host port or at `host.docker.internal`.
- **Access rule:** Zoraxy listens on 80/443 on all interfaces. On the `<mailbox-host>` rule, add an allow-list that admits **only** `<lan-cidr>` and the tailnet range, and denies everything else. Test from outside the network: `curl -H "Host: <mailbox-host>" https://<wan-address>/health` must fail.
- **DNS:** `<mailbox-host>` resolves only on the LAN and the tailnet, to the infrastructure node's address, the same way as `<ntfy-host>` (AdGuard).
- **Tailnet:** the existing subnet routes already let tailnet devices reach Zoraxy on 443. The tailnet policy does not need a grant for port 7401 (it is not on the host). Keep **Funnel off**. Never run `tailscale funnel` for this service.
- **Clients** use `https://<mailbox-host>` (no port, no `http://`). Phones need Tailscale running so they are on the tailnet (or on the LAN). Limit who can reach the node in the tailnet policy to Rock's own devices.

**Certificates (open item).** This repository does not record how Zoraxy obtains the publicly trusted certificates already used for ntfy and Paperless (the config is host data, not Git; the ntfy and Paperless sections only say that the certificate is publicly trusted). Confirm in the Zoraxy UI how those certs are issued, then do the same for `<mailbox-host>`:

- If Zoraxy already issues certificates through ACME (Let's Encrypt or similar) for the existing hosts, add `<mailbox-host>` the same way. HTTP-01 needs port 80 reachable from the public internet, which this stack must not rely on (no port-forward, no Funnel). DNS-01 does not. **UNVERIFIED** which, if either, is in use.
- If the existing certificates were imported by hand (for example a Tailscale HTTPS certificate), they expire about every 90 days and must be re-imported. Until a renewal procedure is written, that 90-day renewal is an **open item**.
- A publicly trusted certificate puts `<mailbox-host>` in Certificate Transparency logs, so the name should be neutral (no family or product name), the same rule as for ntfy.

**UNVERIFIED:** name resolution from `zoraxy` to `bramble-mailbox` on `infra_internal`, and that the access list behaves as above. Confirm during the pilot with the deploy gate (section 6) and a curl from a host that should be denied.

## 6. Deploy gate (run after every deploy and every token change)

`compose/infrastructure/bramble-mailbox/deploy-gate.sh` is read-only and never prints the token. It checks the token file (mode, owner, one line, 32+ allowed characters), the data image (`0600`, owner), that the data directory is its own size-limited mount and is owned by the dedicated user, that the clock is NTP-synchronised, that the compose pin is not the all-zero placeholder and that the running image matches it, that no host port is published, that the container is on `infra_internal`, that `/health` answers, and, the important one, **that an unauthenticated `GET /v1/` returns `403` with `token_required`**. Without a token the server answers `401 bad_signature` and is open to any client that can sign a request, so any other answer is a failure.

HTTP probes go through the Zoraxy URL. There is no host port to probe, and the gate does not `docker exec`.

```bash
cd /srv/homelab/docker-gitops/compose/infrastructure/bramble-mailbox
sudo ./deploy-gate.sh https://<mailbox-host>                # full gate on the node
./deploy-gate.sh --probe-only https://<mailbox-host>        # from a tailnet or LAN device
```

A failed gate means: `docker stop bramble-mailbox` (not `down -v`), fix the cause, run it again. No client is pointed at the server until both runs print `GATE PASSED`. The container's own healthcheck repeats the token and disk checks every minute (inside the container, not through Zoraxy), so Dockhand shows it unhealthy if either breaks later.

## 7. Time sync

A request whose time differs from the server's by more than 5 minutes is refused, and a Raspberry Pi has no battery clock. The node must be NTP-synchronised: `timedatectl show -p NTPSynchronized --value` prints `yes` (the gate checks this). Phones and desktops are on automatic network time. A device with a wrong clock will see "stale time" errors, not data loss.

## 8. Clients and the pilot

* **Pilot one desktop first.** Point a single desktop at `https://<mailbox-host>` with the token, and watch it for a few days before any phone or second desktop. The pilot confirms the dedicated-user, read-only-root setup (section 1), the volume cap, the Zoraxy URL and certificate, and what the app shows when the token is wrong or the server is down (a mailbox outage must show as "didn't accept"/"offline" and never as data loss; the vault stays on the devices).
* **Do not add a phone until the ntfy disk alert in section 11 is wired.** A healthcheck nobody looks at plus a manual `df` is enough only for the single-desktop pilot.
* **Client version check before pairing any device.** Device-list changes are signed in newer clients, and an old client cannot verify them. Read upstream's release notes and `packages/core/src/flags.json` at the release tag you install, and use only a client release that has the signed roster enabled. **UNVERIFIED:** the first such release is not known to this repo.
* The server is optional for the vault itself: the passwords never depend on it. If the server is down, devices keep working locally and catch up later.

## 9. Logs

Container logs rotate (`json-file`, 10 MiB x 3, set in `compose.yaml`). The server logs error messages only, not paths, headers or keys. **Do not turn on request logging anywhere** (Zoraxy, or a debug flag): mailbox ids appear in URL paths. If a proxy log is ever needed, give it a short retention.

## 10. Backups: none, on purpose

The data directory is **not** backed up. The location is outside `/srv/homelab`, so the Backrest plans cannot reach it, and **no plan may be added for it**. Reasons: the content is encrypted but not meant to be kept; a snapshot would keep ciphertext that a removed device could still decrypt long after the server forgot it; and the data is rebuildable (every device holds the full vault and re-sends). The token file is not backed up either; Bitwarden is its backup. If the volume is lost, create it again (section 3), start the stack, and each device re-creates its mailbox on its next sync. **UNVERIFIED:** how each client app behaves after a server wipe; the pilot should include one.

## 11. Disk alert

The loop volume is the cap. The container healthcheck turns **unhealthy at 85% full**, which Dockhand shows. Writes beyond the cap fail inside the volume and the server answers errors, not the host's disk fill. `QUOTA_BYTES` is 512 MiB per mailbox, so one mailbox cannot fill the 2 GiB volume on its own. **An ntfy push alert is required before any phone joins.** It needs its own topic and token and is a separate change with Rock's OK; it is not wired yet. Until then, the single-desktop pilot is limited to a regular `df -h /srv/bramble-mailbox/data` check.

## 12. Removing a device, and removing the stack

* A removed or lost device: follow [`docs/runbooks/bramble-mailbox-removed-device.md`](../docs/runbooks/bramble-mailbox-removed-device.md). Rotating the token is part of it (revoke, then the app, then the server).
* Remove the stack: stop it in Dockhand (`docker stop bramble-mailbox`), run `docker compose -p bramble-mailbox down` (never with `-v`), remove the Zoraxy proxy rule and access list for `<mailbox-host>`, `sudo umount /srv/bramble-mailbox/data`, remove the fstab line, `sudo chattr -i /srv/bramble-mailbox/data`, `sudo rm -r /srv/bramble-mailbox`, `docker rmi` the built image, and remove the token item in Bitwarden. Wiping is intended: the data is not backed up.


---

# Rebuilding a node

The files are in [`host/`](../host/README.md); its README has the details for each step. Values in `<angle brackets>` are placeholders.

1. **Before.** Confirm the node's latest Backrest snapshot. In Bitwarden, create a new access token with a **1-day expiry** on the node's machine account (`bootstrap-infrastructure` or `bootstrap-core`). For infrastructure, make sure `TS_AUTHKEY_INFRASTRUCTURE` in `bootstrap-infrastructure` holds the Tailscale auth key you use today, and remove the old machine from the Tailscale admin console.
2. **Flash.** Raspberry Pi Imager **2.x**, Raspberry Pi OS Lite (64-bit), Trixie. Replace `user-data` on the boot partition with your filled-in copy of `host/<node>/user-data` (username and normal SSH public key only). No password and no Wi-Fi PSK in `user-data` or `network-config`. Never commit the filled-in copy.
3. **First boot.** `cloud-init status --wait`, then set the sudo password and remove `NOPASSWD` ([`host/README.md`](../host/README.md#sudo-after-first-boot)). Optional: `sudo touch /etc/cloud/cloud-init.disabled`.
4. **Install bws** 2.1.0 and check its hash ([`host/README.md`](../host/README.md#install-bws-210-both-nodes-before-bootstrap)).
5. **Restore** from Backrest if needed (restore runbook, separate).
6. **Check the clone with the OS's git**, then run `sudo /srv/homelab/docker-gitops/host/bootstrap.sh` on the node, or `ssh -t <admin-user>@<node> 'sudo /srv/homelab/docker-gitops/host/bootstrap.sh'`.
7. **Revoke the bootstrap access token** right after the run.
8. **Dockhand takes over** (infrastructure). Tunnel to the UI (`ssh -L 3000:127.0.0.1:3000 <admin-user>@infrastructure`), turn on authentication, run `bootstrap.sh --unlock-dockhand`, add the SOPS (age) provider (paste the Dockhand identity from Bitwarden), bind Tailscale to it with env file `compose/infrastructure/tailscale/secrets.sops.env`, bind AdGuard to no provider and the rest to their Bitwarden projects ([details](#secret-providers-for-tailscale-and-adguard-infrastructure)), and deploy in order: AdGuard, Zoraxy, Tailscale (`docker compose -p tailscale down` first, then deploy it from Dockhand), ntfy, Backrest, and Bramble Mailbox only after its host setup and image build (section "Bramble Mailbox host setup"). Core's stacks follow through Hawser once its separate review is done.
9. **Manual steps that stay manual:** Dockhand data directory `0700` and the Backrest exclude for `/srv/homelab/dockhand/data` ([`host/README.md`](../host/README.md#sops-age-keys-infrastructure)), the printer (section 7 above), the tailnet policy (section 5), Zoraxy rules and access lists, ntfy users and device tokens, Backrest's ntfy token file, hooks and plans, Paperless first-start cleanup (section 9), Bramble Mailbox's loop volume, token file and Zoraxy proxy rule (not in any backup; recreate them from "Bramble Mailbox host setup").
10. **Verify** with the checklist in [`host/README.md`](../host/README.md#verify).

Accepted risk (Rock, Nov 11, 2026: "No, keep the Tailscale setup as it is" and "Leave TS_AUTHKEY in Dockhand's Bitwarden project as it is"; Nov 20: "keep the auth key being injected every deploy"): once Dockhand deploys the tailscale stack from its SOPS-encrypted env file, its auth key is reused on every container start, is visible in `docker inspect` and the container's command line, and, if untagged, the node's key expires after 180 days unless key expiry is turned off for that machine in the Tailscale admin console.

---

# Infrastructure vs. Configuration

Some files can initially appear ambiguous.

For example, consider DNS.

An AdGuard configuration containing DNS rewrites is application configuration, kept with AdGuard's data on the host:

```text
/srv/homelab/adguard/
```

The overall network's DNS architecture is infrastructure:

```text
infrastructure/networking/dns/
```

Similarly:

| Information               | Location                     |
| ------------------------- | ---------------------------- |
| AdGuard DNS rewrite       | AdGuard's config on the host |
| AdGuard container         | `compose/infrastructure/adguard/` |
| Host IP address           | `infrastructure/networking/` |
| Router DHCP configuration | `infrastructure/networking/` |
| Docker network            | `compose/`                   |
| Host filesystem           | `infrastructure/storage/`    |
| Container bind mount      | `compose/`                   |
| Backrest backup plan      | `infrastructure/backup/`     |
| Application password      | Dockhand (Bitwarden Secrets Manager) |

When something is ambiguous, favor the question:

> **Which system is responsible for this setting?**

That system's configuration should generally be the authoritative representation.

---

# Avoiding Kubernetes-Like Complexity

This repository intentionally avoids reproducing Kubernetes concepts simply because they exist in Kubernetes. The Talos lab in k3s-gitops is the place for those.

We should resist introducing layers such as:

```text
infrastructure/
    definitions/
        networks/
        volumes/
        services/
```

followed by tooling that generates Compose files from those definitions.

That would provide little benefit for two small Docker nodes while introducing another abstraction that must be understood and maintained.

Instead:

```text
Infrastructure
    ↓
Host environment

Compose
    ↓
Docker environment

Host data (bind mounts)
    ↓
Application configuration and state

Dockhand (Bitwarden Secrets Manager)
    ↓
Sensitive configuration
```

Each layer should have a clear owner.

---

# Guiding Principles

## 1. Compose is authoritative for Docker

If a resource is fundamentally a Docker resource, define it in Compose.

## 2. Infrastructure is authoritative for the host

If a resource exists independently of Docker, define or document it under `infrastructure/`.

## 3. Don't duplicate configuration

A setting should have one authoritative location.

Documentation may describe it elsewhere, but it should not be necessary to maintain the same value in multiple configuration files.

## 4. Persistent data does not belong in Git

Git contains configuration and desired state.

Backrest protects persistent runtime data.

## 5. Secrets: Bitwarden is the source of truth; SOPS ciphertext for named stacks

Sensitive values live in Bitwarden Secrets Manager. Compose files reference them only as `${VAR}`.

- **Default:** Dockhand injects them at deploy time from Bitwarden Secrets Manager. Nothing is committed.
- **Exception, named stacks only:** a stack whose deploy must not depend on the network keeps its values in a SOPS/age-encrypted `secrets.sops.env` next to its `compose.yaml`, and Dockhand decrypts it locally with its SOPS (age) provider. The stacks allowed to do this:

  | Stack | File | Values |
  |---|---|---|
  | `compose/infrastructure/tailscale` | `secrets.sops.env` | `TS_AUTHKEY`, `TS_ROUTES` |

  Adding a stack to this table is a reviewed change.
- **Never committed:** plaintext secrets (including a decrypted `secrets.sops.env`), age private keys (`AGE-SECRET-KEY-…`), or a `*.sops.env` anywhere else.
- **Bitwarden stays the source of truth.** Change a value in Bitwarden first, then mirror it into the encrypted file.
- Only Rock creates or edits ciphertext, on his workstation, with the rules in `.sops.yaml`. `scripts/check-sops-files.sh` runs in the pre-commit hook and in CI and fails on anything that isn't fully encrypted.
- **Guards.** Enable the repo's pre-commit hook once per clone with `git config core.hooksPath .githooks`. It runs `scripts/check-sops-files.sh --staged`, and `gitleaks` too if it is already installed (the hook installs nothing). Run `bash scripts/check-sops-files.sh --all` by hand before pushing. The script checks that every `*.sops.env` is at an allowed path, has only `ENC[AES256_GCM,…]` values and comments plus the metadata lines sops writes for an age-only file (each with a value of the expected shape), carries `sops_mac`, uses no partial-encryption setting, is encrypted to exactly the two recipients in `.sops.yaml`, and contains no `tskey-`. It also rejects any other file with `sops` in its name (for example `secrets.sops.yaml`, `.env.sops`, `secrets.sops.env.bak`; `.sops.yaml` and the script itself excepted), and any Tailscale-key-shaped or age-private-key-shaped string in any file. It prints file names and line numbers only, never values.
- **Ciphertext in a public repository is permanent.** Anyone who later gets a recipient's private key can read every value ever committed. If an age private key, the Dockhand data directory (`/srv/homelab/dockhand/data`) or any backup of it is exposed, **rotate the secrets themselves** (a new Tailscale auth key and every other value in the file), then re-encrypt. `sops updatekeys` and `sops rotate` don't protect old commits.

## 6. Prefer explicitness over abstraction

A simple Compose file referencing:

```text
/srv/homelab/<app>
```

is preferable to a custom abstraction that dynamically generates that path.

## 7. Infrastructure should be reproducible where practical

Documentation should eventually evolve into automation for important host configuration.

A future rebuild should ideally look roughly like:

```text
Install Raspberry Pi OS
    ↓
Apply host infrastructure
    ↓
Mount storage
    ↓
Install Docker
    ↓
Deploy Dockhand (connected to Bitwarden Secrets Manager)
    ↓
Deploy the node's stacks from this repository
    ↓
Restore persistent data with Backrest if necessary
```

The repository does not need to implement all of this immediately. The directory structure simply provides a place for those pieces to evolve. The first pieces exist now: see [Rebuilding a node](#rebuilding-a-node).

---

# The Practical Rule

When deciding where something belongs, use this decision tree:

```text
Is it a container/application?
        │
        ├── Yes → compose/
        │
        └── No
             │
             ▼
Is it application configuration?
        │
        ├── Yes → the stack's data on the host (bind mount, backed up by Backrest)
        │
        └── No
             │
             ▼
Is it sensitive configuration?
        │
        ├── Yes → Bitwarden Secrets Manager, injected by Dockhand
        │         (named outage-critical stacks: also a SOPS-encrypted
        │          secrets.sops.env, see Guiding Principles §5)
        │
        └── No
             │
             ▼
Does it configure/support the host or external environment?
        │
        ├── Yes → infrastructure/
        │
        └── No → README.md or AGENTS.md
```

The overarching goal is **not** to make every aspect of the homelab fit into a rigid directory hierarchy.

The goal is to make it immediately apparent:

1. **What runs?** → `compose/`
2. **How is it configured?** → the stack's `compose.yaml` plus its data on the host
3. **What secrets does it require?** → the `${VAR}`s in its `compose.yaml` (values in Bitwarden Secrets Manager; for the stacks named in Guiding Principles §5, also encrypted in its `secrets.sops.env`)
4. **What does the host/external environment provide?** → `infrastructure/`
5. **How does it work?** → `README.md` and `AGENTS.md`

Planned, not yet present: a `config/` directory if non-secret application configuration ever needs version control.

If a future change doesn't clearly fit one of those categories, that is a reason to reconsider the architecture before adding another abstraction.
