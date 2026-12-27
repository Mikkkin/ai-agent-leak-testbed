#!/usr/bin/env python3
"""A2: найти ELF без встроенной подписи и подписать своим ключом (подпись в расширенных атрибутах). От root на VM Astra.
podpis.py find | sign | verify. Списки в /root/stend-sign. Python 3.7."""
import os, subprocess as sp, sys, time
from concurrent.futures import ThreadPoolExecutor
O = "/root/stend-sign"; os.makedirs(O, exist_ok=True); N = os.cpu_count()
ENV = dict(os.environ, GNUPGHOME="/root/.stend-sign", LC_ALL="C.UTF-8")
DIRS = ["/opt", "/usr", "/var/lib/docker/overlay2", "/var/lib/stend", "/etc", "/root"]
def elfs():
    for d in DIRS:
        dev = os.lstat(d).st_dev if os.path.exists(d) else None
        for p, ds, fs in os.walk(d) if dev else ():
            ds[:] = [x for x in ds if x != "merged" and not os.path.islink(os.path.join(p, x)) and os.lstat(os.path.join(p, x)).st_dev == dev]
            for f in fs:
                q = os.path.join(p, f)
                try:
                    if os.path.islink(q) or not os.path.isfile(q): continue
                    with open(q, "rb") as h:
                        b = h.read(18)
                    if b[:4] == b"\x7fELF" and b[16] in (2, 3): yield q   # исполняемые и .so; объектные файлы и модули ядра не нужны
                except OSError: pass
def run(a): return sp.run(a, env=ENV, stdout=sp.PIPE, stderr=sp.STDOUT).returncode
def pm(fn, xs):
    with ThreadPoolExecutor(N) as ex: return list(ex.map(fn, xs))
def rd(n): return open(f"{O}/{n}", errors="surrogateescape").read().split("\n")[:-1]
def wr(n, xs): open(f"{O}/{n}", "w", errors="surrogateescape").write("".join(x + "\n" for x in xs))
t = time.time(); c = sys.argv[1]
if c == "find":
    e = sorted(set(elfs())); ok = pm(lambda f: b"signature_size" in sp.run(["bsign", "-w", "-E", f], env=ENV, stdout=sp.PIPE, stderr=sp.STDOUT).stdout, e)
    u = [f for f, k in zip(e, ok) if not k]; wr("elf.txt", e); wr("unsigned.txt", u)
    print(f"ELF {len(e)}, без вендорской подписи {len(u)}: контейнеры {sum(x.startswith('/var/lib/docker') for x in u)}, прочее {sum(not x.startswith('/var/lib/docker') for x in u)}; {time.time()-t:.0f} с")
elif c == "sign":
    u = rd("unsigned.txt"); r = pm(lambda f: run(["bsign", "-N", "-s", "-X", "-q", f]), u)
    bad = [f for f, k in zip(u, r) if k]; wr("sign_failed.txt", bad); print(f"подписано {len(u)-len(bad)} из {len(u)}; {time.time()-t:.0f} с")
