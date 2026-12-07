"""Unit tests of nix/modules/opencas-config.py; run with `python3 -m unittest discover -s nix/tests/opencas-config`."""
import contextlib
import copy
import importlib.util
import io
import json
import os
import tempfile
import unittest

SCRIPT = os.environ.get("OPENCAS_CONFIG_PY") or os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "..", "modules", "opencas-config.py"
)
spec = importlib.util.spec_from_file_location("opencas_config", SCRIPT)
oc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(oc)

BY_ID = "/dev/disk/by-id/"
CACHE1 = BY_ID + "nvme-C1"
CACHE10 = BY_ID + "nvme-C10"


def core(n, dev, lazy=None):
    return {"id": n, "device": BY_ID + dev, "lazyStartup": lazy, "seqCutoff": None}


def make_declared(override_file=None):
    return {
        "schema": 1,
        "overrideFile": override_file,
        "caches": {
            # the shape of the VM test of the module
            "1": {
                "device": CACHE1,
                "mode": "wb",
                "cacheLineSize": None,
                "flushSkip": True,
                "cleaningAlru": None,
                "extraFlags": {"cleaning_policy": "alru"},
                "ioClasses": [
                    {"id": 10, "name": "core_id:eq:1&done", "priority": 5, "allocation": "1.00", "cacheMode": "wt"},
                    {"id": 1, "name": "metadata&done", "priority": 0, "allocation": "1.00", "cacheMode": "wb"},
                ],
                "lazyStartup": False,
                "ioClassFile": "/etc/opencas/ioclass-config-ceph-1.csv",
                "ioClassFileInConf": False,
                "cores": [core(1, "core-a"), core(5, "core-gone", True)],
            },
            # sorts before "2" as a string; exercises every cache line flag
            "10": {
                "device": CACHE10,
                "mode": "wt",
                "cacheLineSize": 16,
                "flushSkip": False,
                "cleaningAlru": None,
                "extraFlags": {"promotion_policy": "nhit", "cleaning_policy": "alru"},
                "ioClasses": [
                    {"id": 0, "name": "whatever", "priority": None, "allocation": "0.50", "cacheMode": None},
                    {"id": 3, "name": "metadata", "priority": 1, "allocation": "1.00", "cacheMode": None},
                ],
                "lazyStartup": True,
                "ioClassFile": "/etc/opencas/ioclass-config-10.csv",
                "ioClassFileInConf": True,
                "cores": [core(1, "core-b"), core(2, "core-c", False)],
            },
            "2": {
                "device": BY_ID + "nvme-C2",
                "mode": "pt",
                "cacheLineSize": None,
                "flushSkip": False,
                "cleaningAlru": None,
                "extraFlags": {},
                "ioClasses": None,
                "lazyStartup": False,
                "ioClassFile": "/etc/opencas/ioclass-config-2.csv",
                "ioClassFileInConf": True,
                "cores": [],
            },
        },
    }


# What the Nix functions rendered for make_declared() before this tool existed (written by hand).
EXPECTED_CONF = (
    "version=19.3.0\n"
    "# Generated from services.opencas.caches\n"
    "[caches]\n"
    "1\t/dev/disk/by-id/nvme-C1\twb\tcleaning_policy=alru,flush_skip=yes\n"
    "10\t/dev/disk/by-id/nvme-C10\twt\tcache_line_size=16,cleaning_policy=alru,"
    "ioclass_file=/etc/opencas/ioclass-config-10.csv,promotion_policy=nhit\n"
    "2\t/dev/disk/by-id/nvme-C2\tpt\n"
    "\n"
    "[cores]\n"
    "1\t1\t/dev/disk/by-id/core-a\n"
    "1\t5\t/dev/disk/by-id/core-gone\tlazy_startup=true\n"
    "10\t1\t/dev/disk/by-id/core-b\tlazy_startup=true\n"
    "10\t2\t/dev/disk/by-id/core-c\n"
)
EXPECTED_CSV_1 = (
    "IO class id,IO class name,Eviction priority,Allocation,Cache mode\n"
    "0,unclassified,22,1.00,\n"
    "1,metadata&done,0,1.00,wb\n"
    "10,core_id:eq:1&done,5,1.00,wt\n"
)
EXPECTED_CSV_10 = (
    "IO class id,IO class name,Eviction priority,Allocation\n"
    "0,unclassified,,0.50\n"
    "3,metadata,1,1.00\n"
)


