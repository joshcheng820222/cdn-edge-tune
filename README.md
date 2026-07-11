# CDN Edge Tune

Conservative Linux TCP tuning for HTTP/HTTPS reverse proxies and CDN edge nodes.

This project was built for a mixed GoEdge fleet ranging from a 400 MB VPS to a 112-core dedicated server. It deliberately avoids the risky parts commonly found in generic “one-click TCP optimization” scripts:

- no global MSS-clamp firewall rule
- no forced IP forwarding
- no blanket RPS/RFS changes
- no “5% of all RAM per socket” calculation
- no kernel replacement
- no unattended network downloads or self-update

## What it changes

- BBR + `fq` when the running kernel exposes BBR; otherwise keeps `cubic + fq_codel`
- listen and SYN queues
- bounded TCP/socket buffer ceilings
- MTU probing
- TCP slow-start-after-idle, SYN cookies, TIME_WAIT reuse
- local ephemeral port range
- conntrack capacity when conntrack is available
- system and login-session file descriptor ceilings

## Profiles

The default profile is selected from live RAM and CPU data.

| Profile | Typical host | Buffer ceiling | `somaxconn` | Conntrack |
|---|---|---:|---:|---:|
| `tiny` | < 700 MB | 8 MiB | 4,096 | 65,536 |
| `small` | 700 MB–4 GB | 16 MiB | 8,192 | 131,072 |
| `medium` | 4–16 GB | 32 MiB | 16,384 | 262,144 |
| `large` | ≥16 GB or ≥16 CPUs | 64 MiB | 32,768 | 524,288 |

## Install

Review first, then install locally:

```bash
sudo install -m 0755 cdn-edge-tune.sh /usr/local/sbin/cdn-edge-tune
sudo cdn-edge-tune status
sudo cdn-edge-tune render
sudo cdn-edge-tune apply
```

Explicit profile:

```bash
sudo cdn-edge-tune apply small
```

## Commands

```text
cdn-edge-tune status
cdn-edge-tune render [profile]
cdn-edge-tune apply [profile]
cdn-edge-tune verify [profile]
cdn-edge-tune rollback
```

`apply` creates a one-time backup under `/var/lib/cdn-edge-tune/backup/`. `rollback` removes the managed files, restores any files that existed at those exact paths, then reloads the host's original sysctl stack.

The active configuration is written to:

```text
/etc/sysctl.d/99-zz-cdn-edge-tuning.conf
/etc/security/limits.d/99-cdn-edge-tuning.conf
```

The `99-zz-` name intentionally loads after common legacy files such as `99-snell.conf`, avoiding ambiguous boot-time override order.

## Important operational notes

- Existing processes keep their current `nofile` limit. Restart the CDN process during a maintenance window if it needs the new login/service limit. A systemd unit's own `LimitNOFILE=` still takes precedence.
- RPS/RSS/IRQ tuning is hardware-specific. Inspect NIC queue count, IRQ affinity and NUMA topology before changing it; this script does not guess.
- The tool does not remove pre-existing tuning files. Its own late-loading sysctl file provides deterministic values while preserving rollback and auditability.
- Always canary one edge node before fleet rollout.

## License

MIT
