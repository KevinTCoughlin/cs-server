# Sandbox pass: defense in depth for HLDS

CS 1.6 runs on GoldSrc (HLDS), which is old and no longer maintained. The
December 2026 Source 1 network RCE does not affect GoldSrc, but this pass
limits what a future HLDS bug could do. It adds three things to a VPS set up by
`ops/bootstrap-vps.sh`:

1. **Quadlet drop-ins** (`quadlet/`). Installed as
   `~cs/.config/containers/systemd/<unit>.container.d/50-sandbox.conf`, so
   image bumps by `cs-server-update` and `install.sh` never conflict with them.
   On top of what the units already have (no capabilities, read-only root,
   no-new-privileges, non-root user, MemoryMax), they add:
   - `/tmp` and `/dev/shm` as `noexec,nosuid,nodev` tmpfs with size caps.
     steamclient needs a writable `/dev/shm`: if it is read-only, you get
     `failed to shm_open /u10001-ValveIPCSharedObj-Steam`.
   - `ReadOnlyTmpfs=false`, so `/run` and `/var/tmp` become read-only.
   - `PidsLimit=128`. HLDS uses about 20 tasks; the default is 2048.
   HLDS needed no capabilities. It writes only to `/tmp` (FIFO, metrics),
   `/dev/shm` and the state volume.
2. **Egress filter** (`firewall/`). The `inet cs_egress` table is loaded by
   `cs-server-egress.service` from `/etc/cs-server/egress.nft`, the same
   pattern as `cs-server-firewall.service`. It only matches sockets owned by
   the game user. Rootless Podman's pasta sends container traffic through host
   sockets owned by that user. Allowed traffic:
   - established/related
   - DNS to the resolvers in `/etc/resolv.conf`
   - TCP 80/443
   - Steam: TCP 27015-27050, UDP 27000-27050
   - TCP 22 to GitHub's `git` ranges (records push)
   - loopback only to the game ports (idle checks) and FastDL
   Dropped: RFC1918, 100.64.0.0/10 (Tailscale), link-local, multicast, all
   IPv6 except loopback, and everything else, with a rate-limited
   `cs-egress-drop:` kernel log line.
   **Limitation:** TCP 80/443 stay open to any public address, because GitHub,
   GHCR, the backup worker and Steam's web endpoints sit behind CDNs. uid
   matching cannot tell HLDS apart from the user's own update and backup jobs.
   Observed at Steam startup: TCP 27018, 443 and 80 to Valve and Akamai.
3. **Audit exec alerts** (`audit/`, `systemd/`).
   - `55-cs-sandbox.rules` logs failed `execve` calls by the container uid
     (subuid base + 10001 - 1). These are rare, and they are what a payload
     dropped into a noexec tmpfs hits. Bootstrap rewrites
     `50-cs-hardening.rules`, so these rules stay in their own `55-` file.
   - `cs-exec-check` runs every minute from a timer. It keeps
     `-F ppid=<hlds_linux pid>` exec rules pointed at the current HLDS
     processes, because hlds_linux never starts programs. It also logs
     `cs-exec-alert` warnings to the journal (`journalctl -t cs-exec-alert`)
     for new events.
   - Nothing matches in normal operation: no churn from health checks, and
     audit log growth was flat. Rules can't exclude container binaries by
     `exe=`, because those paths live in the user's overlay mount namespace.
     That is why it uses ppid and failed-exec rules instead of a broad execve
     rule.

The checked-in nftables file has placeholders (`@CS_UID@`, `@HOST_IP@`,
`@RESOLVERS@`, `@GITHUB_GIT_V4@`). The apply script fills them on the host.
Nothing in this directory is a host address.

## Apply

```bash
sudo ./ops/sandbox/apply-sandbox.sh --dry-run      # show what would change
sudo ./ops/sandbox/apply-sandbox.sh                # backs up to /root/sandbox-backup-<ts>/
```

`ops/bootstrap-vps.sh --sandbox` (`CS_SANDBOX=1`) runs the same script after
the firewall and audit steps. The flag is off unless you pass it, so a later
bootstrap does not touch the filter.

The script:

- restarts a unit only when its drop-in content changed, and only after two
  `humans=0` A2S samples, under `/run/lock/cs-server-maintenance.lock`. One
  busy game port skips every restart, including FastDL
- refuses an nft file that fails `nft -c`
- loads egress under a 5-minute auto-revert only when the rendered rules
  differ from the file already installed. Confirm from a **new** SSH login:
  `sudo systemctl stop cs-egress-autorevert.timer`
- reads GitHub's ranges from api.github.com/meta at apply time. Re-run it if
  the records push starts logging drops. If that fetch fails and a rules file
  is already installed, the installed rules stay

A second run that finds the same drop-ins, the same rendered egress file and
the same audit files does not restart units, does not reload nftables and does
not arm another auto-revert.

Options: `--no-restart`, `--skip-egress`, `--skip-audit`. Overrides:
`CS_USER`, `CS_HOST_IP`, `CS_RESOLVERS`, `CS_IMAGE_UID`.

## Rollback

```bash
rm ~cs/.config/containers/systemd/*.container.d/50-sandbox.conf
sudo -u cs XDG_RUNTIME_DIR=/run/user/$(id -u cs) systemctl --user daemon-reload   # restart units when idle
systemctl disable --now cs-server-egress.service    # deletes table inet cs_egress
rm /etc/cs-server/egress.nft /etc/systemd/system/cs-server-egress.service
systemctl disable --now cs-exec-check.timer
rm /etc/audit/rules.d/55-cs-sandbox.rules /usr/local/sbin/cs-exec-check /etc/systemd/system/cs-exec-check.*
augenrules --load; systemctl daemon-reload
# remove the run-time ppid rules: auditctl -D, then augenrules --load
```

Emergency: `nft delete table inet cs_egress` touches only the game user's
outbound traffic, never sshd or root.

## Follow-ups, not in this pass

- A grep-free `scripts/healthcheck.sh` (a bash loop over `/proc/*/comm`), so a
  health check is one exec instead of two. That file is baked into the image,
  so it is a separate change.
- `ct state invalid drop` (no log) before the egress log rule, for late
  packets from expired FastDL TCP flows. The rules verified on the VPS do not
  have that line; adding it would make the next apply reload the table.
