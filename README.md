# nagios-agent

NRPE agent for the crunchtools fleet. It is the half of the monitoring
system that actually looks at things: the Nagios server (`crunchtools/nagios`)
decides *when* to ask and *who* to wake, and this image answers the questions.
It ships a UBI 10 minimal base, the NRPE daemon, and the check plugins that read
`/proc`, talk to the podman socket, and probe local services.

Two daemons run from this one image, deliberately. Splitting them keeps a slow
check from starving a fast one — the failure that motivated the split is
documented in `nrpe-dependency.cfg` on the server.

| Port | Unit | Workload | Contract |
|------|------|----------|----------|
| 5666 | `nagios-agent.crunchtools.com` | `/proc` reads, filesystem stats, local socket connects | Milliseconds. Must keep answering — these are the checks that explain an outage. |
| 5667 | `nagios-agent-ctr.crunchtools.com` | `podman inspect`/`stats`, external API calls | Allowed to degrade. |

Each pool watches the other's container for unexpected restarts, so neither
daemon is the sole witness to its own death.

## Capabilities

1. **Host metrics** — CPU with iowait/steal, disk I/O, network throughput and
   memory, read straight from `/proc` with no `sysstat` dependency.
   `check_cpu_stats.sh`, `check_diskio.sh`, `check_net_throughput.sh`,
   `check_mem.sh`.
2. **Container state** — running/not, memory against a cap, and unexpected
   restarts, all via the podman socket the agent already has.
   `check_container_running.sh`, `check_container_memory.sh`,
   `check_container_restart.sh`.
3. **Supply chain** — Quay tag staleness and whether an image is being pulled
   from the source you think it is. `check_quay_staleness.sh`,
   `check_quay_pull_source.sh`. Whether every image's newest release reached
   Quay (the only registry since constitution 1.39.0), `check_registry_drift.sh`.
4. **Credential liveness** — Google OAuth grants tested by asking the backend
   container to exercise its own refresh token, so the agent never reads a
   credential. `check_google_oauth.sh`. Postiz channel tokens, read from its
   own database, `check_postiz_tokens.sh`. OpenRouter spending limits,
   read by the container that holds each key, `check_openrouter_key.sh`.
5. **Edge and local services** — Cloudflare zone traffic (GraphQL Analytics)
   and incidents on the components we use, systemd unit drift,
   local TCP reachability. `check_cloudflare_status.sh`,
   `check_cloudflare_global.sh`,
   `check_systemd_units.sh`, `check_tcp_local.sh`. A FUSE mount that is
   mounted and still answers a listing (`check_fuse_mount.sh`), a SQLite
   index that is not empty (`check_sqlite_rows.sh`), and mcp-trove's last
   nightly index run, from its JSON summary (`check_trove_run.sh`). A marker line in one
   source's central syslog (Exedore's CI job cap), `check_syslog_pattern_count.sh`.
6. **Backup freshness** — the weekly pCloud dumps by age and size floor
   (`check_backup_freshness.sh`), the personal pCloud rotations by the markers
   `crunchtools/pbs` writes after each sync
   (`check_personal_backup_freshness.sh`), both judged from a status file that
   `backup-freshness-collect.sh` writes to `/var/lib/nagios-agent` with a 120s
   pCloud budget, started detached by the checks themselves, and the nightly in-container dumps read on disk
   under `/var/srv` before they ever reach pCloud (`check_nightly_dump.sh` +
   `srv-nightly-dump-collect.sh`). The nightly check escalates to root via
   `podman_exec.sh`, the same split the drift checks use, because one service
   writes its dump `0600`.

   Freshness is the wrong instrument for a rotation that is still *running*.
   Since RT #1594 every rotation holds a systemd block shutdown inhibitor for
   its whole run, so one that never finishes blocks OS updates for ever —
   and the freshness checks judge markers written at COMPLETION, with 16 and
   100 day thresholds, so a run wedged at hour three looks exactly like one
   that never started. `check_backup_rotation_progress.sh` is the "right now"
   half. It calls a rotation stuck only when *neither* rclone's byte counter
   *nor* the container's CPU time has moved for its window, because a personal
   rotation deep in a `--delete-during` pass can sit on one byte figure for
   hours while still working — measured on 2026-11-09 — and bytes alone would
   have paged for a backup that was merely slow.
