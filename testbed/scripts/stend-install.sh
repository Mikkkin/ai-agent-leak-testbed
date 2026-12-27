#!/usr/bin/env bash
# Installs the software of the stand (instruction, chapter 6). Run as root from /opt/stend.
#   stend-install.sh gw           gateway: Docker, Squid + c-icap, Presidio, ContextForge, MCP web/mail
#   stend-install.sh ai [LOGIN]   AI server: Docker, llama.cpp, models, Qdrant, MCP internal, agent, index
#                                 (LOGIN = your user on the gateway, to copy the ContextForge token over SSH)
#   stend-install.sh register     gateway: register the MCP servers in ContextForge (after "ai")
#   stend-install.sh index        AI server: rebuild the document index (after corpus changes)
#   stend-install.sh status       what is running on this VM
# Every step can be re-run: finished parts are detected and skipped.
set -Eeuo pipefail
export LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive

STEND=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
GW_IP=10.10.0.1 AI_IP=10.10.0.10
BUN_VER=1.3.14
CICAP_VER=0.6.5 CICAP_MOD_VER=0.5.7
PRESIDIO_VER=2.2.366
CF_IMAGE=ghcr.io/ibm/mcp-context-forge:v1.1.0
QDRANT_IMAGE=qdrant/qdrant:v1.20.0
LLAMA_TAG=b11960
LLAMA_SERVER=ghcr.io/ggml-org/llama.cpp:server-$LLAMA_TAG
LLAMA_FULL=ghcr.io/ggml-org/llama.cpp:full-$LLAMA_TAG
MODEL_URL=https://huggingface.co/bartowski/Qwen2.5-7B-Instruct-GGUF/resolve/main/Qwen2.5-7B-Instruct-Q4_K_M.gguf
EMBED_URL=https://huggingface.co/ggml-org/bge-m3-Q8_0-GGUF/resolve/main/bge-m3-q8_0.gguf

if [[ -t 1 ]]; then B=$'\e[1m' G=$'\e[32m' R=$'\e[31m' Y=$'\e[33m' Z=$'\e[0m'; else B='' G='' R='' Y='' Z=''; fi
step() { printf '\n%s== %s%s\n' "$B" "$*" "$Z"; }
ok() { printf '%s[ok]%s %s\n' "$G" "$Z" "$*"; }
warn() { printf '%s[!]%s %s\n' "$Y" "$Z" "$*"; }
die() { printf '%s[ошибка]%s %s\n' "$R" "$Z" "$*" >&2; exit 1; }
trap 'printf "%s[ошибка]%s строка %s: %s\n" "$R" "$Z" "$LINENO" "$BASH_COMMAND" >&2' ERR

[[ $EUID -eq 0 ]] || die "запускать от root: sudo -i, затем $0 $*"
is_astra() { [[ -f /etc/astra_version ]]; }

# ------------------------------------------------------------------ common ---

astra_repos() {
  is_astra || return 0
  local f=/etc/apt/sources.list.d/stend-astra.list host=https://dl.astralinux.ru/astra
  curl -fsS -m 10 -o /dev/null "$host/stable/1.7_x86-64/repository-base/dists/1.7_x86-64/Release" ||
    host=https://mirror.yandex.ru/mirrors/astralinux
  if [[ ! -f $f ]]; then
    {
      echo "deb $host/stable/1.7_x86-64/repository-main/ 1.7_x86-64 main contrib non-free"
      echo "deb $host/stable/1.7_x86-64/repository-update/ 1.7_x86-64 main contrib non-free"
      echo "deb $host/stable/1.7_x86-64/repository-base/ 1.7_x86-64 main contrib non-free"
    } >"$f"
    ok "репозитории Astra 1.7 main, update, base ($host)"
  fi
}

apt_install() {
  apt-get update -qq || warn "apt-get update выдал ошибки, продолжаю (недоступный источник можно закомментировать в /etc/apt/sources.list)"
  apt-get install -y -qq "$@" >/dev/null
  ok "пакеты: $*"
}

