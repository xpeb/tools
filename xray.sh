#!/bin/sh
# =============================================================================
#  Xray-core 极简交互式管理脚本
#  兼容: Debian / Ubuntu (systemd) · Alpine (OpenRC)
#  入站: Shadowsocks / VLESS / Hysteria v2
#  传输: RAW / XHTTP (含 HTTP/3)   安全: REALITY / TLS / VLESS Encryption
# =============================================================================
# shellcheck disable=SC3043  # local 在 dash 与 busybox ash 可用
# shellcheck disable=SC1111  # 中文引号为界面文案
# 输出约定: 内容 → stdout；提示与读取 → stderr

umask 077

VERSION="1.0.0"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
CONF_DIR="${CONF_DIR:-/usr/local/etc/xray}"
CONF_FILE="$CONF_DIR/config.json"
META_FILE="$CONF_DIR/inbound.meta"        # 旧版单入站文件，仅用于一次性迁移
INB_DIR="$CONF_DIR/inbounds"              # 多入站：每个入站一个 <id>.meta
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

META_KEYS="TAG PROTO PORT LISTEN TRANSPORT SS_METHOD SS_PASS SS_NETWORK SEC SNI DOMAIN XHTTP_PATH XHTTP_HOST XHTTP_MODE ALPN_H3 UUID FLOW ENC_MODE ENC_DEC ENC_ENC REALITY_TARGET REALITY_SID REALITY_PRIV REALITY_PUB CERT_MODE CERT_PATH KEY_PATH REMARK HY_AUTH HY_UDP_IDLE HY_MASQ"

# ---- 运行时全局（probe_all / state_load 填充） ----
INIT_SYS=""
ARCH=""
XRAY_VER=""
XRAY_VERSION_DISPLAY=""
LOCK_HELD=0
RUN_DIR=""
TX_DIR=""
TX_OP=""
TX_WAS_ACTIVE=0
TX_CONFIG_CHANGED=0
TX_INB_ID=""
TX_BIN_NEW=""
TX_BIN_BAK=""
CERT_TEST_TMP=""
WGET_FAM=0
CLEAR_NEXT=1

# ---------- §0 颜色 ----------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$(printf '\033[0m'); C_BLUE=$(printf '\033[34m'); C_GREEN=$(printf '\033[32m')
    C_MAGENTA=$(printf '\033[35m'); C_YELLOW=$(printf '\033[33m'); C_RED=$(printf '\033[31m')
    C_BOLD=$(printf '\033[1m'); C_DIM=$(printf '\033[2m')
else
    C_RESET=""; C_BLUE=""; C_GREEN=""; C_MAGENTA=""; C_YELLOW=""; C_RED=""; C_BOLD=""; C_DIM=""
fi

# ---------- §1 输出 ----------
# 显示宽度：UTF-8 字符数 * 2 - ASCII 字节数（ASCII 1 列，中文 2 列）
disp_w() {
    _a=$(printf '%s' "$1" | LC_ALL=C tr -d '\200-\377' | wc -c | tr -d ' ')
    _c=$(printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | wc -c | tr -d ' ')
    printf '%s' $(( 2 * _c - _a ))
}

# 左对齐键值行，标签列宽 10
row() {
    _pad=$(( 10 - $(disp_w "$1") ))
    [ "$_pad" -lt 1 ] && _pad=1
    printf '  %s%*s %s\n' "$1" "$_pad" "" "$2"
}

# 唯一分级输出；单行零 fork，多行仅输出、不写全局
callout() {
    _lv=$1; shift
    case "$_lv" in
        info)      _lbl='[信息]'; _col="$C_BLUE" ;;
        tip)       _lbl='[提示]'; _col="$C_GREEN" ;;
        important) _lbl='[重要]'; _col="$C_MAGENTA" ;;
        warning)   _lbl='[警告]'; _col="$C_YELLOW" ;;
        danger)    _lbl='[危险]'; _col="$C_RED" ;;
        *)         _lbl='[信息]'; _col="$C_BLUE" ;;
    esac
    case "$*" in
        *"
"*)
            printf '%s' "$*" | {
                _first=1
                while IFS= read -r _line || [ -n "$_line" ]; do
                    if [ "$_first" = 1 ]; then
                        printf '%s  ┃%s %s%s%s %s\n' "$_col" "$C_RESET" "$_col" "$_lbl" "$C_RESET" "$_line"
                        _first=0
                    else
                        printf '%s  ┃%s        %s\n' "$_col" "$C_RESET" "$_line"
                    fi
                done
            }
            ;;
        *) printf '%s  ┃%s %s%s%s %s\n' "$_col" "$C_RESET" "$_col" "$_lbl" "$C_RESET" "$*" ;;
    esac
}

msg()  { printf '%s\n' "$*"; }
blank() { printf '\n'; }
hr()   { printf '  %s\n' "────────────────────────────────────────"; }
title() { blank; printf '  %s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; hr; }

# 清屏原语：仅 tty 生效
scr_clear() {
    [ -t 1 ] || return 0
    if have_cmd clear; then
        clear 2>/dev/null
    else
        printf '\033[H\033[2J'
    fi
}

# 重绘菜单面板：仅在「进入/返回菜单」时清屏，操作输出保留在屏幕上。
# CLEAR_NEXT 由菜单入口与父菜单在子菜单返回后置 1
redraw() {
    [ "$CLEAR_NEXT" = 1 ] || return 0
    CLEAR_NEXT=0
    scr_clear
}

# ---------- §2 输入 / 菜单 ----------
# 读取一行到 REPLY；EOF 返回 1
ask() {
    _prompt=$1; _def=${2:-}
    if [ -n "$_def" ]; then
        printf '  %s%s%s [%s]: ' "$C_DIM" "$_prompt" "$C_RESET" "$_def" >&2
    else
        printf '  %s%s%s: ' "$C_DIM" "$_prompt" "$C_RESET" >&2
    fi
    if IFS= read -r REPLY; then
        [ -z "$REPLY" ] && REPLY=$_def
        return 0
    fi
    printf '\n' >&2
    callout warning "输入已结束。"
    return 1
}

confirm() {
    _prompt=$1; _def=${2:-n}
    while :; do
        if [ "$_def" = y ]; then
            printf '  %s%s%s [Y/n]: ' "$C_DIM" "$_prompt" "$C_RESET" >&2
        else
            printf '  %s%s%s [y/N]: ' "$C_DIM" "$_prompt" "$C_RESET" >&2
        fi
        if ! IFS= read -r _ans; then
            printf '\n' >&2
            return 1
        fi
        case "$_ans" in
            "") [ "$_def" = y ] && return 0 || return 1 ;;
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

# 选项序号规整：去掉前导 0（dash 算术会把 08 当非法八进制）；非法输入返回 1
num_norm() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    _n=$1
    while :; do
        case "$_n" in
            0?*) _n=${_n#0} ;;
            *) break ;;
        esac
    done
    [ "${#_n}" -le 5 ] || return 1
    REPLY=${_n:-0}
}

# menu <0项文字> <默认序号> <条目...>；成功时 REPLY=1..n
# 菜单项与状态行「核心」同列（2 空格），保持整屏左对齐
menu() {
    _m_zero=$1; _m_def=$2; shift 2
    _m_n=$#; _m_i=0
    for _m_item in "$@"; do
        _m_i=$((_m_i + 1))
        printf '  %d) %s\n' "$_m_i" "$_m_item"
    done
    printf '  0) %s\n' "$_m_zero"
    while :; do
        ask "请选择" "$_m_def" || return 1
        num_norm "$REPLY" || { callout warning "请输入 0-$_m_n。"; continue; }
        _m_sel=$REPLY
        [ "$_m_sel" -eq 0 ] && return 1
        [ "$_m_sel" -ge 1 ] && [ "$_m_sel" -le "$_m_n" ] && { REPLY=$_m_sel; return 0; }
        callout warning "请输入 0-$_m_n。"
    done
}

# pick_from <默认序号> "value|label" ...；成功时 REPLY=value，0 返回 1
pick_from() {
    _p_def=$1; shift
    _p_n=$#; _p_i=0
    for _p_pair in "$@"; do
        _p_i=$((_p_i + 1))
        printf '  %d) %s\n' "$_p_i" "${_p_pair#*|}"
    done
    printf '  0) 返回\n'
    while :; do
        ask "请选择" "$_p_def" || return 1
        num_norm "$REPLY" || { callout warning "无效选择。"; continue; }
        [ "$REPLY" -eq 0 ] && return 1
        if [ "$REPLY" -lt 1 ] || [ "$REPLY" -gt "$_p_n" ]; then
            callout warning "无效选择。"
            continue
        fi
        _p_pick=$REPLY
        shift $((_p_pick - 1))
        REPLY=${1%%|*}
        return 0
    done
}

# pick_lines <默认> <producer>：producer 每行输出 "value|label"
pick_lines() {
    _pl_def=$1
    _pl_out=$($2) || return 1
    [ -n "$_pl_out" ] || return 1
    set -f
    _pl_ifs=$IFS
    IFS='
'
    # shellcheck disable=SC2086
    set -- $_pl_out
    IFS=$_pl_ifs
    set +f
    pick_from "$_pl_def" "$@"
}

# ---------- §3 环境探测 ----------
have_cmd() { command -v "$1" >/dev/null 2>&1; }
is_root() { [ "$(id -u)" = "0" ]; }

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

asset_name() {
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

probe_all() {
    INIT_SYS=$(detect_init)
    ARCH=$(asset_name 2>/dev/null)
    # busybox wget 不支持 -4/-6；结果缓存到全局（ip_probe 在 $(...) 中调用，无法回写）
    WGET_FAM=0
    if ! have_cmd curl && have_cmd wget && wget --help 2>&1 | grep -q 'inet4-only'; then
        WGET_FAM=1
    fi
}

# 指定地址族查询公网 IP；该族不可用时返回空
ip_probe() {
    _fam=$1; _ip=""
    if [ "$_fam" = 4 ]; then
        _urls="https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip"
    else
        _urls="https://api6.ipify.org https://ipv6.icanhazip.com https://ifconfig.me/ip"
    fi
    for _u in $_urls; do
        if have_cmd curl; then
            _ip=$(curl -"$_fam" -fsS --connect-timeout 6 --max-time 10 "$_u" 2>/dev/null | head -1 | tr -d '[:space:]')
        elif have_cmd wget; then
            # busybox wget 不支持 -4/-6；此时靠 api6/ipv4 域名自身的地址族兜底
            if [ "${WGET_FAM:-0}" = 1 ]; then
                _ip=$(wget -"$_fam" -q -T 10 -O - "$_u" 2>/dev/null | head -1 | tr -d '[:space:]')
            else
                _ip=$(wget -q -T 10 -O - "$_u" 2>/dev/null | head -1 | tr -d '[:space:]')
            fi
        fi
        case "$_fam" in
            4) case "$_ip" in
                   ''|*[!0-9.]*) _ip="" ;;
                   *.*.*.*.*)    _ip="" ;;   # 4 个以上点
                   *.*.*.*)      ;;          # 恰好 3 个点
                   *)            _ip="" ;;
               esac ;;
            6) case "$_ip" in
                   ''|*[!0-9a-fA-F:.]*) _ip="" ;;
                   *:*:*)               ;;   # 至少 2 个冒号
                   *)                   _ip="" ;;
               esac ;;
        esac
        [ -n "$_ip" ] && break
    done
    [ -n "$_ip" ] && printf '%s' "$_ip"
}

