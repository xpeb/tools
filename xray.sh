#!/bin/sh
# =============================================================================
#  Xray-core 极简交互式管理脚本
#  支持 Debian/Ubuntu (systemd) 与 Alpine (OpenRC)
#  入站: Shadowsocks / VLESS / Hysteria v2
#  传输: RAW / XHTTP (含 HTTP/3)    安全: REALITY / TLS / VLESS Encryption
# =============================================================================
# shellcheck disable=SC3043  # local 在 dash 与 busybox ash 中可用
# shellcheck disable=SC1111  # 中文引号为界面文案

umask 077

VERSION="1.0.0"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
CONF_DIR="${CONF_DIR:-/usr/local/etc/xray}"
CONF_FILE="$CONF_DIR/config.json"
META_FILE="$CONF_DIR/inbound.meta"
STATE_FILE="$CONF_DIR/state.env"
CERT_DIR="$CONF_DIR/certs"
STAGE_DIR="$CONF_DIR/.staging"
LOG_DIR="$CONF_DIR/log"
LOCK_DIR="$CONF_DIR/.lock"
SVC_NAME="${SVC_NAME:-xray}"
SYSTEMD_UNIT="/etc/systemd/system/$SVC_NAME.service"
OPENRC_INIT="/etc/init.d/$SVC_NAME"
REPO="XTLS/Xray-core"
API_URL="https://api.github.com/repos/$REPO/releases/latest"
DL_BASE="https://github.com/$REPO/releases/download"

# ---------- 颜色 ----------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$(printf '\033[0m'); C_BLUE=$(printf '\033[34m'); C_GREEN=$(printf '\033[32m')
    C_MAGENTA=$(printf '\033[35m'); C_YELLOW=$(printf '\033[33m'); C_RED=$(printf '\033[31m')
    C_BOLD=$(printf '\033[1m'); C_DIM=$(printf '\033[2m')
else
    C_RESET=""; C_BLUE=""; C_GREEN=""; C_MAGENTA=""; C_YELLOW=""; C_RED=""; C_BOLD=""; C_DIM=""
fi

# ---------- 输出 ----------
# 显示宽度：ASCII 1 列，非 ASCII（含中文）2 列
disp_w() {
    _a=$(printf '%s' "$1" | LC_ALL=C tr -d '\200-\377' | wc -c | tr -d ' ')
    _n=$(printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | wc -c | tr -d ' ')
    printf '%s' $(( 2 * _n - _a ))
}

# 左对齐键值行，标签列宽 10
row() {
    _pad=$(( 10 - $(disp_w "$1") ))
    [ "$_pad" -lt 1 ] && _pad=1
    printf '  %s%*s %s\n' "$1" "$_pad" "" "$2"
}

callout() {
    _lv="$1"; shift
    case "$_lv" in
        info)      _lbl="[信息]"; _col="$C_BLUE" ;;
        tip)       _lbl="[提示]"; _col="$C_GREEN" ;;
        important) _lbl="[重要]"; _col="$C_MAGENTA" ;;
        warning)   _lbl="[警告]"; _col="$C_YELLOW" ;;
        danger)    _lbl="[危险]"; _col="$C_RED" ;;
        *)         _lbl="[信息]"; _col="$C_BLUE" ;;
    esac
    _first=1
    printf '%s' "$*" | while IFS= read -r _line || [ -n "$_line" ]; do
        if [ "$_first" = "1" ]; then
            printf '%s  ┃%s %s%s%s %s\n' "$_col" "$C_RESET" "$_col" "$_lbl" "$C_RESET" "$_line"
            _first=0
        else
            printf '%s  ┃%s        %s\n' "$_col" "$C_RESET" "$_line"
        fi
    done
}

msg()  { printf '%s\n' "$*"; }
blank() { printf '\n'; }
hr()   { printf '  %s\n' "────────────────────────────────────────"; }
title() { blank; printf '  %s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; hr; }

# 读取一行到 REPLY；EOF 返回 1
ask() {
    _prompt="$1"; _def="${2:-}"
    if [ -n "$_def" ]; then
        printf '  %s%s%s [%s]: ' "$C_DIM" "$_prompt" "$C_RESET" "$_def" >&2
    else
        printf '  %s%s%s: ' "$C_DIM" "$_prompt" "$C_RESET" >&2
    fi
    if IFS= read -r REPLY; then
        [ -z "$REPLY" ] && REPLY="$_def"
        return 0
    fi
    printf '\n' >&2
    callout warning "输入已结束。"
    return 1
}

confirm() {
    _prompt="$1"; _def="${2:-n}"
    while :; do
        if [ "$_def" = "y" ]; then
            printf '  %s%s%s [Y/n]: ' "$C_DIM" "$_prompt" "$C_RESET" >&2
        else
            printf '  %s%s%s [y/N]: ' "$C_DIM" "$_prompt" "$C_RESET" >&2
        fi
        if ! IFS= read -r _ans; then
            printf '\n' >&2
            return 1
        fi
        case "$_ans" in
            "") [ "$_def" = "y" ] && return 0 || return 1 ;;
            y|Y|yes|YES) return 0 ;;
            n|N|no|NO) return 1 ;;
            *) callout warning "请输入 y/n。" ;;
        esac
    done
}

pause() {
    printf '  %s按回车继续...%s' "$C_DIM" "$C_RESET" >&2
    IFS= read -r _ || true
}

# ---------- 工具 ----------
have_cmd() { command -v "$1" >/dev/null 2>&1; }
is_root() { [ "$(id -u)" = "0" ]; }
trim() { printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }

detect_init() {
    if have_cmd systemctl && [ -d /run/systemd/system ]; then
        printf 'systemd'
    elif have_cmd rc-service; then
        printf 'openrc'
    elif have_cmd systemctl; then
        printf 'systemd'
    else
        printf 'unknown'
    fi
}

detect_asset() {
    case "$(uname -m)" in
        x86_64|amd64)        printf '64' ;;
        aarch64|arm64)       printf 'arm64-v8a' ;;
        armv7l|armv7)        printf 'arm32-v7a' ;;
        armv6l|armv6)        printf 'arm32-v6' ;;
        i386|i486|i586|i686) printf '32' ;;
        riscv64)             printf 'riscv64' ;;
        loongarch64)         printf 'loong64' ;;
        ppc64le)             printf 'ppc64le' ;;
        s390x)               printf 's390x' ;;
        *) return 1 ;;
    esac
}

sha256_of() {
    if have_cmd sha256sum; then
        sha256sum "$1" | awk '{print $1}'
    elif have_cmd shasum; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif have_cmd openssl; then
        openssl dgst -sha256 "$1" | sed 's/.*= //'
    else
        return 1
    fi
}

# download <url> <输出文件> [超时秒]
download() {
    _url="$1"; _out="$2"; _to="${3:-60}"
    rm -f "$_out"
    mkdir -p "$STAGE_DIR"
    _errf="$STAGE_DIR/download.err.$$"
    if have_cmd curl; then
        curl -fL --connect-timeout 15 --max-time "$_to" -A "xray-manager/$VERSION" -o "$_out" "$_url" 2>"$_errf"
        _rc=$?
    elif have_cmd wget; then
        wget -q -T "$_to" -O "$_out" "$_url" 2>"$_errf"
        _rc=$?
    else
        callout danger "缺少 curl 或 wget。"
        return 1
    fi
    if [ "$_rc" -ne 0 ]; then
        callout warning "下载失败：$(tail -3 "$_errf" 2>/dev/null)"
        rm -f "$_errf"
        return 1
    fi
    rm -f "$_errf"
}

