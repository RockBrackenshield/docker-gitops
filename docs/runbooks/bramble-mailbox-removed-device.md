# Runbook: Bramble Mailbox, a device was removed, lost or stolen

Based on docker-gitops `main` at `ef21b03` plus the Bramble Mailbox stack in the same change. File references mean those files. The Bramble apps' exact menu names and behaviour are **UNVERIFIED** (not run); steps name the action, not the button.

## Purpose, scope, when to use

Use this when a device that was paired with the self-hosted Bramble Mailbox must stop syncing: it was retired, lost, stolen, sold, or you no longer trust it.

Two cases, same steps, different urgency:

| Case | Do |
|---|---|
| Retired device, still in your hands, vault wiped | Part A, then Part B at your convenience |
| Lost, stolen or untrusted device | Part A and Part B now, then Part C and Part D |

Out of scope: first install or the deploy gate ([`infrastructure/README.md`](../../infrastructure/README.md#bramble-mailbox-host-setup-infrastructure) sections 3 and 6), and Bramble's own recovery and vault-export features (follow upstream's documentation).

## What this can and cannot do (read first)

- **Removing a device in the app does not change the vault key.** A removed or lost device keeps every key it already had. It can still decrypt any Bramble ciphertext it already holds, and anything it can still fetch from the server.
- **Rotating the server's access token (Part B)** stops the removed device from fetching more from this server. It is a lock on the server, not on the data it already copied. It also stops the old token being useful to anyone who saw it.
- **Wiping the server data (Part C)** removes the retained ciphertext from the server, so the removed device can no longer fetch it later.
- None of these takes back ciphertext or keys the device already has. If the device was unlocked, or the vault key may have been exposed, go to Part D.
- Requests are signed with a 5-minute window and no replay protection; the token plus the tailnet (and Zoraxy's allow-list) are what keep a stranger from replaying one. That is another reason to rotate the token when a device is lost.

## Prerequisites

- [ ] At least one trusted, working device with the vault, signed in to the mailbox. All remaining devices on hand, or at least reachable, for Part B (they must receive the new token before the server does).
- [ ] Access to the Bitwarden item `bramble-mailbox token`, and to the infrastructure node over SSH (`ssh <ADMIN_USER>@<INFRASTRUCTURE_NODE>`).
- [ ] The tailnet device entry of the lost device can be removed in the Tailscale admin console (do that first for a lost device: it cuts the device off from Zoraxy and the tailnet).
- [ ] Never put a token on a command line, in shell history, or in a chat. Paste it only into Bitwarden, the app, and the `cat` prompt below. Clear the workstation clipboard afterwards.

## Part A: revoke — remove the device from the group

Do this first, before rotating the token.

### A1. Remove the device from the tailnet (lost or stolen only)
In the Tailscale admin console, remove the device (or expire its key, and disable key reuse). **Verify:** the device no longer appears in the machine list.

### A2. Remove the device in the app
On a trusted device, open the sync device list and remove the lost device. **Verify:** the device list on a second trusted device (after a sync) no longer shows it. The roster change is signed by the group; a client too old to verify signatures may not show it, so keep every client on a release that supports the signed roster (`infrastructure/README.md`, section 8).

## Part B: rotate the access token (app first, then the server)

The remaining devices get the new token **before** the server does. Between B2 and B3 those devices show that the server didn't accept the token. That is expected; the vault stays on the devices and syncs when B3 is done. Do not change the server file first: a device you have not updated would then be locked out, and a missed device is harder to notice.

### B1. New token in Bitwarden
Create a new token in Bitwarden (40 characters, upper and lower case letters and digits only). Keep the old value in the item's history until Part B is done, then delete the history entry. **Verify:** the item shows the new value as current.

### B2. Enter the new token on every remaining device (before the server)
On each remaining device, enter the new token in the mailbox settings. Leave the lost device alone. **Verify:** every remaining device you intend to keep has the new token. They may show that the server didn't accept it until B3; that is expected.

### B3. Replace the token file on the node, then restart
The server reads the token once at start.
```bash
sudo -s
umask 077
cat > /srv/bramble-mailbox/secrets/mailbox-token
# paste the NEW token from Bitwarden, press Enter, then Ctrl-D
chown bramble-mailbox:bramble-mailbox /srv/bramble-mailbox/secrets/mailbox-token && chmod 0400 /srv/bramble-mailbox/secrets/mailbox-token
exit
sudo stat -c '%U:%G %a' /srv/bramble-mailbox/secrets/mailbox-token   # expect bramble-mailbox:bramble-mailbox 400
docker restart bramble-mailbox
```
**Verify:** `docker ps` shows `bramble-mailbox` as `healthy` (give it a minute).

### B4. Run the deploy gate
```bash
cd /srv/homelab/docker-gitops/compose/infrastructure/bramble-mailbox
sudo ./deploy-gate.sh https://<mailbox-host>
```
**Verify:** it prints `GATE PASSED`. If it does not, `docker stop bramble-mailbox` and fix the cause before continuing.

### B5. Confirm every remaining device syncs
**Verify:** each remaining device shows the mailbox as synced, and a change made on one appears on another. A device that still says the token was not accepted still has the old token; enter the new one and do not change the server again.

### B6. Clear the old token
Delete the old value from the Bitwarden item history. Clear the clipboard. **Verify:** the item has only the new value.

## Part C: limit what the server still holds (lost, stolen or untrusted device only)

This deletes everything stored on the server. Remaining devices keep their full vaults; they re-send on their next sync. **UNVERIFIED:** how the apps behave after a server wipe. Test it once during the pilot before you ever need it. Do it only when every remaining device is signed in and shows as synced, because anything not yet delivered is lost from the server. Do this after Part B, so a removed device holding the old token cannot recreate the mailbox after a wipe.

### C1. Stop, check the mount, wipe, start
```bash
docker stop bramble-mailbox
mountpoint /srv/bramble-mailbox/data                  # must say it is a mountpoint; if not, STOP
sudo find /srv/bramble-mailbox/data -mindepth 1 -delete
docker start bramble-mailbox
```
Do not use `docker compose down -v` or `docker volume prune`. **Verify:** `docker ps` shows `healthy`; `df -h /srv/bramble-mailbox/data` shows the volume nearly empty.

### C2. Run the gate again
Run B4 again, then the probe from a tailnet device (`./deploy-gate.sh --probe-only https://<mailbox-host>`). **Verify:** both print `GATE PASSED`, and every remaining device syncs again.

## Part D: if the device could have exposed the vault key

If the device was unlocked, shared its screen, or was stolen with its vault key retrievable:

1. Treat the vault's passwords as exposed. Change the important ones first (email, banking, the Bitwarden master password, and this server's tailnet login).
2. Because removal does not rotate the vault key, the complete fix is a **new vault** (new key), with the entries moved over. That is inferred from how the key is shared and is **UNVERIFIED** in the app; follow upstream's own documentation for creating a new vault and importing.
3. After the new vault is in use everywhere, do Part C so the old vault's ciphertext leaves the server, then pair devices to the new vault.

## Abort and rollback

- A wrong new token entered on a device: enter the right value from Bitwarden (the item is the source) and do not change the server.
- A wrong new token written to the server file: repeat B3 with the value that the remaining devices already have. The server and the Bitwarden item must match.
- A failed gate: `docker stop bramble-mailbox`. The stack is not required for the vaults to work.
- Never delete `/srv/bramble-mailbox/data.img` or the fstab line in this runbook; removing the stack is `infrastructure/README.md`, section 12.

## References

- `infrastructure/README.md`: Bramble Mailbox host setup, sections 3 (token file), 5 (Zoraxy), 6 (gate), 8 (clients), 10 (no backup), 12 (removal)
- `compose/infrastructure/bramble-mailbox/compose.yaml` and `deploy-gate.sh`
- `bws-token-rotation.md`: the paste-only token handling this runbook follows

## TBDs and UNVERIFIED items

- Exact app menu names for removing a device, entering a token, and viewing the device list.
- How the apps behave after a server wipe (Part C), and whether the new-vault path (Part D) is as described.
- Which client release first supports the signed roster.
