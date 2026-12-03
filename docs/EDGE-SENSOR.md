# Edge sensor: scan your attack surface from outside, results inside

An edge sensor runs on a host **outside** your network (a small cloud server,
for example). It checks your public names and addresses the way anyone on
the internet can, and hands the results back to the platform **inside** your
network. Two playbooks install it:

| Host | Playbook | Inventory group | What it does |
|---|---|---|---|
| the internet host | `playbooks/70-edge-sensor.yml` | `openctem_edge` | the edge sensor container, and for the outbox modes the outbox container; signed images only; the host firewall; pairing |
| a host inside your network that runs a sensor of your tenant (the relay sensor) | `playbooks/72-edge-relay.yml` | `openctem_edge_relay` | the relay sensor's mailbox file and keys; for WireGuard, a tunnel that dials **out** to the edge host |

This describes the edge mode of the sensor release that ships it: set
`edge_sensor_version` to that release once its entry is in `versions.yml`
(`openctem_sensor_releases`). Without the entry both plays refuse to run.

Contents:

- [What leaves your network](#what-leaves-your-network)
- [Pick a mode](#pick-a-mode)
- [Before you start](#before-you-start)
- [Storage bucket (recommended)](#storage-bucket-recommended)
- [Private tunnel with WireGuard](#private-tunnel-with-wireguard)
- [Public address](#public-address)
- [Folder for air-gapped sites](#folder-for-air-gapped-sites)
- [Strict pairing](#strict-pairing)
- [What the roles enforce](#what-the-roles-enforce)
- [Troubleshooting](#troubleshooting)

## What leaves your network

Only the **scope document**: the public root names, public ranges,
exclusions, the names you allow active checks on, and the pace. The platform
leaves internal names and private ranges out before anything is sealed, and
the edge refuses a document that holds one. Each object in the mailbox is
signed by its writer and encrypted to its reader, so the bucket provider, the
outbox and the relay see only ciphertext.

If the edge host is compromised, an attacker learns what it already had: your
public scope and the results about it. The platform treats edge results as
evidence, never as permission to scan more, and refuses pages that the paired
edge key did not sign. Disconnect the edge in the console to stop it.

## Pick a mode

| `edge_sensor_mode` | Use when | Open inbound on the edge host (besides SSH from `admin_cidrs`) |
|---|---|---|
| `s3` (recommended) | you have object storage with the S3 API | nothing |
| `wireguard` | no bucket; your relay host can reach the edge host over UDP | UDP 51820 only (WireGuard answers nothing without a key) |
| `public` | no bucket and no WireGuard | **TCP 443, only from `edge_outbox_allow_from`** |
| `dir` | an air-gapped site; a folder is carried on a disk | nothing |

The relay host opens nothing inbound in any mode.

## Before you start

- The edge host: Ubuntu 24.04 or later (or Rocky/Alma/RHEL 9), a public
  address, Docker Engine with the compose plugin (add `-e apply_docker=true`
  to install it with the kit's role), Linux 5.13 or later (the sensor's tool
  sandbox).
- The relay host: it already runs a sensor of your tenant.
- Your inventory (outside this repository) has the two groups of
  `inventories/example/hosts.ini` and their variables from
  `inventories/example/group_vars/openctem_edge.yml.example` and
  `openctem_edge_relay.yml.example`. Secrets go into an ansible-vault file.
- In the console: Settings > Integrations > External scanning > Add an edge
  sensor. Pick the same mode and mailbox name. The console shows a pairing
  code (valid 30 minutes, once) and a 12-digit check after the edge pairs.

`$INV` below is your inventory file.

## Storage bucket (recommended)

Make the bucket, give each side its own keys and use the bucket policy and
lifecycle rule of the sensor's edge guide (edge: put its results, read scope;
relay: read results, put scope, list the prefix; nobody deletes). Put the
keys in your vault: `edge_sensor_s3_access_key` / `edge_sensor_s3_secret_key`
for the edge host, `edge_relay_s3_access_key` / `edge_relay_s3_secret_key`
for the relay host.

1. Relay host (writes the mailbox file; restart the relay sensor with it,
   or let the play do it with `edge_relay_sensor_container` and
   `edge_relay_restart_sensor: true`):

   ```bash
   ansible-playbook -i $INV playbooks/72-edge-relay.yml -K --ask-vault-pass -e apply_edge_relay=true
   ```

2. Console: add the edge sensor, copy the code.
3. Edge host (installs, pairs, prints the check, starts):

   ```bash
   ansible-playbook -i $INV playbooks/70-edge-sensor.yml -K --ask-vault-pass -e apply_edge_sensor=true -e edge_pair_code=XXXX-XXXX-XXXX-XXXX
   ```

4. Compare the `Check:` the play prints with the one in the console, then
   approve there.

## Private tunnel with WireGuard

The outbox container on the edge host listens only on the tunnel address
(`10.77.0.1:8443` by default); the relay host brings the tunnel up from
inside your network. Each side makes its own keys and prints only public
values, so the plays run in turns:

1. Relay host, first run (makes the relay's WireGuard key and outbox key,
   prints the WireGuard public key and the pin):

   ```bash
   ansible-playbook -i $INV playbooks/72-edge-relay.yml -K -e apply_edge_relay=true
   ```

2. Edge host, with those two values (installs, starts the outbox, prints the
   edge's WireGuard public key and the outbox certificate):

   ```bash
   ansible-playbook -i $INV playbooks/70-edge-sensor.yml -K -e apply_edge_sensor=true \
     -e edge_sensor_wg_relay_public_key=<relay key> -e '{"edge_sensor_outbox_client_pins": ["sha256:<pin>"]}'
   ```

3. Relay host again, with the edge's values (brings the tunnel up, writes the
   mailbox file):

   ```bash
   ansible-playbook -i $INV playbooks/72-edge-relay.yml -K -e apply_edge_relay=true \
     -e edge_relay_wg_edge_public_key=<edge key> -e edge_relay_wg_endpoint=198.51.100.20:51820 \
     -e edge_relay_outbox_server_cert=<certificate>
   ```

4. Console: add the edge sensor, copy the code; edge host again with
   `-e edge_pair_code=...`; compare the check; approve.

Keep the values from steps 1 to 3 in the hosts' variables so later runs
need no `-e`.

## Public address

> **Warning: this opens port 443 to the listed addresses.** Use it only when
> there is no bucket and no WireGuard. Unknown clients are refused during the
> TLS handshake (the relay's key is pinned), every request is signed, and the
> firewall and the outbox both allow only `edge_outbox_allow_from`. Still, the
> port is visible to those ranges.

As WireGuard, without the tunnel values, and with your relay's public range:

```bash
ansible-playbook -i $INV playbooks/72-edge-relay.yml -K -e apply_edge_relay=true -e edge_relay_mode=public
ansible-playbook -i $INV playbooks/70-edge-sensor.yml -K -e apply_edge_sensor=true -e edge_sensor_mode=public \
  -e '{"edge_outbox_allow_from": ["203.0.113.0/28"], "edge_sensor_outbox_client_pins": ["sha256:<pin>"]}'
ansible-playbook -i $INV playbooks/72-edge-relay.yml -K -e apply_edge_relay=true -e edge_relay_mode=public \
  -e edge_relay_outbox_host=198.51.100.20 -e edge_relay_outbox_server_cert=<certificate>
```

The edge play refuses to run in this mode without `edge_outbox_allow_from`
and prints the warning again. The outbox runs unprivileged on 8443; the
firewall sends 443 from the allowed ranges there.

## Folder for air-gapped sites

`edge_sensor_mode: dir` writes into `/srv/openctem-edge/dir` on the edge host;
carry the folder to the relay host and back. On the relay host set
`edge_relay_mode: dir` and `edge_relay_dir_path` to the folder as the relay
sensor sees it (mount it into the sensor). Pair as in the bucket mode.

## Strict pairing

With `edge_sensor_pair_mode: deny` the edge accepts only a code a person
types on the edge host; the play refuses `edge_pair_code`. After the play,
on the edge host:

```bash
docker compose -p openctem-edge -f /etc/openctem-edge/compose.yml run --rm edge edge pair
```

Type the code, compare the check, approve, and run the play again to start
the edge.

## What the roles enforce

- **Signed images only.** Both images are checked against the sensor release
  workflow's keyless cosign signature at that exact tag, by digest, before
  they are pulled. No digest in `versions.yml`, no install.
- **Containers.** Non-root (`999:999`), read-only root file system, every
  capability dropped, no new privileges; the edge also runs with the
  sensor's seccomp profile. The edge publishes no port and its keys live on
  its own volume (`openctem-edge_state`), which **no other container
  mounts**. The outbox mounts the outbox folder read-only, the inbox folder,
  and its own TLS key folder; never the edge state.
- **Secrets.** Bucket keys come from the vault and are written 0600 for the
  sensor user only, with `no_log`. The pairing code goes to a one-shot
  container through the environment only; it is never logged or written. The
  WireGuard private keys are made on each host (`wg genkey`, 0600) and never
  leave it; the configs load them with `PostUp`.
- **Firewall.** One nftables table, `inet openctem_edge`, default drop,
  loaded at boot by `openctem-edge-firewall.service`, checked with
  `nft -c` before it is written. It replaces only itself (Docker's rules
  stay). The play refuses to run while ufw or firewalld is active, and
  refuses to lock out the controller (it must be inside `admin_cidrs`).
  `edge_sensor_firewall: false` leaves the firewall to you and prints what
  must be open.
- **Relay host.** Nothing inbound is opened. The WireGuard peer dials out
  with a keepalive and routes only the edge's tunnel address. The mailbox
  file and keys are 0600 for the relay sensor's user in a 0700 folder.

## Troubleshooting

| What you see | What to do |
|---|---|
| `Set edge_sensor_mode ... and edge_sensor_version, a key of openctem_sensor_releases` | The sensor release with edge mode is not in `versions.yml` yet, or the version is mistyped. |
| `public mode opens TCP 443 on this host, so it needs edge_outbox_allow_from` | List your relay's public range(s); `0.0.0.0/0` is refused. |
| `ufw or firewalld is active on this host` | Disable it, or set `edge_sensor_firewall: false` and open the printed ports yourself. |
| `... is not inside edge_sensor_admin_cidrs` | Run the play from an address inside `admin_cidrs`, or add your range. |
| `Pairing failed: no pairing offer for this code in the mailbox yet` | The relay puts the offer there within a few minutes of adding the edge in the console; the play waits about 10 minutes. Check the relay host's mailbox file and that the relay sensor was restarted with it, then run again with a new code if it expired. |
| `Waiting for the relay` / `Waiting for the edge` | Run the other host's play with the values printed, as in the steps above. |
| `does not read the mailbox file yet` | Recreate the relay sensor with the printed `-e SENSOR_EDGE_MAILBOXES=...` and `-v ...:ro`. |
| `Docker runs with userns-remap on this host` | The key files belong to the sensor's numeric user; use an edge host without user namespace remapping. |
| The relay logs `HTTP 403` from the bucket | The relay's keys lack an action of the bucket policy. |