7. **Outside calls off the hot path** — the checks in the table below make no
   outside call inside NRPE's timeout (constitution XVI). A collector does the reads with a
   generous budget and a timeout per item, keeps an item's last good answer
   through a failed read, and writes a status file atomically to
   `/var/lib/nagios-agent`; the check judges the file with its old thresholds
   and starts the collector detached (`podman_exec.sh --detach`) when the file
   is due. UNKNOWN "collector stale" means the file is missing or older than a
   few check intervals. Shared pieces live in `collector-lib.sh`.

   `rotation-progress-collect.sh` is on this list for a different reason: every
   call it makes is the local podman socket, and what it is off the hot path
   *for* is a **baseline**. CPU time is a cumulative counter, so one sample of
   it cannot tell a slow rotation from a wedged one; two samples five minutes
   apart can.

   | Collector | Checks | Kick / stale |
   |-----------|--------|--------------|
   | `backup-freshness-collect.sh` | backup freshness, personal backups | 20m / 2h |
   | `cloudflare-collect.sh` | CF zones, Cloudflare global status | 2m / 10m |
   | `quay-collect.sh` | Quay staleness | 2m / 10m |
   | `registry-drift-collect.sh` | Registry drift | 30m / 3h |
   | `deploy-drift-collect.sh` | Deploy drift | 30m / 3h |
   | `config-drift-repos-collect.sh` | Config drift cross-repo | 30m / 3h |
   | `google-oauth-collect.sh` | OAuth refresh token | 2m / 10m |
   | `rotation-progress-collect.sh` | Backup rotation progress | 4m / 30m |
   | `skills-sync-collect.sh` | Skills sync dolza, exedore | 5m / 1h |
   | `seat-fence-collect.sh` | Seat Fence dolza, breetai, exedore | 3m / 30m |
8. **Configuration drift, three doors** — `/srv` against its own git
   (`check_git_drift.sh`), `/etc` against its `/srv` copy
   (`check_unit_drift.sh`), and a deployed config file against any OTHER git
   repo that also carries it (`check_config_drift.sh`). The third exists
   because the first two are single-repo by construction: a file with two git
   homes looks clean from inside either one, right up until someone syncs from
   the wrong one and production changes. Git, unit, plugin and registry drift
   stay OK for 4h after the drift starts, dated from file mtimes or the
   registry push, so a deploy in progress is not an alert.
9. **The deploy robot and its release follower** — `check_deployer.sh` watches
   the holds crunchtools/deployer places after a rollback and the guard that
   honours them; `check_release_follow.sh` warns on a follower ticket stalled
   where nobody reads it, a pass that did not end ok, or a follower that has
   not run in 3h. `check_deploy_drift.sh` reads the same follower file to warn
   when a deployer-registry service has run behind its `:latest` for over
   24h, with no registry or podman read of its own.