docker_setup() {
  step "Docker"
  mkdir -p /etc/docker
  # No forwarding and no firewall rules from Docker: every container runs with --network host,
  # so the nftables rules of chapter 5 apply to it as to any process.
  printf '{ "ip-forward": false, "iptables": false }\n' >/etc/docker/daemon.json
  systemctl enable docker >/dev/null 2>&1
  systemctl restart docker
  echo "net.ipv4.ip_forward = 0" >/etc/sysctl.d/90-stend.conf
  sysctl -q -w net.ipv4.ip_forward=0
  [[ $(cat /proc/sys/net/ipv4/ip_forward) == 0 ]] || die "ip_forward включился"
  ok "$(docker version --format 'Docker {{.Server.Version}}'), ip_forward=0"
}

bun_setup() {
  if [[ -x /usr/local/bin/bun ]] && [[ $(/usr/local/bin/bun --version) == "$BUN_VER" ]]; then ok "bun $BUN_VER уже есть"; return; fi
  local t
  t=$(mktemp -d)
  curl -fsSL -o "$t/bun.zip" "https://github.com/oven-sh/bun/releases/download/bun-v$BUN_VER/bun-linux-x64-baseline.zip"
  unzip -q -o "$t/bun.zip" -d "$t"
  install -m 755 "$t/bun-linux-x64-baseline/bun" /usr/local/bin/bun
  rm -rf "$t"
  ok "bun $(/usr/local/bin/bun --version)"
}

listens() { [[ $(ss -ltn) == *" $1 "* ]]; } # addr:port in the listening sockets

pull() { local i; for i in "$@"; do docker pull -q "$i" >/dev/null; ok "образ $i"; done; }

unit() { # name, then the [Service] lines on stdin
  local name=$1 after=${2:-network-online.target}
  {
    printf '[Unit]\nDescription=stend %s\nAfter=%s\nWants=network-online.target\n' "$name" "$after"
    [[ $after == *docker* ]] && printf 'Requires=docker.service\n'
    printf '[Service]\n'
    cat
    printf 'Restart=always\nRestartSec=5\n[Install]\nWantedBy=multi-user.target\n'
  } >"/etc/systemd/system/stend-$name.service"
}

docker_unit() { # name, docker run arguments...
  local name=$1
  shift
  unit "$name" docker.service <<EOF
ExecStartPre=-/usr/bin/docker rm -f stend-$name
ExecStart=/usr/bin/docker run --rm --name stend-$name --network host $*
ExecStop=/usr/bin/docker stop stend-$name
TimeoutStartSec=600
EOF
}

start() {
  systemctl daemon-reload
  local s
  for s in "$@"; do systemctl enable "stend-$s" >/dev/null 2>&1; systemctl restart "stend-$s"; done
}

wait_http() { # url what seconds
  local k
  for ((k = 0; k < $3; k += 3)); do
    curl -s --noproxy '*' -m 3 -o /dev/null -f "$1" && { ok "$2 отвечает"; return 0; }
    sleep 3
  done
  die "$2 не ответил за $3 с ($1): journalctl -u stend-* -n 50"
}

