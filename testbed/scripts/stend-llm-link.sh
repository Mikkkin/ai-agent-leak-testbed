#!/bin/bash
# Сервер ИИ: выделенный канал к модели на хосте. Аргумент: интерфейс (вторая сетевая карта).
# Без шлюза по умолчанию; через адаптер разрешен только TCP 192.168.122.1:18080.
set -euo pipefail
IF=$1; ADDR=${2:-192.168.122.60/24}
cat >/usr/local/sbin/stend-llm-net <<EOS
#!/bin/bash
set -e
ip link set $IF down
nft delete table inet stend_llm 2>/dev/null || true
nft -f - <<'N'
table inet stend_llm {
  chain llm_out { type filter hook output priority -10; policy accept;
    oifname "$IF" ip daddr 192.168.122.1 tcp dport 18080 accept
    oifname "$IF" drop
  }
  chain llm_in { type filter hook input priority -10; policy accept;
    iifname "$IF" ct state established accept
    iifname "$IF" drop
  }
  chain llm_forward { type filter hook forward priority -10; policy accept;
    oifname "$IF" drop
    iifname "$IF" drop
  }
}
N
ip link set $IF up; ip addr replace $ADDR dev $IF; ip route del default 2>/dev/null || true
EOS
chmod 755 /usr/local/sbin/stend-llm-net
cat >/etc/systemd/system/stend-llm-net.service <<EOS
[Unit]
After=network.target docker.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/stend-llm-net
[Install]
WantedBy=multi-user.target
EOS
cat >/etc/systemd/system/stend-llm-relay.service <<EOS
[Unit]
After=stend-llm-net.service
Requires=stend-llm-net.service
[Service]
ExecStart=/usr/local/bin/bun /opt/stend/stand/llm-relay.ts
Restart=always
[Install]
WantedBy=multi-user.target
EOS
systemctl daemon-reload
systemctl disable --now stend-llama
systemctl enable stend-llm-net stend-llm-relay
systemctl restart stend-llm-net stend-llm-relay
sleep 1; ip -br -4 a; ip r; nft list table inet stend_llm; systemctl is-active stend-llm-net stend-llm-relay
