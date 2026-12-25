# tools

适用于 Debian / Ubuntu（systemd）与 Alpine（OpenRC）的 VPS 服务端管理脚本。

> 所有脚本需以 root 身份运行。

## 安装

```bash
# sing-box
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/sing-box.sh)

# Xray-core
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/xray-core.sh)

# Mieru (mita)
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/mieru.sh)

# CLIProxyAPI
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/cliproxyapi.sh)

# VPS 综合管理
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/vps.sh)
```

## 脚本

| 脚本 | 说明 |
| --- | --- |
| `sing-box.sh` | sing-box：VLESS / SS / Hysteria2 / AnyTLS / Snell，TCP / WS / gRPC，REALITY / TLS，端口跳跃 |
| `xray-core.sh` | Xray-core：VLESS / SS / Hysteria2，REALITY / TLS / Encryption / TLS+Encryption，RAW / XHTTP，端口跳跃 |
| `mieru.sh` | Mieru (mita)：用户、端口 / 端口范围、分享链接、送中检测 |
| `cliproxyapi.sh` | CLIProxyAPI 运维面板（本地 8317），反代与 API Key |
| `vps.sh` | VPS 综合管理：SSH 密钥 / 端口 / 密码登录、Fail2Ban、BBR、zRAM、Docker、系统清理、时区 |

## 备注

- **网络设置**（sing-box、xray-core）：开启 TCP Fast Open 时同时写入 `net.ipv4.tcp_fastopen=3`，需客户端也开启；MPTCP 需两端内核支持（Linux 5.6+）。
- **禁止大陆访问 / 禁止 BT**（sing-box、xray-core）：同时约束 IPv4 与 IPv6 来源，禁止出站为 `freedom` + `firewall: block`。
- **端口跳跃 / 中转**（sing-box、xray-core）：端口跳跃重定向范围内全部 UDP 流量；中转支持 IPv4 / IPv6 目标（IPv6 目标会自动开启 `net.ipv6.conf.all.forwarding`）。
- **证书**：sing-box 监听文件变化自动重载，Xray 每小时热加载，均无需重启服务。
- **内核校验**：均校验 Release 资产 SHA256；sing-box 在 GitHub API 摘要被限流时会中止（可设 `GITHUB_TOKEN` 提高限额），稍后重试即可。
- **Xray-core 26.x**：Shadowsocks 入站已标记 deprecated（仍可用，配置校验有 Warning）。
- **mieru.sh**：配置在 `/usr/local/etc/mita/server_config.json`（640，`root:mita`，含明文密码以便生成分享链接）；`mierus://` 链接可用 `mieru import config '<链接>'` 导入；mita ≥ v3.41.0 需客户端 mieru > v3.30.1（mihomo > v1.19.23）。