class Env(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.run_dir = os.path.join(self.tmp.name, "run")
        self.override = os.path.join(self.tmp.name, "var", "override.json")
        self.declared_path = os.path.join(self.tmp.name, "declared.json")
        os.environ["OPENCAS_CONFIG_RUN_DIR"] = self.run_dir
        self.addCleanup(os.environ.pop, "OPENCAS_CONFIG_RUN_DIR", None)
        self.declared = make_declared(self.override)
        self.write_declared(self.declared)

    def write_declared(self, d):
        with open(self.declared_path, "w") as f:
            json.dump(d, f)

    def cli(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc.main(list(args))
        return rc, out.getvalue(), err.getvalue()

    def run_cli(self, cmd, *args):
        return self.cli(cmd, "--declared", self.declared_path, *args)

    def set_override(self, data):
        os.makedirs(os.path.dirname(self.override), exist_ok=True)
        with open(self.override, "w") as f:
            f.write(data if isinstance(data, str) else json.dumps(data))

    def read_text(self):
        with open(self.override) as f:
            return f.read()

    def get_override(self):
        with open(self.override) as f:
            return json.load(f)

    def render(self, *flags):
        out = os.path.join(self.tmp.name, "out")
        rc, so, se = self.run_cli("render", "--out", out, *flags)
        files = {}
        for root, _, names in os.walk(out):
            for n in names:
                p = os.path.join(root, n)
                with open(p) as f:
                    files[os.path.relpath(p, out).replace(os.sep, "/")] = f.read()
        return rc, files, se

    def ov(self, caches):
        return {"schema": 1, "caches": caches}

    def conf_cores(self, files):
        return [l for l in files["opencas/opencas.conf"].split("[cores]\n")[1].splitlines() if l]


class RenderBytes(Env):
    def test_nix_equivalent_output(self):
        rc, files, _ = self.render("--no-override")
        self.assertEqual(rc, 0)
        self.assertEqual(files["opencas/opencas.conf"], EXPECTED_CONF)
        self.assertEqual(files["opencas/ioclass-config-ceph-1.csv"], EXPECTED_CSV_1)
        self.assertEqual(files["opencas/ioclass-config-10.csv"], EXPECTED_CSV_10)
        self.assertNotIn("opencas/ioclass-config-2.csv", files)
        eff = json.loads(files["effective.json"])
        self.assertEqual(eff["override"]["status"], "none")
        self.assertEqual(eff["caches"], self.declared["caches"])
        self.assertEqual(sorted(files), [
            "effective.json", "opencas/ioclass-config-10.csv", "opencas/ioclass-config-ceph-1.csv",
            "opencas/opencas.conf"])

    def test_missing_and_empty_override_equal_base(self):
        _, base, _ = self.render("--no-override")
        rc, files, _ = self.render()
        self.assertEqual((rc, files), (0, base))
        self.set_override(self.ov({}))
        rc, files, _ = self.render()
        self.assertEqual((rc, files), (0, base))

    def test_no_ioclass_line_without_file_in_conf(self):
        conf = oc.render_conf(self.declared["caches"])
        self.assertNotIn("ioclass-config-ceph", conf)

    def test_no_caches(self):
        self.assertEqual(oc.render_conf({}), "version=19.3.0\n# Generated from services.opencas.caches\n[caches]\n\n\n[cores]\n\n")

    def test_class_zero_defined_by_user_is_renamed(self):
        csv = oc.io_class_csv([{"id": 0, "name": "x", "priority": 3, "allocation": "1.00", "cacheMode": None}])
        self.assertEqual(csv.splitlines()[1], "0,unclassified,3,1.00")

    def test_mode_column_only_when_set(self):
        classes = [{"id": 2, "name": "a", "priority": None, "allocation": "1.00", "cacheMode": "pt"}]
        self.assertIn(",Cache mode\n0,unclassified,22,1.00,\n2,a,,1.00,pt\n", oc.io_class_csv(classes))
        classes[0]["cacheMode"] = None
        self.assertNotIn("Cache mode", oc.io_class_csv(classes))

    def test_generation_symlink(self):
        try:
            os.symlink("x", os.path.join(self.tmp.name, "probe"))
        except (OSError, NotImplementedError):
            self.skipTest("no symlinks")
        rc, _, _ = self.run_cli("render")
        self.assertEqual(rc, 0)
        cur = os.path.join(self.run_dir, "current")
        self.assertTrue(os.path.islink(cur))
        with open(os.path.join(cur, "opencas", "opencas.conf")) as f:
            self.assertEqual(f.read(), EXPECTED_CONF)
        first = os.readlink(cur)
        self.run_cli("render")
        self.assertNotEqual(os.readlink(cur), first)
        self.assertEqual([n for n in os.listdir(self.run_dir) if n.startswith("gen.")], [os.readlink(cur)])
        rc, out, _ = self.run_cli("raw-devices")
        self.assertEqual(out.splitlines(), [
            CACHE1, BY_ID + "core-a", BY_ID + "core-gone", CACHE10, BY_ID + "core-b", BY_ID + "core-c",
            BY_ID + "nvme-C2"])


class Merge(Env):
    def effective(self, caches):
        self.set_override(self.ov(caches))
        rc, files, se = self.render()
        self.assertEqual(rc, 0, se)
        return files, json.loads(files["effective.json"])

    def test_add_core(self):
        files, eff = self.effective({"2": {"cores": {"4": {"device": BY_ID + "new", "lazyStartup": True}}}})
        self.assertIn("2\t4\t/dev/disk/by-id/new\tlazy_startup=true", self.conf_cores(files))
        self.assertEqual(eff["caches"]["2"]["cores"], [
            {"id": 4, "device": BY_ID + "new", "lazyStartup": True, "seqCutoff": None}])
        self.assertEqual(eff["override"]["status"], "applied")
        self.assertEqual(eff["override"]["file"], self.override)
        self.assertEqual(eff["override"]["caches"], self.get_override()["caches"])

    def test_add_core_inherits_cache_lazy(self):
        files, _ = self.effective({"10": {"cores": {"7": {"device": BY_ID + "new"}}}})
        self.assertIn("10\t7\t/dev/disk/by-id/new\tlazy_startup=true", self.conf_cores(files))

    def test_replace_core(self):
        files, eff = self.effective({"1": {"cores": {"1": {"device": BY_ID + "replacement"}}}})
        cores = self.conf_cores(files)
        self.assertIn("1\t1\t/dev/disk/by-id/replacement", cores)
        self.assertNotIn("1\t1\t/dev/disk/by-id/core-a", cores)
        self.assertEqual(eff["caches"]["1"]["cores"][0]["seqCutoff"], None)

    def test_slot_keeps_the_base_seq_cutoff(self):
        # opencas-apply sets seq-cutoff by core id, so the effective config must agree
        seq = {"policy": "always", "thresholdKiB": 1024, "promotionCount": None}
        self.declared["caches"]["1"]["cores"][0]["seqCutoff"] = seq
        self.write_declared(self.declared)
        for entry in ({"device": BY_ID + "replacement"}, {"device": BY_ID + "core-a", "lazyStartup": True}):
            _, eff = self.effective({"1": {"cores": {"1": entry}}})
            self.assertEqual(eff["caches"]["1"]["cores"][0]["seqCutoff"], seq)
        _, eff = self.effective({"1": {"cores": {"3": {"device": BY_ID + "new"}}}})
        self.assertEqual(eff["caches"]["1"]["cores"][1]["seqCutoff"], None)

    def test_remove_core(self):
        files, _ = self.effective({"1": {"cores": {"1": {"removed": BY_ID + "core-a"}}}})
        self.assertFalse([l for l in self.conf_cores(files) if l.startswith("1\t1\t")])

    def test_stale_removal_has_no_effect(self):
        files, _ = self.effective({"1": {"cores": {"1": {"removed": BY_ID + "other"}, "9": {"removed": BY_ID + "x"}}}})
        self.assertEqual(files["opencas/opencas.conf"], EXPECTED_CONF)

    def test_removal_compares_basenames(self):
        files, _ = self.effective({"1": {"cores": {"1": {"removed": "/dev/disk/by-path/core-a"}}}})
        self.assertFalse([l for l in self.conf_cores(files) if l.startswith("1\t1\t")])

    def test_slot_reuse_remove_then_add(self):
        self.assertEqual(self.run_cli("edit", "--ops", json.dumps([
            {"op": "remove-core", "cache": "1", "id": 1, "device": BY_ID + "core-a"}]))[0], 0)
        self.assertEqual(self.get_override()["caches"]["1"]["cores"], {"1": {"removed": BY_ID + "core-a"}})
        rc, out, _ = self.run_cli("edit", "--ops", json.dumps([
            {"op": "add-core", "cache": "1", "id": 1, "device": BY_ID + "core-new"}]))
        self.assertEqual(rc, 0, out)
        self.assertEqual(self.get_override()["caches"]["1"]["cores"], {"1": {"device": BY_ID + "core-new"}})
        _, files, _ = self.render()
        self.assertIn("1\t1\t/dev/disk/by-id/core-new", self.conf_cores(files))
        # and back: adding the base's device again leaves nothing to keep
        rc, out, _ = self.run_cli("edit", "--ops", json.dumps([
            {"op": "add-core", "cache": "1", "id": 1, "device": BY_ID + "core-a"}]))
        self.assertEqual(rc, 2, out)  # core-new still sits in the slot
        rc, out, _ = self.run_cli("edit", "--ops", json.dumps([
            {"op": "remove-core", "cache": "1", "id": 1, "device": BY_ID + "core-new"},
            {"op": "add-core", "cache": "1", "id": 1, "device": BY_ID + "core-a"}]))
        self.assertEqual(rc, 0, out)
        self.assertEqual(self.get_override()["caches"], {})

    def test_ioclasses_replace_and_csv(self):
        classes = [{"id": 2, "name": "metadata", "priority": 0, "cacheMode": "wb"}]
        files, eff = self.effective({"1": {"ioClasses": classes}})
        self.assertEqual(files["opencas/ioclass-config-ceph-1.csv"], (
            "IO class id,IO class name,Eviction priority,Allocation,Cache mode\n"
            "0,unclassified,22,1.00,\n2,metadata,0,1.00,wb\n"))
        self.assertEqual(eff["caches"]["1"]["ioClasses"], [
            {"id": 2, "name": "metadata", "priority": 0, "allocation": "1.00", "cacheMode": "wb"}])

    def test_cache_line_unchanged_by_override(self):
        files, _ = self.effective({"1": {"cores": {"3": {"device": BY_ID + "n"}}}})
        self.assertEqual(files["opencas/opencas.conf"].split("[cores]")[0], EXPECTED_CONF.split("[cores]")[0])


class Validation(Env):
    BAD = {
        "not an object": [],
        "extra top key": {"schema": 1, "caches": {}, "x": 1},
        "missing caches": {"schema": 1},
        "schema 2": {"schema": 2, "caches": {}},
        "schema true": {"schema": True, "caches": {}},
        "caches list": {"schema": 1, "caches": []},
        "unknown cache": {"schema": 1, "caches": {"99": {}}},
        "unknown cache key": {"schema": 1, "caches": {"1": {"mode": "wb"}}},
        "core id not decimal": {"schema": 1, "caches": {"1": {"cores": {"x": {"device": BY_ID + "a"}}}}},
        "core id leading zero": {"schema": 1, "caches": {"1": {"cores": {"07": {"device": BY_ID + "a"}}}}},
        "core id too big": {"schema": 1, "caches": {"1": {"cores": {"4096": {"device": BY_ID + "a"}}}}},
        "device not by-id": {"schema": 1, "caches": {"1": {"cores": {"2": {"device": "/dev/sdb"}}}}},
        "device and removed": {"schema": 1, "caches": {"1": {"cores": {"2": {"device": BY_ID + "a", "removed": BY_ID + "b"}}}}},
        "core extra key": {"schema": 1, "caches": {"1": {"cores": {"2": {"device": BY_ID + "a", "id": 2}}}}},
        "lazy not bool": {"schema": 1, "caches": {"1": {"cores": {"2": {"device": BY_ID + "a", "lazyStartup": 1}}}}},
        "removed empty": {"schema": 1, "caches": {"1": {"cores": {"2": {"removed": ""}}}}},
        "cores list": {"schema": 1, "caches": {"1": {"cores": []}}},
        "ioClasses without base": {"schema": 1, "caches": {"2": {"ioClasses": []}}},
        "ioClasses not list": {"schema": 1, "caches": {"1": {"ioClasses": {}}}},
        "class extra key": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": "a", "x": 1}]}}},
        "class id 33": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 33, "name": "a"}]}}},
        "class id twice": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": "a"}, {"id": 1, "name": "b"}]}}},
        "class name comma": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": "a,b"}]}}},
        "class name quote": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": 'a"b'}]}}},
        "class name newline": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": "a\nb"}]}}},
        "class name empty": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": ""}]}}},
        "priority 256": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": "a", "priority": 256}]}}},
        "allocation 1.01": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": "a", "allocation": "1.01"}]}}},
        "allocation number": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": "a", "allocation": 1}]}}},
        "cacheMode bad": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": "a", "cacheMode": "wx"}]}}},
        "device twice": {"schema": 1, "caches": {"1": {"cores": {"2": {"device": BY_ID + "core-b"}}}}},
        "device twice by-path": {"schema": 1, "caches": {"2": {"cores": {"2": {"device": "/dev/disk/by-path/core-a"}}}}},
        "core is a cache": {"schema": 1, "caches": {"2": {"cores": {"2": {"device": BY_ID + "nvme-C1"}}}}},
        "top null": None,
        "device a number": {"schema": 1, "caches": {"1": {"cores": {"2": {"device": 5}}}}},
        "removed a number": {"schema": 1, "caches": {"1": {"cores": {"2": {"removed": 5}}}}},
        "core entry a string": {"schema": 1, "caches": {"1": {"cores": {"2": "x"}}}},
        "cache entry a list": {"schema": 1, "caches": {"1": []}},
        "class id a string": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": "x", "name": "a"}]}}},
        "class a string": {"schema": 1, "caches": {"1": {"ioClasses": ["x"]}}},
        "class name a number": {"schema": 1, "caches": {"1": {"ioClasses": [{"id": 1, "name": 5}]}}},
        "same device in the override twice": {"schema": 1, "caches": {"2": {"cores": {
            "1": {"device": BY_ID + "z"}, "2": {"device": BY_ID + "z"}}}}},
    }

    def test_each_rule_rejects_and_renders_the_base(self):
        _, base, _ = self.render("--no-override")
        for name, doc in self.BAD.items():
            with self.subTest(name):
                self.set_override(doc)
                rc, files, se = self.render()
                self.assertEqual(rc, 1)
                self.assertIn("ERROR", se)
                self.assertEqual(files["opencas/opencas.conf"], base["opencas/opencas.conf"])
                eff = json.loads(files["effective.json"])
                self.assertEqual(eff["override"]["status"], "rejected")
                self.assertTrue(eff["override"]["error"])
                self.assertEqual(eff["override"]["caches"], {})
                self.assertEqual(eff["caches"], json.loads(base["effective.json"])["caches"])
                # never rewritten, not even with --prune
                before = self.read_text()
                self.render("--prune")
                self.assertEqual(self.read_text(), before)

    def test_garbage_and_unreadable(self):
        for text in ("{not json", "", "\x00"):
            with self.subTest(text):
                self.set_override(text)
                rc, files, _ = self.render()
                self.assertEqual(rc, 1)
                self.assertEqual(json.loads(files["effective.json"])["override"]["status"], "rejected")
        os.unlink(self.override)
        os.mkdir(self.override)  # a directory: unreadable
        rc, _, _ = self.render()
        self.assertEqual(rc, 1)

    def test_an_internal_error_still_renders_the_base(self):
        _, base, _ = self.render("--no-override")
        self.set_override(self.ov({"1": {"cores": {"2": {"device": BY_ID + "new"}}}}))
        real = oc.merge

        def boom(*a):
            raise KeyError("bug")
        oc.merge = boom
        self.addCleanup(setattr, oc, "merge", real)
        rc, files, se = self.render()
        self.assertEqual(rc, 1)
        self.assertIn("KeyError", se)
        self.assertEqual(files["opencas/opencas.conf"], base["opencas/opencas.conf"])
        self.assertEqual(json.loads(files["effective.json"])["override"]["status"], "rejected")

    def test_valid_boundaries_are_accepted(self):
        self.set_override(self.ov({"1": {"cores": {"0": {"device": BY_ID + "a"}, "4095": {"device": "/dev/disk/by-path/b"}},
                                        "ioClasses": [{"id": 0, "name": "x", "priority": 255, "allocation": "0.00", "cacheMode": "pt"},
                                                      {"id": 32, "name": "y"}]}}))
        rc, files, se = self.render()
        self.assertEqual(rc, 0, se)

    def test_show_and_edit_refuse_invalid_file(self):
        self.set_override("garbage")
        for cmd in (("show",), ("edit", "--ops", "[]")):
            rc, out, _ = self.run_cli(*cmd)
            self.assertEqual(rc, 2)
            self.assertTrue(out.startswith("refused: [override-invalid] "), out)
        self.assertEqual(self.read_text(), "garbage")

    def test_conflict_with_a_new_base_rejects(self):
        self.set_override(self.ov({"2": {"cores": {"2": {"device": BY_ID + "later"}}}}))
        self.declared["caches"]["10"]["cores"].append(core(9, "later"))
        self.write_declared(self.declared)
        rc, files, _ = self.render()
        self.assertEqual(rc, 1)
        self.assertEqual(json.loads(files["effective.json"])["override"]["status"], "rejected")