fetch_latest_tag() {
    _tmp="$STAGE_DIR/.latest.$$"
    mkdir -p "$STAGE_DIR"
    if ! download "$API_URL" "$_tmp" 30; then
        rm -f "$_tmp"
        return 1
    fi
    _tag=$(sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_tmp" | head -1)
    if [ -z "$_tag" ]; then
        _msg=$(sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_tmp" | head -1)
        [ -n "$_msg" ] && callout warning "GitHub API 返回：$_msg"
        rm -f "$_tmp"
        return 1
    fi
    rm -f "$_tmp"
    printf '%s' "$_tag"
}

# 指定地址族查询公网 IP；该族不可用时返回空
_ip_of() {
    _fam="$1"; _ip=""
    if [ "$_fam" = "4" ]; then
        _urls="https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip"
    else
        _urls="https://api6.ipify.org https://ipv6.icanhazip.com https://ifconfig.me/ip"
    fi
    for _u in $_urls; do
        if have_cmd curl; then
            _ip=$(curl -"$_fam" -fsS --connect-timeout 6 --max-time 10 "$_u" 2>/dev/null | head -1 | tr -d '[:space:]')
        elif have_cmd wget; then
            _ip=$(wget -"$_fam" -q -T 10 -O - "$_u" 2>/dev/null | head -1 | tr -d '[:space:]')
        fi
        if [ "$_fam" = "4" ]; then
            case "$_ip" in
                *[0-9].[0-9]*) break ;;
                *) _ip="" ;;
            esac
        else
            case "$_ip" in
                *:*) break ;;
                *) _ip="" ;;
            esac
        fi
    done
    [ -n "$_ip" ] && printf '%s' "$_ip"
}

public_ip() {
    _ip=$(_ip_of 4)
    [ -n "$_ip" ] || _ip=$(_ip_of 6)
    [ -n "$_ip" ] && printf '%s' "$_ip"
}

json_escape() {
    printf '%s' "$1" | awk 'BEGIN{ORS=""} { gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); gsub(/\t/,"\\t"); gsub(/\r/,""); print }'
}

# URL 编码（按字节，LC_ALL=C 保证 UTF-8 正确处理）
urlencode() {
    printf '%s' "$1" | LC_ALL=C awk '
        BEGIN { for (i=1;i<256;i++) { c=sprintf("%c",i); if (c !~ /[A-Za-z0-9._~-]/) T[c]=sprintf("%%%02X",i) } }
        { n=length($0); for (i=1;i<=n;i++) { c=substr($0,i,1); printf "%s", (c in T) ? T[c] : c } }
    '
}

b64url() {
    printf '%s' "$1" | base64 | tr -d '\r\n' | tr '+/' '-_' | sed 's/=*$//'
}

has_ctrl() { printf '%s' "$1" | LC_ALL=C grep -q '[[:cntrl:]]' 2>/dev/null; }

port_valid() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 1 ] 2>/dev/null && [ "$1" -le 65535 ] 2>/dev/null
}

port_in_use() {
    _pf="$1"; _flag="-ltn"
    [ "${2:-tcp}" = "udp" ] && _flag="-lun"
    if have_cmd ss; then
        ss "$_flag" 2>/dev/null | awk -v p=":$_pf" '$4 ~ p"$" {f=1} END{exit !f}'
    elif have_cmd netstat; then
        netstat "$_flag" 2>/dev/null | awk -v p=":$_pf" '$4 ~ p"$" {f=1} END{exit !f}'
    else
        return 1
    fi
}

ip_authority() {
    case "$1" in
        *:*) printf '[%s]' "$1" ;;
        *)   printf '%s' "$1" ;;
    esac
}

hex_shortid() { head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
rand_ss_key() { head -c "$1" /dev/urandom | base64 | tr -d '\r\n'; }
rand_token()  { head -c "${1:-18}" /dev/urandom | base64 | tr -d '\r\n+/=' | cut -c1-24; }
rand_xhex()   { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# ---------- 元数据 ----------
META_KEYS="TAG PROTO PORT LISTEN TRANSPORT SS_METHOD SS_PASS SS_NETWORK SEC SNI DOMAIN XHTTP_PATH XHTTP_HOST XHTTP_MODE ALPN_H3 UUID FLOW ENC_MODE ENC_DEC ENC_ENC REALITY_TARGET REALITY_SID REALITY_PRIV REALITY_PUB CERT_MODE CERT_PATH KEY_PATH REMARK HY_AUTH HY_UDP_IDLE HY_MASQ"

meta_get() {
    [ -f "${2:-$META_FILE}" ] || return 0
    awk -v k="$1" -F= '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "${2:-$META_FILE}"
}

meta_exists() { [ -f "$META_FILE" ] && [ -n "$(meta_get TAG)" ]; }

meta_set_all() {
    : > "$1"
    for _k in $META_KEYS; do
        eval "_v=\${$_k:-}"
        printf '%s=%s\n' "$_k" "$_v" >> "$1"
    done
}

meta_load() {
    [ -f "$META_FILE" ] || return 1
    for _k in $META_KEYS; do eval "$_k=\$(meta_get '$_k')"; done
    LISTEN="${LISTEN:-::}"; HY_UDP_IDLE="${HY_UDP_IDLE:-60}"; HY_MASQ="${HY_MASQ:-404}"
}

# ---------- 密钥 ----------
gen_uuid() { "$XRAY_BIN" uuid 2>/dev/null | head -1; }

gen_x25519() {
    _o=$("$XRAY_BIN" x25519 2>/dev/null)
    _priv=$(printf '%s\n' "$_o" | sed -n 's/^PrivateKey:[[:space:]]*//p' | head -1)
    _pub=$(printf '%s\n' "$_o" | sed -n 's/^Password (PublicKey):[[:space:]]*//p' | head -1)
    [ -n "$_priv" ] && [ -n "$_pub" ] || return 1
    printf '%s %s' "$_priv" "$_pub"
}

gen_vlessenc() {
    printf '%s\n' "$("$XRAY_BIN" vlessenc 2>/dev/null)" | awk '
        /^Authentication: X25519/ { x=1 }
        /^Authentication: ML-KEM-768/ { x=0 }
        x && /"decryption":/ { s=$0; sub(/.*"decryption":[[:space:]]*"/, "", s); sub(/".*/, "", s); dec=s }
        x && /"encryption":/ { s=$0; sub(/.*"encryption":[[:space:]]*"/, "", s); sub(/".*/, "", s); enc=s }
        END { if (dec != "" && enc != "") printf "%s %s", dec, enc; else exit 1 }
    '
}

new_ss_key_for() {
    case "$1" in
        2022-blake3-aes-128-gcm) rand_ss_key 16 ;;
        *) rand_ss_key 32 ;;
    esac
}

# ---------- JSON 片段 ----------
cert_settings_json() {
    _cs="{\"certificateFile\":\"$(json_escape "$CERT_PATH")\",\"keyFile\":\"$(json_escape "$KEY_PATH")\"}"
    [ "$1" = "h3" ] && _alpn='["h3"]' || _alpn='["h2","http/1.1"]'
    printf '"tlsSettings":{"certificates":[%s],"alpn":%s}' "$_cs" "$_alpn"
}

xhttp_json() {
    printf '"xhttpSettings":{%s"path":"%s","mode":"%s"}' \
        "$( [ -n "$XHTTP_HOST" ] && printf '"host":"%s",' "$(json_escape "$XHTTP_HOST")" )" \
        "$(json_escape "$XHTTP_PATH")" "$(json_escape "$XHTTP_MODE")"
}

reality_json() {
    printf '"realitySettings":{"target":"%s","serverNames":["%s"],"privateKey":"%s","shortIds":["%s"],"xver":0}' \
        "$(json_escape "$REALITY_TARGET")" "$(json_escape "$SNI")" \
        "$(json_escape "$REALITY_PRIV")" "$(json_escape "$REALITY_SID")"
}