# 输出全部可用直连地址：TLS 有域名时仅域名，否则 IPv4 与 IPv6 各一条
link_hosts() {
    if [ -n "${DOMAIN:-}" ] && [ "$SEC" = tls ]; then
        printf '%s\n' "$DOMAIN"
        return 0
    fi
    _v4=$(ip_probe 4)
    _v6=$(ip_probe 6)
    if [ -z "$_v4" ] && [ -z "$_v6" ]; then
        while :; do
            ask "无法自动获取公网 IP，请手动输入服务器地址" "" || return 1
            _mh=$(trim "$REPLY")
            if [ -n "$_mh" ] && ! has_ctrl "$_mh" && ! has_space "$_mh"; then
                printf '%s\n' "$_mh"
                return 0
            fi
            callout warning "地址无效。"
        done
    fi
    [ -n "$_v4" ] && printf '%s\n' "$_v4"
    [ -n "$_v6" ] && printf '%s\n' "$_v6"
    return 0
}

# ---------- §4 编解码 ----------
trim() {
    _t=$1
    _t=${_t#"${_t%%[![:space:]]*}"}
    _t=${_t%"${_t##*[![:space:]]}"}
    printf '%s' "$_t"
}

has_ctrl() {
    case "$1" in
        *[[:cntrl:]]*) return 0 ;;
        *) return 1 ;;
    esac
}

has_space() {
    case "$1" in
        *[[:space:]]*) return 0 ;;
        *) return 1 ;;
    esac
}

json_escape() {
    printf '%s' "$1" | awk 'BEGIN { ORS = "" }
        {
            gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, "\\t"); gsub(/\r/, "")
            out = ""
            n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (c ~ /[\001-\037]/) { out = out sprintf("\\u%04x", index("\001\002\003\004\005\006\007\010\t\n\013\014\r\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037", c)) }
                else { out = out c }
            }
            print out
        }'
}

# URL 编码（按字节，LC_ALL=C 保证 UTF-8 正确处理）
urlencode() {
    printf '%s' "$1" | LC_ALL=C awk '
        BEGIN { for (i = 1; i < 256; i++) { c = sprintf("%c", i); if (c !~ /[A-Za-z0-9._~-]/) T[c] = sprintf("%%%02X", i) } }
        { n = length($0); for (i = 1; i <= n; i++) { c = substr($0, i, 1); printf "%s", (c in T) ? T[c] : c } }
    '
}

# 查询串累积：q_add <key> <value>；q_render 一次编码
q_add() {
    QUERY="${QUERY:+$QUERY&}$1=$(urlencode "$2")"
}

q_render() { printf '%s' "$QUERY"; }

b64url() {
    printf '%s' "$1" | base64 | tr -d '\r\n' | tr '+/' '-_' | sed 's/=*$//'
}

port_valid() {
    case "$1" in ''|*[!0-9]*|0*) return 1 ;; esac
    [ "${#1}" -le 5 ] || return 1
    [ "$1" -le 65535 ] 2>/dev/null
}

port_in_use() {
    _pf=$1; _flag=-ltn
    [ "${2:-tcp}" = udp ] && _flag=-lun
    if have_cmd ss; then
        ss "$_flag" 2>/dev/null | awk -v p=":$_pf" '$4 ~ p"$" {f = 1} END {exit !f}'
    elif have_cmd netstat; then
        netstat "$_flag" 2>/dev/null | awk -v p=":$_pf" '$4 ~ p"$" {f = 1} END {exit !f}'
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

# 主机名校验（SNI / 域名 / REALITY target 主机部分）
# 带冒号的 IPv6 字面量不作为主机名接受（REALITY target 与 SNI 都不需要）
host_valid() {
    case "$1" in
        ''|*[[:space:]]*|*'/'*|*'#'*|*'?'*|*'@'*|*'['*|*']'*|*:*|*'|'*|*'"'*|*"'"*|*'*'*|*\\*|*'%'*) return 1 ;;
    esac
    [ "${#1}" -le 253 ]
}

hex_shortid() { head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
rand_ss_key() { head -c "$1" /dev/urandom | base64 | tr -d '\r\n'; }
rand_token()  { head -c "${1:-18}" /dev/urandom | base64 | tr -d '\r\n+/=' | cut -c1-24; }
rand_xhex()   { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# ---------- §4b 密钥（依赖 xray 二进制） ----------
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
        /^Authentication: X25519/ { x = 1 }
        /^Authentication: ML-KEM-768/ { x = 0 }
        x && /"decryption":/ { s = $0; sub(/.*"decryption":[[:space:]]*"/, "", s); sub(/".*/, "", s); dec = s }
        x && /"encryption":/ { s = $0; sub(/.*"encryption":[[:space:]]*"/, "", s); sub(/".*/, "", s); enc = s }
        END { if (dec != "" && enc != "") printf "%s %s", dec, enc; else exit 1 }
    '
}

new_ss_key_for() {
    case "$1" in
        2022-blake3-aes-128-gcm) rand_ss_key 16 ;;
        *) rand_ss_key 32 ;;
    esac
}

# ---------- §5 持久化 ----------
kv_get() {
    [ -f "$1" ] || return 0
    awk -v k="$2" -F= '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$1"
}

# 入站元数据：一个入站一个文件 $INB_DIR/<id>.meta；id 即文件名（不含 .meta）
# 入站集合的排序即文件名字典序，保证每次渲染顺序一致
meta_has() { [ "$(inb_count)" -gt 0 ]; }

# inb_ids [目录]：列出入站 id（字典序）
inb_ids() {
    _dir=${1:-$INB_DIR}
    [ -d "$_dir" ] || return 0
    for _f in "$_dir"/*.meta; do
        [ -f "$_f" ] || continue
        _b=${_f##*/}
        printf '%s\n' "${_b%.meta}"
    done
}

inb_count() {
    _n=0
    for _i in $(inb_ids); do _n=$((_n + 1)); done
    printf '%s' "$_n"
}

inb_path() { printf '%s/%s.meta' "$INB_DIR" "$1"; }

inb_exists() { [ -n "${1:-}" ] && [ -s "$(inb_path "$1")" ]; }

# 下一个可用入站 id：inb1、inb2……
inb_next_id() {
    _n=1
    while [ -e "$(inb_path "inb$_n")" ]; do _n=$((_n + 1)); done
    printf 'inb%s' "$_n"
}

meta_reset() {
    TAG=""; PROTO=""; PORT=""; LISTEN="::"; TRANSPORT=""
    SS_METHOD=""; SS_PASS=""; SS_NETWORK="tcp,udp"
    SEC=""; SNI=""; DOMAIN=""; XHTTP_PATH="/"; XHTTP_HOST=""; XHTTP_MODE="auto"; ALPN_H3="0"
    UUID=""; FLOW=""; ENC_MODE=""; ENC_DEC=""; ENC_ENC=""
    REALITY_TARGET=""; REALITY_SID=""; REALITY_PRIV=""; REALITY_PUB=""
    CERT_MODE=""; CERT_PATH=""; KEY_PATH=""; REMARK=""
    HY_AUTH=""; HY_UDP_IDLE="60"; HY_MASQ="404"
}

# meta_load [文件]：默认载入 $INB_ID 对应文件
meta_load() {
    _src=${1:-$(inb_path "${INB_ID:-}")}
    [ -s "$_src" ] || return 1
    meta_reset
    while IFS= read -r _l || [ -n "$_l" ]; do
        _k=${_l%%=*}; _v=${_l#*=}
        case " $META_KEYS " in
            *" $_k "*) eval "$_k=\$_v" ;;
        esac
    done < "$_src"
    : "${LISTEN:=::}"
    : "${HY_UDP_IDLE:=60}"
    : "${HY_MASQ:=404}"
    return 0
}

# meta_write [文件]：默认写入当前 INB_ID
meta_write() {
    _out=${1:-$(inb_path "${INB_ID:-}")}
    : > "$_out" || return 1
    for _k in $META_KEYS; do
        eval "_v=\${$_k-}"
        printf '%s=%s\n' "$_k" "$_v" >> "$_out"
    done
}

# 一行摘要：<tag>（proto:port）
inb_summary() {
    _f=$(inb_path "$1")
    [ -s "$_f" ] || return 1
    awk -F= '
        $1 == "TAG"   { t = $2 }
        $1 == "PROTO" { p = $2 }
        $1 == "PORT"  { o = $2 }
        END { if (t == "") exit 1; printf "%s（%s:%s）", t, p, o }
    ' "$_f"
}

# 旧版单入站文件迁移为 inbounds/inb1.meta（只做一次，成功后重命名原文件）
migrate_meta() {
    [ -s "$META_FILE" ] || return 0
    [ -d "$INB_DIR" ] && [ -n "$(inb_ids)" ] && return 0
    mkdir -p "$INB_DIR" && chmod 700 "$INB_DIR" || return 1
    cp -p "$META_FILE" "$(inb_path inb1)" || return 1
    chmod 600 "$(inb_path inb1)" 2>/dev/null
    mv -f "$META_FILE" "$META_FILE.migrated" 2>/dev/null || rm -f "$META_FILE"
    return 0
}

state_load() {
    [ -f "$STATE_FILE" ] || return 1
    while IFS= read -r _l || [ -n "$_l" ]; do
        _k=${_l%%=*}; _v=${_l#*=}
        case "$_k" in
            XRAY_VERSION) XRAY_VERSION_DISPLAY=$_v ;;
            ASSET)        : ;;
            INIT_SYS)     : ;;   # 以 probe_all 现场探测为准
            CERT_MODE)    CERT_MODE=$_v ;;
            CERT_PATH)    CERT_PATH=$_v ;;
            KEY_PATH)     KEY_PATH=$_v ;;
        esac
    done < "$STATE_FILE"
    return 0
}

