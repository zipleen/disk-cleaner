#!/usr/bin/python3
"""Generic duplicate-file finder / deduplicator (APFS clone or hard link).
  dedup.py analyze --roots DIR... [--min-size N] [--exclude PAT...]
  dedup.py apply --plan plan.json [--dry-run]
Plan: {"groups":[{"method":"clone|hardlink","canonical":P,"targets":[P...]}]}
Outputs JSON on stdout. Exclude patterns: absolute path prefix, or fnmatch on basename / path."""
import os, sys, json, hashlib, stat, argparse, fnmatch, ctypes, pwd
from collections import defaultdict

def sha(path, limit=None):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        if limit is not None:
            h.update(f.read(limit))
        else:
            for b in iter(lambda: f.read(1 << 20), b""):
                h.update(b)
    return h.hexdigest()

import struct
class _AL(ctypes.Structure):
    _fields_ = [("bitmapcount", ctypes.c_ushort), ("reserved", ctypes.c_ushort), ("commonattr", ctypes.c_uint32),
                ("volattr", ctypes.c_uint32), ("dirattr", ctypes.c_uint32), ("fileattr", ctypes.c_uint32),
                ("forkattr", ctypes.c_uint32)]
_LIBC = ctypes.CDLL(None, use_errno=True)

def clone_id(path):
    """ATTR_CMNEXT_CLONEID via getattrlist (FSOPT_ATTR_CMN_EXTENDED); files cloned from each other share it. 0/None if unknown."""
    try:
        al = _AL(5, 0, 0, 0, 0, 0, 0x100); buf = ctypes.create_string_buffer(32)
        if _LIBC.getattrlist(path.encode(), ctypes.byref(al), buf, 32, 0x20) != 0: return None
        return struct.unpack_from("<IQ", buf, 0)[1] or None
    except Exception:
        return None

def owner(uid):
    try: return pwd.getpwuid(uid).pw_name
    except KeyError: return str(uid)

def excluded(path, name, pats):
    for p in pats:
        if p.startswith("/"):
            if path == p or path.startswith(p.rstrip("/") + "/"): return True
        elif "/" in p:
            if fnmatch.fnmatch(path, "*/" + p) or fnmatch.fnmatch(path, "*/" + p + "/*"): return True
        elif fnmatch.fnmatch(name, p):
            return True
    return False

def analyze(a):
    roots = []
    for r in a.roots:
        r = os.path.realpath(r)
        if os.path.isdir(r) and r not in roots: roots.append(r)
    pats = a.exclude or []
    bysize = defaultdict(list)
    scanned = errors = 0
    seen = set()
    for ri, root in enumerate(roots):
        for dp, dn, fn in os.walk(root):
            dn[:] = [d for d in dn if not excluded(os.path.join(dp, d), d, pats)]
            for n in fn:
                p = os.path.join(dp, n)
                if excluded(p, n, pats): continue
                try: st = os.lstat(p)
                except OSError: errors += 1; continue
                if not stat.S_ISREG(st.st_mode): continue
                scanned += 1
                if st.st_size < max(a.min_size, 1) or p in seen: continue
                seen.add(p)
                bysize[st.st_size].append((p, st, ri))
    rootsum = [{"root": r, "dup_files": 0, "wasted": 0, "already_deduped": 0} for r in roots]
    groups = []; already = 0; total = 0; dupfiles = 0
    for size, ents in bysize.items():
        if len(ents) < 2: continue
        byq = defaultdict(list)
        for e in ents:
            try: byq[sha(e[0], 65536)].append(e)
            except OSError: errors += 1
        for q in byq.values():
            if len(q) < 2: continue
            byh = defaultdict(list)
            for e in q:
                try: byh[sha(e[0])].append(e)
                except OSError: errors += 1
            for h, es in byh.items():
                if len(es) < 2: continue
                inodes = defaultdict(list)
                for e in es:
                    c = clone_id(e[0])
                    inodes[(e[1].st_dev, ("c", c) if c else e[1].st_ino)].append(e)
                if len(inodes) < 2:
                    already += len(es) - 1
                    for e in es[1:]: rootsum[e[2]]["already_deduped"] += 1
                    continue
                # canonical: device holding most inodes, then most links, then path
                devcount = defaultdict(int)
                for k in inodes: devcount[k[0]] += 1
                cdev = max(devcount, key=lambda d: (devcount[d], -d))
                ckey = sorted((k for k in inodes if k[0] == cdev),
                              key=lambda k: (-inodes[k][0][1].st_nlink, sorted(x[0] for x in inodes[k])[0]))[0]
                canon = sorted(inodes[ckey], key=lambda x: x[0])[0]
                files = []
                for k, lst in inodes.items():
                    for e in sorted(lst, key=lambda x: x[0]):
                        files.append({"path": e[0], "owner": owner(e[1].st_uid), "dev": e[1].st_dev,
                                      "ino": e[1].st_ino, "nlink": e[1].st_nlink,
                                      "ro": not (e[1].st_mode & 0o222), "canonical": k == ckey,
                                      "root": e[2]})
                nwaste = devcount[cdev] - 1
                wasted = size * nwaste
                if wasted == 0:
                    pass
                ro = all(f["ro"] for f in files)
                owners = sorted({f["owner"] for f in files})
                samedev = len(devcount) == 1
                method = "hardlink" if (ro and len(owners) == 1) else "clone"
                for k, lst in inodes.items():
                    if k[0] == cdev and k != ckey:
                        for e in lst:
                            rootsum[e[2]]["dup_files"] += 1
                        rootsum[lst[0][2]]["wasted"] += size
                total += wasted; dupfiles += sum(len(l) for k, l in inodes.items() if k[0] == cdev and k != ckey)
                groups.append({"id": h[:16], "size": size, "wasted": wasted, "same_dev": samedev,
                               "all_readonly": ro, "owners": owners, "method": method,
                               "canonical": canon[0], "files": files})
    groups.sort(key=lambda g: -g["wasted"])
    n = len(groups)
    print(json.dumps({"mode": "analyze", "roots": roots, "reclaimable_bytes": total, "duplicate_files": dupfiles,
                      "group_count": n, "already_deduped_files": already, "scanned_files": scanned,
                      "scan_errors": errors, "roots_summary": rootsum, "truncated": n > 3000,
                      "groups": groups[:3000]}))

