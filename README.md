# tools

![platform](https://img.shields.io/badge/platform-Debian%20%7C%20Ubuntu%20%7C%20Alpine-2ea44f?style=flat-square)
![init](https://img.shields.io/badge/init-systemd%20%7C%20OpenRC-1f6feb?style=flat-square)
![shell](https://img.shields.io/badge/shell-bash-24292f?style=flat-square)

Debian / Ubuntu（systemd）与 Alpine（OpenRC）的 VPS 服务端管理脚本，以 root 运行。

## 安装

```bash
# 代理内核
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/sing-box.sh)     # sing-box
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/xray-core.sh)   # Xray-core
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/mihomo.sh)      # mihomo

# 隧道
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/tsubasa.sh)      # tsubasa

# 运维工具
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/cliproxyapi.sh) # CLIProxyAPI
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/vps.sh)         # VPS 综合管理
```

## 代理内核

| 脚本 | 入站协议 |
| :--- | :--- |
| **sing-box.sh** | SOCKS · WireGuard（endpoint）· VLESS · VMess · Trojan · Shadowsocks · Hysteria2 · TUIC v5 · AnyTLS · Naive · Snell |
| **xray-core.sh** | SOCKS · WireGuard · MASQUE（CONNECT-IP）· VLESS · VMess · Trojan · Shadowsocks · Hysteria2 |
| **mihomo.sh** | SOCKS · Shadowsocks · VMess · VLESS · Trojan · AnyTLS · Snell · Mieru · Sudoku · TrustTunnel · TUIC v5 · Hysteria2 |

**通用功能**：入站管理 · 监听模式 · 出口优先 · 证书（自签 / 导入 / acme.sh）· 服务管理 · 送中检测 · 禁止大陆直连 / BT · 端口跳跃（Hysteria2）· nftables 转发 · 内核更新与回滚 · 卸载内核

> SOCKS、WireGuard、MASQUE 均使用内核原生服务端配置。Xray WireGuard 为单客户端，sing-box 支持多客户端；MASQUE 导出 Xray 客户端出站 JSON，需使用新版 Xray 内核。

离线测试（需要 Bash、jq、OpenSSL；不安装、不改系统服务）：

```bash
bash tests/test-inbounds.sh
bash tests/test-tunnels.sh
```

## 隧道

| 脚本 | 功能 |
| :--- | :--- |
| **tsubasa.sh** | 抗丢包 UDP 隧道：服务端（yamabiko / VPN）、客户端（tsubasa-tun）、单应用转发、中继、一键最佳配置、QUIC/TLS 伪装与端口跳跃、在线客户端、系统调优、防火墙放行、签名校验与更新回滚 |

> `tsubasa-server` / `tsubasa-client` 仅用于单应用 UDP，不做 TCP 加速；需要 TCP 时使用 `tsubasa-tun`（服务端 `-streams`）+ yamabiko 客户端。
>
> `tsubasa-tun` 需要 `/dev/net/tun`；`-gateway` / `-firewall` 依赖 `nftables`（或 `iptables`）。下载内核时校验 Ed25519 签名与 SHA256；UDP 转发服务可切换为非 root 运行。

## 运维工具

| 脚本 | 功能 |
| :--- | :--- |
| **cliproxyapi.sh** | CLIProxyAPI 运维面板（本地 8317）、反代与 API Key |
| **vps.sh** | VPS 综合管理：SSH、Fail2Ban、BBR、zRAM、Docker、系统清理、时区 |