state_write() {
    _out=${1:-$STATE_FILE}
    {
        printf 'XRAY_VERSION=%s\n' "${XRAY_VERSION_DISPLAY:-$XRAY_VER}"
        printf 'ASSET=%s\n' "${ARCH:-}"
        printf 'INIT_SYS=%s\n' "${INIT_SYS:-}"
        printf 'CERT_MODE=%s\n' "${CERT_MODE:-}"
        printf 'CERT_PATH=%s\n' "${CERT_PATH:-}"
        printf 'KEY_PATH=%s\n' "${KEY_PATH:-}"
    } > "$_out" || return 1
    chmod 600 "$_out" 2>/dev/null
}

# ---------- §6 表单状态 ----------
form_reset() {
    meta_reset
    FLOW=""; ENC_MODE=""
}

form_defaults() {
    SEC=$(proto_sec_default "$PROTO")
    TRANSPORT=$(proto_transport_default "$PROTO")
    ALPN_H3=$(proto_h3_default "$PROTO")
    : "${LISTEN:=::}"
}

# 端口默认值：VLESS + XHTTP + TLS 用 2053，其余按协议
form_default_port() {
    if [ "$PROTO" = vless ] && [ "$TRANSPORT" = xhttp ] && [ "$SEC" = tls ]; then
        printf '2053'
    else
        proto_default_port "$PROTO"
    fi
}

proto_default_tag() {
    case "$PROTO" in
        ss)       printf 'SS-%s' "$PORT" ;;
        vless)    case "$SEC" in
                      reality) printf 'vless-reality-%s' "$PORT" ;;
                      tls)     printf 'vless-tls-%s' "$PORT" ;;
                      *)       printf 'vless-enc-%s' "$PORT" ;;
                  esac ;;
        hysteria) printf 'hysteria-%s' "$PORT" ;;
    esac
}

# ---------- §7 协议描述 ----------
proto_ids() {
    printf '%s\n' \
        'ss|Shadowsocks' \
        'vless|VLESS' \
        'hysteria|Hysteria'
}

proto_label() {
    case "$1" in
        ss)       printf 'Shadowsocks（SS2022）' ;;
        vless)    printf 'VLESS' ;;
        hysteria) printf 'Hysteria v2' ;;
        *) return 1 ;;
    esac
}

proto_wire() {
    case "$1" in
        ss) printf 'shadowsocks' ;;
        *)  printf '%s' "$1" ;;
    esac
}

proto_default_port() {
    case "$1" in
        ss)       printf '8388' ;;
        hysteria) printf '8443' ;;
        *)        printf '443' ;;
    esac
}

proto_socket() {
    case "$1" in
        hysteria) printf 'udp' ;;
        *)        printf 'tcp' ;;
    esac
}

proto_sec_default() {
    case "$1" in
        vless)    printf 'reality' ;;
        hysteria) printf 'tls' ;;
        *)        printf 'none' ;;
    esac
}

proto_transport_default() { printf 'raw'; }
proto_h3_default() { [ "$1" = hysteria ] && printf '1' || printf '0'; }

transport_choices() {
    case "$PROTO" in
        vless) printf '%s\n' 'raw|RAW（TCP）' 'xhttp|XHTTP（含 HTTP/3）' ;;
        *) return 1 ;;
    esac
}

sec_choices() {
    case "$PROTO" in
        vless) printf '%s\n' \
                   'reality|REALITY（无需域名，推荐）' \
                   'tls|TLS（证书）' \
                   'enc|VLESS Encryption（ENC）' ;;
        hysteria) printf '%s\n' 'tls|TLS（证书）' ;;
        *) return 1 ;;
    esac
}

cert_needed() { [ "$PROTO" = hysteria ] || [ "$SEC" = tls ]; }

# 该入站文件是否需要证书（不改动全局表单状态）
cert_needed_for() {
    awk -F= '
        $1 == "PROTO" { p = $2 }
        $1 == "SEC"   { s = $2 }
        END { exit !(p == "hysteria" || s == "tls") }
    ' "$1"
}

# 组合规则的唯一实现；失败时 printf 原因并返回 1
combo_check() {
    case "$PROTO" in
        ss) return 0 ;;
        hysteria)
            [ "$SEC" = tls ] || { printf 'Hysteria 必须使用 TLS'; return 1; }
            [ "$ALPN_H3" = 1 ] || { printf 'Hysteria 必须启用 HTTP/3'; return 1; }
            return 0 ;;
        vless) ;;
        *) printf '协议类型无效'; return 1 ;;
    esac
    [ "$SEC" = none ] && [ -z "$ENC_DEC" ] && { printf 'VLESS 必须选择 REALITY、TLS 或 ENC'; return 1; }
    [ -n "$ENC_DEC" ] && [ "$SEC" = reality ] && { printf 'VLESS Encryption 不能与 REALITY 同时使用'; return 1; }
    [ "$TRANSPORT" = xhttp ] && [ -n "$FLOW" ] && { printf 'XHTTP 传输不支持 XTLS Vision'; return 1; }
    [ "$SEC" = reality ] && [ "$ALPN_H3" = 1 ] && { printf 'REALITY 不支持 HTTP/3'; return 1; }
    return 0
}

# 入站详情中协议相关字段
# 证书模式的可读名
cert_mode_label() {
    case "${1:-}" in
        selfsigned) printf '自签名' ;;
        custom)     printf '自定义' ;;
        external)   printf '外部签发' ;;
        '')         printf '无' ;;
        *)          printf '%s' "$1" ;;
    esac
}

proto_view_body() {
    case "$PROTO" in
        ss)
            row "加密" "$SS_METHOD"
            row "密码" "$SS_PASS"
            row "网络" "${SS_NETWORK:-tcp,udp}"
            ;;
        vless)
            row "传输" "$TRANSPORT"
            row "安全" "$SEC"
            row "UUID" "$UUID"
            [ -n "$FLOW" ] && row "流控" "$FLOW"
            if [ "$SEC" = reality ]; then
                row "目标" "$REALITY_TARGET"
                row "SNI" "$SNI"
                row "公钥" "$REALITY_PUB"
                row "私钥" "$REALITY_PRIV"
                row "ShortId" "$REALITY_SID"
            fi
            if [ -n "$ENC_DEC" ]; then
                row "ENC 模式" "${ENC_MODE:-x25519}"
                row "ENC 解密串" "$ENC_DEC"
                row "ENC 加密串" "$ENC_ENC"
            fi
            if [ "$SEC" = tls ]; then
                row "域名" "${SNI:-$DOMAIN}"
                row "证书" "$(cert_mode_label "$CERT_MODE")"
                row "证书文件" "$CERT_PATH"
                row "私钥文件" "$KEY_PATH"
                if [ "$ALPN_H3" = 1 ]; then
                    row "ALPN" "h3"
                else
                    row "ALPN" "h2, http/1.1"
                fi
            fi
            if [ "$TRANSPORT" = xhttp ]; then
                row "路径" "$XHTTP_PATH"
                [ -n "$XHTTP_HOST" ] && row "Host" "$XHTTP_HOST"
                row "模式" "$XHTTP_MODE"
                [ "$ALPN_H3" = 1 ] && row "HTTP/3" "已启用（UDP）"
            fi
            ;;
        hysteria)
            row "传输" "Hysteria（HTTP/3）"
            row "安全" "tls"
            row "认证码" "$HY_AUTH"
            row "域名" "${SNI:-$DOMAIN}"
            row "证书" "$(cert_mode_label "$CERT_MODE")"
            row "证书文件" "$CERT_PATH"
            row "私钥文件" "$KEY_PATH"
            row "UDP 空闲" "${HY_UDP_IDLE:-60} 秒"
            row "伪装" "${HY_MASQ:-404}（返回 404）"
            ;;
    esac
}

# ---------- §8 JSON ----------
json_cert_pair() {
    printf '"certificates":[{"certificateFile":"%s","keyFile":"%s"}]' \
        "$(json_escape "$CERT_PATH")" "$(json_escape "$KEY_PATH")"
}

# json_sec_tls [h3]：不传参数时按 ALPN_H3 决定；hysteria 恒用 h3
json_sec_tls() {
    _h3=${1:-${ALPN_H3:-0}}
    if [ "$_h3" = 1 ]; then
        _alpn='"h3"'
    else
        _alpn='"h2","http/1.1"'
    fi
    printf ',"tlsSettings":{%s,"alpn":[%s]}' "$(json_cert_pair)" "$_alpn"
}

json_sec_reality() {
    printf ',"realitySettings":{"target":"%s","serverNames":["%s"],"privateKey":"%s","shortIds":["%s"],"xver":0}' \
        "$(json_escape "$REALITY_TARGET")" "$(json_escape "$SNI")" \
        "$(json_escape "$REALITY_PRIV")" "$(json_escape "$REALITY_SID")"
}

json_transport_xhttp() {
    _h=""
    [ -n "$XHTTP_HOST" ] && _h="\"host\":\"$(json_escape "$XHTTP_HOST")\","
    printf ',"xhttpSettings":{%s"path":"%s","mode":"%s"}' \
        "$_h" "$(json_escape "$XHTTP_PATH")" "$(json_escape "$XHTTP_MODE")"
}

json_proto_settings() {
    case "$PROTO" in
        ss)
            printf ',"settings":{"method":"%s","password":"%s","network":"%s"}' \
                "$(json_escape "$SS_METHOD")" "$(json_escape "$SS_PASS")" "$(json_escape "$SS_NETWORK")"
            ;;
        vless)
            printf ',"settings":{"decryption":"%s","clients":[{"id":"%s"' \
                "$(json_escape "${ENC_DEC:-none}")" "$(json_escape "$UUID")"
            [ -n "$FLOW" ] && printf ',"flow":"%s"' "$(json_escape "$FLOW")"
            printf '}]}'
            ;;
        hysteria)
            printf ',"settings":{"version":2,"users":[{"auth":"%s","email":"user@xray"}]}' \
                "$(json_escape "$HY_AUTH")"
            ;;
        *) return 1 ;;
    esac
}

json_stream() {
    [ "$PROTO" = ss ] && return 0
    if [ "$PROTO" = hysteria ]; then
        # 认证必须同时出现在 hysteriaSettings.auth，否则客户端返回 404
        printf ',"streamSettings":{"method":"hysteria","security":"tls"%s,"hysteriaSettings":{"version":2,"auth":"%s","udpIdleTimeout":%s' \
            "$(json_sec_tls 1)" "$(json_escape "$HY_AUTH")" "${HY_UDP_IDLE:-60}"
        case "${HY_MASQ:-404}" in
            ""|404) printf ',"masquerade":{"type":"404"}' ;;
        esac
        printf '}}'
        return 0
    fi
    printf ',"streamSettings":{"network":"%s","security":"%s"' "$TRANSPORT" "$SEC"
    case "$SEC" in
        reality) json_sec_reality ;;
        tls)     json_sec_tls ;;
    esac
    [ "$TRANSPORT" = xhttp ] && json_transport_xhttp
    printf '}'
}

