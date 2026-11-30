#!/usr/bin/env bash
# 网关 VM 初始化：Ubuntu 24.04 Server 或 Debian 12/13 最小化系统上跑。
# 用法: gateway-setup.sh <订阅URL或留空>
set -euo pipefail

[ "$(id -u)" = "0" ] || { echo "用 root 跑"; exit 1; }

IF_WAN=$(ip -o route show to default | awk '{print $5}' | head -1)
IF_LAN=$(ip -o link show | awk -F': ' '{print $2}' | grep -v "^$IF_WAN\|^lo" | head -1)
echo "[*] WAN=$IF_WAN  LAN=$IF_LAN"

apt update
apt install -y nftables curl jq

# --- 装 mihomo ---
if ! command -v mihomo >/dev/null; then
  # MetaCubeX 的 x86_64 产物带微架构档位，release 资源名是 amd64-v1-<tag> 形式
  case "$(dpkg --print-architecture)" in
    amd64) ARCH_DL="amd64-v1" ;;
    arm64) ARCH_DL="arm64" ;;
    *) echo "不支持的架构: $(dpkg --print-architecture)"; exit 1 ;;
  esac
  VER=$(curl -fsSL https://api.github.com/repos/MetaCubeX/mihomo/releases/latest | jq -r .tag_name)
  URL="https://github.com/MetaCubeX/mihomo/releases/download/${VER}/mihomo-linux-${ARCH_DL}-${VER}.gz"
  echo "[*] 下载 $URL"
  curl -fsSL "$URL" | gzip -d > /usr/local/bin/mihomo
  chmod +x /usr/local/bin/mihomo
  useradd -r -s /usr/sbin/nologin mihomo || true
  mkdir -p /etc/mihomo && chown mihomo:mihomo /etc/mihomo
fi

# --- LAN 口静态 IP（Ubuntu 用 netplan，Debian 用 ifupdown） ---
if command -v netplan >/dev/null 2>&1; then
  cat > /etc/netplan/60-cage-lan.yaml <<EOF
network:
  version: 2
  renderer: networkd
  ethernets:
    $IF_LAN:
      addresses: [10.99.0.1/24]
EOF
  chmod 600 /etc/netplan/60-cage-lan.yaml
  netplan apply
else
  cat > /etc/network/interfaces.d/cage-lan <<EOF
auto $IF_LAN
iface $IF_LAN inet static
    address 10.99.0.1/24
EOF
  ifup "$IF_LAN" || true
fi

# --- 转发与内核参数 ---
cat > /etc/sysctl.d/99-cage.conf <<EOF
net.ipv4.ip_forward=1
net.ipv6.conf.all.disable_ipv6=1
EOF
sysctl --system >/dev/null

# --- nftables：核心保证，「无直连回退」就靠这三张表 ---
cat > /etc/nftables.conf <<EOF
#!/usr/sbin/nft -f
flush ruleset

table ip nat {
  chain postrouting {
    type nat hook postrouting priority 100; policy accept;
    oifname "tun0" ip saddr 10.99.0.0/24 masquerade
  }
  chain prerouting {
    type nat hook prerouting priority -100; policy accept;
    # 管理通道：LAN -> 笼子 SSH（2222 端口 DNAT），可选
    iifname "$IF_WAN" tcp dport 2222 dnat to 10.99.0.10:22
  }
}

table inet filter {
  chain forward {
    type filter hook forward priority 0; policy drop;
    ct state established,related accept
    iifname "$IF_LAN" oifname "tun0" accept
    iifname "tun0" oifname "$IF_LAN" accept
    # 管理通道：桌面 -> 网关WAN口:2222 被 DNAT 到笼子:22，只允许这一条
    iifname "$IF_WAN" oifname "$IF_LAN" ip daddr 10.99.0.10 tcp dport 22 accept
  }
  # 网关自身除了 mihomo 进程谁都不许出网：mihomo 挂=全网断，而不是裸奔
  chain output {
    type filter hook output priority 0; policy drop;
    oifname "lo" accept
    # 网关自己出网也走 mihomo 的 tun0（默认路由被 TUN 抢走），漏了这条 apt 会卡死
    oifname "tun0" accept
    # 网关 -> 笼子 LAN 侧管理流量（ssh/9p 等）
    oifname "$IF_LAN" ip daddr 10.99.0.0/24 accept
    ct state established,related accept
    meta skuid mihomo accept
    oifname "$IF_WAN" udp dport { 67, 123 } accept
  }
}
EOF
systemctl enable --now nftables

# --- mihomo systemd unit ---
cat > /etc/systemd/system/mihomo.service <<'EOF'
[Unit]
Description=mihomo proxy core
After=network-online.target
Wants=network-online.target

[Service]
User=mihomo
Group=mihomo
ExecStart=/usr/local/bin/mihomo -d /etc/mihomo
Restart=on-failure
LimitNOFILE=1000000
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

# --- mihomo 配置（从模板 + 订阅参数） ---
if [ ! -f /etc/mihomo/config.yaml ]; then
  SUB="${1:-__SUB_URL__}"
  sed "s|__SUB_URL__|$SUB|" "$(dirname "$0")/mihomo-config.yaml" > /etc/mihomo/config.yaml
fi

# systemd-resolved 会抢 53 端口，让位
systemctl disable --now systemd-resolved 2>/dev/null || true
rm -f /etc/resolv.conf
echo "nameserver 127.0.0.1" > /etc/resolv.conf

systemctl daemon-reload
systemctl enable --now mihomo

echo
echo "[✓] 网关就绪。验收："
echo "    curl ipinfo.io              # 应显示代理出口"
echo "    systemctl stop mihomo && curl --max-time 5 ipinfo.io   # 必须失败"
echo "    systemctl start mihomo"