class Check(Env):
    def test_absent_file_is_ok(self):
        self.assertEqual(self.run_cli("check"), (0, "ok\n", ""))

    def test_valid_override_is_ok_and_nothing_is_written(self):
        self.set_override(self.ov({"1": {"cores": {"2": {"device": BY_ID + "new"}}}}))
        before = self.read_text()
        self.assertEqual(self.run_cli("check"), (0, "ok\n", ""))
        self.assertEqual(self.read_text(), before)
        self.assertFalse(os.path.exists(self.run_dir))

    def test_no_override_file_configured_is_ok(self):
        self.declared["overrideFile"] = None
        self.write_declared(self.declared)
        self.assertEqual(self.run_cli("check")[0], 0)

    def test_invalid_json_fails(self):
        self.set_override("garbage")
        rc, out, err = self.run_cli("check")
        self.assertEqual((rc, out), (1, ""))
        self.assertTrue(err.startswith(
            f"opencas-config: ERROR: override {self.override} would be rejected by the new configuration: "), err)
        self.assertEqual(self.read_text(), "garbage")

    def test_conflict_with_the_new_base_fails(self):
        self.set_override(self.ov({"2": {"cores": {"2": {"device": BY_ID + "later"}}}}))
        self.assertEqual(self.run_cli("check")[0], 0)
        self.declared["caches"]["10"]["cores"].append(core(9, "later"))
        self.write_declared(self.declared)
        rc, out, err = self.run_cli("check")
        self.assertEqual((rc, out), (1, ""))
        self.assertIn("would be rejected by the new configuration: device", err)
        self.assertIn("/dev/disk/by-id/later", err)

    def test_unreadable_declared_fails(self):
        rc, _, err = self.cli("check", "--declared", os.path.join(self.tmp.name, "missing.json"))
        self.assertEqual(rc, 1)
        self.assertIn("cannot read", err)