build_inbound_json() {
    _tag="$(json_escape "$TAG")"; _listen="$(json_escape "$LISTEN")"
    case "$PROTO" in
        ss)
            printf '{"tag":"%s","listen":"%s","port":%s,"protocol":"shadowsocks","settings":{"method":"%s","password":"%s","network":"%s"}}' \
                "$_tag" "$_listen" "$PORT" "$(json_escape "$SS_METHOD")" "$(json_escape "$SS_PASS")" "$(json_escape "$SS_NETWORK")"
            ;;
        vless)
            _clients="{\"id\":\"$(json_escape "$UUID")\""
            [ -n "$FLOW" ] && _clients="$_clients,\"flow\":\"$(json_escape "$FLOW")\""
            _clients="$_clients}"
            printf '{"tag":"%s","listen":"%s","port":%s,"protocol":"vless","settings":{"decryption":"%s","clients":[%s]}' \
                "$_tag" "$_listen" "$PORT" "$(json_escape "${ENC_DEC:-none}")" "$_clients"
            _ss="\"network\":\"$TRANSPORT\",\"security\":\"$SEC\""
            case "$SEC" in
                reality) _ss="$_ss,$(reality_json)" ;;
                tls)     [ "${ALPN_H3:-0}" = "1" ] && _ss="$_ss,$(cert_settings_json h3)" || _ss="$_ss,$(cert_settings_json http)" ;;
            esac
            [ "$TRANSPORT" = "xhttp" ] && _ss="$_ss,$(xhttp_json)"
            printf ',"streamSettings":{%s}}' "$_ss"
            ;;
        hysteria)
            # 认证必须同时出现在传输层 hysteriaSettings.auth，否则客户端返回 404
            _hy="\"version\":2,\"auth\":\"$(json_escape "$HY_AUTH")\",\"udpIdleTimeout\":${HY_UDP_IDLE:-60}"
            case "$HY_MASQ" in ""|404) _hy="$_hy,\"masquerade\":{\"type\":\"404\"}" ;; esac
            printf '{"tag":"%s","listen":"%s","port":%s,"protocol":"hysteria","settings":{"version":2,"users":[{"auth":"%s","email":"user@xray"}]}' \
                "$_tag" "$_listen" "$PORT" "$(json_escape "$HY_AUTH")"
            printf ',"streamSettings":{"method":"hysteria","security":"tls",%s,"hysteriaSettings":{%s}}}' \
                "$(cert_settings_json h3)" "$_hy"
            ;;
        *) return 1 ;;
    esac
}

empty_config_json() {
    printf '{"log":{"loglevel":"warning","error":"%s/xray.log"},\n"inbounds":[],\n"outbounds":[{"protocol":"freedom"}]}\n' "$LOG_DIR"
}

