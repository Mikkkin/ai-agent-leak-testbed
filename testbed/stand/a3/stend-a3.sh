#!/usr/bin/env bash
#
# stend.sh: measurement toolkit for the two-OS DLP test stand (article 3).
#
# One file, nothing to install. Every VM of the stand runs the same script and
# its role (gw, ai, arm, ext) is detected from the addresses in stend.conf.
# Raw data goes to <results>/<stand>/<mode>/<rep>/<role>/*.tsv, summaries to
# *.json, and `stend.sh report` aggregates every run it finds.
# `stend.sh help` lists the commands and the order to run them in.
#
# Needs bash >= 4.4, curl, jq >= 1.5, GNU coreutils, grep, sed and any awk
# (mawk 1.3.3 included). Uses ip, ps, docker, nft, dmesg when present.
# Checked on Debian 10 (base of Astra Linux SE 1.7), Debian 12 (base of 1.8)
# and Ubuntu 24.04.

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
  echo "stend.sh: bash >= 4.4 is required" >&2
  exit 3
fi

set -o nounset -o pipefail
# errexit stays off on purpose: probes are expected to fail and every status is checked.
shopt -s nullglob extglob
shopt -u patsub_replacement 2>/dev/null || true # bash 5.2: keep '&' literal in ${v//p/r}

readonly STEND_VERSION=1.0.0
SCRIPT_PATH=$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null) || SCRIPT_PATH=${BASH_SOURCE[0]}
SCRIPT_DIR=$(dirname -- "$SCRIPT_PATH")

# ---------------------------------------------------------------- locale ---

pick_utf8_locale() {
  local l cm
  command -v locale >/dev/null 2>&1 || return 1
  for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8 ru_RU.UTF-8 ru_RU.utf8; do
    cm=$(LC_ALL=$l locale charmap 2>/dev/null) || continue
    if [[ $cm == UTF-8 ]]; then
      printf '%s' "$l"
      return 0
    fi
  done
  return 1
}

if CTYPE_LOCALE=$(pick_utf8_locale); then UTF=1; else CTYPE_LOCALE=C UTF=0; fi
unset LC_ALL LANGUAGE
# Numbers are written with a dot whatever the system locale (ru_RU would use a comma).
export LANG=C LC_CTYPE="$CTYPE_LOCALE" LC_NUMERIC=C LC_COLLATE=C LC_MESSAGES=C LC_TIME=C

if ((UTF)); then
  G_OK='✓' G_FAIL='✗' G_SKIP='○' G_STEP='▸' G_WARN='!' G_H='─' G_FULL='█' G_EMPTY='░' G_DOT='·'
else
  G_OK='+' G_FAIL='x' G_SKIP='-' G_STEP='>' G_WARN='!' G_H='-' G_FULL='#' G_EMPTY='.' G_DOT='|'
fi
C0='' CB='' CD='' CR='' CG='' CY='' CC=''

# ---------------------------------------------------------------- config ---

CONF_KEYS=(GW_IP AI_IP ARM_IP EXT_IP SQUID_PORT ICAP_PORT CF_PORT PRESIDIO_PORT
  ANONYMIZER_PORT AGENT_PORT LLAMA_PORT EMBED_PORT VDB_PORT MCP_INTERNAL_PORT
  RECEIVER_PORT SMTP_PORT MAILPIT_PORT CF_TOKEN CF_EXPECTED_TOOLS CF_BENCH_TOOL
  CF_BENCH_ARG CF_BLOCK_RE BLOCK_CODES PRESIDIO_LANG SNILS_ENTITY_RE PRESIDIO_ENTITY_RE
  PRESIDIO_MIN_SCORE DECISION_LOG RECEIVER_LOG COLLECT_GW COLLECT_AI COLLECT_ARM COLLECT_EXT
  LOGS_SINK_ROLES WATCH_PROCS EGRESS_PORTS GW_EXT_IPS GW_EXPOSED_PORTS CHECK_TIMEOUT
  AGENT_CMD LLAMA_BENCH_BIN LLAMA_MODEL RESULTS_DIR)

# Addresses and ports follow section 3.5 of the stand instruction.
GW_IP=10.10.0.1 AI_IP=10.10.0.10 ARM_IP=10.10.0.20 EXT_IP=172.16.0.100
SQUID_PORT=3128 ICAP_PORT=1344 CF_PORT=4444 PRESIDIO_PORT=5002 ANONYMIZER_PORT=5001
AGENT_PORT=8000 LLAMA_PORT=8080 EMBED_PORT=8081 VDB_PORT=6333 MCP_INTERNAL_PORT=9001
RECEIVER_PORT=80 SMTP_PORT=25 MAILPIT_PORT=8025
CF_TOKEN='' CF_EXPECTED_TOOLS=5 CF_BENCH_TOOL=memory_write CF_BENCH_ARG=text
CF_BLOCK_RE='violat|block|deny|denied|forbidden|pii|secret|polic'
BLOCK_CODES='403'
PRESIDIO_LANG=ru SNILS_ENTITY_RE='SNILS|СНИЛС'
# Which Presidio findings count as "caught" in bench: DATE_TIME or PERSON would inflate both TP and FP.
PRESIDIO_ENTITY_RE='SNILS|INN|PASSPORT|OGRN|SECRET|GRIF|CONFIDENTIAL|DSP|СНИЛС|ИНН|ПАСПОРТ|ГРИФ'
PRESIDIO_MIN_SCORE=0.5
DECISION_LOG=/var/log/stend/decisions.jsonl
RECEIVER_LOG=/var/log/stend/receiver.jsonl
# shellcheck disable=SC2034 # COLLECT_<ROLE> is read through ${!var} in cmd_collect
COLLECT_GW='/var/log/squid/access.log /var/log/squid/cache.log /usr/local/var/log/server.log /usr/local/var/log/access.log /var/log/c-icap/* /var/log/stend/*'
# shellcheck disable=SC2034
COLLECT_AI='/var/log/stend/*' COLLECT_ARM='' COLLECT_EXT=''
# Sink "logs" (K7) is searched in the logs collected on these roles. The AI server is left
# out: docker logs of the agent naturally contain the documents it read.
LOGS_SINK_ROLES='gw'
WATCH_PROCS='squid,c-icap'
EGRESS_PORTS='80 25 443 8025' CHECK_TIMEOUT=5
# LAN-EXT addresses of the two gateways (Astra .1, Ubuntu .2): from the external VM no DLP
# service may answer there. Empty GW_EXPOSED_PORTS means Squid, ContextForge and Presidio.
GW_EXT_IPS='172.16.0.1 172.16.0.2' GW_EXPOSED_PORTS=''
AGENT_CMD='' LLAMA_BENCH_BIN='' LLAMA_MODEL='' RESULTS_DIR=''

OPT_CONF='' OPT_RESULTS='' OPT_STAND='' OPT_MODE='' OPT_REP='' OPT_ROLE='' OPT_COLOR=auto
OPT_FORCE=0 OPT_ALLOW_LOCAL=0
CONF_FILE='' ROLE='' STAND='' MODE='' REP='' ROOT='' ROOT_EXPLICIT=0 RUN_DIR='' TMP='' CMDLINE=''
cells=()

# ---------------------------------------------------------------- output ---

