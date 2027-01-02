# Bundled Tenable.sc connector

The kit installs one small container, the Tenable.sc connector, beside the
platform. It lets an organization read its Tenable.sc without installing
anything of its own: in the Tenable.sc integration dialog the organization
picks **This platform**.

## What it is

- The image `ghcr.io/openctemio/connector-tenable` (pinned in `versions.yml`,
  its keyless signature at that tag checked before it is pulled), run in
  managed mode. It enrolls as a sensor of one organization: the only one of
  the installation, or the one a platform owner names.
- It holds **no Tenable.sc keys at rest**. When an organization uses it, the
  platform sends it the organization's Tenable.sc address and API keys sealed,
  per job.
- Until an organization picks "This platform" it is an idle process (256 MB and
  0.5 CPU at most, 128 processes).
- It serves **one organization**. From OpenCTEM v0.38.7, with more than one
  organization, "This platform" stays off until a platform owner names one in
  the platform console, **Platform sensors**. Older releases refuse it on an
  installation with several organizations.

## Installed by default, and why

`openctem_tenable_connector_enabled` is `true` by default: the choice appears
in the console with nothing more to do, and costing an idle container is
cheaper than asking every operator to find a switch. To not install it:

```yaml
openctem_tenable_connector_enabled: false
```

Run the OpenCTEM stage again; the container and its network are removed
(`--remove-orphans`); run the firewall stage again to drop the rules for its network. Its
identity volume `tenable-connector-data` stays until you remove it.

The connector is only installed for an OpenCTEM release that can register its
enrollment token (`connector_token: true` in `versions.yml`); on an older
release the stage skips it.

## How it enrolls

1. `openctem-secrets` creates `tenable_connector_enrollment_token` once
   (`octe_` and 49 letters or digits), root only (0400), and keeps it across
   runs. It is never printed or logged; the tasks that carry it use `no_log`.
2. On every run, after the migrations, the one-shot
   `tenable-connector-enrollment` registers that token for the organization the
   connector serves (`bootstrap-admin connector-token -if-missing -optional`):
   valid 30 days, single use. It exits 0 when it registers, when the token is
   already registered or spent, and when it does not apply (no organization yet,
   or several and none named): a notice, never a failure.
3. When the one-shot says it registered a new token, the run restarts the
   connector so it enrolls at once.
4. If the token expired unused, the one-shot fails: delete
   `<secrets dir>/tenable_connector_enrollment_token` on the server and run the
   stage again for a fresh one.

**An organization created after the install:** the one-shot registers nothing
until the organization exists. Run the OpenCTEM stage again after creating it;
the run registers the token and restarts the connector.

## Give it to another organization

The connector's identity belongs to the organization it enrolled in. After a
platform owner names another organization under **Platform sensors**, the
connector of the previous one is revoked. Let it enroll again on the server:

1. Stop it: `sudo docker rm -f "$(sudo docker ps -aq --filter label=com.docker.compose.project=<project> --filter label=com.docker.compose.service=tenable-connector)"`.
2. Remove its old identity: `sudo docker volume rm <project>_tenable-connector-data`.
3. Delete `<secrets dir>/tenable_connector_enrollment_token`.
4. Run the OpenCTEM stage again. It creates a new token, registers it for the
   named organization and starts the connector.

The console shows the command `./tenable-connector.sh` for this; that script
belongs to the Compose installation and is not part of this kit.

`sudo openctem-verify` reports the connector: running and enrolled, or running
and not enrolled yet (a warning, never a rollback).

## What it can and cannot reach

It runs on its own network, `tenable_connector_egress` (`172.30.89.0/24`,
`openctem_net_tenable_connector_egress`), and nothing else joins that network.
It has **no route to the database, Redis, the API, the signer or the console**:
they are on networks it is not attached to. It reaches:

- the platform at its public URL (`https://<openctem_app_host>`, through your
  tunnel or reverse proxy, like the feed relay sensor: real TLS, no CA file),
- the organization's Tenable.sc, usually a private address on port 443.

Two layers keep it out of the install:

- the host firewall (`openctem_egress_policy: restricted`, the default for a
  hosted service and set by the firewall stage) drops its traffic to every
  subnet of the kit, loopback, link-local and cloud metadata, and to the host
  itself, while private LAN addresses stay reachable (see
  [FIREWALL.md](FIREWALL.md));
- `TENABLE_SC_DENY_RANGES`: the connector itself refuses any Tenable.sc address
  inside the kit's subnets (origin, tunnel, data, API, tunnel connector, mail and
  feed relay networks, and its own). Add more CIDRs or addresses, for example
  this host's own addresses, with `openctem_tenable_connector_deny_extra`.

It runs as a non-root user with a read-only root file system, no capability, no
privilege gain, the default seccomp profile, a 64 MB `/tmp`, no published port.
Its image has no shell, so it has no health command.

## Settings

| Variable | Default | |
|---|---|---|
| `openctem_tenable_connector_enabled` | `true` | install it |
| `openctem_tenable_connector_name` | `platform-tenable-sc` | its sensor name |
| `openctem_tenable_connector_deny_extra` | `[]` | extra refused Tenable.sc addresses |
| `openctem_tenable_connector_mem`, `_cpus`, `_pids` | `256m`, `0.5`, `128` | limits |
| `openctem_tenable_connector_api_url` | `https://<openctem_app_host>` | where it reaches the platform |
| `openctem_net_tenable_connector_egress` | `172.30.89` | its /24 (unique among the kit's) |
| `openctem_tenable_connector_image`, `_version` | `versions.yml` | pinned image and tag |

Back up the volume `<project>_tenable-connector-data` like a credential (its
enrollment identity).
