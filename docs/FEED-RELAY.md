# Feed relay sensor

A feed relay sensor downloads the platform's signed feeds (the vulnerability
feed with its KEV and EPSS data, and the release feed) and hands them to the
API. The API then makes no outbound feed request at all. The relay adds no
trust: the platform verifies every file against the feed's own pinned keys.
The relay runs the sensor's relay image, which contains only the sensor binary
and no scan tool, so it is never offered a scan.

There are two ways to add one, and each is one step.

## On the platform server (recommended)

Set this in the inventory and run the OpenCTEM stage:

```yaml
openctem_feed_relay_sensor: true
# optional
openctem_feed_relay_sensor_name: relay-sensor   # its name in the console
openctem_feed_relay_sensor_mem: 256m
openctem_feed_relay_sensor_cpus: '0.5'
```

```bash
ansible-playbook -i $INV playbooks/50-openctem.yml -K
ansible-playbook -i $INV playbooks/35-firewall.yml -K   # its egress rule
```

The role then does the following:

1. It verifies the relay image (`openctem_sensor_relay_image` in
   `versions.yml`, pinned by digest) against the sensor release workflow's
   keyless cosign signature, as for every other image.
2. It writes the relay's local policy and takes its seccomp profile from the
   pinned image itself.
3. It generates a single-use enrollment token on the server, in
   `<secrets>/relay-sensor.env` (0400 root). The token is never in the
   inventory or the Ansible output (`no_log`).
4. It renders two services. The one-shot `relay-sensor-enrollment` registers
   the token as a relay token (`bootstrap-admin sensor-token -feed-relay`) and
   is never logged. `relay-sensor` runs read-only, with every capability
   dropped, no new privileges, the image's seccomp profile and memory, CPU and
   process limits.
5. The relay pins the job signer's public key. The signer publishes it to the
   `signer-pub` volume, which only the signer writes and only the relay mounts
   (read-only). The key never comes from the API, so a compromised API cannot
   choose the key the relay trusts.
6. When the relay enrolls, the platform designates it as a feed relay and
   writes a critical admin audit row. A new installation starts in relay mode.
   An existing installation keeps its feed delivery mode: open Console >
   System > Feed delivery and choose Relay, where the relay is already ticked.
7. The firewall role lets the relay's network (`relay_egress`) reach public
   addresses on tcp/443 only. The API's outbound access is not widened.

**Re-running is safe.** Once the relay has enrolled (its identity is in the
`relay-sensor-data` volume), no token is issued again. Before that, a token
older than 50 minutes (tokens live an hour) is replaced.

`openctem-verify` checks that the relay is enrolled, designated and online.
It also reports the age of the last relayed vulnerability-feed import, and the
delivery mode when the mode is not relay. While the relay has been running
for less than 15 minutes, a missing designation is a warning, not a failure.
A deploy, a rollback and a restore call `openctem-verify --deploy`: there a
relay that is revoked or cannot reach the platform is always a warning, so it
never undoes them. The monitor still alerts on it.

The relay reaches the platform at `openctem_feed_relay_sensor_api_url`
(default `https://<openctem_app_host>`), like any sensor. Behind Cloudflare
that path is the bypassed `/api/v2/sensor/*`. With the `loopback` ingress,
when that name resolves to this server or to a private address, add it to
`openctem_egress_allow` (for example `{ cidr: 192.0.2.10/32, port: 443 }`):
the egress policy otherwise blocks the host and private ranges.

## On another host

Run this on the platform server:

```bash
sudo openctem-relay-command              # or: -name relay-dc2 -ttl 15m
```

It prints one block. Paste that block on the relay host, which needs Docker
with compose v2. The block contains:

- the platform URL;
- a fresh single-use token, valid for 30 minutes and stored by the platform
  only as a keyed hash;
- the job signer's public key, read on the platform server from the signer
  (not from the API).

The block writes `~/openctem-relay/` (the env file under `umask 077`, a relay
local policy and a hardened compose file). It takes the seccomp profile from
the pinned image and starts the relay. The only secret in the block is the
single-use token. Each command writes an audit row. When the relay enrolls,
it is designated as for the first case.

Check it on the relay host:

```bash
docker compose -p openctem-relay logs relay-sensor   # "Enrolled: shared sensor", then "Feed relay: on"
```

The relay host needs HTTPS to the platform and HTTPS to the feed origins
(`github.com` and its release asset hosts `release-assets.githubusercontent.com`
and `objects.githubusercontent.com`, or your mirror). It needs nothing else.

## Limits and notices

- At most three relay sensors are designated; two give redundancy. A fourth
  one enrolls but is not used, and the Feed delivery page names it. To use it,
  untick another relay there and save.
- Only platform sensors relay. A token from `openctem-relay-command` always
  makes a platform (instance) sensor, never an organization's sensor.
- Both ways need an OpenCTEM release flagged `relay_tokens` in `versions.yml`.
  The checks refuse `openctem_feed_relay_sensor` for an older release, and
  `openctem-relay-command` says so.
- The console's "Issue token" under Scanning > Platform sensors stays for other
  shared sensors. It does not give a relay the signer key, so do not use it for
  relays.

## Upgrade

The relay image is pinned in `versions.yml` (`openctem_sensor_relay_version`,
`openctem_sensor_relay_image`). Bump both together with a sensor release; the
next OpenCTEM stage verifies the new digest and recreates the relay, which
keeps its identity. CI runs
`tests/relay-image.sh` when these pins change: it checks the signature and
starts the image once, locked down. With a registry mirror (`openctem_registry_mirror`), copy
the relay image to `<mirror>/sensor` with its digest preserved
(`skopeo copy --preserve-digests`). `scripts/mirror-images.sh` does not copy it.
