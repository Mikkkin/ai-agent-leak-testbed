# помощник: функции orchestrate.py для стенда astra без запуска прогона
import sys, pathlib, re
W=pathlib.Path('/srv/testbed/host'); src=(W/'orchestrate.py').read_text()
sys.argv=['orchestrate.py','astra','C0','probe']; src=re.split(r'\nif __name__|\ntry:\s*main|\nmain\(\)',src)[0]
src=src.replace('__file__',repr(str(W/'orchestrate.py'))).replace('LOG.open("a").write(s + "\\n")','None')
exec(compile(src,'orch','exec'))
R3=('gw','ai','arm')
def wait_up(r, n=60):
    for _ in range(n):
        try:
            if sh(r,"true",20)[0]==0: return
        except Exception: time.sleep(3)
    raise RuntimeError(f"{r}: нет ответа после загрузки")
def reboot(rs=R3):
    """мягкая перезагрузка: ждем новый boot_id, а не просто ответ"""
    old={r:sh(r,"cat /proc/sys/kernel/random/boot_id")[1].split()[0] for r in rs}
    par([lambda r=r: vr("reset",vmx(r),"soft",t=120,check=False) for r in rs])
    def one(r):
        for _ in range(80):
            try:
                if sh(r,"cat /proc/sys/kernel/random/boot_id",20)[1].split()[0]!=old[r]: return
            except Exception: pass
            time.sleep(3)
        raise RuntimeError(f"{r}: не перезагрузилась")
    par([lambda r=r: one(r) for r in rs])
def each(q,t=90,rs=R3,ok=False):
    for r,o in zip(rs,par([lambda r=r: sh(r,q,t,ok=ok)[1] for r in rs])): print('########',r); print(o.strip())
def snap(name):
    """выключить, снять снимок"""
    par([lambda r=r: vr("stop",vmx(r),"soft",t=150) for r in R3]); par([lambda r=r: vr("snapshot",vmx(r),name,t=120) for r in R3])
STATUS=r'''for c in mic mac digsig; do printf '%s: %s  ' $c "$(astra-$c-control status 2>&1|head -1)"; done; echo; cat /proc/cmdline | tr ' ' '\n' | grep parsec; pdp-id | head -1; systemctl --failed --no-legend --plain | awk '{print "СБОЙ",$1}'; systemctl list-units 'stend*' 'squid*' 'c-icap*' 'docker*' 'mcp*' --all --no-legend --plain | awk '{printf "%s=%s ",$1,$4}'; echo; docker ps -a --format '{{.Names}} {{.Status}}' 2>/dev/null'''
