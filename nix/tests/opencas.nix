# Boots a VM with one Open CAS cache (write-back, two IO classes with their own cache modes),
# writes through the cached core, reboots and checks the data and the cache come back. A switch to a
# configuration with other IO class modes must leave the running cache, its dirty data and units alone.
{ pkgs, self }:

pkgs.testers.runNixOSTest {
  name = "opencas";
  node.pkgsReadOnly = false; # the module adds the overlay itself
  nodes.machine =
    { lib, ... }:
    {
      imports = [ self.nixosModules.opencas ];
      virtualisation.memorySize = 2048;
      virtualisation.cores = 2;
      # casadm only takes /dev/disk/by-id links, so the disks need serials.
      virtualisation.emptyDiskImages = [
        {
          size = 1024;
          driveConfig.deviceExtraOpts.serial = "OCCACHE";
        }
        {
          size = 4096;
          driveConfig.deviceExtraOpts.serial = "OCCORE";
        }
      ];
      # stands in for a cephadm daemon: matches the default shutdownWaitFor pattern
      systemd.services."ceph-dummy@" = {
        serviceConfig = {
          ExecStart = "/run/current-system/sw/bin/sleep infinity";
        };
      };
      services.opencas = {
        enable = true;
        shutdownWaitTimeout = 3;
        initializeBlankCaches = true;
        settleTimeout = 120;
        caches."1" = {
          device = "/dev/disk/by-id/virtio-OCCACHE";
          mode = "wb";
          flushSkip = true;
          extraFlags.cleaning_policy = "alru";
          # non-default values; the staleness time of an hour keeps dirty data in place for the test
          cleaningAlru = {
            wakeUp = 7;
            stalenessTime = 3600;
            flushMaxBuffers = 55;
            activityThreshold = 4000;
          };
          ioClassFile = "/etc/opencas/ioclass-config-ceph-1.csv";
          ioClassFileInConf = false;
          cores = [
            {
              id = 1;
              device = "/dev/disk/by-id/virtio-OCCORE";
              seqCutoff = {
                policy = "always";
                thresholdKiB = 2048;
                promotionCount = 4;
              };
            }
            # an id with a gap, and a disk the VM does not have: boot must not wait for it
            {
              id = 5;
              device = "/dev/disk/by-id/virtio-OCCOREMISSING";
              lazyStartup = true;
            }
          ];
          ioClasses = [
            {
              id = 1;
              name = "metadata&done";
              priority = 0;
              cacheMode = "wb";
            }
            {
              id = 10;
              name = "core_id:eq:1&done";
              priority = 5;
              cacheMode = "wt";
            }
          ];
        };
      };
      # Same cache, but class 10 writes back and flush skipping is off.
      specialisation.changed.configuration = {
        services.opencas.caches."1" = {
          flushSkip = lib.mkForce false;
          ioClasses = lib.mkForce [
            {
              id = 1;
              name = "metadata&done";
              priority = 0;
              cacheMode = "wb";
            }
            {
              id = 10;
              name = "core_id:eq:1&done";
              priority = 5;
              cacheMode = "wb";
            }
          ];
        };
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("open-cas.service")
    machine.wait_for_unit("opencas-apply.service")

    def alru_params():
        out = machine.succeed("casadm --get-param --name cleaning-alru --cache-id 1 --output-format csv")
        return dict(l.split(",", 1) for l in out.strip().splitlines())

    def check_alru():
        got = alru_params()
        want = {"Wake up time [s]": "7", "Stale buffer time [s]": "3600",
                "Flush max buffers": "55", "Activity threshold [ms]": "4000"}
        assert all(got.get(k) == v for k, v in want.items()), got

    def check_seq_cutoff():
        out = machine.succeed("casadm --get-param --name seq-cutoff --cache-id 1 --core-id 1 --output-format csv")
        print(out)
        assert "always" in out and ",2048" in out and ",4" in out, out

    with subtest("core ids, lazy startup and file names come from the config"):
        conf = machine.succeed("cat /etc/opencas/opencas.conf")
        print(conf)
        assert "1\t1\t/dev/disk/by-id/virtio-OCCORE\n" in conf, conf
        assert "1\t5\t/dev/disk/by-id/virtio-OCCOREMISSING\tlazy_startup=true" in conf, conf
        assert "ioclass_file" not in conf, conf
        machine.succeed("test -s /etc/opencas/ioclass-config-ceph-1.csv")
        machine.fail("test -e /etc/opencas/ioclass-config-1.csv")
        # the absent lazy core did not block the boot; the present one is attached
        machine.succeed("casadm -L -o csv | grep -E '^core,1,.*Active'")
        machine.fail("casadm -L -o csv | grep -E '^core,5,'")

    with subtest("the shutdown wait gives up visibly and the unit has no start timeout"):
        machine.succeed("systemctl show -p TimeoutStartUSec open-cas-shutdown.service | grep -Fx 'TimeoutStartUSec=infinity'")
        script = machine.succeed("systemctl cat open-cas-shutdown.service | grep -o '/nix/store/[^ ]*opencas-wait-units'").strip()
        machine.succeed("systemctl start ceph-dummy@1.service")
        start = int(machine.succeed("date +%s"))
        machine.succeed(script)
        assert int(machine.succeed("date +%s")) - start >= 3, "the wait returned early"
        journal = machine.succeed("journalctl -t opencas-wait-units -p warning --no-pager")
        assert "ceph-dummy@1.service" in journal, journal
        machine.succeed("systemctl stop ceph-dummy@1.service")
        # nothing active: no further warning
        machine.succeed(script)
        again = machine.succeed("journalctl -t opencas-wait-units -p warning --no-pager")
        assert again == journal, (journal, again)

    with subtest("sequential cutoff is applied from the config"):
        check_seq_cutoff()

    with subtest("casadm and the module report the fork tag's build number"):
        machine.succeed("casadm -V -o csv | grep -F '${(import ../pkgs/open-cas/common.nix).casVersion}'")
        machine.succeed("grep -Fx '${(import ../pkgs/open-cas/common.nix).casVersion}' /sys/module/cas_cache/version")
        print("cas_cache srcversion:", machine.succeed("cat /sys/module/cas_cache/srcversion").strip())

    with subtest("shared_read_miss_lock is on by default and no modprobe line is generated"):
        machine.succeed("grep -Fx 1 /sys/module/cas_cache/parameters/shared_read_miss_lock")
        machine.fail("cat /etc/modprobe.d/*.conf | grep shared_read_miss_lock")

    with subtest("cache is created from the config"):
        out = machine.succeed("casadm -L")
        print(out)
        machine.succeed("casadm -L -o csv | grep -E '^cache,1,.*Running'")
        machine.succeed("test -b /dev/cas1-1")
        machine.succeed("grep -q cas_cache /proc/modules")

    with subtest("effective per-core cache mode"):
        # cache row: wb with the * marker for per-class overrides. Since mode.7 (fork #34) the core
        # row lists the set of modes its IO can get: wt from core_id:eq:1, wb for IO that another
        # class (e.g. `metadata`) wins.
        machine.succeed("casadm -L -o csv | grep -E '^cache,1,.*,wb\*'")
        machine.succeed("casadm -L -o csv | grep -E '^core,1,.*,Active,wt/wb\*'")

    with subtest("IO class CSV has the mode column"):
        csv = machine.succeed("casadm --io-class --list --cache-id 1 --output-format csv")
        print(csv)
        lines = csv.strip().splitlines()
        assert lines[0].split(",")[-1] == "Cache mode", lines[0]
        modes = {l.split(",")[0]: l.split(",")[-1] for l in lines[1:]}
        assert modes["1"] == "wb", modes
        assert modes["10"] == "wt", modes
        assert modes["0"] in ("", "-"), modes

    with subtest("LVM accepts cas devices"):
        machine.succeed("lvmconfig devices/types | tee /dev/stderr | grep -F '\"cas\"'")
        machine.succeed("lvmconfig devices/scan_lvs | grep -F 0")
        machine.succeed("lvmconfig devices/use_devicesfile | grep -F 1")
        machine.succeed("pvcreate /dev/cas1-1 && vgcreate vgcas /dev/cas1-1 && lvcreate -L 32M -n lv vgcas")
        # LVM wrote its own devices file; the module has no part in it
        machine.succeed("grep -F cas1-1 /etc/lvm/devices/system.devices")
        machine.succeed("lvremove -y vgcas/lv && vgremove -y vgcas && pvremove -y /dev/cas1-1")
        machine.succeed("test -e /etc/lvm/devices/system.devices")
        machine.succeed("md5sum /etc/lvm/devices/system.devices > /var/tmp/devices.md5")

    with subtest("first boot recorded the init marker"):
        machine.succeed("test -s /var/lib/opencas/initialized/1")

    with subtest("I/O through the core changes the stats"):
        before = machine.succeed("casadm -P -i 1 -o csv")
        machine.succeed("dd if=/dev/urandom of=/tmp/ref bs=1M count=64")
        machine.succeed("dd if=/tmp/ref of=/dev/cas1-1 bs=1M oflag=direct conv=fsync")
        after = machine.succeed("casadm -P -i 1 -o csv")
        assert before != after, "stats did not change"
        machine.succeed("cmp -n 67108864 /tmp/ref /dev/cas1-1")
        machine.succeed("md5sum /tmp/ref | cut -d' ' -f1 > /var/tmp/ref.md5")

    with subtest("ALRU parameters are applied after the policy"):
        check_alru()

    with subtest("flush skipping is applied from the config"):
        machine.succeed("grep -F 'flush_skip=yes' /etc/opencas/opencas.conf")
        machine.succeed("casadm --get-param --name flush-skip --cache-id 1 --output-format csv | grep -iE ',yes$'")

    def cache_invariants():
        invocations = machine.succeed("systemctl show -p InvocationID open-cas.service opencas-init.service")
        row = machine.succeed("casadm -L -o csv | grep -E '^cache,1,'").strip()
        return invocations, row

    def dirty_blocks():
        lines = machine.succeed("casadm -P -i 1 -f usage -o csv").strip().splitlines()
        idx = next(i for i, h in enumerate(lines[0].lower().split(",")) if h.startswith("dirty [") and "block" in h)
        return int(lines[1].split(",")[idx])

    def io_class_modes():
        csv = machine.succeed("casadm --io-class --list --cache-id 1 --output-format csv")
        lines = csv.strip().splitlines()
        return {l.split(",")[0]: l.split(",")[-1] for l in lines[1:]}

    with subtest("switch to changed options keeps the cache and applies the new ones"):
        pinned = cache_invariants()
        out = machine.succeed("/run/current-system/specialisation/changed/bin/switch-to-configuration test 2>&1")
        print(out)
        assert cache_invariants() == pinned, "switch restarted a unit or changed the cache"
        assert io_class_modes()["10"] == "wb", io_class_modes()
        machine.succeed("casadm --get-param --name flush-skip --cache-id 1 --output-format csv | grep -iE ',no$'")
        machine.fail("grep -F flush_skip /etc/opencas/opencas.conf")

    with subtest("a switch never takes a dirty cache out of write-back"):
        # class 10 writes back now, so this stays dirty on the cache (ALRU staleness one hour)
        machine.succeed("dd if=/dev/urandom of=/tmp/dirty bs=1M count=32")
        machine.succeed("dd if=/tmp/dirty of=/dev/cas1-1 bs=1M seek=128 oflag=direct conv=fsync")
        dirty = dirty_blocks()
        assert dirty > 0, "no dirty data to protect"
        pinned = cache_invariants()
        # the booted configuration has class 10 as wt: the switch must refuse to load that
        status, out = machine.execute("/run/booted-system/bin/switch-to-configuration test 2>&1")
        print(status, out)
        assert cache_invariants() == pinned, "switch restarted a unit or changed the cache"
        assert io_class_modes()["10"] == "wb", io_class_modes()
        assert dirty_blocks() == dirty, (dirty, dirty_blocks())
        machine.succeed("systemctl is-failed opencas-apply.service")
        journal = machine.succeed("journalctl -u opencas-apply.service --no-pager")
        assert "cache 1" in journal and "[10]" in journal and "Flush first (casadm -F -i 1), then switch again" in journal, journal
        # the rest of the config is still applied
        machine.succeed("casadm --get-param --name flush-skip --cache-id 1 --output-format csv | grep -iE ',yes$'")
        sum_ = machine.succeed("dd if=/dev/cas1-1 bs=1M skip=128 count=32 iflag=direct | md5sum | cut -d' ' -f1").strip()
        assert sum_ == machine.succeed("md5sum < /tmp/dirty | cut -d' ' -f1").strip()

    with subtest("a switch leaves the LVM devices file alone"):
        machine.succeed("md5sum -c /var/tmp/devices.md5")

    with subtest("after a flush the switch applies the class mode"):
        machine.succeed("casadm -F -i 1")
        assert dirty_blocks() == 0, dirty_blocks()
        status, out = machine.execute("/run/booted-system/bin/switch-to-configuration test 2>&1")
        print(status, out)
        machine.wait_until_succeeds("systemctl is-active opencas-apply.service")
        assert io_class_modes()["10"] == "wt", io_class_modes()
        sum_ = machine.succeed("dd if=/dev/cas1-1 bs=1M skip=128 count=32 iflag=direct | md5sum | cut -d' ' -f1").strip()
        assert sum_ == machine.succeed("md5sum < /tmp/dirty | cut -d' ' -f1").strip()

    with subtest("cache and data survive a reboot"):
        # ALRU values do not survive a load; the live ones are changed to see the boot set them
        machine.succeed("casadm --set-param --name cleaning-alru --cache-id 1 --wake-up 99")
        machine.succeed("casadm --set-param --name seq-cutoff --cache-id 1 --core-id 1 --policy never")
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit("open-cas.service")
        machine.wait_for_unit("opencas-apply.service")
        check_alru()
        check_seq_cutoff()
        machine.succeed("md5sum -c /var/tmp/devices.md5")
        machine.succeed("casadm -L -o csv | grep -E '^cache,1,.*Running'")
        machine.succeed("casadm -L -o csv | grep -E '^core,1,.*Active'")
        sum_ = machine.succeed("head -c 67108864 /dev/cas1-1 | md5sum | cut -d' ' -f1").strip()
        ref = machine.succeed("cat /var/tmp/ref.md5").strip()
        assert sum_ == ref, (sum_, ref)
        csv = machine.succeed("casadm --io-class --list --cache-id 1 --output-format csv")
        assert "metadata&done" in csv and ",wt" in csv, csv

    with subtest("an active LV on the cas device does not make the shutdown dirty"):
        machine.succeed("pvcreate -ff -y /dev/cas1-1 && vgcreate vgcas /dev/cas1-1 && lvcreate -L 64M -n lv vgcas")
        machine.succeed("dd if=/dev/urandom of=/dev/vgcas/lv bs=1M count=32 oflag=direct conv=fsync")
        machine.succeed("head -c 33554432 /dev/vgcas/lv | md5sum | cut -d' ' -f1 > /var/tmp/lv.md5")
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit("open-cas.service")
        machine.succeed("casadm -L -o csv | grep -E '^cache,1,.*Running'")
        machine.succeed("casadm -L -o csv | grep -E '^core,1,.*Active'")
        machine.fail("dmesg | grep -F 'did not shut down properly'")
        machine.succeed("vgchange -ay vgcas")
        sum_ = machine.succeed("head -c 33554432 /dev/vgcas/lv | md5sum | cut -d' ' -f1").strip()
        assert sum_ == machine.succeed("cat /var/tmp/lv.md5").strip()
        machine.succeed("lvremove -y vgcas/lv && vgremove -y vgcas && pvremove -y /dev/cas1-1")

    with subtest("clean stop"):
        # pvremove's close makes udev probe /dev/cas1-1; a stop during that probe fails with "device in use"
        machine.succeed("udevadm settle")
        machine.wait_until_succeeds("casctl stop", timeout=60)
        out = machine.succeed("casadm -L")
        print(out)
        machine.fail("casadm -L -o csv | grep -E '^cache,'")

    with subtest("damaged cache metadata is never reformatted"):
        machine.succeed("dd if=/dev/zero of=/dev/disk/by-id/virtio-OCCACHE bs=1M count=8 oflag=direct")
        machine.fail("systemctl restart opencas-init.service")
        machine.succeed("journalctl -u opencas-init.service | grep -F 'refusing to format'")
        machine.succeed("test -s /var/lib/opencas/initialized/1")
        machine.fail("casadm -L -o csv | grep -E '^cache,'")
  '';
}