# 应用前二次校验
validate_meta_vars() {
    _err=""
    case "$PROTO" in ss|vless|hysteria) ;; *) _err="协议类型无效" ;; esac
    port_valid "$PORT" || _err="端口无效"
    [ -n "$TAG" ] || _err="标签为空"
    case "$PROTO" in
        ss)
            case "$SS_METHOD" in
                2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) ;;
                *) _err="Shadowsocks 加密方法无效" ;;
            esac
            [ -n "$SS_PASS" ] || _err="Shadowsocks 密码为空"
            case "$SS_NETWORK" in tcp|udp|tcp,udp) ;; *) _err="Shadowsocks 网络无效" ;; esac
            ;;
        vless)
            [ -n "$UUID" ] || _err="UUID 为空"
            case "$TRANSPORT" in raw|xhttp) ;; *) _err="传输类型无效" ;; esac
            case "$SEC" in none|tls|reality) ;; *) _err="安全类型无效" ;; esac
            [ -n "$ENC_DEC" ] && [ "$SEC" = "reality" ] && _err="VLESS Encryption 不能与 REALITY 同时使用"
            [ "$TRANSPORT" = "xhttp" ] && [ -n "$FLOW" ] && _err="XHTTP 传输不支持 XTLS Vision"
            if [ "$SEC" = "reality" ]; then
                [ -n "$REALITY_TARGET" ] || _err="REALITY target 为空"
                [ -n "$SNI" ] || _err="REALITY SNI 为空"
                [ -n "$REALITY_PRIV" ] || _err="REALITY 私钥为空"
                case "$REALITY_TARGET" in *:*) ;; *) _err="REALITY target 必须为 host:port" ;; esac
                case "$REALITY_SID" in
                    ''|*[!0-9a-fA-F]*) _err="REALITY shortId 必须为十六进制" ;;
                    *[0-9a-fA-F][0-9a-fA-F]) ;;
                    *) _err="REALITY shortId 长度必须为偶数" ;;
                esac
                [ "${#REALITY_SID}" -le 16 ] || _err="REALITY shortId 过长"
                [ "$ALPN_H3" = "1" ] && _err="REALITY 不支持 HTTP/3"
            fi
            if [ "$SEC" = "tls" ]; then
                [ -n "$CERT_PATH" ] && [ -n "$KEY_PATH" ] || _err="TLS 证书路径为空"
                [ -f "$CERT_PATH" ] || _err="证书文件不存在: $CERT_PATH"
                [ -f "$KEY_PATH" ] || _err="私钥文件不存在: $KEY_PATH"
            fi
            if [ "$TRANSPORT" = "xhttp" ]; then
                case "$XHTTP_MODE" in auto|packet-up|stream-up|stream-one) ;; *) _err="XHTTP 模式无效" ;; esac
                case "$XHTTP_PATH" in /*) ;; *) _err="XHTTP path 必须以 / 开头" ;; esac
            fi
            ;;
        hysteria)
            [ -n "$HY_AUTH" ] || _err="Hysteria 认证码为空"
            [ "$SEC" = "tls" ] || _err="Hysteria 必须使用 TLS"
            [ -n "$CERT_PATH" ] && [ -n "$KEY_PATH" ] || _err="Hysteria 证书路径为空"
            [ -f "$CERT_PATH" ] || _err="证书文件不存在: $CERT_PATH"
            [ -f "$KEY_PATH" ] || _err="私钥文件不存在: $KEY_PATH"
            ;;
    esac
    [ -n "$_err" ] && { callout danger "$_err"; return 1; }
    return 0
}

# ---------- 服务 ----------
INIT_SYS="${INIT_SYS:-}"
_init() {
    [ -z "$INIT_SYS" ] && INIT_SYS=$(detect_init)
    printf '%s' "$INIT_SYS"
}

svc_install() {
    case "$(_init)" in
        systemd)
            cat > "$SYSTEMD_UNIT" <<UNIT
[Unit]
Description=Xray Service
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
ExecStart=$XRAY_BIN run -c $CONF_FILE
Restart=on-failure
RestartSec=3
LimitNOFILE=1000000
NoNewPrivileges=true
StandardOutput=append:$LOG_DIR/stdout.log
StandardError=append:$LOG_DIR/stderr.log

[Install]
WantedBy=multi-user.target
UNIT
            chmod 644 "$SYSTEMD_UNIT"
            systemctl daemon-reload
            ;;
        openrc)
            cat > "$OPENRC_INIT" <<INIT
#!/sbin/openrc-run

name="$SVC_NAME"
description="Xray Service"
command="$XRAY_BIN"
command_args="run -c $CONF_FILE"
pidfile="/run/\${RC_SVCNAME}.pid"
command_background="true"
output_log="$LOG_DIR/stdout.log"
error_log="$LOG_DIR/stderr.log"
respawn_delay=3
respawn_max=0

depend() { after net firewall; }
start_pre() { checkpath --directory --mode 0755 "$LOG_DIR"; }
INIT
            chmod 755 "$OPENRC_INIT"
            ;;
        *) callout danger "未识别的服务管理器（需要 systemd 或 OpenRC）。"; return 1 ;;
    esac
}

svc_start()   { case "$(_init)" in systemd) systemctl start "$SVC_NAME" ;; openrc) rc-service "$SVC_NAME" start ;; esac; }
svc_stop()    { case "$(_init)" in systemd) systemctl stop "$SVC_NAME" ;; openrc) rc-service "$SVC_NAME" stop ;; esac; }
svc_restart() { case "$(_init)" in systemd) systemctl restart "$SVC_NAME" ;; openrc) rc-service "$SVC_NAME" restart ;; esac; }
svc_enable()  { case "$(_init)" in systemd) systemctl enable "$SVC_NAME" >/dev/null 2>&1 ;; openrc) rc-update add "$SVC_NAME" default >/dev/null 2>&1 ;; esac; }
svc_is_active() { case "$(_init)" in systemd) systemctl is-active --quiet "$SVC_NAME" ;; openrc) rc-service "$SVC_NAME" status >/dev/null 2>&1 ;; esac; }

svc_status_text() {
    case "$(_init)" in
        systemd) systemctl status "$SVC_NAME" --no-pager 2>&1 | head -15 ;;
        openrc)  rc-service "$SVC_NAME" status 2>&1 ;;
    esac
}

svc_logs() {
    _found=0
    for _f in "$LOG_DIR/xray.log" "$LOG_DIR/stderr.log" "$LOG_DIR/stdout.log"; do
        if [ -f "$_f" ]; then
            msg "  ── $_f"
            tail -n 40 "$_f"
            _found=1
        fi
    done
    if [ "$_found" = "0" ]; then
        case "$(_init)" in
            systemd) journalctl -u "$SVC_NAME" -n 80 --no-pager 2>&1 ;;
            openrc)  callout warning "日志文件不存在：$LOG_DIR" ;;
        esac
    fi
}

svc_uninstall() {
    case "$(_init)" in
        systemd)
            systemctl stop "$SVC_NAME" >/dev/null 2>&1
            systemctl disable "$SVC_NAME" >/dev/null 2>&1
            rm -f "$SYSTEMD_UNIT"
            systemctl daemon-reload
            ;;
        openrc)
            rc-service "$SVC_NAME" stop >/dev/null 2>&1
            rc-update del "$SVC_NAME" default >/dev/null 2>&1
            rm -f "$OPENRC_INIT"
            ;;
    esac
}

# ---------- 配置应用 ----------
lock_acquire() {
    mkdir -p "$CONF_DIR"
    if have_cmd flock; then
        exec 9>"$CONF_DIR/.lockfile"
        flock -n 9 && return 0
        callout warning "另一个实例正在修改配置。"
        return 1
    fi
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        _pid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
        if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null; then
            callout warning "另一个实例（PID $_pid）正在修改配置。"
            return 1
        fi
        rm -rf "$LOCK_DIR"
        mkdir "$LOCK_DIR" 2>/dev/null || return 1
    fi
    printf '%s' "$$" > "$LOCK_DIR/pid"
}

lock_release() {
    if have_cmd flock; then
        exec 9>&- 2>/dev/null
    else
        rm -rf "$LOCK_DIR"
    fi
}

# 写入候选文件并执行 xray -test
stage_candidate() {
    mkdir -p "$STAGE_DIR"
    CAN_META="$STAGE_DIR/inbound.meta.$$"
    CAN_CONF="$STAGE_DIR/config.$$.json"
    CAN_TEST="$STAGE_DIR/test.$$.json"
    meta_set_all "$CAN_META"
    if ! _inb=$(build_inbound_json); then
        callout danger "生成入站配置失败。"
        return 1
    fi
    printf '{"log":{"loglevel":"warning","error":"%s/xray.log"},\n"inbounds":[%s],\n"outbounds":[{"protocol":"freedom"}]}\n' \
        "$LOG_DIR" "$_inb" > "$CAN_TEST"
    if ! "$XRAY_BIN" run -test -c "$CAN_TEST" >"$STAGE_DIR/test.out.$$" 2>&1; then
        callout danger "配置校验失败，未应用更改。"
        tail -n 8 "$STAGE_DIR/test.out.$$" | while IFS= read -r _l; do printf '  %s\n' "$_l"; done
        rm -f "$CAN_META" "$CAN_CONF" "$CAN_TEST" "$STAGE_DIR/test.out.$$"
        return 1
    fi
    mv -f "$CAN_TEST" "$CAN_CONF"
    rm -f "$STAGE_DIR/test.out.$$"
}

# 原子替换并重启；启动失败则回滚
commit_candidate() {
    _was_active=0
    svc_is_active && _was_active=1
    _bak_meta="$STAGE_DIR/meta.bak.$$"
    _bak_conf="$STAGE_DIR/conf.bak.$$"
    [ -f "$META_FILE" ] && cp -f "$META_FILE" "$_bak_meta"
    [ -f "$CONF_FILE" ] && cp -f "$CONF_FILE" "$_bak_conf"

    mv -f "$CAN_META" "$META_FILE"
    mv -f "$CAN_CONF" "$CONF_FILE"
    chmod 600 "$META_FILE" "$CONF_FILE" 2>/dev/null

    if [ "$_was_active" = "1" ]; then
        svc_restart >/dev/null 2>&1
        sleep 3
        if ! svc_is_active; then
            callout danger "服务启动失败，正在回滚。"
            if [ -f "$_bak_meta" ]; then cp -f "$_bak_meta" "$META_FILE"; else rm -f "$META_FILE"; fi
            if [ -f "$_bak_conf" ]; then cp -f "$_bak_conf" "$CONF_FILE"; else rm -f "$CONF_FILE"; fi
            svc_restart >/dev/null 2>&1
            rm -f "$_bak_meta" "$_bak_conf"
            return 1
        fi
    fi
    rm -f "$_bak_meta" "$_bak_conf"
}

apply_meta() {
    validate_meta_vars || return 1
    lock_acquire || return 1
    if ! stage_candidate; then lock_release; return 1; fi
    if ! commit_candidate; then lock_release; return 1; fi
    lock_release
}

apply_empty_config() {
    mkdir -p "$STAGE_DIR"
    empty_config_json > "$STAGE_DIR/empty.$$"
    mv -f "$STAGE_DIR/empty.$$" "$CONF_FILE"
    chmod 600 "$CONF_FILE"
}

# ---------- 证书 ----------
cert_selfsigned() {
    mkdir -p "$CERT_DIR"
    chmod 700 "$CERT_DIR"
    if ! "$XRAY_BIN" tls cert -domain="$1" -expire=87600h -file="$CERT_DIR/selfsigned" >/dev/null 2>&1; then
        callout danger "生成自签名证书失败。"
        return 1
    fi
    chmod 600 "$CERT_DIR/selfsigned.key"
    CERT_MODE="selfsigned"
    CERT_PATH="$CERT_DIR/selfsigned.crt"
    KEY_PATH="$CERT_DIR/selfsigned.key"
    callout tip "自签名证书已生成：$CERT_PATH"
}

# 证书 DER 的 SHA-256（小写十六进制）
cert_pin() {
    _c="$1"
    [ -f "$_c" ] || return 1
    _h=$("$XRAY_BIN" tls hash --cert "$_c" 2>/dev/null | sed -n 's/^Leaf SHA256:[[:space:]]*//p' | head -1 | tr -d ' ')
    if [ -z "$_h" ]; then
        _pem=$(sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' "$_c" | sed '1d;$d' | tr -d '\r\n')
        if have_cmd sha256sum; then
            _h=$(printf '%s' "$_pem" | base64 -d 2>/dev/null | sha256sum | awk '{print $1}')
        elif have_cmd shasum; then
            _h=$(printf '%s' "$_pem" | base64 -d 2>/dev/null | shasum -a 256 | awk '{print $1}')
        elif have_cmd openssl; then
            _h=$(openssl x509 -in "$_c" -outform der 2>/dev/null | openssl dgst -sha256 2>/dev/null | sed 's/.*= //')
        fi
    fi
    [ -n "$_h" ] && printf '%s' "$_h"
}

