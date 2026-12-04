# VPS Tools

## vps.sh

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/vps-tools/main/vps.sh)
```

## xray.sh

POSIX sh 单文件、纯交互式 Xray-core 管理器，兼容 Debian/Ubuntu (systemd) 与 Alpine (OpenRC)。
入站 Shadowsocks / VLESS / Hysteria v2；传输 RAW / XHTTP（含 HTTP/3）；安全 REALITY / TLS / VLESS Encryption。
监听地址可选双栈 / 仅 IPv4 / 仅 IPv6；机器同时具备公网 IPv4 与 IPv6 时，分享链接两条都输出。

```bash
sh <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/xray.sh)
```

下载后先存盘再运行亦可（脚本不含命令行参数）：

```bash
curl -fsSL -o xray.sh https://raw.githubusercontent.com/xpeb/tools/main/xray.sh
sh xray.sh
```

## sing-box.sh

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/vps-tools/main/sing-box.sh)
```

## nftables.sh

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/vps-tools/main/nftables.sh)
```

## cliproxyapi.sh

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/vps-tools/main/cliproxyapi.sh)
```
