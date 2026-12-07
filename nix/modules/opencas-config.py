# opencas-config: renders /etc/opencas from the declared (Nix) config plus a host-local runtime
# override, and edits that override. Plain Python 3, stdlib only, so it runs at build time and in
# unit tests without Nix. The rendering is a literal port of the former Nix functions: with an empty
# override the bytes are the same.
#
# Exit codes: 0 ok, 1 error, 2 refused (one line `refused: [<code>] <text>` on stdout).
import argparse
import contextlib
import copy
import json
import os
import re
import shutil
import sys
import uuid
from decimal import Decimal, InvalidOperation

try:
    import fcntl
except ImportError:  # Windows: only the unit tests run there, without locking
    fcntl = None

DEFAULT_DECLARED = "/etc/opencas/declared.json"
CACHE_MODES = ("wt", "wb", "wa", "wo", "pt")
DEVICE_PREFIXES = ("/dev/disk/by-id/", "/dev/disk/by-path/")
CLASS_KEYS = {"id", "name", "priority", "allocation", "cacheMode"}


def run_dir():
    # overridable so the tests do not need /run
    return os.environ.get("OPENCAS_CONFIG_RUN_DIR", "/run/opencas")


class OverrideError(Exception):
    """The override is invalid or conflicts with the base."""


class Refused(Exception):
    def __init__(self, code, text):
        super().__init__(text)
        self.code = code
        self.text = text


class Failure(Exception):
    pass


# ---------------------------------------------------------------- rendering

def io_class_csv(classes):
    with_zero = classes
    if not any(c["id"] == 0 for c in classes):
        with_zero = [
            {"id": 0, "name": "unclassified", "priority": 22, "allocation": "1.00", "cacheMode": None}
        ] + list(classes)
    ordered = sorted(with_zero, key=lambda c: c["id"])
    with_mode = any(c["cacheMode"] is not None for c in classes)

    def row(c):
        cols = [
            str(c["id"]),
            "unclassified" if c["id"] == 0 else c["name"],
            "" if c["priority"] is None else str(c["priority"]),
            c["allocation"],
        ]
        if with_mode:
            cols.append(c["cacheMode"] if c["cacheMode"] is not None else "")
        return ",".join(cols)

    header = "IO class id,IO class name,Eviction priority,Allocation"
    if with_mode:
        header += ",Cache mode"
    return "\n".join([header] + [row(c) for c in ordered]) + "\n"


def cache_line(cid, c):
    flags = dict(c["extraFlags"])
    if c["cacheLineSize"] is not None:
        flags["cache_line_size"] = str(c["cacheLineSize"])
    if c["flushSkip"]:
        flags["flush_skip"] = "yes"
    if c["ioClasses"] is not None and c["ioClassFileInConf"]:
        flags["ioclass_file"] = c["ioClassFile"]
    extra = ",".join(f"{k}={flags[k]}" for k in sorted(flags))
    line = f"{cid}\t{c['device']}\t{c['mode']}"
    return line + (f"\t{extra}" if extra else "")


def lazy_of(cache, core):
    v = core.get("lazyStartup")
    return cache["lazyStartup"] if v is None else v


def core_lines(cid, c):
    return [
        f"{cid}\t{core['id']}\t{core['device']}" + ("\tlazy_startup=true" if lazy_of(c, core) else "")
        for core in sorted(c["cores"], key=lambda x: x["id"])
    ]


def render_conf(caches):
    ids = sorted(caches)
    cache_part = "\n".join(cache_line(i, caches[i]) for i in ids)
    core_part = "\n".join(line for i in ids for line in core_lines(i, caches[i]))
    return (
        "version=19.3.0\n"
        "# Generated from services.opencas.caches\n"
        "[caches]\n"
        f"{cache_part}\n"
        "\n"
        "[cores]\n"
        f"{core_part}\n"
    )


def etc_rel(path):
    if not path.startswith("/etc/"):
        raise Failure(f"IO class file {path} is not under /etc")
    return path[len("/etc/"):]


