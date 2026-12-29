# tools

Debian / Ubuntu（systemd）与 Alpine（OpenRC）的 VPS 服务端管理脚本，以 root 运行。

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/sing-box.sh)     # sing-box
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/xray-core.sh)   # Xray-core
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/mihomo.sh)      # mihomo
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/cliproxyapi.sh) # CLIProxyAPI
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/vps.sh)         # VPS 综合管理
```

## 脚本

| 脚本 | 功能 |
| --- | --- |
| `sing-box.sh` | VLESS（TCP / WS / gRPC，REALITY / TLS）、VMess（TCP / WS / gRPC，TLS / 无加密）、Trojan（TCP / WS / gRPC）、Shadowsocks、Hysteria2、TUIC v5、AnyTLS、Naive（HTTPS / QUIC）、Snell（v6） |
| `xray-core.sh` | VLESS（RAW / XHTTP，REALITY / TLS / Encryption）、VMess（RAW / WS / gRPC，TLS / 无加密）、Trojan（RAW / WS / gRPC）、Shadowsocks、Hysteria2 |
| `mihomo.sh` | Shadowsocks、VMess、VLESS、Trojan、AnyTLS、Snell（v6）、Mieru、Sudoku、TrustTunnel、TUIC v5、Hysteria2 |
| `cliproxyapi.sh` | CLIProxyAPI 运维面板（本地 8317）、反代与 API Key |
| `vps.sh` | VPS 综合管理：SSH、Fail2Ban、BBR、zRAM、Docker、系统清理、时区 |

sing-box / xray-core / mihomo 通用功能：入站管理、监听模式、出口优先、证书（自签 / 导入 / acme.sh）、服务管理、送中检测、禁止大陆直连、端口跳跃（Hysteria2）、nftables 转发、内核更新与回滚、卸载内核。

## 备注

- 配置只保留必要字段，按固定字段顺序输出，仅适配最新版本内核。
- 出口优先（网络与防护 → 出口优先）：默认 / 优先 IPv4 / 优先 IPv6 / 仅 IPv4 / 仅 IPv6，仅作用于域名解析。
- 禁止大陆直连 / BT 同时约束 IPv4 与 IPv6 来源。
- mihomo 的禁止 BT/PT 通过 GeoSite 公共 tracker（`category-public-tracker`）、DHT 引导域名与经典端口 6881-6889 规则实现（mihomo 无协议嗅探）。
- VMess 分享链接固定 `scy: aes-128-gcm`（Xray 26 服务端拒绝 auto 加密）。
- mihomo.sh 以 `config.json` 为配置源，每次提交生成 `config.yaml` 供内核读取；未启用内置 DNS 段，域名走系统解析。
- mihomo.sh 的入站为 mihomo `listeners`；Sudoku / TrustTunnel / Trojan+REALITY 的分享输出为 mihomo 客户端 YAML 片段。