build_inbound_json() {
    case "$PROTO" in ss|vless|hysteria) ;; *) return 1 ;; esac
    printf '{"tag":"%s","listen":"%s","port":%s,"protocol":"%s"' \
        "$(json_escape "$TAG")" "$(json_escape "$LISTEN")" "$PORT" "$(proto_wire "$PROTO")"
    json_proto_settings || return 1
    json_stream
    printf '}'
}

# build_config [输出文件] [入站目录]：遍历全部入站生成配置；默认 $CONF_FILE / $INB_DIR
# 全局段：日志 / DNS / 策略 / 路由（对所有入站生效）
# 不依赖 geoip/geosite 数据文件（本脚本不安装），私网与保留地址用显式 CIDR
build_config_common() {
    printf '{"log":{"loglevel":"warning","error":"%s/xray.log"},\n' "$LOG_DIR"
    printf '"dns":{"servers":["1.1.1.1","223.5.5.5"],"queryStrategy":"UseIP","disableCache":false},\n'
    printf '"policy":{"levels":{"0":{"handshake":4,"connIdle":300,"uplinkOnly":2,"downlinkOnly":5,"bufferSize":512}},"system":{"statsInboundUplink":false,"statsInboundDownlink":false}},\n'
    printf '"routing":{"domainStrategy":"IPIfNonMatch","rules":['
    printf '{"type":"field","ip":["127.0.0.0/8","10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","169.254.0.0/16","::1/128","fc00::/7","fe80::/10"],"outboundTag":"blocked"}]},\n'
}

build_config() {
    _out=${1:-$CONF_FILE}
    _src=${2:-$INB_DIR}
    _sep=""
    {
        build_config_common
        printf '"inbounds":['
        for _id in $(inb_ids "$_src"); do
            # 子 shell 载入，避免污染调用方的表单状态
            _json=$(
                meta_load "$_src/$_id.meta" || exit 1
                build_inbound_json
            ) || return 1
            [ -n "$_json" ] || return 1
            printf '%s%s' "$_sep" "$_json"
            _sep=","
        done
        printf '],\n'
        printf '"outbounds":[{"protocol":"freedom","tag":"direct"},{"protocol":"blackhole","tag":"blocked"}]}\n'
    } > "$_out"
}

# ---------- §9 分享链接 ----------
# 证书 DER 的 SHA-256（小写十六进制）；结果放入全局 CERT_PIN（函数在 $(...) 子 shell 中调用时缓存无效）
cert_pin() {
    _c=$1
    [ -f "$_c" ] || return 1
    if [ "$_c" = "${CERT_PIN_PATH:-}" ] && [ -n "${CERT_PIN:-}" ]; then
        return 0
    fi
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
    [ -n "$_h" ] || return 1
    CERT_PIN=$_h
    CERT_PIN_PATH=$_c
    return 0
}

link_vless() {
    QUERY=""
    q_add encryption "${ENC_ENC:-none}"
    if [ "$TRANSPORT" = xhttp ]; then
        q_add type xhttp
    else
        q_add type tcp
    fi
    case "$SEC" in
        reality)
            q_add security reality
            q_add sni "$SNI"
            q_add fp chrome
            q_add pbk "$REALITY_PUB"
            q_add sid "$REALITY_SID"
            ;;
        tls)
            q_add security tls
            q_add sni "${SNI:-$1}"
            if [ "$ALPN_H3" = 1 ]; then
                q_add alpn h3
            else
                q_add alpn 'h2,http/1.1'
            fi
            cert_pin "$CERT_PATH" && q_add pcs "$CERT_PIN"
            ;;
        *) q_add security none ;;
    esac
    [ -n "$FLOW" ] && q_add flow "$FLOW"
    if [ "$TRANSPORT" = xhttp ]; then
        q_add path "$XHTTP_PATH"
        q_add mode "$XHTTP_MODE"
        [ -n "$XHTTP_HOST" ] && q_add host "$XHTTP_HOST"
    fi
    printf 'vless://%s@%s:%s?%s#%s\n' "$UUID" "$(ip_authority "$1")" "$PORT" "$(q_render)" "$(urlencode "$REMARK")"
}

link_ss() {
    printf 'ss://%s@%s:%s#%s\n' "$(b64url "$SS_METHOD:$SS_PASS")" "$(ip_authority "$1")" "$PORT" "$(urlencode "$REMARK")"
}

link_hy2() {
    QUERY=""
    q_add sni "${SNI:-$1}"
    # 自签证书：跳过链校验并用指纹固定；外部签发证书保持默认校验
    case "$CERT_MODE" in
        selfsigned)
            q_add insecure 1
            cert_pin "$CERT_PATH" && q_add pinSHA256 "$CERT_PIN"
            ;;
    esac
    printf 'hysteria2://%s@%s:%s/?%s#%s\n' "$(urlencode "$HY_AUTH")" "$(ip_authority "$1")" "$PORT" "$(q_render)" "$(urlencode "$REMARK")"
}

print_links() {
    _hosts=$(link_hosts) || return 1
    blank
    callout tip "分享链接"
    for _h in $_hosts; do
        case "$PROTO" in
            vless)    printf '  %s\n' "$(link_vless "$_h")" ;;
            ss)       printf '  %s\n' "$(link_ss "$_h")" ;;
            hysteria) printf '  %s\n' "$(link_hy2 "$_h")" ;;
            *) continue ;;
        esac
    done
    blank
}

# ---------- §10 校验 ----------
validate_form() {
    _err=""
    case "$PROTO" in ss|vless|hysteria) ;; *) _err="协议类型无效" ;; esac
    port_valid "$PORT" || _err="端口无效"
    [ -n "$TAG" ] || _err="标签为空"
    # 与其他入站的端口冲突（同协议栈）必须在校验阶段拒绝
    if [ -z "$_err" ] && inb_port_taken "$PORT" "$(proto_socket "$PROTO")"; then
        _err="端口 $PORT 已被其他入站占用"
    fi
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
            case "$UUID" in
                ????????-????-????-????-????????????) ;;
                *) [ -n "$_err" ] || _err="UUID 格式无效" ;;
            esac
            if [ "$SEC" = reality ]; then
                [ -n "$REALITY_PRIV" ] || _err="REALITY 私钥为空"
                _tgt_host=${REALITY_TARGET%:*}
                _tgt_port=${REALITY_TARGET##*:}
                host_valid "$_tgt_host" || _err="REALITY 目标主机无效"
                port_valid "$_tgt_port" || _err="REALITY 目标端口无效"
                host_valid "$SNI" || _err="REALITY SNI 无效"
                case "$REALITY_SID" in
                    ''|*[!0-9a-fA-F]*) _err="REALITY shortId 必须为十六进制" ;;
                esac
                if [ -z "$_err" ]; then
                    if [ "${#REALITY_SID}" -gt 16 ] || [ $(( ${#REALITY_SID} % 2 )) -ne 0 ]; then
                        _err="REALITY shortId 必须为偶数长度（不超过 16）"
                    fi
                fi
            fi
            if [ "$SEC" = tls ]; then
                host_valid "$SNI" || _err="TLS 域名无效"
                if [ -z "$CERT_PATH" ] || [ -z "$KEY_PATH" ]; then
                    _err="TLS 证书路径为空"
                elif [ ! -f "$CERT_PATH" ]; then
                    _err="证书文件不存在: $CERT_PATH"
                elif [ ! -f "$KEY_PATH" ]; then
                    _err="私钥文件不存在: $KEY_PATH"
                fi
            fi
            if [ "$TRANSPORT" = xhttp ]; then
                case "$XHTTP_MODE" in auto|packet-up|stream-up|stream-one) ;; *) _err="XHTTP 模式无效" ;; esac
                case "$XHTTP_PATH" in /*) ;; *) _err="XHTTP path 必须以 / 开头" ;; esac
                if [ -n "$XHTTP_HOST" ]; then
                    host_valid "$XHTTP_HOST" || _err="XHTTP Host 无效"
                fi
            fi
            ;;
        hysteria)
            [ -n "$HY_AUTH" ] || _err="Hysteria 认证码为空"
            host_valid "$SNI" || _err="Hysteria 域名无效"
            if [ -z "$CERT_PATH" ] || [ -z "$KEY_PATH" ]; then
                _err="Hysteria 证书路径为空"
            elif [ ! -f "$CERT_PATH" ]; then
                _err="证书文件不存在: $CERT_PATH"
            elif [ ! -f "$KEY_PATH" ]; then
                _err="私钥文件不存在: $KEY_PATH"
            fi
            ;;
    esac
    if [ -z "$_err" ]; then
        _combo=$(combo_check) || _err=$_combo
    fi
    if [ -n "$_err" ]; then
        callout danger "$_err"
        return 1
    fi
    return 0
}

# ---------- §11 服务 ----------
# systemd 是否支持 StandardOutput=append:（需 >= 240）
systemd_append_ok() {
    _v=$(systemctl --version 2>/dev/null | awk 'NR == 1 { print $2 }')
    case "$_v" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_v" -ge 240 ]
}

svc_install() {
    case "$INIT_SYS" in
        systemd)
            _stdout=""; _stderr=""
            if systemd_append_ok; then
                _stdout="StandardOutput=append:$LOG_DIR/stdout.log"
                _stderr="StandardError=append:$LOG_DIR/stderr.log"
            fi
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
${_stdout}
${_stderr}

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

depend() { after net firewall; }
start_pre() { checkpath --directory --mode 0755 "$LOG_DIR"; }
INIT
            chmod 755 "$OPENRC_INIT"
            ;;
        *) callout danger "未识别的服务管理器（需要 systemd 或 OpenRC）。"; return 1 ;;
    esac
}

# 服务定义缺失时补写（例如手工放置二进制、未走过安装流程）
svc_ensure() {
    case "$INIT_SYS" in
        systemd) [ -f "$SYSTEMD_UNIT" ] && return 0 ;;
        openrc)  [ -f "$OPENRC_INIT" ] && return 0 ;;
        *) return 1 ;;
    esac
    svc_install || return 1
    svc_enable
}

svc_start()   { case "$INIT_SYS" in systemd) systemctl start "$SVC_NAME" ;; openrc) rc-service "$SVC_NAME" start ;; *) return 1 ;; esac; }
svc_stop()    { case "$INIT_SYS" in systemd) systemctl stop "$SVC_NAME" ;; openrc) rc-service "$SVC_NAME" stop ;; *) return 1 ;; esac; }
svc_restart() { case "$INIT_SYS" in systemd) systemctl restart "$SVC_NAME" ;; openrc) rc-service "$SVC_NAME" restart ;; *) return 1 ;; esac; }
svc_enable()  { case "$INIT_SYS" in systemd) systemctl enable "$SVC_NAME" >/dev/null 2>&1 ;; openrc) rc-update add "$SVC_NAME" default >/dev/null 2>&1 ;; *) return 1 ;; esac; }
svc_is_active() { case "$INIT_SYS" in systemd) systemctl is-active --quiet "$SVC_NAME" ;; openrc) rc-service "$SVC_NAME" status >/dev/null 2>&1 ;; *) return 1 ;; esac; }

svc_pid() {
    case "$INIT_SYS" in
        systemd) systemctl show -p MainPID "$SVC_NAME" 2>/dev/null | sed -n 's/^MainPID=//p' ;;
        openrc)  cat "/run/$SVC_NAME.pid" 2>/dev/null ;;
        *) return 1 ;;
    esac
}

# 连续 3 次采样 active 且 PID 相同；最多轮询 $1 秒
svc_wait_stable() {
    _left=$1; _prev=""; _same=0
    while [ "$_left" -gt 0 ]; do
        if ! svc_is_active; then return 1; fi
        _p=$(svc_pid)
        case "$_p" in ''|0) return 1 ;; esac
        if [ "$_p" = "$_prev" ]; then
            _same=$((_same + 1))
        else
            _same=1; _prev=$_p
        fi
        [ "$_same" -ge 3 ] && return 0
        _left=$((_left - 1))
        sleep 1
    done
    return 1
}

svc_status_text() {
    case "$INIT_SYS" in
        systemd) systemctl status "$SVC_NAME" --no-pager 2>&1 | head -15 ;;
        openrc)  rc-service "$SVC_NAME" status 2>&1 ;;
        *) callout warning "未识别的服务管理器。" ;;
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
    if [ "$_found" = 0 ]; then
        case "$INIT_SYS" in
            systemd) journalctl -u "$SVC_NAME" -n 80 --no-pager 2>&1 ;;
            openrc)  callout warning "日志文件不存在：$LOG_DIR" ;;
            *)       callout warning "未识别的服务管理器。" ;;
        esac
    fi
}

svc_uninstall() {
    case "$INIT_SYS" in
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
        *) callout warning "未识别的服务管理器，请手动清理服务定义。" ;;
    esac
}

# ---------- §12 锁 / 事务 ----------
lock_acquire() {
    [ "$LOCK_HELD" = 1 ] && return 0
    mkdir -p "$CONF_DIR"
    if have_cmd flock; then
        exec 9>"$CONF_DIR/.lockfile" || return 1
        if flock -n 9; then
            LOCK_HELD=1
            return 0
        fi
        callout warning "另一个实例正在修改配置。"
        exec 9>&- 2>/dev/null
        return 1
    fi
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s' "$$" > "$LOCK_DIR/pid"
        LOCK_HELD=1
        return 0
    fi
    _pid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null; then
        callout warning "另一个实例（PID $_pid）正在修改配置。"
        return 1
    fi
    rm -rf -- "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || return 1
    printf '%s' "$$" > "$LOCK_DIR/pid"
    LOCK_HELD=1
}

lock_release() {
    [ "$LOCK_HELD" = 1 ] || return 0
    LOCK_HELD=0
    if have_cmd flock; then
        exec 9>&- 2>/dev/null
    else
        rm -rf -- "$LOCK_DIR"
    fi
}

tx_begin() {
    RUN_DIR="$STAGE_DIR/run.$$"
    rm -rf -- "$RUN_DIR"
    mkdir -p "$RUN_DIR" && chmod 700 "$RUN_DIR" || return 1
    TX_DIR="$RUN_DIR/tx"
    mkdir -p "$TX_DIR"
}

tx_cleanup() {
    [ -n "${TX_BIN_NEW:-}" ] && rm -f -- "$TX_BIN_NEW"
    [ -n "${TX_BIN_BAK:-}" ] && rm -f -- "$TX_BIN_BAK"
    case "${RUN_DIR:-}" in
        "$STAGE_DIR"/run.*) rm -rf -- "$RUN_DIR" ;;
    esac
    # 目录替换中断时可能残留 .new.$$ 影子目录
    case "${INB_DIR:-}" in
        */inbounds) rm -rf -- "$INB_DIR.new."* ;;
    esac
    RUN_DIR=""; TX_DIR=""; TX_BIN_NEW=""; TX_BIN_BAK=""
}