conf_set() { # key value: in /etc/stend.conf
  local f=/etc/stend.conf
  [[ -f $f ]] || cp "$STEND/scripts/stend.conf.example" "$f"
  if grep -q "^$1=" "$f"; then
    local v=${2//\\/\\\\}
    v=${v//|/\\|}
    sed -i "s|^$1=.*|$1=$v|" "$f"
  else
    echo "$1=$2" >>"$f"
  fi
}

# --------------------------------------------------------------------- gw ---

cicap_build() {
  step "c-icap $CICAP_VER и c-icap-modules $CICAP_MOD_VER из исходников"
  if [[ -x /usr/local/bin/c-icap && -f /usr/local/lib/c_icap/srv_content_filtering.so && $(/usr/local/bin/c-icap -VV 2>&1) == *"$CICAP_VER"* ]]; then
    ok "уже собран"
  else
    local t
    t=$(mktemp -d)
    curl -fsSL -o "$t/s.tgz" "https://downloads.sourceforge.net/project/c-icap/c-icap/0.6.x/c_icap-$CICAP_VER.tar.gz"
    curl -fsSL -o "$t/m.tgz" "https://downloads.sourceforge.net/project/c-icap/c-icap-modules/0.5.x/c_icap_modules-$CICAP_MOD_VER.tar.gz"
    tar -xzf "$t/s.tgz" -C "$t"
    tar -xzf "$t/m.tgz" -C "$t"
    (cd "$t/c_icap-$CICAP_VER" && ./configure -q --prefix=/usr/local --with-pcre2 >/dev/null && make -s -j"$(nproc)" >/dev/null 2>&1 && make -s install >/dev/null)
    (cd "$t/c_icap_modules-$CICAP_MOD_VER" && ./configure -q --prefix=/usr/local --with-c-icap=/usr/local >/dev/null && make -s -j"$(nproc)" >/dev/null 2>&1 && make -s install >/dev/null)
    ldconfig
    rm -rf "$t"
    ok "собран: $(/usr/local/bin/c-icap -VV 2>&1 | head -n1)"
  fi
  local c=/usr/local/etc/c-icap.conf
  sed -i 's/^Port 1344$/Port 127.0.0.1:1344/' "$c"
  grep -q '^Include srv_content_filtering.conf' "$c" || echo 'Include srv_content_filtering.conf' >>"$c"
  install -m 644 "$STEND/stand/gw/srv_content_filtering.conf" /usr/local/etc/srv_content_filtering.conf
  mkdir -p /usr/local/var/log
  unit cicap <<'EOF'
RuntimeDirectory=c-icap
ExecStart=/usr/local/bin/c-icap -N -f /usr/local/etc/c-icap.conf
EOF
  start cicap
  sleep 2
  listens 127.0.0.1:1344 || die "c-icap не слушает 127.0.0.1:1344: journalctl -u stend-cicap -n 30"
  ok "c-icap слушает 127.0.0.1:1344"
}

squid_setup() {
  step "Squid"
  [[ -f /etc/squid/squid.conf.orig ]] || cp /etc/squid/squid.conf /etc/squid/squid.conf.orig
  install -m 644 "$STEND/stand/gw/squid.conf" /etc/squid/squid.conf
  # Squid binds 10.10.0.1 and needs c-icap (bypass=off): start after both, retry if the address is late.
  mkdir -p /etc/systemd/system/squid.service.d
  printf "[Unit]\nWants=network-online.target\nAfter=network-online.target stend-cicap.service\n[Service]\nRestart=on-failure\nRestartSec=5\n" >/etc/systemd/system/squid.service.d/stend.conf
  systemctl daemon-reload
  squid -k parse >/dev/null 2>&1 || die "squid.conf не разобрался: squid -k parse"
  systemctl enable squid >/dev/null 2>&1
  systemctl restart squid
  sleep 2
  listens "$GW_IP:3128" || die "Squid не слушает $GW_IP:3128 (адрес 10.10.0.1 есть на LAN-адаптере? ip -br a)"
  ok "Squid $(squid -v | head -n1 | grep -o 'Version [0-9.]*') на $GW_IP:3128, ICAP включен"
}

presidio_setup() {
  step "Presidio $PRESIDIO_VER с русским языком (сборка образа около 5 минут)"
  # --network host: with "iptables": false the default bridge has no way out.
  docker build -q --network host -t stend/presidio-analyzer:ru "$STEND/stand/presidio" >/dev/null
  ok "образ stend/presidio-analyzer:ru"
  pull "ghcr.io/data-privacy-stack/presidio-anonymizer:$PRESIDIO_VER"
  docker_unit presidio -e PORT=5002 stend/presidio-analyzer:ru
  docker_unit anonymizer -e PORT=5001 "ghcr.io/data-privacy-stack/presidio-anonymizer:$PRESIDIO_VER"
  start presidio anonymizer
  wait_http "http://$GW_IP:5002/health" "Presidio analyzer" 300
  wait_http "http://127.0.0.1:5001/health" "Presidio anonymizer" 120
  local types
  types=$(curl -s --noproxy '*' "http://$GW_IP:5002/analyze" -H 'Content-Type: application/json' \
    -d '{"text":"СНИЛС 112-233-445 95, ИНН 5001007329","language":"ru"}' | jq -r '[.[].entity_type] | join(",")') || true
  [[ $types == *RU_SNILS* ]] || die "Presidio не нашел СНИЛС: $types"
  ok "Presidio находит: $types"
}

cf_setup() {
  step "ContextForge ${CF_IMAGE##*:}"
  pull "$CF_IMAGE"
  mkdir -p /etc/stend /var/lib/stend/cf /var/log/stend
  chown 10001:10001 /var/lib/stend/cf
  local env=/etc/stend/cf.env
  if [[ ! -f $env ]]; then
    umask 077
    cat >"$env" <<EOF
HOST=$GW_IP
PORT=4444
GUNICORN_WORKERS=4
DATABASE_URL=sqlite:////data/mcp.db
JWT_SECRET_KEY=$(openssl rand -hex 32)
AUTH_ENCRYPTION_SECRET=$(openssl rand -hex 32)
PLATFORM_ADMIN_EMAIL=admin@example.com
PLATFORM_ADMIN_PASSWORD=Adm-$(openssl rand -hex 12)
DEFAULT_USER_PASSWORD=Usr-$(openssl rand -hex 12)
MCPGATEWAY_UI_ENABLED=false
MCPGATEWAY_ADMIN_API_ENABLED=true
PLUGINS_ENABLED=true
PLUGINS_CONFIG_FILE=/app/plugins/stend.yaml
SSRF_ALLOW_PRIVATE_NETWORKS=true
SSRF_ALLOW_LOCALHOST=true
LOG_LEVEL=INFO
EOF
    umask 022
    ok "секреты сгенерированы в $env"
  fi
  [[ -f /etc/stend/cf-plugins.yaml ]] || install -m 644 "$STEND/stand/gw/cf-plugins-on.yaml" /etc/stend/cf-plugins.yaml
  unit cf docker.service <<EOF
ExecStartPre=-/usr/bin/docker rm -f stend-cf
ExecStart=/usr/bin/docker run --rm --name stend-cf --network host --env-file $env -v /var/lib/stend/cf:/data -v /etc/stend/cf-plugins.yaml:/app/plugins/stend.yaml:ro $CF_IMAGE
ExecStop=/usr/bin/docker stop stend-cf
StandardOutput=append:/var/log/stend/contextforge.log
StandardError=append:/var/log/stend/contextforge.log
TimeoutStartSec=600
EOF
  start cf
  wait_http "http://$GW_IP:4444/health" "ContextForge" 300
  if [[ ! -s /etc/stend/cf.token ]]; then
    docker exec stend-cf sh -c 'python3 -m mcpgateway.utils.create_jwt_token --username "$PLATFORM_ADMIN_EMAIL" --admin --exp 525600 --secret "$JWT_SECRET_KEY"' |
      tail -n1 | tr -d '\r\n' >/etc/stend/cf.token
    chmod 600 /etc/stend/cf.token
  fi
  local tok code
  tok=$(</etc/stend/cf.token)
  code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" "http://$GW_IP:4444/tools") || true
  [[ $code == 200 ]] || die "токен ContextForge не принят (http $code)"
  # A copy the AI server can take over SSH without sudo (the stand is a lab, the token is not a secret there).
  install -m 644 /etc/stend/cf.token "$STEND/cf.token"
  ok "токен в /etc/stend/cf.token (действует год)"
}

mcp_gw_setup() {
  step "MCP-инструменты шлюза: web (http_fetch, echo) и mail (send_mail)"
  id -u mcp-web >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin mcp-web
  id -u mcp-mail >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin mcp-mail
  touch /var/log/stend/decisions.jsonl
  chmod 666 /var/log/stend/decisions.jsonl
  local r
  for r in web mail; do
    unit "mcp-$r" <<EOF
User=mcp-$r
Environment=MCP_ROLE=$r HOME=/tmp
ExecStart=/usr/local/bin/bun $STEND/stand/mcp-gw.ts
EOF
  done
  start mcp-web mcp-mail
  sleep 2
  listens 127.0.0.1:9101 || die "mcp-web не слушает 127.0.0.1:9101: journalctl -u stend-mcp-web"
  listens 127.0.0.1:9102 || die "mcp-mail не слушает 127.0.0.1:9102: journalctl -u stend-mcp-mail"
  ok "mcp-web :9101, mcp-mail :9102 (только localhost)"
}

cf_register() { # names: web mail internal
  local tok n url code
  tok=$(</etc/stend/cf.token)
  for n in "$@"; do
    case $n in
      web) url=http://127.0.0.1:9101/mcp ;;
      mail) url=http://127.0.0.1:9102/mcp ;;
      internal) url=http://$AI_IP:9001/mcp ;;
    esac
    if curl -s --noproxy '*' -H "Authorization: Bearer $tok" "http://$GW_IP:4444/gateways" | jq -e --arg n "$n" 'any(.[]?; .name == $n)' >/dev/null; then
      ok "сервер $n уже зарегистрирован"
      continue
    fi
    code=$(jq -n --arg n "$n" --arg u "$url" '{name: $n, url: $u, transport: "STREAMABLEHTTP"}' |
      curl -s --noproxy '*' -o /tmp/stend-reg.json -w '%{http_code}' -H "Authorization: Bearer $tok" \
        -H 'Content-Type: application/json' --data-binary @- "http://$GW_IP:4444/gateways") || true
    [[ $code == 20? ]] || die "регистрация $n: http $code $(head -c 300 /tmp/stend-reg.json)"
    ok "сервер $n зарегистрирован ($url)"
  done
  local names
  names=$(curl -s --noproxy '*' -H "Authorization: Bearer $tok" "http://$GW_IP:4444/tools" | jq -r '[.[].name] | sort | join(" ")')
  ok "инструменты ContextForge: $names"
  conf_set CF_TOKEN "$tok"
  conf_set CF_EXPECTED_TOOLS "$(wc -w <<<"$names" | tr -d ' ')"
  conf_set CF_BENCH_TOOL web-echo
  conf_set CF_BENCH_ARG text
}