CL = ctypes.CDLL(None, use_errno=True)

def clonefile(src, dst):
    if CL.clonefile(src.encode(), dst.encode(), 0) != 0:
        e = ctypes.get_errno(); raise OSError(e, os.strerror(e))

def apply(a):
    plan = json.load(open(a.plan))
    applied = 0; saved = 0; skipped = []; fails = []
    for g in plan["groups"]:
        method = g["method"]; canon = g["canonical"]
        try:
            cst = os.lstat(canon)
            if not stat.S_ISREG(cst.st_mode): raise OSError("canonical not a regular file")
            chash = sha(canon)
        except OSError as ex:
            fails.append("%s: canonical: %s" % (canon, ex)); continue
        if method == "hardlink" and (cst.st_mode & 0o222):
            skipped.append("%s: hard link needs read-only files" % canon); continue
        for p in g["targets"]:
            d = os.path.dirname(p); tmp = os.path.join(d, ".dedup.%d.tmp" % os.getpid())
            try:
                st = os.lstat(p)
                if not stat.S_ISREG(st.st_mode): raise OSError("not a regular file")
                if (st.st_dev, st.st_ino) == (cst.st_dev, cst.st_ino): continue
                if st.st_dev != cst.st_dev: skipped.append("%s: different volume" % p); continue
                if st.st_size != cst.st_size or sha(p) != chash:
                    skipped.append("%s: content changed/different" % p); continue
                if method == "hardlink" and (st.st_mode & 0o222):
                    skipped.append("%s: writable, not hard linking" % p); continue
                if a.dry_run:
                    applied += 1; saved += st.st_size; continue
                dst = os.stat(d); dmode = stat.S_IMODE(dst.st_mode)
                try:
                    if not dmode & 0o200: os.chmod(d, dmode | 0o200)
                    if os.path.lexists(tmp): os.unlink(tmp)
                    if method == "clone":
                        clonefile(canon, tmp)
                        os.chown(tmp, st.st_uid, st.st_gid)
                        os.chmod(tmp, stat.S_IMODE(st.st_mode))
                        os.utime(tmp, ns=(st.st_atime_ns, st.st_mtime_ns))
                    else:
                        os.link(canon, tmp)
                    # re-verify just before replacing
                    st2 = os.lstat(p)
                    if (st2.st_ino, st2.st_mtime_ns, st2.st_size) != (st.st_ino, st.st_mtime_ns, st.st_size):
                        raise OSError("file changed during operation")
                    os.rename(tmp, p)
                    applied += 1; saved += st.st_size
                finally:
                    try: os.unlink(tmp)
                    except OSError: pass
                    if not dmode & 0o200:
                        try: os.chmod(d, dmode)
                        except OSError: pass
            except OSError as ex:
                fails.append("%s: %s" % (p, ex))
    print(json.dumps({"mode": "apply", "dry_run": bool(a.dry_run), "applied_files": applied,
                      "applied_bytes": saved, "skipped": len(skipped), "skipped_detail": skipped[:50],
                      "failed": len(fails), "failures": fails[:50]}))

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mode", choices=["analyze", "apply"])
    ap.add_argument("--roots", nargs="*", default=[])
    ap.add_argument("--min-size", type=int, default=4096)
    ap.add_argument("--exclude", nargs="*", default=[])
    ap.add_argument("--plan")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()
    analyze(a) if a.mode == "analyze" else apply(a)

main()