tx_abort() { lock_release; tx_cleanup; }

# 入站集合整体替换：先写到影子目录，校验通过后整目录换入
inb_stage_copy() {
    _d="$TX_DIR/inbounds"
    rm -rf -- "$_d"
    mkdir -p "$_d" || return 1
    chmod 700 "$_d"
    if [ -d "$INB_DIR" ]; then
        for _id in $(inb_ids); do
            cp -p "$(inb_path "$_id")" "$_d/$_id.meta" || return 1
        done
    fi
}

tx_backup() {
    [ -f "$CONF_FILE" ]  && cp -p "$CONF_FILE"  "$TX_DIR/config.bak"
    [ -f "$STATE_FILE" ] && cp -p "$STATE_FILE" "$TX_DIR/state.bak"
    # 入站集合整目录备份（目录不存在时留空，回滚时重建为空目录）
    rm -rf -- "$TX_DIR/inbounds.bak"
    mkdir -p "$TX_DIR/inbounds.bak"
    if [ -d "$INB_DIR" ]; then
        for _id in $(inb_ids); do
            cp -p "$(inb_path "$_id")" "$TX_DIR/inbounds.bak/$_id.meta" || return 1
        done
    fi
    case "$TX_OP" in
        install|update)
            # 备份到同目录，回滚时 mv 原子；卸载不备份 35MB 二进制
            if [ -f "$XRAY_BIN" ]; then
                TX_BIN_BAK="$XRAY_BIN.bak.$$"
                cp -p "$XRAY_BIN" "$TX_BIN_BAK"
            fi
            ;;
    esac
    return 0
}

tx_stage() {
    case "$TX_OP" in
        create)
            # 证书字段只属于需要证书的入站；SS 等入站保持为空，避免 meta 误导
            if ! cert_needed; then
                CERT_MODE=""; CERT_PATH=""; KEY_PATH=""
            fi
            inb_stage_copy || return 1
            meta_write "$TX_DIR/inbounds/$TX_INB_ID.meta" || return 1
            build_config "$TX_DIR/config.json" "$TX_DIR/inbounds" || return 1
            state_write "$TX_DIR/state.env" || return 1
            TX_CONFIG_CHANGED=1
            ;;
        delete)
            inb_stage_copy || return 1
            rm -f -- "$TX_DIR/inbounds/$TX_INB_ID.meta"
            build_config "$TX_DIR/config.json" "$TX_DIR/inbounds" || return 1
            TX_CONFIG_CHANGED=1
            ;;
        cert)
            # 新证书已在全局 CERT_* 中；为每个需要证书的入站写回新路径
            _new_mode=$CERT_MODE; _new_cert=$CERT_PATH; _new_key=$KEY_PATH
            inb_stage_copy || return 1
            _touched=0
            for _id in $(inb_ids "$TX_DIR/inbounds"); do
                _f="$TX_DIR/inbounds/$_id.meta"
                cert_needed_for "$_f" || continue
                _touched=1
                (
                    meta_load "$_f" || exit 1
                    CERT_MODE=$_new_mode; CERT_PATH=$_new_cert; KEY_PATH=$_new_key
                    meta_write "$_f"
                ) || return 1
            done
            CERT_MODE=$_new_mode; CERT_PATH=$_new_cert; KEY_PATH=$_new_key
            if [ "$_touched" = 1 ]; then
                build_config "$TX_DIR/config.json" "$TX_DIR/inbounds" || return 1
                TX_CONFIG_CHANGED=1
            fi
            state_write "$TX_DIR/state.env" || return 1
            ;;
        install|update)
            stage_binary "$XRAY_VERSION_DISPLAY" || return 1
            state_write "$TX_DIR/state.env" || return 1
            # 用当前入站集合重新生成配置，交给 tx_validate 用新二进制校验
            build_config "$TX_DIR/config.json" "$INB_DIR" || return 1
            ;;
        uninstall)
            # 只删配置与状态；二进制与服务定义由 menu_uninstall 在事务提交后清理
            ;;
        *) return 1 ;;
    esac
}

tx_validate() {
    [ -f "$TX_DIR/config.json" ] || return 0
    _bin=$XRAY_BIN
    [ -n "$TX_BIN_NEW" ] && _bin=$TX_BIN_NEW
    [ -x "$_bin" ] || { callout danger "xray 二进制不可用。"; return 1; }
    _log="$RUN_DIR/test.out"
    if ! "$_bin" run -test -c "$TX_DIR/config.json" >"$_log" 2>&1; then
        callout danger "配置校验失败："
        sed -n '1,8p' "$_log" | sed 's/^/  /'
        return 1
    fi
    return 0
}