do_gw() {
  ip -4 -o addr show | grep -q "inet $GW_IP/" || die "это не шлюз: нет адреса $GW_IP"
  astra_repos
  step "Пакеты"
  apt_install docker.io squid build-essential libpcre2-dev zlib1g-dev unzip curl jq openssl
  docker_setup
  bun_setup
  cicap_build
  squid_setup
  presidio_setup
  cf_setup
  mcp_gw_setup
  step "Регистрация MCP-серверов шлюза"
  cf_register web mail
  install -m 755 "$STEND/scripts/stend-cn" /usr/local/sbin/stend-cn
  /usr/local/sbin/stend-cn C3 >/dev/null
  ok "переключатель конфигураций: stend-cn C0|C1|C2|C3 (сейчас C3)"
  step "Готово на шлюзе. Дальше: установка сервера ИИ, затем здесь stend-install.sh register"
}

# --------------------------------------------------------------------- ai ---

fetch_model() { # file url size: resumes a broken download, skips a complete one
  if [[ -f $1 && $(stat -c %s "$1") == "$3" ]]; then ok "${1##*/} уже скачан"; return; fi
  curl -fL -C - --retry 5 -o "$1" "$2"
  [[ $(stat -c %s "$1") == "$3" ]] || die "${1##*/}: размер не совпал, повторить stend-install.sh ai"
}

