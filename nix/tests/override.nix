# The runtime override of the Open CAS config: cores and IO classes added and removed without a
# rebuild, a broken override that must not stop the caches from loading, and pruning of entries the
# base has taken over. The base config is one write-back cache with one core.
{ pkgs, self }:

let
  core1 = {
    id = 1;
    device = "/dev/disk/by-id/virtio-OCCORE1";
  };
  core2 = {
    id = 2;
    device = "/dev/disk/by-id/virtio-OCCORE2";
  };
in
pkgs.testers.runNixOSTest {
  name = "opencas-override";
  node.pkgsReadOnly = false; # the module adds the overlay itself
  nodes.machine =
    { config, lib, ... }:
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
          size = 1024;
          driveConfig.deviceExtraOpts.serial = "OCCORE1";
        }
        {
          size = 1024;
          driveConfig.deviceExtraOpts.serial = "OCCORE2";
        }
      ];
      # The documented emergency off for the fork's default-on shared read-miss lock.
      boot.extraModprobeConfig = "options cas_cache shared_read_miss_lock=0";
      # The base render, to compare /etc with (the override build has no store link to it).
      environment.etc."opencas-base".source = config.services.opencas.generatedEtc;
      services.opencas = {
        enable = true;
        initializeBlankCaches = true;
        settleTimeout = 120;
        shutdownWaitTimeout = 3;
        runtimeOverrideFile = "/var/lib/opencas/override.json";
        caches."1" = {
          device = "/dev/disk/by-id/virtio-OCCACHE";
          mode = "wb";
          extraFlags.cleaning_policy = "alru";
          # an hour of staleness keeps dirty data on the cache
          cleaningAlru.stalenessTime = 3600;
          cores = [ core1 ];
          ioClasses = [
            {
              id = 1;
              name = "metadata&done";
              priority = 0;
            }
          ];
        };
      };
      # The base of the prune test already has the core the override adds.
      specialisation.withcore2.configuration = {
        services.opencas.caches."1".cores = lib.mkForce [
          core1
          core2
        ];
      };
      # A base that takes core 2's device for another id: the override the test writes (core 2 at id 2)
      # becomes a conflict, which the pre-switch check must refuse.
      specialisation.conflict.configuration = {
        services.opencas.caches."1".cores = lib.mkForce [
          core1
          (core2 // { id = 3; })
        ];
      };
    };

  testScript = ''
    import json
    import shlex

    CORE1 = "/dev/disk/by-id/virtio-OCCORE1"
    CORE2 = "/dev/disk/by-id/virtio-OCCORE2"
    OVERRIDE = "/var/lib/opencas/override.json"
    BASE_CONF = "/etc/opencas-base/opencas/opencas.conf"

    def boot():
        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit("open-cas.service")

    def reboot():
        machine.shutdown()
        machine.start()
        boot()

    def effective():
        return json.loads(machine.succeed("cat /etc/opencas/effective.json"))

    def override():
        return json.loads(machine.succeed("cat " + OVERRIDE))

    def edit(ops):
        return machine.succeed("opencas-config edit --ops " + shlex.quote(json.dumps(ops)))

    def conf():
        return machine.succeed("cat /etc/opencas/opencas.conf")

    def dirty_blocks():
        lines = machine.succeed("casadm -P -i 1 -f usage -o csv").strip().splitlines()
        idx = next(i for i, h in enumerate(lines[0].lower().split(",")) if h.startswith("dirty [") and "block" in h)
        return int(lines[1].split(",")[idx])

    def classes():
        return machine.succeed("casadm --io-class --list --cache-id 1 --output-format csv")

    def md5_cas(dev, size):
        return machine.succeed(f"head -c {size} {dev} | md5sum | cut -d' ' -f1").strip()

    boot()
    machine.wait_for_unit("opencas-apply.service")

    with subtest("the documented emergency off is honoured"):
        machine.succeed("grep -Fx 'options cas_cache shared_read_miss_lock=0' /etc/modprobe.d/nixos.conf")
        machine.succeed("grep -Fx 0 /sys/module/cas_cache/parameters/shared_read_miss_lock")

    with subtest("base only: /etc is the base render and nothing is overridden"):
        machine.succeed("cmp /etc/opencas/opencas.conf " + BASE_CONF)
        machine.succeed("cmp /etc/opencas/ioclass-config-1.csv /etc/opencas-base/opencas/ioclass-config-1.csv")
        assert machine.succeed("readlink -f /etc/opencas/opencas.conf").startswith("/run/opencas/gen."), "not a runtime render"
        eff = effective()
        assert eff["override"]["status"] == "none", eff["override"]
        assert eff["override"]["file"] == OVERRIDE, eff["override"]
        assert [c["id"] for c in eff["caches"]["1"]["cores"]] == [1], eff
        machine.succeed("systemctl is-active open-cas.service opencas-render.service opencas-apply.service")
        machine.succeed("test -d /var/lib/opencas")
        machine.succeed("casadm -L -o csv | grep -E '^core,1,.*Active'")
        machine.fail("casadm -L -o csv | grep -E '^core,2,'")
        assert "direct" not in classes(), classes()
        # data on the cache that has to survive the reboots
        machine.succeed("dd if=/dev/urandom of=/tmp/ref bs=1M count=32")
        machine.succeed("dd if=/tmp/ref of=/dev/cas1-1 bs=1M oflag=direct conv=fsync")
        machine.succeed("md5sum /tmp/ref | cut -d' ' -f1 > /var/tmp/ref.md5")
        assert dirty_blocks() > 0, "write-back left nothing dirty"

    with subtest("a core added through the override stays in the conf and attached across a boot"):
        out = edit([{"op": "add-core", "cache": "1", "id": 2, "device": CORE2}])
        assert out.startswith("written "), out
        # an edit renders and applies nothing
        assert "OCCORE2" not in conf(), conf()
        assert override()["caches"] == {"1": {"cores": {"2": {"device": CORE2}}}}, override()
        # casadm --try-add (what boot uses) only re-attaches cores the cache already knows, so
        # a new core is added live once; the override is what keeps it in the conf across boots.
        machine.succeed("casadm -A -i 1 -j 2 -d " + CORE2)
        reboot()
        machine.wait_for_unit("opencas-apply.service")
        assert "1\t2\t" + CORE2 in conf(), conf()
        assert effective()["override"]["status"] == "applied", effective()["override"]
        machine.succeed("casadm -L -o csv | grep -E '^core,2,.*Active'")
        machine.succeed("test -b /dev/cas1-2")
        machine.succeed("casadm -L -o csv | grep -E '^cache,1,.*Running'")
        machine.fail("journalctl -u opencas-init.service -b | grep -F 'creating cache'")
        assert md5_cas("/dev/cas1-1", 33554432) == machine.succeed("cat /var/tmp/ref.md5").strip()
        # the override is what the next prune would keep: nothing the base has
        assert override()["caches"] == {"1": {"cores": {"2": {"device": CORE2}}}}, override()

    with subtest("removing cores: override-only core, then a base core"):
        machine.succeed("casadm -F -i 1")
        machine.succeed("casadm -R -i 1 -j 2")
        out = edit([{"op": "remove-core", "cache": "1", "id": 2, "device": CORE2}])
        assert out.startswith("written "), out
        assert override() == {"schema": 1, "caches": {}}, override()
        machine.succeed("systemctl restart opencas-apply.service")
        assert "OCCORE2" not in conf(), conf()
        machine.succeed("cmp /etc/opencas/opencas.conf " + BASE_CONF)

        machine.succeed("casadm -F -i 1")
        machine.succeed("casadm -R -i 1 -j 1")
        edit([{"op": "remove-core", "cache": "1", "id": 1, "device": CORE1}])
        assert override() == {"schema": 1, "caches": {"1": {"cores": {"1": {"removed": CORE1}}}}}, override()
        machine.succeed("systemctl restart opencas-apply.service")
        assert "OCCORE1" not in conf(), conf()
        assert effective()["caches"]["1"]["cores"] == [], effective()
        # the flush put the data on the raw core
        assert md5_cas(CORE1, 33554432) == machine.succeed("cat /var/tmp/ref.md5").strip()
        reboot()
        machine.wait_for_unit("opencas-apply.service")
        assert "OCCORE1" not in conf(), conf()
        machine.succeed("casadm -L -o csv | grep -E '^cache,1,.*Running'")
        machine.fail("casadm -L -o csv | grep -E '^core,'")

    with subtest("IO classes set by the override are applied by restarting opencas-apply"):
        edit([{"op": "set-ioclasses", "cache": "1", "ioClasses": [
            {"id": 1, "name": "metadata&done", "priority": 3},
            {"id": 2, "name": "direct&done", "priority": 6, "allocation": "0.50"},
        ]}])
        assert "direct" not in classes(), classes()
        machine.succeed("systemctl restart opencas-apply.service")
        out = classes()
        print(out)
        assert "direct&done" in out and "metadata&done,3" in out, out
        csv = machine.succeed("cat /etc/opencas/ioclass-config-1.csv")
        assert "2,direct&done,6,0.50" in csv, csv
        base_csv = machine.succeed("cat /etc/opencas-base/opencas/ioclass-config-1.csv")
        assert "direct" not in base_csv, base_csv

    with subtest("a broken override: apply fails, the base is rendered and boot is not stopped"):
        # an override-added core is attached when the override breaks and the machine reboots
        edit([{"op": "add-core", "cache": "1", "id": 2, "device": CORE2}])
        machine.succeed("casadm -A -i 1 -j 2 -d " + CORE2)
        machine.succeed("echo garbage > " + OVERRIDE)
        machine.fail("systemctl restart opencas-apply.service")
        machine.succeed("systemctl is-failed opencas-apply.service")
        journal = machine.succeed("journalctl -u opencas-apply.service --no-pager")
        assert "rejected" in journal and "IO classes not loaded" in journal, journal
        machine.succeed("cmp /etc/opencas/opencas.conf " + BASE_CONF)
        eff = effective()
        assert eff["override"]["status"] == "rejected" and eff["override"]["error"], eff["override"]
        assert eff["override"]["caches"] == {}, eff["override"]
        # no class file was loaded: the live classes are still the override's
        assert "direct&done" in classes(), classes()
        status, out = machine.execute("opencas-config edit --ops '[]'")
        assert status == 2 and out.startswith("refused: [override-invalid]"), (status, out)
        assert machine.succeed("cat " + OVERRIDE) == "garbage\n"

        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        # the base boots and its conf has core 1 again (the reboot hazard of a rejected override);
        # boot only re-attaches cores the cache still knows, and core 1 was removed with casadm -R.
        # Whether settle then succeeds depends on udev: if its loader parked core 1 in the core pool,
        # it counts as present; if not, settle names it and fails after settleTimeout. Boot goes on
        # either way.
        machine.wait_until_succeeds(
            '[ "$(systemctl show -p ActiveState --value open-cas.service)" != activating ]', timeout=300
        )
        if machine.execute("systemctl is-failed open-cas.service")[0] == 0:
            journal = machine.succeed("journalctl -b -u open-cas.service -o cat --no-pager")
            assert "core 1 of cache 1: device " + CORE1 in journal, journal
        else:
            machine.succeed("systemctl is-active open-cas.service")
        machine.succeed("systemctl is-failed opencas-render.service")
        machine.succeed("casadm -L -o csv | grep -E '^cache,1,.*Running'")
        assert "1	1	" + CORE1 in conf(), conf()
        assert effective()["override"]["status"] == "rejected", effective()["override"]
        assert "direct&done" in classes(), classes()
        machine.succeed("cmp /etc/opencas/opencas.conf " + BASE_CONF)
        # the core the override added is not in the conf, so nothing would attach it if its device
        # showed up after the cache loaded; whether this boot attached it from the cache metadata
        # is only recorded (the log of casadm -L below), not asserted
        assert "OCCORE2" not in conf(), conf()
        print(machine.succeed("casadm -L"))
        # back to the state the next subtests expect: no core 2, and the base's core 1 attached with
        # open-cas.service active (a failed unit would make every later switch exit 4)
        machine.execute("casadm -F -i 1; casadm -R -i 1 -j 2")
        machine.fail("casadm -L -o csv | grep -E '^core,2,'")
        machine.execute("casadm --remove-detached --device " + CORE1)
        machine.succeed("casadm -L -o csv | grep -E '^core,1,.*Active' || casadm -A -i 1 -j 1 -d " + CORE1)
        machine.succeed("systemctl restart open-cas.service")
        machine.succeed("systemctl is-active open-cas.service")
        machine.succeed("casadm -L -o csv | grep -E '^core,1,.*Active'")

        # fixed by deleting the file
        machine.succeed("rm " + OVERRIDE)
        machine.succeed("systemctl restart opencas-apply.service opencas-render.service")
        assert effective()["override"]["status"] == "none", effective()["override"]
        assert "direct" not in classes(), classes()

    def invariants():
        return (
            machine.succeed("systemctl show -p InvocationID open-cas.service opencas-init.service"),
            machine.succeed("casadm -L -o csv | grep -E '^cache,1,'").strip(),
        )

    with subtest("the pre-switch check refuses a base that conflicts with the override"):
        edit([{"op": "add-core", "cache": "1", "id": 2, "device": CORE2}])
        conflict = "/run/current-system/specialisation/conflict/bin/switch-to-configuration"
        pinned = invariants()
        before = machine.succeed("readlink /run/current-system; readlink /etc/opencas/declared.json; cat " + OVERRIDE
                                 + "; cat /etc/opencas/opencas.conf")
        # test, and check (which only runs the pre-switch checks): refused, nothing touched
        for action in ("test", "check"):
            status, out = machine.execute(f"{conflict} {action} 2>&1")
            print(out)
            assert status != 0, (action, out)
            assert "would be rejected by the new configuration" in out and "Pre-switch check 'opencas-override' failed" in out, out
        assert invariants() == pinned, "the refused switch changed a unit or the cache"
        after = machine.succeed("readlink /run/current-system; readlink /etc/opencas/declared.json; cat " + OVERRIDE
                                + "; cat /etc/opencas/opencas.conf")
        assert after == before, (before, after)
        machine.succeed("systemctl is-active opencas-render.service opencas-apply.service")
        assert effective()["override"]["status"] == "none", effective()["override"]
        # NIXOS_NO_CHECK=1 skips the pre-switch checks, so check has nothing left to fail
        machine.succeed("NIXOS_NO_CHECK=1 " + conflict + " check 2>&1")
        # a valid switch (the base of the next subtest does not conflict) passes the check
        machine.succeed("/run/current-system/specialisation/withcore2/bin/switch-to-configuration check 2>&1")

    with subtest("a switch prunes what the new base has taken over and leaves the caches alone"):
        assert override()["caches"]["1"]["cores"]["2"]["device"] == CORE2, override()
        pinned = invariants()
        out = machine.succeed("/run/current-system/specialisation/withcore2/bin/switch-to-configuration test 2>&1")
        print(out)
        machine.wait_until_succeeds("systemctl is-active opencas-apply.service")
        assert invariants() == pinned, "the switch restarted a unit or changed the cache"
        assert override() == {"schema": 1, "caches": {}}, override()
        assert "1\t2\t" + CORE2 in conf(), conf()
        eff = effective()
        assert eff["override"]["status"] == "none", eff["override"]
        assert [c["id"] for c in eff["caches"]["1"]["cores"]] == [1, 2], eff
        machine.succeed("systemctl is-active opencas-render.service")
        # a switch does not attach cores; the next boot does
        machine.fail("casadm -L -o csv | grep -E '^core,2,'")
  '';
}
