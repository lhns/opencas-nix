# 4. Boot does not wait for the caches; consumers gate themselves

Status: Accepted (2026-12). Consumer guidance superseded by [ADR 5](0005-consumers-check-their-own-cores.md).

## Context

Upstream's `open-cas.service` is `Before=` and `RequiredBy=` `local-fs-pre.target` and `local-fs.target`, with
`OnFailure=emergency.target` (`isolate`), and `casctl settle` waits up to 1780 s. In a lab test a missing
cache device held the whole boot for 29 min 43 s with no network or SSH and no message. Then the host went to
emergency mode with a locked root, so only a power cycle got it back. That protects filesystems mounted from cas
devices, but on a Ceph host nothing in fstab uses them: the only consumers are the OSDs.

## Decision

The module defines `open-cas.service` itself (drop-ins cannot remove dependencies) without any ordering against
`local-fs*`/`sysinit` and without `OnFailure=`. It is wanted by `multi-user.target`, waits `settleTimeout` (default
300 s), and names the missing caches and cores on the console and in the journal. Consumers order themselves
`After=open-cas.service` and skip their start with `ExecCondition=systemctl is-active open-cas.service`.

## Consequences

- A missing cache leaves the host reachable, and recovery needs no reboot: `systemctl restart open-cas.service`, then
  start the consumers.
- A consumer that does not gate itself (e.g. an fstab mount on a cas device without `x-systemd.requires=`) can start
  without its cache. LVM's devices file and `scan_lvs = 0` still keep VGs off the raw cores.
- A cache that takes longer than `settleTimeout` to load fails the unit and leaves its consumers stopped until the restart.
