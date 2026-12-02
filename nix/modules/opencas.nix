# Open CAS (lhns fork) on NixOS: kernel module, casadm/casctl, /etc/opencas generated from options.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.opencas;

  cacheModes = [
    "wt"
    "wb"
    "wa"
    "wo"
    "pt"
  ];

  ioClassType = lib.types.submodule {
    options = {
      id = lib.mkOption {
        type = lib.types.ints.between 0 32;
        description = "IO class id. Id 0 is the catch-all and is always named `unclassified`.";
      };
      name = lib.mkOption {
        type = lib.types.str;
        description = "Classification rule, e.g. `metadata&done` or `core_id:eq:1&done`. No commas or quotes.";
      };
      priority = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 0 255);
        default = null;
        description = "Eviction priority (lower is evicted later); null means pinned.";
      };
      allocation = lib.mkOption {
        type = lib.types.str;
        default = "1.00";
        description = "Maximum share of the cache for this class, `0.00` to `1.00`.";
      };
      cacheMode = lib.mkOption {
        type = lib.types.nullOr (lib.types.enum cacheModes);
        default = null;
        description = "Cache mode for IOs of this class; null inherits the cache mode.";
      };
    };
  };

  coreType = lib.types.submodule {
    options = {
      id = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 0 4095);
        default = null;
        description = ''
          Core id. null numbers the core by its position in the list, from 1. Ids may have gaps
          and must be unique per cache; IO class rules name them (`core_id:eq:N`).
        '';
      };
      device = lib.mkOption {
        type = lib.types.path;
        description = "Core device (by-id or by-path link).";
      };
      lazyStartup = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Writes `lazy_startup=true` for the core: boot does not wait for the device, and a missing
          core does not fail the unit. null uses the cache's `lazyStartup`.
        '';
      };
      seqCutoff = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              policy = lib.mkOption {
                type = lib.types.nullOr (
                  lib.types.enum [
                    "always"
                    "full"
                    "never"
                  ]
                );
                default = null;
              };
              thresholdKiB = lib.mkOption {
                type = lib.types.nullOr lib.types.ints.positive;
                default = null;
              };
              promotionCount = lib.mkOption {
                type = lib.types.nullOr lib.types.ints.positive;
                default = null;
              };
            };
          }
        );
        default = null;
        description = ''
          Sequential cutoff of this core (`casadm --set-param --name seq-cutoff`). Open CAS keeps it in
          the cache metadata; `opencas-apply.service` sets the values after every boot and switch, so
          Nix owns the target. null values are left as they are. Only applied to attached cores.
        '';
      };
    };
  };

  cacheType = lib.types.submodule {
    options = {
      device = lib.mkOption {
        type = lib.types.path;
        example = "/dev/disk/by-id/nvme-EXAMPLE";
        description = "Cache device. casadm only accepts /dev/disk/by-id or /dev/disk/by-path links.";
      };
      mode = lib.mkOption {
        type = lib.types.enum cacheModes;
        default = "wt";
        description = "Cache mode: write-through, write-back, write-around, write-only, pass-through.";
      };
      cacheLineSize = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.enum [
            4
            8
            16
            32
            64
          ]
        );
        default = null;
        description = "Cache line size in KiB; null uses the casadm default.";
      };
      flushSkip = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Skip flushes to cores that received no write since their last flush
          (`casadm --set-param --name flush-skip`). The switch lives in RAM only, so it is
          written as `flush_skip=yes` and applied on every cache start, load and switch.
        '';
      };
      cleaningAlru = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.submodule {
            options =
              lib.genAttrs
                [
                  "wakeUp"
                  "stalenessTime"
                  "flushMaxBuffers"
                  "activityThreshold"
                  "dirtyRatioThreshold"
                  "dirtyRatioInertia"
                ]
                (
                  _:
                  lib.mkOption {
                    type = lib.types.nullOr lib.types.ints.unsigned;
                    default = null;
                    description = "null leaves the value as it is.";
                  }
                );
          }
        );
        default = null;
        example = {
          wakeUp = 5;
          stalenessTime = 3600;
          flushMaxBuffers = 500;
          activityThreshold = 4000;
        };
        description = ''
          ALRU cleaning parameters (`casadm --set-param --name cleaning-alru`: `--wake-up` [s],
          `--staleness-time` [s], `--flush-max-buffers`, `--activity-threshold` [ms],
          `--dirty-ratio-threshold` [%], `--dirty-ratio-inertia` [MiB]). They are not kept across a
          cache load, so `opencas-apply.service` sets them after every boot and switch, after the
          cleaning policy. Requires `extraFlags.cleaning_policy = "alru"`.
        '';
      };
      extraFlags = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          cleaning_policy = "alru";
          promotion_policy = "nhit";
        };
        description = "Extra fields of the cache line in opencas.conf (see opencas.conf(5)).";
      };
      ioClasses = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf ioClassType);
        default = null;
        description = ''
          IO classification. null writes no IO class file. The `Cache mode` column is only
          written when at least one class sets `cacheMode`. Class 0 (`unclassified`) is added with
          priority 22 and allocation 1.00 unless you define it.
        '';
      };
      lazyStartup = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Default of the cores' `lazyStartup`.";
      };
      ioClassFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        example = "/etc/opencas/ioclass-config-ceph-1.csv";
        description = "File name of the IO class CSV under /etc; null is /etc/opencas/ioclass-config-<cache id>.csv.";
      };
      ioClassFileInConf = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Write `ioclass_file=` into opencas.conf. When false the conf has no such field (as
          with an externally managed CSV); `opencas-apply.service` still loads the file.
        '';
      };
      cores = lib.mkOption {
        type = lib.types.listOf (lib.types.coercedTo lib.types.path (device: { inherit device; }) coreType);
        default = [ ];
        example = lib.literalExpression ''
          [
            "/dev/disk/by-id/wwn-0x1"
            { id = 5; device = "/dev/disk/by-id/wwn-0x2"; lazyStartup = true; }
          ]
        '';
        description = ''
          Cores: a device path, or `{ id; device; lazyStartup; seqCutoff; }`. A core without `id`
          gets its position in the list (from 1), so the first one is `core_id:eq:1` and shows up
          as /dev/cas<cache id>-1.
        '';
      };
    };
  };

  ioClassPath =
    id: c: if c.ioClassFile != null then c.ioClassFile else "/etc/opencas/ioclass-config-${id}.csv";

  # Cores with their final id and lazy flag.
  coresOf =
    c:
    lib.imap1 (
      n: core:
      core
      // {
        id = if core.id != null then core.id else n;
        lazy = if core.lazyStartup != null then core.lazyStartup else c.lazyStartup;
      }
    ) c.cores;

  ioClassCsv =
    classes:
    let
      withZero =
        if lib.any (c: c.id == 0) classes then
          classes
        else
          [
            {
              id = 0;
              name = "unclassified";
              priority = 22;
              allocation = "1.00";
              cacheMode = null;
            }
          ]
          ++ classes;
      sorted = lib.sort (a: b: a.id < b.id) withZero;
      withMode = lib.any (c: c.cacheMode != null) classes;
      row =
        c:
        lib.concatStringsSep "," (
          [
            (toString c.id)
            (if c.id == 0 then "unclassified" else c.name)
            (lib.optionalString (c.priority != null) (toString c.priority))
            c.allocation
          ]
          ++ lib.optional withMode (lib.optionalString (c.cacheMode != null) c.cacheMode)
        );
      header =
        "IO class id,IO class name,Eviction priority,Allocation"
        + lib.optionalString withMode ",Cache mode";
    in
    lib.concatStringsSep "\n" ([ header ] ++ map row sorted) + "\n";

  # opencas.py lowercases the extra fields, so the file name has to be lowercase.
  cacheLine =
    id: c:
    let
      flags =
        c.extraFlags
        // lib.optionalAttrs (c.cacheLineSize != null) { cache_line_size = toString c.cacheLineSize; }
        // lib.optionalAttrs c.flushSkip { flush_skip = "yes"; }
        // lib.optionalAttrs (c.ioClasses != null && c.ioClassFileInConf) {
          ioclass_file = ioClassPath id c;
        };
      extra = lib.concatStringsSep "," (lib.mapAttrsToList (k: v: "${k}=${v}") flags);
    in
    "${id}\t${c.device}\t${c.mode}${lib.optionalString (extra != "") "\t${extra}"}";

  rawDevices = lib.concatLists (
    lib.mapAttrsToList (_: c: [ c.device ] ++ map (core: core.device) c.cores) cfg.caches
  );

  coreLines =
    id: c:
    map (
      core:
      "${id}\t${toString core.id}\t${core.device}${lib.optionalString core.lazy "\tlazy_startup=true"}"
    ) (coresOf c);

  opencasConf = ''
    version=19.3.0
    # Generated from services.opencas.caches
    [caches]
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList cacheLine cfg.caches)}

    [cores]
    ${lib.concatStringsSep "\n" (lib.concatLists (lib.mapAttrsToList coreLines cfg.caches))}
  '';

  # Creates caches that hold no Open CAS metadata yet (first boot); known caches are left to
  # open-cas.service, which loads them. Formatting happens at most once per cache id: a marker
  # in /var/lib/opencas/initialized records it, and with a marker present a cache that does not
  # load is an error, never a reason to format (dirty write-back data may sit behind it).
  initScript = pkgs.writeScript "opencas-init" ''
    #!${pkgs.python3}/bin/python3
    import json
    import os
    import subprocess
    import sys
    sys.path.insert(0, "${cfg.package}/lib/opencas")
    import opencas

    MARKER_DIR = "/var/lib/opencas/initialized"


    def error(msg):
        print(f"opencas-init: ERROR: {msg}", file=sys.stderr)


    def serial(dev):
        out = subprocess.run(["lsblk", "-dno", "SERIAL", dev], capture_output=True, text=True)
        return out.stdout.strip()


    opencas.wait_for_cas_ctrl()
    os.makedirs(MARKER_DIR, exist_ok=True)
    config = opencas.cas_config.from_file(opencas.cas_config.default_location, allow_incomplete=True)
    failed = False
    for cache in config.caches.values():
        if opencas.is_cache_started(cache):
            continue
        # A casadm error here raises and fails the unit without touching the device.
        if opencas.check_cache_device(cache.device)["Is cache"] == "yes":
            continue
        marker = os.path.join(MARKER_DIR, str(cache.cache_id))
        if os.path.exists(marker):
            error(f"cache {cache.cache_id} ({cache.device}) was initialized before but holds no "
                  f"loadable Open CAS metadata; refusing to format it again. Check the device, "
                  f"then remove {marker} to allow a new format.")
            failed = True
            continue
        if subprocess.run(["blkid", "-p", cache.device], capture_output=True).returncode != 2:
            error(f"{cache.device} carries a signature or could not be probed; refusing to format it")
            failed = True
            continue
        print(f"opencas-init: creating cache {cache.cache_id} on {cache.device}")
        opencas.start_cache(cache, load=False, force=True)
        with open(marker, "w") as f:
            json.dump({"device": os.path.realpath(cache.device), "serial": serial(cache.device)}, f)
        opencas.configure_cache(cache)
        for core in cache.cores.values():
            if core.is_lazy() and not os.path.exists(core.device):
                print(f"opencas-init: lazy core {core.core_id} ({core.device}) is absent, not added")
                continue
            opencas.add_core(core, False)
    sys.exit(1 if failed else 0)
  '';

  # casadm parameter names of the cleaningAlru options.
  casadmOptionNames = {
    wakeUp = "wake_up";
    stalenessTime = "staleness_time";
    flushMaxBuffers = "flush_max_buffers";
    activityThreshold = "activity_threshold";
    dirtyRatioThreshold = "dirty_ratio_threshold";
    dirtyRatioInertia = "dirty_ratio_inertia";
  };

  nonNull = lib.filterAttrs (_: v: v != null);

  # What opencas-apply needs besides opencas.conf, by cache id.
  applyData = pkgs.writeText "opencas-apply.json" (
    builtins.toJSON {
      alru = lib.mapAttrs (
        _: c: lib.mapAttrs' (k: v: lib.nameValuePair casadmOptionNames.${k} v) (nonNull c.cleaningAlru)
      ) (lib.filterAttrs (_: c: c.cleaningAlru != null) cfg.caches);
      seq = lib.mapAttrs (
        _: c:
        lib.listToAttrs (
          map (
            core:
            lib.nameValuePair (toString core.id) (nonNull {
              policy = core.seqCutoff.policy;
              threshold = core.seqCutoff.thresholdKiB;
              promotion_count = core.seqCutoff.promotionCount;
            })
          ) (lib.filter (core: core.seqCutoff != null) (coresOf c))
        )
      ) cfg.caches;
      ioclass = lib.mapAttrs (id: c: ioClassPath id c) (
        lib.filterAttrs (_: c: c.ioClasses != null) cfg.caches
      );
    }
  );

  # Re-applies the settings that are not part of the cache metadata, or that may have changed in
  # opencas.conf, to caches that are already running: IO classes, cleaning and promotion policy,
  # ALRU and seq-cutoff parameters, the flush-skip switch. A cache whose IO class file would take
  # a class out of write-back while it is dirty keeps its classes (the unit fails). Never starts,
  # stops or formats anything; skips caches that are not up.
  applyScript = pkgs.writeScript "opencas-apply" ''
    #!${pkgs.python3}/bin/python3
    import json
    import sys
    sys.path.insert(0, "${cfg.package}/lib/opencas")
    import opencas

    DATA = json.load(open("${applyData}"))
    ALRU = DATA["alru"]
    SEQ = DATA["seq"]
    IOCLASS = DATA["ioclass"]
    casadm = opencas.casadm


    def csv_rows(out):
        return [line.split(",") for line in out.strip().splitlines()]


    def live_cache_mode(cache_id):
        out = casadm.list_caches().stdout
        for row in csv_rows(out):
            if row[0] == "cache" and int(row[1]) == cache_id:
                return row[4].rstrip("*")
        raise Exception(f"cache {cache_id} not listed")


    def dirty_blocks(cache_id):
        out = casadm.run_cmd([casadm.casadm_path, "--stats", "--cache-id", str(cache_id),
                              "--filter", "usage", "--output-format", "csv"]).stdout
        header, values = csv_rows(out)[:2]
        idx = next(i for i, h in enumerate(header) if h.lower().startswith("dirty [") and "block" in h.lower())
        return int(values[idx])


    def live_class_modes(cache_id):
        out = casadm.run_cmd([casadm.casadm_path, "--io-class", "--list", "--cache-id", str(cache_id),
                              "--output-format", "csv"]).stdout
        rows = csv_rows(out)
        has_mode = rows[0][-1].strip().lower() == "cache mode"
        return {int(r[0]): (r[-1].strip() if has_mode and len(r) > 4 else "") for r in rows[1:]}


    def new_class_modes(path):
        lines = open(path).read().strip().splitlines()
        has_mode = lines[0].split(",")[-1].strip().lower() == "cache mode"
        modes = {}
        for line in lines[1:]:
            r = line.split(",")
            modes[int(r[0])] = r[4].strip() if has_mode and len(r) > 4 else ""
        return modes


    def leaving_wb(cache, path):
        """Classes that write back now and would not after loading the new CSV."""
        if path is None:
            return []
        cache_mode = live_cache_mode(cache.cache_id)
        old = live_class_modes(cache.cache_id)
        new = new_class_modes(path)
        inherit = ("", "-")

        def effective(mode):
            return cache_mode if mode in inherit else mode

        fallback = effective(new.get(0, ""))
        return [i for i, m in sorted(old.items())
                if effective(m) == "wb" and effective(new.get(i, fallback)) != "wb"]


    opencas.wait_for_cas_ctrl()
    config = opencas.cas_config.from_file(opencas.cas_config.default_location, allow_incomplete=True)
    failed = False
    for cache in config.caches.values():
        cid = cache.cache_id
        if not opencas.is_cache_started(cache):
            print(f"opencas-apply: cache {cid} is not running, skipped")
            continue
        try:
            load_classes = True
            ioclass_file = IOCLASS.get(str(cid))
            leaving = leaving_wb(cache, ioclass_file)
            if leaving and dirty_blocks(cid) > 0:
                print(f"opencas-apply: ERROR: cache {cid}: IO class(es) {leaving} would leave write-back "
                      f"while the cache holds dirty data; the IO class file was not loaded. "
                      f"Flush first (casadm -F -i {cid}), then switch again.", file=sys.stderr)
                failed = True
                load_classes = False
            # The policy first: changing it resets the ALRU parameters to their defaults (setting
            # the policy that is already active is a no-op), so the parameters come after it.
            if "cleaning_policy" in cache.params:
                casadm.set_param("cleaning", cache_id=cid, policy=cache.params["cleaning_policy"])
            for name, value in ALRU.get(str(cid), {}).items():
                casadm.set_param("cleaning-alru", cache_id=cid, **{name: value})
            if "promotion_policy" in cache.params:
                casadm.set_param("promotion", cache_id=cid, policy=cache.params["promotion_policy"])
            if load_classes and ioclass_file is not None:
                casadm.io_class_load_config(cache_id=cid, ioclass_file=ioclass_file)
            for core_id, params in SEQ.get(str(cid), {}).items():
                core = cache.cores.get(int(core_id))
                if core is None or not opencas.is_core_added(core):
                    print(f"opencas-apply: core {core_id} of cache {cid} is not attached, seq-cutoff skipped")
                    continue
                for name, value in params.items():
                    casadm.set_param("seq-cutoff", cache_id=cid, core_id=core_id, **{name: value})
            flush_skip = "yes" if cache.params.get("flush_skip") == "yes" else "no"
            casadm.set_param("flush-skip", cache_id=cid, enabled=flush_skip)
        except casadm.CasadmError as e:
            print(f"opencas-apply: ERROR: cache {cid}: {e.result.stderr}", file=sys.stderr)
            failed = True
        except Exception as e:
            # one cache's failure must not keep the other caches from being applied
            print(f"opencas-apply: ERROR: cache {cid}: {type(e).__name__}: {e}", file=sys.stderr)
            failed = True
    sys.exit(1 if failed else 0)
  '';

  waitForShutdownUnits = pkgs.writeShellScript "opencas-wait-units" ''
    PATH=${
      lib.makeBinPath [
        pkgs.systemd
        pkgs.coreutils
        pkgs.gawk
      ]
    }
    active() {
      systemctl list-units --plain --no-legend --state=active,activating,deactivating "$1" | awk '{ print $1 }'
    }
    end=$(( $(date +%s) + ${toString cfg.shutdownWaitTimeout} ))
    for pattern in ${lib.escapeShellArgs cfg.shutdownWaitFor}; do
      while left=$(active "$pattern" | tr '\n' ' '); [ -n "$left" ] && [ "$(date +%s)" -lt "$end" ]; do
        sleep 1
      done
      if [ -n "$left" ]; then
        echo "gave up waiting after ${toString cfg.shutdownWaitTimeout} s, still active: $left" | systemd-cat -t opencas-wait-units -p warning
      fi
    done
  '';

  deactivateCasVgs = pkgs.writeShellScript "opencas-deactivate-vgs" ''
    PATH=${
      lib.makeBinPath [
        pkgs.lvm2
        pkgs.gawk
        pkgs.coreutils
      ]
    }
    for vg in $(pvs --noheadings -o vg_name,pv_name | awk '$2 ~ "^/dev/cas" { print $1 }' | sort -u); do
      vgchange -an --noudevsync "$vg"
    done
  '';

  # LVM event-activates a VG from a raw core as soon as udev sees it, a few seconds before the cache is
  # loaded and before the by-id links its global_filter relies on exist. The activated LVs hold the
  # core open, so Open CAS cannot attach it. Release them before open-cas.service attaches cores.
  releaseRawDevices = pkgs.writeShellScript "opencas-release-raw-devices" ''
    PATH=${
      lib.makeBinPath [
        pkgs.lvm2
        pkgs.coreutils
        pkgs.systemd
      ]
    }
    udevadm settle --timeout=30
    for dev in ${lib.escapeShellArgs rawDevices}; do
      real=$(readlink -f "$dev") || continue
      for holder in /sys/class/block/$(basename "$real")/holders/*; do
        [ -e "$holder/dm/name" ] || continue
        dmsetup remove "$(cat "$holder/dm/name")"
      done
    done
  '';
in
{
  options.services.opencas = {
    enable = lib.mkEnableOption "Open CAS block device caching";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.open-cas;
      defaultText = lib.literalExpression "pkgs.open-cas";
      description = "Userspace package (casadm, casctl, udev rules, units).";
    };

    kernelPackage = lib.mkOption {
      type = lib.types.package;
      default = config.boot.kernelPackages.open-cas;
      defaultText = lib.literalExpression "config.boot.kernelPackages.open-cas";
      description = ''
        Kernel module package. Defaults to the one built for `boot.kernelPackages`, which is
        marked broken for kernels outside what this Open CAS release supports (5.10 to 7.0).
      '';
    };

    caches = lib.mkOption {
      type = lib.types.attrsOf cacheType;
      default = { };
      example = lib.literalExpression ''
        {
          "1" = {
            device = "/dev/disk/by-id/nvme-EXAMPLE";
            mode = "wb";
            cores = [ "/dev/disk/by-id/wwn-0x123456789abcdef0" ];
          };
        }
      '';
      description = "Caches by cache id (1 to 16384), written to /etc/opencas/opencas.conf.";
    };

    initializeBlankCaches = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Create caches whose device has no Open CAS metadata at boot (casadm --start-cache --force),
        then add their cores. Without it, a new cache has to be created once with `casctl init`.
        This overwrites the cache device, so only enable it for devices dedicated to caching.
        A cache is formatted at most once: `blkid -p` must find no signature, and the unit records
        /var/lib/opencas/initialized/<cache id>. If that marker exists and the cache does not load,
        the unit fails with an error instead of formatting again (remove the marker to allow it).
      '';
    };

    applyOnSwitch = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Run `opencas-apply.service` after boot and on every `nixos-rebuild switch` that changes the
        Open CAS configuration. It re-applies IO classes, cleaning and promotion policy and the
        flush-skip switch to running caches (`casadm --io-class --load-config`, `--set-param`).
        A cache that would leave write-back through the new IO classes while dirty keeps its
        classes and the unit fails.
        It never starts, stops, formats or detaches a cache, and does not change the cache mode,
        cache line size or cores of a running cache.
      '';
    };

    shutdownAfter = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "ceph.target" ];
      example = [
        "ceph.target"
        "libvirtd.service"
      ];
      description = ''
        Units that are stopped before the caches are stopped at shutdown (`After=` of
        open-cas-shutdown.service, which also deactivates every VG on a cas device first). Add
        everything that keeps a cas device open. Units that are not installed are ignored.
      '';
    };

    shutdownWaitFor = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "ceph-*@*.service" ];
      description = ''
        Unit name patterns that have to be gone (inactive) before open-cas-shutdown.service
        deactivates the VGs and stops the caches. `After=ceph.target` alone does not do this: cephadm
        daemons are `PartOf=` and `Before=` their target, so the target's stop job ends before the
        daemons have stopped. Units still active after `shutdownWaitTimeout` seconds are given up on.
      '';
    };

    shutdownWaitTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 600;
      description = "Seconds open-cas-shutdown.service waits for `shutdownWaitFor`.";
    };

    lvm = {
      scanLvs = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "`devices/scan_lvs` in lvm.conf (LVs are not scanned as PVs).";
      };
      useDevicesFile = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          `devices/use_devicesfile` in lvm.conf. LVM maintains /etc/lvm/devices/system.devices
          itself; the module never writes that file.
        '';
      };
    };

    settleTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1780;
      description = "Seconds open-cas.service waits for all configured caches and cores at boot.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(cfg.kernelPackage.meta.broken or false);
        message = ''
          services.opencas.kernelPackage (Open CAS kernel module for Linux ${config.boot.kernelPackages.kernel.version})
          is outside the supported kernel range (5.10 to 7.0). Set boot.kernelPackages to a kernel in that
          range, e.g. pkgs.linuxKernel.packages.linux_6_18.
        '';
      }
    ]
    ++ lib.mapAttrsToList (id: c: {
      assertion = c.cleaningAlru == null || (c.extraFlags.cleaning_policy or null) == "alru";
      message = "services.opencas.caches.${id}: cleaningAlru needs extraFlags.cleaning_policy = \"alru\"";
    }) cfg.caches
    ++ lib.mapAttrsToList (id: c: {
      assertion = lib.unique (map (core: core.id) (coresOf c)) == map (core: core.id) (coresOf c);
      message = "services.opencas.caches.${id}: core ids must be unique (cores without id take their list position)";
    }) cfg.caches
    ++ lib.mapAttrsToList (id: c: {
      assertion = lib.hasPrefix "/etc/" (ioClassPath id c);
      message = "services.opencas.caches.${id}.ioClassFile must be under /etc";
    }) cfg.caches
    ++ lib.mapAttrsToList (id: c: {
      assertion = !(c.extraFlags ? flush_skip);
      message = "services.opencas.caches.${id}: use the flushSkip option instead of extraFlags.flush_skip";
    }) cfg.caches;

    boot.extraModulePackages = [ cfg.kernelPackage ];
    boot.kernelModules = [ "cas_cache" ];

    services.udev.packages = [ cfg.package ];
    systemd.packages = [ cfg.package ];
    environment.systemPackages = [ cfg.package ];

    environment.etc = {
      "opencas/opencas.conf".text = opencasConf;
      # LVM ignores unknown block devices; cas devices need an explicit type (max 16 partitions).
      # The raw cache and core devices must not be scanned: a core carries the same PV signature as
      # its cas device, which makes LVM refuse both ("duplicates"). LVM only knows the kernel names
      # unless the by-id/by-path directories are scanned, and the filter needs those aliases.
      "lvm/lvm.conf".text = lib.mkIf config.services.lvm.enable ''
        devices/types = [ "cas", 16 ]
        devices/scan_lvs = ${if cfg.lvm.scanLvs then "1" else "0"}
        devices/use_devicesfile = ${if cfg.lvm.useDevicesFile then "1" else "0"}
        devices/obtain_device_list_from_udev = 0
        devices/scan = [ "/dev", "/dev/disk/by-id", "/dev/disk/by-path" ]
        devices/global_filter = [ ${lib.concatMapStringsSep ", " (d: ''"r|^${d}$|"'') rawDevices} ]
      '';
    }
    // lib.mapAttrs' (
      id: c:
      lib.nameValuePair (lib.removePrefix "/etc/" (ioClassPath id c)) { text = ioClassCsv c.ioClasses; }
    ) (lib.filterAttrs (_: c: c.ioClasses != null) cfg.caches);

    systemd.services.open-cas = {
      overrideStrategy = "asDropinIfExists";
      requiredBy = [
        "local-fs.target"
        "local-fs-pre.target"
      ];
      after = [ "systemd-modules-load.service" ];
      # A switch must never touch the running caches: no restart, no stop (also not when the
      # unit is removed). It only loads caches that hold metadata, at boot.
      restartIfChanged = false;
      stopIfChanged = false;
      unitConfig."X-StopOnRemoval" = false;
      serviceConfig.ExecStartPre = "-${releaseRawDevices}";
      serviceConfig.ExecStart = [
        ""
        "${cfg.package}/bin/casctl settle --timeout ${toString cfg.settleTimeout} --interval 5"
      ];
    };

    # An active LV on a cas device keeps the cache open, so `casctl stop` fails and the cache comes back
    # dirty with its core inactive. Deactivate every VG with a PV on a cas device first, and run after
    # the consumers (ceph.target is harmless when Ceph is not installed).
    systemd.services.open-cas-shutdown = {
      overrideStrategy = "asDropinIfExists";
      wantedBy = [ "final.target" ];
      after = cfg.shutdownAfter;
      # Runs `casctl stop`; only ever started by final.target, never by a switch.
      restartIfChanged = false;
      stopIfChanged = false;
      unitConfig."X-StopOnRemoval" = false;
      unitConfig."X-OnlyManualStart" = true;
      # No start timeout (the Type=oneshot default, made explicit): `casctl stop` flushes dirty data
      # and must never be killed. Matches the unit's week-long JobTimeoutSec and TimeoutStopSec.
      # Only the wait for shutdownWaitFor is bounded, by its own loop.
      serviceConfig.TimeoutStartSec = "infinity";
      serviceConfig.ExecStartPre = [
        "-${waitForShutdownUnits}"
        "-${deactivateCasVgs}"
      ];
    };

    systemd.services.opencas-apply = lib.mkIf cfg.applyOnSwitch {
      description = "Apply the Open CAS runtime settings to running caches";
      unitConfig.DefaultDependencies = false;
      after = [ "open-cas.service" ];
      wantedBy = [ "multi-user.target" ];
      restartTriggers = [
        config.environment.etc."opencas/opencas.conf".source
      ]
      ++ lib.mapAttrsToList (
        id: c: config.environment.etc.${lib.removePrefix "/etc/" (ioClassPath id c)}.source
      ) (lib.filterAttrs (_: c: c.ioClasses != null) cfg.caches);
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = applyScript;
      };
    };

    systemd.services.opencas-init = lib.mkIf cfg.initializeBlankCaches {
      description = "Create blank Open CAS caches";
      unitConfig.DefaultDependencies = false;
      after = [
        "systemd-modules-load.service"
        "systemd-udevd.service"
      ];
      before = [ "open-cas.service" ];
      wantedBy = [ "open-cas.service" ];
      # Formats only at boot (or when first introduced): a changed script never re-runs it.
      restartIfChanged = false;
      stopIfChanged = false;
      unitConfig."X-StopOnRemoval" = false;
      path = [
        cfg.package
        pkgs.util-linux
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = initScript;
      };
    };
  };
}
