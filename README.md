# tools

适用于 Debian / Ubuntu（systemd）与 Alpine（OpenRC）的 VPS 服务端管理脚本集合。

> 所有脚本需以 root 身份运行。

## 一键安装

### sing-box

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/sing-box.sh)
```

### Xray-core

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/xray-core.sh)
```

### Mieru (mita)

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/mieru.sh)
```

### CLIProxyAPI

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/cliproxyapi.sh)
```

### VPS 综合管理工具

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/vps.sh)
```

## 脚本说明

| 脚本 | 说明 |
| --- | --- |
| `sing-box.sh` | sing-box 多协议管理：VLESS / SS / Hysteria2 / AnyTLS / Snell，TCP / WS / gRPC，REALITY / TLS，Hysteria2 端口跳跃 |
| `xray-core.sh` | Xray-core 管理：VLESS / SS / Hysteria2，REALITY / TLS / Encryption / TLS+Encryption，RAW / XHTTP，Hysteria2 端口跳跃 |
| `mieru.sh` | Mieru (mita) 服务端管理，支持用户、端口与分享链接，送中检测 / 防护与中转 |
| `cliproxyapi.sh` | CLIProxyAPI 运维面板，绑定本地 8317 端口，支持反代与 API Key |
| `vps.sh` | VPS 综合管理：SSH 密钥 / 端口 / 密码登录、Fail2Ban、BBR、zRAM、Docker、系统清理、时区 |