def render_files(caches, effective):
    files = {"opencas/opencas.conf": render_conf(caches)}
    for c in caches.values():
        if c["ioClasses"] is not None:
            files[etc_rel(c["ioClassFile"])] = io_class_csv(c["ioClasses"])
    files["effective.json"] = dump(effective)
    return files


def dump(obj):
    return json.dumps(obj, indent=2, sort_keys=True) + "\n"


# ---------------------------------------------------------------- validation and merge

def is_int(v):
    return type(v) is int


def base_name(dev):
    return os.path.basename(dev)


def alloc2(s):
    return f"{Decimal(s):.2f}"


def validate_classes(classes, where):
    if not isinstance(classes, list):
        raise OverrideError(f"{where}: ioClasses must be a list")
    out = []
    seen = set()
    for c in classes:
        if not isinstance(c, dict) or not set(c) <= CLASS_KEYS or "id" not in c or "name" not in c:
            raise OverrideError(f"{where}: an IO class needs id and name and only {sorted(CLASS_KEYS)}")
        cid, name = c["id"], c["name"]
        prio, alloc, mode = c.get("priority"), c.get("allocation", "1.00"), c.get("cacheMode")
        if not is_int(cid) or not 0 <= cid <= 32:
            raise OverrideError(f"{where}: IO class id {cid!r} is not an integer 0..32")
        if cid in seen:
            raise OverrideError(f"{where}: IO class id {cid} twice")
        seen.add(cid)
        if not isinstance(name, str) or not name or any(ch in name for ch in ',"\n\r'):
            raise OverrideError(f"{where}: IO class {cid} has an empty name or one with , \" or a newline")
        if prio is not None and (not is_int(prio) or not 0 <= prio <= 255):
            raise OverrideError(f"{where}: IO class {cid} priority must be null or 0..255")
        if not isinstance(alloc, str) or not re.fullmatch(r"(0(\.\d{1,2})?|1(\.0{1,2})?)", alloc):
            raise OverrideError(f"{where}: IO class {cid} allocation must be a string 0.00 to 1.00")
        if mode is not None and mode not in CACHE_MODES:
            raise OverrideError(f"{where}: IO class {cid} cacheMode must be null or one of {CACHE_MODES}")
        out.append({"id": cid, "name": name, "priority": prio, "allocation": alloc2(alloc), "cacheMode": mode})
    return sorted(out, key=lambda c: c["id"])


def validate_core_id(sid, where):
    if not isinstance(sid, str) or not re.fullmatch(r"0|[1-9]\d{0,3}", sid) or int(sid) > 4095:
        raise OverrideError(f"{where}: core id {sid!r} is not a decimal string 0..4095")


def validate_override(data, declared):
    """Returns the override's `caches` normalized; raises OverrideError."""
    if not isinstance(data, dict) or set(data) != {"schema", "caches"}:
        raise OverrideError('the file must be an object with exactly the keys "schema" and "caches"')
    if not is_int(data["schema"]) or data["schema"] != 1:
        raise OverrideError("schema must be 1")
    if not isinstance(data["caches"], dict):
        raise OverrideError('"caches" must be an object')
    out = {}
    for cid, ent in data["caches"].items():
        where = f"cache {cid}"
        if cid not in declared["caches"]:
            raise OverrideError(f"{where} is not declared")
        if not isinstance(ent, dict) or not set(ent) <= {"cores", "ioClasses"}:
            raise OverrideError(f"{where}: keys must be a subset of cores, ioClasses")
        norm = {}
        if "cores" in ent:
            if not isinstance(ent["cores"], dict):
                raise OverrideError(f"{where}: cores must be an object")
            cores = {}
            for sid, e in ent["cores"].items():
                validate_core_id(sid, where)
                if not isinstance(e, dict):
                    raise OverrideError(f"{where} core {sid}: entry must be an object")
                if "removed" in e:
                    if set(e) != {"removed"} or not isinstance(e["removed"], str) or not e["removed"]:
                        raise OverrideError(f'{where} core {sid}: a removal is exactly {{"removed": <device>}}')
                else:
                    dev = e.get("device")
                    if (
                        not set(e) <= {"device", "lazyStartup"}
                        or "device" not in e
                        or not isinstance(dev, str)
                        or not dev.startswith(DEVICE_PREFIXES)
                        or ("lazyStartup" in e and type(e["lazyStartup"]) is not bool)
                    ):
                        raise OverrideError(
                            f"{where} core {sid}: needs a /dev/disk/by-id or by-path device and an optional boolean lazyStartup"
                        )
                cores[sid] = dict(e)
            norm["cores"] = cores
        if "ioClasses" in ent:
            if declared["caches"][cid]["ioClasses"] is None:
                raise OverrideError(f"{where}: the base declares no ioClasses")
            norm["ioClasses"] = validate_classes(ent["ioClasses"], where)
        out[cid] = norm
    return out


