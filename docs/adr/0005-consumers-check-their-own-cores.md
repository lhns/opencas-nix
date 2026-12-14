# 5. Consumers check their own cores; runtime only loads caches

Status: Accepted (2026-12). Supersedes the consumer guidance of ADR 4 (`ExecCondition` on `open-cas.service` being
active, recovery by restarting it). ADR 4's boot decision stands.

## Context

ADR 4 let consumers gate on `open-cas.service` being active. A lab test with a downstream host config showed three
problems with that:

- **Too coarse:** one missing cache held every consumer on the host.
- **Blind to cores:** a missing lazy core does not fail settle, so the gate passed. Configs often make every core
  lazy.
- **Recovery needed bookkeeping:** a restart of the unit, plus records of what was skipped. `Result=exec-condition`
  does not survive a daemon-reload, and a start of an already active target does not pull its skipped units in again.

A consumer that waits inside its start job (`ExecStartPre` polling) is no better. A unit ordered before a target holds
that target, and `multi-user.target`, as long as it waits, and so does any caller of a synchronous `systemctl start`.

## Decision

- **A consumer checks the state of its own devices at each start:** every core under it is `Active` in `casadm -L`, and
  it uses no raw cache or core device (`opencas-config raw-devices`).
- **If not ready, it skips the start** (`ExecCondition`), so the start job ends at once.
- **A separate unit waits** and starts the consumer once the check passes, and ends with any stop of the consumer
  (`PartOf=`).
- **Runtime only ever loads caches.** The udev loader and settle run `casadm --start-cache --load`, never `--force`;
  only `opencas-init` (`initializeBlankCaches`) formats, and `opencas-apply` never starts a cache. A blank or wiped
  device, or a disk with no metadata, in a cache's place stays unloaded, and its cores stay in the core pool without
  a cas device. An Inactive core of an Incomplete cache has no cas device either.

## Consequences

- One missing cache or core holds only its own consumers. A cache or core that comes back (hotplug, udev load) needs
  no command.
- `open-cas.service` is boot wait and reporting; recovery does not depend on its state. A late cache still needs
  `opencas-apply` to run again (the waiting unit can restart it before starting its consumer).
- Consumers that order themselves `After=open-cas.service` still start only after settle: seconds normally, up to
  `settleTimeout` with a cache missing.
