# 3. A host-local override of the Open CAS config, merged at runtime

Status: accepted (owner decision 2026-12-06). Amends ADR 2 for hosts that set `services.opencas.runtimeOverrideFile`:
there, Nix no longer alone owns `/etc/opencas`, and cores and IO classes can change without a rebuild.

## Context

ADR 2 makes `/etc/opencas` a pure function of the Nix options, so every core added or removed and every IO class edit
on a running host meant a commit, a rebuild and a switch (and a write-back to the repository). The tools that make
those changes (disk replacement, IO class tuning) need a change that is effective at once and survives a reboot,
without a key to the repository.

## Decision

The base stays in `services.opencas.caches`. A JSON file at `runtimeOverrideFile` holds deltas (core add, replace and
removal per id, IO class lists), and `opencas-config` (one stdlib Python file) renders base plus override into
`/run/opencas`; `/etc/opencas/opencas.conf` and the CSVs link there. The same renderer builds the base-only
`generatedEtc` at build time, so one implementation produces both. `opencas-render.service` renders at boot before the
caches load, `opencas-apply.service` renders again (with pruning) on every run. A broken override is never fatal: the
base is rendered, the units fail visibly and every edit is refused until the file is fixed or deleted. The guarantees
of ADR 2 stay: a switch restarts or stops none of the cache units, and `open-cas.service` only `Wants` the render.

## Consequences

- An edit changes the file only; the caller restarts `opencas-apply.service`. Cores are still attached by a boot (or by
  hand with `casadm`), never by a switch.
- Entries the base later satisfies are pruned at the next apply, so the file shrinks as the repository catches up.
- A rejected override at a reboot renders the base. Cores the override removed return to the conf but not to the cache
  (`casadm --try-add` only attaches cores the cache's metadata knows; one seen before the cache loads stays in the core pool,
  held open, until `casadm --remove-detached`). Cores it added are missing from the conf, so one
  whose device shows up after the cache loaded is not attached; LVM's filter falls back to the base; `casctl settle` may
  wait for a removed non-lazy core. For a switch, a pre-switch check (`opencas-config check` against the new
  `declared.json`, `system.preSwitchChecks`, bypass `NIXOS_NO_CHECK=1`) refuses a base that conflicts with the override.
  After a hand edit, fix or delete the file before rebooting.
- The override file must be on the root filesystem. LVM's `global_filter` stays base-only (evaluated at build time).
- `opencas.conf` is no longer a Nix store file on those hosts; read `generatedEtc` for the base.