class Prune(Env):
    def prune(self, caches):
        self.set_override(self.ov(caches))
        rc, out, _ = self.run_cli("render", "--prune", "--out", os.path.join(self.tmp.name, "o"))
        self.assertEqual(rc, 0)
        return self.get_override()["caches"], out

    def test_device_entry_matching_base_is_dropped(self):
        left, out = self.prune({"1": {"cores": {"1": {"device": BY_ID + "core-a"}}}})
        self.assertEqual(left, {})
        self.assertIn("pruned:", out)

    def test_device_entry_basename_and_lazy(self):
        left, _ = self.prune({"1": {"cores": {"1": {"device": "/dev/disk/by-path/core-a", "lazyStartup": False}}}})
        self.assertEqual(left, {})
        # a different lazy flag than the base resolves to is kept
        left, _ = self.prune({"1": {"cores": {"1": {"device": BY_ID + "core-a", "lazyStartup": True}}}})
        self.assertIn("1", left["1"]["cores"])

    def test_lazy_resolves_against_cache_default(self):
        # base core 1 of cache 10 is lazy via the cache default; an entry without lazy resolves the same
        left, _ = self.prune({"10": {"cores": {"1": {"device": BY_ID + "core-b"}}}})
        self.assertEqual(left, {})
        left, _ = self.prune({"10": {"cores": {"1": {"device": BY_ID + "core-b", "lazyStartup": False}}}})
        self.assertIn("1", left["10"]["cores"])

    def test_removal_kept_while_base_has_the_core(self):
        left, _ = self.prune({"1": {"cores": {"1": {"removed": BY_ID + "core-a"}}}})
        self.assertEqual(left["1"]["cores"], {"1": {"removed": BY_ID + "core-a"}})

    def test_removal_dropped_when_base_lacks_it(self):
        left, out = self.prune({"1": {"cores": {"1": {"removed": BY_ID + "x"}, "8": {"removed": BY_ID + "y"}}}})
        self.assertEqual(left, {})
        self.assertEqual(out.count("pruned:"), 2)

    def test_ioclasses_equal_to_base_dropped(self):
        same = [{"id": 1, "name": "metadata&done", "priority": 0, "allocation": "1", "cacheMode": "wb"},
                {"id": 10, "name": "core_id:eq:1&done", "priority": 5, "cacheMode": "wt"}]
        left, _ = self.prune({"1": {"ioClasses": same}})
        self.assertEqual(left, {})
        left, _ = self.prune({"1": {"ioClasses": same[:1]}})
        self.assertIn("ioClasses", left["1"])

    def test_partial_prune_keeps_the_rest_and_empty_caches_go(self):
        left, _ = self.prune({
            "1": {"cores": {"1": {"device": BY_ID + "core-a"}, "2": {"device": BY_ID + "new"}}},
            "2": {"cores": {"1": {"removed": BY_ID + "x"}}}})
        self.assertEqual(left, {"1": {"cores": {"2": {"device": BY_ID + "new"}}}})

    def test_failed_prune_write_is_not_a_rejection(self):
        # opencas-apply decides from effective.json, not from the exit code
        self.set_override(self.ov({"1": {"cores": {"1": {"device": BY_ID + "core-a"}}}}))
        real = oc.write_override
        oc.write_override = lambda *a: (_ for _ in ()).throw(OSError("read-only"))
        self.addCleanup(setattr, oc, "write_override", real)
        rc, files, se = self.render("--prune")
        self.assertEqual(rc, 1)
        self.assertIn("cannot prune", se)
        eff = json.loads(files["effective.json"])
        self.assertEqual(eff["override"]["status"], "applied")
        self.assertEqual(files["opencas/opencas.conf"], EXPECTED_CONF)

    def test_boot_render_does_not_prune(self):
        self.set_override(self.ov({"1": {"cores": {"1": {"device": BY_ID + "core-a"}}}}))
        before = self.read_text()
        self.render()
        self.assertEqual(self.read_text(), before)

    def test_new_base_core_prunes_override_add(self):
        # the "switch to a base that has the core" flow
        self.set_override(self.ov({"2": {"cores": {"1": {"device": BY_ID + "core-new"}}}}))
        self.declared["caches"]["2"]["cores"] = [core(1, "core-new")]
        self.write_declared(self.declared)
        rc, _, _ = self.run_cli("render", "--prune", "--out", os.path.join(self.tmp.name, "o"))
        self.assertEqual(rc, 0)
        self.assertEqual(self.get_override(), {"schema": 1, "caches": {}})


