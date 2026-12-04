# Xray-core 极简交互式管理脚本

单文件、纯交互式的 Xray-core 管理脚本，支持 **Debian/Ubuntu (systemd)** 与 **Alpine (OpenRC)**。

```sh
# 以 root 运行
sh xray.sh
```

## 特性

| 项目 | 支持 |
|---|---|
| 核心 | Xray-core 最新稳定版（GitHub 直连，SHA-256 校验，不装 geoip/geosite） |
| 入站 | Shadowsocks（SS2022）、VLESS、Hysteria v2 |
| 传输 | RAW（TCP）、XHTTP（含 HTTP/3） |
| 安全 | REALITY、TLS（自签 / 自定义证书）、VLESS Encryption |
| 终端提示 | 5 类 Callout：`[信息]` `[提示]` `[重要]` `[警告]` `[危险]` |

- **单入站模式**：只需一个入站，新建即替换（二次确认）。
- **配置可校验**：每次变更先 `xray run -test`，通过后原子替换并重启，启动失败自动回滚。
- **分享链接**：自动生成 `vless://` / `ss://` / `hysteria2://`；机器同时具备公网 IPv4 与 IPv6 时两条都输出（TLS 有域名时仅域名）。
- **双栈监听**：监听地址可选 `::`（默认，IPv4 + IPv6）、`0.0.0.0`（仅 IPv4）、`::`（仅 IPv6）。

## 菜单

```
   Xray-core 管理脚本 v1.0.0
   ────────────────────────────────────────
   核心 26.11.9   服务 运行中   入站 vless:443
   ────────────────────────────────────────
     1) 安装 / 更新 Xray-core
     2) 入站管理
     3) 证书管理
     4) 服务控制
     5) 卸载
     0) 退出
```

子菜单：入站管理（新建 / 查看与分享链接 / 删除）、安装 / 更新（安装 / 重装、更新）、证书管理（自签 / 自定义 / 查看）、服务控制（启动 / 停止 / 重启 / 状态 / 日志）。

界面统一左对齐：标题与分隔线缩进 2 列，菜单项缩进 4 列，键值行按显示宽度对齐（中文按 2 列计），Callout 使用 `┃ [标签]` 前缀。

## 目录布局

数据、配置、证书与日志统一放在 Xray 配置目录 `/usr/local/etc/xray` 下。

| 路径 | 说明 |
|---|---|
| `/usr/local/bin/xray` | Xray 二进制（不含 geo 数据） |
| `.../config.json` | 生效配置 |
| `.../inbound.meta` | 入站元数据（唯一事实源，600） |
| `.../state.env` | 安装态与证书记录 |
| `.../certs/` | 证书目录（700） |
| `.../log/` | 日志：`xray.log`、`stdout.log`、`stderr.log` |
| `/etc/systemd/system/xray.service` 或 `/etc/init.d/xray` | 服务定义 |

## 组合约束

菜单中不可达，且应用前二次校验：

- ENC 不能与 REALITY 同时使用；
- XHTTP 不能使用 `xtls-rprx-vision`（仅 RAW 支持）；
- REALITY 不支持 HTTP/3；
- Hysteria v2 固定 TLS + HTTP/3（UDP）。

## 证书

- **自签名**：`xray tls cert` 生成 10 年有效期证书，链接附带指纹 `pcs` / `pinSHA256`。
- **自定义**：填写证书与私钥路径，脚本用 `xray -test` 校验配对。

## 分享链接

- REALITY 链接指向服务器 IP，`sni` 仅为伪装握手。
- TLS 链接在填写域名时使用域名。
- 使用外部签发证书时，续期更换后需重新获取链接。

## 安全

- 以 root 运行；配置目录 700、含私钥与密码的文件 600。
- Shadowsocks 无前向保密，上游已弃用，建议优先 VLESS + REALITY 或 ENC。
- VLESS 必须选择 REALITY、TLS 或 ENC，不再提供无加密模式。

## 兼容性

`dash`、`busybox ash` 语法与运行验证通过，`shellcheck` 无警告；已在 Debian 13 (systemd) 与 Alpine 3.21 (OpenRC) 完成安装、建站、启停、更新、卸载验证。