# 原子替换整个入站目录：新目录 rename 到位后删旧目录
inb_commit() {
    [ -d "$TX_DIR/inbounds" ] || return 0
    rm -rf -- "$INB_DIR.new.$$"
    mv "$TX_DIR/inbounds" "$INB_DIR.new.$$" || return 1
    rm -rf -- "$INB_DIR"
    mv "$INB_DIR.new.$$" "$INB_DIR" || return 1
    chmod 700 "$INB_DIR" 2>/dev/null
    for _f in "$INB_DIR"/*.meta; do
        [ -f "$_f" ] && chmod 600 "$_f" 2>/dev/null
    done
    return 0
}

tx_commit() {
    if [ -f "$TX_DIR/config.json" ]; then
        mv -f "$TX_DIR/config.json" "$CONF_FILE" || return 1
    fi
    inb_commit || return 1
    [ -f "$TX_DIR/state.env" ] && { mv -f "$TX_DIR/state.env" "$STATE_FILE" || return 1; }
    chmod 600 "$CONF_FILE" 2>/dev/null
    [ -f "$STATE_FILE" ] && chmod 600 "$STATE_FILE" 2>/dev/null
    if [ -n "$TX_BIN_NEW" ]; then
        mv -f "$TX_BIN_NEW" "$XRAY_BIN" || return 1
        TX_BIN_NEW=""
        XRAY_VER=""
        TX_CONFIG_CHANGED=1
        svc_install || return 1
        svc_enable
    fi
    return 0
}

tx_rollback() {
    rm -rf -- "$INB_DIR"
    if [ -d "$TX_DIR/inbounds.bak" ]; then
        cp -a "$TX_DIR/inbounds.bak" "$INB_DIR" 2>/dev/null || mkdir -p "$INB_DIR"
    fi
    if [ -f "$TX_DIR/config.bak" ]; then
        cp -p "$TX_DIR/config.bak" "$CONF_FILE"
    else
        rm -f "$CONF_FILE"
    fi
    [ -f "$TX_DIR/state.bak" ] && cp -p "$TX_DIR/state.bak" "$STATE_FILE"
    if [ -n "$TX_BIN_BAK" ]; then
        mv -f "$TX_BIN_BAK" "$XRAY_BIN"
        TX_BIN_BAK=""
        XRAY_VER=""
    fi
    TX_CONFIG_CHANGED=1
}

tx_restart() {
    if [ "$TX_WAS_ACTIVE" = 1 ]; then
        svc_restart >/dev/null 2>&1 || return 1
        svc_wait_stable 5
    else
        return 0
    fi
}

tx_restart_old() {
    [ "$TX_WAS_ACTIVE" = 1 ] || return 0
    svc_restart >/dev/null 2>&1 && svc_wait_stable 5
}

# apply_change <create|delete|cert|install|update|uninstall>
apply_change() {
    TX_OP=$1
    TX_CONFIG_CHANGED=0
    TX_BIN_NEW=""
    TX_BIN_BAK=""
    if [ "$TX_OP" = create ]; then
        validate_form || return 1
        TX_INB_ID=${TX_INB_ID:-$(inb_next_id)}
    fi
    if [ "$TX_OP" = delete ]; then
        [ -n "${TX_INB_ID:-}" ] || { callout danger "未指定要删除的入站。"; return 1; }
    fi
    tx_begin || { callout danger "无法创建暂存目录。"; return 1; }
    lock_acquire || { tx_cleanup; return 1; }
    TX_WAS_ACTIVE=0
    svc_is_active && TX_WAS_ACTIVE=1
    tx_backup
    if ! tx_stage; then
        callout danger "生成候选配置失败。"
        tx_abort
        return 1
    fi
    if ! tx_validate; then
        callout danger "未应用任何更改。"
        tx_abort
        return 1
    fi
    if ! tx_commit; then
        callout danger "写入失败，正在回滚。"
        tx_rollback
        tx_abort
        return 1
    fi
    if [ "$TX_CONFIG_CHANGED" = 1 ]; then
        if ! tx_restart; then
            callout danger "服务启动失败，正在回滚。"
            tx_rollback
            tx_restart_old || callout danger "回滚后服务仍未启动，请查看日志。"
            tx_abort
            return 1
        fi
    fi
    tx_abort
    return 0
}

# ---------- §13 证书 ----------
cert_selfsigned() {
    mkdir -p "$CERT_DIR"
    chmod 700 "$CERT_DIR"
    if ! "$XRAY_BIN" tls cert -domain="$1" -expire=87600h -file="$CERT_DIR/selfsigned" >/dev/null 2>&1; then
        callout danger "生成自签名证书失败。"
        return 1
    fi
    chmod 600 "$CERT_DIR/selfsigned.key"
    CERT_MODE=selfsigned
    CERT_PATH="$CERT_DIR/selfsigned.crt"
    KEY_PATH="$CERT_DIR/selfsigned.key"
    CERT_PIN=""; CERT_PIN_PATH=""
    callout tip "自签名证书已生成：$CERT_PATH"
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
    CERT_TEST_TMP=$_t   # on_exit 兜底清理（Ctrl-C 等）
    printf '{"inbounds":[{"port":19999,"protocol":"vless","settings":{"decryption":"none","clients":[{"id":"11111111-1111-1111-1111-111111111111"}]},"streamSettings":{"network":"raw","security":"tls","tlsSettings":{"certificates":[{"certificateFile":"%s","keyFile":"%s"}]}}}],"outbounds":[{"protocol":"freedom"}]}' \
        "$(json_escape "$_crt")" "$(json_escape "$_key")" > "$_t"
    if ! "$XRAY_BIN" run -test -c "$_t" >/dev/null 2>&1; then
        rm -f "$_t"
        CERT_TEST_TMP=""
        callout danger "证书与私钥不匹配。"
        return 1
    fi
    rm -f "$_t"
    CERT_TEST_TMP=""
    CERT_MODE=custom
    CERT_PATH="$_crt"
    KEY_PATH="$_key"
    CERT_PIN=""; CERT_PIN_PATH=""
    callout tip "自定义证书已启用：$CERT_PATH"
}
# 统一证书识别：state.env（默认证书的唯一事实源）→ certs/ 目录扫描
# 注意：view_inbound 会 meta_load 覆盖全局 CERT_*，所以这里不能信任全局缓存
cert_resolve() {
    CERT_MODE=$(kv_get "$STATE_FILE" CERT_MODE)
    CERT_PATH=$(kv_get "$STATE_FILE" CERT_PATH)
    KEY_PATH=$(kv_get "$STATE_FILE" KEY_PATH)
    [ -n "$CERT_PATH" ] && [ -f "$CERT_PATH" ] && [ -f "$KEY_PATH" ] && return 0
    CERT_MODE=""; CERT_PATH=""; KEY_PATH=""
    for _c in fullchain.pem cert.pem; do
        if [ -f "$CERT_DIR/$_c" ] && [ -f "$CERT_DIR/key.pem" ]; then
            CERT_MODE=external; CERT_PATH="$CERT_DIR/$_c"; KEY_PATH="$CERT_DIR/key.pem"
            return 0
        fi
    done
    if [ -f "$CERT_DIR/selfsigned.crt" ] && [ -f "$CERT_DIR/selfsigned.key" ]; then
        CERT_MODE=selfsigned; CERT_PATH="$CERT_DIR/selfsigned.crt"; KEY_PATH="$CERT_DIR/selfsigned.key"
        return 0
    fi
    return 1
}

view_cert() {
    scr_clear
    title "当前证书"
    if ! cert_resolve; then
        callout info "尚无证书。"
        return 1
    fi
    row "模式" "${CERT_MODE:-无}"
    row "证书" "$CERT_PATH"
    row "私钥" "$KEY_PATH"
    if [ -f "$CERT_PATH" ] && have_cmd openssl; then
        openssl x509 -in "$CERT_PATH" -noout -subject -dates 2>/dev/null | sed 's/^/  /'
        blank
    fi
    cert_pin "$CERT_PATH" && row "指纹" "$CERT_PIN"
}

# ---------- §14 安装 ----------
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
    _url=$1; _out=$2; _to=${3:-60}
    rm -f "$_out"
    mkdir -p "$STAGE_DIR"
    _errf="$RUN_DIR/download.err"
    [ -n "$RUN_DIR" ] || _errf="$STAGE_DIR/download.err.$$"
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
    _tmp="$RUN_DIR/latest.json"
    [ -n "$RUN_DIR" ] || _tmp="$STAGE_DIR/.latest.$$"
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

ensure_unzip() {
    have_cmd unzip && return 0
    if have_cmd busybox && busybox --list 2>/dev/null | grep -qx unzip; then
        # busybox ash 支持函数内定义；dash 也支持。命令名保持 unzip 以便 stage_binary 直接调用
        unzip() { busybox unzip "$@"; }
        return 0
    fi
    callout warning "系统缺少 unzip。"
    have_cmd apt-get && msg "  安装命令: apt-get install -y unzip"
    have_cmd apk && msg "  安装命令: apk add unzip"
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

# 下载、校验、解压到 $TX_BIN_NEW（目标同目录，rename 原子）
stage_binary() {
    _tag=$1
    [ -n "$ARCH" ] || { callout danger "不支持的架构：$(uname -m)"; return 1; }
    case "$_tag" in
        v*[!A-Za-z0-9._-]*|v) callout danger "版本号无效：$_tag"; return 1 ;;
    esac
    _asset="Xray-linux-$ARCH.zip"
    _url="$DL_BASE/$_tag/$_asset"

    callout info "正在下载 $_tag ..."
    download "$_url" "$RUN_DIR/$_asset" 300 || return 1
    download "$_url.dgst" "$RUN_DIR/$_asset.dgst" 60 || {
        callout danger "校验文件获取失败，已中止。"
        return 1
    }

    _want=$(sed -n 's/^SHA2-256=[[:space:]]*//p' "$RUN_DIR/$_asset.dgst" | head -1 | tr -d ' \r\n')
    [ -n "$_want" ] || { callout danger "校验文件缺少 SHA2-256，已中止。"; return 1; }
    _got=$(sha256_of "$RUN_DIR/$_asset") || { callout danger "缺少 sha256 工具。"; return 1; }
    if [ "$_got" != "$_want" ]; then
        callout danger "SHA-256 校验失败，已中止。"
        return 1
    fi
    callout tip "SHA-256 校验通过。"

    ensure_unzip || return 1
    _xdir="$RUN_DIR/extract"
    rm -rf "$_xdir"; mkdir -p "$_xdir"
    if ! unzip -q -o "$RUN_DIR/$_asset" xray -d "$_xdir" 2>/dev/null || [ ! -f "$_xdir/xray" ]; then
        callout danger "解压失败或缺少 xray。"
        return 1
    fi
    chmod 755 "$_xdir/xray"
    if ! "$_xdir/xray" version >/dev/null 2>&1; then
        callout danger "xray 无法运行（架构不匹配？）。"
        return 1
    fi
    mkdir -p "$(dirname "$XRAY_BIN")"
    TX_BIN_NEW="$XRAY_BIN.new.$$"
    cp -f "$_xdir/xray" "$TX_BIN_NEW" || return 1
    chmod 755 "$TX_BIN_NEW"
    return 0
}

release_resolve() {
    _tag=$(fetch_latest_tag)
    if [ -z "$_tag" ]; then
        callout warning "无法获取最新版本（网络或限流）。"
        ask "请输入版本号（如 v26.11.9）" "" || return 1
        [ -z "$REPLY" ] && return 1
        _tag=$REPLY
    fi
    _tag=$(printf '%s' "$_tag" | tr -d '[:space:]')
    [ -n "$_tag" ] || return 1
    case "$_tag" in v*) ;; *) _tag="v$_tag" ;; esac
    printf '%s' "$_tag"
}

# ---------- §15 向导 ----------
# 该端口是否已被本脚本已有的入站占用（同协议栈）
inb_port_taken() {
    _p=$1; _s=$2
    for _id in $(inb_ids); do
        [ "$(kv_get "$(inb_path "$_id")" PORT)" = "$_p" ] || continue
        [ "$(proto_socket "$(kv_get "$(inb_path "$_id")" PROTO)")" = "$_s" ] && return 0
    done
    return 1
}