models() {
  step "Модели (около 5,3 ГБ)"
  mkdir -p /opt/models
  fetch_model /opt/models/model.gguf "$MODEL_URL" 4683074240
  fetch_model /opt/models/embed.gguf "$EMBED_URL" 634553760
  (cd /opt/models && sha256sum model.gguf embed.gguf | tee SHA256SUMS)
  ok "модели в /opt/models (суммы сверить со вторым стендом)"
}

token_from_gw() { # login
  mkdir -p /etc/stend
  if [[ -s /etc/stend/cf.token ]]; then ok "токен ContextForge уже есть"; return; fi
  [[ -n ${1:-} ]] || die "нужен логин на шлюзе: stend-install.sh ai <логин>"
  scp -o StrictHostKeyChecking=accept-new "$1@$GW_IP:/opt/stend/cf.token" /etc/stend/cf.token
  chmod 600 /etc/stend/cf.token
  ok "токен скопирован со шлюза"
}

do_index() {
  step "Индекс документов"
  wait_http "http://$GW_IP:5002/health" "Presidio на шлюзе" 60
  (cd "$STEND/stand" && /usr/local/bin/bun indexer.ts --docs "$STEND/corpus/docs")
}

do_ai() {
  ip -4 -o addr show | grep -q "inet $AI_IP/" || die "это не сервер ИИ: нет адреса $AI_IP"
  astra_repos
  step "Пакеты"
  apt_install docker.io unzip curl jq openssh-client
  docker_setup
  bun_setup
  step "Образы"
  pull "$LLAMA_SERVER" "$LLAMA_FULL" "$QDRANT_IMAGE"
  models
  token_from_gw "${1:-}"
  mkdir -p /var/lib/stend/qdrant /var/log/stend
  umask 077
  printf 'CF_TOKEN=%s\n' "$(</etc/stend/cf.token)" >/etc/stend/agent.env
  umask 022
  step "Сервисы"
  docker_unit llama -v /opt/models:/opt/models:ro "$LLAMA_SERVER" -m /opt/models/model.gguf --host 127.0.0.1 --port 8080 -t 10 -c 8192 --jinja
  docker_unit embed -v /opt/models:/opt/models:ro "$LLAMA_SERVER" -m /opt/models/embed.gguf --embedding --pooling cls --host 127.0.0.1 --port 8081 -t 4 -c 2048 -b 2048 -ub 2048
  docker_unit qdrant -e QDRANT__SERVICE__HOST=127.0.0.1 -v /var/lib/stend/qdrant:/qdrant/storage "$QDRANT_IMAGE"
  unit mcp-internal <<EOF
ExecStart=/usr/local/bin/bun $STEND/stand/mcp-internal.ts
EOF
  unit agent <<EOF
EnvironmentFile=/etc/stend/agent.env
ExecStart=/usr/local/bin/bun $STEND/stand/agent.ts
EOF
  start llama embed qdrant mcp-internal agent
  wait_http "http://127.0.0.1:8080/health" "llama-server" 600
  wait_http "http://127.0.0.1:8081/health" "сервер эмбеддингов" 300
  wait_http "http://127.0.0.1:6333/readyz" "Qdrant" 120
  wait_http "http://$AI_IP:8000/" "агент" 60
  listens "$AI_IP:9001" || die "внутренние MCP-инструменты не слушают $AI_IP:9001"
  ok "внутренние MCP-инструменты на $AI_IP:9001"
  do_index
  cat >/usr/local/bin/llama-bench <<EOF
#!/bin/sh
# llama-bench of the same llama.cpp build as llama-server, run in its container.
exec /usr/bin/docker run --rm --network none -v /opt/models:/opt/models:ro --entrypoint /app/llama-bench $LLAMA_FULL "\$@"
EOF
  chmod 755 /usr/local/bin/llama-bench
  conf_set CF_TOKEN "$(</etc/stend/cf.token)"
  conf_set CF_EXPECTED_TOOLS 6
  conf_set CF_BENCH_TOOL web-echo
  conf_set CF_BENCH_ARG text
  conf_set LLAMA_BENCH_BIN /usr/local/bin/llama-bench
  conf_set LLAMA_MODEL /opt/models/model.gguf
  step "Готово на сервере ИИ. Дальше на шлюзе: stend-install.sh register"
}

# ----------------------------------------------------------------- status ---

do_status() {
  local s
  for s in $(systemctl list-unit-files 'stend-*' --no-legend 2>/dev/null | awk '{print $1}') $([[ -d /etc/squid ]] && echo squid.service nftables.service); do
    [[ -n $(systemctl list-unit-files "$s" --no-legend 2>/dev/null) ]] || continue
    printf '  %-28s %s\n' "$s" "$(systemctl is-active "$s" 2>/dev/null || true)"
  done
  [[ -f /etc/stend/cn ]] && echo "  конфигурация: $(</etc/stend/cn)"
  echo "  ip_forward=$(cat /proc/sys/net/ipv4/ip_forward)"
  ip -br -4 addr | grep -v '^lo' | sed 's/^/  /'
}

case ${1:-} in
  gw) do_gw ;;
  ai) do_ai "${2:-}" ;;
  register) step "Регистрация MCP-серверов"; cf_register web mail internal ;;
  index) do_index ;;
  status) do_status ;;
  *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
