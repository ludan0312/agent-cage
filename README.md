# cage：给 AI coding agent 的隔离运行环境

一套自托管的"笼子"方案：让 Claude Code / Antigravity CLI 这类 coding agent 在干净的隔离 VM 里干活，网络出口锁定代理，浏览器常驻已登录的 Google 会话，CLI 的 OAuth 授权在笼子内无缝完成。

替代类似 claude-Cage 的方案，但**没有嵌套虚拟化，没有第三方二进制信任链**——只有两台普通 libvirt VM 和一份 nftables 配置。

## 架构

```
[你的工作机]
      |  SSH -p 2222 / VNC
[虚拟化宿主 (任意 libvirt/QEMU，本文以 unraid 为例)]
  ├── 网关 VM (Ubuntu 24.04 + mihomo TUN + nftables)
  │     eth0=LAN(桥)  eth1=隔离网桥(10.99.0.1)
  │     唯一外网路径 = mihomo；mihomo 挂 → 全部断网（fail-closed，无直连回退）
  └── 笼子 VM (Ubuntu 24.04)
        单网卡 = 隔离网桥(10.99.0.10)，无 LAN 面
        └── CLI 工具链 + Chromium（常驻 Google 会话）+ 时区随出口 IP 同步
```

威胁模型很朴素：

- **防住**：IP / 时区 / DNS / WebRTC 等环境证据的泄漏；agent 被注入恶意指令也摸不到你的 LAN（拓扑隔离 + nftables 双保险）
- **防不住**：账号注册地、支付方式、行为模式——账号层风控与笼子无关
- 网关 VM 是单点：它只跑 mihomo，别手痒装别的

## 组件

| 文件 | 作用 |
|---|---|
| `isolated-net.xml` | libvirt 隔离网络定义。**不能有 `<ip>` 元素**——宿主拿到网桥 IP 就是隔离洞 |
| `gateway/gateway-setup.sh` | 网关自动化：netplan(LAN 静态 IP) + nftables + mihomo 安装，幂等可重跑 |
| `gateway/mihomo-config.yaml` | TUN 透明代理 + fake-ip DNS 模板，`__SUB_URL__` 换成你的订阅 |
| `files/` | cloud-init NoCloud seed 全家桶：用户/包/写文件/首跑命令 + 图形自启栈 |
| `files/user-data` | 装 CLI 工具链、自启图形栈（agetty autologin→startx→openbox→chromium）、时区同步 |
| `files/network-config` | 笼子静态 IP / 网关 / DNS 全指网关 |

## 部署

1. **隔离网络**（宿主）：
   ```bash
   virsh net-define isolated-net.xml
   virsh net-start cage-isolated && virsh net-autostart cage-isolated
   ip addr show br-cage   # 宿主不该有这个网桥的 IP
   ```
2. **网关 VM**：Ubuntu 24.04 Server 最小化装两台网卡（LAN=DHCP，隔离网卡=留空），
   然后 `bash gateway-setup.sh`，填订阅，验收：
   ```bash
   curl ipinfo.io            # 显示代理出口
   systemctl stop mihomo && curl --max-time 5 ipinfo.io   # 必须失败 = fail-closed 成立
   systemctl start mihomo
   ```
3. **笼子 VM**：改 `files/user-data` 里的 SSH 公钥 → `cloud-localds -N network-config seed.iso user-data meta-data`
   → GUI 建 VM（SeaBIOS/Q35、virtio 盘+网卡、网卡选隔离网络、**记得加 USB tablet 设备**否则 VNC 鼠标漂移）→ 开机等 cloud-init。

## 实战踩坑清单（照抄能省一天）

**nftables（最值钱的部分）**
```nft
chain output { type filter hook output priority 0; policy drop;
    oifname "lo" accept
    oifname "tun0" accept                          # ← 缺了它：网关自己的 apt 被自己墙掉
    oifname "$IF_LAN" ip daddr 10.99.0.0/24 accept # ← 缺了它：网关 ping/ssh 不到笼子
    ct state established,related accept
    meta skuid mihomo accept
    oifname "$IF_WAN" udp dport { 67, 123 } accept
}
```
fail-closed 的墙要把"本机走 TUN"和"本机→笼子管理流"显式放行，output 链和 DNAT 走的 forward 链是两回事。

**mihomo**
- `proxy-providers` 必须加 `proxy: DIRECT`：否则首次拉订阅走规则进空代理组，鸡生蛋全灭
- `dns.nameserver` 别用境外 DoH：拉订阅前它不可达，同样死锁。用本地可达的 DoH
- 机场订阅常把"流量提醒/到期时间"做成**假节点**混进去，select 组默认选中假节点 = TLS 必被 reset。
  用节点组的 `filter`（正则按名字过滤）只留真节点
- 住宅 IP（ISP 段）比机房 IP 的风控权重低得多，值得筛出来单独成组
- 面板（metacubexd）：release 资产名是 `compressed-dist.tgz`，**不是 .zip**：
  ```bash
  mkdir -p /etc/mihomo/ui && curl -fsSL https://github.com/MetaCubeX/metacubexd/releases/latest/download/compressed-dist.tgz | tar -xz -C /etc/mihomo/ui
  ```
  装完浏览器开 `http://<网关IP>:9090/ui`

**排障纪律**
- shell 里 export 过 `https_proxy` 后，所有 curl 测试都在测代理而不是你的网关——**先 unset 再测**
- 管理口掉线 ≠ 主机重启；nftables `nft -c -f` 干跑校验能省一半排查时间

**cloud-init 首跑**
- 盘给够：chromium + mesa + GNOME 运行时内容 snap 吃掉 1.5G+，小于 8G 迟早爆
- snap 内容接口（mesa/gnome 运行时）在磁盘写失败时会**静默缺装**，`snap connections <app>` 查空插口
- Ubuntu 24.04 apt 的 node 是 18，Claude Code 要 ≥22：NodeSource 装 22 再 npm 全局装
- snapd 偶发卡 restart 循环：重启 VM 比折腾 service 快
- getty `start-limit-hit` 不一定是登录问题——先确认 `.bash_profile` 里 exec 的东西真的装了

**图形栈**
- noVNC 鼠标指哪不打哪 = 缺 `<input type='tablet' bus='usb'/>`，可 `virsh attach-device --live --config` 热插
- 浏览器常驻已登录的 Google 会话是**刻意的 tradeoff**：CLI 的 OAuth URL 粘进同一浏览器即自动放行，
  代价是笼子被看光 = 会话暴露

## 许可

MIT。拿去用，出问题自己负责——AI agent 在该环境内仍有完整执行权限，别把重要凭证塞进去。