ask_port() {
    _sock=$(proto_socket "$PROTO")
    while :; do
        ask "端口（$_sock）" "$PORT" || return 1
        # 前导零会写出非法 JSON（"port":08），先规整再校验
        num_norm "$REPLY" || { callout warning "端口无效（1-65535）。"; continue; }
        _np=$REPLY
        port_valid "$_np" || { callout warning "端口无效（1-65535）。"; continue; }
        if inb_port_taken "$_np" "$_sock"; then
            callout danger "端口 $_np/$_sock 已被本脚本的其他入站占用。"
            continue
        fi
        if port_in_use "$_np" "$_sock"; then
            callout danger "端口 $_np/$_sock 已被其他程序占用。"
            continue
        fi
        PORT=$_np
        return 0
    done
}

ask_listen() {
    msg "  监听地址："
    pick_from 1 '::|全部（IPv4 + IPv6）' '0.0.0.0|仅 IPv4（0.0.0.0）' || return 1
    LISTEN=$REPLY
}

ask_remark() {
    while :; do
        ask "备注" "$1" || return 1
        has_ctrl "$REPLY" || { REMARK=$REPLY; return 0; }
        callout warning "备注不能包含控制字符。"
    done
}

ask_domain() {
    while :; do
        ask "$1" "$2" || return 1
        _v=$(trim "$REPLY")
        if host_valid "$_v"; then
            SNI=$_v; DOMAIN=$_v
            return 0
        fi
        callout warning "域名无效。"
    done
}

# 向导每一步都重绘：清屏后显示「新建入站」标题与已选摘要
wiz_head() {
    scr_clear
    title "新建入站"
    [ -n "$PROTO" ] && row "协议" "$(proto_label "$PROTO")"
    [ "$PROTO" = vless ] && [ -n "$TRANSPORT" ] && row "传输" "$TRANSPORT"
    [ "$PROTO" = vless ] && [ -n "$SEC" ] && row "安全" "$SEC"
    [ -n "$PORT" ] && row "端口" "$PORT"
    [ -n "$TAG" ] && row "标签" "$TAG"
    blank
}

step_proto() {
    wiz_head
    pick_lines 1 proto_ids || return 1
    _chosen=$REPLY
    form_reset
    PROTO=$_chosen
    form_defaults
    return 0
}

step_ss_method() {
    [ "$PROTO" = ss ] || return 0
    wiz_head
    pick_from 1 \
        '2022-blake3-aes-128-gcm|2022-blake3-aes-128-gcm（推荐）' \
        '2022-blake3-aes-256-gcm|2022-blake3-aes-256-gcm' \
        '2022-blake3-chacha20-poly1305|2022-blake3-chacha20-poly1305' || return 1
    SS_METHOD=$REPLY
    SS_PASS=$(new_ss_key_for "$SS_METHOD")
    [ -n "$SS_PASS" ] || { callout danger "生成 Shadowsocks 密码失败。"; return 1; }
    return 0
}

step_transport() {
    [ "$PROTO" = vless ] || return 0
    wiz_head
    pick_lines 1 transport_choices || return 1
    TRANSPORT=$REPLY
    return 0
}

step_sec() {
    [ "$PROTO" = vless ] || return 0
    wiz_head
    pick_lines 1 sec_choices || return 1
    SEC=$REPLY
    if [ "$SEC" = enc ]; then
        SEC=none
        ENC_MODE=x25519
    fi
    return 0
}

step_vless_secret() {
    [ "$PROTO" = vless ] || return 0
    wiz_head
    UUID=$(gen_uuid)
    [ -n "$UUID" ] || { callout danger "生成 UUID 失败。"; return 1; }
    case "$SEC" in
        reality)
            ask "REALITY 目标（host:port）" "www.cloudflare.com:443" || return 1
            REALITY_TARGET=$(trim "$REPLY")
            _tgt_host=${REALITY_TARGET%:*}
            _tgt_port=${REALITY_TARGET##*:}
            if ! host_valid "$_tgt_host" || ! port_valid "$_tgt_port"; then
                callout warning "格式应为 host:port，已用默认值。"
                REALITY_TARGET="www.cloudflare.com:443"
            fi
            ask "SNI" "${REALITY_TARGET%:*}" || return 1
            SNI=$(trim "$REPLY")
            host_valid "$SNI" || SNI="${REALITY_TARGET%:*}"
            _keys=$(gen_x25519) || { callout danger "生成 X25519 密钥失败。"; return 1; }
            REALITY_PRIV=${_keys% *}
            REALITY_PUB=${_keys#* }
            REALITY_SID=$(hex_shortid)
            # XTLS Vision 仅适用于 RAW
            [ "$TRANSPORT" = raw ] && FLOW="xtls-rprx-vision"
            ;;
        tls)
            ask_domain "TLS 域名（SNI）" "" || return 1
            ;;
        none)
            callout info "正在生成 VLESS Encryption 密钥..."
            _enc=$(gen_vlessenc) || { callout danger "生成 VLESS Encryption 密钥失败。"; return 1; }
            ENC_DEC=${_enc% *}
            ENC_ENC=${_enc#* }
            ;;
    esac
    return 0
}

# 证书选择：while 重试，替代原递归
step_cert() {
    cert_needed || return 0
    while :; do
        wiz_head
        _cert_now=""
        CERT_PATH=""; KEY_PATH=""; CERT_MODE=""
        cert_resolve && [ -n "$CERT_PATH" ] && _cert_now=1
        msg "  证书来源："
        if [ -n "$_cert_now" ]; then
            set -- "existing|使用已配置证书（$CERT_MODE）" \
                   "selfsigned|生成自签名证书" \
                   "custom|使用自定义证书"
        else
            set -- "selfsigned|生成自签名证书" \
                   "custom|使用自定义证书"
        fi
        pick_from 1 "$@" || return 1
        case "$REPLY" in
            existing)
                cert_resolve && return 0
                callout warning "没有可用的现有证书。"
                ;;
            selfsigned)
                while :; do
                    ask "证书域名" "${SNI:-cloudflare.com}" || return 1
                    _cd=$(trim "$REPLY")
                    host_valid "$_cd" && break
                    callout warning "域名无效。"
                done
                cert_selfsigned "$_cd" && return 0
                ;;
            custom)
                cert_custom && return 0
                ;;
        esac
        callout warning "证书不可用，请重新选择。"
    done
}

step_port() {
    PORT=$(form_default_port)
    wiz_head
    ask_port || return 1
    return 0
}

