#!/usr/bin/python3
"""Read-only scan of other users' home folders. Prints one JSON object per line:
{user, kind, name, path, size (allocated bytes), mtime (epoch), detail, note}
Usage: scan_users.py [--root /Users] [--user NAME ...]
Env: DC_USERS_ROOT overrides --root; DC_SKIP_USER is skipped (the current user).
Nothing is modified."""
import os, sys, json, plistlib, argparse

MB = 1024 * 1024

def walk(path):
    """(allocated bytes, newest mtime) of path, not following symlinks."""
    size, newest, stack = 0, 0.0, [path]
    while stack:
        p = stack.pop()
        try:
            st = os.lstat(p)
        except OSError:
            continue
        size += st.st_blocks * 512
        newest = max(newest, st.st_mtime)
        if os.path.isdir(p) and not os.path.islink(p):
            try:
                with os.scandir(p) as it:
                    stack.extend(e.path for e in it)
            except OSError:
                pass
    return size, newest

def kids(p):
    try:
        return sorted(os.path.join(p, n) for n in os.listdir(p))
    except OSError:
        return []

def isdir(p): return os.path.isdir(p) and not os.path.islink(p)

def readplist(p):
    try:
        with open(p, "rb") as f:
            return plistlib.load(f)
    except Exception:
        return {}

STATES = {0: "Creating", 1: "Shutdown", 2: "Booting", 3: "Booted", 4: "ShuttingDown"}

def emit(user, kind, path, name=None, detail="", min_size=0):
    size, m = walk(path)
    if size < min_size or size <= 0:
        return
    print(json.dumps({"user": user, "kind": kind, "name": name or os.path.basename(path),
                      "path": path, "size": size, "mtime": m, "detail": detail}), flush=True)

def scan_user(user, home):
    L = home + "/Library"
    for p in kids(L + "/Developer/Xcode/DerivedData"):
        if isdir(p) and os.path.basename(p) != "ModuleCache.noindex":
            ws = readplist(p + "/info.plist").get("WorkspacePath", "")
            emit(user, "derived", p, detail=ws)
    for p in kids(L + "/Developer/CoreSimulator/Devices"):
        if isdir(p) and len(os.path.basename(p)) == 36:
            d = readplist(p + "/device.plist")
            rt = str(d.get("runtime", "")).replace("com.apple.CoreSimulator.SimRuntime.", "")
            st = d.get("state")
            info = " / ".join(x for x in [d.get("name", ""), rt, STATES.get(st, str(st) if st is not None else "")] if x)
            emit(user, "sim", p, name=info or os.path.basename(p), detail=os.path.basename(p))
    xc = L + "/Developer/Xcode"
    for ds in kids(xc):
        if ds.endswith("DeviceSupport"):
            for p in kids(ds):
                emit(user, "devsupport", p, name=os.path.basename(ds) + "/" + os.path.basename(p))
    for p in kids(xc + "/Archives"):
        emit(user, "archives", p)
    for p in kids(L + "/Caches"):
        emit(user, "caches", p, min_size=20 * MB)
    for p in kids(home + "/.cache"):
        emit(user, "caches", p, name=".cache/" + os.path.basename(p), min_size=20 * MB)
    for rel in (".gradle/caches", ".npm/_cacache", "go/pkg/mod/cache"):
        if isdir(home + "/" + rel):
            emit(user, "caches", home + "/" + rel, name=rel, min_size=20 * MB)
    cl = L + "/Application Support/Claude"
    for sub in ("Cache", "Code Cache", "GPUCache", "vm_bundles"):
        for p in kids(cl + "/" + sub):
            emit(user, "caches", p, name="Claude/" + sub + "/" + os.path.basename(p), min_size=20 * MB)
    if os.path.lexists(home + "/.Trash"):
        emit(user, "trash", home + "/.Trash", name="Trash")
    for p in kids(home + "/Downloads"):
        emit(user, "downloads", p, min_size=200 * MB)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default="/Users")
    ap.add_argument("--user", action="append")
    a = ap.parse_args()
    root = os.environ.get("DC_USERS_ROOT", a.root)
    skip = os.environ.get("DC_SKIP_USER", "")
    for u in a.user or sorted(os.listdir(root)):
        if u == "Shared" or u.startswith(".") or (u == skip and not a.user):
            continue
        h = os.path.join(root, u)
        if isdir(h):
            scan_user(u, h)

main()
