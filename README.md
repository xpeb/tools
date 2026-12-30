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
| **sing-box.sh** | VLESS（TCP / WS / gRPC / HTTPUpgrade，REALITY / TLS）· VMess（TCP / WS / gRPC / HTTPUpgrade，TLS / REALITY / 无加密）· Trojan（TCP / WS / gRPC，TLS / REALITY）· Shadowsocks · Hysteria2 · TUIC v5 · AnyTLS · Naive（HTTPS / QUIC）· Snell（v6） |
| **xray-core.sh** | VLESS（RAW / WS / gRPC / XHTTP / HTTPUpgrade，REALITY / TLS / Encryption）· VMess（RAW / WS / gRPC / XHTTP / HTTPUpgrade，TLS / REALITY / 无加密）· Trojan（RAW / WS / gRPC / XHTTP，TLS / REALITY）· Shadowsocks · Hysteria2 |
| **mihomo.sh** | Shadowsocks · VMess（TCP / WS / gRPC，TLS / REALITY / 无加密）· VLESS（TCP / WS / gRPC / XHTTP，REALITY / TLS / Encryption）· Trojan（TCP / WS / gRPC，TLS / REALITY）· AnyTLS · Snell（v6）· Mieru · Sudoku · TrustTunnel · TUIC v5 · Hysteria2 |

**通用功能**：入站管理 · 监听模式 · 出口优先 · 证书（自签 / 导入 / acme.sh）· 服务管理 · 送中检测 · 禁止大陆直连 / BT · 端口跳跃（Hysteria2）· nftables 转发 · 内核更新与回滚 · 卸载内核

## 隧道

| 脚本 | 功能 |
| :--- | :--- |
| **tsubasa.sh** | tsubasa 抗丢包 UDP 隧道：出口服务端（yamabiko / VPN 服务端，`-streams`）· VPN 客户端（`tsubasa-tun`）· 单应用 UDP 转发（`tsubasa-server` / `tsubasa-client`）· 中继节点（`tsubasa-middle`）· 一键最佳配置（QUIC 伪装 / 多端口跳跃 / 标准 / Fake-TCP 预设，自动调优、链接与客户端链接导入）· look=quic/tls 伪装与 -server-ports 端口列表· 配置向导与逐项修改（全部参数）· yamabiko 链接（含 yamabiko.toml 参考）与客户端名单（peers.toml，可逐项编辑/改名）· 在线客户端（-control）· IP 协议模式切换 · 状态总览 · 系统调优（BBR/fq、TCP/UDP 大缓冲、协议栈与 conntrack、IPv6 转发与安全加固、网卡 offload、低内存 swap，可移除）· 防火墙自动放行 · 发布签名校验 · 非 root 运行 · 内核/脚本更新与回滚 |

> `tsubasa-server` / `tsubasa-client` 只用于单个应用的 UDP（如 WireGuard、游戏），不做 TCP 加速；需要 TCP 走流模式时用 `tsubasa-tun`（服务端 `-streams`）+ yamabiko 客户端。
>
> `tsubasa-tun` 需要 `/dev/net/tun`；`-gateway` / `-firewall` 依赖 `nftables`（或 `iptables`），脚本会自动安装依赖并校验配置，热重载失败时自动回滚。下载内核时强制校验发布签名（Ed25519，公钥与 tsubasa 源码一致）与 SHA256；UDP 转发类服务可在服务管理中切换为以非 root 运行（systemd DynamicUser / OpenRC 专用用户 + 最小权限）。

## 运维工具

| 脚本 | 功能 |
| :--- | :--- |
| **cliproxyapi.sh** | CLIProxyAPI 运维面板（本地 8317）、反代与 API Key |
| **vps.sh** | VPS 综合管理：SSH、Fail2Ban、BBR、zRAM、Docker、系统清理、时区 |
