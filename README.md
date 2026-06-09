# wolnut for OpenWRT (BusyBox / POSIX sh)

A small, dependency-light port of [wolnut](https://github.com/hardwarehaven/wolnut) for OpenWRT routers.
Same idea as the original: it watches a UPS through NUT and, once an
outage clears, sends **Wake-on-LAN** packets to the clients that were online
when the power died. It does **not** shut anything down — that stays the job of
NUT's `upsmon`/`upssched` on each client.

The whole service is one POSIX-sh script. It adds no Python and no libraries; it
relies only on system tools you already need: `upsc` (NUT), a WOL sender, and
`ping`.

## Requirements

Install on the router:

```sh
opkg update
opkg install nut-utils        # provides `upsc`
opkg install etherwake        # or: wol / wakeonlan / owut (any one)
```

`ping`, `sh`, `awk`, `sed`, `date`, `logger` and procd are part of a base
OpenWRT image — nothing else is needed.

## Install

```sh
# from this directory, copied to the router:
install -m 0755 wolnut.sh   /usr/bin/wolnut.sh
install -m 0644 wolnut.conf.example /etc/wolnut.conf   # then edit it
install -m 0755 wolnut.init /etc/init.d/wolnut

vi /etc/wolnut.conf            # set UPS, CLIENTS, WOL_IFACE...

service wolnut enable
service wolnut start
logread -e wolnut              # watch it run
```

## Configuration

`/etc/wolnut.conf` is a plain shell key=value file (see
[`wolnut.conf.example`](wolnut.conf.example) for the full annotated list). Key
settings:

| Setting | Default | Meaning |
|---|---|---|
| `UPS` | `ups@localhost` | UPS name passed to `upsc` |
| `NUT_USERNAME` / `NUT_PASSWORD` | empty | optional NUT auth |
| `POLL_INTERVAL` | `10` | seconds between checks on AC power (2s on battery) |
| `RESTORE_DELAY_SEC` | `30` | wait after power returns before waking |
| `MIN_BATTERY_PERCENT` | `20` | require battery ≥ this before waking |
| `CLIENT_TIMEOUT_SEC` | `360` | give up waking a client after this long |
| `REATTEMPT_DELAY` | `30` | min seconds between WOL retries per client |
| `LOG_LEVEL` | `INFO` | `DEBUG`/`INFO`/`WARN`/`ERROR` |
| `STATE_FILE` | `/tmp/wolnut.state` | state path (see note below) |
| `WOL_IFACE` | `br-lan` | interface for etherwake-style tools |
| `WOL_TOOL` | auto | force a specific WOL tool |
| `CLIENTS` | — | one `name\|host\|mac` per line; `mac` may be `auto` |

**State file:** `/tmp` is tmpfs, so it survives a daemon restart (crash/respawn)
with zero flash writes, but is cleared on reboot. Point `STATE_FILE` at
persistent storage if you want resume-across-reboot; writes only happen when the
tracked state actually changes, so flash wear stays minimal either way.

## Screenshots

> $ logread -e wolnut

<img width="1341" height="577" alt="Screenshot 2026-06-09 at 4 22 04 PM" src="https://github.com/user-attachments/assets/26b61a46-5a77-477c-9c99-1c11dfe2291a" />


## How it behaves

1. Poll `upsc` for `ups.status` and `battery.charge`.
2. Ping each client to track online/offline.
3. On `OB` (on battery): snapshot which clients were online, then poll fast (2s).
4. On `OL` (restored): wait until battery ≥ `MIN_BATTERY_PERCENT`, then wait
   `RESTORE_DELAY_SEC`, then send WOL to each client that *was* online but isn't
   back yet — retrying every `REATTEMPT_DELAY`s, giving up after
   `CLIENT_TIMEOUT_SEC`. Clients that were already off are skipped.
5. If the daemon was restarted mid-outage, it resumes the wake phase on startup.

## Differences from the Python version

- Config is key=value shell instead of YAML; clients are `name|host|mac` lines.
- State is a small line-based file (atomic temp+rename, written only on change)
  instead of JSON.
- WOL is delegated to an installed tool (`etherwake`/`wol`/`wakeonlan`/`owut`)
  instead of a Python library.
- `mac: auto` resolves from `/proc/net/arp` (no `arp` binary required).
- NUT is queried only via `upsc` (no direct-TCP fallback).


## Credits

[@hardwarehaven](https://github.com/hardwarehaven) For creating a solid solution taking care of all the edge-cases.
