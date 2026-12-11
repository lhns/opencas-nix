# A cache device that is missing at boot: the host still boots to multi-user (no emergency mode),
# open-cas.service names the missing cache and its cores and fails after settleTimeout, and a
# consumer that orders itself after open-cas.service and checks it stays stopped. Once the device is
# back, `systemctl restart open-cas.service` loads the cache and the consumer can start.
# The cache and its core are LVs on one disk, created by the test after the first boot.
{ pkgs, self }:

let
  cacheDev = "/dev/disk/by-id/dm-name-vglate-cache";
  coreDev = "/dev/disk/by-id/dm-name-vglate-core";
in
pkgs.testers.runNixOSTest {
  name = "opencas-missing-cache";
  node.pkgsReadOnly = false; # the module adds the overlay itself
  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.opencas ];
      virtualisation.memorySize = 2048;
      virtualisation.cores = 2;
      virtualisation.emptyDiskImages = [
        {
          size = 1024;
          driveConfig.deviceExtraOpts.serial = "OCLATE";
        }
      ];
      services.opencas = {
        enable = true;
        # past the 30 s notice, short enough for the test
        settleTimeout = 45;
        caches."1" = {
          device = cacheDev;
          mode = "wt";
          # set only by opencas-apply: shows it ran again for the late cache
          extraFlags.cleaning_policy = "alru";
          cleaningAlru.wakeUp = 7;
          cores = [
            {
              id = 1;
              device = coreDev;
            }
          ];
        };
      };
      # The pattern the README gives for consumers of cas devices (e.g. Ceph OSDs).
      systemd.services.consumer = {
        wantedBy = [ "multi-user.target" ];
        after = [ "open-cas.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecCondition = "${pkgs.systemd}/bin/systemctl is-active --quiet open-cas.service";
          ExecStart = "${pkgs.coreutils}/bin/true";
        };
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    with subtest("boot does not depend on open-cas.service"):
        assert machine.succeed("systemctl show -p OnFailure --value open-cas.service").strip() == ""
        for t in ("local-fs-pre.target", "local-fs.target", "sysinit.target", "basic.target"):
            deps = machine.succeed(f"systemctl show -p Requires -p Wants -p After {t}")
            assert "open-cas.service" not in deps, (t, deps)
        before = machine.succeed("systemctl show -p Before --value open-cas.service")
        assert "local-fs" not in before, before

    with subtest("the missing cache fails open-cas.service, named on the console, without emergency mode"):
        machine.wait_until_succeeds("systemctl is-failed open-cas.service", timeout=180)
        machine.fail("systemctl is-active emergency.target")
        machine.fail("systemctl is-active rescue.target")
        machine.succeed("systemctl is-active multi-user.target")
        state = machine.execute("systemctl is-system-running")[1].strip()
        assert state == "degraded", state
        journal = machine.succeed("journalctl -b -u open-cas.service -p err --no-pager -o cat")
        print(journal)
        assert "still waiting (up to 45 s in all) for:" in journal, journal
        assert "gave up after 45 s" in journal, journal
        assert "cache 1: device ${cacheDev} is not present; cas devices held back: cas1-1 (core ${coreDev})" in journal, journal
        assert "systemctl restart open-cas.service" in journal, journal
        # StandardError=journal+console
        machine.succeed("systemctl show -p StandardError --value open-cas.service | grep -Fx journal+console")

    with subtest("a consumer that checks open-cas.service is skipped, not failed"):
        machine.fail("systemctl is-active consumer.service")
        result = machine.succeed("systemctl show -p Result --value consumer.service").strip()
        assert result == "exec-condition", result

    with subtest("the device comes back: restart open-cas.service, then the consumer"):
        machine.succeed(
            "vgcreate vglate /dev/disk/by-id/virtio-OCLATE"
            " && lvcreate -y -L 256M -n cache vglate && lvcreate -y -L 512M -n core vglate"
            " && udevadm settle"
        )
        # A real cache device comes back with its metadata; give this one metadata, then stop it again
        # so the restart has to load it. Udev's loader may have parked the core in the core pool.
        machine.succeed("casadm --remove-detached --device ${coreDev} || true")
        machine.succeed("casadm --start-cache --cache-device ${cacheDev} --cache-id 1 --cache-mode wt --force")
        machine.succeed("casadm --add-core --cache-id 1 --core-id 1 --core-device ${coreDev}")
        machine.succeed("casadm --stop-cache --cache-id 1")
        machine.fail("casadm -L -o csv | grep -E '^cache,1,'")
        machine.succeed("systemctl restart open-cas.service")
        machine.succeed("systemctl is-active open-cas.service")
        machine.succeed("casadm -L -o csv | grep -E '^cache,1,.*Running'")
        machine.succeed("casadm -L -o csv | grep -E '^core,1,.*Active'")
        # opencas-apply is PartOf open-cas.service: it ran again and configured the late cache
        machine.wait_until_succeeds("systemctl is-active opencas-apply.service", timeout=60)
        machine.succeed("casadm --get-param --name cleaning --cache-id 1 --output-format csv | grep -F alru")
        machine.succeed("casadm --get-param --name cleaning-alru --cache-id 1 --output-format csv | grep -Fx 'Wake up time [s],7'")
        machine.succeed("systemctl start consumer.service")
        machine.succeed("systemctl is-active consumer.service")
  '';
}