def merge(declared, ov):
    """Effective caches from the base and a validated override; raises OverrideError."""
    eff = copy.deepcopy(declared["caches"])
    for cid, ent in ov.items():
        c = eff[cid]
        cores = {core["id"]: core for core in c["cores"]}
        for sid, e in ent.get("cores", {}).items():
            n = int(sid)
            if "device" in e:
                # the slot keeps the base core's seq-cutoff (opencas-apply sets it by core id)
                seq = cores[n].get("seqCutoff") if n in cores else None
                cores[n] = {"id": n, "device": e["device"], "lazyStartup": e.get("lazyStartup"), "seqCutoff": seq}
            elif n in cores and base_name(cores[n]["device"]) == base_name(e["removed"]):
                del cores[n]
        c["cores"] = [cores[n] for n in sorted(cores)]
        if "ioClasses" in ent:
            c["ioClasses"] = copy.deepcopy(ent["ioClasses"])
    seen = {}
    for cid in sorted(eff):
        c = eff[cid]
        for what, dev in [(f"cache {cid}", c["device"])] + [
            (f"cache {cid} core {core['id']}", core["device"]) for core in c["cores"]
        ]:
            if base_name(dev) in seen:
                raise OverrideError(f"device {dev} is used by {what} and by {seen[base_name(dev)]}")
            seen[base_name(dev)] = what
    return eff


def norm_classes(classes):
    return sorted(
        (
            c["id"],
            c["name"],
            c.get("priority"),
            alloc2(c.get("allocation", "1.00")),
            c.get("cacheMode"),
        )
        for c in classes
    )


def prune(declared, ov):
    """Drops the entries the base now satisfies. Returns (new override, log lines)."""
    out, log = {}, []
    for cid, ent in ov.items():
        base = declared["caches"][cid]
        bcores = {core["id"]: core for core in base["cores"]}
        keep = {}
        for sid, e in ent.get("cores", {}).items():
            b = bcores.get(int(sid))
            if "device" in e:
                lazy = base["lazyStartup"] if e.get("lazyStartup") is None else e["lazyStartup"]
                if b and base_name(b["device"]) == base_name(e["device"]) and lazy_of(base, b) == lazy:
                    log.append(f"pruned: cache {cid} core {sid} {e['device']} is in the base")
                    continue
            elif not (b and base_name(b["device"]) == base_name(e["removed"])):
                log.append(f"pruned: cache {cid} core {sid} removal of {e['removed']}, the base does not have it")
                continue
            keep[sid] = e
        new = {}
        if keep:
            new["cores"] = keep
        if "ioClasses" in ent:
            if norm_classes(ent["ioClasses"]) == norm_classes(base["ioClasses"]):
                log.append(f"pruned: cache {cid} ioClasses equal the base")
            else:
                new["ioClasses"] = ent["ioClasses"]
        if new:
            out[cid] = new
    return out, log


