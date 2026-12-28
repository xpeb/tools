# tools

Debian / Ubuntu（systemd）与 Alpine（OpenRC）的 VPS 服务端管理脚本，以 root 运行。

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/sing-box.sh)     # sing-box
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/xray-core.sh)   # Xray-core
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/mieru.sh)       # Mieru (mita)
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/cliproxyapi.sh) # CLIProxyAPI
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/vps.sh)         # VPS 综合管理
```

## 脚本

| 脚本 | 功能 |
| --- | --- |
| `sing-box.sh` | VLESS（TCP / WS / gRPC，REALITY / TLS）、Shadowsocks、Hysteria2、AnyTLS、Snell（v6） |
| `xray-core.sh` | VLESS（RAW / XHTTP，REALITY / TLS / Encryption）、Shadowsocks、Hysteria2 |
| `mieru.sh` | Mieru (mita)：用户、端口 / 端口范围、系统设置、分享链接 |
| `cliproxyapi.sh` | CLIProxyAPI 运维面板（本地 8317）、反代与 API Key |
| `vps.sh` | VPS 综合管理：SSH、Fail2Ban、BBR、zRAM、Docker、系统清理、时区 |

sing-box / xray-core 通用功能：入站管理、监听模式、出口优先、证书（自签 / 导入 / acme.sh）、服务管理、送中检测、禁止大陆直连 / BT、端口跳跃（Hysteria2）、nftables 转发、内核更新与回滚、卸载内核。

## 备注

- 配置只保留必要字段、按固定字段顺序输出，只用新版写法（不兼容旧配置）；默认不写 `dns` 段，域名交给系统解析器。
- 出口优先（网络设置 → 出口优先）：默认（系统解析）/ 优先 IPv4 / 优先 IPv6 / 仅 IPv4 / 仅 IPv6，仅作用于域名解析，直连 IP 不受影响。sing-box 写入 `dns` 段（`type: local` 解析器 + `strategy`）与 `route.default_domain_resolver`，需 1.12 及以上；Xray 写入 direct 出站的 `settings.domainStrategy`（`useipv4v6` / `useipv6v4` / `forceipv4` / `forceipv6`）。
- 禁止大陆直连 / BT 同时约束 IPv4 与 IPv6 来源；xray 开启 BT 拦截会自动给入站加 `sniffing`。
- 端口跳跃重定向范围内全部 UDP；转发支持 IPv4 / IPv6 目标（IPv6 目标自动开启 `net.ipv6.conf.all.forwarding`）。
- 实时日志原样输出内核日志，扫描器探测产生的 ERROR / Warning 属正常。
- 证书无需重启：sing-box 监听文件变化自动重载，Xray 每小时热加载；内核更新校验 SHA256。
- Xray-core 26.x 的 Shadowsocks 入站已 deprecated（可用，校验有 Warning）。
- mieru.sh：配置 `/usr/local/etc/mita/server_config.json`（640，`root:mita`，含明文密码）；`mierus://` 链接可用 `mieru import config '<链接>'` 导入；mita ≥ v3.41.0 需客户端 mieru > v3.30.1。