class Ops(Env):
    def edit(self, *ops):
        return self.run_cli("edit", "--ops", json.dumps(list(ops)))

    def add(self, cache, n, dev, **kw):
        return {"op": "add-core", "cache": cache, "id": n, "device": BY_ID + dev, **kw}

    def test_add_core_writes_and_is_idempotent(self):
        rc, out, _ = self.edit(self.add("2", 3, "n"))
        self.assertEqual((rc, out), (0, f"written {self.override}\n"))
        self.assertEqual(self.get_override(), {"schema": 1, "caches": {"2": {"cores": {"3": {"device": BY_ID + "n"}}}}})
        self.assertEqual(self.edit(self.add("2", 3, "n")), (0, "unchanged\n", ""))

    def test_add_core_lazy_update_only(self):
        self.edit(self.add("2", 3, "n"))
        rc, out, _ = self.edit(self.add("2", 3, "n", lazyStartup=True))
        self.assertEqual(rc, 0)
        self.assertEqual(self.get_override()["caches"]["2"]["cores"]["3"], {"device": BY_ID + "n", "lazyStartup": True})
        # a base core: only the lazy flag changes
        rc, _, _ = self.edit(self.add("1", 1, "core-a", lazyStartup=True))
        self.assertEqual(self.get_override()["caches"]["1"]["cores"]["1"], {"device": BY_ID + "core-a", "lazyStartup": True})
        # the base's own value is a no-op
        rc, out, _ = self.edit(self.add("1", 1, "core-a", lazyStartup=False))
        self.assertNotIn("1", self.get_override()["caches"].get("1", {}).get("cores", {}))

    def test_add_core_conflicts(self):
        cases = [
            self.add("1", 1, "other"),          # id taken by another device
            self.add("2", 1, "core-a"),         # device is core 1 of cache 1
            self.add("1", 7, "core-a"),         # device at another id of the same cache
            self.add("2", 1, "nvme-C1"),        # a cache device
        ]
        for op in cases:
            with self.subTest(op):
                rc, out, _ = self.edit(op)
                self.assertEqual(rc, 2)
                self.assertTrue(out.startswith("refused: [conflict] "), out)
        self.assertFalse(os.path.exists(self.override))

    def test_conflict_between_ops_of_one_call(self):
        rc, out, _ = self.edit(self.add("2", 1, "n"), self.add("2", 2, "n"))
        self.assertEqual(rc, 2)
        self.assertIn("[conflict]", out)
        self.assertFalse(os.path.exists(self.override))

    def test_remove_core(self):
        # base core -> a removal entry
        rc, _, _ = self.edit({"op": "remove-core", "cache": "1", "id": 5, "device": BY_ID + "core-gone"})
        self.assertEqual(rc, 0)
        self.assertEqual(self.get_override()["caches"]["1"]["cores"], {"5": {"removed": BY_ID + "core-gone"}})
        # override-only core -> the entry disappears, file stays with empty caches
        self.edit(self.add("2", 3, "n"))
        rc, out, _ = self.edit({"op": "remove-core", "cache": "2", "id": 3, "device": BY_ID + "n"})
        self.assertEqual(rc, 0)
        self.assertNotIn("2", self.get_override()["caches"])
        # not there: no-op
        self.assertEqual(self.edit({"op": "remove-core", "cache": "2", "id": 3, "device": BY_ID + "n"})[1], "unchanged\n")
        # wrong device at an existing id: no-op
        self.assertEqual(self.edit({"op": "remove-core", "cache": "1", "id": 1, "device": BY_ID + "zzz"})[1], "unchanged\n")

    def test_remove_replacement_of_base_core_removes_the_slot(self):
        self.edit({"op": "remove-core", "cache": "1", "id": 1, "device": BY_ID + "core-a"})
        self.edit(self.add("1", 1, "repl"))
        self.edit({"op": "remove-core", "cache": "1", "id": 1, "device": BY_ID + "repl"})
        self.assertEqual(self.get_override()["caches"]["1"]["cores"], {"1": {"removed": BY_ID + "core-a"}})

    def test_set_ioclasses(self):
        classes = [{"id": 1, "name": "metadata&done", "priority": 0, "allocation": "0.5", "cacheMode": "wb"}]
        rc, out, _ = self.edit({"op": "set-ioclasses", "cache": "1", "ioClasses": classes})
        self.assertEqual(rc, 0)
        self.assertEqual(self.get_override()["caches"]["1"]["ioClasses"], [
            {"id": 1, "name": "metadata&done", "priority": 0, "allocation": "0.50", "cacheMode": "wb"}])
        self.assertEqual(self.edit({"op": "set-ioclasses", "cache": "1", "ioClasses": classes})[1], "unchanged\n")

    def test_set_ioclasses_equal_to_base_prunes(self):
        self.edit({"op": "set-ioclasses", "cache": "1", "ioClasses": [{"id": 3, "name": "x"}]})
        rc, out, _ = self.edit({"op": "set-ioclasses", "cache": "1", "ioClasses": self.declared["caches"]["1"]["ioClasses"]})
        self.assertEqual(rc, 0)
        self.assertEqual(self.get_override()["caches"], {})

    def test_set_ioclasses_without_base_classes_refused(self):
        rc, out, _ = self.edit({"op": "set-ioclasses", "cache": "2", "ioClasses": []})
        self.assertEqual(rc, 2)
        self.assertTrue(out.startswith("refused: [conflict] "), out)

    def test_invalid_ops(self):
        bad = [
            {"op": "frobnicate", "cache": "1"},
            {"op": "add-core", "cache": "9", "id": 1, "device": BY_ID + "n"},
            {"op": "add-core", "cache": "1", "device": BY_ID + "n"},
            {"op": "add-core", "cache": "1", "id": "2", "device": BY_ID + "n"},
            {"op": "add-core", "cache": "1", "id": True, "device": BY_ID + "n"},
            {"op": "add-core", "cache": "1", "id": 9000, "device": BY_ID + "n"},
            {"op": "add-core", "cache": "1", "id": 2, "device": "/dev/sdz"},
            {"op": "add-core", "cache": "1", "id": 2, "device": BY_ID + "n", "lazyStartup": "yes"},
            {"op": "remove-core", "cache": "1", "id": 1},
            {"op": "set-ioclasses", "cache": "1"},
            {"op": "set-ioclasses", "cache": "1", "ioClasses": [{"id": 1}]},
            {"cache": "1"},
            "add-core",
        ]
        for op in bad:
            with self.subTest(op):
                rc, out, _ = self.edit(op)
                self.assertEqual(rc, 2)
                self.assertTrue(out.startswith("refused: [invalid-op] "), out)
        rc, out, _ = self.run_cli("edit", "--ops", "{")
        self.assertEqual((rc, out.split("]")[0]), (2, "refused: [invalid-op"))
        rc, out, _ = self.run_cli("edit", "--ops", "{}")
        self.assertEqual(rc, 2)
        self.assertFalse(os.path.exists(self.override))

    def test_edit_prunes_stale_entries_too(self):
        self.set_override(self.ov({"1": {"cores": {"8": {"removed": BY_ID + "x"}}}}))
        rc, out, _ = self.edit(self.add("2", 3, "n"))
        self.assertEqual(rc, 0)
        self.assertEqual(self.get_override()["caches"], {"2": {"cores": {"3": {"device": BY_ID + "n"}}}})

    def test_edit_does_not_create_a_file_for_nothing(self):
        self.assertEqual(self.edit(), (0, "unchanged\n", ""))
        self.assertFalse(os.path.exists(self.override))

    def test_edit_without_override_enabled(self):
        self.declared["overrideFile"] = None
        self.write_declared(self.declared)
        rc, out, err = self.edit()
        self.assertEqual(rc, 1)
        self.assertIn("override not enabled", err)

    def test_show(self):
        rc, out, _ = self.run_cli("show")
        self.assertEqual(rc, 0)
        eff = json.loads(out)
        self.assertEqual(eff["override"]["status"], "none")
        rc, out, _ = self.run_cli("show", "--ops", json.dumps([self.add("2", 3, "n")]))
        eff = json.loads(out)
        self.assertEqual(eff["override"]["status"], "applied")
        self.assertEqual(eff["caches"]["2"]["cores"][0]["id"], 3)
        self.assertFalse(os.path.exists(self.override))  # not written
        rc, out, _ = self.run_cli("show", "--ops", json.dumps([self.add("2", 1, "core-a")]))
        self.assertEqual(rc, 2)
        self.assertTrue(out.startswith("refused: [conflict] "))

    def test_show_matches_render(self):
        self.edit(self.add("2", 3, "n", lazyStartup=True))
        _, shown, _ = self.run_cli("show")
        _, files, _ = self.render()
        self.assertEqual(json.loads(shown), json.loads(files["effective.json"]))


