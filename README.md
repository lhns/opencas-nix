# opencas-nix

[Open CAS](https://github.com/lhns/open-cas-linux) block caching for NixOS: the kernel module, `casadm`/`casctl`, udev
rules and units, and a NixOS module that generates `/etc/opencas/opencas.conf` from options. It builds the
[lhns fork](https://github.com/lhns/open-cas-linux), which adds a per-IO-class cache mode, flush skipping and bio coalescing (tag `v26.03.3+mode.7`), pinned as the
`open-cas-src` input. `casadm -V` and the module report `26.03.3.1059.release`, the version the fork's DKMS build of that tag
reports (the build number is recorded in `nix/pkgs/open-cas/common.nix`; CI recomputes it from the tag). Decisions are in [`docs/adr/`](docs/adr).

Originally part of [lhns/ceph-nix](https://github.com/lhns/ceph-nix), which now consumes it as a flake input.

## Outputs (x86_64-linux)

- `overlays.default`: `pkgs.open-cas` (userspace) and `open-cas` in every `linuxPackages` set (kernel module).
- `packages.{open-cas, open-cas-kmod, default}`: userspace and the module for the default kernel.
- `nixosModules.{opencas, default}`: `services.opencas`; the module adds the overlay itself.
- `checks`: `opencas`, `override` and `missing-cache` (VM tests), `opencas-config-unit`, `open-cas-kmod-*` (5.10, 5.15, 6.1, 6.6, 6.12, 6.18), `formatting`.

## Usage

```nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  inputs.opencas-nix = {
    url = "github:lhns/opencas-nix";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { nixpkgs, opencas-nix, ... }: {
    nixosConfigurations.host = nixpkgs.lib.nixosSystem {
      modules = [
        opencas-nix.nixosModules.opencas
        {
          services.opencas = {
            enable = true;
            initializeBlankCaches = true;
            caches."1" = {
              device = "/dev/disk/by-id/nvme-EXAMPLE";
              mode = "wb";
              cores = [ "/dev/disk/by-id/wwn-0x123456789abcdef0" ]; # /dev/cas1-1
            };
          };
        }
      ];
    };
  };
}
```

## The module

`services.opencas.caches` maps a cache id to `device`, `mode`, `cacheLineSize`, `flushSkip`, `cleaningAlru`, `extraFlags`, `ioClasses`,
`lazyStartup`, `ioClassFile`, `ioClassFileInConf` and `cores`. LVM is taught about `/dev/cas*` devices and the raw devices are hidden from it, and a shutdown with active
LVs on a cas device does not leave the cache dirty. `initializeBlankCaches` creates a cache once on a device without any
signature (a marker in `/var/lib/opencas` prevents ever formatting it again); without it, create the cache once with
`casctl init`. Devices must be `/dev/disk/by-id` or `by-path` links.

- `ioClasses[].cacheMode` writes the fork's 5th CSV column (per-IO-class cache mode); the column is only emitted when a
  class sets it.
- `flushSkip = true` writes `flush_skip=yes` into the cache's extra fields. The fork's `opencas.py` applies it
  (`casadm --set-param --name flush-skip --enabled yes`) after every cache start or load, because the module keeps the
  switch in RAM only. Bio coalescing and queue plugging are always on and have no option.
- `cores` entries are a device path or `{ id; device; lazyStartup; seqCutoff }`. Without `id` a core takes its list
  position from 1; ids may have gaps (IO class rules name them) and must be unique per cache. `lazyStartup`
  (per core, default from the cache's `lazyStartup`) writes `lazy_startup=true`: boot does not wait for a missing
  device and the cache and the other cores come up. `seqCutoff = { policy; thresholdKiB; promotionCount; }` is set by
  `opencas-apply` after every boot and switch on attached cores.
- `ioClassFile` (default `/etc/opencas/ioclass-config-<id>.csv`) names the CSV; `ioClassFileInConf = false` leaves
  `ioclass_file=` out of `opencas.conf` (the file is still loaded by `opencas-apply`).
- `lvm.scanLvs` (default false) and `lvm.useDevicesFile` (default true) set `devices/scan_lvs` and
  `devices/use_devicesfile`. LVM owns `/etc/lvm/devices/system.devices`; the module never writes it.
- `shutdownWaitFor` (default `ceph-*@*.service`, `shutdownWaitTimeout` 600 s): `After=ceph.target` alone is not enough,
  because cephadm daemons are `PartOf=` and `Before=` their target, so the target's stop job finishes before the
  daemons stop. `open-cas-shutdown.service` therefore waits until no unit matches before it deactivates VGs and stops
  the caches. After `shutdownWaitTimeout` it logs a warning (journal tag `opencas-wait-units`) naming the units still
  active and goes on. The unit has no start timeout (`TimeoutStartSec=infinity`): the `casctl stop` flush must not be killed.
- `shutdownAfter` (default `[ "ceph.target" ]`): units stopped before the caches at shutdown. `open-cas-shutdown.service`
  runs after them, deactivates every VG that has a PV on a cas device and then `casctl stop`. Add any other consumer of
  a cas device.
- Shared read-miss lock: from `v26.03.3+mode.8` the fork's `cas_cache` parameter `shared_read_miss_lock` defaults to 1, so the
  module enables it without any option. Emergency off: `boot.extraModprobeConfig = "options cas_cache shared_read_miss_lock=0";`,
  then rebuild and reboot (or stop and load the caches). It is read at cache start/load only; it is not a tuning knob.
- `applyOnSwitch` (default true), see below.

### Boot and a missing cache

`open-cas.service` (defined by the module; upstream's unit is not installed) loads the caches and attaches the cores
early in boot, but nothing in the boot path waits for it ([ADR 4](docs/adr/0004-boot-does-not-wait-for-the-caches.md)):
it is not ordered before or required by `local-fs.target`, and has no `OnFailure=emergency.target`. If a cache or a
non-lazy core is missing, the host still comes up with network and SSH:

- After 30 s the unit names what is missing on the console and in the journal (priority err): the cache id, its device
  path (the by-id link carries the serial) and the cas devices held back with their core devices, or the missing core.
  After `settleTimeout` (default 300 s) it says so again and fails.
- A consumer of cas devices checks its own devices ([ADR 5](docs/adr/0005-consumers-check-their-own-cores.md)): at
  each start, every core under it must be `Active` in `casadm -L` (and none of its devices a raw cache or core,
  `opencas-config raw-devices`). If not, skip the start (`ExecCondition`, so the start job ends at once) and let a
  separate unit, `PartOf=` the consumer, poll and start it once the check passes. Don't wait inside the start job: a
  unit ordered before a target would hold the target and `multi-user.target`, and every synchronous `systemctl start`
  of it. A filesystem on a cas device needs `x-systemd.requires=open-cas.service` (and `nofail` if boot must not
  depend on it).
- Runtime only loads caches (`casadm --start-cache --load`, never `--force`). A blank or wiped device in a cache's place
  stays unloaded, and the cores of a missing cache, like an Inactive core of an Incomplete cache, have no cas device.
- LVM never sees the raw cores (devices file, `scan_lvs = 0`, the filter), so a VG on a cas device stays inactive while
  its cache is missing.
- When the device comes back, udev loads the cache and attaches the cores. Consumers built as above start by
  themselves. The late cache still needs the settings a load does not keep (ALRU parameters, seq-cutoff, IO classes):
  restart `opencas-apply.service`, e.g. from the waiting unit before it starts the consumer, or restart
  `open-cas.service`, which also marks it active again (`opencas-apply` is `PartOf=` it).

### What `nixos-rebuild switch` does

Nix owns `/etc/opencas/opencas.conf` and the IO class CSVs (with `runtimeOverrideFile`, Nix plus the override, see below). A switch never stops, formats, initializes or detaches a
running cache:

- `open-cas.service` (loads caches with metadata and attaches cores, `casctl settle`, at boot), `open-cas-shutdown.service`
  (`casctl stop`) and `opencas-init.service` carry `restartIfChanged = false`, `stopIfChanged = false` and
  `X-StopOnRemoval=false`, so switch-to-configuration skips them whatever changed (cache options, package, kernel).
  `open-cas-shutdown.service` is additionally `X-OnlyManualStart`; only `final.target` runs it.
- Boot only ever loads (`casctl settle` calls `casadm --start-cache --load`). A cache is initialized
  (`--start-cache --force`) only by `opencas-init.service` (`initializeBlankCaches`, default off) on a device that is not a
  cache, has no signature and has no marker in `/var/lib/opencas/initialized`, or manually with `casctl init`.
- `opencas-apply.service` is restarted by a switch that changes `opencas.conf` or an IO class file. It re-applies IO
  classes, cleaning and promotion policy and the flush-skip switch to caches that are running (`casadm --io-class
  --load-config`, `--set-param`), and skips caches that are not up. It runs after `open-cas.service` at boot as well,
  since loading a cache does not re-read the CSV.
  Write-back guard: if the new CSV takes a class out of `wb` (an explicit mode, or the cache mode it inherits) while the
  cache has dirty data, that cache's CSV is not loaded, `opencas-apply` logs "Flush first (casadm -F -i <id>), then switch
  again" and fails (other caches and settings are still applied). Flush, then switch again or restart the unit.
- `cleaningAlru` (per cache, needs `extraFlags.cleaning_policy = "alru"`) sets the ALRU parameters
  (`--set-param --name cleaning-alru`) after every boot and switch, because a cache load does not keep them. They are set
  after the policy: OCF resets the parameters to their defaults when the policy changes, and setting the policy that is
  already active is a no-op.
- Not applied to a running cache: `mode`, `cacheLineSize`, the core list and new caches. Change the mode by hand
  (`casadm --set-cache-mode`, which flushes for write-back to write-through) and plan a reboot for the rest. A new
  userspace package or kernel module also needs a reboot; a casadm of another version than the loaded module may not work.

The VM test switches to a specialisation with other IO class modes and flush skipping off and back, and asserts that
the cache row and the invocation ids of the Open CAS units are unchanged, the dirty block count is unchanged, the data
reads back, and the new IO class modes and flush-skip value are applied.

### Runtime override

`services.opencas.runtimeOverrideFile` (default null, e.g. `"/var/lib/opencas/override.json"`) lets a host change cores
and IO classes without a rebuild ([ADR 3](docs/adr/0003-runtime-override-of-the-config.md)). The path is absolute, not
under `/etc` or `/nix/store`, and **on the root filesystem** (the render runs early in boot, before `open-cas.service` and without waiting for `local-fs.target`); a tmpfiles
rule creates its directory. `services.opencas.generatedEtc` (read-only) is the base alone, rendered at build time:
`opencas/opencas.conf`, the CSVs at their /etc-relative paths and `effective.json`. It exists with or without the
override; read it instead of `environment.etc`.

`opencas-config` (always in `systemPackages`) is the renderer and editor; `render`, `show`, `edit`, `check` and `raw-devices`
read `/etc/opencas/declared.json` (the options as JSON, from the store). Exit codes: 0 ok, 1 error, 2 refused (one line
`refused: [<code>] <text>`; codes `override-invalid`, `conflict`, `invalid-op`).

- `edit --ops JSON` changes the file under a lock and prints `unchanged` or `written <path>`. It renders and applies
  nothing: restart `opencas-apply.service` afterwards. Ops: `{"op":"add-core","cache":"1","id":2,"device":D,"lazyStartup":true}`,
  `{"op":"remove-core","cache":"1","id":2,"device":D}`, `{"op":"set-ioclasses","cache":"1","ioClasses":[...]}`
  (refused when the base declares no `ioClasses`). Adding is idempotent; a device or id already used is a `conflict`.
- `show [--ops JSON]` prints the effective config now (the ops are not written); `render` writes a new generation under
  `/run/opencas` and repoints `/run/opencas/current`; `raw-devices` lists the cache and core devices of the effective
  config. `check` (read-only, no lock) prints `ok` and exits 0 when the override file is absent or would be accepted
  against the given declared file, else prints the reason on stderr and exits 1; the pre-switch check runs it.
- `/etc/opencas/effective.json`: `{"schema":1, "caches": {...}, "override": {"status": "none|applied|rejected", "error",
  "file", "caches"}}`. `caches` has the shape of `declared.json`'s; `override.caches` are the entries not (yet) in the
  repository.

The override file (schema 1; any validation failure rejects the whole file):

```json
{"schema": 1,
 "caches": {
   "1": {
     "cores": {
       "2": {"device": "/dev/disk/by-id/dm-name-ceph--x-data", "lazyStartup": true},
       "3": {"removed": "/dev/disk/by-id/wwn-0x5000c500aaaa"}
     },
     "ioClasses": [ {"id": 1, "name": "metadata&done", "priority": 0, "allocation": "1.00", "cacheMode": "wb"} ]
   }
 }}
```

Core ids are decimal strings 0..4095. A device entry (a `by-id` or `by-path` link) sets the core at that id, replacing the
base's; `{"removed": D}` removes the base core at that id when its device has the same basename, else it is stale and
without effect. `ioClasses` replaces the cache's list (same fields and ranges as the option) and is only allowed for a
cache whose base declares `ioClasses`. After the merge no device (by basename) may appear twice, nor be a cache device.

Pruning (`opencas-apply` and `edit`, never the boot render): device entries the base now has with the same device and lazy
flag, removals the base no longer has, `ioClasses` equal to the base's, and empty caches are dropped and the file is
rewritten atomically (`pruned: ...` in the journal). A switch to a base that has taken over an entry prunes it; a valid
override that conflicts with the new base is rejected like any other invalid one.

Failure behaviour: an invalid or conflicting override renders the base alone, `effective.json` says `rejected` with the
error, `opencas-render.service` and `opencas-apply.service` fail (`systemctl --failed`, journal `ERROR`), no IO class
file is loaded on any cache (the classes persist in the cache metadata), and every `edit` is refused with
`[override-invalid]`. `open-cas.service` only `Wants` the render, so the caches still load at boot.
To fix: edit the file by hand, or delete it (`rm`), then `systemctl restart opencas-apply.service`.

**Hazards of a rejected override at a reboot** (the boot render falls back to the base). Cores are attached with
`casadm --try-add`, which only attaches a core the cache's metadata already knows, so a core removed with `casadm -R`
comes back into the conf but not into the cache; if its device appears before the cache loads, Open CAS keeps it in
the core pool (`casadm -L`: `Detached`) and holds it open until `casadm --remove-detached -d <device>`. What does go wrong: (a) cores the override *added* are missing from
the conf, so if their device appears after the cache loaded nothing attaches them (cache Incomplete, the OSD on it stays
down); (b) `raw-devices` and LVM's `global_filter` fall back to the base, so only `use_devicesfile=1` and `scan_lvs=0`
keep LVM off such raw cores; (c) a non-lazy base core the override removed makes settle wait up to
`settleTimeout` and then fail `open-cas.service` (boot goes on), unless udev parked the core in the core pool. Fix or
delete the file before rebooting.

Pre-switch check: with the override enabled, `system.preSwitchChecks.opencas-override` runs
`opencas-config check --declared <the new declared.json>` before every `switch-to-configuration` action (switch, boot,
test, dry-activate and check). A switch to a base that conflicts with the still valid override is refused before
anything changes, with `override <path> would be rejected by the new configuration: <why>`; fix the override or the
base. `NIXOS_NO_CHECK=1` skips all pre-switch checks. The VM test covers both.

Not covered: LVM's `global_filter` stays base-only (it is built at evaluation time); on OSD hosts `use_devicesfile=1` and
`scan_lvs=0` keep raw cores out of LVM anyway. A switch still never attaches or detaches cores: new ones attach at the next
boot (or with `casadm`), removed ones are detached with `casadm -R` first, then deleted from the override.

### Kernels

The kernel module is built for `boot.kernelPackages` and an assertion rejects kernels outside what this Open CAS release
supports (5.10 to 7.0, and nixpkgs does not ship 7.0 on its own, so effectively 5.10 to 6.18). The nixpkgs 26.05 default
kernel is 6.18, which is in range. CI builds the module for 5.10, 5.15, 6.1, 6.6, 6.12 and 6.18; the VM test runs on the
default kernel. nixpkgs `linux_latest` (7.3) does not build: `classifier.c` fails to compile on 7.x. The fork's mode
changes were validated on el9 5.14.0-583/-722/-763 (RHEL kernels) and, for `v26.03.3+mode.7`, on nixpkgs `linux_6_18`
(6.18.59 at the locked nixpkgs, its own config) with the module this flake builds, in the fork's stress rows on a lab VM;
nothing from this repo has run on real hardware.

The VM tests are `nix build .#checks.x86_64-linux.opencas` and `.#checks.x86_64-linux.override` (also part of `nix flake check`; they need KVM). The override's
renderer has unit tests that run anywhere: `python3 -m unittest discover -s nix/tests/opencas-config`.

## License

The Nix expressions, scripts and docs here are Apache-2.0. Open CAS itself is BSD-3-Clause; its source is the pinned
`open-cas-src` input in `flake.lock`.