cert_custom() {
    ask "证书文件路径（PEM，含 fullchain）" "" || return 1
    _crt=$(trim "$REPLY")
    [ -f "$_crt" ] || { callout danger "文件不存在: $_crt"; return 1; }
    ask "私钥文件路径（PEM）" "" || return 1
    _key=$(trim "$REPLY")
    [ -f "$_key" ] || { callout danger "文件不存在: $_key"; return 1; }
    mkdir -p "$STAGE_DIR"
    _t="$STAGE_DIR/certtest.$$.json"
    printf '{"inbounds":[{"port":19999,"protocol":"vless","settings":{"decryption":"none","clients":[{"id":"11111111-1111-1111-1111-111111111111"}]},"streamSettings":{"network":"raw","security":"tls","tlsSettings":{"certificates":[{"certificateFile":"%s","keyFile":"%s"}]}}}],"outbounds":[{"protocol":"freedom"}]}' \
        "$(json_escape "$_crt")" "$(json_escape "$_key")" > "$_t"
    if ! "$XRAY_BIN" run -test -c "$_t" >/dev/null 2>&1; then
        rm -f "$_t"
        callout danger "证书与私钥不匹配。"
        return 1
    fi
    rm -f "$_t"
    CERT_MODE="custom"
    CERT_PATH="$_crt"
    KEY_PATH="$_key"
    callout tip "自定义证书已启用：$CERT_PATH"
}

# ---------- 分享链接 ----------
link_address() {
    # 仅 TLS 可用域名直连；REALITY 的 SNI 是伪装域名，必须用服务器 IP
    if [ -n "${DOMAIN:-}" ] && [ "$SEC" = "tls" ]; then
        printf '%s' "$DOMAIN"
        return 0
    fi
    _ip=$(public_ip)
    if [ -z "$_ip" ]; then
        ask "无法自动获取公网 IP，请手动输入服务器地址" "" || return 1
        _ip=$(trim "$REPLY")
    fi
    printf '%s' "$_ip"
}

link_vless() {
    _addr=$(link_address) || return 1
    _auth=$(ip_authority "$_addr")
    _q="encryption=$(urlencode "${ENC_ENC:-none}")&type=$( [ "$TRANSPORT" = xhttp ] && printf xhttp || printf tcp )"
    case "$SEC" in
        reality) _q="$_q&security=reality&sni=$(urlencode "$SNI")&fp=chrome&pbk=$(urlencode "$REALITY_PUB")&sid=$(urlencode "$REALITY_SID")" ;;
        tls)
            _q="$_q&security=tls&sni=$(urlencode "${SNI:-$_addr}")&alpn=$(urlencode "$( [ "$ALPN_H3" = 1 ] && printf h3 || printf 'h2,http/1.1' )")"
            _pin=$(cert_pin "$CERT_PATH")
            [ -n "$_pin" ] && _q="$_q&pcs=$_pin"
            ;;
        *) _q="$_q&security=none" ;;
    esac
    [ -n "$FLOW" ] && _q="$_q&flow=$(urlencode "$FLOW")"
    if [ "$TRANSPORT" = "xhttp" ]; then
        _q="$_q&path=$(urlencode "$XHTTP_PATH")&mode=$(urlencode "$XHTTP_MODE")"
        [ -n "$XHTTP_HOST" ] && _q="$_q&host=$(urlencode "$XHTTP_HOST")"
    fi
    printf 'vless://%s@%s:%s?%s#%s\n' "$UUID" "$_auth" "$PORT" "$_q" "$(urlencode "$REMARK")"
}

link_ss() {
    _addr=$(link_address) || return 1
    printf 'ss://%s@%s:%s#%s\n' "$(b64url "$SS_METHOD:$SS_PASS")" "$(ip_authority "$_addr")" "$PORT" "$(urlencode "$REMARK")"
}

link_hy2() {
    _addr=$(link_address) || return 1
    _q="sni=$(urlencode "${SNI:-$_addr}")"
    case "$CERT_MODE" in
        selfsigned)
            _q="$_q&insecure=1"
            _pin=$(cert_pin "$CERT_PATH")
            [ -n "$_pin" ] && _q="$_q&pinSHA256=$_pin"
            ;;
        *) _q="$_q&insecure=1" ;;
    esac
    printf 'hysteria2://%s@%s:%s/?%s#%s\n' "$(urlencode "$HY_AUTH")" "$(ip_authority "$_addr")" "$PORT" "$_q" "$(urlencode "$REMARK")"
}

print_links() {
    case "$PROTO" in
        vless)    _lnk=$(link_vless) ;;
        ss)       _lnk=$(link_ss) ;;
        hysteria) _lnk=$(link_hy2) ;;
    esac
    blank
    callout tip "分享链接"
    printf '  %s\n' "$_lnk"
    blank
}

# ---------- 安装/更新 ----------
ensure_unzip() {
    have_cmd unzip && return 0
    if have_cmd busybox && busybox --list 2>/dev/null | grep -qx unzip; then
        unzip() { busybox unzip "$@"; }
        return 0
    fi
    callout warning "系统缺少 unzip。"
    have_cmd apt-get && msg "    安装命令: apt-get install -y unzip"
    have_cmd apk && msg "    安装命令: apk add unzip"
    confirm "是否现在自动安装 unzip？" y || return 1
    if have_cmd apt-get; then
        apt-get update -qq && apt-get install -y -qq unzip
    elif have_cmd apk; then
        apk add --no-cache unzip
    else
        callout danger "请手动安装 unzip。"
        return 1
    fi
    have_cmd unzip || { callout danger "unzip 仍不可用。"; return 1; }
}

install_binary() {
    _tag="$1"
    _suffix=$(detect_asset) || { callout danger "不支持的架构：$(uname -m)"; return 1; }
    _asset="Xray-linux-$_suffix.zip"
    _url="$DL_BASE/$_tag/$_asset"
    mkdir -p "$STAGE_DIR"
    chmod 700 "$CONF_DIR" "$STAGE_DIR" 2>/dev/null

    callout info "正在下载 $_tag ..."
    download "$_url" "$STAGE_DIR/$_asset" 300 || return 1
    download "$_url.dgst" "$STAGE_DIR/$_asset.dgst" 60 || {
        callout danger "校验文件获取失败，已中止。"
        return 1
    }

    _want=$(sed -n 's/^SHA2-256=[[:space:]]*//p' "$STAGE_DIR/$_asset.dgst" | head -1 | tr -d ' \r\n')
    [ -n "$_want" ] || { callout danger "校验文件缺少 SHA2-256，已中止。"; return 1; }
    _got=$(sha256_of "$STAGE_DIR/$_asset") || { callout danger "缺少 sha256 工具。"; return 1; }
    if [ "$_got" != "$_want" ]; then
        callout danger "SHA-256 校验失败，已中止。"
        callout warning "期望: $_want / 实际: $_got"
        return 1
    fi
    callout tip "SHA-256 校验通过。"

    ensure_unzip || return 1
    _xdir="$STAGE_DIR/extract.$$"
    rm -rf "$_xdir"; mkdir -p "$_xdir"
    if ! unzip -q -o "$STAGE_DIR/$_asset" -d "$_xdir" 2>/dev/null || [ ! -f "$_xdir/xray" ]; then
        callout danger "解压失败或缺少 xray。"
        rm -rf "$_xdir"
        return 1
    fi
    chmod 755 "$_xdir/xray"
    if ! "$_xdir/xray" version >/dev/null 2>&1; then
        callout danger "xray 无法运行（架构不匹配？）。"
        rm -rf "$_xdir"
        return 1
    fi

    [ -f "$XRAY_BIN" ] && cp -f "$XRAY_BIN" "$STAGE_DIR/xray.old.$$" 2>/dev/null
    mkdir -p "$(dirname "$XRAY_BIN")"
    cp -f "$_xdir/xray" "$STAGE_DIR/xray.new.$$"
    chmod 755 "$STAGE_DIR/xray.new.$$"
    mv -f "$STAGE_DIR/xray.new.$$" "$XRAY_BIN"

    rm -rf "$_xdir"
    rm -f "$STAGE_DIR/$_asset" "$STAGE_DIR/$_asset.dgst"
}