10. **Seats' skills** — `check_skills_sync.sh <host>` says whether every
   seat on Dolza and Exedore runs current josui-skills (crunchtools/developer#42).
   Neither host has an agent, so the seats' sync markers come by pCloud
   (`pcloud:Backups/Monitoring/SkillsSync`, copied by each host's `skills-sync-push`
   timer), the route Cold Copy Freshness takes. One service per host, worst seat
   first: WARNING after 1h of HEAD differing from origin/main, CRITICAL after
   6h, and WARNING for a seat in `skills-sync.conf` whose marker is missing or
   older than 45m, or whose last good fetch is over 1h old.
11. **Exedore's OpenBao** — `check_openbao_remote.sh <host>` is `check_openbao`
   for a host with no agent. Exedore's `openbao-health-push` timer
   (crunchtools/openbao) copies its `/v1/sys/health` verdict and newest raft
   snapshot time to `pcloud:Backups/Monitoring/OpenBao`. Sealed, uninitialised or
   unreachable is CRITICAL. A snapshot older than 26h is WARNING, and one older
   than 50h, or none at all, is CRITICAL. A marker older than 45m is WARNING,
   and one older than 6h, or none, is CRITICAL.
12. **Seats' egress fence** — `check_seat_fence.sh <host>` says whether each
   host's seat egress fence is loaded, current and verified (a1038). The fence
   lives in each seat's own netns on Dolza and breetai, and in two host tables
   on exedore, where only a local process can see it and none has an agent; a
   `seat-fence-push` timer on each runs the host-side check every 5m and copies
   its verdict to `pcloud:Backups/Monitoring/SeatFence`, read by
   `seat-fence-collect.sh` here. One service per host. A seat unfenced, in a
   pod, or sharing a namespace is CRITICAL; a missing or old marker is CRITICAL
   on the servers (dolza, exedore) and only WARNING on breetai, the laptop that
   is off for days.

Status markers (10, 11, 12) read from `pcloud:Backups/Monitoring/<X>` and fall
back to the old `pcloud:Monitoring/<X>` folder (a2615), so a host whose writer
has not moved yet is still seen; the new path wins when both carry a marker.

## Quick start

The image is not useful on its own — it needs a server to ask it questions.

```bash
podman run -d --name nagios-agent.crunchtools.com \
  --network=host --pid=host --privileged --memory=1g --memory-swap=1g \
  -v /srv/<service>/config/nrpe-host.cfg:/etc/nagios/nrpe.cfg:ro,Z \
  -v /srv/<service>/config/scripts:/usr/local/nagios/libexec:ro,Z \
  -v /srv/<service>/data:/var/lib/nagios-agent:Z \
  -v /run/podman/podman.sock:/run/podman/podman.sock \
  quay.io/crunchtools/nagios-agent:latest
```

Test any check the way Nagios does, which is the only test that counts:

```bash
check_nrpe -H 10.88.0.1 -p 5666 -c check_mem
```

## Configuration

Per constitution XIV, configuration is **not** baked into the image. The
deployed agent bind-mounts `/srv/<service>/config/` over
`/usr/local/nagios/libexec`, so **`/srv` is what actually runs** and the image's
own copy of a plugin is shadowed. Edit here, deploy there.

Per constitution XVII, no credential, mail address or account-scoped identifier
belongs in this repo — it is public. Plugins take an opaque key and resolve the
real value host-side:

```bash
check_cloudflare_status.sh <domain>       # -> /etc/nagios/cloudflare-zones.conf
check_google_oauth.sh      <account-key>  # -> /etc/nagios/google-accounts.conf
```

`deploy/nagios-agent/*.conf.example` shows the shape of each file. The real ones
live on the host and are committed to the private `/srv` repo.

| Path | What it is |
|------|------------|
| `deploy/nagios-agent/nrpe-host.cfg` | Command definitions for the `:5666` pool |
| `deploy/nagios-agent/nrpe-ctr.cfg` | Command definitions for the `:5667` pool |
| `deploy/nagios/*.cfg` | Nagios **server** service definitions that pair with these plugins |
| `deploy/systemd/*.service` | Both agent units as deployed |
| `*.conf.example` | Host lookup tables — shape only, never values |

## Writing a check

Constitution XVI governs these; the short version:

- **Standalone.** It must run via `check_nrpe` and give Nagios's answer. No
  dependency on an MCP server, an agent, or any orchestration layer — if the
  gateway is down, a check built on it goes blind exactly when it is needed.
- **Deterministic.** A stat call, a date comparison, a plain conditional. Never
  ask a model for the verdict. Non-determinism belongs in *remediation*.
- **Credential-free where it can be.** A file mtime or a Unix socket beats an
  API call with a token. To read another container's state, use the podman exec
  socket rather than bind-mounting its SELinux-labeled data.
- **Bounded.** You are running inside a memory cap and an NRPE
  `command_timeout`. Know your peak RSS and wall time. RT #1459 was a plugin
  sitting at 96% of the cap, and it OOM-killed the daemon seven times in a day.
- **Exercise every branch** through `check_nrpe` before calling it done — OK,
  WARNING, CRITICAL and the unknowns — not just the happy path.

## Development

```bash
podman build -t nagios-agent:test -f Containerfile .
RUNTIME=podman IMAGE=nagios-agent:test ./tests/test-image.sh
./tests/test-plugins.sh   # offline plugin tests, no image or socket needed
podman run --rm -v "$PWD":/src:rw,Z -w /src quay.io/crunchtools/gourmand:latest --full .
```

Plugins are tracked `100755` and the Containerfile chmods them with a glob. Do
not reintroduce an explicit file list — the previous one silently fell five
plugins behind and shipped them non-executable.

CI runs the build, `tests/test-image.sh`, Gourmand (blocking) and Gatehouse
(advisory) on every pull request.

## Documentation

| Page | Contents |
|------|----------|
| [`CHANGELOG.md`](CHANGELOG.md) | Release history |
| [`crunchtools/constitution`](https://github.com/crunchtools/constitution) | Universal rules; XVI (monitoring) and XVII (secrets) apply most here |
| [`crunchtools/nagios`](https://github.com/crunchtools/nagios) | The server that queries this agent |

## License

AGPL-3.0-or-later.
