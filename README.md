# Xray-core 极简交互式管理脚本

单文件、纯交互式的 Xray-core 管理脚本，支持 **Debian/Ubuntu (systemd)** 与 **Alpine (OpenRC)**，以 root 运行：

```sh
sh xray.sh
```

## 特性

- **入站**：Shadowsocks（SS2022）、VLESS、Hysteria v2；传输 RAW / XHTTP（含 HTTP/3）；安全 REALITY / TLS / VLESS Encryption。
- **多入站**：可同时创建多个入站，每个独立端口与参数；端口冲突在应用前拒绝。
- **配置可校验**：每次变更先 `xray run -test`，通过后整体原子替换并重启，启动失败自动回滚。
- **完整配置**：生成的 `config.json` 含日志、DNS（`1.1.1.1` + `223.5.5.5`，`UseIP`）、策略（握手 4s / 空闲 300s / 缓冲 512）、路由（私网与保留地址走 `blocked` 出站）与 `direct` / `blocked` 两个出站。
- **分享链接**：自动生成 `vless://` / `ss://` / `hysteria2://`；同时具备公网 IPv4 与 IPv6 时两条都输出（TLS 有域名时仅域名）。
- **双栈监听**：`::`（默认，IPv4 + IPv6）或 `0.0.0.0`（仅 IPv4）。

## 菜单

```
   Xray-core 管理脚本 v1.0.0
   ────────────────────────────────────────
   核心 26.11.9   服务 运行中   入站 3 个
   ────────────────────────────────────────
  1) 安装 / 更新 Xray-core
  2) 入站管理
  3) 证书管理
  4) 服务控制
  5) 卸载
  0) 退出
```

子菜单：入站管理（新建 / 查看与分享链接 / 删除）、安装 / 更新（安装 / 重装、更新）、证书管理（自签 / 自定义 / 查看）、服务控制（启动 / 停止 / 重启 / 状态 / 日志）。

返回菜单时清屏重绘；向导每一步也重绘并显示已选参数。详情页展示编号、协议、监听、传输、安全、证书模式与路径、ALPN、XHTTP 参数、Hysteria 认证码 / UDP 空闲 / 伪装等全部字段。旧版 `inbound.meta` 在首次运行时自动迁移为 `inbounds/inb1.meta`。

## 目录布局

数据、配置、证书与日志统一放在 `/usr/local/etc/xray` 下。

| 路径 | 说明 |
|---|---|
| `/usr/local/bin/xray` | Xray 二进制（不含 geo 数据） |
| `.../config.json` | 生效配置 |
| `.../inbounds/*.meta` | 每个入站一个元数据文件（唯一事实源，600） |
| `.../state.env` | 安装态与证书记录 |
| `.../certs/` | 证书目录（700） |
| `.../log/` | 日志：`xray.log`、`stdout.log`、`stderr.log` |
| `/etc/systemd/system/xray.service` 或 `/etc/init.d/xray` | 服务定义 |

## 约束

菜单中不可达，且应用前二次校验：ENC 不能与 REALITY 同用；XHTTP 不能用 `xtls-rprx-vision`；REALITY 不支持 HTTP/3；Hysteria v2 固定 TLS + HTTP/3（UDP）；VLESS 必须选择 REALITY、TLS 或 ENC；同协议栈端口不能重复。

配置不依赖 geoip/geosite 数据文件（脚本不安装），私网与保留地址用显式 CIDR 匹配。

## 证书与链接

- **自签**：`xray tls cert` 生成 10 年证书，链接附带指纹 `pcs` / `pinSHA256`。
- **自定义**：填写证书与私钥路径，脚本用 `xray -test` 校验配对；续期更换后需重新获取链接。
- REALITY 链接指向服务器 IP，`sni` 仅为伪装握手；TLS 链接在填写域名时使用域名。

## 安全

- 以 root 运行；配置目录 700、含私钥与密码的文件 600。
- Shadowsocks 无前向保密，上游已弃用，建议优先 VLESS + REALITY 或 ENC。

## 兼容性

`dash`、`busybox ash` 语法与运行验证通过，`shellcheck` 无警告；已在 Debian 13 (systemd) 与 Alpine 3.21 (OpenRC) 完成安装、建站、启停、更新、卸载验证。