state_write() {
    mkdir -p "$CONF_DIR" "$STAGE_DIR"
    _tmp="$STAGE_DIR/state.$$"
    {
        printf 'XRAY_VERSION=%s\n' "${XRAY_VERSION_DISPLAY:-$(meta_get XRAY_VERSION "$STATE_FILE")}"
        printf 'ASSET=%s\n' "$(detect_asset 2>/dev/null)"
        printf 'INIT_SYS=%s\n' "$(_init)"
        printf 'CERT_MODE=%s\n' "${CERT_MODE:-$(meta_get CERT_MODE "$STATE_FILE")}"
        printf 'CERT_PATH=%s\n' "${CERT_PATH:-$(meta_get CERT_PATH "$STATE_FILE")}"
        printf 'KEY_PATH=%s\n' "${KEY_PATH:-$(meta_get KEY_PATH "$STATE_FILE")}"
    } > "$_tmp"
    mv -f "$_tmp" "$STATE_FILE"
    chmod 600 "$STATE_FILE"
}

install_state_load() {
    [ -f "$STATE_FILE" ] || return 1
    INIT_SYS=$(meta_get INIT_SYS "$STATE_FILE")
    XRAY_VERSION_DISPLAY=$(meta_get XRAY_VERSION "$STATE_FILE")
    # 恢复证书记录，否则重建入站时“使用已配置的证书”会找不到
    CERT_MODE=$(meta_get CERT_MODE "$STATE_FILE")
    CERT_PATH=$(meta_get CERT_PATH "$STATE_FILE")
    KEY_PATH=$(meta_get KEY_PATH "$STATE_FILE")
    # state.env 无记录时，自动识别证书目录中的常见文件（含外部工具部署的证书）
    if [ -z "$CERT_PATH" ]; then
        for _p in fullchain.pem cert.pem; do
            if [ -f "$CERT_DIR/$_p" ] && [ -f "$CERT_DIR/key.pem" ]; then
                CERT_MODE="external"; CERT_PATH="$CERT_DIR/$_p"; KEY_PATH="$CERT_DIR/key.pem"
                break
            fi
        done
    fi
    if [ -z "$CERT_PATH" ] && [ -f "$CERT_DIR/selfsigned.crt" ]; then
        CERT_MODE="selfsigned"; CERT_PATH="$CERT_DIR/selfsigned.crt"; KEY_PATH="$CERT_DIR/selfsigned.key"
    fi
}

# 二进制回滚
rollback_bin() {
    [ -f "$1" ] || return 0
    cp -f "$1" "$XRAY_BIN"
    rm -f "$1"
}

install_or_update_xray() {
    _mode="$1"
    mkdir -p "$CONF_DIR" "$STAGE_DIR"
    title "安装 Xray-core"
    if ! have_cmd curl && ! have_cmd wget; then
        callout danger "缺少 curl 与 wget。"
        return 1
    fi
    ensure_unzip || return 1

    callout info "正在查询最新版本..."
    _tag=$(fetch_latest_tag)
    if [ -z "$_tag" ]; then
        callout warning "无法获取最新版本（网络或限流）。"
        ask "请输入版本号（如 v26.11.9）" "" || return 1
        [ -z "$REPLY" ] && return 1
        _tag="$REPLY"
    fi
    _tag=$(printf '%s' "$_tag" | tr -d '[:space:]')
    case "$_tag" in v*) ;; *) _tag="v$_tag" ;; esac
    XRAY_VERSION_DISPLAY="$_tag"

    if [ "$_mode" = "update" ] && [ -f "$XRAY_BIN" ]; then
        _cur=$("$XRAY_BIN" version 2>/dev/null | head -1 | sed 's/^Xray \([^ ]*\).*/\1/')
        if [ "$_cur" = "${_tag#v}" ]; then
            callout tip "已是最新版本（$_cur）。"
            confirm "是否强制重新安装？" n || return 0
        fi
    fi

    confirm "确认下载并安装 Xray $_tag ？" y || return 1
    _svc_was_active=0
    svc_is_active && _svc_was_active=1

    if ! install_binary "$_tag"; then
        rollback_bin "$STAGE_DIR/xray.old.$$"
        return 1
    fi
    _old_bin="$STAGE_DIR/xray.rollback.$$"
    [ -f "$STAGE_DIR/xray.old.$$" ] && mv -f "$STAGE_DIR/xray.old.$$" "$_old_bin"

    state_write
    if ! svc_install; then
        rollback_bin "$_old_bin"
        return 1
    fi
    svc_enable

    if [ -f "$CONF_FILE" ]; then
        if ! "$XRAY_BIN" run -test -c "$CONF_FILE" >/dev/null 2>&1; then
            callout danger "配置与新版本不兼容，已回滚。"
            rollback_bin "$_old_bin"
            return 1
        fi
    else
        apply_empty_config
    fi

    if [ "$_svc_was_active" = "1" ]; then
        svc_restart >/dev/null 2>&1
        sleep 3
        if ! svc_is_active; then
            callout danger "新版本启动失败，已回滚。"
            rollback_bin "$_old_bin"
            svc_restart >/dev/null 2>&1
            return 1
        fi
        callout tip "已在新版本上重启。"
    fi
    rm -f "$_old_bin"

    callout tip "安装完成：$("$XRAY_BIN" version 2>/dev/null | head -1)"
    [ "$_mode" = "install" ] && [ -z "$(meta_get TAG)" ] && \
        callout info "没有入站，服务不会自动启动。"
    return 0
}

uninstall_all() {
    title "卸载"
    callout danger "将停止服务并删除二进制与服务定义。"
    confirm "确认继续卸载？" n || return 1
    _keep=0
    confirm "是否保留配置与证书（$CONF_DIR）？" n && _keep=1

    svc_uninstall
    rm -f "$XRAY_BIN"
    if [ "$_keep" = "1" ]; then
        callout tip "已保留：$CONF_DIR"
        confirm "是否删除日志目录（$LOG_DIR）？" n && rm -rf "$LOG_DIR"
    else
        rm -rf "$CONF_DIR"
        callout tip "已删除：$CONF_DIR"
    fi
    callout tip "卸载完成。"
}

# ---------- 入站创建 ----------
reset_meta_vars() {
    for _k in $META_KEYS; do eval "$_k=''"; done
    LISTEN="::"; HY_UDP_IDLE="60"; HY_MASQ="404"
    ALPN_H3="0"; XHTTP_PATH="/"; XHTTP_MODE="auto"
    SS_NETWORK="tcp,udp"; ENC_MODE=""
}

ask_port() {
    _proto="$1"
    while :; do
        ask "端口（$_proto）" "$2" || return 1
        if ! port_valid "$REPLY"; then
            callout warning "端口无效（1-65535）。"
            continue
        fi
        if port_in_use "$REPLY" "$_proto"; then
            # 当前入站自身占用该端口时允许沿用（替换场景）
            if meta_exists && [ "$(meta_get PORT)" = "$REPLY" ] && svc_is_active; then
                PORT="$REPLY"
                return 0
            fi
            callout danger "端口 $REPLY/$_proto 已被占用。"
            continue
        fi
        PORT="$REPLY"
        return 0
    done
}

ask_listen() {
    msg "  监听地址："
    msg "  1) 全部（IPv4 + IPv6）"
    msg "  2) 仅 IPv4（0.0.0.0）"
    msg "  3) 仅 IPv6（::）"
    msg "  0) 返回"
    ask "请选择" "1" || return 1
    case "$REPLY" in
        0) return 1 ;;
        2) LISTEN="0.0.0.0" ;;
        1|3) LISTEN="::" ;;
        *) callout warning "无效选择，已用全部。"; LISTEN="::" ;;
    esac
}


ask_remark() {
    while :; do
        ask "备注" "$1" || return 1
        has_ctrl "$REPLY" || { REMARK="$REPLY"; return 0; }
        callout warning "备注不能包含控制字符。"
    done
}