step_xhttp() {
    [ "$TRANSPORT" = xhttp ] || return 0
    wiz_head
    ask "XHTTP 路径" "/$(rand_xhex 6)" || return 1
    XHTTP_PATH=$(trim "$REPLY")
    case "$XHTTP_PATH" in /*) ;; *) XHTTP_PATH="/$XHTTP_PATH" ;; esac
    while :; do
        ask "XHTTP Host（留空不校验）" "${SNI:-}" || return 1
        XHTTP_HOST=$(trim "$REPLY")
        [ -z "$XHTTP_HOST" ] && break
        host_valid "$XHTTP_HOST" && break
        callout warning "XHTTP Host 无效（应为域名或 IP，不含空格与路径）。"
    done
    msg "  XHTTP 模式："
    pick_from 1 'auto|auto' 'packet-up|packet-up' 'stream-up|stream-up' 'stream-one|stream-one' || return 1
    XHTTP_MODE=$REPLY
    if [ "$SEC" = tls ] && confirm "启用 HTTP/3（QUIC，UDP）？" n; then
        ALPN_H3=1
        callout warning "HTTP/3 监听 UDP $PORT，请放行防火墙。"
    fi
    return 0
}

step_listen() { wiz_head; ask_listen; }

step_remark() {
    TAG=$(proto_default_tag)
    wiz_head
    ask_remark "$TAG" || return 1
}

step_hysteria_domain() {
    [ "$PROTO" = hysteria ] || return 0
    wiz_head
    ALPN_H3=1
    ask_domain "TLS 域名（SNI）" "" || return 1
    return 0
}

step_hysteria_auth() {
    [ "$PROTO" = hysteria ] || return 0
    wiz_head
    HY_AUTH=$(rand_token 18)
    return 0
}

form_summary() {
    title "配置确认"
    row "协议" "$(proto_label "$PROTO")"
    row "端口" "$PORT（$(proto_socket "$PROTO")）"
    row "监听" "$(ip_authority "$LISTEN")"
    case "$PROTO" in
        ss)
            row "加密" "$SS_METHOD"
            row "网络" "${SS_NETWORK:-tcp,udp}"
            ;;
        vless)
            row "传输" "$TRANSPORT"
            row "安全" "$SEC"
            [ -n "$ENC_DEC" ] && row "ENC" "${ENC_MODE:-x25519}"
            if [ "$TRANSPORT" = xhttp ]; then
                row "路径" "$XHTTP_PATH"
                [ -n "$XHTTP_HOST" ] && row "Host" "$XHTTP_HOST"
                row "模式" "$XHTTP_MODE"
                [ "$ALPN_H3" = 1 ] && row "HTTP/3" "已启用（UDP）"
            fi
            ;;
        hysteria)
            row "传输" "Hysteria（HTTP/3）"
            row "安全" "tls"
            row "UDP 空闲" "${HY_UDP_IDLE:-60} 秒"
            ;;
    esac
    if cert_needed; then
        row "域名" "${SNI:-$DOMAIN}"
        row "证书" "$(cert_mode_label "$CERT_MODE")"
    fi
    row "标签" "$TAG"
    row "备注" "$REMARK"
    return 0
}

wizard_run() {
    for _w_step in "$@"; do
        "$_w_step" || return 1
    done
    validate_form || return 1
    scr_clear
    form_summary || return 1
    confirm "确认应用以上配置？" y || return 1
    apply_change create || return 1
    INB_ID=$TX_INB_ID
    return 0
}

menu_inbound_create() {
    TX_INB_ID=""
    title "新建入站"
    step_proto || return 0
    case "$PROTO" in
        ss)       wizard_run step_ss_method step_listen step_port step_remark ;;
        vless)    wizard_run step_transport step_sec step_vless_secret step_cert \
                               step_port step_xhttp step_listen step_remark ;;
        hysteria) wizard_run step_hysteria_domain step_cert \
                               step_listen step_port step_hysteria_auth step_remark ;;
    esac
}

# ---------- §16 视图 ----------
# 显示当前 INB_ID 对应的入站
view_inbound() {
    if ! inb_exists "${INB_ID:-}"; then
        callout info "当前没有入站。"
        return 1
    fi
    meta_load
    scr_clear
    title "入站详情"
    _pl=$(proto_label "$PROTO") || _pl=$PROTO
    row "编号" "$INB_ID"
    row "协议" "$_pl"
    row "标签" "$TAG"
    row "监听" "$(ip_authority "$LISTEN"):$PORT（$(proto_socket "$PROTO")）"
    proto_view_body
    hr
    row "备注" "$REMARK"
    print_links
}

# ---------- §17 菜单 ----------
menu_install() {
    while :; do
        redraw
        title "安装 / 更新"
        if [ -x "$XRAY_BIN" ]; then
            xray_version_load
            row "当前版本" "${XRAY_VER:-未知}"
        else
            row "当前版本" "未安装"
        fi
        menu "返回" 0 "安装 / 重装 Xray-core" "更新 Xray-core" || { CLEAR_NEXT=1; return 0; }
        CLEAR_NEXT=0
        case "$REPLY" in
            1) do_install install; pause ;;
            2) do_install update; pause ;;
        esac
    done
}

# 列出全部入站：序号 标签（proto:port）
inb_list() {
    _n=0
    for _id in $(inb_ids); do
        _n=$((_n + 1))
        printf '  %d) %s\n' "$_n" "$(inb_summary "$_id")"
    done
    [ "$_n" -gt 0 ]
}

# 按序号取入站 id 到 INB_ID
inb_pick() {
    _n=0
    for _id in $(inb_ids); do
        _n=$((_n + 1))
        [ "$_n" -eq "$1" ] && { INB_ID=$_id; return 0; }
    done
    return 1
}

# 选择一个入站；成功时 INB_ID 有效
inb_choose() {
    _total=$(inb_count)
    [ "$_total" -gt 0 ] || { callout info "当前没有入站。"; return 1; }
    [ "$_total" = 1 ] && { inb_pick 1; return 0; }
    msg "  已有入站："
    inb_list
    while :; do
        ask "请选择" "1" || return 1
        num_norm "$REPLY" || { callout warning "请输入 1-$_total。"; continue; }
        if [ "$REPLY" -lt 1 ] || [ "$REPLY" -gt "$_total" ]; then
            callout warning "请输入 1-$_total。"
            continue
        fi
        inb_pick "$REPLY"
        return 0
    done
}

menu_inbound() {
    while :; do
        redraw
        title "入站管理"
        _cnt=$(inb_count)
        row "入站" "$_cnt 个"
        if [ "$_cnt" -gt 0 ]; then
            inb_list
        fi
        menu "返回" 0 "新建入站" "查看入站与分享链接" "删除入站" || { CLEAR_NEXT=1; return 0; }
        CLEAR_NEXT=0
        case "$REPLY" in
            1)
                if ! [ -x "$XRAY_BIN" ]; then
                    callout warning "尚未安装 Xray-core。"
                    pause; continue
                fi
                if menu_inbound_create; then
                    if ! svc_is_active; then
                        callout info "入站已创建，服务尚未启动。"
                        if confirm "启动服务？" y; then
                            svc_ensure
                            svc_start
                            if svc_wait_stable 5; then
                                callout tip "服务已启动。"
                            else
                                callout danger "服务启动失败，请查看日志。"
                            fi
                        fi
                    fi
                    view_inbound
                fi
                pause
                ;;
            2)
                inb_choose || { pause; continue; }
                view_inbound
                pause
                ;;
            3) delete_inbound; pause ;;
        esac
    done
}

menu_cert() {
    while :; do
        redraw
        title "证书管理"
        menu "返回" 0 "生成自签名证书" "使用自定义证书" "查看当前证书" || { CLEAR_NEXT=1; return 0; }
        CLEAR_NEXT=0
        case "$REPLY" in
            1)
                ask "证书域名（可填 IP）" "cloudflare.com" || { pause; continue; }
                _dv=$(trim "$REPLY")
                host_valid "$_dv" || { callout warning "域名无效。"; pause; continue; }
                cert_selfsigned "$_dv" && apply_change cert
                ;;
            2)
                cert_custom && apply_change cert
                ;;
            3) view_cert ;;
        esac
        pause
    done
}

menu_service() {
    while :; do
        redraw
        title "服务控制"
        _st="未运行"; svc_is_active && _st="运行中"
        row "状态" "$_st"
        menu "返回" 0 "启动" "停止" "重启" "状态" "日志" || { CLEAR_NEXT=1; return 0; }
        CLEAR_NEXT=0
        case "$REPLY" in
            1)
                if svc_ensure && svc_start >/dev/null 2>&1; then
                    if svc_wait_stable 5; then
                        callout tip "服务已启动。"
                    else
                        callout danger "服务启动后未能稳定运行，请查看日志。"
                    fi
                else
                    callout danger "服务启动失败，请查看日志。"
                fi
                pause ;;
            2)
                svc_stop >/dev/null 2>&1
                if svc_is_active; then
                    callout danger "服务停止失败。"
                else
                    callout tip "服务已停止。"
                fi
                pause ;;
            3)
                if svc_ensure && svc_restart >/dev/null 2>&1; then
                    if svc_wait_stable 5; then
                        callout tip "服务已重启。"
                    else
                        callout danger "服务重启后未能稳定运行，请查看日志。"
                    fi
                else
                    callout danger "服务重启失败，请查看日志。"
                fi
                pause ;;
            4) scr_clear; title "服务状态"; svc_status_text; pause ;;
            5) scr_clear; title "服务日志"; svc_logs; pause ;;
        esac
    done
}

menu_uninstall() {
    title "卸载"
    [ -x "$XRAY_BIN" ] || { callout warning "尚未安装 Xray-core。"; return 0; }
    if ! confirm "确定要卸载 Xray-core 吗？" n; then
        return 0
    fi
    callout danger "将停止服务并删除二进制与服务定义。"
    _keep=0
    confirm "是否保留配置与证书（$CONF_DIR）？" y && _keep=1
    apply_change uninstall || return 0
    svc_uninstall
    rm -f "$XRAY_BIN"
    # 清理事务遗留（staging/锁目录）与状态缓存
    rm -rf "$STAGE_DIR" "$LOCK_DIR"
    if [ "$_keep" = 1 ]; then
        callout tip "已保留：$CONF_DIR"
        confirm "是否删除日志目录（$LOG_DIR）？" n && rm -rf "$LOG_DIR"
    else
        rm -rf "$CONF_DIR"
        callout tip "已删除：$CONF_DIR"
    fi
    XRAY_VER=""
    callout tip "卸载完成。"
}

main_menu() {
    while :; do
        redraw
        title "Xray-core 管理脚本 v$VERSION"
        status_line
        hr
        menu "退出" 0 "安装 / 更新 Xray-core" "入站管理" "证书管理" "服务控制" "卸载" || exit 0
        case "$REPLY" in
            1) CLEAR_NEXT=1; menu_install ;;
            2) CLEAR_NEXT=1; menu_inbound ;;
            3) CLEAR_NEXT=1; menu_cert ;;
            4) CLEAR_NEXT=1; menu_service ;;
            5) menu_uninstall; pause; CLEAR_NEXT=1 ;;
        esac
    done
}

status_line() {
    if [ -x "$XRAY_BIN" ]; then
        _st="未运行"; svc_is_active && _st="运行中"
        xray_version_load
        printf '%s  核心 %s   服务 %s   入站 %s 个%s\n' "$C_DIM" "${XRAY_VER:-未知}" "$_st" "$(inb_count)" "$C_RESET"
    else
        printf '%s  未安装 Xray-core%s\n' "$C_DIM" "$C_RESET"
    fi
}

# 惰性缓存到全局 XRAY_VER；调用方不要再套 $(...)，否则缓存写在子 shell 里丢失
xray_version_load() {
    if [ -z "$XRAY_VER" ] && [ -x "$XRAY_BIN" ]; then
        XRAY_VER=$("$XRAY_BIN" version 2>/dev/null | head -1 | sed 's/^Xray \([^ ]*\).*/\1/')
        [ -n "$XRAY_VER" ] || XRAY_VER="未知"
    fi
}

delete_inbound() {
    inb_choose || return 1
    TX_INB_ID=$INB_ID
    callout warning "即将删除：$(inb_summary "$TX_INB_ID")"
    confirm "确认删除？" n || return 1
    apply_change delete || return 1
    callout tip "入站已删除。"
    INB_ID=""
}

# 安装 / 更新
do_install() {
    _mode=$1
    title "安装 Xray-core"
    if ! have_cmd curl && ! have_cmd wget; then
        callout danger "缺少 curl 与 wget。"
        return 1
    fi
    callout info "正在查询最新版本..."
    _tag=$(release_resolve) || return 1
    XRAY_VERSION_DISPLAY=$_tag

    if [ "$_mode" = update ] && [ -x "$XRAY_BIN" ]; then
        xray_version_load
        _cur=$XRAY_VER
        if [ "$_cur" = "${_tag#v}" ]; then
            callout tip "已是最新版本（$_cur）。"
            confirm "是否强制重新安装？" n || return 0
        fi
    fi

    confirm "确认下载并安装 Xray $_tag ？" y || return 1
    if ! apply_change "$_mode"; then
        callout danger "安装失败，未应用任何更改。"
        return 1
    fi
    XRAY_VER=""
    callout tip "安装完成：$("$XRAY_BIN" version 2>/dev/null | head -1)"
    if [ "$_mode" = install ] && ! meta_has; then
        callout info "没有入站，服务不会自动启动。"
    fi
    return 0
}

# ---------- §18 引导 ----------
on_exit() {
    [ -n "${CERT_TEST_TMP:-}" ] && rm -f -- "$CERT_TEST_TMP"
    # 下载/查询临时文件（事务外创建，tx_cleanup 不管）
    rm -f -- "$STAGE_DIR/download.err.$$" "$STAGE_DIR/.latest.$$"
    tx_cleanup
    lock_release
}

main() {
    if ! is_root; then
        callout danger "请以 root 运行本脚本。"
        exit 1
    fi
    mkdir -p "$CONF_DIR" "$STAGE_DIR" "$LOG_DIR"
    chmod 700 "$CONF_DIR" "$STAGE_DIR" 2>/dev/null
    probe_all
    migrate_meta || callout warning "旧入站文件迁移失败，请检查 $CONF_DIR 权限。"
    state_load || true
    cert_resolve || true
    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    main_menu
}

# 供测试加载函数库时跳过菜单入口
if [ "${XRAY_MANAGER_NO_MAIN:-0}" != "1" ]; then
    main "$@"
fi