# ---------------------------------------------------------------- ops

def apply_ops(declared, ov, ops):
    """Applies the ops to a validated override; returns the new one. Raises Refused."""
    if not isinstance(ops, list):
        raise Refused("invalid-op", "--ops must be a JSON list")
    ov = copy.deepcopy(ov)
    for op in ops:
        try:
            eff = merge(declared, ov)
        except OverrideError as e:
            raise Refused("conflict", str(e))
        apply_op(declared, ov, eff, op)
    return ov


def op_field(op, key, typ, optional=False):
    if key not in op:
        if optional:
            return None
        raise Refused("invalid-op", f"{op.get('op')}: missing {key}")
    v = op[key]
    ok = (type(v) is int) if typ is int else isinstance(v, typ)
    if not ok:
        raise Refused("invalid-op", f"{op.get('op')}: {key} has the wrong type")
    return v


def apply_op(declared, ov, eff, op):
    if not isinstance(op, dict) or "op" not in op:
        raise Refused("invalid-op", "an op is an object with an op key")
    kind = op["op"]
    if kind not in ("add-core", "remove-core", "set-ioclasses"):
        raise Refused("invalid-op", f"unknown op {kind!r}")
    cid = op_field(op, "cache", str)
    if cid not in eff:
        raise Refused("invalid-op", f"{kind}: unknown cache {cid!r}")
    entry = ov.setdefault(cid, {})
    if kind == "set-ioclasses":
        classes = op_field(op, "ioClasses", list)
        if declared["caches"][cid]["ioClasses"] is None:
            raise Refused("conflict", f"cache {cid} declares no ioClasses in the base")
        try:
            entry["ioClasses"] = validate_classes(classes, f"cache {cid}")
        except OverrideError as e:
            raise Refused("invalid-op", str(e))
        return
    n = op_field(op, "id", int)
    dev = op_field(op, "device", str)
    if not 0 <= n <= 4095:
        raise Refused("invalid-op", f"{kind}: id out of range")
    cur = {core["id"]: core for core in eff[cid]["cores"]}.get(n)
    cores = entry.setdefault("cores", {})
    if kind == "add-core":
        lazy = op_field(op, "lazyStartup", bool, optional=True)
        if not dev.startswith(DEVICE_PREFIXES):
            raise Refused("invalid-op", "add-core: device must be a /dev/disk/by-id or by-path link")
        if cur is not None and base_name(cur["device"]) != base_name(dev):
            raise Refused("conflict", f"cache {cid} core {n} is {cur['device']}, not {dev}")
        for oid, c in eff.items():
            for core in c["cores"]:
                if base_name(core["device"]) == base_name(dev) and (oid, core["id"]) != (cid, n):
                    raise Refused("conflict", f"{dev} is already core {core['id']} of cache {oid}")
            if base_name(c["device"]) == base_name(dev):
                raise Refused("conflict", f"{dev} is the device of cache {oid}")
        if cur is not None:
            if lazy is not None:
                cores[str(n)] = {"device": cur["device"], "lazyStartup": lazy}
        else:
            cores[str(n)] = {"device": dev} if lazy is None else {"device": dev, "lazyStartup": lazy}
    else:
        if cur is None or base_name(cur["device"]) != base_name(dev):
            return
        base = {core["id"]: core for core in declared["caches"][cid]["cores"]}.get(n)
        if base is not None:
            cores[str(n)] = {"removed": base["device"]}
        else:
            cores.pop(str(n), None)


def tidy(ov):
    """Drops empty containers an op left behind."""
    out = {}
    for cid, ent in ov.items():
        ent = {k: v for k, v in ent.items() if not (k == "cores" and not v)}
        if ent:
            out[cid] = ent
    return out


# ---------------------------------------------------------------- files

def load_declared(path):
    try:
        with open(path) as f:
            d = json.load(f)
    except (OSError, ValueError) as e:
        raise Failure(f"cannot read {path}: {e}")
    if not isinstance(d, dict) or d.get("schema") != 1 or not isinstance(d.get("caches"), dict):
        raise Failure(f"{path} is not a schema 1 declared file")
    return d