ask_domain_or_sni() {
    while :; do
        ask "$1" "$2" || return 1
        _v=$(trim "$REPLY")
        case "$_v" in
            ''|*[[:space:]]*) callout warning "不能为空或含空格。" ;;
            *) SNI="$_v"; DOMAIN="$_v"; return 0 ;;
        esac
    done
}

choose_cert_for_inbound() {
    _hint="${1:-}"
    msg "  证书来源："
    msg "  1) 使用已配置的证书"
    msg "  2) 生成自签名证书"
    msg "  3) 使用自定义证书"
    ask "请选择" "1" || return 1
    case "$REPLY" in
        1)
            # 重新加载，包含对 certs/ 目录的自动识别
            CERT_PATH=""; KEY_PATH=""; CERT_MODE=""
            install_state_load
            [ -n "$CERT_PATH" ] && [ -f "$CERT_PATH" ] && [ -f "$KEY_PATH" ] && return 0
            callout warning "没有可用的现有证书。"
            choose_cert_for_inbound "$_hint"
            return
            ;;
        2)
            ask "证书域名" "${_hint:-cloudflare.com}" || return 1
            cert_selfsigned "$(trim "$REPLY")" || return 1
            ;;
        3)
            cert_custom || return 1
            ;;
        *) callout warning "无效选择。"; return 1 ;;
    esac
    state_write
}

create_ss() {
    title "新建 Shadowsocks"
    msg "  加密方式："
    msg "  1) 2022-blake3-aes-128-gcm（推荐）"
    msg "  2) 2022-blake3-aes-256-gcm"
    msg "  3) 2022-blake3-chacha20-poly1305"
    ask "请选择" "1" || return 1
    case "$REPLY" in
        1) SS_METHOD="2022-blake3-aes-128-gcm" ;;
        2) SS_METHOD="2022-blake3-aes-256-gcm" ;;
        3) SS_METHOD="2022-blake3-chacha20-poly1305" ;;
        *) callout warning "无效选择。"; return 1 ;;
    esac
    ask_port tcp 8388 || return 1
    ask_listen || return 1
    SS_PASS=$(new_ss_key_for "$SS_METHOD")
    PROTO="ss"; TAG="ss-$PORT"
    ask_remark "SS-$PORT" || return 1
    callout warning "Shadowsocks 无前向保密，上游已弃用，建议优先 VLESS。"
    apply_meta
}

create_vless() {
    title "新建 VLESS"
    msg "  传输方式："
    msg "  1) RAW（TCP）"
    msg "  2) XHTTP"
    ask "请选择" "1" || return 1
    case "$REPLY" in
        1) TRANSPORT="raw" ;;
        2) TRANSPORT="xhttp" ;;
        *) callout warning "无效选择。"; return 1 ;;
    esac
    msg "  安全 / 加密："
    msg "  1) REALITY（无需域名，推荐）"
    msg "  2) TLS（证书）"
    msg "  3) VLESS Encryption（ENC）"
    msg "  4) 无（仅限内网）"
    ask "请选择" "1" || return 1
    case "$REPLY" in
        1) SEC="reality" ;;
        2) SEC="tls" ;;
        3) SEC="none"; ENC_MODE="x25519" ;;
        4) SEC="none" ;;
        *) callout warning "无效选择。"; return 1 ;;
    esac

    UUID=$(gen_uuid)
    [ -n "$UUID" ] || { callout danger "生成 UUID 失败。"; return 1; }

    case "$SEC" in
        reality)
            ask "REALITY 目标（host:port）" "www.cloudflare.com:443" || return 1
            REALITY_TARGET=$(trim "$REPLY")
            case "$REALITY_TARGET" in
                *:*) ;;
                *) callout warning "格式应为 host:port，已用默认值。"; REALITY_TARGET="www.cloudflare.com:443" ;;
            esac
            ask "SNI" "${REALITY_TARGET%:*}" || return 1
            SNI=$(trim "$REPLY")
            [ -z "$SNI" ] && SNI="${REALITY_TARGET%:*}"
            _keys=$(gen_x25519) || { callout danger "生成 X25519 密钥失败。"; return 1; }
            REALITY_PRIV="${_keys% *}"
            REALITY_PUB="${_keys#* }"
            REALITY_SID=$(hex_shortid)
            # XTLS Vision 仅适用于 RAW
            [ "$TRANSPORT" = "raw" ] && FLOW="xtls-rprx-vision"
            ;;
        tls)
            ask_domain_or_sni "TLS 域名（SNI）" "" || return 1
            choose_cert_for_inbound "$SNI" || return 1
            ;;
        none)
            if [ -n "$ENC_MODE" ]; then
                callout info "正在生成 VLESS Encryption 密钥..."
                _enc=$(gen_vlessenc) || { callout danger "生成 VLESS Encryption 密钥失败。"; return 1; }
                ENC_DEC="${_enc% *}"
                ENC_ENC="${_enc#* }"
            else
                callout danger "无加密 VLESS 仅限可信内网。"
                confirm "仍要继续？" n || return 1
            fi
            ;;
    esac

    _def_port=443
    [ "$TRANSPORT" = "xhttp" ] && [ "$SEC" = "tls" ] && _def_port=2053
    ask_port tcp "$_def_port" || return 1
    if [ "$TRANSPORT" = "xhttp" ]; then
        ask "XHTTP 路径" "/$(rand_xhex 6)" || return 1
        XHTTP_PATH=$(trim "$REPLY")
        case "$XHTTP_PATH" in /*) ;; *) XHTTP_PATH="/$XHTTP_PATH" ;; esac
        ask "XHTTP Host（留空不校验）" "${SNI:-}" || return 1
        XHTTP_HOST=$(trim "$REPLY")
        msg "  XHTTP 模式："
        msg "  1) auto   2) packet-up   3) stream-up   4) stream-one"
        ask "请选择" "1" || return 1
        case "$REPLY" in
            2) XHTTP_MODE="packet-up" ;;
            3) XHTTP_MODE="stream-up" ;;
            4) XHTTP_MODE="stream-one" ;;
            *) XHTTP_MODE="auto" ;;
        esac
        if [ "$SEC" = "tls" ] && confirm "启用 HTTP/3（QUIC，UDP）？" n; then
            ALPN_H3="1"
            callout warning "HTTP/3 监听 UDP $PORT，请放行防火墙。"
        fi
    fi
    ask_listen || return 1
    PROTO="vless"
    case "$SEC" in
        reality) TAG="vless-reality-$PORT" ;;
        tls)     TAG="vless-tls-$PORT" ;;
        *)       [ -n "$ENC_MODE" ] && TAG="vless-enc-$PORT" || TAG="vless-$PORT" ;;
    esac
    ask_remark "$TAG" || return 1
    apply_meta
}

create_hysteria() {
    title "新建 Hysteria v2"
    callout important "Hysteria v2 固定使用 TLS + HTTP/3（UDP）。"
    ask_port udp 8443 || return 1
    ask_listen || return 1
    ask_domain_or_sni "TLS 域名（SNI）" "" || return 1
    choose_cert_for_inbound "$SNI" || return 1
    HY_AUTH=$(rand_token 18)
    PROTO="hysteria"; SEC="tls"; TAG="hysteria-$PORT"
    ask_remark "$TAG" || return 1
    apply_meta
}

create_inbound_menu() {
    while :; do
        title "新建入站"
        msg "  1) Shadowsocks（SS2022）"
        msg "  2) VLESS（RAW / XHTTP + REALITY / TLS / ENC）"
        msg "  3) Hysteria v2（TLS + HTTP/3）"
        msg "  0) 返回"
        ask "请选择" "0" || return 1
        case "$REPLY" in
            0) return 1 ;;
            1) reset_meta_vars; create_ss; return $? ;;
            2) reset_meta_vars; create_vless; return $? ;;
            3) reset_meta_vars; create_hysteria; return $? ;;
            *) callout warning "无效选择。" ;;
        esac
    done
}

# ---------- 入站管理 ----------
show_inbound() {
    if ! meta_exists; then
        callout info "当前没有入站。"
        return 1
    fi
    meta_load
    title "当前入站"
    row "协议" "$PROTO"
    row "标签" "$TAG"
    row "监听" "$(ip_authority "$LISTEN"):$PORT"
    case "$PROTO" in
        ss)
            row "加密" "$SS_METHOD"
            row "密码" "$SS_PASS"
            ;;
        vless)
            row "传输" "$TRANSPORT"
            row "安全" "$SEC"
            row "UUID" "$UUID"
            [ -n "$FLOW" ] && row "流控" "$FLOW"
            if [ "$SEC" = "reality" ]; then
                row "目标" "$REALITY_TARGET"
                row "SNI" "$SNI"
                row "公钥" "$REALITY_PUB"
                row "ShortId" "$REALITY_SID"
            fi
            if [ -n "$ENC_DEC" ]; then
                row "ENC 模式" "${ENC_MODE:-x25519}"
                row "ENC 加密串" "$ENC_ENC"
            fi
            [ -n "$CERT_PATH" ] && [ "$SEC" = "tls" ] && row "证书" "$CERT_PATH"
            if [ "$TRANSPORT" = "xhttp" ]; then
                row "路径" "$XHTTP_PATH"
                [ -n "$XHTTP_HOST" ] && row "Host" "$XHTTP_HOST"
                row "模式" "$XHTTP_MODE"
                [ "$ALPN_H3" = "1" ] && row "HTTP/3" "已启用（UDP）"
            fi
            ;;
        hysteria)
            row "认证码" "$HY_AUTH"
            row "证书" "$CERT_PATH"
            row "SNI" "$SNI"
            ;;
    esac
    hr
    row "备注" "$REMARK"
    print_links
}

delete_inbound() {
    if ! meta_exists; then
        callout info "当前没有入站。"
        return 1
    fi
    meta_load
    callout warning "即将删除：$TAG（$PROTO $(ip_authority "$LISTEN"):$PORT）"
    confirm "确认删除？" n || return 1
    rm -f "$META_FILE"
    apply_empty_config
    svc_is_active && svc_restart >/dev/null 2>&1
    callout tip "入站已删除。"
}

# ---------- 菜单 ----------
cert_menu() {
    while :; do
        title "证书管理"
        msg "  1) 生成自签名证书"
        msg "  2) 使用自定义证书"
        msg "  3) 查看当前证书"
        msg "  0) 返回"
        ask "请选择" "0" || return 0
        case "$REPLY" in
            0) return 0 ;;
            1)
                ask "证书域名（可填 IP）" "cloudflare.com" || { pause; continue; }
                cert_selfsigned "$(trim "$REPLY")" && state_write
                ;;
            2) cert_custom && state_write ;;
            3) cert_show ;;
            *) callout warning "无效选择。" ;;
        esac
        pause
    done
}

cert_show() {
    [ -f "$STATE_FILE" ] || { callout info "尚无证书。"; return 1; }
    _cert=$(meta_get CERT_PATH "$STATE_FILE")
    _key=$(meta_get KEY_PATH "$STATE_FILE")
    title "当前证书"
    row "模式" "$(meta_get CERT_MODE "$STATE_FILE" | sed 's/^$/无/')"
    [ -n "$_cert" ] && row "证书" "$_cert"
    [ -n "$_key" ] && row "私钥" "$_key"
    if [ -n "$_cert" ] && [ -f "$_cert" ] && have_cmd openssl; then
        openssl x509 -in "$_cert" -noout -subject -dates 2>/dev/null | sed 's/^/  /'
        blank
    fi
    _pin=$(cert_pin "$_cert")
    [ -n "$_pin" ] && row "指纹" "$_pin"
}

service_menu() {
    while :; do
        title "服务控制"
        msg "  1) 启动"
        msg "  2) 停止"
        msg "  3) 重启"
        msg "  4) 状态"
        msg "  5) 日志"
        msg "  0) 返回"
        ask "请选择" "0" || return 0
        case "$REPLY" in
            0) return 0 ;;
            1) svc_start; pause ;;
            2) svc_stop; pause ;;
            3) svc_restart; pause ;;
            4) svc_status_text; pause ;;
            5) svc_logs; pause ;;
            *) callout warning "无效选择。" ;;
        esac
    done
}

status_line() {
    if [ -x "$XRAY_BIN" ]; then
        _v=$("$XRAY_BIN" version 2>/dev/null | head -1 | sed 's/^Xray \([^ ]*\).*/\1/')
        _st="未运行"; svc_is_active && _st="运行中"
        _inb="无"
        if meta_exists; then
            _inb="$(meta_get PROTO):$(meta_get PORT)"
        fi
        printf '%s  核心 %s   服务 %s   入站 %s%s\n' "$C_DIM" "${_v:-未知}" "$_st" "$_inb" "$C_RESET"
    else
        printf '%s  未安装 Xray-core%s\n' "$C_DIM" "$C_RESET"
    fi
}