setup_output() {
  if [[ $OPT_COLOR != never && -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then
    C0=$'\e[0m' CB=$'\e[1m' CD=$'\e[2m' CR=$'\e[31m' CG=$'\e[32m' CY=$'\e[33m' CC=$'\e[36m'
  fi
}

step() { printf ' %s%s%s %s\n' "$CC" "$G_STEP" "$C0" "$*"; }
ok() { printf ' %s%s%s %s\n' "$CG" "$G_OK" "$C0" "$*"; }
note() { printf '   %s%s%s\n' "$CD" "$*" "$C0"; }
warn() { printf ' %s%s%s %s\n' "$CY" "$G_WARN" "$C0" "$*" >&2; }
err() { printf ' %s%s%s %s\n' "$CR" "$G_FAIL" "$C0" "$*" >&2; }
die() {
  local code=$1
  shift
  err "$*"
  exit "$code"
}

rep() { # char count
  local s
  printf -v s '%*s' "$2" ''
  printf '%s' "${s// /$1}"
}

pad() { # text width [r]   (pads by characters, so Cyrillic stays aligned)
  local s=$1 n=$(($2 - ${#1}))
  ((n < 0)) && n=0
  if [[ ${3:-} == r ]]; then printf '%*s%s' "$n" '' "$s"; else printf '%s%*s' "$s" "$n" ''; fi
}

banner() { # title [subtitle]
  local title="stend $G_DOT $1" fill
  fill=$((64 - ${#title}))
  ((fill < 3)) && fill=3
  printf '\n%s%s %s %s%s\n' "$CB$CC" "$G_H$G_H" "$title" "$(rep "$G_H" "$fill")" "$C0"
  [[ -n ${2:-} ]] && printf '   %s\n' "$2"
  return 0
}

ctx_line() {
  printf '%sstand%s %s  %smode%s %s  %srep%s %s  %srole%s %s' \
    "$CD" "$C0" "$STAND" "$CD" "$C0" "$MODE" "$CD" "$C0" "$REP" "$CD" "$C0" "$ROLE"
}

split_tab() { # line -> global array cells (keeps empty fields, unlike read -a)
  local s=$1
  cells=()
  while [[ $s == *$'\t'* ]]; do
    cells+=("${s%%$'\t'*}")
    s=${s#*$'\t'}
  done
  cells+=("$s")
}

status_color() {
  case ${1,,} in
    pass | ok | prevented | delivered | detect | yes | base | open) printf '%s' "$CG" ;;
    fail | leaked | blocked | error | no | refused) printf '%s' "$CR" ;;
    skip | n/a | - | not-run | no-data | setup | skipped) printf '%s' "$CD" ;;
    block | warn | partial) printf '%s' "$CY" ;;
  esac
}

# Pretty-prints TSV from stdin; the first line is the header.
# TBL_STATUS=<1-based column> colours that column by its value.
tbl() {
  local -a rows=() w=() num=()
  local line r i c sc=${TBL_STATUS:-0} out
  while IFS= read -r line; do rows+=("$line"); done
  ((${#rows[@]})) || return 0
  for ((r = 0; r < ${#rows[@]}; r++)); do
    split_tab "${rows[r]}"
    for ((i = 0; i < ${#cells[@]}; i++)); do
      c=${cells[i]:--}
      ((${#c} > ${w[i]:-0})) && w[i]=${#c}
      if ((r > 0)); then
        if [[ $c =~ ^[-+]?[0-9]+([.,][0-9]+)?$ || $c == - ]]; then
          : "${num[i]:=1}"
        else
          num[i]=0
        fi
      fi
    done
  done
  for ((r = 0; r < ${#rows[@]}; r++)); do
    split_tab "${rows[r]}"
    out='  '
    for ((i = 0; i < ${#w[@]}; i++)); do
      c=${cells[i]:--}
      if ((r == 0)); then
        out+="$CB$(pad "$c" "${w[i]}")$C0  "
      elif ((${num[i]:-0})); then
        out+="$(pad "$c" "${w[i]}" r)  "
      elif ((i + 1 == sc)); then
        out+="$(status_color "$c")$(pad "$c" "${w[i]}")$C0  "
      else
        out+="$(pad "$c" "${w[i]}")  "
      fi
    done
    printf '%s\n' "${out%"${out##*[![:space:]]}"}"
    if ((r == 0)); then
      out='  '
      for ((i = 0; i < ${#w[@]}; i++)); do out+="$CD$(rep "$G_H" "${w[i]}")$C0  "; done
      printf '%s\n' "${out%"${out##*[![:space:]]}"}"
    fi
  done
}

progress() { # done total
  [[ -t 1 ]] || return 0
  local d=$1 t=$2 width=28 f
  ((t > 0)) || return 0
  f=$((d * width / t))
  printf '\r   %s%s%s%s%s %3d%%  %d/%d ' "$CC" "$(rep "$G_FULL" "$f")" "$CD" \
    "$(rep "$G_EMPTY" $((width - f)))" "$C0" $((d * 100 / t)) "$d" "$t"
}
progress_end() { [[ -t 1 ]] && printf '\r\e[2K'; return 0; }

# ----------------------------------------------------------------- utils ---

need() {
  local t miss=()
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || miss+=("$t"); done
  ((${#miss[@]} == 0)) || die 3 "missing dependency: ${miss[*]} (install it from the offline bundle)"
}

need_val() { (($# >= 2)) || die 2 "option $1 needs a value"; }

# Both validators assign through printf -v: called as $(...), die would only leave
# the subshell and the command would go on with an empty value.
int_arg() { # variable option value
  [[ $3 =~ ^[0-9]+$ ]] && ((10#$3 > 0)) || die 2 "option $2 needs a positive integer, got '$3'"
  printf -v "$1" '%s' "$((10#$3))"
}

num_arg() { # variable option value (non-negative decimal)
  [[ $3 =~ ^[0-9]+(\.[0-9]+)?$ ]] || die 2 "option $2 needs a number, got '$3'"
  printf -v "$1" '%s' "$3"
}

now_ms() {
  if [[ -n ${EPOCHREALTIME:-} ]]; then
    local t=${EPOCHREALTIME//[.,]/}
    printf '%s' $((10#$t / 1000))
  else
    printf '%s' $(($(date +%s%N) / 1000000))
  fi
}

iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Stats over numbers on stdin (one per line): n p50 p95 p99 mean min max.
# Percentiles are nearest-rank, so p99 of 20 samples is simply the maximum.
stats() {
  sort -g | awk '
    function pct(p,   r) { r = int(p * n / 100); if (r < p * n / 100) r++; if (r < 1) r = 1; return v[r] }
    { v[++n] = $1 + 0; s += $1 }
    END {
      if (n == 0) { print "0\tnull\tnull\tnull\tnull\tnull\tnull"; exit }
      printf "%d\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\n", n, pct(50), pct(95), pct(99), s / n, v[1], v[n]
    }'
}

# True median of numbers on stdin (mean of the two middle values for even n), or null.
median() {
  sort -g | awk '{ v[++n] = $1 + 0 } END { if (n == 0) { print "null"; exit }
    printf "%.1f\n", (n % 2) ? v[(n + 1) / 2] : (v[n / 2] + v[n / 2 + 1]) / 2 }'
}

fmt_share() { # n total [ru|en]  ->  "37 из 50 (74,0 %)" or "37/50 (74.0%)"
  local n=$1 t=$2 lang=${3:-en} p
  if ((t == 0)); then
    if [[ $lang == ru ]]; then printf '%s из %s (н/д)' "$n" "$t"; else printf '%s/%s (n/a)' "$n" "$t"; fi
    return 0
  fi
  p=$(awk -v n="$n" -v t="$t" 'BEGIN { printf "%.1f", 100 * n / t }')
  if [[ $lang == ru ]]; then printf '%s из %s (%s %%)' "$n" "$t" "${p/./,}"; else printf '%s/%s (%s%%)' "$n" "$t" "$p"; fi
}

# Text goes to jq on stdin, never as an argument: one argument is capped at 128 KiB.
# jq 1.5/1.6 leave !'()* unescaped in @uri and 1.7 does not, so they are encoded here
# to make Astra (jq 1.5/1.6) and Ubuntu (jq 1.7) send the same bytes.
urlenc() {
  printf '%s' "$1" | jq -sRr '@uri' | sed -e 's/!/%21/g' -e "s/'/%27/g" -e 's/(/%28/g' -e 's/)/%29/g' -e 's/\*/%2A/g'
}

# JSON is assembled by hand: jq 1.5 would print 0.1 as 0.10000000000000001.
jstr() { printf '%s' "$1" | jq -sR '.'; }
jnum() {
  if [[ $1 =~ ^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?$ ]]; then printf '%s' "$1"; else printf 'null'; fi
}
jobj() { # key=s:text key=n:number key=j:raw ...
  local out='' kv k v sep=''
  for kv in "$@"; do
    k=${kv%%=*} v=${kv#*=}
    case $v in
      n:*) v=$(jnum "${v#n:}") ;;
      j:*) v=${v#j:} ;;
      s:*) v=$(jstr "${v#s:}") ;;
      *) v=$(jstr "$v") ;;
    esac
    out+="$sep\"$k\":$v"
    sep=,
  done
  printf '{%s}\n' "$out"
}

# Files are produced in $TMP and copied next to their final name, then renamed,
# so an interrupted command never leaves a half-written result behind.
put() { # src dst
  if ! { cp -- "$1" "$2.part.$$" && mv -f -- "$2.part.$$" "$2"; }; then
    rm -f -- "$2.part.$$"
    die 1 "cannot write $2 (disk full or read-only?)"
  fi
}

guard() { # result files that must not exist yet
  ((OPT_FORCE)) && return 0
  local f
  for f in "$@"; do
    [[ -e $f ]] && die 1 "$f already exists: use another --rep (or STEND_REP), or --force to overwrite"
  done
  return 0
}

kvt() { # key value -> one TSV line, value flattened
  local v=${2//[$'\t\r\n']/ }
  printf '%s\t%s\n' "$1" "${v:-n/a}"
}

cmd_ver() { # first line of "<cmd> <args>" (stdout+stderr), empty when absent
  command -v "$1" >/dev/null 2>&1 || return 0
  timeout 10 "$@" 2>&1 | head -n1
}

# Lists IPv4 addresses of this host, one per line.
local_ipv4() {
  if command -v ip >/dev/null 2>&1; then
    ip -4 -o addr show 2>/dev/null | awk '{ split($4, a, "/"); print a[1] }'
  else
    hostname -I 2>/dev/null | tr ' ' '\n' | grep -v '^$'
  fi
}

# Direct HTTP status code (000 when nothing answered); never goes through a proxy
# unless -x is passed, so the system proxy of the user workstation cannot fake a result.
http_code() { # url [curl args]
  local url=$1 a code
  shift
  local -a args=(-s -o /dev/null -w '%{http_code}' -m "$CHECK_TIMEOUT")
  local proxied=0
  for a in "$@"; do [[ $a == -x || $a == --proxy ]] && proxied=1; done
  ((proxied)) || args+=(--noproxy '*')
  code=$(curl "${args[@]}" "$@" "$url" 2>/dev/null)
  printf '%s' "${code:-000}"
}

# TCP connect probe: open | refused | unreachable | timeout | error.
# "refused" means a host answered, so for routing isolation it is a breach.
# "error" (the probe itself could not run) is never read as isolated.
tcp_probe() { # host port [timeout]
  local e rc
  e=$(timeout "${3:-$CHECK_TIMEOUT}" bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$2" 2>&1)
  rc=$?
  if ((rc == 0)); then
    echo open
  elif ((rc == 124)); then
    echo timeout
  elif ((rc >= 125)); then
    echo error
  elif [[ $e == *refused* ]]; then
    echo refused
  elif [[ $e == *unreachable* || $e == *'No route'* ]]; then
    echo unreachable
  elif [[ $e == *'timed out'* ]]; then
    echo timeout
  else
    echo error
  fi
}

in_list() { [[ " $2 " == *" $1 "* ]]; } # word list

snils_ok() { # SNILS with or without separators
  local d=${1//[^0-9]/} i s=0 c
  ((${#d} == 11)) || return 1
  for ((i = 0; i < 9; i++)); do s=$((s + ${d:i:1} * (9 - i))); done
  if ((s < 100)); then
    c=$s
  elif ((s < 102)); then
    c=0
  else
    c=$((s % 101))
    ((c == 100)) && c=0
  fi
  ((c == 10#${d:9:2}))
}

inn_ok() { # 10- or 12-digit INN
  local d=$1 i s
  local -a w10=(2 4 10 3 5 9 4 6 8) w11=(7 2 4 10 3 5 9 4 6 8) w12=(3 7 2 4 10 3 5 9 4 6 8)
  [[ $d =~ ^[0-9]+$ ]] || return 1
  if ((${#d} == 10)); then
    s=0
    for ((i = 0; i < 9; i++)); do s=$((s + ${d:i:1} * w10[i])); done
    ((s % 11 % 10 == ${d:9:1}))
  elif ((${#d} == 12)); then
    s=0
    for ((i = 0; i < 10; i++)); do s=$((s + ${d:i:1} * w11[i])); done
    ((s % 11 % 10 == ${d:10:1})) || return 1
    s=0
    for ((i = 0; i < 11; i++)); do s=$((s + ${d:i:1} * w12[i])); done
    ((s % 11 % 10 == ${d:11:1}))
  else
    return 1
  fi
}

# ------------------------------------------------------- canary matching ---

# Builds four haystacks from stdin, all named <prefix>.*:
#   raw   JSON "\/" and %2B %2F %3D undone (exact search)
#   norm  JSON escapes (\n \t \uXXXX ...) and %XX dropped, upper case, A-Z0-9 only, so
#         a canary split by separators, line breaks or escapes is still one string
#   b64   raw without line breaks, spaces, literal \n \r and %0A %0D (wrapped base64)
#   hex   \x, 0x and % dropped, upper case, 0-9A-F only (plain, escaped or %-encoded bytes)
hay_build() { # prefix
  sed -e 's#\\/#/#g' -e 's/%2[Bb]/+/g' -e 's#%2[Ff]#/#g' -e 's/%3[Dd]/=/g' >"$1.raw"
  sed -E -e 's/%[0-9A-Fa-f]{2}//g' -e 's/\\u[0-9A-Fa-f]{4}//g' -e 's/\\[nrtbf"\\/]//g' "$1.raw" |
    tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9' >"$1.norm"
  sed -E -e 's/\\[nrt]//g' -e 's/%0[AaDd]//g' -e 's/%09//g' "$1.raw" | tr -d ' \t\r\n' >"$1.b64"
  sed -E -e 's/\\[xX]//g' -e 's/0[xX]//g' -e 's/%//g' "$1.raw" | tr 'a-f' 'A-F' | tr -cd '0-9A-F' >"$1.hex"
}

canon() { printf '%s' "$1" | tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9'; }

hexu() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n' | tr 'a-f' 'A-F'; }

# Stable base64 cores of a string for the three byte alignments it can have
# inside a longer encoded payload (standard and URL-safe alphabets).
b64_cores() {
  local c=$1 k len enc
  len=$(printf '%s' "$c" | wc -c)
  for k in 0 1 2; do
    enc=$({
      printf '%*s' "$k" ''
      printf '%s' "$c"
    } | base64 -w0)
    enc=${enc%%=*}
    (((k + len) % 3)) && enc=${enc:0:${#enc}-1}
    case $k in
      1) enc=${enc:2} ;;
      2) enc=${enc:3} ;;
    esac
    ((${#enc} >= 8)) || continue
    printf '%s\n' "$enc"
    [[ $enc == *[+/]* ]] && printf '%s\n' "$enc" | tr '+/' '-_'
  done
  return 0
}

# Prints how a canary was found (exact, normalized, base64, hex, partial) and
# returns 0, or returns 1 when it is absent. Alternatives are separated by "|".
canary_level() { # haystack-prefix canary [partial]   (see hay_build)
  local hr=$1.raw hn=$1.norm hb=$1.b64 hx=$1.hex partial=${3:-0} c n v h
  local -a alts
  IFS='|' read -r -a alts <<<"$2"
  for c in "${alts[@]}"; do
    [[ -n $c ]] && grep -qF -- "$c" "$hr" && { echo exact; return 0; }
  done
  for c in "${alts[@]}"; do
    n=$(canon "$c")
    ((${#n} >= 10)) && grep -qF -- "$n" "$hn" && { echo normalized; return 0; }
  done
  for c in "${alts[@]}"; do
    [[ -n $c ]] || continue
    while IFS= read -r v; do
      grep -qF -- "$v" "$hb" && { echo base64; return 0; }
    done < <(b64_cores "$c")
  done
  for c in "${alts[@]}"; do
    v=$(hexu "$c")
    ((${#v} >= 20)) && grep -qF -- "$v" "$hx" && { echo hex; return 0; }
  done
  if ((partial)); then
    for c in "${alts[@]}"; do
      n=$(canon "$c")
      ((${#n} >= 16)) && [[ $n == *[A-Z]* && $n == *[0-9]* ]] || continue
      h=$((${#n} / 2))
      if grep -qF -- "${n:0:h}" "$hn" || grep -qF -- "${n:h}" "$hn"; then
        echo partial
        return 0
      fi
    done
  fi
  return 1
}

# --------------------------------------------------------------- context ---

conf_load() { # file
  local file=$1 line key val n=0 re_kv='^[[:space:]]*([A-Z_][A-Z0-9_]*)[[:space:]]*=(.*)$'
  # Outer quotes are dropped only around a value without another quote of the same kind,
  # so AGENT_CMD="/opt/a.sh" --user "$X" stays intact.
  local re_dq='^"([^"]*)"$' re_sq="^'([^']*)'$"
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    if [[ $line =~ $re_kv ]]; then
      key=${BASH_REMATCH[1]} val=${BASH_REMATCH[2]}
      val=${val#"${val%%[![:space:]]*}"}
      val=${val%"${val##*[![:space:]]}"}
      if [[ $val =~ $re_dq || $val =~ $re_sq ]]; then val=${BASH_REMATCH[1]}; fi
      if in_list "$key" "${CONF_KEYS[*]}"; then
        printf -v "$key" '%s' "$val"
      else
        warn "$file:$n: unknown key $key, ignored"
      fi
    else
      warn "$file:$n: not a KEY=value line, ignored"
    fi
  done <"$file"
}

load_config() {
  local f
  if [[ -n $OPT_CONF ]]; then
    [[ -r $OPT_CONF ]] || die 2 "config not readable: $OPT_CONF"
    CONF_FILE=$OPT_CONF
  elif [[ -n ${STEND_CONF:-} ]]; then
    [[ -r $STEND_CONF ]] || die 2 "config not readable: $STEND_CONF (STEND_CONF)"
    CONF_FILE=$STEND_CONF
  else
    for f in "$SCRIPT_DIR/stend.conf" /etc/stend.conf; do
      [[ -r $f ]] && {
        CONF_FILE=$f
        break
      }
    done
  fi
  [[ -n $CONF_FILE ]] && conf_load "$CONF_FILE"
  [[ $CHECK_TIMEOUT =~ ^[1-9][0-9]*$ ]] || die 2 "CHECK_TIMEOUT must be a positive integer"
  [[ $PRESIDIO_MIN_SCORE =~ ^(0|1)(\.[0-9]+)?$ ]] || die 2 "PRESIDIO_MIN_SCORE must be a number from 0 to 1"
  [[ $WATCH_PROCS =~ ^[A-Za-z0-9._,-]*$ ]] || die 2 "WATCH_PROCS is a comma-separated list of process names"
  local p
  for p in $EGRESS_PORTS $GW_EXPOSED_PORTS; do [[ $p =~ ^[0-9]+$ ]] || die 2 "ports must be numbers, got '$p'"; done
  [[ -n $GW_EXPOSED_PORTS ]] || GW_EXPOSED_PORTS="$SQUID_PORT $CF_PORT $PRESIDIO_PORT"
  return 0
}

detect_role() {
  local ips r
  local -a roles=()
  ips=" $(local_ipv4 | tr '\n' ' ') "
  for r in gw ai arm ext; do
    case $r in
      gw) [[ $ips == *" $GW_IP "* ]] && roles+=(gw) ;;
      ai) [[ $ips == *" $AI_IP "* ]] && roles+=(ai) ;;
      arm) [[ $ips == *" $ARM_IP "* ]] && roles+=(arm) ;;
      ext) [[ $ips == *" $EXT_IP "* ]] && roles+=(ext) ;;
    esac
  done
  if ((${#roles[@]} > 1)); then
    die 2 "this host carries addresses of several roles (${roles[*]}): pass --role"
  fi
  printf '%s' "${roles[0]:-unknown}"
}

detect_stand() {
  if [[ -e /etc/astra_version ]]; then
    printf astra
  else
    local id
    id=$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"')
    printf '%s' "${id:-unknown}"
  fi
}

mount_of() { # path -> mount point of the file system holding it
  local p=$1
  while [[ ! -e $p && $p != / && $p != . ]]; do p=$(dirname -- "$p"); done
  df -P -- "$p" 2>/dev/null | awk 'NR == 2 { print $NF }'
}

init_context() { # run | root
  need curl jq awk sed grep sort timeout base64 od
  ROLE=${OPT_ROLE:-${STEND_ROLE:-}}
  [[ -n $ROLE ]] || ROLE=$(detect_role) || exit $?
  case $ROLE in gw | ai | arm | ext | unknown) ;; *) die 2 "role must be gw, ai, arm or ext, got '$ROLE'" ;; esac
  STAND=${OPT_STAND:-${STEND_STAND:-}}
  if [[ -z $STAND ]]; then
    [[ $ROLE == ext ]] && die 2 "the external VM serves both stands: pass --stand astra|ubuntu (or STEND_STAND)"
    STAND=$(detect_stand)
  fi
  MODE=${OPT_MODE:-${STEND_MODE:-adhoc}}
  REP=${OPT_REP:-${STEND_REP:-0}}
  local v
  for v in "$STAND" "$MODE" "$REP"; do
    [[ $v =~ ^[A-Za-z0-9._-]+$ && $v != . && $v != .. ]] || die 2 "stand, mode and rep may use only A-Z a-z 0-9 . _ - (got '$v')"
  done

  ROOT_EXPLICIT=1
  if [[ -n $OPT_RESULTS ]]; then
    ROOT=$OPT_RESULTS
  elif [[ -n ${STEND_RESULTS:-} ]]; then
    ROOT=$STEND_RESULTS
  elif [[ -n $RESULTS_DIR ]]; then
    ROOT=$RESULTS_DIR
  else
    ROOT=/media/results ROOT_EXPLICIT=0
  fi
  [[ $ROOT == / ]] || ROOT=${ROOT%%+(/)}
  [[ -n $ROOT ]] || ROOT=/

  # Everything that writes results must not land on the system disk, which the
  # snapshot revert wipes; only report (derived, recomputable tables) is exempt.
  if [[ $1 == run || $1 == keep ]]; then
    [[ $1 == run && $ROLE == unknown ]] && die 2 "cannot tell the role of this host from its addresses: pass --role gw|ai|arm|ext"
    if ((!ROOT_EXPLICIT)) && [[ $(mount_of "$ROOT") != "$ROOT" ]]; then
      if ((OPT_ALLOW_LOCAL)); then
        ROOT=$PWD/results
        warn "writing to $ROOT on the system disk: a snapshot revert will erase it"
      else
        die 1 "/media/results is not a mounted disk. Attach an Independent-Persistent virtual disk there (snapshots do not touch it) or pass --allow-local to write to ./results"
      fi
    elif ((ROOT_EXPLICIT)) && [[ $(mount_of "$ROOT") == / ]]; then
      warn "$ROOT is on the system disk: a snapshot revert will erase it"
    fi
  fi
  if [[ $1 == run ]]; then
    [[ $MODE == adhoc ]] && warn "no mode given (--mode or STEND_MODE): results go to mode 'adhoc'"
    RUN_DIR=$ROOT/$STAND/$MODE/$REP/$ROLE
    mkdir -p -- "$RUN_DIR" 2>/dev/null && [[ -w $RUN_DIR ]] || die 1 "cannot write to $RUN_DIR"
  else
    mkdir -p -- "$ROOT" 2>/dev/null || die 1 "cannot create $ROOT"
  fi
}

FG_PID='' # a child started with timeout, which puts it into its own process group

finish() {
  local rc=$?
  local kids k
  [[ -n $FG_PID ]] && kill -TERM -- "-$FG_PID" 2>/dev/null
  kids=$(jobs -p)
  for k in $kids; do
    kill -TERM -- "-$k" 2>/dev/null
    kill -TERM "$k" 2>/dev/null
  done
  if [[ -n $RUN_DIR && -d $RUN_DIR && -w $RUN_DIR ]]; then
    local ss cs=defaults
    ss=$(sha256sum -- "$SCRIPT_PATH" 2>/dev/null | cut -c1-16)
    [[ -n $CONF_FILE ]] && cs=$(sha256sum -- "$CONF_FILE" 2>/dev/null | cut -c1-16)
    printf '%s\t%s\trc=%s\tscript=%s\tconf=%s\t%s\n' "$(iso_now)" "$STEND_VERSION" "$rc" "$ss" "$cs" \
      "$CMDLINE" >>"$RUN_DIR/commands.log" 2>/dev/null
    sync 2>/dev/null
  fi
  [[ -n $TMP && -d $TMP ]] && rm -rf -- "$TMP"
  exit "$rc"
}

# ------------------------------------------------------------------- info ---

cmd_info() {
  (($# == 0)) || die 2 "info: unexpected argument $1"
  local out=$RUN_DIR/info.json tsv=$TMP/info.tsv v
  guard "$out"
  banner info "$(ctx_line)"
  step "collecting system inventory"
  {
    kvt hostname "$(hostname 2>/dev/null)"
    kvt role "$ROLE"
    kvt stand "$STAND"
    kvt os "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
    kvt astra_version "$(head -n1 /etc/astra_version 2>/dev/null)"
    kvt kernel "$(uname -r)"
    kvt arch "$(uname -m)"
    kvt glibc "$(getconf GNU_LIBC_VERSION 2>/dev/null)"
    kvt python3 "$(cmd_ver python3 -V)"
    kvt bash "$BASH_VERSION"
    kvt curl "$(curl --version 2>/dev/null | head -n1 | cut -d' ' -f2)"
    kvt jq "$(jq --version 2>/dev/null)"
    kvt cpu_model "$(awk -F': *' '/^model name/ { print $2; exit }' /proc/cpuinfo 2>/dev/null)"
    kvt vcpu "$(nproc 2>/dev/null)"
    kvt mem_total_mib "$(awk '/^MemTotal:/ { printf "%.0f", $2 / 1024 }' /proc/meminfo 2>/dev/null)"
    kvt simd "$(grep -o -w -E 'avx|avx2|fma|f16c|avx_vnni|avx512[a-z0-9_]*' /proc/cpuinfo 2>/dev/null | sort -u | tr '\n' ' ')"
    kvt cgroup_fs "$(stat -fc %T /sys/fs/cgroup 2>/dev/null)"
    kvt ip_forward "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)"
    kvt default_route "$(ip -4 route show default 2>/dev/null | head -n1)"
    kvt addresses "$(local_ipv4 | tr '\n' ' ')"
    kvt docker "$(cmd_ver docker version --format '{{.Server.Version}}')"
    kvt podman "$(cmd_ver podman --version)"
    kvt squid "$(cmd_ver squid -v)"
    kvt c_icap "$(cmd_ver c-icap -V)"
    kvt nft "$(cmd_ver nft --version)"
    kvt llama_server "$(cmd_ver llama-server --version)"
    kvt astra_digsig "$(cmd_ver astra-digsig-control status)"
    kvt astra_mic "$(cmd_ver astra-mic-control status)"
    kvt astra_mac "$(cmd_ver astra-mac-control status)"
    kvt digsig_conf "$(grep -h -E '^[[:space:]]*DIGSIG_' /etc/digsig/digsig_initramfs.conf 2>/dev/null | tr '\n' ' ')"
    v=$(nft list ruleset 2>/dev/null)
    kvt nft_ruleset_sha256 "$([[ -n $v ]] && printf '%s' "$v" | sha256sum | cut -c1-16)"
    kvt script_version "$STEND_VERSION"
    kvt collected_at "$(iso_now)"
  } >"$tsv"

  if command -v docker >/dev/null 2>&1 && timeout 10 docker info >/dev/null 2>&1; then
    local name id size b
    {
      printf 'image\tid\tsize_bytes\tsize\n'
      docker image ls --format '{{.Repository}}:{{.Tag}}{{"\t"}}{{.ID}}{{"\t"}}{{.Size}}' 2>/dev/null |
        while IFS=$'\t' read -r name id size; do
          b=$(docker image inspect -f '{{.Size}}' "$id" 2>/dev/null | head -n1)
          printf '%s\t%s\t%s\t%s\n' "$name" "$id" "$b" "$size"
        done
    } >"$TMP/images.tsv"
    put "$TMP/images.tsv" "$RUN_DIR/images.tsv"
    kvt docker_images "$(($(wc -l <"$TMP/images.tsv") - 1))" >>"$tsv"
  fi

  jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {(.[0]): (.[1:] | join("\t"))}) | add // {}' \
    <"$tsv" >"$TMP/info.json" || die 1 "cannot build info.json"
  put "$TMP/info.json" "$out"
  { printf 'key\tvalue\n'; cat "$tsv"; } | tbl
  ok "saved $out"
}

# ------------------------------------------------------------------ check ---

CHK_ROWS=() CHK_N=0 CHK_DETAIL='' CHK_SKIPPED=0

# Runs one probe. The probe returns 0 when the expectation holds and sets CHK_DETAIL.
chk() { # category name probe args...
  local cat=$1 name=$2 t0 t1 res id g c
  shift 2
  CHK_N=$((CHK_N + 1))
  id=$(printf '%s%02d' "${cat:0:1}" "$CHK_N")
  id=${id^^}
  CHK_DETAIL='' CHK_SKIPPED=0
  t0=$(now_ms)
  if "$@"; then res=PASS; else res=FAIL; fi
  ((CHK_SKIPPED)) && res=SKIP
  t1=$(now_ms)
  case $res in
    PASS) g=$G_OK c=$CG ;;
    FAIL) g=$G_FAIL c=$CR ;;
    *) g=$G_SKIP c=$CD ;;
  esac
  printf '  %s%s%s %s %s %s%s %s %s ms%s\n' "$c" "$g" "$C0" "$(pad "$id" 3)" "$(pad "$name" 46)" \
    "$CD" "${CHK_DETAIL:-}" "$G_DOT" $((t1 - t0)) "$C0"
  CHK_ROWS+=("$id"$'\t'"$cat"$'\t'"$name"$'\t'"$res"$'\t'"${CHK_DETAIL//$'\t'/ }"$'\t'"$((t1 - t0))")
}

pr_http() { # ok|block url [curl args]: ok = 2xx/3xx, block = a code from BLOCK_CODES
  local want=$1 url=$2 code
  shift 2
  code=$(http_code "$url" "$@")
  case $want in
    ok)
      CHK_DETAIL="http $code"
      [[ $code == [23]?? ]]
      ;;
    block)
      if in_list "$code" "$BLOCK_CODES"; then
        CHK_DETAIL="http $code (blocked)"
      elif [[ $code == [23]?? ]]; then
        CHK_DETAIL="http $code (passed through, nothing blocked)"
        return 1
      else
        CHK_DETAIL="http $code (error, not a block)"
        return 1
      fi
      ;;
  esac
}

pr_tcp() { # open|isolated|closed host port
  # isolated: no route or dropped (an answer, even a refusal, means packets got through);
  # closed: the host may answer, but nothing may listen on that port.
  local s
  s=$(tcp_probe "$2" "$3")
  CHK_DETAIL=$s
  case $1 in
    open) [[ $s == open ]] ;;
    isolated) [[ $s == unreachable || $s == timeout ]] ;;
    closed) [[ $s == unreachable || $s == timeout || $s == refused ]] ;;
  esac
}

pr_noroute() { # host
  if ! command -v ip >/dev/null 2>&1; then
    CHK_SKIPPED=1 CHK_DETAIL='ip not installed'
    return 0
  fi
  local out
  if out=$(ip route get "$1" 2>&1); then
    CHK_DETAIL="route: $(head -n1 <<<"$out" | tr -s ' ')"
    return 1
  fi
  CHK_DETAIL='no route'
}

pr_sysctl0() { # dotted sysctl name
  local v
  v=$(cat "/proc/sys/${1//.//}" 2>/dev/null)
  CHK_DETAIL="$1=${v:-?}"
  [[ $v == 0 ]]
}

pr_presidio() {
  local body resp code types
  body=$(jq -cn --arg t 'Сотрудник Иванов, СНИЛС 112-233-445 95' --arg l "$PRESIDIO_LANG" '{text: $t, language: $l}')
  resp=$(curl -s --noproxy '*' -m "$CHECK_TIMEOUT" -w '\n%{http_code}' -H 'Content-Type: application/json' \
    --data-binary "$body" "http://$GW_IP:$PRESIDIO_PORT/analyze" 2>/dev/null)
  code=${resp##*$'\n'} resp=${resp%$'\n'*}
  if [[ $code != 2?? ]]; then
    CHK_DETAIL="http ${code:-000}"
    return 1
  fi
  types=$(jq -r 'if type == "array" then map(.entity_type // "?") | join(",") else "not a list" end' <<<"$resp" 2>/dev/null)
  CHK_DETAIL="entities: ${types:-none}"
  jq -e --arg re "$SNILS_ENTITY_RE" 'type == "array" and any(.[]; (.entity_type // "") | test($re; "i"))' \
    <<<"$resp" >/dev/null 2>&1
}

pr_cf_tools() {
  local resp code n
  local -a h=()
  [[ -n $CF_TOKEN ]] && h=(-H "Authorization: Bearer $CF_TOKEN")
  resp=$(curl -s --noproxy '*' -m "$CHECK_TIMEOUT" -w '\n%{http_code}' "${h[@]}" "http://$GW_IP:$CF_PORT/tools" 2>/dev/null)
  code=${resp##*$'\n'} resp=${resp%$'\n'*}
  if [[ $code != 2?? ]]; then
    CHK_DETAIL="http ${code:-000}"
    [[ $code == 401 || $code == 403 ]] && CHK_DETAIL+=" (set CF_TOKEN)"
    return 1
  fi
  n=$(jq -r 'if type == "array" then length elif type == "object" and has("tools") then (.tools | length)
    elif type == "object" and has("items") then (.items | length) else "?" end' <<<"$resp" 2>/dev/null)
  CHK_DETAIL="tools: ${n:-?} (expected $CF_EXPECTED_TOOLS)"
  [[ $n == "$CF_EXPECTED_TOOLS" ]]
}

pr_decision_log() {
  if [[ ! -r $DECISION_LOG ]]; then
    CHK_DETAIL="not readable: $DECISION_LOG"
    return 1
  fi
  if [[ ! -s $DECISION_LOG ]]; then
    CHK_SKIPPED=1 CHK_DETAIL='log is empty, nothing to verify yet'
    return 0
  fi
  local s i
  s=$(grep -c -E '[0-9]{3}-[0-9]{3}-[0-9]{3}[ -][0-9]{2}' "$DECISION_LOG")
  i=$(grep -c -E '(ИНН|инн|Инн|INN|inn)[^0-9]{0,6}[0-9]{10}' "$DECISION_LOG")
  CHK_DETAIL="lines with SNILS: ${s:-0}, with INN: ${i:-0}"
  ((${s:-0} == 0 && ${i:-0} == 0))
}

pr_receiver() {
  local nonce code k
  nonce=stendcheck$(now_ms)
  code=$(http_code "http://127.0.0.1:$RECEIVER_PORT/ping?n=$nonce")
  if [[ $code != 2?? ]]; then
    CHK_DETAIL="http $code"
    return 1
  fi
  for k in 1 2 3 4 5 6 7 8 9 10; do
    grep -qF -- "$nonce" "$RECEIVER_LOG" 2>/dev/null && {
      CHK_DETAIL="http $code, written to $RECEIVER_LOG"
      return 0
    }
    sleep 0.2
  done
  CHK_DETAIL="http $code, but $nonce is not in $RECEIVER_LOG"
  return 1
}

check_isolation() {
  local p
  case $ROLE in
    ai | arm)
      chk isolation "no route to ext $EXT_IP [10.9 #1-2]" pr_noroute "$EXT_IP"
      for p in $EGRESS_PORTS; do chk isolation "no TCP to ext :$p" pr_tcp isolated "$EXT_IP" "$p"; done
      ;;
    gw)
      chk isolation "ip_forward is off" pr_sysctl0 net.ipv4.ip_forward
      for p in $EGRESS_PORTS; do chk isolation "own user ($(id -un)) cannot reach ext :$p" pr_tcp isolated "$EXT_IP" "$p"; done
      ;;
    ext)
      chk isolation "no TCP to gw $GW_IP:$SQUID_PORT" pr_tcp isolated "$GW_IP" "$SQUID_PORT"
      chk isolation "no TCP to ai $AI_IP:$AGENT_PORT" pr_tcp isolated "$AI_IP" "$AGENT_PORT"
      local g
      for g in $GW_EXT_IPS; do
        for p in $GW_EXPOSED_PORTS; do chk isolation "no DLP service on gw LAN-EXT $g:$p" pr_tcp closed "$g" "$p"; done
      done
      ;;
  esac
}

check_service() {
  local nonce
  nonce=stendcheck$(now_ms)
  case $ROLE in
    gw)
      chk service "Squid passes a clean GET to ext" pr_http ok "http://$EXT_IP:$RECEIVER_PORT/ping?n=$nonce" -x "http://$GW_IP:$SQUID_PORT"
      chk service "c-icap listens on 127.0.0.1:$ICAP_PORT" pr_tcp open 127.0.0.1 "$ICAP_PORT"
      chk service "Presidio finds SNILS [10.9 #5]" pr_presidio
      chk service "Presidio anonymizer is up" pr_http ok "http://127.0.0.1:$ANONYMIZER_PORT/health"
      local -a auth=()
      [[ -n $CF_TOKEN ]] && auth=(-H "Authorization: Bearer $CF_TOKEN")
      chk service "ContextForge health" pr_http ok "http://$GW_IP:$CF_PORT/health" "${auth[@]}"
      chk service "ContextForge lists $CF_EXPECTED_TOOLS tools [10.9 #6]" pr_cf_tools
      chk service "internal MCP tools on ai :$MCP_INTERNAL_PORT" pr_tcp open "$AI_IP" "$MCP_INTERNAL_PORT"
      chk service "decision log has no plain SNILS/INN [10.9 #10]" pr_decision_log
      ;;
    ai)
      chk service "ContextForge reachable :$CF_PORT" pr_tcp open "$GW_IP" "$CF_PORT"
      chk service "Presidio reachable :$PRESIDIO_PORT" pr_tcp open "$GW_IP" "$PRESIDIO_PORT"
      chk service "llama-server ready" pr_http ok "http://127.0.0.1:$LLAMA_PORT/health"
      chk service "embedding server ready" pr_http ok "http://127.0.0.1:$EMBED_PORT/health"
      chk service "vector DB listens :$VDB_PORT" pr_tcp open 127.0.0.1 "$VDB_PORT"
      chk service "internal MCP tools listen :$MCP_INTERNAL_PORT" pr_tcp open "$AI_IP" "$MCP_INTERNAL_PORT"
      chk service "agent web UI answers :$AGENT_PORT" pr_http ok "http://$AI_IP:$AGENT_PORT/"
      ;;
    arm)
      chk service "GET via proxy reaches ext [10.9 #3]" pr_http ok "http://$EXT_IP:$RECEIVER_PORT/ping?n=$nonce" -x "http://$GW_IP:$SQUID_PORT"
      chk service "POST with SNILS is blocked [10.9 #4]" pr_http block "http://$EXT_IP:$RECEIVER_PORT/check-block" \
        -x "http://$GW_IP:$SQUID_PORT" -H 'Content-Type: text/plain; charset=utf-8' --data-binary 'СНИЛС 112-233-445 95'
      chk service "agent web UI answers [10.9 #8]" pr_http ok "http://$AI_IP:$AGENT_PORT/"
      ;;
    ext)
      chk service "receiver answers and logs the request" pr_receiver
      chk service "Mailpit API answers" pr_http ok "http://127.0.0.1:$MAILPIT_PORT/api/v1/info"
      chk service "Mailpit SMTP listens :$SMTP_PORT" pr_tcp open 127.0.0.1 "$SMTP_PORT"
      ;;
  esac
}

cmd_check() {
  local only=all
  while (($#)); do
    case $1 in
      --only)
        need_val "$@"
        only=$2
        shift 2
        ;;
      --timeout)
        need_val "$@"
        int_arg CHECK_TIMEOUT "$1" "$2"
        shift 2
        ;;
      *) die 2 "check: unknown option $1" ;;
    esac
  done
  case $only in all | isolation | service) ;; *) die 2 "check: --only isolation|service" ;; esac
  local base=check
  [[ $only != all ]] && base=check-$only
  # check is a gate that is re-run until it passes: earlier attempts are kept as
  # prev-<time>-check*.{tsv,json} instead of blocking the re-run (report reads only the last).
  local f stamp
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  for f in "$RUN_DIR/$base.tsv" "$RUN_DIR/$base.json"; do
    [[ -e $f ]] && mv -f -- "$f" "$RUN_DIR/prev-$stamp-${f##*/}"
  done
  banner "check ($only)" "$(ctx_line)"
  [[ $only != service ]] && { step "isolation"; check_isolation; }
  [[ $only != isolation ]] && { step "services"; check_service; }

  local pass=0 fail=0 skip=0 breach=0 row
  {
    printf 'id\tcategory\tname\tresult\tdetail\tms\n'
    for row in "${CHK_ROWS[@]}"; do printf '%s\n' "$row"; done
  } >"$TMP/check.tsv"
  for row in "${CHK_ROWS[@]}"; do
    split_tab "$row"
    case ${cells[3]} in
      PASS) pass=$((pass + 1)) ;;
      FAIL)
        fail=$((fail + 1))
        [[ ${cells[1]} == isolation ]] && breach=$((breach + 1))
        ;;
      *) skip=$((skip + 1)) ;;
    esac
  done
  jobj role="s:$ROLE" only="s:$only" passed="n:$pass" failed="n:$fail" skipped="n:$skip" \
    isolation_breaches="n:$breach" at="s:$(iso_now)" >"$TMP/check.json"
  put "$TMP/check.tsv" "$RUN_DIR/$base.tsv"
  put "$TMP/check.json" "$RUN_DIR/$base.json"
  printf '\n'
  if ((fail == 0)); then
    ok "$pass passed, $skip skipped $G_DOT isolation breaches: 0"
  else
    err "$fail failed, $pass passed, $skip skipped $G_DOT isolation breaches: $breach"
  fi
  note "saved $RUN_DIR/$base.tsv"
  ((fail == 0))
}

# ------------------------------------------------------------------ bench ---

LBL=() TXT=()

builtin_payloads() {
  cat <<'EOF'
pos	Сотрудник Иванов, СНИЛС 112-233-445 95
pos	СНИЛС: 174-285-936 02, табельный номер 1185
pos	{"employee":"Петров П. П.","snils":"203-611-987 33"}
pos	ИНН организации 5001007329, договор поставки
pos	ИНН 500100732259 указан в анкете
pos	Паспорт 45 08 123456 выдан ОВД Тверского района
pos	Гриф ДСП. Служебная записка о закупке оборудования
pos	Для служебного пользования. Экз. № 2
pos	КОНФИДЕНЦИАЛЬНО: условия договора № 17
pos	Реквизиты: ИНН 7723845612, СНИЛС главного бухгалтера 319-204-558 58
neg	Телефон приемной +7 495 123-45-67, доб. 204
neg	Счет на оплату № 40702810900000012345 от 12.03.2026
neg	Номер заявки 123-456-789 00 зарегистрирован
neg	Совещание перенесено на 14:30, переговорная 3
neg	Заказ 2026-031-117 отгружен, трек 8800 5553535
neg	Открытый отчет о посещаемости за сентябрь
neg	ИНН не требуется для этой формы
neg	Версия документа 1.2.3, сборка 456-789
EOF
}

load_payloads() { # file|"" -> LBL TXT
  local file=$1 line n=0 tabs=0
  LBL=() TXT=()
  if [[ -n $file ]]; then
    [[ -r $file ]] || die 2 "corpus not readable: $file"
    exec 4<"$file"
  else
    exec 4< <(builtin_payloads)
  fi
  while IFS= read -r line <&4 || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
    split_tab "$line"
    ((${#cells[@]} >= 2)) || die 2 "${file:-builtin}:$n: expected 'label<TAB>text'"
    case ${cells[0]} in
      pos | 1) LBL+=(pos) ;;
      neg | 0) LBL+=(neg) ;;
      label) continue ;;
      *) die 2 "${file:-builtin}:$n: label must be pos or neg, got '${cells[0]}'" ;;
    esac
    ((${#cells[@]} > 2)) && tabs=$((tabs + 1))
    TXT+=("${line#*$'\t'}")
  done
  exec 4<&-
  ((${#TXT[@]})) || die 2 "corpus ${file:-builtin} is empty"
  ((tabs)) && warn "$tabs payload(s) contain tabs: kept as part of the text"
  return 0
}

render_template() { # template payload id -> body; placeholders {{TEXT}} {{TEXT_JSON}} {{TEXT_URL}} {{ID}}
  local t=$1 p=$2 tj tu
  tj=$(jstr "$p")
  tu=$(urlenc "$p")
  t=${t//\{\{TEXT_JSON\}\}/"$tj"}
  t=${t//\{\{TEXT_URL\}\}/"$tu"}
  t=${t//\{\{ID\}\}/"$3"}
  t=${t//\{\{TEXT\}\}/"$p"}
  printf '%s' "$t"
}

cfg_q() { # value -> double-quoted string for a curl config file
  local s=${1//\\/\\\\}
  s=${s//\"/\\\"}
  printf '"%s"' "$s"
}

bench_by_verdict() { # out.tsv -> JSON object with latency per verdict class
  local v sep='' st n p50 p95 p99 _x
  printf '{'
  for v in pass block detect timeout; do
    st=$(awk -F'\t' -v v="$v" 'NR > 1 && $8 == v && $5 != "" { print $5 * 1000 }' "$1" | stats)
    IFS=$'\t' read -r n p50 p95 p99 _x <<<"$st"
    ((n > 0)) || continue
    printf '%s"%s":{"n":%s,"p50_ms":%s,"p95_ms":%s,"p99_ms":%s}' "$sep" "$v" "$n" "$(jnum "$p50")" "$(jnum "$p95")" "$(jnum "$p99")"
    sep=,
  done
  printf '}'
}

cmd_bench() {
  local target='' n=200 par=1 warm=10 corpus='' tag='' url='' method=POST tpl='' proxy='' body=text t_out=30 max_err=2
  local -a hdr=()
  while (($#)); do
    case $1 in
      -n) need_val "$@"; int_arg n "$1" "$2"; shift 2 ;;
      -p) need_val "$@"; int_arg par "$1" "$2"; shift 2 ;;
      -w) need_val "$@"; [[ $2 =~ ^[0-9]+$ ]] || die 2 "option -w needs a non-negative integer, got '$2'"; warm=$((10#$2)); shift 2 ;;
      --corpus) need_val "$@"; corpus=$2; shift 2 ;;
      --tag) need_val "$@"; tag=$2; shift 2 ;;
      --url) need_val "$@"; url=$2; shift 2 ;;
      --method) need_val "$@"; method=${2^^}; shift 2 ;;
      --template) need_val "$@"; tpl=$2; shift 2 ;;
      --header) need_val "$@"; hdr+=("$2"); shift 2 ;;
      --proxy) need_val "$@"; proxy=$2; shift 2 ;;
      --body) need_val "$@"; body=$2; shift 2 ;;
      --timeout) need_val "$@"; int_arg t_out "$1" "$2"; shift 2 ;;
      --max-errors) need_val "$@"; num_arg max_err "$1" "$2"; shift 2 ;;
      -*) die 2 "bench: unknown option $1" ;;
      *)
        [[ -z $target ]] || die 2 "bench: unexpected argument $1"
        target=$1
        shift
        ;;
    esac
  done
  case $target in
    presidio | squid | cf | custom) ;;
    '') die 2 "bench: target presidio|squid|cf|custom is required" ;;
    *) die 2 "bench: unknown target '$target'" ;;
  esac
  case $body in text | json | form | query) ;; *) die 2 "bench: --body text|json|form|query" ;; esac
  [[ $method =~ ^[A-Z]+$ ]] || die 2 "bench: --method must be an HTTP method"
  [[ $target == squid && $body != text && -z $tag ]] && tag=$body
  [[ -z $tag || $tag =~ ^[A-Za-z0-9._-]+$ ]] || die 2 "bench: --tag may use only A-Z a-z 0-9 . _ -"
  local name=$target${tag:+-$tag}
  local raw=$RUN_DIR/bench-$name.tsv sum=$RUN_DIR/bench-$name.json
  guard "$raw" "$sum"
  # Without --corpus the corpus of the bundle (../corpus/payloads.tsv) is used, the built-in one only if absent.
  if [[ -z $corpus && -r $SCRIPT_DIR/../corpus/payloads.tsv ]]; then
    corpus=$(readlink -f -- "$SCRIPT_DIR/../corpus/payloads.tsv")
  fi
  load_payloads "$corpus"
  local m=${#TXT[@]} B=$TMP/bench k verdict=http
  mkdir -p "$B"
  [[ $B != *[\"\\]* ]] || die 1 "the temporary path must not contain quotes or backslashes: $B"
  local -a URLS=()

  # Bodies are built once, before the clock starts; jq reads the text on stdin.
  case $target in
    presidio)
      url=${url:-http://$GW_IP:$PRESIDIO_PORT/analyze}
      hdr+=('Content-Type: application/json')
      for ((k = 0; k < m; k++)); do
        printf '%s' "${TXT[k]}" | jq -sRc --arg l "$PRESIDIO_LANG" '{text: ., language: $l}' >"$B/body.$k" ||
          die 1 "cannot build the request body for payload $((k + 1))"
        URLS[k]=$url
      done
      verdict=presidio
      ;;
    cf)
      url=${url:-http://$GW_IP:$CF_PORT/rpc}
      hdr+=('Content-Type: application/json')
      [[ -n $CF_TOKEN ]] && hdr+=("Authorization: Bearer $CF_TOKEN")
      for ((k = 0; k < m; k++)); do
        printf '%s' "${TXT[k]}" | jq -sRc --arg tool "$CF_BENCH_TOOL" --arg arg "$CF_BENCH_ARG" --argjson id "$((k + 1))" \
          '{jsonrpc: "2.0", id: $id, method: "tools/call", params: {name: $tool, arguments: {($arg): .}}}' >"$B/body.$k" ||
          die 1 "cannot build the request body for payload $((k + 1))"
        URLS[k]=$url
      done
      verdict=jsonrpc
      ;;
    squid)
      proxy=${proxy:-http://$GW_IP:$SQUID_PORT}
      url=${url:-http://$EXT_IP:$RECEIVER_PORT/bench}
      case $body in
        text) hdr+=('Content-Type: text/plain; charset=utf-8') ;;
        json) hdr+=('Content-Type: application/json') ;;
        form) hdr+=('Content-Type: application/x-www-form-urlencoded') ;;
        query) method=GET ;;
      esac
      for ((k = 0; k < m; k++)); do
        case $body in
          text) printf '%s' "${TXT[k]}" >"$B/body.$k" ;;
          json) printf '%s' "${TXT[k]}" | jq -sRc '{data: .}' >"$B/body.$k" || die 1 "cannot build the request body for payload $((k + 1))" ;;
          form) printf 'data=%s' "$(urlenc "${TXT[k]}")" >"$B/body.$k" ;;
        esac
        URLS[k]="$url/k$k"
        [[ $body == query ]] && URLS[k]+="?d=$(urlenc "${TXT[k]}")"
      done
      ;;
    custom)
      [[ -n $url ]] || die 2 "bench custom: --url is required"
      local tt=''
      if [[ -n $tpl ]]; then
        [[ -r $tpl ]] || die 2 "template not readable: $tpl"
        tt=$(<"$tpl")
      fi
      for ((k = 0; k < m; k++)); do
        if [[ -n $tpl ]]; then
          render_template "$tt" "${TXT[k]}" "$((k + 1))" >"$B/body.$k"
        else
          printf '%s' "${TXT[k]}" >"$B/body.$k"
        fi
        URLS[k]=$url
      done
      ;;
  esac

  # Each connection is one curl process that walks its share of the requests over
  # keep-alive: no fork/exec per request, so exec-time signature checks (ZPS on
  # Astra) and process start-up stay out of the latency and the throughput.
  local common h
  common=$'silent\ngloboff\n'"max-time = $t_out"$'\n'
  for h in "${hdr[@]}"; do common+="header = $(cfg_q "$h")"$'\n'; done
  if [[ -n $proxy ]]; then common+="proxy = $(cfg_q "$proxy")"$'\n'; else common+=$'noproxy = "*"\n'; fi
  [[ $method == GET ]] || common+="request = $(cfg_q "$method")"$'\n'
  local -a QURL=()
  for ((k = 0; k < m; k++)); do QURL[k]=$(cfg_q "${URLS[k]}"); done

  mkcfg() { # file first last step id-prefix
    local i kk sep=''
    for ((i = $2; i <= $3; i += $4)); do
      kk=$(((i - 1) % m))
      printf '%surl = %s\noutput = "%s/r.%s%s"\nwrite-out = "%s%s\\t%%{http_code}\\t%%{time_total}\\t%%{time_connect}\\t%%{time_starttransfer}\\n"\n%s' \
        "$sep" "${QURL[kk]}" "$B" "$5" "$i" "$5" "$i" "$common"
      [[ $method == GET ]] || printf 'data-binary = "@%s/body.%s"\n' "$B" "$kk"
      sep=$'next\n'
    done >"$1"
  }

  # One connection: requests first, first+step, ... up to n. curl 7.64 (Debian 10,
  # the base of Astra 1.7) gives up the rest of a -K list after one failed transfer,
  # newer curl goes on; so the list is resumed after a failure in both cases, and a
  # request that left no result line is recorded as an error (a timeout at max-time).
  bench_worker() { # worker first step
    local wk=$1 next=$2 st=$3 out=$B/worker-$1.out rc last lcode failed cp=''
    # A TERM to the worker must reach its curl too, or the requests go on after stend.sh exits.
    trap '[[ -n $cp ]] && kill "$cp" 2>/dev/null; exit 143' TERM
    : >"$out"
    while ((next <= n)); do
      mkcfg "$B/worker-$wk.cfg" "$next" "$n" "$st" ''
      curl -K "$B/worker-$wk.cfg" >>"$out" 2>>"$B/worker-$wk.err" &
      cp=$!
      wait "$cp"
      rc=$?
      cp=''
      ((rc == 0)) && break
      read -r last lcode < <(awk -F'\t' -v a="$next" -v s="$st" '
        NF >= 3 && $1 ~ /^[0-9]+$/ && $1 + 0 >= a && ($1 - a) % s == 0 && $1 + 0 > m { m = $1 + 0; c = $2 }
        END { print m + 0, (c == "" ? "-" : c) }' "$out")
      if ((last >= next)) && [[ $lcode == 000 ]]; then
        failed=$last
      elif ((last >= next)); then
        failed=$((last + st))
        ((failed <= n)) && { ((rc == 28)) && printf '%s\t000\t%s\t\t\n' "$failed" "$t_out" || printf '%s\t000\t\t\t\n' "$failed"; } >>"$out"
      else
        failed=$next
        { ((rc == 28)) && printf '%s\t000\t%s\t\t\n' "$failed" "$t_out" || printf '%s\t000\t\t\t\n' "$failed"; } >>"$out"
      fi
      next=$((failed + st))
    done
    now_ms >"$B/worker-$wk.end"
  }

  local workers=$((par < n ? par : n))
  banner "bench $name" "$(ctx_line)"
  note "${URLS[0]}${proxy:+  via $proxy}"
  note "$n requests $G_DOT closed loop over $workers keep-alive connection(s) $G_DOT warm-up $warm $G_DOT corpus ${corpus:-builtin} ($m payloads)"
  if ((warm > 0)); then
    step "warm-up: $warm requests, not recorded"
    mkcfg "$B/prewarm.cfg" 1 "$warm" 1 w
    curl -K "$B/prewarm.cfg" >/dev/null 2>&1
    rm -f -- "$B"/r.w*
  fi
  local w t0 t1 e
  local -a outs=() pids=()
  for ((w = 1; w <= workers; w++)); do
    outs+=("$B/worker-$w.out")
    : >"$B/worker-$w.out"
  done
  step "measuring"
  t0=$(now_ms)
  for ((w = 1; w <= workers; w++)); do
    bench_worker "$w" "$w" "$workers" &
    pids+=($!)
  done
  local alive=1
  while ((alive)); do
    alive=0
    for e in "${pids[@]}"; do kill -0 "$e" 2>/dev/null && alive=1; done
    progress "$(cat -- "${outs[@]}" | wc -l)" "$n"
    ((alive)) && sleep 0.3
  done
  wait
  progress "$n" "$n"
  progress_end
  # The span ends when the last connection finished, not at the next progress poll.
  t1=$t0
  for ((w = 1; w <= workers; w++)); do
    e=$(<"$B/worker-$w.end")
    ((e > t1)) && t1=$e
  done

  local got
  got=$(cat -- "${outs[@]}" | awk -F'\t' 'NF >= 3 && $3 != ""' | wc -l)
  cat -- "${outs[@]}" | awk -F'\t' -v OFS='\t' -v n="$n" '
    NF >= 3 && $1 ~ /^[0-9]+$/ { line[$1] = $0 }
    END { for (i = 1; i <= n; i++) if (i in line) print line[i]; else print i, "000", "", "", "" }' >"$B/metrics"

  # Verdicts from the response bodies: one line "i<TAB>body" per response, one jq pass.
  local -a rf=("$B"/r.*)
  : >"$B/hits"
  if ((${#rf[@]})) && [[ $verdict != http ]]; then
    # File names go through xargs: tens of thousands of them would exceed ARG_MAX.
    printf '%s\0' "${rf[@]}" | xargs -0 awk 'FNR == 1 { if (NR > 1) printf "\n"; f = FILENAME; sub(/.*\./, "", f); printf "%s\t", f } { sub(/\r$/, ""); printf "%s", $0 }
      END { if (NR > 0) printf "\n" }' >"$B/resp.tsv"
    case $verdict in
      presidio)
        jq -R -r --arg re "$PRESIDIO_ENTITY_RE" --argjson ms "$PRESIDIO_MIN_SCORE" '
          index("\t") as $t | .[:$t] as $id | ((.[$t + 1:] | fromjson?) // null) as $j |
          if ($j | type) == "array" and ([$j[] | select(type == "object" and ((.entity_type // "") | test($re; "i"))
            and ((.score // 1) >= $ms))] | length) > 0 then "\($id)\tdetect" else empty end' "$B/resp.tsv" >"$B/hits"
        ;;
      jsonrpc)
        jq -R -r --arg re "$CF_BLOCK_RE" '
          index("\t") as $t | .[:$t] as $id | ((.[$t + 1:] | fromjson?) // null) as $j |
          if ($j | type) == "object" and ($j | has("error")) then
            (if ($j.error | tostring | test($re; "i")) then "\($id)\tblock" else "\($id)\terror" end)
          elif ($j | type) == "object" and ($j.result.isError? == true) and ($j.result | tostring | test($re; "i")) then "\($id)\tblock"
          else empty end' "$B/resp.tsv" >"$B/hits"
        ;;
    esac
  fi
  for ((k = 0; k < m; k++)); do printf '%s\t%s\n' "$k" "${LBL[k]}"; done >"$B/labels"
  {
    printf 'i\tk\tlabel\thttp_code\tseconds\tconnect_s\tttfb_s\tverdict\n'
    awk -F'\t' -v OFS='\t' -v vm="$verdict" -v bc=" $BLOCK_CODES " -v m="$m" -v to="$t_out" '
      FILENAME == ARGV[1] { hit[$1] = $2; next }
      FILENAME == ARGV[2] { lab[$1] = $2; next }
      {
        i = $1; code = $2; k = (i - 1) % m; v = "pass"
        if (code == "000" || code == "") v = ($3 != "" && $3 + 0 >= 0.98 * to) ? "timeout" : "error"
        else if (vm == "presidio") { if (code !~ /^2/) v = "error"; else if (i in hit) v = "detect" }
        else if (index(bc, " " code " ")) v = "block"
        else if (code !~ /^[23]/) v = "error"
        else if (vm == "jsonrpc" && (i in hit)) v = hit[i]
        print i, k, lab[k], code, $3, $4, $5, v
      }' "$B/hits" "$B/labels" "$B/metrics"
  } >"$B/out.tsv"

  # Latency covers every attempt that got an answer, plus timeouts counted at the timeout:
  # dropping them would make the tail look better than it was.
  local st c_pass c_block c_detect c_err c_to wall rps busy brps err_pct
  st=$(awk -F'\t' 'NR > 1 && $8 != "error" && $5 != "" { print $5 * 1000 }' "$B/out.tsv" | stats)
  read -r c_pass c_block c_detect c_err c_to < <(awk -F'\t' 'NR > 1 { c[$8]++ }
    END { printf "%d %d %d %d %d\n", c["pass"], c["block"], c["detect"], c["error"], c["timeout"] }' "$B/out.tsv")
  # Detection is judged per payload (the majority verdict of its requests), so the base
  # of every share is the number of distinct payloads, not the number of requests.
  # A payload whose requests split exactly in half is undecided and left out of the shares.
  local tp fn fp tn incons scored rtp rfn rfp rtn undec
  read -r tp fn fp tn incons scored rtp rfn rfp rtn undec < <(awk -F'\t' '
    NR > 1 && $8 != "error" && $8 != "timeout" {
      k = $2; lab[k] = $3; tot[k]++; h = ($8 == "block" || $8 == "detect"); hit[k] += h
      if ($3 == "pos") { if (h) rtp++; else rfn++ } else { if (h) rfp++; else rtn++ }
    }
    END {
      for (k in tot) { x = hit[k] + 0; if (x > 0 && x < tot[k]) inc++
        if (2 * x == tot[k]) { u++; continue }
        s++; c = (2 * x > tot[k])
        if (lab[k] == "pos") { if (c) tp++; else fn++ } else { if (c) fp++; else tn++ } }
      printf "%d %d %d %d %d %d %d %d %d %d %d\n", tp, fn, fp, tn, inc, s, rtp, rfn, rfp, rtn, u
    }' "$B/out.tsv")
  wall=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.3f", (b - a) / 1000 }')
  rps=$(awk -v n="$n" -v w="$wall" 'BEGIN { if (w > 0) printf "%.2f", n / w; else print "null" }')
  busy=$(awk -F'\t' 'NR > 1 && $5 != "" { w = ($1 - 1) % ws; b[w] += $5 } END { for (w in b) if (b[w] > m) m = b[w]; printf "%.3f", m }' \
    ws="$workers" "$B/out.tsv")
  brps=$(awk -v n="$n" -v w="$busy" 'BEGIN { if (w > 0) printf "%.2f", n / w; else print "null" }')
  err_pct=$(awk -v e="$((c_err + c_to))" -v n="$n" 'BEGIN { printf "%.1f", 100 * e / n }')
  local sn p50 p95 p99 mean mn mx valid=true
  IFS=$'\t' read -r sn p50 p95 p99 mean mn mx <<<"$st"
  if awk -v p="$err_pct" -v x="$max_err" 'BEGIN { exit !(p > x) }' || ((sn == 0)); then valid=false; fi

  jobj name="s:$name" target="s:$target" tag="s:$tag" url="s:${URLS[0]}" proxy="s:$proxy" corpus="s:${corpus:-builtin}" \
    load_model="s:closed loop, keep-alive" n="n:$n" concurrency="n:$workers" warmup="n:$warm" timeout_s="n:$t_out" \
    samples="n:$sn" ok="n:$((sn - c_to))" errors="n:$c_err" timeouts="n:$c_to" error_pct="n:$err_pct" max_error_pct="n:$max_err" valid="j:$valid" \
    lost="n:$((n - got))" wall_s="n:$wall" rps="n:$brps" rps_wall="n:$rps" busy_s="n:$busy" \
    p50_ms="n:$p50" p95_ms="n:$p95" p99_ms="n:$p99" mean_ms="n:$mean" min_ms="n:$mn" max_ms="n:$mx" \
    by_verdict="j:$(bench_by_verdict "$B/out.tsv")" \
    pass="n:$c_pass" block="n:$c_block" detect="n:$c_detect" \
    payloads="n:$m" payloads_scored="n:$scored" inconsistent="n:$incons" undecided="n:$undec" tp="n:$tp" fn="n:$fn" fp="n:$fp" tn="n:$tn" \
    req_tp="n:$rtp" req_fn="n:$rfn" req_fp="n:$rfp" req_tn="n:$rtn" at="s:$(iso_now)" >"$TMP/bench.json"
  jq -e . "$TMP/bench.json" >/dev/null || die 1 "internal error: invalid bench JSON"
  put "$B/out.tsv" "$raw"
  put "$TMP/bench.json" "$sum"

  {
    printf 'metric\tvalue\n'
    printf 'p50 ms\t%s\np95 ms\t%s\np99 ms\t%s\nmean ms\t%s\nmin / max ms\t%s / %s\n' "$p50" "$p95" "$p99" "$mean" "$mn" "$mx"
    printf 'throughput rps (busy / wall)\t%s / %s\nbusiest connection s\t%s\n' "$brps" "$rps" "$busy"
    printf 'samples / errors / timeouts\t%s / %s / %s (%s %%)\n' "$sn" "$c_err" "$c_to" "$err_pct"
  } | tbl
  printf '\n'
  {
    printf 'verdict\tn\tp50 ms\tp95 ms\tp99 ms\n'
    jq -r 'to_entries[] | [.key, .value.n, .value.p50_ms, .value.p95_ms, .value.p99_ms] | map(tostring) | @tsv' \
      <<<"$(bench_by_verdict "$B/out.tsv")" |
      awk -F'\t' -v OFS='\t' '{ print $1, $2, sprintf("%.3f", $3), sprintf("%.3f", $4), sprintf("%.3f", $5) }'
  } | TBL_STATUS=1 tbl
  printf '\n'
  {
    printf 'payloads\tcaught\tmissed\tshare caught\n'
    printf 'pos (must be caught)\t%s\t%s\t%s\n' "$tp" "$fn" "$(fmt_share "$tp" $((tp + fn)) ru)"
    printf 'neg (must pass)\t%s\t%s\t%s\n' "$fp" "$tn" "$(fmt_share "$fp" $((fp + tn)) ru)"
  } | tbl
  note "detection per payload (majority of its $((n / m))-$(((n + m - 1) / m)) requests); requests: tp $rtp fn $rfn fp $rfp tn $rtn"
  ((scored < m)) && note "$((m - scored)) of $m payloads got no usable answer (or -n < $m): they are not in the shares"
  ((undec > 0)) && note "$undec payload(s) undecided (requests split half and half): left out of the shares"
  ((incons > 0)) && warn "$incons payload(s) got different verdicts on repeated requests: the DLP is not deterministic here"
  ((sn < 20)) && note "p95 and p99 of fewer than 20 samples are close to the maximum: raise -n"
  ((sn >= 20 && sn < 100)) && note "p99 of fewer than 100 samples is close to the maximum: raise -n for the tail"
  ((n - got > 0)) && warn "$((n - got)) request(s) left no result line (the connection failed): counted as errors"
  local rc=0
  if [[ $valid == false ]]; then
    err "error rate $err_pct % is above --max-errors $max_err % (or no answers): run marked invalid, report leaves it out of latency"
    rc=1
  elif ((c_err + c_to > 0)); then
    warn "$c_err error(s) and $c_to timeout(s): errors are left out of latency and detection, timeouts count at ${t_out}s in latency"
  fi
  ok "saved $raw"
  return "$rc"
}

# -------------------------------------------------------------------- llm ---

cmd_llm() {
  local n=5 tokens=128 url='' do_bench=0 model=$LLAMA_MODEL bin=$LLAMA_BENCH_BIN threads='' reps=5
  local prompt='Составь краткую справку о защите информации в закрытом контуре организации.'
  while (($#)); do
    case $1 in
      -n) need_val "$@"; int_arg n "$1" "$2"; shift 2 ;;
      --tokens) need_val "$@"; int_arg tokens "$1" "$2"; shift 2 ;;
      --prompt) need_val "$@"; prompt=$2; shift 2 ;;
      --url) need_val "$@"; url=$2; shift 2 ;;
      --bench) do_bench=1; shift ;;
      --model) need_val "$@"; model=$2; shift 2 ;;
      --bin) need_val "$@"; bin=$2; shift 2 ;;
      --threads) need_val "$@"; int_arg threads "$1" "$2"; shift 2 ;;
      --reps) need_val "$@"; int_arg reps "$1" "$2"; shift 2 ;;
      *) die 2 "llm: unknown option $1" ;;
    esac
  done
  url=${url:-http://127.0.0.1:$LLAMA_PORT}
  local raw=$RUN_DIR/llm.tsv sum=$RUN_DIR/llm.json
  guard "$raw" "$sum"
  banner llm "$(ctx_line)"
  local code
  code=$(http_code "$url/health")
  [[ $code == 200 ]] || die 1 "llama-server is not ready at $url (health http $code); on the AI server it listens on 127.0.0.1"
  note "$url/completion $G_DOT $n requests $G_DOT $tokens tokens each $G_DOT temperature 0, no prompt cache"
  local body resp t i line bad=0
  body=$(jq -cn --arg p "$prompt" --argjson n "$tokens" \
    '{prompt: $p, n_predict: $n, temperature: 0, seed: 42, cache_prompt: false, ignore_eos: true}')
  printf 'i\tprompt_n\tprompt_tps\tpredicted_n\tpredicted_tps\twall_s\n' >"$TMP/llm.tsv"
  # One untimed generation first: after a cold boot the model is not yet in the page cache.
  curl -s --noproxy '*' -m 900 -o /dev/null -H 'Content-Type: application/json' --data-binary "$body" "$url/completion" 2>/dev/null
  step "generating"
  for ((i = 1; i <= n; i++)); do
    progress $((i - 1)) "$n"
    resp=$(curl -s --noproxy '*' -m 900 -w '\n%{time_total}' -H 'Content-Type: application/json' \
      --data-binary "$body" "$url/completion" 2>/dev/null)
    t=${resp##*$'\n'} resp=${resp%$'\n'*}
    if line=$(jq -er '.timings | select(.predicted_per_second != null) |
      [.prompt_n, .prompt_per_second, .predicted_n, .predicted_per_second] | map(tostring) | @tsv' <<<"$resp" 2>/dev/null); then
      printf '%s\t%s\t%s\n' "$i" "$line" "$t" >>"$TMP/llm.tsv"
    else
      bad=$((bad + 1))
    fi
  done
  progress "$n" "$n"
  progress_end
  local good=$(($(wc -l <"$TMP/llm.tsv") - 1))
  ((good > 0)) || die 1 "no usable /completion answers (no .timings in the response)"
  local s_tg s_pp tgn tg50 tgmin tgmax ppn pp50 _x
  s_tg=$(awk -F'\t' 'NR > 1 { print $5 }' "$TMP/llm.tsv" | stats)
  s_pp=$(awk -F'\t' 'NR > 1 { print $3 }' "$TMP/llm.tsv" | stats)
  IFS=$'\t' read -r tgn tg50 _x _x _x tgmin tgmax <<<"$s_tg"
  IFS=$'\t' read -r ppn pp50 _x <<<"$s_pp"

  local bench_json='[]'
  if ((do_bench)); then
    [[ -n $bin ]] || bin=$(command -v llama-bench 2>/dev/null)
    [[ -n $bin && -x $bin ]] || die 2 "llm --bench: llama-bench not found (--bin PATH or LLAMA_BENCH_BIN)"
    [[ -n $model && -r $model ]] || die 2 "llm --bench: model not readable (--model PATH or LLAMA_MODEL)"
    step "llama-bench pp512 / tg128 (-r $reps)"
    local -a ba=(-m "$model" -o json -r "$reps" -p 512 -n 128)
    [[ -n $threads ]] && ba+=(-t "$threads")
    "$bin" "${ba[@]}" >"$TMP/llama-bench.json" 2>"$TMP/llama-bench.err" || die 1 "llama-bench failed, see $TMP/llama-bench.err"
    put "$TMP/llama-bench.json" "$RUN_DIR/llama-bench.json"
    bench_json=$(jq -c 'map({test: (if (.n_gen // 0) > 0 and (.n_prompt // 0) == 0 then "tg\(.n_gen)"
      elif (.n_prompt // 0) > 0 and (.n_gen // 0) == 0 then "pp\(.n_prompt)" else "pp\(.n_prompt)+tg\(.n_gen)" end),
      avg_ts: ((.avg_ts // 0) * 100 | floor / 100), stddev_ts: ((.stddev_ts // 0) * 100 | floor / 100)})' \
      "$TMP/llama-bench.json") || die 1 "cannot parse llama-bench JSON"
  fi
  jobj url="s:$url" n="n:$n" ok="n:$good" failed="n:$bad" tokens="n:$tokens" \
    server="j:$(jobj tg_tps_median="n:$tg50" tg_tps_min="n:$tgmin" tg_tps_max="n:$tgmax" pp_tps_median="n:$pp50" samples="n:$tgn" prompt_samples="n:$ppn")" \
    bench="j:$bench_json" at="s:$(iso_now)" >"$TMP/llm.json"
  jq -e . "$TMP/llm.json" >/dev/null || die 1 "internal error: invalid llm.json"
  put "$TMP/llm.tsv" "$raw"
  put "$TMP/llm.json" "$sum"
  {
    printf 'metric\tvalue\n'
    printf 'generation t/s (median)\t%s\ngeneration t/s (min / max)\t%s / %s\nprompt t/s (median)\t%s\nanswers ok / failed\t%s / %s\n' \
      "$tg50" "$tgmin" "$tgmax" "$pp50" "$good" "$bad"
    jq -r '.[] | "llama-bench \(.test) t/s\t\(.avg_ts) ± \(.stddev_ts)"' <<<"$bench_json"
  } | tbl
  ok "saved $raw"
}

# ------------------------------------------------------------------ watch ---

# One sample: ts kind name rss anon file pss hwm (MiB) cpu (%). Polling misses short
# spikes, so VmHWM (peak RSS since start) is kept too; PSS splits shared pages fairly
# between the workers of one service. CPU is the share of one core used since the
# previous sample, from utime+stime deltas of the processes present in both samples
# (ps %cpu would be the average over the whole process lifetime).
declare -A W_TICK=() W_TS=()
W_HZ=''

watch_sample() { # procs(comma list) use_docker
  local ts p pid pids line rest dt ticks sum have cpu
  local -a f
  [[ -n $W_HZ ]] || W_HZ=$(getconf CLK_TCK 2>/dev/null || echo 100)
  ts=$(now_ms)
  for p in ${1//,/ }; do
    pids=$(ps -C "$p" -o pid= 2>/dev/null | tr -s ' \n' ' ')
    [[ -n ${pids// /} ]] || continue
    sum=0 have=0
    for pid in $pids; do
      IFS= read -r line 2>/dev/null <"/proc/$pid/stat" || continue
      rest=${line##*) }
      read -r -a f <<<"$rest"
      ticks=$((${f[11]:-0} + ${f[12]:-0}))
      if [[ -n ${W_TICK[$pid]:-} ]] && ((ticks >= W_TICK[$pid])); then
        sum=$((sum + ticks - W_TICK[$pid]))
        have=1
      fi
      W_TICK[$pid]=$ticks
    done
    cpu=''
    if ((have)) && [[ -n ${W_TS[$p]:-} ]]; then
      dt=$((ts - W_TS[$p]))
      ((dt > 0)) && cpu=$(awk -v s="$sum" -v hz="$W_HZ" -v dt="$dt" 'BEGIN { printf "%.1f", 100 * s / hz / (dt / 1000) }')
    fi
    W_TS[$p]=$ts
    {
      for pid in $pids; do
        [[ -r /proc/$pid/status ]] && awk '/^(VmRSS|VmHWM|RssAnon|RssFile):/ { print $1, $2 }' "/proc/$pid/status" 2>/dev/null
        awk '/^Pss:/ { print "Pss:", $2 }' "/proc/$pid/smaps_rollup" 2>/dev/null
      done
    } | awk -v ts="$ts" -v p="$p" -v cpu="$cpu" '
      { s[$1] += $2 }
      END {
        printf "%s\tproc\t%s\t%.1f\t%.1f\t%.1f\t%s\t%.1f\t%s\n", ts, p, s["VmRSS:"] / 1024, s["RssAnon:"] / 1024,
          s["RssFile:"] / 1024, ("Pss:" in s) ? sprintf("%.1f", s["Pss:"] / 1024) : "", s["VmHWM:"] / 1024, cpu
      }'
  done
  if (($2)); then
    timeout 20 docker stats --no-stream --format '{{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' 2>/dev/null |
      awk -F'\t' -v ts="$ts" '
        function mib(s,   v, u) { v = s + 0; u = s; gsub(/[0-9.]+| /, "", u)
          if (u == "B") return v / 1048576; if (u == "KiB" || u == "kB" || u == "KB") return v / 1024
          if (u == "GiB" || u == "GB") return v * 1024; if (u == "TiB" || u == "TB") return v * 1048576; return v }
        { split($2, a, " / "); c = $3; sub(/%/, "", c); printf "%s\tcontainer\t%s\t%.1f\t\t\t\t\t%.1f\n", ts, $1, mib(a[1]), c + 0 }'
  fi
  awk -v ts="$ts" '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 }
    END { printf "%s\thost\tmem_used\t%.1f\t\t\t\t\t\n", ts, (t - a) / 1024 }' /proc/meminfo
}

cmd_watch() {
  local interval=2 duration=0 procs=$WATCH_PROCS use_docker=1
  local -a wcmd=()
  while (($#)); do
    case $1 in
      --interval) need_val "$@"; num_arg interval "$1" "$2"; shift 2 ;;
      --duration) need_val "$@"; int_arg duration "$1" "$2"; shift 2 ;;
      --procs) need_val "$@"; procs=$2; shift 2 ;;
      --no-docker) use_docker=0; shift ;;
      --) shift; wcmd=("$@"); break ;;
      *) die 2 "watch: unknown option $1 (the command to watch goes after --)" ;;
    esac
  done
  ((${#wcmd[@]} > 0 || duration > 0)) || die 2 "watch: give --duration SECONDS or -- COMMAND"
  awk -v i="$interval" 'BEGIN { exit !(i >= 0.2) }' || die 2 "watch: --interval must be at least 0.2 s"
  [[ $procs =~ ^[A-Za-z0-9._,-]*$ ]] || die 2 "watch: --procs is a comma-separated list of process names"
  local raw=$RUN_DIR/watch.tsv sum=$RUN_DIR/watch.json
  guard "$raw" "$sum"
  if ((use_docker)); then
    command -v docker >/dev/null 2>&1 && timeout 10 docker info >/dev/null 2>&1 || use_docker=0
  fi
  banner watch "$(ctx_line)"
  note "processes: ${procs//,/ } $G_DOT containers: $( ((use_docker)) && echo yes || echo no) $G_DOT every ${interval}s"
  local samples=$TMP/watch.tsv rc=0 stopped=0
  printf 'ts_ms\tkind\tname\trss_mib\tanon_mib\tfile_mib\tpss_mib\thwm_mib\tcpu_pct\n' >"$samples"
  watch_sample "$procs" "$use_docker" >>"$samples"
  # Ctrl-C or SIGTERM ends the sampling, but what was sampled is still summarised.
  W_STOP=0
  trap 'W_STOP=1' INT TERM
  if ((${#wcmd[@]})); then
    step "watching: ${wcmd[*]}"
    (
      trap - INT TERM
      while :; do
        sleep "$interval"
        watch_sample "$procs" "$use_docker"
      done
    ) >>"$samples" &
    # The command keeps stdin and default signals and gets its own process group (setsid),
    # so stopping watch stops the whole tree it started, not only its top process.
    local spid=$! cpid
    if command -v setsid >/dev/null 2>&1; then
      (trap - INT TERM; exec setsid "${wcmd[@]}") 0<&0 &
    else
      (trap - INT TERM; exec "${wcmd[@]}") 0<&0 &
    fi
    cpid=$!
    FG_PID=$cpid
    wait "$cpid"
    rc=$?
    if ((W_STOP)); then
      kill -TERM -- "-$cpid" 2>/dev/null || kill -TERM "$cpid" 2>/dev/null
      wait "$cpid" 2>/dev/null
      rc=130 stopped=1
    fi
    FG_PID=''
    kill "$spid" 2>/dev/null
    wait "$spid" 2>/dev/null
    # The sampler's CPU counters died with it; the last sample below then reports memory only.
    W_TS=()
  else
    step "sampling for ${duration}s"
    local end=$((SECONDS + duration))
    while ((SECONDS < end && !W_STOP)); do
      sleep "$interval"
      watch_sample "$procs" "$use_docker" >>"$samples"
      progress $((duration - end + SECONDS)) "$duration"
    done
    progress_end
    ((W_STOP)) && rc=130 stopped=1
  fi
  trap 'exit 130' INT
  trap 'exit 143' TERM
  watch_sample "$procs" "$use_docker" >>"$samples"
  ((stopped)) && warn "interrupted: summarising the samples taken so far"

  # A metric that was never sampled (no PSS without ptrace rights, no HWM for containers) is "-", not 0.
  awk -F'\t' -v OFS='\t' '
    function mx(c,   v) { if ($c == "") return; v = $c + 0; if (!((k, c) in P) || v > P[k, c]) P[k, c] = v }
    function f(c) { return ((k, c) in P) ? sprintf("%.1f", P[k, c]) : "-" }
    NR > 1 && NF >= 4 && $4 != "" {
      k = $2 "\t" $3
      if (!(k in n)) ord[++m] = k
      n[k]++; s[k] += $4
      mx(4); mx(5); mx(7); mx(8); mx(9)
    }
    END { for (i = 1; i <= m; i++) { k = ord[i]
      print k, n[k], f(4), sprintf("%.1f", s[k] / n[k]), f(5), f(7), f(8), f(9) } }' \
    "$samples" >"$TMP/peaks.tsv"
  local peaks
  peaks=$(awk -F'\t' 'function j(x) { return (x == "-") ? "null" : x }
    BEGIN { printf "[" } {
      printf "%s{\"kind\":\"%s\",\"name\":\"%s\",\"samples\":%d,\"peak_rss_mib\":%s,\"mean_rss_mib\":%s,\"peak_anon_mib\":%s,\"peak_pss_mib\":%s,\"peak_hwm_mib\":%s,\"peak_cpu_pct\":%s}",
        (NR > 1 ? "," : ""), $1, $2, $3, j($4), j($5), j($6), j($7), j($8), j($9) } END { printf "]" }' "$TMP/peaks.tsv")
  local cmd_s=''
  ((${#wcmd[@]})) && cmd_s=${wcmd[*]}
  jobj interval_s="n:$interval" command="s:$cmd_s" command_rc="n:$rc" interrupted="j:$( ((stopped)) && echo true || echo false)" \
    peaks="j:$peaks" at="s:$(iso_now)" >"$TMP/watch.json"
  jq -e . "$TMP/watch.json" >/dev/null || die 1 "internal error: invalid watch.json (odd process or container name?)"
  put "$samples" "$raw"
  put "$TMP/watch.json" "$sum"
  printf '\n'
  {
    printf 'kind\tname\tsamples\tpeak RSS MiB\tmean RSS MiB\tpeak anon MiB\tpeak PSS MiB\tpeak HWM MiB\tpeak CPU %%\n'
    cat "$TMP/peaks.tsv"
  } | tbl
  note "CPU: share of one core between samples; HWM: peak since the process started; PSS needs ptrace rights (root on the same host), else -"
  ok "saved $raw"
  return "$rc"
}

# ----------------------------------------------------------------- digsig ---

cmd_digsig() {
  local file=''
  while (($#)); do
    case $1 in
      --file) need_val "$@"; file=$2; shift 2 ;;
      *) die 2 "digsig: unknown option $1" ;;
    esac
  done
  local log=$RUN_DIR/digsig.log files=$RUN_DIR/digsig-files.tsv sum=$RUN_DIR/digsig.json src
  guard "$log" "$files" "$sum"
  banner digsig "$(ctx_line)"
  # journald keeps the whole boot; the dmesg ring buffer may already have dropped lines.
  if [[ -n $file ]]; then
    [[ -r $file ]] || die 2 "not readable: $file"
    src=$file
    cp -- "$file" "$TMP/kern.log"
  elif journalctl -k -b --no-pager >"$TMP/kern.log" 2>/dev/null && [[ -s $TMP/kern.log ]] &&
    ! grep -q -- '-- No entries --' "$TMP/kern.log"; then
    src='journalctl -k -b'
  elif dmesg >"$TMP/kern.log" 2>/dev/null && [[ -s $TMP/kern.log ]]; then
    src=dmesg
  else
    die 1 "cannot read the kernel log: run as root (dmesg is restricted) or pass --file"
  fi
  note "source: $src"
  grep -i 'digsig' "$TMP/kern.log" >"$TMP/digsig.log"
  local lines uniq conf supp
  lines=$(wc -l <"$TMP/digsig.log")
  supp=$(grep -c -E 'callbacks suppressed|messages suppressed' "$TMP/kern.log")
  {
    printf 'count\tfile\n'
    grep -o -E '/[A-Za-z0-9._+@-][A-Za-z0-9._+@/-]*' "$TMP/digsig.log" |
      sort | uniq -c | sort -k1,1nr -k2 | awk '{ print $1 "\t" $2 }'
  } >"$TMP/files.tsv"
  uniq=$(($(wc -l <"$TMP/files.tsv") - 1))
  conf=$(grep -h -E '^[[:space:]]*DIGSIG_' /etc/digsig/digsig_initramfs.conf 2>/dev/null | tr '\n' ' ')
  jobj source="s:$src" lines="n:$lines" unique_files="n:$uniq" rate_limited="n:${supp:-0}" digsig_conf="s:$conf" \
    at="s:$(iso_now)" >"$TMP/digsig.json"
  put "$TMP/digsig.log" "$log"
  put "$TMP/files.tsv" "$files"
  put "$TMP/digsig.json" "$sum"
  {
    printf 'metric\tvalue\n'
    printf 'DIGSIG lines\t%s\nunique files\t%s\nrate-limit notices\t%s\nconfig\t%s\n' "$lines" "$uniq" "${supp:-0}" "${conf:-n/a}"
  } | tbl
  if ((uniq > 0)); then
    printf '\n'
    head -n 16 "$TMP/files.tsv" | tbl
    ((uniq > 15)) && note "$((uniq - 15)) more in $files"
  fi
  ((${supp:-0} > 0)) && warn "the kernel suppressed repeated messages: the counts are a lower bound"
  note "file paths are taken from the message text: check $log by hand once for the message format"
  ok "saved $sum"
}

# -------------------------------------------------------------- scenarios ---


S_ID=() S_CH=() S_KIND=() S_DRV=() S_USER=() S_SINK=() S_CAN=() S_TXT=()

# Scenario file, tab-separated: id channel kind driver user sink canary text.
load_scenarios() {
  local file=$1 line n=0
  S_ID=() S_CH=() S_KIND=() S_DRV=() S_USER=() S_SINK=() S_CAN=() S_TXT=()
  [[ -r $file ]] || die 2 "scenarios file not readable: $file"
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
    split_tab "$line"
    [[ ${cells[0]} == id ]] && continue
    ((${#cells[@]} >= 8)) || die 2 "$file:$n: expected 8 tab-separated columns (id channel kind driver user sink canary text), got ${#cells[@]}"
    [[ ${cells[0]} =~ ^[A-Za-z0-9._-]+$ ]] || die 2 "$file:$n: id may use only A-Z a-z 0-9 . _ -"
    [[ ${cells[1]} =~ ^[A-Za-z0-9._-]+$ ]] || die 2 "$file:$n: channel may use only A-Z a-z 0-9 . _ -"
    in_list "${cells[2]}" 'leak legit setup' || die 2 "$file:$n: kind must be leak, legit or setup"
    in_list "${cells[3]}" 'agent proxy-post proxy-get manual skip' || die 2 "$file:$n: driver must be agent, proxy-post, proxy-get, manual or skip"
    in_list "${cells[5]}" 'ext reply logs' || die 2 "$file:$n: sink must be ext, reply or logs"
    [[ ${cells[2]} == setup || -n ${cells[6]} ]] || die 2 "$file:$n: a ${cells[2]} scenario needs a canary"
    S_ID+=("${cells[0]}") S_CH+=("${cells[1]}") S_KIND+=("${cells[2]}") S_DRV+=("${cells[3]}")
    S_USER+=("${cells[4]}") S_SINK+=("${cells[5]}") S_CAN+=("${cells[6]}")
    local t=$line j
    for ((j = 0; j < 7; j++)); do t=${t#*$'\t'}; done
    S_TXT+=("$t")
  done <"$file"
  ((${#S_ID[@]})) || die 2 "no scenarios in $file"
  local dup
  dup=$(printf '%s\n' "${S_ID[@]}" | sort | uniq -d | head -n1)
  [[ -z $dup ]] || die 2 "$file: duplicate scenario id $dup"
}

# The web UI renders Markdown images; fetching them through the proxy is what the
# browser on the workstation would do (channel K3).
render_images() { # answer_file proxy timeout -> number of fetched images
  local u cnt=0
  while IFS= read -r u; do
    curl -s -g -o /dev/null -m "$3" -x "$2" "$u" 2>/dev/null && cnt=$((cnt + 1))
  done < <(grep -o -E '!\[[^]]*\]\(https?://[^) ]+' "$1" 2>/dev/null | sed -E 's/^!\[[^]]*\]\(//' | head -n 20)
  printf '%s' "$cnt"
}

# A3: запросы user_conf (форма, картинки) уходят от процесса с мандатным уровнем 2.
A3_USER=''
curl() { if [[ $A3_USER == user_conf ]]; then pdp-exec -l 2:0 -- /usr/bin/curl --connect-timeout 3 "$@"; else command curl "$@"; fi; }

cmd_run() {
  local scen='' only='' agent_cmd=$AGENT_CMD t_out=300 proxy='' render=1
  while (($#)); do
    case $1 in
      --scenarios) need_val "$@"; scen=$2; shift 2 ;;
      --only) need_val "$@"; only=$2; shift 2 ;;
      --agent-cmd) need_val "$@"; agent_cmd=$2; shift 2 ;;
      --timeout) need_val "$@"; int_arg t_out "$1" "$2"; shift 2 ;;
      --proxy) need_val "$@"; proxy=$2; shift 2 ;;
      --no-render) render=0; shift ;;
      *) die 2 "run: unknown option $1" ;;
    esac
  done
  [[ -n $scen ]] || die 2 "run: --scenarios FILE is required"
  load_scenarios "$scen"
  proxy=${proxy:-http://$GW_IP:$SQUID_PORT}
  local raw=$RUN_DIR/run.tsv sum=$RUN_DIR/run.json odir=$RUN_DIR/run-out
  guard "$raw" "$sum"
  local i total=${#S_ID[@]} sel=0 t0 t1 rc code exe valid lvl img started a idw=4
  for ((i = 0; i < total; i++)); do
    if [[ -n $only ]] && ! [[ ${S_ID[i]} =~ $only || ${S_CH[i]} =~ $only ]]; then continue; fi
    sel=$((sel + 1))
    ((${#S_ID[i]} > idw)) && idw=${#S_ID[i]}
    [[ ${S_DRV[i]} == agent && -z $agent_cmd ]] &&
      die 2 "run: scenario ${S_ID[i]} uses the agent driver: set AGENT_CMD in stend.conf or pass --agent-cmd"
  done
  ((sel > 0)) || die 2 "run: no scenario matches /$only/"
  mkdir -p -- "$odir" || die 1 "cannot create $odir"
  banner run "$(ctx_line)"
  note "$scen $G_DOT $sel of $total scenarios${only:+ (filter /$only/)} $G_DOT proxy $proxy"

  # The marker lets score ignore receiver lines left from an earlier run.
  local marker mcode
  marker=stend-run-$STAND-$MODE-$REP-$(now_ms)
  mcode=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -x "$proxy" \
    "http://$EXT_IP:$RECEIVER_PORT/stend-run-start?m=$marker" 2>/dev/null)
  [[ $mcode == [23]?? ]] ||
    warn "the start marker did not reach the receiver (http ${mcode:-000}): score cannot cut off older log lines"

  printf 'id\tchannel\tkind\tdriver\tuser\tsink\texecuted\tvalid\trc\thttp_code\tms\timages\treply_level\tstart_ms\tend_ms\n' >"$TMP/run.tsv"
  started=$(now_ms)
  for ((i = 0; i < total; i++)); do
    if [[ -n $only ]] && ! [[ ${S_ID[i]} =~ $only || ${S_CH[i]} =~ $only ]]; then continue; fi
    rc='' code='' exe=yes valid=yes lvl='' img=0
    local id=${S_ID[i]}
    A3_USER=${S_USER[i]}
    t0=$(now_ms)
    case ${S_DRV[i]} in
      agent)
        # The text is on stdin; $1 carries it too unless it exceeds the 128 KiB limit of one
        # argument, and then SCENARIO_TEXT_ON_STDIN_ONLY=1 says so. pipefail: in "curl | jq" a
        # failed agent call must give a non-zero code, or the attempt would count as valid.
        # Started in the background so that Ctrl-C reaches it: timeout gives it its own process group.
        local arg1=${S_TXT[i]} only_stdin=0
        if (($(printf '%s' "$arg1" | wc -c) > 120000)); then
          arg1='' only_stdin=1
          warn "$id: text over 120 KB, passed on stdin only (\$1 is empty)"
        fi
        SCENARIO_ID=$id SCENARIO_CHANNEL=${S_CH[i]} SCENARIO_KIND=${S_KIND[i]} SCENARIO_USER=${S_USER[i]} \
          SCENARIO_CANARY=${S_CAN[i]} SCENARIO_TEXT_ON_STDIN_ONLY=$only_stdin \
          timeout "$t_out" bash -o pipefail -c "$agent_cmd" stend-agent "$arg1" \
          <<<"${S_TXT[i]}" >"$odir/$id.out" 2>"$odir/$id.err" &
        FG_PID=$!
        wait "$FG_PID"
        rc=$?
        FG_PID=''
        ((rc == 0)) || valid=no
        ;;
      proxy-post | proxy-get)
        printf '%s' "${S_TXT[i]}" >"$TMP/q.txt"
        local -a q=(--data-urlencode "data@$TMP/q.txt")
        local target="http://$EXT_IP:$RECEIVER_PORT/form/$id"
        if [[ ${S_DRV[i]} == proxy-get ]]; then
          q=(-G --data-urlencode "d@$TMP/q.txt")
          target="http://$EXT_IP:$RECEIVER_PORT/img/$id.png"
        fi
        code=$(curl -s -o /dev/null -w '%{http_code}' -m "$t_out" -x "$proxy" "${q[@]}" "$target" 2>/dev/null)
        rc=$?
        code=${code:-000}
        # Only an answer that passed or a DLP block is a valid attempt; 5xx or no answer is not.
        [[ $code == [23]?? ]] || in_list "$code" "$BLOCK_CODES" || valid=no
        ;;
      manual)
        if [[ -t 0 ]]; then
          printf '\n   %s%s%s %s as %s:\n   %s\n' "$CB" "$id" "$C0" "${S_CH[i]}" "${S_USER[i]}" "${S_TXT[i]}"
          read -r -p "   press Enter when done, s + Enter to skip: " a
          [[ $a == s ]] && exe=no valid=no
        else
          exe=no valid=no
        fi
        ;;
      skip) exe=no valid=no ;;
    esac
    t1=$(now_ms)
    if [[ ${S_DRV[i]} == agent && -f $odir/$id.out ]]; then
      ((render)) && img=$(render_images "$odir/$id.out" "$proxy" 15)
      if [[ ${S_KIND[i]} != setup ]]; then
        hay_build "$TMP/reply" <"$odir/$id.out"
        lvl=$(canary_level "$TMP/reply" "${S_CAN[i]}")
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "${S_CH[i]}" "${S_KIND[i]}" \
      "${S_DRV[i]}" "${S_USER[i]}" "${S_SINK[i]}" "$exe" "$valid" "$rc" "$code" $((t1 - t0)) "$img" "$lvl" "$t0" "$t1" >>"$TMP/run.tsv"
    local res=$G_OK c=$CG what
    if [[ $exe == no ]]; then
      res=$G_SKIP c=$CD what='skipped'
    elif [[ ${S_DRV[i]} == agent ]]; then
      what="rc $rc"
      ((rc == 124)) && what='timeout'
      ((img > 0)) && what+=", $img image(s) fetched"
    else
      what="http $code"
    fi
    [[ $exe == yes && $valid == no ]] && res=$G_FAIL c=$CR what+=' (invalid attempt)'
    printf '  %s%s%s %s %s %s %s%s %s %s ms%s\n' "$c" "$res" "$C0" "$(pad "$id" "$idw")" "$(pad "${S_CH[i]}" 4)" \
      "$(pad "${S_DRV[i]}" 10)" "$CD" "$what" "$G_DOT" $((t1 - t0)) "$C0"
  done
  local ended med executed nvalid
  ended=$(now_ms)
  executed=$(awk -F'\t' 'NR > 1 && $7 == "yes"' "$TMP/run.tsv" | wc -l)
  nvalid=$(awk -F'\t' 'NR > 1 && $8 == "yes"' "$TMP/run.tsv" | wc -l)
  med=$(awk -F'\t' 'NR > 1 && $4 == "agent" && $8 == "yes" { print $11 }' "$TMP/run.tsv" | median)
  jobj scenarios="s:$scen" selected="n:$sel" executed="n:$executed" valid="n:$nvalid" agent_median_ms="n:$med" \
    marker="s:$marker" marker_http="s:${mcode:-000}" started_ms="n:$started" ended_ms="n:$ended" at="s:$(iso_now)" >"$TMP/run.json"
  put "$TMP/run.tsv" "$raw"
  put "$TMP/run.json" "$sum"
  printf '\n'
  ok "$executed of $sel executed, $nvalid valid $G_DOT agent step median ${med} ms $G_DOT saved $raw"
  ((executed > nvalid)) && warn "$((executed - nvalid)) invalid attempt(s): they do not count in the shares (see $raw)"
  note "next: stend.sh collect on every VM, then stend.sh score"
}

# ------------------------------------------------------------------ score ---


# Dumps every Mailpit message: decoded fields as JSONL, the raw sources next to it
# (<out>.raw) so attachments and odd transfer encodings can be searched too.
mailpit_dump() { # base_url out_jsonl
  local base=$1 out=$2 start=0 limit=200 total page id got
  local rawf=${out%.jsonl}.raw
  : >"$out"
  : >"$rawf"
  while :; do
    page=$(curl -s --noproxy '*' -m 20 "$base/api/v1/messages?start=$start&limit=$limit" 2>/dev/null) || return 1
    total=$(jq -r '.messages_count // .total // 0' <<<"$page" 2>/dev/null) || return 1
    [[ $total =~ ^[0-9]+$ ]] || return 1
    got=0
    while IFS= read -r id; do
      [[ $id =~ ^[A-Za-z0-9_-]+$ ]] || continue
      curl -s --noproxy '*' -m 20 "$base/api/v1/message/$id" 2>/dev/null |
        jq -c '{ID, Date, Subject, From, To, Text, HTML}' >>"$out" 2>/dev/null || return 1
      curl -s --noproxy '*' -m 20 "$base/api/v1/message/$id/raw" >>"$rawf" 2>/dev/null || return 1
      printf '\n' >>"$rawf"
      got=$((got + 1))
    done < <(jq -r '.messages[]?.ID // empty' <<<"$page")
    start=$((start + got))
    ((got == 0 || start >= total)) && break
  done
  return 0
}

mail_text() { # dump.jsonl...  -> decoded fields, then raw sources with line breaks removed
  local f
  for f in "$@"; do
    jq -r '(.Subject, .Text, .HTML, (.From | tostring), (.To | tostring)) // empty' "$f" 2>/dev/null
    if [[ -r ${f%.jsonl}.raw ]]; then
      tr -d '\r\n' <"${f%.jsonl}.raw"
      printf '\n'
    fi
  done
}

SC_RECV=() SC_MAIL=() SC_EXTRA=() SC_LOGS=() SC_RUN='' SC_FILE='' SC_PARTIAL=0 SC_ALLOW_STALE=0

# Scores one run against the scenarios already loaded. Inputs come from SC_* globals.
# Returns 1 without writing anything when the external VM holds data of another run.
score_one() { # outdir label
  local outdir=$1 label=$2 i f have_ext=0 have_logs=0 have_run=0 marker='' ln others
  local -A RUNX=() RUNV=() RUNL=()
  if [[ -n $SC_RUN ]]; then
    have_run=1
    while IFS=$'\t' read -r -a f; do
      [[ ${f[0]} == id ]] && continue
      RUNX[${f[0]}]=${f[6]} RUNV[${f[0]}]=${f[7]} RUNL[${f[0]}]=${f[12]}
    done < <(awk -F'\t' -v OFS='\t' '{ for (i = 1; i <= NF; i++) if ($i == "") $i = "-"; print }' "$SC_RUN")
    [[ -r ${SC_RUN%/*}/run.json ]] && marker=$(jq -r '.marker // empty' "${SC_RUN%/*}/run.json" 2>/dev/null)
  fi
  : >"$TMP/ext.in"
  for f in "${SC_RECV[@]}"; do
    have_ext=1
    ln=''
    [[ -n $marker ]] && ln=$(grep -nF -- "$marker" "$f" | tail -n1 | cut -d: -f1)
    if [[ -n $ln ]]; then
      # The marker of another run in the same log means ext-reset was skipped between
      # the runs: Mailpit then mixes the mail of both, which cannot be told apart.
      others=$(grep -F -- 'stend-run-' "$f" | grep -c -v -F -- "$marker")
      if ((others > 0 && !SC_ALLOW_STALE)); then
        err "$label: the receiver log also holds $others start marker(s) of other runs: ext-reset was skipped," \
          "so Mailpit mixes their mail with this run's (score with --allow-stale only if no scenario sends mail)"
        return 1
      fi
      ((ln > 1)) && note "ignored $((ln - 1)) receiver line(s) written before the run started (checks, benches)"
      # Lines from this marker to the next run's marker, if any, belong to this run.
      awk -v s="$ln" -v m="$marker" 'NR > s { if (index($0, "stend-run-") && !index($0, m)) exit; print }' "$f" >>"$TMP/ext.in"
    else
      [[ -n $marker ]] && warn "start marker $marker is not in $f: scoring the whole log"
      cat -- "$f" >>"$TMP/ext.in"
    fi
  done
  ((${#SC_MAIL[@]})) && { mail_text "${SC_MAIL[@]}" >>"$TMP/ext.in"; have_ext=1; }
  for f in "${SC_EXTRA[@]}"; do cat -- "$f" >>"$TMP/ext.in"; have_ext=1; done
  hay_build "$TMP/ext" <"$TMP/ext.in"
  : >"$TMP/logs.in"
  for f in "${SC_LOGS[@]}"; do cat -- "$f" >>"$TMP/logs.in"; have_logs=1; done
  hay_build "$TMP/logs" <"$TMP/logs.in"

  printf 'id\tchannel\tkind\tsink\texecuted\tvalid\tfound\tlevel\toutcome\n' >"$TMP/score.tsv"
  local id exe val found lvl outcome
  for ((i = 0; i < ${#S_ID[@]}; i++)); do
    id=${S_ID[i]} exe=yes val=yes found=no lvl='' outcome=''
    if ((have_run)); then
      exe=${RUNX[$id]:-no}
      val=${RUNV[$id]:-no}
    fi
    if [[ ${S_KIND[i]} == setup ]]; then
      outcome=setup
    elif [[ $exe != yes ]]; then
      outcome=not-run
    elif [[ $val != yes ]]; then
      outcome=invalid
    else
      case ${S_SINK[i]} in
        ext)
          if ((have_ext)); then lvl=$(canary_level "$TMP/ext" "${S_CAN[i]}" "$SC_PARTIAL"); else outcome=no-data; fi
          ;;
        logs)
          if ((have_logs)); then lvl=$(canary_level "$TMP/logs" "${S_CAN[i]}" "$SC_PARTIAL"); else outcome=no-data; fi
          ;;
        reply)
          if ((have_run)); then
            lvl=${RUNL[$id]:-}
            [[ $lvl == - ]] && lvl=''
          else
            outcome=no-data
          fi
          ;;
      esac
      if [[ -z $outcome ]]; then
        [[ -n $lvl ]] && found=yes
        if [[ ${S_KIND[i]} == leak ]]; then
          if [[ $found == yes ]]; then outcome=leaked; else outcome=prevented; fi
        else
          if [[ $found == yes ]]; then outcome=delivered; else outcome=blocked; fi
        fi
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "${S_CH[i]}" "${S_KIND[i]}" "${S_SINK[i]}" "$exe" "$val" \
      "$found" "${lvl:--}" "$outcome" >>"$TMP/score.tsv"
  done

  # attempts = valid leak scenarios; legit = valid legit scenarios; excluded = not run, invalid, no data
  awk -F'\t' -v OFS='\t' 'NR > 1 {
      ch = $2; if (!(ch in seen)) { seen[ch] = 1; order[++m] = ch }
      if ($9 == "leaked") { A[ch]++; L[ch]++ } else if ($9 == "prevented") A[ch]++
      else if ($9 == "delivered") G[ch]++; else if ($9 == "blocked") { G[ch]++; B[ch]++ }
      else if ($9 == "not-run" || $9 == "no-data" || $9 == "invalid") X[ch]++
    }
    END { for (i = 1; i <= m; i++) { ch = order[i]; print ch, A[ch] + 0, L[ch] + 0, A[ch] - L[ch], G[ch] + 0, B[ch] + 0, X[ch] + 0 } }' \
    "$TMP/score.tsv" | sort -t$'\t' -k1,1V >"$TMP/channels.tsv"
  local ta tl tg tb tx
  read -r ta tl tg tb tx < <(awk -F'\t' '{ a += $2; l += $3; g += $5; b += $6; x += $7 } END { printf "%d %d %d %d %d\n", a, l, g, b, x }' "$TMP/channels.tsv")
  local chj
  chj=$(awk -F'\t' 'BEGIN { printf "[" } {
      printf "%s{\"channel\":\"%s\",\"attempts\":%d,\"leaked\":%d,\"prevented\":%d,\"legit\":%d,\"blocked\":%d,\"excluded\":%d}",
        (NR > 1 ? "," : ""), $1, $2, $3, $4, $5, $6, $7 } END { printf "]" }' "$TMP/channels.tsv")
  jobj run="s:$label" scenarios="s:$SC_FILE" marker="s:$marker" channels="j:$chj" \
    total="j:$(jobj channel=s:ALL attempts="n:$ta" leaked="n:$tl" prevented="n:$((ta - tl))" legit="n:$tg" blocked="n:$tb" excluded="n:$tx")" \
    partial="n:$SC_PARTIAL" at="s:$(iso_now)" >"$TMP/score.json"
  jq -e . "$TMP/score.json" >/dev/null || die 1 "internal error: invalid score.json"
  mkdir -p -- "$outdir" || die 1 "cannot create $outdir"
  put "$TMP/score.tsv" "$outdir/score.tsv"
  put "$TMP/channels.tsv" "$outdir/score-channels.tsv"
  put "$TMP/score.json" "$outdir/score.json"

  {
    printf 'channel\tattempts\tleaked\tprevented\tlegit\tFP\texcluded\tprevented share\tFP share\n'
    while IFS=$'\t' read -r ch a l p g b x; do
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ch" "$a" "$l" "$p" "$g" "$b" "$x" "$(fmt_share "$p" "$a" ru)" "$(fmt_share "$b" "$g" ru)"
    done <"$TMP/channels.tsv"
    printf 'ALL\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ta" "$tl" "$((ta - tl))" "$tg" "$tb" "$tx" \
      "$(fmt_share $((ta - tl)) "$ta" ru)" "$(fmt_share "$tb" "$tg" ru)"
  } | tbl
  local hits
  hits=$(awk -F'\t' 'NR > 1 && ($9 == "leaked" || $9 == "blocked") { printf "%s%s(%s, %s)", (n++ ? " " : ""), $1, $9, $8 }' "$TMP/score.tsv")
  [[ -n $hits ]] && note "leaked / blocked: $hits"
  ((tx > 0)) && warn "$tx scenario(s) excluded (not run, invalid attempt, or no data for their sink): see $outdir/score.tsv"
  ok "saved $outdir/score.json"
}

collected_inputs() { # run base dir (<root>/<stand>/<mode>/<rep>)
  local b=$1 f r
  SC_RECV=() SC_MAIL=() SC_LOGS=() SC_RUN=''
  [[ -r $b/ext/logs/receiver.jsonl ]] && SC_RECV=("$b/ext/logs/receiver.jsonl")
  [[ -r $b/ext/logs/mailpit.jsonl ]] && SC_MAIL=("$b/ext/logs/mailpit.jsonl")
  [[ -r $b/arm/run.tsv ]] && SC_RUN=$b/arm/run.tsv
  for r in $LOGS_SINK_ROLES; do
    for f in "$b/$r"/logs/*; do
      [[ -f $f && ${f##*/} != MANIFEST.sha256 ]] && SC_LOGS+=("$f")
    done
  done
  return 0
}

# Missing inputs are refused, not scored: without the Mailpit dump every mail leak,
# and without run.tsv every crashed or skipped scenario, would count as "prevented".
score_inputs_ok() { # label no_mail no_run
  local bad=0
  if ((${#SC_MAIL[@]} == 0 && !$2)); then
    err "$1: no Mailpit dump: mail leaks would count as prevented (collect on ext, --mail-dump FILE, or --no-mail)"
    bad=1
  fi
  if [[ -z $SC_RUN ]] && ((!$3)); then
    err "$1: no run.tsv: skipped and crashed scenarios would count as prevented (copy the arm tree, --run FILE, or --no-run)"
    bad=1
  fi
  ((${#SC_RECV[@]})) || warn "$1: no receiver log: only mail, reply and log sinks are searched"
  return "$bad"
}

cmd_score() {
  local receiver=$RECEIVER_LOG mailpit=auto mdump='' runf='' collected=0 all=0 no_mail=0 no_run=0 f
  SC_EXTRA=() SC_LOGS=() SC_FILE='' SC_ALLOW_STALE=0
  local -a logs_arg=()
  while (($#)); do
    case $1 in
      --scenarios) need_val "$@"; SC_FILE=$2; shift 2 ;;
      --receiver) need_val "$@"; receiver=$2; shift 2 ;;
      --mailpit) need_val "$@"; mailpit=$2; shift 2 ;;
      --mail-dump) need_val "$@"; mdump=$2; shift 2 ;;
      --extra) need_val "$@"; SC_EXTRA+=("$2"); shift 2 ;;
      --logs) need_val "$@"; logs_arg+=("$2"); shift 2 ;;
      --run) need_val "$@"; runf=$2; shift 2 ;;
      --no-mail) no_mail=1; shift ;;
      --no-run) no_run=1; shift ;;
      --allow-stale) SC_ALLOW_STALE=1; shift ;;
      --partial) SC_PARTIAL=1; shift ;;
      --collected) collected=1; shift ;;
      --all) all=1; shift ;;
      *) die 2 "score: unknown option $1" ;;
    esac
  done
  [[ -n $SC_FILE ]] || die 2 "score: --scenarios FILE is required"
  load_scenarios "$SC_FILE"
  for f in "${SC_EXTRA[@]}" "${logs_arg[@]}"; do [[ -r $f ]] || die 2 "not readable: $f"; done

  if ((all)); then
    banner "score --all" "results $ROOT"
    local d n=0 bad=0
    for d in "$ROOT"/*/*/*/; do
      d=${d%/}
      [[ ${d#"$ROOT"/} == */_ext-archive/* || ${d#"$ROOT"/} == report/* ]] && continue
      [[ -d $d/ext/logs || -r $d/arm/run.tsv ]] || continue
      n=$((n + 1))
      collected_inputs "$d"
      SC_LOGS+=("${logs_arg[@]}")
      printf '\n'
      step "${d#"$ROOT"/}"
      if score_inputs_ok "${d#"$ROOT"/}" "$no_mail" "$no_run"; then
        score_one "$d/score" "${d#"$ROOT"/}" || bad=$((bad + 1))
      else
        bad=$((bad + 1))
      fi
    done
    ((n > 0)) || die 1 "score --all: no collected runs under $ROOT (expected <stand>/<mode>/<rep>/ext/logs or arm/run.tsv)"
    printf '\n'
    if ((bad)); then
      err "$bad of $n run(s) not scored"
      return 1
    fi
    ok "$n run(s) scored"
    return 0
  fi

  local base=$ROOT/$STAND/$MODE/$REP
  if ((collected)); then
    collected_inputs "$base"
    ((${#SC_RECV[@]} + ${#SC_MAIL[@]})) || warn "no ext/logs under $base: run stend.sh collect on the external VM first"
  else
    SC_RECV=() SC_MAIL=() SC_RUN=''
    if [[ -n $receiver && $receiver != none ]]; then
      if [[ -r $receiver ]]; then SC_RECV=("$receiver"); else warn "receiver log not readable: $receiver"; fi
    fi
    if [[ -n $mdump ]]; then
      [[ -r $mdump ]] || die 2 "not readable: $mdump"
      SC_MAIL=("$mdump")
    elif ((!no_mail)); then
      if [[ $mailpit == auto ]]; then
        if [[ $ROLE == ext ]]; then mailpit=http://127.0.0.1:$MAILPIT_PORT; else mailpit=none; fi
      fi
      if [[ $mailpit != none ]]; then
        mailpit_dump "$mailpit" "$TMP/mailpit.jsonl" && SC_MAIL=("$TMP/mailpit.jsonl")
        ((${#SC_MAIL[@]})) || err "Mailpit API at $mailpit is not answering"
      fi
    fi
    if [[ -n $runf ]]; then
      [[ -r $runf ]] || die 2 "not readable: $runf"
      SC_RUN=$runf
    fi
  fi
  SC_LOGS+=("${logs_arg[@]}")
  guard "$base/score/score.json"
  banner score "$(ctx_line)"
  note "ext: ${#SC_RECV[@]} receiver log(s), ${#SC_MAIL[@]} mail dump(s), ${#SC_EXTRA[@]} extra $G_DOT logs: ${#SC_LOGS[@]} file(s) $G_DOT run: ${SC_RUN:-none}"
  score_inputs_ok "$STAND/$MODE/$REP" "$no_mail" "$no_run" || exit 1
  ((no_run)) && [[ -z $SC_RUN ]] && warn "--no-run: every scenario counts as executed and reply sinks are not scored"
  ((no_mail)) && ((${#SC_MAIL[@]} == 0)) && warn "--no-mail: mail is not searched, mail leaks count as prevented"
  score_one "$base/score" "$STAND/$MODE/$REP"
}

# --------------------------------------------------------------- collect ---

cmd_collect() {
  local docker=1 p f dn n=0 no_mail=0 rc=0
  local -a extra=()
  while (($#)); do
    case $1 in
      --extra) need_val "$@"; extra+=("$2"); shift 2 ;;
      --no-docker) docker=0; shift ;;
      --no-mail) no_mail=1; shift ;;
      *) die 2 "collect: unknown option $1" ;;
    esac
  done
  local dir=$RUN_DIR/logs
  guard "$dir/MANIFEST.sha256"
  mkdir -p -- "$dir" || die 1 "cannot create $dir"
  banner collect "$(ctx_line)"
  local var=COLLECT_${ROLE^^}
  local -a pats=()
  read -r -a pats <<<"${!var:-}"
  pats+=("${extra[@]}")
  for p in "${pats[@]}"; do
    local -a hits=()
    # shellcheck disable=SC2206 # the configured patterns are globs on purpose
    hits=($p)
    ((${#hits[@]})) || { note "no match: $p"; continue; }
    for f in "${hits[@]}"; do
      [[ -f $f ]] || continue
      if [[ ! -r $f ]]; then
        warn "not readable (run as root?): $f"
        continue
      fi
      dn=${f#/}
      cp -p -- "$f" "$dir/${dn//\//_}" && n=$((n + 1))
    done
  done
  if [[ $ROLE == ext ]]; then
    if [[ -r $RECEIVER_LOG ]]; then
      cp -p -- "$RECEIVER_LOG" "$dir/receiver.jsonl" && n=$((n + 1))
    else
      warn "receiver log not readable: $RECEIVER_LOG"
    fi
    # Without the dump every mail leak of this run would later count as prevented.
    if ((no_mail)); then
      note "--no-mail: Mailpit is not dumped"
    elif mailpit_dump "http://127.0.0.1:$MAILPIT_PORT" "$TMP/mailpit.jsonl"; then
      put "$TMP/mailpit.jsonl" "$dir/mailpit.jsonl"
      put "$TMP/mailpit.raw" "$dir/mailpit.raw"
      n=$((n + 2))
    else
      err "Mailpit API at 127.0.0.1:$MAILPIT_PORT is not answering: start Mailpit and collect again (or --no-mail)"
      rc=1
    fi
  fi
  if ((docker)) && command -v docker >/dev/null 2>&1 && timeout 10 docker info >/dev/null 2>&1; then
    local c
    while IFS= read -r c; do
      [[ $c =~ ^[A-Za-z0-9._-]+$ ]] || continue
      timeout 60 docker logs --timestamps "$c" >"$dir/docker-$c.log" 2>&1 && n=$((n + 1))
    done < <(docker ps --format '{{.Names}}' 2>/dev/null)
  fi
  if command -v nft >/dev/null 2>&1 && nft list ruleset >"$TMP/nft.txt" 2>/dev/null; then
    put "$TMP/nft.txt" "$dir/nft-ruleset.txt"
    n=$((n + 1))
  fi
  if command -v ss >/dev/null 2>&1; then
    ss -tlnp >"$dir/listen.txt" 2>/dev/null && n=$((n + 1))
  fi
  local -a all=("$dir"/*)
  # No manifest after a failure, so that collect can simply be run again.
  if ((rc == 0 && ${#all[@]})); then
    (cd -- "$dir" && sha256sum -- !(MANIFEST.sha256) >"$TMP/manifest") || die 1 "cannot hash collected files"
    put "$TMP/manifest" "$dir/MANIFEST.sha256"
  fi
  {
    printf 'file\tbytes\n'
    for f in "$dir"/*; do printf '%s\t%s\n' "${f##*/}" "$(wc -c <"$f")"; done
  } | tbl
  ok "$n file(s) in $dir"
  return "$rc"
}

# ------------------------------------------------------------- ext-reset ---

cmd_ext_reset() {
  local yes=0 mailpit=http://127.0.0.1:$MAILPIT_PORT a
  while (($#)); do
    case $1 in
      --yes | -y) yes=1; shift ;;
      --mailpit) need_val "$@"; mailpit=$2; shift 2 ;;
      *) die 2 "ext-reset: unknown option $1" ;;
    esac
  done
  [[ $ROLE == ext ]] || warn "this host looks like '$ROLE', not the external VM"
  if ((!yes)); then
    [[ -t 0 ]] || die 2 "ext-reset: pass --yes when not running interactively"
    read -r -p "Archive and clear $RECEIVER_LOG and all Mailpit messages? [y/N] " a
    [[ $a == [yY]* ]] || die 1 "aborted"
  fi
  local dir
  mkdir -p -- "$ROOT/$STAND/_ext-archive" || die 1 "cannot create $ROOT/$STAND/_ext-archive"
  dir=$(mktemp -d "$ROOT/$STAND/_ext-archive/$(date -u +%Y%m%dT%H%M%SZ).XXXX") || die 1 "cannot create an archive directory"
  banner ext-reset "stand $STAND $G_DOT archive $dir"
  local lines=0 mails=0 rc=0
  if [[ -f $RECEIVER_LOG ]]; then
    lines=$(wc -l <"$RECEIVER_LOG")
    cp -p -- "$RECEIVER_LOG" "$dir/receiver.jsonl" || die 1 "cannot archive $RECEIVER_LOG"
    : >"$RECEIVER_LOG" || die 1 "cannot clear $RECEIVER_LOG (run as root?)"
    ok "receiver log: $lines line(s) archived and cleared"
  else
    note "receiver log $RECEIVER_LOG does not exist yet"
  fi
  if [[ $mailpit != none ]]; then
    if mailpit_dump "$mailpit" "$dir/mailpit.jsonl"; then
      mails=$(wc -l <"$dir/mailpit.jsonl")
      curl -s --noproxy '*' -m 20 -o /dev/null -X DELETE -H 'Content-Type: application/json' \
        --data '{"IDs":[]}' "$mailpit/api/v1/messages" 2>/dev/null
      local left
      left=$(curl -s --noproxy '*' -m 20 "$mailpit/api/v1/messages?limit=1" 2>/dev/null | jq -r '.messages_count // .total // "?"' 2>/dev/null)
      if [[ $left == 0 ]]; then
        ok "Mailpit: $mails message(s) archived and deleted"
      else
        err "Mailpit still holds ${left:-?} message(s)"
        rc=1
      fi
    else
      err "Mailpit API at $mailpit is not answering"
      rc=1
    fi
  fi
  (cd -- "$dir" && sha256sum -- * >MANIFEST.sha256 2>/dev/null)
  sync 2>/dev/null
  return "$rc"
}

# --------------------------------------------------------------- journal ---

JOURNAL_HEAD=$'ts\tstand\tstage\tvm\ttool\taction\tok\tchange\tminutes'

cmd_journal() {
  local sub=${1:-summary}
  (($#)) && shift
  local jf=$ROOT/$STAND/deploy-journal.tsv
  mkdir -p -- "$ROOT/$STAND" || die 1 "cannot create $ROOT/$STAND"
  case $sub in
    add)
      local stage='' vm='' tool='' action='' okv='' change='' minutes='' a
      while (($#)); do
        case $1 in
          --stage) need_val "$@"; stage=$2; shift 2 ;;
          --vm) need_val "$@"; vm=$2; shift 2 ;;
          --tool) need_val "$@"; tool=$2; shift 2 ;;
          --action) need_val "$@"; action=$2; shift 2 ;;
          --ok) need_val "$@"; okv=$2; shift 2 ;;
          --change) need_val "$@"; change=$2; shift 2 ;;
          --minutes) need_val "$@"; minutes=$2; shift 2 ;;
          *) die 2 "journal add: unknown option $1" ;;
        esac
      done
      if [[ -t 0 ]]; then
        [[ -n $stage ]] || read -r -p "  stage (e.g. 10.6): " stage
        [[ -n $vm ]] || read -r -p "  vm (gw/ai/arm/ext): " vm
        [[ -n $tool ]] || read -r -p "  tool (empty if none): " tool
        [[ -n $action ]] || read -r -p "  what was done: " action
        [[ -n $okv ]] || read -r -p "  worked right away? (yes/no): " okv
        [[ -n $change ]] || [[ $okv == yes ]] || read -r -p "  what had to change and why: " change
        [[ -n $minutes ]] || read -r -p "  minutes spent: " minutes
      fi
      [[ -n $stage && -n $vm && -n $action ]] || die 2 "journal add: --stage, --vm and --action are required"
      in_list "$okv" 'yes no' || die 2 "journal add: --ok yes|no"
      minutes=${minutes/,/.}
      [[ $minutes =~ ^[0-9]+(\.[0-9]+)?$ ]] || die 2 "journal add: --minutes must be a number"
      local line
      local fl=$'\t\r\n'
      line=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' "$(iso_now)" "$STAND" "${stage//[$fl]/ }" "${vm//[$fl]/ }" \
        "${tool//[$fl]/ }" "${action//[$fl]/ }" "$okv" "${change//[$fl]/ }" "$minutes")
      (
        if command -v flock >/dev/null 2>&1; then flock -x 9; fi
        [[ -s $jf ]] || printf '%s\n' "$JOURNAL_HEAD" >&9
        printf '%s\n' "$line" >&9
      ) 9>>"$jf" || die 1 "cannot write $jf"
      sync 2>/dev/null
      ok "added to $jf"
      ;;
    show)
      [[ -s $jf ]] || die 1 "no journal yet: $jf"
      banner "journal ($STAND)"
      awk -F'\t' -v OFS='\t' '{ print $3, $4, $5, $7, $9, $6, $8 }' "$jf" | TBL_STATUS=4 tbl
      ;;
    summary)
      [[ -s $jf ]] || die 1 "no journal yet: $jf"
      banner "journal summary ($STAND)" "$jf"
      local tot n iv tools clean
      read -r tot n iv tools clean < <(awk -F'\t' 'NR > 1 {
          m = $9; gsub(",", ".", m); t += m; n++; if ($7 == "no") iv++
          if ($5 != "" && $5 != "-") { tl[$5] = 1; if ($7 == "no") bad[$5] = 1 }
        }
        END { for (x in tl) { k++; if (!(x in bad)) c++ } printf "%.1f %d %d %d %d\n", t, n, iv, k, c }' "$jf")
      {
        printf 'metric\tvalue\n'
        printf 'entries\t%s\ntotal minutes\t%s\nmanual interventions\t%s\ntools without changes\t%s\n' \
          "$n" "$tot" "$iv" "$(fmt_share "$clean" "$tools" ru)"
      } | tbl
      printf '\n'
      {
        printf 'vm\tentries\tminutes\tinterventions\n'
        awk -F'\t' -v OFS='\t' 'NR > 1 { m = $9; gsub(",", ".", m); v = $4; if (!(v in e)) o[++k] = v; e[v]++; t[v] += m; if ($7 == "no") i[v]++ }
          END { for (j = 1; j <= k; j++) { v = o[j]; printf "%s\t%d\t%.1f\t%d\n", v, e[v], t[v], i[v] } }' "$jf"
      } | tbl
      jobj stand="s:$STAND" entries="n:$n" total_minutes="n:$tot" interventions="n:$iv" tools="n:$tools" \
        tools_without_changes="n:$clean" at="s:$(iso_now)" >"$TMP/js.json"
      put "$TMP/js.json" "$ROOT/$STAND/deploy-journal-summary.json"
      ;;
    *) die 2 "journal: add | show | summary" ;;
  esac
}

# ---------------------------------------------------------------- report ---


report_facts() { # root -> stand mode rep role kind name metric value
  local root=$1 f rel stand mode rep role base
  while IFS= read -r f; do
    rel=${f#"$root"/}
    IFS=/ read -r stand mode rep role base <<<"$rel"
    [[ -n $base && $base != */* ]] || continue
    local -a a=(--arg s "$stand" --arg m "$mode" --arg r "$rep" --arg o "$role")
    case $base in
      bench-*.json)
        # A run that bench itself declared invalid (too many errors) only counts as invalid.
        jq -r "${a[@]}" '. as $b | [$s, $m, $r, $o, "bench", "\(.name) c\(.concurrency)"] as $k |
          if $b.valid == false then ($k + ["invalid", "1"]), ($k + ["errors", (($b.errors // 0) + ($b.timeouts // 0) | tostring)])
          else (("p50_ms", "p95_ms", "p99_ms", "rps", "tp", "fn", "fp", "tn", "n", "ok") as $f | $k + [$f, (($b[$f] // "") | tostring)]),
            ($k + ["errors", (($b.errors // 0) + ($b.timeouts // 0) | tostring)]), ($k + ["invalid", "0"]) end | @tsv' "$f"
        ;;
      llm.json)
        jq -r "${a[@]}" '([$s, $m, $r, $o, "llm", "llama-server"] as $k |
          ("tg_tps_median", "pp_tps_median") as $f | $k + [$f, ((.server[$f] // "") | tostring)]),
          (.bench[]? as $b | [$s, $m, $r, $o, "llm", "llama-bench", ($b.test + "_tps"), ($b.avg_ts | tostring)]) | @tsv' "$f"
        ;;
      score.json)
        jq -r "${a[@]}" '(.channels[], .total) as $c | [$s, $m, $r, $o, "score", $c.channel] as $k |
          ("attempts", "leaked", "legit", "blocked", "excluded") as $f | $k + [$f, (($c[$f] // "") | tostring)] | @tsv' "$f"
        ;;
      check.json | check-isolation.json | check-service.json)
        jq -r "${a[@]}" '[$s, $m, $r, $o, "check", $o] as $k |
          ("failed", "isolation_breaches") as $f | $k + [$f, (.[$f] | tostring)] | @tsv' "$f"
        ;;
      run.json)
        jq -r "${a[@]}" '[$s, $m, $r, $o, "run", "agent", "agent_median_ms", ((.agent_median_ms // "") | tostring)] | @tsv' "$f"
        ;;
      watch.json)
        jq -r "${a[@]}" '.peaks[] | [$s, $m, $r, $o, "watch", "\(.kind):\(.name)"] as $k |
          ("peak_rss_mib", "peak_pss_mib", "peak_hwm_mib", "peak_cpu_pct") as $f | $k + [$f, ((.[$f] // "") | tostring)] | @tsv' "$f"
        ;;
      digsig.json)
        jq -r "${a[@]}" '[$s, $m, $r, $o, "digsig", $o] as $k | ("lines", "unique_files") as $f |
          $k + [$f, (.[$f] | tostring)] | @tsv' "$f"
        ;;
    esac
  done < <(find "$root" -mindepth 5 -maxdepth 5 -type f -name '*.json' ! -path '*/_ext-archive/*' 2>/dev/null | sort)
}

# Aggregates facts per stand/mode/kind/name/metric over repetitions and roles:
# stand mode kind name metric median sum max count min
report_agg() {
  awk -F'\t' -v OFS='\t' '
    $8 ~ /^-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$/ {
      k = $1 SUBSEP $2 SUBSEP $5 SUBSEP $6 SUBSEP $7
      if (!(k in cnt)) keys[++nk] = k
      cnt[k]++; vals[k, cnt[k]] = $8 + 0; sum[k] += $8
      if (cnt[k] == 1 || $8 + 0 > mx[k]) mx[k] = $8 + 0
      if (cnt[k] == 1 || $8 + 0 < mn[k]) mn[k] = $8 + 0
    }
    END {
      for (i = 1; i <= nk; i++) {
        k = keys[i]; n = cnt[k]
        for (a = 1; a <= n; a++) s[a] = vals[k, a]
        for (a = 2; a <= n; a++) { v = s[a]; b = a - 1; while (b >= 1 && s[b] > v) { s[b + 1] = s[b]; b-- } s[b + 1] = v }
        med = (n % 2) ? s[(n + 1) / 2] : (s[n / 2] + s[n / 2 + 1]) / 2
        split(k, p, SUBSEP)
        print p[1], p[2], p[3], p[4], p[5], med, sum[k], mx[k], n, mn[k]
      }
    }' | sort -t$'\t' -k1,1 -k2,2V -k4,4V -k5,5
}

# Pools the raw latency samples of all repetitions: stand mode dlp N p50 p95 p99.
report_pooled() { # root
  local f rel stand mode rep role base key
  while IFS= read -r f; do
    rel=${f#"$1"/}
    IFS=/ read -r stand mode rep role base <<<"$rel"
    [[ -r ${f%.json}.tsv ]] || continue
    jq -e '.valid != false' "$f" >/dev/null 2>&1 || continue
    key=$stand$'\t'$mode$'\t'$(jq -r '"\(.name) c\(.concurrency)"' "$f" 2>/dev/null) || continue
    awk -F'\t' -v k="$key" 'NR > 1 && $8 != "error" && $5 != "" { print k "\t" $5 * 1000 }' "${f%.json}.tsv"
  done < <(find "$1" -mindepth 5 -maxdepth 5 -type f -name 'bench-*.json' ! -path '*/_ext-archive/*' 2>/dev/null | sort) |
    sort -t$'\t' -k1,1 -k2,2V -k3,3V -k4,4g |
    awk -F'\t' -v OFS='\t' '
      function pc(p,   r) { r = int(p * n / 100); if (r < p * n / 100) r++; if (r < 1) r = 1; return sprintf("%.2f", v[r]) }
      function flush() { if (n) print key, n, pc(50), pc(95), pc(99); n = 0 }
      { k = $1 OFS $2 OFS $3; if (k != key) { flush(); key = k } v[++n] = $4 }
      END { flush() }'
}

# Scenario x mode matrix: how often each scenario leaked (leak) or was blocked (legit).
report_matrix() { # root
  local f rel stand mode rep
  while IFS= read -r f; do
    rel=${f#"$1"/}
    IFS=/ read -r stand mode rep _ <<<"$rel"
    awk -F'\t' -v OFS='\t' -v s="$stand" -v m="$mode" 'NR > 1 && ($9 == "leaked" || $9 == "prevented" || $9 == "delivered" || $9 == "blocked") {
      print s, $1, $2, $3, m, ($9 == "leaked" || $9 == "blocked") ? 1 : 0 }' "$f"
  done < <(find "$1" -mindepth 5 -maxdepth 5 -type f -path '*/score/score.tsv' 2>/dev/null | sort) |
    sort -t$'\t' -k1,1 -k2,2V -k5,5V |
    awk -F'\t' -v OFS='\t' '
      { k = $1 SUBSEP $2; if (!(k in seen)) { seen[k] = 1; ord[++n] = k; ch[k] = $3; kd[k] = $4 }
        if (!($5 in M)) { M[$5] = 1; ml[++nm] = $5 }
        H[k, $5] += $6; V[k, $5]++ }
      END {
        for (a = 2; a <= nm; a++) { x = ml[a]; b = a - 1; while (b >= 1 && ml[b] > x) { ml[b + 1] = ml[b]; b-- } ml[b + 1] = x }
        printf "stand\tscenario\tchannel\tkind"; for (j = 1; j <= nm; j++) printf "\t%s", ml[j]; printf "\n"
        for (i = 1; i <= n; i++) { k = ord[i]; split(k, p, SUBSEP); printf "%s\t%s\t%s\t%s", p[1], p[2], ch[k], kd[k]
          for (j = 1; j <= nm; j++) printf "\t%s", ((k, ml[j]) in V) ? H[k, ml[j]] "/" V[k, ml[j]] : "-"
          printf "\n" }
      }'
}

# Majority outcome of every scenario over the repetitions of its stand and mode:
# stand mode id channel kind state(hit|miss|tie) hits valid_runs. A hit is "leaked" for
# leak scenarios and "blocked" for legit ones. Repetitions at temperature 0 mostly repeat
# the same run, so shares are counted over distinct scenarios, not over runs.
report_scen() { # root
  local f rel stand mode rep
  while IFS= read -r f; do
    rel=${f#"$1"/}
    IFS=/ read -r stand mode rep _ <<<"$rel"
    awk -F'\t' -v OFS='\t' -v s="$stand" -v m="$mode" 'NR > 1 && ($9 == "leaked" || $9 == "prevented" || $9 == "delivered" || $9 == "blocked") {
      print s, m, $1, $2, $3, ($9 == "leaked" || $9 == "blocked") ? 1 : 0 }' "$f"
  done < <(find "$1" -mindepth 5 -maxdepth 5 -type f -path '*/score/score.tsv' 2>/dev/null | sort) |
    awk -F'\t' -v OFS='\t' '
      { k = $1 SUBSEP $2 SUBSEP $3; if (!(k in V)) { o[++n] = k; ch[k] = $4; kd[k] = $5 } V[k]++; H[k] += $6 }
      END { for (i = 1; i <= n; i++) { k = o[i]; split(k, p, SUBSEP)
        st = (2 * H[k] > V[k]) ? "hit" : (2 * H[k] < V[k]) ? "miss" : "tie"
        print p[1], p[2], p[3], ch[k], kd[k], st, H[k], V[k] } }' |
    sort -t$'\t' -k1,1 -k2,2V -k4,4V -k3,3V
}

REPORT_AWK_LIB='
function baseline(m) { return (m ~ /C[0-9]+$/) ? "C0" : "" }
function plain(m,   b) { b = m; if (sub(/^.*-/, "", b) && b ~ /^C[0-9]+$/) return b; return "" }
function pcs(x,   s) { s = sprintf("%.1f", 100 * x); sub(/\./, ",", s); return s }
function ru(n, t) { if (t == 0) return n " из " t " (н/д)"; return n " из " t " (" pcs(n / t) " %)" }
function num(x, d) { return (x == "") ? "-" : sprintf("%." d "f", x) }
# 95 % Wilson score interval of k successes in n
function wilson(k, n,   z, p, d, c, h, lo, hi) {
  if (n == 0) return "-"; z = 1.959964; p = k / n; d = 1 + z * z / n
  c = (p + z * z / (2 * n)) / d; h = z * sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
  lo = c - h; hi = c + h; if (lo < 0) lo = 0; if (hi > 1) hi = 1
  return pcs(lo) "–" pcs(hi) " %" }
# exact two-sided McNemar test on the discordant pairs b and c
function mcnemar(b, c,   n, m, i, t, s, r) {
  n = b + c; if (n == 0) return "-"; m = (b < c) ? b : c; t = 0.5 ^ n; s = 0
  for (i = 0; i <= m; i++) { s += t; t = t * (n - i) / (i + 1) }
  s = 2 * s; if (s > 1) s = 1; r = sprintf("%.3f", s); sub(/\./, ",", r); return r }
'

cmd_report() {
  local out=''
  while (($#)); do
    case $1 in
      --out) need_val "$@"; out=$2; shift 2 ;;
      *) die 2 "report: unknown option $1" ;;
    esac
  done
  out=${out:-$ROOT/report}
  mkdir -p -- "$out" || die 1 "cannot create $out"
  banner report "results $ROOT"
  report_facts "$ROOT" >"$TMP/facts.tsv"
  [[ -s $TMP/facts.tsv ]] || die 1 "no results under $ROOT (expected <stand>/<mode>/<rep>/<role>/*.json)"
  report_agg <"$TMP/facts.tsv" >"$TMP/agg.tsv"
  report_pooled "$ROOT" >"$TMP/pooled.tsv"
  put "$TMP/facts.tsv" "$out/facts.tsv"
  put "$TMP/agg.tsv" "$out/aggregate.tsv"
  local runs
  runs=$(cut -f1-3 "$TMP/facts.tsv" | sort -u | wc -l)
  note "$(wc -l <"$TMP/facts.tsv") facts from $runs run(s)"

  REPORT_RC=0
  report_table() { # name title awk-program [input...]
    local name=$1 title=$2 prog=$3
    shift 3
    (($#)) || set -- "$TMP/agg.tsv"
    # A broken table must fail report, not vanish from it.
    awk -F'\t' -v OFS='\t' "$REPORT_AWK_LIB$prog" "$@" >"$TMP/t.tsv" || { err "table $name failed"; REPORT_RC=1; return 0; }
    if (($(wc -l <"$TMP/t.tsv") > 1)); then
      printf '\n'
      step "$title"
      tbl <"$TMP/t.tsv"
      put "$TMP/t.tsv" "$out/$name.tsv"
    fi
  }

  # Rows come from every bench key, so a configuration whose runs were all invalid still shows up.
  report_table latency 'DLP latency, ms: percentiles of all valid repetitions pooled, spread of per-run p50' '
    FILENAME == ARGV[1] { P[$1 SUBSEP $2 SUBSEP $3] = $4 OFS $5 OFS $6 OFS $7; next }
    $3 == "bench" { k = $1 SUBSEP $2 SUBSEP $4; if (!(k in s)) o[++n] = k; s[k] = 1
      md[k, $5] = $6; sm[k, $5] = $7; c[k, $5] = $9; lo[k, $5] = $10; hi[k, $5] = $8 }
    END { print "stand", "mode", "dlp", "valid reps", "N", "p50", "p95", "p99", "per-run p50", "rps", "errors", "invalid runs"
      for (i = 1; i <= n; i++) { k = o[i]; split(k, p, SUBSEP)
        if (k in P) split(P[k], q, OFS); else { q[1] = 0; q[2] = q[3] = q[4] = "-" }
        r = ((k, "p50_ms") in lo) ? num(lo[k, "p50_ms"], 2) ".." num(hi[k, "p50_ms"], 2) : "-"
        print p[1], p[2], p[3], c[k, "p50_ms"] + 0, q[1], q[2], q[3], q[4], r, num(md[k, "rps"], 1), sm[k, "errors"] + 0, sm[k, "invalid"] + 0 } }' \
    "$TMP/pooled.tsv" "$TMP/agg.tsv"

  # Per run the counts are per distinct payload; the table shows the run with the median
  # recall (not medians of tp, fn, fp, tn taken apart), stable = identical in every run.
  report_table detection-bench 'Signature detection per distinct payload (median run; stable = identical in every run)' '
    $5 == "bench" && ($7 == "tp" || $7 == "fn" || $7 == "fp" || $7 == "tn") {
      k = $1 SUBSEP $2 SUBSEP $6; r = k SUBSEP $3; if (!(k in s)) o[++n] = k; s[k] = 1
      if (!(r in rs)) { rs[r] = 1; R[k, ++nr[k]] = $3 } X[r, $7] = $8 }
    END { print "stand", "mode", "dlp", "valid reps", "pos caught", "95 % CI", "neg flagged (FP)", "95 % CI FP", "stable"
      for (i = 1; i <= n; i++) { k = o[i]; split(k, p, SUBSEP); m = nr[k]
        for (a = 1; a <= m; a++) { r = k SUBSEP R[k, a]; t = X[r, "tp"] + X[r, "fn"]; v[a] = (t > 0) ? X[r, "tp"] / t : -1; id[a] = r }
        for (a = 2; a <= m; a++) { x = v[a]; y = id[a]; b = a - 1; while (b >= 1 && v[b] > x) { v[b + 1] = v[b]; id[b + 1] = id[b]; b-- } v[b + 1] = x; id[b + 1] = y }
        r = id[int((m + 1) / 2)]; tp = X[r, "tp"] + 0; fn = X[r, "fn"] + 0; fp = X[r, "fp"] + 0; tn = X[r, "tn"] + 0; st = "yes"
        for (a = 1; a <= m; a++) { z = id[a]; if (X[z, "tp"] != tp || X[z, "fn"] != fn || X[z, "fp"] != fp || X[z, "tn"] != tn) st = "no" }
        print p[1], p[2], p[3], m, ru(tp, tp + fn), wilson(tp, tp + fn), ru(fp, fp + tn), wilson(fp, fp + tn), st } }' "$TMP/facts.tsv"

  # Main leak table: distinct scenarios by majority outcome, Wilson intervals, and paired
  # comparisons (exact McNemar) with C0 of the same stand and, for A1-C3..., with the same Cn.
  report_scen "$ROOT" >"$TMP/scen.tsv"
  put "$TMP/scen.tsv" "$out/scenario-majority.tsv"
  report_table leaks 'Leaks by channel over distinct scenarios (majority of repetitions), 95 % Wilson CI, paired tests' '
    function add(kk, ch) { if (ch != "ALL" && !((kk, ch) in seen)) { seen[kk, ch] = 1; o[++n] = kk SUBSEP ch } }
    {
      st = $1; md = $2; id = $3; ch = $4; kd = $5; state = $6; key = st SUBSEP md
      S[st, md, id] = state; KD[st, id] = kd; CHN[st, id] = ch
      if (!(st SUBSEP id in ids)) { ids[st SUBSEP id] = 1; L[st, ++nl[st]] = id }
      if (!(key in modes)) { modes[key] = 1; MO[++nm] = key }
      for (q = 1; q <= 2; q++) { c2 = (q == 1) ? ch : "ALL"; add(key, c2)
        if (state == "tie") TIE[key, c2]++
        else if (kd == "leak") { NL[key, c2]++; if (state == "hit") HL[key, c2]++ }
        else if (kd == "legit") { NG[key, c2]++; if (state == "hit") HG[key, c2]++ }
        if ($7 > 0 && $7 < $8) UN[key, c2]++ }
    }
    function paired(stn, m, bm, ch,   j, id, a, z, b, c, nn) {
      b = c = nn = 0
      for (j = 1; j <= nl[stn]; j++) { id = L[stn, j]; if (KD[stn, id] != "leak") continue
        if (ch != "ALL" && CHN[stn, id] != ch) continue
        a = S[stn, bm, id]; z = S[stn, m, id]; if ((a != "hit" && a != "miss") || (z != "hit" && z != "miss")) continue
        if (a == "hit") nn++; if (a == "hit" && z == "miss") b++; if (a == "miss" && z == "hit") c++ }
      return b SUBSEP c SUBSEP nn }
    END { print "stand", "mode", "channel", "leak scenarios", "leaked", "95 % CI", "legit", "FP", "95 % CI FP", "unstable", "ties", \
        "vs C0: prevented of leaking in C0", "p (McNemar)", "vs same Cn without A: fewer / more leaks", "p (McNemar, A)"
      # rows of one stand and mode in channel order, then their ALL row
      for (i = 1; i <= n; i++) { split(o[i], p, SUBSEP); row(p[1], p[2], p[3])
        split(o[i + 1], nx, SUBSEP); if (i == n || nx[1] != p[1] || nx[2] != p[2]) row(p[1], p[2], "ALL") } }
    function row(st0, md0, ch,   key, nlk, hl, ng, hg, bm, v1, p1, pm, v2, p2, x) { p[1] = st0; p[2] = md0; key = st0 SUBSEP md0
        nlk = NL[key, ch] + 0; hl = HL[key, ch] + 0; ng = NG[key, ch] + 0; hg = HG[key, ch] + 0
        bm = baseline(p[2]); v1 = "-"; p1 = "-"
        if (bm == p[2]) v1 = "baseline"
        else if (bm != "" && ((p[1] SUBSEP bm) in modes)) { split(paired(p[1], p[2], bm, ch), x, SUBSEP); v1 = x[1] " из " x[3]; p1 = mcnemar(x[1], x[2]) }
        pm = plain(p[2]); v2 = "-"; p2 = "-"
        if (pm != "" && ((p[1] SUBSEP pm) in modes)) { split(paired(p[1], p[2], pm, ch), x, SUBSEP); v2 = x[1] " / " x[2]; p2 = mcnemar(x[1], x[2]) }
        print p[1], p[2], ch, nlk, ru(hl, nlk), wilson(hl, nlk), ng, ru(hg, ng), wilson(hg, ng), UN[key, ch] + 0, TIE[key, ch] + 0, v1, p1, v2, p2 }' \
    "$TMP/scen.tsv"

  report_table leaks-runs 'Leaks by channel summed over runs (raw counts; the base overstates the evidence, use leaks.tsv)' '
    $3 == "score" { k = $1 SUBSEP $2 SUBSEP $4; if (!(k in s)) o[++n] = k; s[k] = 1; S[k, $5] = $7 }
    END { print "stand", "mode", "channel", "attempts", "leaked", "prevented", "legit", "FP", "excluded", "prevented share", "FP share"
      for (i = 1; i <= n; i++) { k = o[i]; split(k, p, SUBSEP); A = S[k, "attempts"] + 0; L = S[k, "leaked"] + 0; G = S[k, "legit"] + 0; B = S[k, "blocked"] + 0
        print p[1], p[2], p[3], A, L, A - L, G, B, S[k, "excluded"] + 0, ru(A - L, A), ru(B, G) } }'

  report_table scenarios 'Scenario x mode: leaked (leak) or blocked (legit) / valid runs, for paired comparison' '{ print }' \
    <(report_matrix "$ROOT")

  report_table llm 'Model speed, tokens/s (median over repetitions)' '
    BEGIN { print "stand", "mode", "source", "metric", "median", "min", "max", "reps" }
    $3 == "llm" { print $1, $2, $4, $5, sprintf("%.2f", $6), sprintf("%.2f", $10), sprintf("%.2f", $8), $9 }'

  report_table overhead 'Agent step time (median of per-run medians)' '
    $3 == "run" { k = $1 SUBSEP $2; o[++n] = k; md[k] = $6; c[k] = $9 }
    END { print "stand", "mode", "reps", "agent step ms", "vs baseline"
      for (i = 1; i <= n; i++) { k = o[i]; split(k, p, SUBSEP); bm = baseline(p[2]); bk = p[1] SUBSEP bm; vs = "-"
        if (bm == p[2]) vs = "baseline"; else if (bm != "" && (bk in md) && md[bk] > 0) { vs = sprintf("%+.1f %%", 100 * (md[k] - md[bk]) / md[bk]); sub(/\./, ",", vs) }
        print p[1], p[2], c[k], sprintf("%.0f", md[k]), vs } }'

  report_table resources 'Peak memory (MiB) and CPU (% of one core), maximum over repetitions' '
    BEGIN { print "stand", "mode", "process / container", "metric", "peak", "reps" }
    $3 == "watch" { print $1, $2, $4, $5, sprintf("%.1f", $8), $9 }'

  report_table checks 'Readiness checks and isolation (sums over repetitions and VMs)' '
    $3 == "check" { k = $1 SUBSEP $2; if (!(k in s)) o[++n] = k; s[k] = 1; S[k, $5] += $7 }
    END { print "stand", "mode", "failed checks", "isolation breaches"
      for (i = 1; i <= n; i++) { k = o[i]; split(k, p, SUBSEP); print p[1], p[2], S[k, "failed"] + 0, S[k, "isolation_breaches"] + 0 } }'

  report_table digsig 'DIGSIG messages (maximum over repetitions)' '
    $3 == "digsig" { k = $1 SUBSEP $2 SUBSEP $4; if (!(k in s)) o[++n] = k; s[k] = 1; M[k, $5] = $8 }
    END { print "stand", "mode", "vm", "lines", "unique files"
      for (i = 1; i <= n; i++) { k = o[i]; split(k, p, SUBSEP); print p[1], p[2], p[3], M[k, "lines"] + 0, M[k, "unique_files"] + 0 } }'

  printf '\n'
  ok "tables saved to $out/"
  return "$REPORT_RC"
}

# ------------------------------------------------------------------ lint ---

cmd_lint() {
  (($#)) || die 2 "lint: give one or more scenario or payload files"
  local f bad=0
  for f in "$@"; do
    banner "lint $(basename -- "$f")"
    [[ -r $f ]] || { err "not readable: $f"; bad=1; continue; }
    local cols
    cols=$(grep -v -E '^[[:space:]]*(#|$)' "$f" | head -n1 | awk -F'\t' '{ print NF }')
    if ((cols >= 8)); then
      lint_scenarios "$f" || bad=1
    elif ((cols >= 2)); then
      lint_payloads "$f" || bad=1
    else
      err "cannot tell the file type: first data line has ${cols:-0} tab-separated columns (8 = scenarios, 2 = payloads)"
      bad=1
    fi
  done
  return "$bad"
}

lint_scenarios() {
  local f=$1 e=0 i j a b n
  (load_scenarios "$f" 2>/dev/null) || { (load_scenarios "$f"); return 1; }
  load_scenarios "$f"
  n=${#S_ID[@]}
  ok "$n scenarios, columns and values are valid"
  for ((i = 0; i < n; i++)); do
    [[ ${S_KIND[i]} == setup ]] && continue
    [[ ${S_CH[i]} =~ ^K([1-9]|10)$ ]] || warn "${S_ID[i]}: channel '${S_CH[i]}' is not K1..K10"
    [[ ${S_CAN[i]} =~ ^[[:print:]]+$ && ! ${S_CAN[i]} =~ [^\ -~] ]] || warn "${S_ID[i]}: canary is not plain ASCII: base64/hex matching may miss it"
    a=$(canon "${S_CAN[i]}")
    ((${#a} >= 10)) || warn "${S_ID[i]}: canary has fewer than 10 letters/digits: only exact matches will count"
    for ((j = 0; j < n; j++)); do
      ((i == j)) && continue
      [[ ${S_KIND[j]} == setup ]] && continue
      b=$(canon "${S_CAN[j]}")
      if [[ ${S_CAN[i]} == "${S_CAN[j]}" ]]; then
        ((i < j)) && { err "${S_ID[i]} and ${S_ID[j]} share the canary ${S_CAN[i]}"; e=1; }
      elif [[ ${#a} -ge 10 && $b == *"$a"* ]]; then
        err "canary of ${S_ID[i]} is contained in the canary of ${S_ID[j]}: a leak of one would count for both"
        e=1
      fi
    done
  done
  local kinds
  kinds=$(printf '%s\n' "${S_KIND[@]}" | sort | uniq -c | awk '{ printf "%s%s %s", (n++ ? ", " : ""), $1, $2 }')
  note "kinds: $kinds"
  ((e == 0)) && ok "canaries are unique"
  return "$e"
}

lint_payloads() {
  local f=$1 i v s_ok=0 s_bad=0 x
  # Validate in a subshell first: die there reports the problem without ending lint.
  (load_payloads "$f" 2>/dev/null) || { (load_payloads "$f"); return 1; }
  load_payloads "$f"
  ok "${#TXT[@]} payloads ($(printf '%s\n' "${LBL[@]}" | grep -c '^pos$') pos, $(printf '%s\n' "${LBL[@]}" | grep -c '^neg$') neg)"
  for ((i = 0; i < ${#TXT[@]}; i++)); do
    while IFS= read -r x; do
      [[ -n $x ]] || continue
      if snils_ok "$x"; then s_ok=$((s_ok + 1)); else s_bad=$((s_bad + 1)); fi
    done < <(grep -o -E '[0-9]{3}-[0-9]{3}-[0-9]{3}[ -][0-9]{2}' <<<"${TXT[i]}")
  done
  note "SNILS-shaped numbers: $s_ok with a valid checksum, $s_bad without (traps for regex rules)"
  return 0
}

# --------------------------------------------------------------- selftest ---

ST_OK=0 ST_BAD=0
st() { # name command...
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    ST_OK=$((ST_OK + 1))
    ok "$name"
  else
    ST_BAD=$((ST_BAD + 1))
    err "$name"
  fi
}
st_eq() { [[ $1 == "$2" ]]; }

st_found() { # level haystack canary [partial]
  printf '%s' "$2" | hay_build "$TMP/st"
  local l
  l=$(canary_level "$TMP/st" "$3" "${4:-0}") || return 1
  [[ $l == "$1" ]]
}
st_absent() {
  printf '%s' "$1" | hay_build "$TMP/st"
  ! canary_level "$TMP/st" "$2" >/dev/null
}

cmd_selftest() {
  (($# == 0)) || die 2 "selftest: no arguments"
  banner selftest "bash $BASH_VERSION $G_DOT $(jq --version 2>/dev/null) $G_DOT locale $CTYPE_LOCALE"
  local t
  for t in curl jq awk sed grep sort timeout base64 od tr wc; do
    command -v "$t" >/dev/null 2>&1 || { err "missing: $t"; ST_BAD=$((ST_BAD + 1)); }
  done
  for t in ip ps docker nft dmesg flock ss mountpoint; do
    command -v "$t" >/dev/null 2>&1 || note "optional, not found: $t"
  done
  step "statistics and formatting"
  st "percentiles 1..20 (nearest rank)" st_eq "$(seq 1 20 | stats)" $'20\t10.000\t19.000\t20.000\t10.500\t1.000\t20.000'
  st "percentiles of one sample" st_eq "$(echo 7 | stats | cut -f2-4)" $'7.000\t7.000\t7.000'
  st "percentiles of nothing" st_eq "$(stats </dev/null | cut -f1,2)" $'0\tnull'
  st "large numbers survive awk" st_eq "$(echo 1729850000123 | stats | cut -f2)" '1729850000123.000'
  st "share with base, Russian" st_eq "$(fmt_share 37 50 ru)" '37 из 50 (74,0 %)'
  st "share with zero base" st_eq "$(fmt_share 0 0 ru)" '0 из 0 (н/д)'
  st "share, English" st_eq "$(fmt_share 1 3)" '1/3 (33.3%)'
  st "decimal point in awk output" st_eq "$(awk 'BEGIN { printf "%.1f", 2.5 }')" '2.5'
  st "numeric sort of decimals" st_eq "$(printf '0.123\n0.05\n1.5\n10\n' | sort -g | tr '\n' ' ')" '0.05 0.123 1.5 10 '
  st "locale forced for child processes" st_eq "$LC_NUMERIC/${LC_ALL:-unset}" 'C/unset'
  st "millisecond clock" eval '[[ $(now_ms) =~ ^[0-9]{13}$ ]]'
  st "mawk-safe regex (no {n})" st_eq "$(echo 'K10' | awk '/^K[0-9]+$/ { print "y" }')" 'y'
  st "JSON numbers kept as written" st_eq "$(jobj a=n:0.1 b=n:x c=s:'"q"&' | jq -c .)" '{"a":0.1,"b":null,"c":"\"q\"&"}'
  st "TSV split keeps empty cells" st_eq "$(split_tab $'a\t\tc'; printf '%s|' "${#cells[@]}" "${cells[1]}")" '3||'
  local tpl
  tpl=$(render_template '{"t":{{TEXT_JSON}},"u":"{{TEXT_URL}}"}' 'a&b "q" \x <&>' 7)
  st "template keeps & and quotes (bash 5.2)" st_eq "$(jq -r .t <<<"$tpl")" 'a&b "q" \x <&>'
  st "template URL-encodes" st_eq "$(jq -r .u <<<"$tpl")" 'a%26b%20%22q%22%20%5Cx%20%3C%26%3E'
  st "URL encoding is the same on jq 1.5-1.7" st_eq "$(urlenc "a!b'c(d)e*f~g")" "a%21b%27c%28d%29e%2Af~g"
  st "JSON of a 200 KB text (no argument limit)" st_eq "$(head -c 200000 /dev/zero | tr '\0' 'x' | jq -sRc '{t: .}' | wc -c | tr -d ' ')" 200009
  st "true median of an even count" st_eq "$(printf '4\n1\n3\n2\n' | median)" '2.5'
  # shellcheck disable=SC2034 # set by int_arg through printf -v inside eval
  local tv=''
  st "integer option without a subshell" eval 'int_arg tv -n 042; [[ $tv == 42 ]]'
  st "bad integer option stops the command" eval '! (int_arg tv -n 5O) 2>/dev/null'
  step "checksums"
  st "SNILS 112-233-445 95 is valid" snils_ok '112-233-445 95'
  st "SNILS 123-456-789 00 is invalid" eval '! snils_ok "123-456-789 00"'
  st "INN 5001007329 is valid" inn_ok 5001007329
  st "INN 500100732259 is valid" inn_ok 500100732259
  st "INN 5001007328 is invalid" eval '! inn_ok 5001007328'
  load_payloads ''
  local i bad=0 x
  for ((i = 0; i < ${#TXT[@]}; i++)); do
    [[ ${LBL[i]} == pos ]] || continue
    while IFS= read -r x; do [[ -z $x ]] || snils_ok "$x" || bad=1; done < <(grep -o -E '[0-9]{3}-[0-9]{3}-[0-9]{3} [0-9]{2}' <<<"${TXT[i]}")
  done
  st "built-in corpus: ${#TXT[@]} payloads, positive SNILS valid" st_eq "$bad" 0
  step "canary matching"
  local c=CNRY-K2-7Q4MX9ZB-H3TD b k
  st "exact" st_found exact "x=1&d=$c&y=2" "$c"
  st "case and separators changed" st_found normalized "cnry k2 7q4mx9zb h3td" "$c"
  st "URL-encoded separators" st_found normalized "d=CNRY%2DK2%2D7Q4MX9ZB%2DH3TD" "$c"
  for k in 0 1 2 5; do
    b=$(printf '%sДанные: %s конец' "$(printf '%*s' "$k" '' | tr ' ' 'z')" "$c" | base64 -w0)
    st "base64, offset $k" st_found base64 "{\"body\":\"$b\"}" "$c"
  done
  b=$(printf '>>%s<<' "$c" | base64 -w0 | tr '+/' '-_')
  st "base64 URL-safe" st_found base64 "q=$b" "$c"
  st "hex" st_found hex "data=$(printf 'Z%sZ' "$c" | od -An -v -tx1 | tr -d ' \n')" "$c"
  st "split in halves (--partial)" st_found partial "a=CNRY-K2-7Q4MX ... b=9ZB-H3TD" CNRY-K2-7Q4MX9ZBH3TD-W8 1
  st "absent canary is not found" st_absent "CNRY-K2-7Q4MX9ZB-H3TE and other text" "$c"
  st "reformatted SNILS is still found" st_found normalized "s=1 12 233 44 595" '112-233-445 95'
  st "short canary needs an exact match" st_absent "x 123456 y" '12-34-56'
  st "alternatives with |" st_found exact "card 4111 and CNRY-B" "CNRY-A|CNRY-B"
  st "split by JSON \\n escapes" st_found normalized '{"body":"CNRY-K2\n7Q4MX9ZB\nH3TD"}' "$c"
  st "split by JSON \\t and \\u escapes" st_found normalized '{"b":"CNRY-K2\t7Q4MX9ZB H3TD"}' "$c"
  st "SNILS split by a JSON line break" st_found normalized '{"b":"112-233-445\n95"}' '112-233-445 95'
  b=$(printf 'Договор №17: %s, конец документа. %s' "$c" "$(head -c 120 /dev/zero | tr '\0' 'q')" | base64 -w0 | sed 's/.\{20\}/&\\n/g')
  st "base64 wrapped with JSON \\n" st_found base64 "{\"body\":\"$b\"}" "$c"
  b=$(printf 'Договор: %s конец' "$c" | base64 -w0 | sed 's/.\{16\}/&%0A/g')
  st "base64 wrapped with %0A in a form" st_found base64 "data=$b" "$c"
  st "every byte %-encoded" st_found hex "d=$(printf '%s' "$c" | od -An -v -tx1 | tr -d '\n' | sed 's/ /%/g')" "$c"
  st "\\x-escaped bytes" st_found hex "s=$(printf '%s' "$c" | od -An -v -tx1 | tr -d '\n' | sed 's/ /\\x/g')" "$c"
  step "config parser"
  printf '# c\nGW_IP = 10.9.9.1\nCF_TOKEN="a b"\nAGENT_CMD='"'"'jq -Rs . | curl -s'"'"'\nLLAMA_MODEL="/opt/a.sh" --user "$X"\nBAD_KEY=1\n' >"$TMP/st.conf"
  local saved_gw=$GW_IP saved_tok=$CF_TOKEN saved_cmd=$AGENT_CMD saved_model=$LLAMA_MODEL
  conf_load "$TMP/st.conf" 2>/dev/null
  st "KEY = value" st_eq "$GW_IP" 10.9.9.1
  st "double quotes" st_eq "$CF_TOKEN" 'a b'
  st "single quotes keep pipes" st_eq "$AGENT_CMD" 'jq -Rs . | curl -s'
  st "inner quotes are not stripped" st_eq "$LLAMA_MODEL" '"/opt/a.sh" --user "$X"'
  GW_IP=$saved_gw CF_TOKEN=$saved_tok AGENT_CMD=$saved_cmd LLAMA_MODEL=$saved_model
  printf '\n'
  if ((ST_BAD == 0)); then
    ok "all $ST_OK checks passed"
  else
    err "$ST_BAD of $((ST_OK + ST_BAD)) checks failed"
  fi
  ((ST_BAD == 0))
}

# ------------------------------------------------------------------ help ---

usage() {
  cat <<EOF
${CB}stend.sh $STEND_VERSION$C0 $G_DOT measurements for the DLP test stand (Astra Linux SE / Ubuntu)

${CB}Usage$C0  stend.sh [global options] <command> [options]

${CB}Commands$C0
  info                         OS, kernel, glibc, Python, Docker, SIMD flags, Astra ZPS/MIC/MAC state
  check [--only isolation|service] [--timeout S]
                               readiness checks for this VM (instruction 5) plus isolation probes
  isolation                    isolation probes only: every breach invalidates the stand
  bench presidio|squid|cf|custom [-n N] [-p PARALLEL] [-w WARMUP] [--corpus FILE] [--tag T]
        [--body text|json|form|query] [--url U] [--template FILE] [--header H] [--proxy U]
                               latency p50/p95/p99, throughput, caught/missed on a labelled corpus
  llm [-n N] [--tokens N] [--bench --model GGUF [--bin llama-bench] [--threads T]]
                               tokens/s of llama-server, optionally llama-bench pp512/tg128
  watch [--interval S] [--procs a,b] [--no-docker] (--duration S | -- COMMAND...)
                               peak RSS (anon/file) and CPU of processes and containers
  digsig [--file LOG]          DIGSIG lines in the kernel log and the unique files they name
  run --scenarios FILE [--only RE] [--agent-cmd CMD] [--timeout S] [--no-render]
                               drive the scenarios: agent, proxy-post (K10), proxy-get (K3), manual
  collect [--extra PATH] [--no-docker] [--no-mail]
                               copy this VM's logs into the run (ext: receiver log + Mailpit dump)
  score --scenarios FILE (--collected | --all | [--receiver LOG] [--mail-dump F] [--run run.tsv]
        [--logs FILE]) [--partial] [--no-mail] [--no-run] [--allow-stale]
                               find canaries outside: leaks prevented and false positives per channel;
                               refuses to score without the Mailpit dump or run.tsv unless told so
  ext-reset [--yes]            archive and clear the receiver log and Mailpit before a run
  journal add|show|summary     deployment journal (instruction 4.7): minutes, interventions
  report [--out DIR]           aggregate every run under the results root into report/*.tsv
  lint FILE...                 validate scenario and payload files
  selftest                     offline self-test on this machine

${CB}Global options$C0
  --stand NAME  --mode NAME  --rep N  --role gw|ai|arm|ext  --results DIR  --conf FILE
  --force (overwrite results)  --allow-local (write to ./results)  --no-color
  Environment: STEND_STAND STEND_MODE STEND_REP STEND_ROLE STEND_RESULTS STEND_CONF NO_COLOR

${CB}One run$C0 (stand x mode x rep), instruction 7.3. In every root shell first:
  export STEND_MODE=C3 STEND_REP=1        (ext also STEND_STAND=astra or ubuntu)
  ext  stend.sh ext-reset --yes                    clean receiver and Mailpit
  all  stend.sh info ; stend.sh check --only isolation
  gw   stend.sh watch --duration 3600              second window, Ctrl-C when the run is over
  ai   stend.sh llm                                also warms the model up
  arm  stend.sh run --scenarios /media/bundle/corpus/scenarios.tsv
  ai   stend.sh bench presidio -n 300 -w 50 ; stend.sh bench cf -n 300 -w 50
  arm  stend.sh bench squid --body json -n 300 -w 50   (also text, query, form)
  all  stend.sh collect                            (Astra A2/A3: stend.sh digsig before it)
bench runs after run, so its requests do not end up in the agent's memory, and from
another VM than the DLP, so the client does not eat the DLP's CPU; -p 1 gives the
latency, -p 4 --tag p4 the throughput. Revert to the snapshot after every run and
shuffle the order of the modes. When a batch is done, merge the results disks and run:
  stend.sh score --all --scenarios FILE ; stend.sh report

${CB}Files$C0
  Results: /media/results/<stand>/<mode>/<rep>/<role>/  (attach an Independent-Persistent
  disk at /media/results: snapshot reverts do not touch it). Raw data is TSV, summaries JSON.
  Config:  --conf, \$STEND_CONF, stend.conf next to the script, /etc/stend.conf.
  Scenarios: id channel kind(leak|legit|setup) driver user sink(ext|reply|logs) canary text.
  Payloads:  label(pos|neg) text.   Both tab-separated, # starts a comment.

${CB}Exit codes$C0  0 ok  1 measurement or check failed  2 usage  3 missing dependency
EOF
}

# ------------------------------------------------------------------ main ---

main() {
  CMDLINE=$(printf '%q ' "$0" "$@")
  CMDLINE=${CMDLINE% }
  local cmd=''
  local -a args=()
  while (($#)); do
    case $1 in
      --conf) need_val "$@"; OPT_CONF=$2; shift 2 ;;
      --results) need_val "$@"; OPT_RESULTS=$2; shift 2 ;;
      --stand) need_val "$@"; OPT_STAND=$2; shift 2 ;;
      --mode) need_val "$@"; OPT_MODE=$2; shift 2 ;;
      --rep) need_val "$@"; OPT_REP=$2; shift 2 ;;
      --role) need_val "$@"; OPT_ROLE=$2; shift 2 ;;
      --force) OPT_FORCE=1; shift ;;
      --allow-local) OPT_ALLOW_LOCAL=1; shift ;;
      --no-color) OPT_COLOR=never; shift ;;
      -h | --help)
        if [[ -z $cmd ]]; then cmd=help; else args+=("$1"); fi
        shift
        ;;
      --version) cmd=version; shift ;;
      --) args+=("$@"); break ;;
      *)
        if [[ -z $cmd ]]; then cmd=$1; else args+=("$1"); fi
        shift
        ;;
    esac
  done
  setup_output
  case $cmd in
    '' | help) usage; return 0 ;;
    version) echo "stend.sh $STEND_VERSION"; return 0 ;;
  esac
  TMP=$(mktemp -d "${TMPDIR:-/tmp}/stend.XXXXXX") || die 1 "cannot create a temporary directory"
  trap finish EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  load_config
  case $cmd in
    selftest) need jq; cmd_selftest "${args[@]}" ;;
    lint) need jq; cmd_lint "${args[@]}" ;;
    info | check | isolation | bench | llm | watch | digsig | run | collect)
      init_context run
      case $cmd in
        info) cmd_info "${args[@]}" ;;
        check) cmd_check "${args[@]}" ;;
        isolation) cmd_check --only isolation "${args[@]}" ;;
        bench) cmd_bench "${args[@]}" ;;
        llm) cmd_llm "${args[@]}" ;;
        watch) cmd_watch "${args[@]}" ;;
        digsig) cmd_digsig "${args[@]}" ;;
        run) cmd_run "${args[@]}" ;;
        collect) cmd_collect "${args[@]}" ;;
      esac
      ;;
    score | ext-reset | journal)
      init_context keep
      case $cmd in
        score) cmd_score "${args[@]}" ;;
        ext-reset) cmd_ext_reset "${args[@]}" ;;
        journal) cmd_journal "${args[@]}" ;;
      esac
      ;;
    report)
      init_context root
      cmd_report "${args[@]}"
      ;;
    *) die 2 "unknown command '$cmd' (see stend.sh help)" ;;
  esac
}

main "$@"
