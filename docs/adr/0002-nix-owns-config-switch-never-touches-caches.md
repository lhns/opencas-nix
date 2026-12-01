# 2. Nix owns the Open CAS config; a switch never touches running caches

Status: Accepted (2026-12)

## Context

A cache holds dirty data. `casadm --start-cache --force`, `--stop-cache` or detaching a core on a running cache loses or
flushes it. `nixos-rebuild switch` stops and starts every changed unit by default, and the units' drop-ins change with
the package, kernel and core list.

## Decision

`/etc/opencas` is generated from options. The units that load, stop or initialize caches are never restarted or
stopped by a switch (`restartIfChanged`, `stopIfChanged`, `X-StopOnRemoval` off). Boot loads only; initialization is
limited to `opencas-init.service` (opt-in, blank devices, one-time marker) or a manual `casctl init`.
`opencas-apply.service` re-applies the runtime-changeable settings (IO classes, policies, flush skip) to running caches.

## Consequences

- Cache mode, line size, cores and new caches are not applied by a switch; they need a manual command or a reboot.
- Package and kernel module updates take effect at the next boot.
