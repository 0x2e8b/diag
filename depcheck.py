#!/usr/bin/python3 -I
"""depcheck.py <ignore-csv> <deb>...: are all Depends/Pre-Depends of these debs satisfied by installed packages
plus the given debs? Prints each unsatisfied dependency; exit 1 if any. Used by ntopup.sh (dpkg --dry-run misses them)."""
import subprocess, sys

def run(*a):
    return subprocess.run(a, capture_output=True, text=True).stdout

def cmpv(a, op, b):
    return subprocess.run(["dpkg", "--compare-versions", a, {"=": "eq", ">=": "ge", "<=": "le", ">>": "gt", "<<": "lt"}[op], b]).returncode == 0

have = {}   # name -> list of versions (None = virtual, no version)
def add(name, ver):
    have.setdefault(name.split(":")[0], []).append(ver)
def provides(text):
    for p in filter(None, (x.strip() for x in text.split(","))):
        n, _, v = p.partition("(")
        add(n.strip(), v.strip(" =)") or None)

out = run("dpkg-query", "-W", "-f=${db:Status-Status}\t${Package}\t${Version}\t${Provides}\n")
for line in out.splitlines():
    st, n, v, pr = (line.split("\t") + ["", "", "", ""])[:4]
    if st == "installed":
        add(n, v); provides(pr)
ignore = set(filter(None, sys.argv[1].split(",")))
debs = sys.argv[2:]
fields = []
for d in debs:
    f = dict(l.split(": ", 1) for l in run("dpkg-deb", "-f", d, "Package", "Version", "Provides", "Depends", "Pre-Depends").splitlines() if ": " in l)
    newname = f.get("Package", "")
    have.pop(newname, None)                    # the new deb replaces the installed version
    fields.append(f)
for f in fields:
    add(f["Package"], f["Version"]); provides(f.get("Provides", ""))
bad = 0
for f in fields:
    for dep in filter(None, (x.strip() for x in (f.get("Pre-Depends", "") + "," + f.get("Depends", "")).split(","))):
        ok = False
        for alt in (a.strip() for a in dep.split("|")):
            n, _, rest = alt.partition("(")
            n = n.strip().split(":")[0]
            if n in ignore:
                ok = True; break
            if rest:
                op, v = rest.strip(" )").split(None, 1) if " " in rest.strip(" )") else (rest[:2], rest[2:].strip(" )"))
                ok = any(x is not None and cmpv(x, op, v.strip()) for x in have.get(n, []))
            else:
                ok = n in have
            if ok: break
        if not ok:
            bad += 1
            cur = ", ".join(x for x in have.get(dep.split("(")[0].split("|")[0].strip(), []) if x) or "not installed"
            print(f"  {f['Package']} needs {dep}  (on host: {cur})")
sys.exit(1 if bad else 0)