class Files(Env):
    def test_atomic_write(self):
        path = os.path.join(self.tmp.name, "d", "f.json")
        oc.write_atomic(path, "one")
        oc.write_atomic(path, "two")
        with open(path) as f:
            self.assertEqual(f.read(), "two")
        self.assertEqual(os.listdir(os.path.dirname(path)), ["f.json"])
        if os.name == "posix":
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o644)

    def test_failed_write_leaves_old_file_and_no_temp(self):
        path = os.path.join(self.tmp.name, "f.json")
        oc.write_atomic(path, "old")
        real = os.replace
        os.replace = lambda *a: (_ for _ in ()).throw(OSError("boom"))
        try:
            with self.assertRaises(OSError):
                oc.write_atomic(path, "new")
        finally:
            os.replace = real
        self.assertEqual(os.listdir(self.tmp.name).count("f.json"), 1)
        self.assertEqual([n for n in os.listdir(self.tmp.name) if n.endswith(".tmp")], [])
        with open(path) as f:
            self.assertEqual(f.read(), "old")

    def test_override_file_written_as_schema_1_json(self):
        self.run_cli("edit", "--ops", json.dumps([
            {"op": "add-core", "cache": "2", "id": 1, "device": BY_ID + "n"}]))
        with open(self.override) as f:
            text = f.read()
        self.assertTrue(text.endswith("\n"))
        self.assertEqual(json.loads(text)["schema"], 1)

    @unittest.skipIf(oc.fcntl is None, "no fcntl")
    def test_lock_excludes_a_second_holder(self):
        import fcntl
        with oc.lock():
            with open(os.path.join(self.run_dir, "lock"), "a") as f:
                with self.assertRaises(OSError):
                    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with open(os.path.join(self.run_dir, "lock"), "a") as f:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)


class RawDevices(Env):
    def test_declared_when_no_render(self):
        rc, out, _ = self.run_cli("raw-devices")
        self.assertEqual(rc, 0)
        self.assertIn(BY_ID + "core-a", out.splitlines())

    def test_render_output_wins(self):
        try:
            os.symlink("x", os.path.join(self.tmp.name, "probe"))
        except (OSError, NotImplementedError):
            self.skipTest("no symlinks")
        self.run_cli("edit", "--ops", json.dumps([{"op": "add-core", "cache": "2", "id": 1, "device": BY_ID + "n"}]))
        self.run_cli("render")
        rc, out, _ = self.run_cli("raw-devices")
        self.assertIn(BY_ID + "n", out.splitlines())


if __name__ == "__main__":
    unittest.main()
