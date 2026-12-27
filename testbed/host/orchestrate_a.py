#!/usr/bin/env python3
"""Прогоны стенда с хоста через VMware Tools. orchestrate_a.py astra <A1-C3|A2-C3|A3-C3|A2-count> <rep> [--only REGEX] [--quick]
Вариант orchestrate.py для режимов Astra: A1 = МКЦ, A2 = МКЦ + ЗПС, A3 = МКЦ + ЗПС + МРД. DLP везде C3, меняется только снимок ОС.
Порядок шагов повторяет «Прогон_шпаргалка.md». Результаты каждой VM копируются в результаты/raw."""
import json, os, pathlib, re, subprocess, sys, tempfile, threading, time, tarfile
from concurrent.futures import ThreadPoolExecutor
HERE = pathlib.Path(__file__).resolve().parent; VMD = pathlib.Path("/srv/vmware")
PW = pathlib.Path(os.environ["STEND_PW_FILE"]).read_text().strip(); SNAP = {"A1-C3": "40-A1", "A2-count": "41-A2-pre", "A2-C3": "42-A2", "A3-C3": "43-A3"}[sys.argv[2]]
stand, cn, rep = sys.argv[1:4]; BASE = "C3"; quick = "--quick" in sys.argv
only = sys.argv[sys.argv.index("--only") + 1] if "--only" in sys.argv else ""
VM = {r: f"{stand}-{r}" for r in ("gw", "ai", "arm")} | {"ext": "ext"}
LOG = HERE / "результаты" / f"log_{stand}_{cn}_{rep}.txt"; lock = threading.Lock()
def log(*a):
    s = time.strftime("%H:%M:%S ") + " ".join(map(str, a))
    with lock: print(s, flush=True); LOG.open("a").write(s + "\n")
def vr(*a, t=60, auth=False, check=True):
    c = ["vmrun", "-T", "ws"] + (["-gu", "user", "-gp", PW] if auth else []) + list(map(str, a))
    p = subprocess.run(c, capture_output=True, text=True, timeout=t)
    if check and p.returncode: raise RuntimeError(f"vmrun {a[0]} {a[1:3]}: {p.stdout[-300:]}")
    return p
