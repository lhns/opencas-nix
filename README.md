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
- `checks`: `opencas` (VM test), `open-cas-kmod-*` (5.10, 5.15, 6.1, 6.6, 6.12, 6.18), `formatting`.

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
- `applyOnSwitch` (default true), see below.

### What `nixos-rebuild switch` does

Nix owns `/etc/opencas/opencas.conf` and the IO class CSVs. A switch never stops, formats, initializes or detaches a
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

### Kernels

The kernel module is built for `boot.kernelPackages` and an assertion rejects kernels outside what this Open CAS release
supports (5.10 to 7.0, and nixpkgs does not ship 7.0 on its own, so effectively 5.10 to 6.18). The nixpkgs 26.05 default
kernel is 6.18, which is in range. CI builds the module for 5.10, 5.15, 6.1, 6.6, 6.12 and 6.18; the VM test runs on the
default kernel. nixpkgs `linux_latest` (7.3) does not build: `classifier.c` fails to compile on 7.x. The fork's mode
changes were validated on el9 5.14.0-583/-722/-763 (RHEL kernels) and, for `v26.03.3+mode.7`, on nixpkgs `linux_6_18`
(6.18.59 at the locked nixpkgs, its own config) with the module this flake builds, in the fork's stress rows on a lab VM;
nothing from this repo has run on real hardware.

The VM test is `nix build .#checks.x86_64-linux.opencas` (also part of `nix flake check`; it needs KVM).

## License

The Nix expressions, scripts and docs here are Apache-2.0. Open CAS itself is BSD-3-Clause; its source is the pinned
`open-cas-src` input in `flake.lock`.
