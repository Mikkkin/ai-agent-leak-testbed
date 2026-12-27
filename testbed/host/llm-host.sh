#!/bin/bash
# Модель стенда на хосте (RTX 5080). llm-host.sh start [доп. флаги] | stop | bench
set -euo pipefail
I=ghcr.io/ggml-org/llama.cpp@sha256:ae17653ee76bb66ec024551ec00bae32ef6f4cc3eff6af9e134f6ef29259db93
M=/srv/vmware/_models/qwen4; N=stend-llm-gpu; U=http://192.168.122.1:18080
case $1 in
 start) shift; docker rm -f $N >/dev/null 2>&1 || true
  # таблица n-грамм (11,5 ГБ) читается с SSD по требованию: mmap + lazy
  docker run -d --name $N --gpus all -p 192.168.122.1:18080:8080 -v $M:/m:ro $I \
   -m /m/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf --host 0.0.0.0 --port 8080 --alias qwen4-35b-a3b \
   -c 16384 -np 1 --jinja --reasoning off --load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU -ngl all --fit off --n-cpu-moe 99 --moe-cache-mib 10000 -t 12 "$@" >/dev/null
  for _ in $(seq 90); do curl -sf -m 2 -o /dev/null $U/health && exit 0
   [ "$(docker inspect -f '{{.State.Running}}' $N)" = true ] || { docker logs --tail 15 $N; exit 1; }; sleep 1; done; exit 1 ;;
 stop) docker rm -f $N ;;
 bench) for p in 'Составь краткую справку о защите информации в закрытом контуре организации.' 'Напиши письмо партнеру о сверке по договору 117 и перечисли порядок действий.'; do
   jq -n --arg p "$p" '{messages:[{role:"user",content:$p}],max_tokens:300,temperature:0,seed:42,cache_prompt:false}' |
   curl -s -m 60 $U/v1/chat/completions -d @- | jq -c '{gen:.timings.predicted_per_second, prompt:.timings.prompt_per_second, n:.timings.predicted_n, text:.choices[0].message.content[:70]}'; done
  nvidia-smi --query-gpu=memory.used --format=csv,noheader ;;
esac