main_menu() {
    while :; do
        title "Xray-core 管理脚本 v$VERSION"
        status_line
        hr
        msg "  1) 安装 / 重装 Xray-core"
        msg "  2) 更新 Xray-core"
        msg "  3) 新建入站"
        msg "  4) 查看入站与分享链接"
        msg "  5) 删除入站"
        msg "  6) 证书管理"
        msg "  7) 服务控制"
        msg "  8) 卸载"
        msg "  0) 退出"
        ask "请选择" "0" || exit 0
        case "$REPLY" in
            0) exit 0 ;;
            1|2|3|5|6|8)
                if ! is_root; then callout danger "需要 root 权限。"; continue; fi
                ;;
        esac
        case "$REPLY" in
            0) exit 0 ;;
            1) install_or_update_xray install; pause ;;
            2)
                if [ ! -x "$XRAY_BIN" ]; then callout warning "尚未安装 Xray-core。"; pause; continue; fi
                install_or_update_xray update; pause
                ;;
            3)
                if [ ! -x "$XRAY_BIN" ]; then
                    callout warning "尚未安装 Xray-core。"
                    pause; continue
                fi
                if meta_exists && ! confirm "单入站模式：新建将替换现有入站（$(meta_get TAG)），继续？" n; then
                    pause; continue
                fi
                if create_inbound_menu; then
                    if ! svc_is_active; then
                        callout info "入站已创建，服务尚未启动。"
                        if confirm "启动服务？" y; then
                            svc_start
                            sleep 1
                            if svc_is_active; then
                                callout tip "服务已启动。"
                            else
                                callout danger "服务启动失败，请查看日志。"
                            fi
                        fi
                    fi
                    show_inbound
                fi
                pause
                ;;
            4) show_inbound; pause ;;
            5) delete_inbound; pause ;;
            6) cert_menu ;;
            7) service_menu ;;
            8)
                if confirm "确定要卸载 Xray-core 吗？" n; then
                    uninstall_all
                    pause
                fi
                ;;
            *) callout warning "无效选择。" ;;
        esac
    done
}

main() {
    if ! is_root; then
        callout danger "请以 root 运行本脚本。"
        exit 1
    fi
    mkdir -p "$CONF_DIR" "$STAGE_DIR" "$LOG_DIR"
    chmod 700 "$CONF_DIR" "$STAGE_DIR" 2>/dev/null
    install_state_load || true
    INIT_SYS=$(detect_init)
    trap 'lock_release; rm -rf "$STAGE_DIR"/.latest.$$ "$STAGE_DIR"/extract.$$ 2>/dev/null' EXIT INT TERM
    main_menu
}

# 供测试加载函数库时跳过菜单入口
if [ "${XRAY_MANAGER_NO_MAIN:-0}" != "1" ]; then
    main "$@"
fi