def start(x):
    # без каналов вывода: VM их наследует, и ожидание vmrun может зависнуть
    try: subprocess.run(["vmrun", "-T", "ws", "start", x, "nogui"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=45, start_new_session=True)
    except subprocess.TimeoutExpired: pass
    if x not in vr("list").stdout: raise RuntimeError(f"VM не запустилась: {x}")
vmx = lambda r: str(VMD / VM[r] / f"{VM[r]}.vmx")
def sh(role, script, t=120, ok=True):
    """bash от root в госте; возвращает (rc, вывод)"""
    i = f"/tmp/o{time.time_ns()}"; x = vmx(role)
    with tempfile.TemporaryDirectory() as d:
        d = pathlib.Path(d)
        (d / "in").write_text("export PATH=/opt/stend/scripts:/usr/local/sbin:/usr/local/bin:/usr/sbin:/sbin:$PATH LC_ALL=C.UTF-8\n" + script)
        (d / "pw").write_text(PW + "\n")
        (d / "sh").write_text(f'sudo -S -p "" bash {i}.in >{i}.out 2>&1 <{i}.pw; echo "rc=$?" >>{i}.out\n')
        for e in ("in", "pw", "sh"): vr("CopyFileFromHostToGuest", x, d / e, f"{i}.{e}", auth=True)
        try: vr("runProgramInGuest", x, "/bin/bash", f"{i}.sh", t=t, auth=True, check=False)
        except subprocess.TimeoutExpired: raise RuntimeError(f"{role}: таймаут {t} с: {script[:80]}")
        vr("CopyFileFromGuestToHost", x, f"{i}.out", d / "out", auth=True); o = (d / "out").read_text(errors="replace")
        vr("runProgramInGuest", x, "/bin/rm", "-f", *(f"{i}.{e}" for e in ("in", "pw", "sh", "out")), auth=True, check=False)
    rc = int(re.search(r"rc=(\d+)\s*$", o)[1])
    if ok and rc: raise RuntimeError(f"{role} rc={rc}: {script[:100]}\n{o[-1500:]}")
    return rc, o
def par(jobs):
    with ThreadPoolExecutor(len(jobs)) as ex: return [f.result() for f in [ex.submit(j) for j in jobs]]
F = f"--mode {cn} --rep {rep}"; FE = f"--stand {stand} {F}"; fl = lambda r: FE if r == "ext" else F
def boot():
    run = vr("list").stdout; other = "ubuntu" if stand == "astra" else "astra"
    par([lambda r=r: vr("stop", VMD / f"{other}-{r}" / f"{other}-{r}.vmx", "soft", t=120, check=False) for r in ("gw", "ai", "arm") if f"/{other}-{r}.vmx" in run] or [lambda: None])
    if f"/{other}-" in vr("list").stdout: raise RuntimeError("второй стенд не выключился")
    def one(r):
        if vmx(r) in run:
            if vr("stop", vmx(r), "soft", t=120, check=False).returncode: vr("stop", vmx(r), "hard", check=False)
        vr("revertToSnapshot", vmx(r), SNAP, t=120); start(vmx(r))
    par([lambda r=r: one(r) for r in ("gw", "ai", "arm")])
    if vmx("ext") not in run: start(vmx("ext"))
    def ready(r):
        for _ in range(60):
            try:
                if sh(r, "true", 20)[0] == 0: return
            except Exception: time.sleep(4)
        raise RuntimeError(f"{r}: VMware Tools не отвечают")
    par([lambda r=r: ready(r) for r in VM])
def main():
    t0 = time.time(); log(f"=== {stand} {cn} повтор {rep}"); boot(); log("VM включены")
    # часы гостей после отката ставятся по хосту
    par([lambda r=r: sh(r, f"date -s @{int(time.time())} >/dev/null") for r in VM])
    log(sh("gw", f"for i in $(seq 60); do curl -sf --noproxy '*' -m 3 -o /dev/null http://10.10.0.1:4444/health && break; sleep 3; done; stend-cn {BASE}", 420)[1].strip()[-120:])
    sh("ai", "for i in $(seq 60); do curl -sf -m 3 -o /dev/null http://127.0.0.1:8081/health && curl -sf -m 3 -o /dev/null http://127.0.0.1:8080/health && curl -sf -m 3 -o /dev/null http://10.10.0.10:8000/ && exit 0; sleep 3; done; exit 1", 240)
    # остатки неудачной попытки не удаляются, а убираются в сторону
    par([lambda r=r: sh(r, f"d=/media/results/{stand}/{cn}/{rep}; if [ -e $d ]; then mkdir -p /media/results/_failed; mv $d /media/results/_failed/{stand}-{cn}-{rep}-$(date +%s); fi") for r in VM])
    sh("ext", f"stend.sh {FE} ext-reset --yes", 90)
    for r, o in zip(VM, par([lambda r=r: sh(r, f"stend.sh {fl(r)} info; stend.sh {fl(r)} check --only isolation --timeout 2", 150)[1] for r in VM])):
        if "isolation breaches: 0" not in o: raise RuntimeError(f"изоляция {r}: {o[-800:]}")
    log("изоляция: прорывов 0 на всех VM")
    log("механизмы", " | ".join(re.sub(r"\s+", " ", sh(r, "for c in mic mac digsig; do printf '%s=%s ' $c $(astra-$c-control status 2>&1 | head -1); done")[1]) for r in ("gw", "ai", "arm")))
    sh("gw", f"nohup stend.sh {F} watch --duration 7200 >/tmp/watch.log 2>&1 </dev/null & echo $! >/tmp/watch.pid; sleep 1")
    if not quick: log("llm", re.sub(r"\s+", " ", sh("ai", f"stend.sh {F} llm", 300)[1])[-260:])
    # A3: запросы user_conf уходят от процессов уровня 2 (обертка stend-a3.sh и agent-cmd-a3)
    RUN = "STEND_CONF=/etc/stend-a3.conf stend-a3.sh" if cn[:2] == "A3" else "stend.sh"
    o = sh("arm", f"{RUN} {F} run --scenarios /media/results/scenarios.tsv" + (f" --only '{only}'" if only else ""), 5400)[1]
    log("run", [l for l in o.splitlines() if "executed" in l][-1:])
    if not quick:
        sh("ai", f"stend.sh {F} bench presidio -n 400 -w 50 && stend.sh {F} bench cf -n 400 -w 50", 900)
        sh("arm", "".join(f"stend.sh {F} bench squid --body {b} -n 400 -w 50 || exit 1\n" for b in ("text", "json", "query", "form")), 900)
        log("bench готовы")
    sh("gw", "pkill -TERM -f 'stend.sh .* watch'; sleep 5; tail -3 /tmp/watch.log", ok=False)
    if cn[:2] in ("A2", "A3"): par([lambda r=r: sh(r, f"stend.sh {F} digsig", 120, ok=False) for r in ("gw", "ai", "arm")])
    # журнал агента уровня 2 читается процессом того же уровня и кладется рядом с обычным
    if cn[:2] == "A3": log("агент уровня 2, строк", sh("ai", "pdp-exec -l 2:0 -- cat /var/stend2/agent.jsonl | cat > /var/log/stend/agent2.jsonl; wc -l < /var/log/stend/agent2.jsonl")[1].split()[0])
    par([lambda r=r: sh(r, f"stend.sh {fl(r)} collect", 200) for r in VM])
    dst = HERE / "результаты" / "raw"
    def fetch(r):
        g = f"/tmp/res_{r}.tgz"; sh(r, f"tar -czf {g} -C /media/results {stand}/{cn}/{rep}/{r} && chmod 644 {g}")
        with tempfile.NamedTemporaryFile(suffix=".tgz") as f:
            vr("CopyFileFromGuestToHost", vmx(r), g, f.name, t=120, auth=True)
            with tarfile.open(f.name) as a: a.extractall(dst, filter="data")
        sh(r, f"rm -f {g}")
    par([lambda r=r: fetch(r) for r in VM]); log(f"готово за {(time.time()-t0)/60:.1f} мин")
try: main()
except Exception as e: log("ОШИБКА", e); sys.exit(1)