def read_override(path, declared):
    """(override caches, existed). Raises OverrideError when the file is invalid."""
    try:
        with open(path) as f:
            text = f.read()
    except FileNotFoundError:
        return {}, False
    except OSError as e:
        raise OverrideError(f"cannot read {path}: {e}")
    try:
        data = json.loads(text)
    except ValueError as e:
        raise OverrideError(f"{path} is not valid JSON: {e}")
    return validate_override(data, declared), True


def write_atomic(path, text):
    d = os.path.dirname(path) or "."
    os.makedirs(d, exist_ok=True)
    tmp = os.path.join(d, f".{os.path.basename(path)}.{uuid.uuid4().hex[:8]}.tmp")
    try:
        with open(tmp, "w") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise
    with contextlib.suppress(OSError, AttributeError):
        fd = os.open(d, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


def write_override(path, ov):
    write_atomic(path, dump({"schema": 1, "caches": ov}))


@contextlib.contextmanager
def lock():
    if fcntl is None:
        yield
        return
    os.makedirs(run_dir(), exist_ok=True)
    with open(os.path.join(run_dir(), "lock"), "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def effective_doc(declared, caches, status, error, ov):
    return {
        "schema": 1,
        "caches": caches,
        "override": {
            "status": status,
            "error": error,
            "file": declared.get("overrideFile"),
            "caches": ov,
        },
    }


def write_tree(out, files):
    for rel, text in files.items():
        path = os.path.join(out, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)


def install_generation(files):
    run = run_dir()
    os.makedirs(run, exist_ok=True)
    gen = "gen." + uuid.uuid4().hex[:12]
    write_tree(os.path.join(run, gen), files)
    tmp = os.path.join(run, f"current.{uuid.uuid4().hex[:8]}")
    os.symlink(gen, tmp)
    os.replace(tmp, os.path.join(run, "current"))
    for name in os.listdir(run):
        if name.startswith("gen.") and name != gen:
            shutil.rmtree(os.path.join(run, name), ignore_errors=True)


# ---------------------------------------------------------------- commands

def cmd_render(args):
    declared = load_declared(args.declared)
    path = declared.get("overrideFile")
    rc = 0
    with contextlib.ExitStack() as stack:
        use_override = bool(path) and not args.no_override
        if use_override:
            stack.enter_context(lock())
        caches, status, error, ov = declared["caches"], "none", None, {}
        files = None
        if use_override:
            # Any failure on the override path falls back to the base, not only a validation error:
            # a traceback here would leave no conf, and no cache would load at boot.
            try:
                ov, existed = read_override(path, declared)
                caches = merge(declared, ov)
                status = "applied" if ov else "none"
                files = render_files(caches, effective_doc(declared, caches, status, error, ov))
            except Exception as e:
                why = str(e) if isinstance(e, OverrideError) else f"{type(e).__name__}: {e}"
                caches, ov, status, error, rc, files = declared["caches"], {}, "rejected", why, 1, None
                print(f"opencas-config: ERROR: override {path} rejected: {why}", file=sys.stderr)
            if args.prune and status != "rejected":
                new, log = prune(declared, ov)
                for line in log:
                    print(line)
                if new != ov:
                    try:
                        write_override(path, new)
                    except OSError as e:  # the merged render is still right; only the file keeps redundant entries
                        rc = 1
                        print(f"opencas-config: ERROR: cannot prune {path}: {e}", file=sys.stderr)
                    else:
                        ov = new
                        files = render_files(caches, effective_doc(declared, caches, "applied" if ov else "none", error, ov))
        if files is None:
            files = render_files(caches, effective_doc(declared, caches, status, error, ov))
        if args.out:
            write_tree(args.out, files)
        else:
            install_generation(files)
    return rc


def effective_now(declared, ops=None):
    path = declared.get("overrideFile")
    ov = {}
    if path:
        try:
            ov, _ = read_override(path, declared)
        except OverrideError as e:
            raise Refused("override-invalid", str(e))
    if ops is not None:
        ov = tidy(apply_ops(declared, ov, ops))
    try:
        caches = merge(declared, ov)
    except OverrideError as e:
        raise Refused("conflict", str(e))
    ov, _ = prune(declared, ov)
    return effective_doc(declared, caches, "applied" if ov else "none", None, ov)


def parse_ops(text):
    try:
        return json.loads(text)
    except ValueError as e:
        raise Refused("invalid-op", f"--ops is not valid JSON: {e}")


def cmd_show(args):
    declared = load_declared(args.declared)
    ops = parse_ops(args.ops) if args.ops is not None else None
    print(dump(effective_now(declared, ops)), end="")
    return 0


def cmd_edit(args):
    declared = load_declared(args.declared)
    path = declared.get("overrideFile")
    if not path:
        raise Failure("override not enabled")
    ops = parse_ops(args.ops)
    with lock():
        try:
            ov, existed = read_override(path, declared)
        except OverrideError as e:
            raise Refused("override-invalid", str(e))
        new = tidy(apply_ops(declared, ov, ops))
        try:
            merge(declared, new)
        except OverrideError as e:
            raise Refused("conflict", str(e))
        new, _ = prune(declared, new)
        if new == ov and (existed or not new):
            print("unchanged")
        else:
            write_override(path, new)
            print(f"written {path}")
    return 0


def cmd_check(args):
    """Would this override be accepted against that declared file? Read-only, takes no lock; for the
    pre-switch check with the new configuration's declared file."""
    declared = load_declared(args.declared)
    path = declared.get("overrideFile")
    if path:
        try:
            ov, _ = read_override(path, declared)
            merge(declared, ov)
        except Exception as e:  # as in render: anything that would make it fall back to the base
            why = str(e) if isinstance(e, OverrideError) else f"{type(e).__name__}: {e}"
            print(f"opencas-config: ERROR: override {path} would be rejected by the new configuration: {why}",
                  file=sys.stderr)
            return 1
    print("ok")
    return 0


def cmd_raw_devices(args):
    declared = load_declared(args.declared)
    caches = declared["caches"]
    try:
        with open(os.path.join(run_dir(), "current", "effective.json")) as f:
            caches = json.load(f)["caches"]
    except (OSError, ValueError, KeyError):
        pass
    seen = []
    for cid in sorted(caches):
        for dev in [caches[cid]["device"]] + [core["device"] for core in caches[cid]["cores"]]:
            if dev not in seen:
                seen.append(dev)
    for dev in seen:
        print(dev)
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(prog="opencas-config", description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)

    def common(sp):
        sp.add_argument("--declared", default=DEFAULT_DECLARED)

    r = sub.add_parser("render")
    common(r)
    r.add_argument("--out")
    r.add_argument("--no-override", action="store_true")
    r.add_argument("--prune", action="store_true")
    r.set_defaults(fn=cmd_render)
    s = sub.add_parser("show")
    common(s)
    s.add_argument("--ops")
    s.set_defaults(fn=cmd_show)
    e = sub.add_parser("edit")
    common(e)
    e.add_argument("--ops", required=True)
    e.set_defaults(fn=cmd_edit)
    k = sub.add_parser("check")
    common(k)
    k.set_defaults(fn=cmd_check)
    d = sub.add_parser("raw-devices")
    common(d)
    d.set_defaults(fn=cmd_raw_devices)
    args = p.parse_args(argv)
    try:
        return args.fn(args)
    except Refused as e:
        print(f"refused: [{e.code}] {e.text}")
        return 2
    except Failure as e:
        print(f"opencas-config: ERROR: {e}", file=sys.stderr)
        return 1
    except OSError as e:
        print(f"opencas-config: ERROR: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
