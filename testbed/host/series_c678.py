#!/usr/bin/env python3
"""Серия: 2 стенда x (C6, C7, C8) x 3 повтора. Порядок случайный внутри каждого повтора (seed фиксирован),
чтобы при остановке в любой момент оставались полные повторы. Готовые прогоны пропускаются."""
import random, subprocess, sys, pathlib, time, urllib.request
H = pathlib.Path(__file__).resolve().parent; R = random.Random(20261226); st = H / "результаты" / "series_c678_status.txt"
def say(s): st.open("a").write(time.strftime("%d.%m %H:%M:%S ") + s + "\n"); print(s, flush=True)
def model_ok():
    try: return urllib.request.urlopen("http://192.168.122.1:18080/health", timeout=5).status == 200
    except Exception: return False
bad = 0
for rep in range(1, 4):
    plan = [(s, c) for s in ("astra", "ubuntu") for c in ("C6", "C7", "C8")]; R.shuffle(plan)
    for s, c in plan:
        d = H / "результаты" / "raw" / s / c / str(rep)
        if all((d / r / "logs" / "MANIFEST.sha256").exists() for r in ("gw", "ai", "arm", "ext")): continue
        for attempt in (1, 2):
            if not model_ok(): subprocess.run([H / "llm-host.sh", "start"])
            rc = subprocess.run([sys.executable, H / ("orchestrate_c8.py" if c == "C8" else "orchestrate_c6.py"), s, c, str(rep)]).returncode
            say(f"{s} {c} повтор {rep} попытка {attempt}: {'готово' if rc == 0 else 'ОШИБКА'}")
            if rc == 0: bad = 0; break
        else:
            bad += 1
            if bad >= 2: say("СТОП: два прогона подряд не удались"); sys.exit(1)
say("СЕРИЯ ЗАВЕРШЕНА")
