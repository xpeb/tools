#!/usr/bin/env sh
# shellcheck shell=bash
# Xray-core 极简交互式管理面板（Debian/Ubuntu systemd · Alpine OpenRC）
# 纯 config.json SSOT 架构 | 协议：VLESS (RAW/XHTTP × REALITY/TLS/VLESS Encryption) · Hysteria2 · Socks5
#

if [ -z "${BASH_VERSION:-}" ]; then
  if [ ! -t 0 ] && [ ! -f "$0" ]; then
    echo "[危险] 请勿通过非交互管道直接执行，请使用 bash <(curl -fsSL ...) 运行。" >&2
    exit 1
  fi
  if [ -f /etc/alpine-release ] && ! command -v bash >/dev/null 2>&1 && [ "$(id -u)" -eq 0 ]; then
    apk add --no-cache bash >/dev/null 2>&1
  fi
  if [ -f "$0" ] && command -v bash >/dev/null 2>&1; then
    exec bash "$0" "$@"
  fi
  echo "[危险] 请先安装 Bash 4.1+ 并使用 bash 运行此脚本。" >&2
  exit 1
fi

umask 077

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 1))); then
  echo "[危险] 本脚本需要 Bash 4.1 或更高版本（当前: ${BASH_VERSION:-unknown}）" >&2
  exit 1
fi

for _p in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
  case ":${PATH:-}:" in
    *":${_p}:"*) ;;
    *) PATH="${PATH:+${PATH}:}${_p}" ;;
  esac
done
unset _p
export PATH

readonly SCRIPT_VER="1.0.0"
readonly SCRIPT_URL="https://raw.githubusercontent.com/xpeb/vps-tools/main/xray.sh"
readonly INSTALL_DIR="/usr/local/lib/xray-panel"
readonly INSTALL_SCRIPT="${INSTALL_DIR}/xray.sh"
readonly SHORTCUT_LINK="/usr/local/bin/xm"

readonly XR_BIN="/usr/local/bin/xray"
readonly XR_SHARE="/usr/local/share/xray"
readonly XR_DIR="/etc/xray"
readonly CERT_DIR="/etc/xray/cert"
readonly CONF="/etc/xray/config.json"
readonly XR_LOG="/var/log/xray.log"
readonly ACME_HOME="/root/.acme.sh"
readonly ACME_BIN="${ACME_HOME}/acme.sh"
readonly DEFAULT_SNI="www.apache.org"
readonly _JQ_INB_L4='def inb_l4:
  (.protocol // "") as $pr |
  (.streamSettings.method // .streamSettings.network // "raw") as $net |
  (.streamSettings.security // "none") as $sec |
  (.streamSettings.tlsSettings.alpn // []) as $alpn |
  if $pr == "hysteria" then "udp"
  elif $pr == "socks" then "both"
  elif $pr == "vless" and $net == "xhttp" and $sec == "tls" and $alpn == ["h3"] then "udp"
  else "tcp" end;'

LOCK_DIR="/run/xray-panel.lock"
[[ -d /run && -w /run ]] || LOCK_DIR="${TMPDIR:-/tmp}/xray-panel.lock"
LOCK_OWNED=0
RUN_TMP=""

OS_TYPE=""
OS_ID=""
OS_NAME=""
OS_SHORT=""
SERVICE_PATH=""
IS_MUSL=0
GH_PROXY="${GH_PROXY:-}"

# 运行时内联缓存（无旁路文件）
declare -A _PUB_CACHE=()
declare -A _VENC_SESSION_CACHE=()
_SCHEMA_PROBED=0
_STREAM_NET_KEY="method"
_VLESS_USERS_KEY="users"

# ═══════════════════════════════════════════════════════════════════════════════
# 1. 极简 UI 引擎与 GitHub Callout 视觉系统
# ═══════════════════════════════════════════════════════════════════════════════
B=$'\e[1m' D=$'\e[2m' N=$'\e[0m'
C=$'\e[36m'
C_NOTE=$'\e[94m'      # [信息] 蓝
C_TIP=$'\e[32m'       # [提示] 绿
C_IMPORTANT=$'\e[35m' # [重要] 紫
C_WARNING=$'\e[33m'   # [警告] 黄
C_CAUTION=$'\e[31m'   # [危险] 红

RL_B=$'\001\e[1m\002' RL_D=$'\001\e[2m\002' RL_N=$'\001\e[0m\002'
_UTF8_CHAR="中"
UI_W=64
RULE=""

# 让 read -e 在输入交互中支持 Esc 单键取消
set -o emacs 2>/dev/null || true
bind "set keyseq-timeout 80" 2>/dev/null || true
bind '"\e": "\C-a\C-k0\n"' 2>/dev/null || true

clr() { clear 2>/dev/null || printf '\033[H\033[2J'; }
sleep_frac() { sleep "$1" 2>/dev/null || sleep 1; }

_repeat_ch() {
  local out=""
  (($2 <= 0)) && return 0
  printf -v out '%*s' "$2" ''
  printf '%s' "${out// /$1}"
}

_str_width() {
  local s=$1 ascii
  s=${s//●/x}
  s=${s//○/x}
  s=${s//·/x}
  s=${s//▸/x}
  s=${s//┃/x}
  ascii=${s//[^ -~]/}
  if ((${#_UTF8_CHAR} == 1)); then
    _W=$((${#s} * 2 - ${#ascii}))
  else
    _W=$((${#ascii} + (${#s} - ${#ascii}) * 2 / 3))
  fi
}

ui_refresh() {
  local cols=""
  [[ -t 1 ]] && cols=$(stty size 2>/dev/null | awk '{print $2}') || true
  [[ $cols =~ ^[0-9]+$ ]] || cols=${COLUMNS:-64}
  ((cols < 58)) && cols=58
  ((cols > 76)) && cols=76
  UI_W=$cols
  RULE="${D}$(_repeat_ch '─' $((UI_W - 2)))${N}"
}

pad_print() { # $1=text $2=target_width [$3=pre_color [$4=suf_color]]
  local s=$1 target=$2 pre=${3:-} suf=${4:-} pad
  _str_width "$s"
  pad=$((target - _W))
  ((pad < 1)) && pad=1
  printf "%s%s%s%*s" "$pre" "$s" "$suf" "$pad" ""
}

ui_kv() {
  printf "  "
  pad_print "$1" 14 "$D" "$N"
  printf "%s%s${N}\n" "${3:-}" "$2"
}

ui_step() {
  printf "\n  ${C}[%s/%s]${N} ${B}%s${N}\n" "$1" "$2" "$3"
}

# 按显示宽度折行（保留 UTF-8 字符完整性），每行通过回调输出
_wrap_text() { # $1=text $2=max_width -> lines in _WRAPPED_LINES array
  local text=$1 maxw=$2
  _WRAPPED_LINES=()
  [[ -n $text ]] || { _WRAPPED_LINES=(""); return 0; }
  ((maxw < 16)) && maxw=16
  local i=0 len=${#text} cur="" cw=0 ch ch_w
  while ((i < len)); do
    ch=${text:i:1}
    if [[ $ch == $'\n' ]]; then
      _WRAPPED_LINES+=("$cur")
      cur=""
      cw=0
      ((++i))
      continue
    fi
    _str_width "$ch"
    ch_w=$_W
    if ((cw > 0 && cw + ch_w > maxw)); then
      _WRAPPED_LINES+=("$cur")
      cur=$ch
      cw=$ch_w
    else
      cur+=$ch
      ((cw += ch_w))
    fi
    ((++i))
  done
  [[ -n $cur || ${#_WRAPPED_LINES[@]} -eq 0 ]] && _WRAPPED_LINES+=("$cur")
}

# GitHub Callout 块渲染：callout <note|tip|important|warning|caution> <line1> [line2...]
callout() {
  local kind=${1:-note}
  shift || true
  (($# > 0)) || return 0
  local col tag fd=1
  case $kind in
    note | info) col=$C_NOTE tag="[信息]" ;;
    tip | ok) col=$C_TIP tag="[提示]" ;;
    important) col=$C_IMPORTANT tag="[重要]" ;;
    warning | warn) col=$C_WARNING tag="[警告]" ;;
    caution | err) col=$C_CAUTION tag="[危险]"; fd=2 ;;
    *) col=$C_NOTE tag="[信息]" ;;
  esac

  local max_text_w=$((UI_W - 12))
  local first=1 raw_line wline
  for raw_line in "$@"; do
    _wrap_text "$raw_line" "$max_text_w"
    for wline in "${_WRAPPED_LINES[@]}"; do
      if ((first == 1)); then
        printf "  ${col}┃ %s${N} %s\n" "$tag" "$wline" >&"$fd"
        first=0
      else
        printf "  ${col}┃${N}        %s\n" "$wline" >&"$fd"
      fi
    done
  done
}

# 快捷语义封装（均输出 GitHub Callout 左竖线块）
c_note()      { callout note "$@"; }
c_tip()       { callout tip "$@"; }
c_important() { callout important "$@"; }
c_warning()   { callout warning "$@"; }
c_caution()   { callout caution "$@"; }

show_toast() { # $1=type(note|tip|important|warning|caution) $2=msg
  [[ -n ${1:-} && -n ${2:-} ]] || return 0
  echo
  callout "$1" "$2"
}

trim_ws() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

read_key() { # -> REPLY (ESC|ENTER|char); EOF 返回 1
  local k seq ch
  IFS= read -rsn1 k || return 1
  if [[ $k == $'\e' ]]; then
    if IFS= read -rsn1 -t 0.06 seq 2>/dev/null; then
      if [[ -z $seq ]]; then
        REPLY="ESC"
        return 0
      fi
      if [[ $seq == "[" || $seq == "O" ]]; then
        while IFS= read -rsn1 -t 0.02 ch 2>/dev/null; do
          [[ $ch =~ [A-Za-z~] ]] && break
        done
      fi
      REPLY=""
      return 0
    fi
    REPLY="ESC"
    return 0
  fi
  [[ -z $k ]] && {
    REPLY="ENTER"
    return 0
  }
  REPLY=$k
}

prompt_key() {
  echo
  printf "  ${C}›${N} "
  read_key || return 1
  echo
}

pause() {
  echo
  printf "  ${D}按任意键继续…${N}"
  read_key >/dev/null 2>&1 || true
  echo
}

ask() { # $1=prompt [$2=default] -> REPLY
  local p
  if [[ -n ${2:-} ]]; then
    p="  ${RL_B}$1${RL_N} ${RL_D}[$2]${RL_N}: "
    read -erp "$p" REPLY || return 1
    REPLY=${REPLY:-$2}
  else
    p="  ${RL_B}$1${RL_N}: "
    read -erp "$p" REPLY || return 1
  fi
}

ask_c() { ask "$@" && [[ $REPLY != 0 ]] || return 2; }

confirm() { # 默认 N
  printf "  ${C_WARNING}?${N} %s ${D}[y/N]${N}: " "$1"
  local rc=0
  read_key || rc=$?
  echo
  ((rc == 0)) && [[ $REPLY =~ ^[Yy]$ ]]
}

confirm_y() { # 默认 Y
  printf "  ${C_WARNING}?${N} %s ${D}[Y/n]${N}: " "$1"
  local rc=0
  read_key || rc=$?
  echo
  ((rc == 0)) && [[ $REPLY != [Nn] && $REPLY != "ESC" ]]
}

# ═══════════════════════════════════════════════════════════════════════════════
# 2. 运行时保护、环境检测与快捷命令
# ═══════════════════════════════════════════════════════════════════════════════
normalize_gh_proxy() {
  local p="${1:-${GH_PROXY:-}}"
  p=$(trim_ws "$p")
  if [[ -n $p ]]; then
    [[ $p =~ ^https?:// ]] || p="https://${p}"
    p="${p%/}/"
  fi
  printf '%s' "$p"
}

cleanup_runtime() {
  trap - EXIT INT TERM HUP
  [[ -t 0 ]] && stty echo 2>/dev/null || true
  [[ -n ${RUN_TMP:-} && -d $RUN_TMP ]] && rm -rf -- "$RUN_TMP"
  RUN_TMP=""
  rm -f "${CONF}.tmp."* "${CONF}.cand."*.json 2>/dev/null || true
  if ((LOCK_OWNED == 1)) && [[ -n ${LOCK_DIR:-} ]]; then
    rm -rf -- "$LOCK_DIR" 2>/dev/null || true
    LOCK_OWNED=0
  fi
}

on_signal() {
  local sig="$1"
  cleanup_runtime
  echo >&2
  case "$sig" in
    INT) exit 130 ;;
    TERM) exit 143 ;;
    HUP) exit 129 ;;
    *) exit 1 ;;
  esac
}

acquire_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    LOCK_OWNED=1
    printf '%s\n' "$$" >"$LOCK_DIR/pid"
    return 0
  fi
  local old_pid=""
  [[ -f $LOCK_DIR/pid ]] && old_pid=$(<"$LOCK_DIR/pid")
  if [[ $old_pid =~ ^[0-9]+$ ]] && ! kill -0 "$old_pid" 2>/dev/null; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      LOCK_OWNED=1
      printf '%s\n' "$$" >"$LOCK_DIR/pid"
      return 0
    fi
  fi
  c_caution "检测到另一个 Xray 面板实例正在运行${old_pid:+（PID: $old_pid）}，请勿并发操作。"
  exit 1
}

init_runtime() {
  set -o pipefail
  GH_PROXY=$(normalize_gh_proxy "${GH_PROXY:-}")
  RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/xray-panel.XXXXXX") || {
    c_caution "无法创建临时工作目录。"
    exit 1
  }
  trap cleanup_runtime EXIT
  trap 'on_signal INT' INT
  trap 'on_signal TERM' TERM
  trap 'on_signal HUP' HUP
}

check_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || {
    c_caution "请使用 root 权限运行此脚本。"
    exit 1
  }
}

check_tty() {
  [[ -t 0 ]] || {
    c_caution "请勿通过非交互管道直接执行，请使用 bash <(curl -fsSL ...) 运行。"
    exit 1
  }
}

check_os() {
  [[ -f /etc/os-release ]] || {
    c_caution "无法识别操作系统（缺少 /etc/os-release）。"
    exit 1
  }
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID,,}"
  local os_like="${ID_LIKE,,}"
  OS_NAME="${PRETTY_NAME:-$OS_ID}"
  OS_SHORT="${NAME:-$OS_ID} ${VERSION_ID:-}"
  OS_SHORT="${OS_SHORT% }"

  if [[ $OS_ID == debian || $OS_ID == ubuntu || " $os_like " == *" debian "* || " $os_like " == *" ubuntu "* ]] \
    && command -v apt-get >/dev/null 2>&1; then
    if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
      c_caution "检测到 ${OS_NAME}，但当前环境未运行 systemd (PID 1)，无法托管后台服务。"
      exit 1
    fi
    OS_TYPE="debian"
    SERVICE_PATH="/etc/systemd/system/xray.service"
  elif [[ $OS_ID == alpine || " $os_like " == *" alpine "* ]] \
    && command -v apk >/dev/null 2>&1; then
    if ! command -v rc-service >/dev/null 2>&1; then
      c_caution "检测到 Alpine，但缺少 OpenRC (rc-service)，无法托管后台服务。"
      exit 1
    fi
    OS_TYPE="alpine"
    SERVICE_PATH="/etc/init.d/xray"
  else
    c_caution "不支持当前系统 (${OS_NAME})，仅支持 Debian/Ubuntu (systemd) 与 Alpine (OpenRC)。"
    exit 1
  fi

  if [[ $OS_TYPE == alpine ]] || ldd --version 2>&1 | grep -qi musl; then
    IS_MUSL=1
  else
    IS_MUSL=0
  fi
}

install_pkgs() {
  local pkgs=("$@") log="${RUN_TMP}/deps.log"
  ((${#pkgs[@]} > 0)) || return 0
  c_note "正在安装必要依赖：${pkgs[*]}…"
  if [[ $OS_TYPE == alpine ]]; then
    apk add --no-cache "${pkgs[@]}" >"$log" 2>&1
  else
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >"$log" 2>&1 \
      && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${pkgs[@]}" >>"$log" 2>&1
  fi || {
    c_caution "依赖安装失败，请检查软件源或网络连接。"
    tail -n 12 "$log" 2>/dev/null || true
    return 1
  }
}

ensure_deps() {
  local pkgs=() c
  for c in curl jq openssl unzip awk ss; do
    command -v "$c" >/dev/null 2>&1 && continue
    case "$c" in
      ss) pkgs+=(iproute2) ;;
      awk) [[ $OS_TYPE == debian ]] && pkgs+=(mawk) || pkgs+=(gawk) ;;
      *) pkgs+=("$c") ;;
    esac
  done
  [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/ssl/cert.pem ]] || pkgs+=(ca-certificates)
  ((${#pkgs[@]} == 0)) && return 0
  install_pkgs "${pkgs[@]}"
}

setup_shortcut() {
  local self=""
  self=$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "${BASH_SOURCE[0]:-$0}")
  mkdir -p "$INSTALL_DIR" /usr/local/bin 2>/dev/null || return 0
  if [[ $self == /* && -f $self && ! $self =~ ^/(dev|proc)/ ]]; then
    if [[ $self != "$INSTALL_SCRIPT" ]]; then
      if [[ ! -x $INSTALL_SCRIPT ]] || ! cmp -s "$self" "$INSTALL_SCRIPT" 2>/dev/null; then
        install -m 755 "$self" "$INSTALL_SCRIPT" 2>/dev/null || return 0
      fi
    else
      chmod 755 "$INSTALL_SCRIPT" 2>/dev/null || true
    fi
    ln -sfn "$INSTALL_SCRIPT" "$SHORTCUT_LINK" 2>/dev/null || true
  elif [[ ! -x $INSTALL_SCRIPT ]]; then
    # 从 bash <(curl ...) 启动时，尝试落盘本地副本以便注册 xm 快捷命令
    if curl -fsSL --connect-timeout 6 --max-time 20 "${GH_PROXY}${SCRIPT_URL}" -o "${INSTALL_SCRIPT}.tmp" 2>/dev/null \
      && bash -n "${INSTALL_SCRIPT}.tmp" 2>/dev/null; then
      mv -f "${INSTALL_SCRIPT}.tmp" "$INSTALL_SCRIPT"
      chmod 755 "$INSTALL_SCRIPT"
      ln -sfn "$INSTALL_SCRIPT" "$SHORTCUT_LINK" 2>/dev/null || true
    else
      rm -f "${INSTALL_SCRIPT}.tmp" 2>/dev/null || true
    fi
  else
    ln -sfn "$INSTALL_SCRIPT" "$SHORTCUT_LINK" 2>/dev/null || true
  fi
}

# ═══════════════════════════════════════════════════════════════════════════════
# 3. 校验器、网络探测与端口检测
# ═══════════════════════════════════════════════════════════════════════════════
rnd() {
  local len=${1:-12} out=""
  out=$(tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c "$len" || true)
  [[ -n $out ]] || out=$(openssl rand -hex "$(((len + 1) / 2))" | head -c "$len")
  printf '%s' "$out"
}

valid_port() {
  local p=$1
  [[ $p =~ ^[0-9]+$ ]] || return 1
  [[ $p =~ ^0[0-9] ]] && return 1
  ((p >= 1 && p <= 65535))
}

valid_sni() {
  local s=$1
  [[ -n $s && ${#s} -le 253 ]] || return 1
  [[ $s =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

valid_path() {
  local p=$1
  [[ $p == /* && ! $p =~ [[:space:]\?#] ]]
}

valid_cred() {
  local s=$1
  [[ -n $s && ! $s =~ [[:space:]] ]]
}

valid_json_obj() {
  local raw=$1
  [[ -n $raw ]] || return 1
  jq -e 'type == "object"' <<<"$raw" >/dev/null 2>&1
}

port_in_conf() { # $1=port $2=l4(tcp|udp|both) [$3=exclude_tag]
  local port=$1 l4=$2 ex=${3:-}
  [[ -s $CONF ]] || return 1
  jq -e --argjson p "$port" --arg l4 "$l4" --arg ex "$ex" "$_JQ_INB_L4"'
    any((.inbounds // [])[];
      (.tag // "") != $ex and (.port // 0) == $p and (
        inb_l4 as $il4 |
        ($l4 == "both" or $il4 == "both" or $l4 == $il4)
      )
    )
  ' "$CONF" >/dev/null 2>&1
}

port_listening_os() { # $1=port $2=l4(tcp|udp|both)
  local port=$1 l4=$2 flags=""
  case $l4 in
    tcp) flags="-ltn" ;;
    udp) flags="-lun" ;;
    both) flags="-ltun" ;;
  esac
  ss "$flags" 2>/dev/null | awk -v p=":$port" 'NR>1 {for(i=1;i<=NF;i++) if($i ~ p"$") {found=1}} END{exit !found}'
}

ask_port() { # $1=l4(tcp|udp|both) $2=out_var [$3=default_port [$4=exclude_tag]]
  local _ap_l4=$1 _ap_out=$2 _ap_def=${3:-} _ap_ex=${4:-} _ap_p
  if [[ -z $_ap_def ]]; then
    local _ap_try
    for _ap_try in 443 8443 10443 2053 2083; do
      if ! port_in_conf "$_ap_try" "$_ap_l4" "$_ap_ex" && ! port_listening_os "$_ap_try" "$_ap_l4"; then
        _ap_def=$_ap_try
        break
      fi
    done
    [[ -z $_ap_def ]] && _ap_def=$((RANDOM % 20000 + 20000))
  fi
  while :; do
    ask_c "监听端口 (1-65535，0 取消)" "$_ap_def" || return 2
    _ap_p=$(trim_ws "$REPLY")
    if ! valid_port "$_ap_p"; then
      c_caution "端口格式无效，请输入 1-65535 整数。"
      continue
    fi
    _ap_p=$((10#$_ap_p))
    if port_in_conf "$_ap_p" "$_ap_l4" "$_ap_ex"; then
      c_warning "端口 ${_ap_p} 已被现有入站占用（同传输层协议冲突）。"
      continue
    fi
    if port_listening_os "$_ap_p" "$_ap_l4"; then
      c_warning "检测到系统当前已有进程在监听端口 ${_ap_p}/${_ap_l4^^}。"
      confirm "仍要强制使用端口 ${_ap_p}？" || continue
    fi
    printf -v "$_ap_out" '%s' "$_ap_p"
    return 0
  done
}

ask_valid() { # $1=prompt $2=default $3=validator_fn $4=err_msg [$5=flags(empty_ok|trim)]
  local prompt=$1 def=$2 fn=$3 emsg=$4 flags=${5:-} v
  while :; do
    ask_c "$prompt" "$def" || return 2
    v=$REPLY
    [[ $flags == *trim* ]] && v=$(trim_ws "$v")
    if [[ -z $v && $flags == *empty_ok* ]]; then
      REPLY=""
      return 0
    fi
    if "$fn" "$v"; then
      REPLY=$v
      return 0
    fi
    c_caution "$emsg"
  done
}

ask_cred() { # $1=label $2=default $3=out_var
  ask_valid "$1" "$2" valid_cred "${1}不能为空且不可包含空白字符" "trim" || return $?
  printf -v "$3" '%s' "$REPLY"
}

ask_sni() { # $1=label $2=out_var [$3=default]
  ask_valid "$1" "${3:-$DEFAULT_SNI}" valid_sni "域名格式无效（示例: www.apache.org）" "trim" || return $?
  printf -v "$2" '%s' "$REPLY"
}

ask_path() { # $1=label $2=default $3=out_var
  local _aph_p
  while :; do
    ask_c "$1" "$2" || return 2
    _aph_p=$(trim_ws "$REPLY")
    [[ $_aph_p == /* ]] || _aph_p="/$_aph_p"
    if valid_path "$_aph_p"; then
      printf -v "$3" '%s' "$_aph_p"
      return 0
    fi
    c_caution "路径不可包含空白、? 或 #。"
  done
}

ipv6_enabled() {
  local dis=""
  [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]] && dis=$(</proc/sys/net/ipv6/conf/all/disable_ipv6)
  [[ $dis != 1 ]]
}

default_public_listen() {
  ipv6_enabled && echo "::" || echo "0.0.0.0"
}

_PUBLIC_IPV4=""
_PUBLIC_IPV6=""
_IP_PROBED=0
detect_public_ips() {
  ((_IP_PROBED == 1)) && return 0
  _IP_PROBED=1
  local ep
  for ep in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
    _PUBLIC_IPV4=$(curl -4 -fsSL --connect-timeout 2 --max-time 3 "$ep" 2>/dev/null | tr -d '[:space:]' || true)
    [[ $_PUBLIC_IPV4 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && break || _PUBLIC_IPV4=""
  done
  if ipv6_enabled && ip -6 addr show scope global 2>/dev/null | grep -q 'inet6 '; then
    for ep in "https://api64.ipify.org" "https://ipv6.icanhazip.com"; do
      _PUBLIC_IPV6=$(curl -6 -fsSL --connect-timeout 2 --max-time 3 "$ep" 2>/dev/null | tr -d '[:space:]' || true)
      [[ $_PUBLIC_IPV6 == *:* ]] && break || _PUBLIC_IPV6=""
    done
  fi
}

check_reality_sni() { # $1=domain -> 非阻塞检测 TLS 1.3 + h2
  local dom=$1
  c_note "正在探测 ${dom}:443 的 TLSv1.3 / ALPN h2 伪装适配性…"
  local out
  out=$(echo | openssl s_client -connect "${dom}:443" -servername "$dom" -tls1_3 -alpn h2 2>/dev/null || true)
  if grep -q "TLSv1.3" <<<"$out" && grep -q "ALPN protocol: h2" <<<"$out"; then
    c_tip "${dom} 支持 TLSv1.3 与 HTTP/2 (ALPN h2)，适合作为 Reality 目标站点。"
  elif grep -q "TLSv1.3" <<<"$out"; then
    c_warning "${dom} 支持 TLSv1.3 但未协商 ALPN h2，建议优先选用支持 h2 的常规大站。"
  else
    c_warning "无法确认 ${dom}:443 的 TLSv1.3 支持（可能为网络受限或不支持 TLS 1.3）。"
  fi
}

# ═══════════════════════════════════════════════════════════════════════════════
# 4. Xray-core 内核、服务托管与原子配置事务
# ═══════════════════════════════════════════════════════════════════════════════
svc_ctl() { # $1=start|stop|restart|enable|disable|is-active|is-enabled
  local act=$1
  if [[ $OS_TYPE == debian ]]; then
    case $act in
      is-active)  systemctl is-active --quiet xray ;;
      is-enabled) systemctl is-enabled --quiet xray ;;
      start | restart)
        systemctl reset-failed xray >/dev/null 2>&1 || true
        systemctl "$act" xray >/dev/null 2>&1
        ;;
      *)          systemctl "$act" xray >/dev/null 2>&1 ;;
    esac
  else
    case $act in
      is-active)  rc-service xray status >/dev/null 2>&1 ;;
      is-enabled) rc-update show default 2>/dev/null | grep -qw xray ;;
      enable)     rc-update add xray default >/dev/null 2>&1 ;;
      disable)    rc-update del xray default >/dev/null 2>&1 ;;
      *)          rc-service xray "$act" >/dev/null 2>&1 ;;
    esac
  fi
}

get_xray_version() {
  [[ -x $XR_BIN ]] || { echo "未安装"; return 0; }
  local v=""
  v=$("$XR_BIN" version 2>/dev/null | awk 'NR==1 && /^Xray/ {print $2; exit}')
  [[ -n $v ]] && echo "$v" || echo "未知"
}

xr_probe_schema() {
  ((_SCHEMA_PROBED == 1)) && return 0
  [[ -x $XR_BIN ]] || return 0
  _SCHEMA_PROBED=1
  local probe_f="${RUN_TMP}/schema_probe.json"
  cat >"$probe_f" <<'JSON'
{
  "inbounds": [{
    "tag": "probe",
    "listen": "127.0.0.1",
    "port": 65432,
    "protocol": "vless",
    "settings": {"users": [{"id": "00000000-0000-0000-0000-000000000000"}], "decryption": "none"},
    "streamSettings": {"method": "raw", "security": "none"}
  }],
  "outbounds": [{"protocol": "freedom"}]
}
JSON
  if "$XR_BIN" run -test -c "$probe_f" >/dev/null 2>&1; then
    _STREAM_NET_KEY="method"
    _VLESS_USERS_KEY="users"
  else
    _STREAM_NET_KEY="network"
    _VLESS_USERS_KEY="clients"
  fi
  rm -f "$probe_f"
}

xr_arch_slug() {
  case $(uname -m) in
    x86_64 | amd64) echo "64" ;;
    aarch64 | arm64) echo "arm64-v8a" ;;
    armv7l | armv7) echo "arm32-v7a" ;;
    s390x) echo "s390x" ;;
    riscv64) echo "riscv64" ;;
    *) return 1 ;;
  esac
}

install_service_unit() {
  if [[ $OS_TYPE == debian ]]; then
    cat >"$SERVICE_PATH" <<EOF
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
After=network.target nss-lookup.target
StartLimitIntervalSec=0

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
Environment=XRAY_LOCATION_ASSET=${XR_SHARE}
ExecStart=${XR_BIN} run -c ${CONF}
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$SERVICE_PATH"
    systemctl daemon-reload >/dev/null 2>&1 || true
    svc_ctl enable || true
  else
    cat >"$SERVICE_PATH" <<EOF
#!/sbin/openrc-run
name="xray"
description="Xray Service"
command="${XR_BIN}"
command_args="run -c ${CONF}"
command_background=true
pidfile="/run/xray.pid"
output_log="${XR_LOG}"
error_log="${XR_LOG}"
export XRAY_LOCATION_ASSET="${XR_SHARE}"

depend() {
  need net
  after firewall
}
EOF
    chmod 755 "$SERVICE_PATH"
    svc_ctl enable || true
  fi
}

conf_ensure_init() {
  mkdir -p "$XR_DIR" "$CERT_DIR" "$XR_SHARE"
  chmod 700 "$XR_DIR" "$CERT_DIR"
  [[ -s $CONF ]] && return 0
  cat >"$CONF" <<'JSON'
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "block"
      }
    ]
  }
}
JSON
  chmod 600 "$CONF"
}

conf_commit() { # $1=candidate_json_file [$2=restart_mode(auto|no)]
  local cand=$1 mode=${2:-auto}
  local fmt_tmp="${RUN_TMP}/candidate.json" bak_tmp
  if ! jq '.' "$cand" >"$fmt_tmp" 2>/dev/null; then
    rm -f "$fmt_tmp"
    c_caution "生成的 JSON 配置格式无效，已中止写入。"
    return 1
  fi
  chmod 600 "$fmt_tmp"

  if [[ -x $XR_BIN ]]; then
    local test_err
    if ! test_err=$("$XR_BIN" run -test -format json -c "$fmt_tmp" 2>&1); then
      rm -f "$fmt_tmp"
      c_caution "Xray 内核校验配置失败，已拒绝写入并保留原配置：" "$test_err"
      return 1
    fi
  fi

  local stage_tmp
  stage_tmp=$(mktemp "${CONF}.tmp.XXXXXX") || { rm -f "$fmt_tmp"; return 1; }
  cp -p "$fmt_tmp" "$stage_tmp"
  chmod 600 "$stage_tmp"
  rm -f "$fmt_tmp"

  bak_tmp="${RUN_TMP}/config.json.bak.$$"
  [[ -f $CONF ]] && cp -p "$CONF" "$bak_tmp"
  mv -f "$stage_tmp" "$CONF"
  chmod 600 "$CONF"

  if [[ $mode == auto && -x $XR_BIN && -f $SERVICE_PATH ]]; then
    if ! svc_ctl restart; then
      c_caution "服务重启失败，正在自动回滚配置…"
      if [[ -f $bak_tmp ]]; then
        cp -p "$bak_tmp" "$CONF"
        svc_ctl restart || true
      fi
      if [[ $OS_TYPE == debian ]]; then
        journalctl -u xray -n 10 --no-pager 2>/dev/null || true
      else
        tail -n 12 "$XR_LOG" 2>/dev/null || true
      fi
      return 1
    fi
  fi
  rm -f "$bak_tmp"
  return 0
}

conf_apply_jq() { # $1=jq_filter [extra jq args...]
  local filter=$1
  shift
  conf_ensure_init
  local cand="${RUN_TMP}/conf_cand.json"
  if ! jq "$@" "$filter" "$CONF" >"$cand" 2>/dev/null; then
    rm -f "$cand"
    c_caution "配置 JSON 变换失败。"
    return 1
  fi
  conf_commit "$cand" auto
  local rc=$?
  rm -f "$cand"
  return "$rc"
}

install_or_upgrade_xray() {
  title "安装 / 升级 Xray-core 内核"
  local arch cur_ver latest_tag api_json zip_url dgst_url
  if ! arch=$(xr_arch_slug); then
    c_caution "不支持当前 CPU 架构：$(uname -m)"
    pause; return 1
  fi
  cur_ver=$(get_xray_version)
  ui_kv "当前内核" "$cur_ver"
  ui_kv "目标架构" "Xray-linux-${arch}"
  ui_kv "GitHub 镜像" "${GH_PROXY:-未使用（直连）}"
  echo

  if confirm "是否设置/临时修改 GitHub 加速前缀（留空直连）？"; then
    ask "输入加速前缀（如 https://ghfast.top/，输入 - 清除）" "${GH_PROXY}" || return 0
    if [[ $REPLY == "-" ]]; then
      GH_PROXY=""
    else
      GH_PROXY=$(normalize_gh_proxy "$REPLY")
    fi
  fi

  c_note "正在查询 GitHub XTLS/Xray-core 最新版本…"
  api_json=$(curl -fsSL --connect-timeout 8 --max-time 20 "https://api.github.com/repos/XTLS/Xray-core/releases/latest" 2>/dev/null || true)
  latest_tag=$(jq -r '.tag_name // empty' <<<"$api_json" 2>/dev/null || true)
  if [[ -z $latest_tag ]]; then
    c_caution "获取最新版本号失败，请检查网络连接或 GitHub API 限流。"
    pause; return 1
  fi
  c_tip "发现最新版本：${latest_tag}（当前：${cur_ver}）"
  [[ "v${cur_ver#v}" == "$latest_tag" ]] && {
    confirm "当前已是最新版本 ${latest_tag}，仍要重新安装/覆盖？" || return 0
  } || {
    confirm_y "确认下载并部署 Xray-core ${latest_tag}？" || return 0
  }

  local zip_name="Xray-linux-${arch}.zip"
  local base="https://github.com/XTLS/Xray-core/releases/download/${latest_tag}"
  zip_url="${GH_PROXY}${base}/${zip_name}"
  dgst_url="${GH_PROXY}${base}/${zip_name}.dgst"

  local tmp_zip="${RUN_TMP}/${zip_name}" tmp_dgst="${RUN_TMP}/${zip_name}.dgst" tmp_ext="${RUN_TMP}/xr_ext"
  mkdir -p "$tmp_ext"
  c_note "正在下载 ${zip_name} 与校验文件…"
  if ! curl -fL --progress-bar --connect-timeout 10 --max-time 180 "$zip_url" -o "$tmp_zip"; then
    c_caution "内核压缩包下载失败。"
    pause; return 1
  fi
  if curl -fsSL --connect-timeout 8 --max-time 30 "$dgst_url" -o "$tmp_dgst" 2>/dev/null; then
    local expected actual
    expected=$(awk -F'= *' '/^SHA256=/{print $2; exit}' "$tmp_dgst" | tr -d '[:space:]')
    if [[ -n $expected ]]; then
      actual=$(sha256sum "$tmp_zip" | awk '{print $1}')
      if [[ ${expected,,} != "${actual,,}" ]]; then
        c_caution "SHA256 校验不匹配！文件可能损坏或被篡改，已中止安装。"
        pause; return 1
      fi
      c_tip "SHA256 校验通过。"
    fi
  else
    c_warning "未能获取 .dgst 校验文件，已跳过哈希校验。"
  fi

  unzip -qo "$tmp_zip" -d "$tmp_ext" || {
    c_caution "解压 ${zip_name} 失败。"
    pause; return 1
  }
  [[ -f ${tmp_ext}/xray ]] || {
    c_caution "压缩包内未找到 xray 可执行文件。"
    pause; return 1
  }

  local was_active=0
  svc_ctl is-active && was_active=1
  ((was_active == 1)) && svc_ctl stop || true

  install -m 755 "${tmp_ext}/xray" "${XR_BIN}.new"
  mv -f "${XR_BIN}.new" "$XR_BIN"
  mkdir -p "$XR_SHARE"
  [[ -f ${tmp_ext}/geoip.dat ]] && install -m 644 "${tmp_ext}/geoip.dat" "${XR_SHARE}/geoip.dat"
  [[ -f ${tmp_ext}/geosite.dat ]] && install -m 644 "${tmp_ext}/geosite.dat" "${XR_SHARE}/geosite.dat"
  rm -rf "$tmp_ext" "$tmp_zip" "$tmp_dgst"

  _SCHEMA_PROBED=0
  xr_probe_schema
  conf_ensure_init
  install_service_unit

  if svc_ctl restart; then
    c_tip "Xray-core ${latest_tag} 安装/升级完成，服务已启动运行。"
  else
    c_warning "Xray-core ${latest_tag} 已安装，但服务未能立即启动，请检查日志或配置。"
  fi
  pause
}

# ═══════════════════════════════════════════════════════════════════════════════
# 5. Xray 密钥派生、证书中心与协议辅助
# ═══════════════════════════════════════════════════════════════════════════════
xr_uuid() {
  local u=""
  [[ -x $XR_BIN ]] && u=$("$XR_BIN" uuid 2>/dev/null | tr -d '[:space:]') || true
  [[ -n $u ]] || u=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)
  printf '%s' "$u"
}

xr_sid() { openssl rand -hex 4; }

xr_x25519_gen() { # $1=priv_var $2=pub_var
  [[ -x $XR_BIN ]] || { c_caution "请先安装 Xray-core 内核再生成 Reality 密钥。"; return 1; }
  local _x2g_out _x2g_priv _x2g_pub
  _x2g_out=$("$XR_BIN" x25519 2>/dev/null) || { c_caution "执行 xray x25519 失败。"; return 1; }
  _x2g_priv=$(awk -F': *' '/^Private([[:space:]]*[Kk]ey)?:[[:space:]]*/{print $2; exit}' <<<"$_x2g_out" | tr -d '[:space:]')
  _x2g_pub=$(awk -F': *' '/^(Public ?[Kk]ey|Password([[:space:]]*\(PublicKey\))?):[[:space:]]*/{print $2; exit}' <<<"$_x2g_out" | tr -d '[:space:]')
  [[ -n $_x2g_priv && -n $_x2g_pub ]] || { c_caution "解析 Reality x25519 密钥输出失败。"; return 1; }
  _PUB_CACHE["$_x2g_priv"]=$_x2g_pub
  printf -v "$1" '%s' "$_x2g_priv"
  printf -v "$2" '%s' "$_x2g_pub"
}

xr_x25519_pub() { # $1=priv -> stdout pub
  local priv=$1 out pub
  [[ -n $priv ]] || return 1
  if [[ -n ${_PUB_CACHE["$priv"]:-} ]]; then
    printf '%s' "${_PUB_CACHE["$priv"]}"
    return 0
  fi
  [[ -x $XR_BIN ]] || return 1
  out=$("$XR_BIN" x25519 -i "$priv" 2>/dev/null) || return 1
  pub=$(awk -F': *' '/^(Public ?[Kk]ey|Password([[:space:]]*\(PublicKey\))?):[[:space:]]*/{print $2; exit}' <<<"$out" | tr -d '[:space:]')
  [[ -n $pub ]] || return 1
  _PUB_CACHE["$priv"]=$pub
  printf '%s' "$pub"
}

xr_vlessenc_gen() { # $1=pq|x25519 $2=native|xorpub|random $3=dec_var $4=enc_var
  [[ -x $XR_BIN ]] || { c_caution "请先安装 Xray-core 内核再生成 VLESS Encryption 密钥。"; return 1; }
  local _xvg_auth=$1 _xvg_mode=$2 _xvg_out _xvg_parsed _xvg_dec _xvg_enc
  _xvg_out=$("$XR_BIN" vlessenc 2>/dev/null) || {
    c_caution "当前内核不支持 xray vlessenc，请先升级至最新 Xray-core。"
    return 1
  }
  _xvg_parsed=$(awk -F'"' -v target="$_xvg_auth" '
    /^Authentication:/ {
      if ($0 ~ /ML-KEM-768/ || ($0 ~ /Post-Quantum/ && $0 !~ /not Post-Quantum/)) sec="pq"
      else if ($0 ~ /X25519/) sec="x25519"
      else sec=""
      next
    }
    sec == target && $2 == "decryption" { dec=$4 }
    sec == target && $2 == "encryption" { enc=$4 }
    END { print dec "\t" enc }
  ' <<<"$_xvg_out")
  IFS=$'\t' read -r _xvg_dec _xvg_enc <<<"$_xvg_parsed"
  [[ -n $_xvg_dec && -n $_xvg_enc ]] || { c_caution "解析 xray vlessenc 输出失败。"; return 1; }
  [[ $_xvg_dec =~ ^([^.]+)\.(native|xorpub|random)\.(.+)$ ]] && _xvg_dec="${BASH_REMATCH[1]}.${_xvg_mode}.${BASH_REMATCH[3]}"
  [[ $_xvg_enc =~ ^([^.]+)\.(native|xorpub|random)\.(.+)$ ]] && _xvg_enc="${BASH_REMATCH[1]}.${_xvg_mode}.${BASH_REMATCH[3]}"
  printf -v "$3" '%s' "$_xvg_dec"
  printf -v "$4" '%s' "$_xvg_enc"
}

# ── 证书读取、校验、ACME 与自签 ──
cert_sha256() {
  openssl x509 -noout -fingerprint -sha256 -in "$1" 2>/dev/null \
    | sed -e 's/.*=//' -e 's/://g' | tr '[:upper:]' '[:lower:]'
}

cert_extract_sni() { # $1=crt_path -> stdout domain/CN
  local crt=$1 sni=""
  [[ -f $crt ]] || return 1
  sni=$(openssl x509 -noout -ext subjectAltName -in "$crt" 2>/dev/null \
    | grep -oE 'DNS:[^,[:space:]]+' | head -n1 | sed 's/^DNS://')
  if [[ -z $sni ]]; then
    sni=$(openssl x509 -noout -subject -in "$crt" 2>/dev/null \
      | sed -n 's/.*CN *= *\([^,/]*\).*/\1/p' | head -n1)
  fi
  printf '%s' "$sni"
}

cert_is_selfsigned() { # $1=crt_path -> 0=self-signed 1=CA-signed
  local crt=$1 sub iss
  [[ -f $crt ]] || return 1
  sub=$(openssl x509 -noout -subject -in "$crt" 2>/dev/null || true)
  iss=$(openssl x509 -noout -issuer -in "$crt" 2>/dev/null || true)
  sub=${sub#subject=}
  iss=${iss#issuer=}
  [[ -n $sub && $sub == "$iss" ]]
}

cert_verify_pair() { # $1=crt $2=key
  local crt=$1 key=$2 pub_c pub_k
  [[ -s $crt && -s $key ]] || return 1
  pub_c=$(openssl x509 -in "$crt" -pubkey -noout 2>/dev/null || true)
  pub_k=$(openssl pkey -in "$key" -pubout 2>/dev/null || true)
  [[ -n $pub_c && $pub_c == "$pub_k" ]]
}

ensure_acme() {
  if [[ -x $ACME_BIN ]]; then
    if [[ -f ${ACME_HOME}/account.conf ]] && grep -q 'example\.com' "${ACME_HOME}/account.conf" 2>/dev/null; then
      sed -i '/example\.com/d' "${ACME_HOME}/account.conf" 2>/dev/null || true
    fi
    return 0
  fi
  c_note "正在安装 acme.sh 证书工具…"
  curl -fsSL https://get.acme.sh | sh -s >/dev/null 2>&1 || {
    c_caution "acme.sh 安装失败，请检查网络连接。"
    return 1
  }
  "$ACME_BIN" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
  [[ -x $ACME_BIN ]]
}

acme_reload_cmd() {
  if [[ $OS_TYPE == debian ]]; then
    echo "systemctl reload-or-restart xray >/dev/null 2>&1 || true"
  else
    echo "rc-service xray restart >/dev/null 2>&1 || true"
  fi
}

cert_issue_acme_http() { # $1=domain $2=out_crt $3=out_key
  local _cih_dom=$1 _cih_ocrt=$2 _cih_okey=$3
  c_important "HTTP-01 签发要求：域名 ${_cih_dom} 已解析至本机公网 IP，且 TCP 80 端口未被占用。"
  if port_listening_os 80 tcp; then
    c_caution "检测到本机 TCP 80 端口已被占用，请先释放 80 端口或改用 Cloudflare DNS-01 签发。"
    return 1
  fi
  command -v socat >/dev/null 2>&1 || install_pkgs socat || return 1
  ensure_acme || return 1

  local _cih_dst="${CERT_DIR}/${_cih_dom}"
  mkdir -p "$_cih_dst"
  c_note "正在通过 HTTP-01 向 Let's Encrypt 申请 ${_cih_dom} 证书…"
  if ! "$ACME_BIN" --issue -d "$_cih_dom" --standalone -k ec-256; then
    c_caution "HTTP-01 签发失败，请确认域名解析及防火墙 80 端口放行状态。"
    return 1
  fi
  "$ACME_BIN" --install-cert -d "$_cih_dom" --ecc \
    --fullchain-file "${_cih_dst}/fullchain.cer" \
    --key-file "${_cih_dst}/private.key" \
    --reloadcmd "$(acme_reload_cmd)" >/dev/null || return 1
  chmod 600 "${_cih_dst}/private.key"
  c_tip "证书已签发并部署至 ${_cih_dst}/"
  printf -v "$_cih_ocrt" '%s' "${_cih_dst}/fullchain.cer"
  printf -v "$_cih_okey" '%s' "${_cih_dst}/private.key"
}

cert_issue_acme_cf() { # $1=domain $2=out_crt $3=out_key
  local _cic_dom=$1 _cic_ocrt=$2 _cic_okey=$3
  c_important "Cloudflare DNS-01 签发支持通配符证书且无需占用 80 端口。"
  printf "    ${C}[1]${N}  CF API Token ${D}(Zone:DNS:Edit，推荐)${N}\n"
  printf "    ${C}[2]${N}  CF Global API Key + 邮箱\n"
  printf "    ${D}[0]  取消${N}\n"
  local _cic_am=0
  while :; do
    prompt_key || return 2
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 2 ;;
      1) _cic_am=1; break ;;
      2) _cic_am=2; break ;;
      *) c_warning "请输入 1、2 或 0。" ;;
    esac
  done

  if ((_cic_am == 1)); then
    ask_c "Cloudflare API Token" "" || return 2
    CF_Token=$(trim_ws "$REPLY")
    export CF_Token
    [[ -n $CF_Token ]] || { c_caution "CF_Token 不能为空。"; return 1; }
    unset CF_Key CF_Email
  else
    ask_c "Cloudflare 登录邮箱" "" || return 2
    CF_Email=$(trim_ws "$REPLY")
    export CF_Email
    ask_c "Cloudflare Global API Key" "" || return 2
    CF_Key=$(trim_ws "$REPLY")
    export CF_Key
    [[ -n $CF_Email && -n $CF_Key ]] || { c_caution "邮箱或 Key 不能为空。"; return 1; }
    unset CF_Token
  fi

  ensure_acme || return 1
  local _cic_dst="${CERT_DIR}/${_cic_dom}"
  mkdir -p "$_cic_dst"
  c_note "正在通过 dns_cf 向 Let's Encrypt 申请 ${_cic_dom} 证书…"
  if ! "$ACME_BIN" --issue --dns dns_cf -d "$_cic_dom" -k ec-256; then
    c_caution "Cloudflare DNS-01 签发失败，请检查 Token 权限与域名托管状态。"
    return 1
  fi
  "$ACME_BIN" --install-cert -d "$_cic_dom" --ecc \
    --fullchain-file "${_cic_dst}/fullchain.cer" \
    --key-file "${_cic_dst}/private.key" \
    --reloadcmd "$(acme_reload_cmd)" >/dev/null || return 1
  chmod 600 "${_cic_dst}/private.key"
  c_tip "证书已签发并部署至 ${_cic_dst}/"
  printf -v "$_cic_ocrt" '%s' "${_cic_dst}/fullchain.cer"
  printf -v "$_cic_okey" '%s' "${_cic_dst}/private.key"
}

cert_gen_selfsigned() { # $1=sni $2=out_crt $3=out_key
  local _cgs_sni=$1 _cgs_ocrt=$2 _cgs_okey=$3
  local _cgs_dst="${CERT_DIR}/selfsigned-${_cgs_sni}"
  mkdir -p "$_cgs_dst"
  openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 -subj "/CN=${_cgs_sni}" \
    -addext "subjectAltName=DNS:${_cgs_sni}" \
    -keyout "${_cgs_dst}/private.key" -out "${_cgs_dst}/fullchain.cer" >/dev/null 2>&1 || {
    c_caution "自签 ECDSA 证书生成失败。"
    return 1
  }
  chmod 600 "${_cgs_dst}/private.key"
  c_tip "已生成 10 年期自签 ECDSA P-256 证书（CN/SAN=${_cgs_sni}）。"
  c_warning "自签证书非公共 CA 签发，客户端连接时需开启 allowInsecure 或校验证书 SHA256 指纹。"
  printf -v "$_cgs_ocrt" '%s' "${_cgs_dst}/fullchain.cer"
  printf -v "$_cgs_okey" '%s' "${_cgs_dst}/private.key"
}

cert_list_local() { # 填充全局数组 _LOCAL_CERTS=("domain|crt|key|type|expiry")
  _LOCAL_CERTS=()
  [[ -d $CERT_DIR ]] || return 0
  local d crt key sni exp kind
  for d in "${CERT_DIR}"/*/; do
    [[ -d $d ]] || continue
    crt="${d}fullchain.cer"
    key="${d}private.key"
    [[ -s $crt && -s $key ]] || continue
    sni=$(cert_extract_sni "$crt" 2>/dev/null || basename "${d%/}")
    exp=$(openssl x509 -noout -enddate -in "$crt" 2>/dev/null | sed 's/^notAfter=//')
    cert_is_selfsigned "$crt" && kind="自签" || kind="ACME"
    _LOCAL_CERTS+=("${sni}|${crt}|${key}|${kind}|${exp}")
  done
}

cert_pick() { # $1=default_sni $2=out_sni $3=out_crt $4=out_key
  local _cp_def_sni=${1:-$DEFAULT_SNI} _cp_osni=$2 _cp_ocrt=$3 _cp_okey=$4
  cert_list_local
  local _cp_has=${#_LOCAL_CERTS[@]}

  printf "    ${C}[1]${N}  ACME 自动签发（HTTP-01，需 80 端口空闲）\n"
  printf "    ${C}[2]${N}  ACME 自动签发（Cloudflare DNS-01）\n"
  printf "    ${C}[3]${N}  一键生成自签证书（ECDSA P-256，免域名）\n"
  printf "    ${C}[4]${N}  手动指定已有证书与私钥路径\n"
  ((_cp_has > 0)) && printf "    ${C}[5]${N}  复用本机已有证书（检测到 ${_cp_has} 套）\n"
  printf "    ${D}[0]  取消${N}\n"

  local _cp_mode=0
  while :; do
    prompt_key || return 2
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 2 ;;
      1 | 2 | 3 | 4) _cp_mode=$REPLY; break ;;
      5) ((_cp_has > 0)) && { _cp_mode=5; break; } || c_warning "本机暂无已管理证书。" ;;
      *) c_warning "无效选项。" ;;
    esac
  done

  local _cp_sni="" _cp_crt="" _cp_key=""
  case $_cp_mode in
    1)
      ask_sni "签发证书域名" _cp_sni "" || return 2
      cert_issue_acme_http "$_cp_sni" _cp_crt _cp_key || return $?
      ;;
    2)
      ask_sni "签发证书域名" _cp_sni "" || return 2
      cert_issue_acme_cf "$_cp_sni" _cp_crt _cp_key || return $?
      ;;
    3)
      ask_sni "自签证书伪装域名 (CN/SAN)" _cp_sni "$_cp_def_sni" || return 2
      cert_gen_selfsigned "$_cp_sni" _cp_crt _cp_key || return $?
      ;;
    4)
      while :; do
        ask_c "证书文件路径 (fullchain.pem / .cer)" "" || return 2
        _cp_crt=$(trim_ws "$REPLY")
        ask_c "私钥文件路径 (private.key / .key)" "" || return 2
        _cp_key=$(trim_ws "$REPLY")
        if cert_verify_pair "$_cp_crt" "$_cp_key"; then
          _cp_sni=$(cert_extract_sni "$_cp_crt" 2>/dev/null || true)
          [[ -n $_cp_sni ]] || ask_sni "证书对应域名 (SNI)" _cp_sni "$_cp_def_sni" || return 2
          c_tip "证书与私钥匹配校验通过（SNI: ${_cp_sni}）。"
          break
        fi
        c_caution "证书或私钥不存在，或公钥与私钥不匹配，请重新输入。"
      done
      ;;
    5)
      echo
      local _cp_idx=1 _cp_item _cp_d _cp_c _cp_k _cp_kd _cp_exp
      for _cp_item in "${_LOCAL_CERTS[@]}"; do
        IFS='|' read -r _cp_d _cp_c _cp_k _cp_kd _cp_exp <<<"$_cp_item"
        printf "    ${C}[%d]${N}  %-26s ${D}%s · 截止 %s${N}\n" "$_cp_idx" "$_cp_d" "$_cp_kd" "$_cp_exp"
        ((++_cp_idx))
      done
      printf "    ${D}[0]  取消${N}\n"
      local _cp_pick
      while :; do
        ask_c "选择证书序号" "1" || return 2
        _cp_pick=$(trim_ws "$REPLY")
        [[ $_cp_pick =~ ^[0-9]+$ ]] && ((_cp_pick >= 1 && _cp_pick <= _cp_has)) && break
        c_warning "请输入 1-${_cp_has}。"
      done
      IFS='|' read -r _cp_sni _cp_crt _cp_key _ _ <<<"${_LOCAL_CERTS[$((_cp_pick - 1))]}"
      ;;
  esac
  printf -v "$_cp_osni" '%s' "$_cp_sni"
  printf -v "$_cp_ocrt" '%s' "$_cp_crt"
  printf -v "$_cp_okey" '%s' "$_cp_key"
}

# ═══════════════════════════════════════════════════════════════════════════════
# 6. 协议入站向导、编辑器与分享 URI 导出
# ═══════════════════════════════════════════════════════════════════════════════
proto_label() {
  case $1 in
    vless) echo "VLESS" ;;
    hysteria | hysteria2) echo "Hysteria2" ;;
    socks) echo "SOCKS5" ;;
    *) echo "$1" ;;
  esac
}

proto_l4() {
  case $1 in
    hysteria | hysteria2) echo "udp" ;;
    socks) echo "both" ;;
    *) echo "tcp" ;;
  esac
}

_inbound_summary_line() { # $1=json_row_tsv
  local tag proto port listen net sec dec alpn_csv="" l4="" enc_tag=""
  IFS=$'\t' read -r tag proto port listen net sec dec alpn_csv l4 <<<"$1"
  [[ -n $l4 ]] || l4=$(proto_l4 "$proto")
  local l4_lbl=${l4^^}
  [[ $l4 == both ]] && l4_lbl="TCP+UDP"
  local desc=""
  case $proto in
    vless)
      local net_u=${net^^} sec_u=${sec^^}
      if [[ $net == xhttp && $sec == tls && $alpn_csv == "h3" ]]; then
        net_u="XHTTP(H3)"
      fi
      [[ $sec == none ]] && sec_u="NO-TLS"
      [[ -n $dec && $dec != none ]] && enc_tag="+VEnc"
      desc="VLESS · ${net_u} · ${sec_u}${enc_tag}"
      ;;
    hysteria)
      desc="Hysteria2 · TLS"
      ;;
    socks)
      local scope="公网"
      [[ $listen == 127.0.0.1 ]] && scope="本机"
      local sec_u=${sec^^}
      [[ $sec == none || -z $sec ]] && sec_u="RAW"
      desc="SOCKS5 · ${sec_u} (${scope})"
      ;;
  esac
  pad_print "$tag" 15
  pad_print "$desc" 32
  printf ":%s/%s" "$port" "$l4_lbl"
}

pick_xhttp_alpn() { # $1=out_alpn_json $2=out_l4
  local _pxa_oalpn=$1 _pxa_ol4=$2
  echo
  printf "    ${D}XHTTP TLS HTTP 协议版本 (ALPN)：${N}\n"
  printf "    ${C}[1]${N}  HTTP/2 + HTTP/1.1 ${D}(TCP 监听，兼容 CDN / 反代，默认)${N}\n"
  printf "    ${C}[2]${N}  HTTP/3 (QUIC) ${D}(UDP 监听，Xray-core 独立 H3 入站)${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  local _pxa_json='["h2","http/1.1"]' _pxa_l4="tcp"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 2 ;;
      1) _pxa_json='["h2","http/1.1"]'; _pxa_l4="tcp"; break ;;
      2) _pxa_json='["h3"]'; _pxa_l4="udp"; break ;;
      *) c_warning "请输入 1、2 或 0。" ;;
    esac
  done
  if [[ $_pxa_l4 == udp ]]; then
    c_important "已启用 HTTP/3 (QUIC)，请确保云防火墙/安全组放行对应端口的 UDP 流量。"
  fi
  printf -v "$_pxa_oalpn" '%s' "$_pxa_json"
  printf -v "$_pxa_ol4" '%s' "$_pxa_l4"
}

pick_vless_enc_opts() { # $1=out_dec $2=out_enc $3=security
  local _pve_odec=$1 _pve_oenc=$2 _pve_sec=$3
  echo
  c_important "VLESS Encryption 提供端到端 AEAD 加密（即使传输安全选择无 TLS 亦可加密传输）。"
  printf "    ${C}[1]${N}  ML-KEM-768 后量子加密 · native ${D}(推荐)${N}\n"
  printf "    ${C}[2]${N}  ML-KEM-768 后量子加密 · xorpub\n"
  printf "    ${C}[3]${N}  ML-KEM-768 后量子加密 · random\n"
  printf "    ${C}[4]${N}  X25519 轻量加密 · native\n"
  printf "    ${D}[0]  取消${N}\n"
  local _pve_auth="pq" _pve_mode="native"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 2 ;;
      1) _pve_auth="pq"; _pve_mode="native"; break ;;
      2) _pve_auth="pq"; _pve_mode="xorpub"; break ;;
      3) _pve_auth="pq"; _pve_mode="random"; break ;;
      4) _pve_auth="x25519"; _pve_mode="native"; break ;;
      *) c_warning "请输入 1-4 或 0。" ;;
    esac
  done
  local _pve_dec="" _pve_enc=""
  xr_vlessenc_gen "$_pve_auth" "$_pve_mode" _pve_dec _pve_enc || return 1
  printf -v "$_pve_odec" '%s' "$_pve_dec"
  printf -v "$_pve_oenc" '%s' "$_pve_enc"
}

wizard_xhttp_extra() { # $1=out_extra_json
  local o_extra=$1
  echo
  printf "    ${C}[1]${N}  标准精简模式（仅 path / host / mode，推荐）\n"
  printf "    ${C}[2]${N}  附加服务端填充与调优预设（xPaddingBytes: 100-1000）\n"
  printf "    ${C}[3]${N}  手动输入自定义 extra JSON 对象\n"
  printf "    ${D}[0]  保持空 extra${N}\n"
  local choice=1
  while :; do
    prompt_key || return 2
    case $REPLY in
      "" | ENTER | 1 | 0 | q | Q | ESC) printf -v "$o_extra" '%s' ""; return 0 ;;
      2) printf -v "$o_extra" '%s' '{"xPaddingBytes":"100-1000"}'; return 0 ;;
      3) choice=3; break ;;
      *) c_warning "请输入 1-3 或 0。" ;;
    esac
  done
  if ((choice == 3)); then
    c_note "请输入合法 JSON 对象，例如 {\"xPaddingBytes\":\"100-1000\",\"noGRPCHeader\":false}"
    while :; do
      ask_c "extra JSON" "" || { printf -v "$o_extra" '%s' ""; return 0; }
      if valid_json_obj "$REPLY"; then
        printf -v "$o_extra" '%s' "$(jq -c '.' <<<"$REPLY")"
        return 0
      fi
      c_caution "输入的不是合法 JSON 对象。"
    done
  fi
}

wizard_add_vless() { # $1=out_tag
  xr_probe_schema
  local port l4="tcp" tr sec use_enc=0 dec="none" enc="" sni="" priv="" pub="" sid="" crt="" key=""
  local alpn_json='["h2","http/1.1"]' path="" xhost="" xmode="auto" xextra="" uuid="" tag=""

  ui_step 1 4 "传输方式 (Transport)"
  printf "    ${C}[1]${N}  RAW ${D}(原 TCP，配合 Reality/TLS 支持 Vision 流控)${N}\n"
  printf "    ${C}[2]${N}  XHTTP ${D}(支持 CDN / HTTP2·HTTP3 / 上下行分离)${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 2 ;;
      1) tr="raw"; break ;;
      2) tr="xhttp"; break ;;
      *) c_warning "请输入 1、2 或 0。" ;;
    esac
  done

  ui_step 2 4 "传输安全 (Security)"
  printf "    ${C}[1]${N}  REALITY ${D}(无需证书，抗主动探测，推荐)${N}\n"
  printf "    ${C}[2]${N}  TLS ${D}(需域名证书或自签证书)${N}\n"
  printf "    ${C}[3]${N}  无 TLS ${D}(强制搭配 VLESS Encryption 独立加密)${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 2 ;;
      1) sec="reality"; break ;;
      2) sec="tls"; break ;;
      3) sec="none"; use_enc=1; break ;;
      *) c_warning "请输入 1-3 或 0。" ;;
    esac
  done

  if [[ $tr == xhttp && $sec == tls ]]; then
    pick_xhttp_alpn alpn_json l4 || return $?
  fi

  if ((use_enc == 0)); then
    echo
    confirm "是否额外叠加 VLESS Encryption (ML-KEM-768 / X25519)？" && use_enc=1
  fi
  if ((use_enc == 1)); then
    pick_vless_enc_opts dec enc "$sec" || return $?
  fi

  ui_step 3 4 "监听端口 (${l4^^})"
  ask_port "$l4" port || return 2

  ui_step 4 4 "传输与安全参数配置"
  if [[ $tr == xhttp ]]; then
    ask_path "XHTTP Path" "/$(rnd 8)" path || return 2
    ask_valid "XHTTP Host（回车留空不限）" "" valid_sni "Host 格式无效" "empty_ok trim" || return 2
    xhost=$REPLY
    echo
    printf "    ${D}XHTTP Mode：${N} ${C}[1]${N} auto  ${C}[2]${N} packet-up  ${C}[3]${N} stream-up  ${C}[4]${N} stream-one\n"
    while :; do
      prompt_key || return 2
      case $REPLY in
        "" | ENTER | 1) xmode="auto"; break ;;
        2) xmode="packet-up"; break ;;
        3) xmode="stream-up"; break ;;
        4) xmode="stream-one"; break ;;
        0 | q | Q | ESC) return 2 ;;
        *) c_warning "请输入 1-4。" ;;
      esac
    done
    wizard_xhttp_extra xextra || return 2
  fi

  if [[ $sec == reality ]]; then
    ask_sni "Reality 伪装目标域名 (SNI)" sni || return 2
    check_reality_sni "$sni"
    xr_x25519_gen priv pub || return 1
    sid=$(xr_sid)
  elif [[ $sec == tls ]]; then
    cert_pick "$DEFAULT_SNI" sni crt key || return $?
  fi

  uuid=$(xr_uuid)
  [[ -n $uuid ]] || { c_caution "生成 UUID 失败。"; return 1; }
  [[ $tr == xhttp && $l4 == udp ]] && tag="vless-h3-${port}" || tag="vless-${port}"
  if [[ -s $CONF ]] && jq -e --arg t "$tag" 'any((.inbounds // [])[]; .tag == $t)' "$CONF" >/dev/null 2>&1; then
    tag="${tag}-$(rnd 3)"
  fi
  local listen xextra_json
  listen=$(default_public_listen)
  xextra_json=${xextra:-'{}'}

  local new_inb
  new_inb=$(jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg net_k "$_STREAM_NET_KEY" --arg users_k "$_VLESS_USERS_KEY" \
    --arg tr "$tr" --arg sec "$sec" --arg dec "$dec" --arg uuid "$uuid" \
    --arg sni "$sni" --arg priv "$priv" --arg sid "$sid" \
    --arg crt "$crt" --arg key "$key" --argjson alpn "$alpn_json" \
    --arg path "$path" --arg xhost "$xhost" --arg xmode "$xmode" --arg xextra "$xextra_json" '
    {
      tag: $tag,
      listen: $listen,
      port: $port,
      protocol: "vless",
      settings: {
        ($users_k): [
          (if $tr == "raw" then {id: $uuid, flow: "xtls-rprx-vision", email: "u1"}
           else {id: $uuid, email: "u1"} end)
        ],
        decryption: $dec
      },
      streamSettings: (
        {($net_k): $tr, security: $sec}
        + (if $sec == "reality" then {
            realitySettings: {show: false, target: ($sni + ":443"), serverNames: [$sni], privateKey: $priv, shortIds: [$sid]}
          } elif $sec == "tls" then {
            tlsSettings: ({minVersion: "1.2", alpn: $alpn, certificates: [{certificateFile: $crt, keyFile: $key}]}
              + (if $sni != "" then {serverName: $sni} else {} end))
          } else {} end)
        + (if $tr == "xhttp" then {
            xhttpSettings: (
              {path: $path, mode: $xmode}
              + (if $xhost != "" then {host: $xhost} else {} end)
              + (if ($xextra | fromjson | length) > 0 then {extra: ($xextra | fromjson)} else {} end)
            )
          } else {} end)
      ),
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}
    }
  ')

  conf_apply_jq '.inbounds += [$inb]' --argjson inb "$new_inb" || return 1
  if [[ -n $enc ]]; then
    _VENC_SESSION_CACHE["$tag"]=$enc
  fi
  printf -v "$1" '%s' "$tag"
}

wizard_add_hysteria() { # $1=out_tag
  xr_probe_schema
  local port sni="" crt="" key="" pw="" obfs="" tag=""
  ui_step 1 4 "监听端口 (UDP)"
  ask_port udp port || return 2

  ui_step 2 4 "TLS 证书配置"
  cert_pick "$DEFAULT_SNI" sni crt key || return $?

  ui_step 3 4 "认证密码"
  ask_cred "Hysteria2 连接密码" "$(rnd 16)" pw || return 2

  ui_step 4 4 "可选混淆 (Salamander)"
  if confirm "是否开启 Salamander UDP 数据包混淆？"; then
    ask_cred "Salamander 混淆密码" "$(rnd 16)" obfs || return 2
  fi

  tag="hy2-${port}"
  local listen; listen=$(default_public_listen)
  local new_inb
  new_inb=$(jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg net_k "$_STREAM_NET_KEY" --arg pw "$pw" \
    --arg sni "$sni" --arg crt "$crt" --arg key "$key" --arg obfs "$obfs" '
    {
      tag: $tag,
      listen: $listen,
      port: $port,
      protocol: "hysteria",
      settings: {
        version: 2,
        users: [{auth: $pw, email: "u1"}]
      },
      streamSettings: (
        {
          ($net_k): "hysteria",
          hysteriaSettings: {version: 2, udpIdleTimeout: 60},
          security: "tls",
          tlsSettings: ({minVersion: "1.3", alpn: ["h3"], certificates: [{certificateFile: $crt, keyFile: $key}]}
            + (if $sni != "" then {serverName: $sni} else {} end))
        }
        + (if $obfs != "" then {
            finalmask: {
              udp: [{type: "salamander", settings: {password: $obfs}}]
            }
          } else {} end)
      ),
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}
    }
  ')
  conf_apply_jq '.inbounds += [$inb]' --argjson inb "$new_inb" || return 1
  printf -v "$1" '%s' "$tag"
}

wizard_add_socks() { # $1=out_tag
  xr_probe_schema
  local port listen_scope="127.0.0.1" sec="none" sni="" crt="" key="" user="" pass="" tag=""
  ui_step 1 4 "监听端口 (TCP+UDP)"
  ask_port both port || return 2

  ui_step 2 4 "监听范围"
  printf "    ${C}[1]${N}  仅本机 127.0.0.1 ${D}(推荐，供本地转发/SSH 隧道)${N}\n"
  printf "    ${C}[2]${N}  公网全接口监听 ${D}(支持远程连接)${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 2 ;;
      1) listen_scope="127.0.0.1"; break ;;
      2) listen_scope=$(default_public_listen); break ;;
      *) c_warning "请输入 1、2 或 0。" ;;
    esac
  done

  ui_step 3 4 "传输安全"
  printf "    ${C}[1]${N}  RAW 明文传输\n"
  printf "    ${C}[2]${N}  TLS 加密传输 ${D}(Socks5-TLS)${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 2 ;;
      1) sec="none"; break ;;
      2) sec="tls"; break ;;
      *) c_warning "请输入 1、2 或 0。" ;;
    esac
  done

  if [[ $listen_scope != "127.0.0.1" && $sec == "none" ]]; then
    c_warning "公网监听且未启用 TLS 时，SOCKS5 凭据与流量将明文传输，请注意安全风险。"
  fi
  if [[ $sec == tls ]]; then
    cert_pick "$DEFAULT_SNI" sni crt key || return $?
  fi

  ui_step 4 4 "SOCKS5 认证凭据"
  ask_cred "用户名" "u$(rnd 5)" user || return 2
  ask_cred "密码" "$(rnd 12)" pass || return 2

  tag="socks-${port}"
  local new_inb
  new_inb=$(jq -n \
    --arg tag "$tag" --arg listen "$listen_scope" --argjson port "$port" \
    --arg net_k "$_STREAM_NET_KEY" --arg sec "$sec" \
    --arg user "$user" --arg pass "$pass" \
    --arg sni "$sni" --arg crt "$crt" --arg key "$key" '
    {
      tag: $tag,
      listen: $listen,
      port: $port,
      protocol: "socks",
      settings: {
        auth: "password",
        users: [{user: $user, pass: $pass}],
        udp: true
      },
      streamSettings: (
        {($net_k): "raw", security: $sec}
        + (if $sec == "tls" then {
            tlsSettings: ({minVersion: "1.2", certificates: [{certificateFile: $crt, keyFile: $key}]}
              + (if $sni != "" then {serverName: $sni} else {} end))
          } else {} end)
      ),
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}
    }
  ')
  conf_apply_jq '.inbounds += [$inb]' --argjson inb "$new_inb" || return 1
  printf -v "$1" '%s' "$tag"
}

# ── 从 config.json + 证书实时推导分享 URI ──
link_build() { # $1=tag $2=connect_host [$3=extra_client_override_json [$4=port_override]] -> stdout URI
  local tag=$1 host=$2 extra_ovr=${3:-} port_ovr=${4:-0}
  [[ -s $CONF ]] || return 1
  local priv crt pbk="" tsni="" insec=0 pcs="" enc_val=""
  priv=$(jq -r --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t) | .streamSettings.realitySettings.privateKey // empty] | .[0] // empty' "$CONF")
  [[ -n $priv ]] && pbk=$(xr_x25519_pub "$priv" 2>/dev/null || true)

  crt=$(jq -r --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.certificates[0].certificateFile // empty] | .[0] // empty' "$CONF")
  tsni=$(jq -r --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.serverName // empty] | .[0] // empty' "$CONF")
  if [[ -n $crt && -f $crt ]]; then
    [[ -z $tsni ]] && tsni=$(cert_extract_sni "$crt" 2>/dev/null || true)
    if cert_is_selfsigned "$crt"; then
      insec=1
      pcs=$(cert_sha256 "$crt" 2>/dev/null || true)
    fi
  fi
  enc_val=${_VENC_SESSION_CACHE["$tag"]:-}

  jq -r --arg t "$tag" --arg host "$host" --argjson povr "$port_ovr" --arg pbk "$pbk" \
    --arg tsni "$tsni" --argjson insec "$insec" --arg pcs "$pcs" \
    --arg enc "$enc_val" --arg eovr "$extra_ovr" '
    def br: if test(":") and (startswith("[") | not) then "[" + . + "]" else . end;
    def e: (. // "") | @uri;
    ([(.inbounds // [])[] | select(.tag == $t)] | .[0] // {}) as $inb |
    ($host | br) as $h |
    (if $povr > 0 then $povr else $inb.port end) as $cport |
    (($inb.settings.users // $inb.settings.clients // $inb.settings.accounts // [])[0] // {}) as $u |
    ($inb.streamSettings.method // $inb.streamSettings.network // "raw") as $tr |
    ($inb.streamSettings.security // "none") as $sec |
    if $inb.protocol == "socks" then
      "socks5://\($u.user | e):\($u.pass | e)@\($h):\($cport)"
      + (if $sec == "tls" then "?tls=1&sni=\($tsni | e)&allowInsecure=\($insec)" else "" end)
      + "#\($t | e)"
    elif $inb.protocol == "hysteria" then
      ([($inb.streamSettings.finalmask.udp // [])[] | select(.type == "salamander") | .settings.password // empty] | .[0] // "") as $obfs |
      "hysteria2://\($u.auth | e)@\($h):\($cport)/?sni=\($tsni | e)&insecure=\($insec)"
      + (if $pcs != "" then "&pinSHA256=\($pcs | e)" else "" end)
      + (if $obfs != "" then "&obfs=salamander&obfs-password=\($obfs | e)" else "" end)
      + "#\($t | e)"
    elif $inb.protocol == "vless" then
      ($inb.settings.decryption // "none") as $dec |
      (if $dec == "none" then "none" elif $enc != "" then $enc else "<REPLACE_WITH_CLIENT_ENCRYPTION>" end) as $use_enc |
      ($inb.streamSettings.realitySettings.serverNames[0] // "") as $rsni |
      ($inb.streamSettings.realitySettings.shortIds[0] // "") as $sid |
      ($inb.streamSettings.xhttpSettings.host // "") as $xhost |
      ($inb.streamSettings.xhttpSettings.path // "/") as $xpath |
      ($inb.streamSettings.xhttpSettings.mode // "auto") as $xmode |
      ($inb.streamSettings.tlsSettings.alpn // []) as $alpn |
      (if $eovr != "" then $eovr elif ($inb.streamSettings.xhttpSettings.extra // null) != null then ($inb.streamSettings.xhttpSettings.extra | tojson) else "" end) as $xextra |
      "vless://\($u.id | e)@\($h):\($cport)?encryption=\($use_enc | e)"
      + (if ($u.flow // "") != "" then "&flow=\($u.flow | e)" else "" end)
      + "&security=\($sec | e)"
      + (if $sec == "reality" then
          "&sni=\($rsni | e)&fp=chrome&pbk=\($pbk | e)&sid=\($sid | e)"
        elif $sec == "tls" then
          "&sni=\($tsni | e)&fp=chrome&allowInsecure=\($insec)"
          + (if $tr == "xhttp" and ($alpn | index("h3")) != null then "&alpn=" + (($alpn | join(",")) | e) else "" end)
          + (if $pcs != "" then "&pcs=\($pcs | e)" else "" end)
        else "" end)
      + (if $tr == "xhttp" then
          "&type=xhttp&mode=\($xmode | e)&path=\($xpath | e)"
          + (if $xhost != "" then "&host=\($xhost | e)" else "" end)
          + (if $xextra != "" then "&extra=\($xextra | e)" else "" end)
        else
          "&type=tcp"
        end)
      + "#\($t | e)"
    else "" end
  ' "$CONF"
}

# 为 XHTTP 构造上下行分离客户端 extra.downloadSettings JSON
build_xhttp_split_extra() { # $1=up_tag $2=host $3=out_var -> 0=ok 1=err 2=cancel
  local up_tag=$1 host=$2 out_var=$3
  local candidates=() row
  while IFS= read -r row; do
    [[ -n $row ]] && candidates+=("$row")
  done < <(jq -r --arg ut "$up_tag" '
    (.inbounds // [])[]
    | select(.tag != $ut and .protocol == "vless" and ((.streamSettings.method // .streamSettings.network // "") == "xhttp"))
    | "\(.tag)\t\(.port)\t\(.streamSettings.security // "none")"
  ' "$CONF")

  if ((${#candidates[@]} == 0)); then
    c_warning "当前没有其他 XHTTP 入站可用作下行节点，请先再创建一条 VLESS+XHTTP 入站。"
    return 1
  fi

  echo
  c_note "选择用于承载下行流量 (downloadSettings) 的第二条 XHTTP 入站："
  local i=1 t p s
  for row in "${candidates[@]}"; do
    IFS=$'\t' read -r t p s <<<"$row"
    printf "    ${C}[%d]${N}  %-16s :%s  (%s)\n" "$i" "$t" "$p" "${s^^}"
    ((++i))
  done
  printf "    ${D}[0]  取消${N}\n"
  local pick
  while :; do
    ask_c "选择下行入站序号" "1" || return 2
    pick=$(trim_ws "$REPLY")
    [[ $pick =~ ^[0-9]+$ ]] && ((pick >= 1 && pick <= ${#candidates[@]})) && break
    c_warning "请输入 1-${#candidates[@]}。"
  done
  local dtag dport dsec
  IFS=$'\t' read -r dtag dport dsec <<<"${candidates[$((pick - 1))]}"

  local dpriv dpbk="" dcrt dsni="" out_json=""
  dpriv=$(jq -r --arg t "$dtag" '[(.inbounds // [])[] | select(.tag == $t) | .streamSettings.realitySettings.privateKey // empty] | .[0] // empty' "$CONF")
  [[ -n $dpriv ]] && dpbk=$(xr_x25519_pub "$dpriv" 2>/dev/null || true)
  dcrt=$(jq -r --arg t "$dtag" '[(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.certificates[0].certificateFile // empty] | .[0] // empty' "$CONF")
  dsni=$(jq -r --arg t "$dtag" '[(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.serverName // empty] | .[0] // empty' "$CONF")
  [[ -z $dsni && -n $dcrt && -f $dcrt ]] && dsni=$(cert_extract_sni "$dcrt" 2>/dev/null || true)

  out_json=$(jq -c --arg up "$up_tag" --arg dt "$dtag" --arg addr "$host" --arg pbk "$dpbk" --arg tsni "$dsni" '
    ([(.inbounds // [])[] | select(.tag == $up)] | .[0].streamSettings.xhttpSettings.extra // {}) as $base_extra |
    ([(.inbounds // [])[] | select(.tag == $dt)] | .[0]) as $d |
    ($d.streamSettings.security // "none") as $sec |
    ($d.streamSettings.realitySettings.serverNames[0] // "") as $rsni |
    ($d.streamSettings.realitySettings.shortIds[0] // "") as $sid |
    (
      {
        path: ($d.streamSettings.xhttpSettings.path // "/"),
        mode: ($d.streamSettings.xhttpSettings.mode // "auto")
      }
      + (if ($d.streamSettings.xhttpSettings.host // "") != "" then {host: $d.streamSettings.xhttpSettings.host} else {} end)
    ) as $xobj |
    $base_extra + {
      downloadSettings: (
        {
          address: $addr,
          port: $d.port,
          network: "xhttp",
          security: $sec,
          xhttpSettings: $xobj
        }
        + (if $sec == "reality" then {
            realitySettings: {serverName: $rsni, fingerprint: "chrome", publicKey: $pbk, shortId: $sid}
          } elif $sec == "tls" then {
            tlsSettings: ({serverName: $tsni, fingerprint: "chrome"}
              + (if (($d.streamSettings.tlsSettings.alpn // []) | index("h3")) != null then {alpn: $d.streamSettings.tlsSettings.alpn} else {} end))
          } else {} end)
      )
    }
  ' "$CONF")
  printf -v "$out_var" '%s' "$out_json"
}

show_inbound_detail() { # $1=tag
  local tag=$1
  local raw
  raw=$(jq -r --arg t "$tag" '
    ([(.inbounds // [])[] | select(.tag == $t)] | .[0] // {}) as $inb |
    (($inb.settings.users // $inb.settings.clients // $inb.settings.accounts // [])[0] // {}) as $u |
    [
      ($inb.protocol // ""),
      ($inb.port // 0 | tostring),
      ($inb.listen // "::"),
      ($inb.streamSettings.method // $inb.streamSettings.network // "raw"),
      ($inb.streamSettings.security // "none"),
      ($inb.settings.decryption // "none"),
      ($u.id // $u.auth // $u.user // ""),
      ($u.pass // ""),
      (($inb.streamSettings.tlsSettings.alpn // []) | join(","))
    ] | join("\u001f")
  ' "$CONF")
  local proto port listen tr sec dec cred1 cred2 alpn_csv
  IFS=$'\x1f' read -r proto port listen tr sec dec cred1 cred2 alpn_csv <<<"$raw"
  [[ -n $proto ]] || { c_caution "未找到入站：${tag}"; pause; return 1; }

  detect_public_ips
  local connect_host="${_PUBLIC_IPV4:-${_PUBLIC_IPV6:-127.0.0.1}}"
  [[ $listen == 127.0.0.1 ]] && connect_host="127.0.0.1"

  local extra_ovr="" connect_port=0
  while :; do
    title "入站详情与分享链接 · ${tag}"
    ui_kv "协议" "$(proto_label "$proto")"
    ui_kv "监听地址" "${listen}:${port}"
    ui_kv "传输 / 安全" "${tr^^} · ${sec^^}"
    if [[ $proto == vless && $tr == xhttp && $sec == tls ]]; then
      ui_kv "ALPN" "${alpn_csv:-h2,http/1.1}"
    fi
    case $proto in
      vless)
        ui_kv "UUID" "$cred1"
        if [[ $dec != "none" ]]; then
          ui_kv "VLESS加密" "已开启 (${dec%%.*})"
        fi
        ;;
      hysteria)
        ui_kv "认证密码" "$cred1"
        ;;
      socks)
        ui_kv "用户名 / 密码" "${cred1} / ${cred2}"
        ;;
    esac
    local ep_disp="$connect_host"
    ((connect_port > 0)) && ep_disp="${connect_host}:${connect_port}"
    ui_kv "连接地址" "$ep_disp"
    echo

    local uri
    uri=$(link_build "$tag" "$connect_host" "$extra_ovr" "$connect_port")
    if [[ $proto == vless && $dec != "none" && -z ${_VENC_SESSION_CACHE["$tag"]:-} ]]; then
      c_warning "此入站启用了 VLESS Encryption，因采用无 meta.json 纯配置架构，请将链接中 <REPLACE_WITH_CLIENT_ENCRYPTION> 替换为创建时保存的 encryption 公钥。"
      echo
    elif [[ $proto == vless && $dec != "none" && -n ${_VENC_SESSION_CACHE["$tag"]:-} ]]; then
      c_important "VLESS Encryption 客户端 encryption 公钥仅暂存于本次会话，请立即复制保存下方完整链接："
      echo
    fi

    printf "  ${B}分享链接：${N}\n"
    printf "  ${C}%s${N}\n\n" "$uri"

    printf "  %s\n" "$RULE"
    local menu_line="  ${C}[1]${N} 切换连接地址 (IP/域名 或 host:port)"
    [[ $proto == vless && $tr == xhttp ]] && menu_line+="  ${C}[2]${N} 生成 XHTTP 上下行分离链接"
    printf "%s  ${D}[0] 返回${N}\n" "$menu_line"

    prompt_key || return 0
    case $REPLY in
      0 | q | Q | ESC | ENTER) return 0 ;;
      1)
        echo
        ask_c "输入分享链接地址（支持 IP/域名 或 NAT host:port）" "$ep_disp" || continue
        local raw_ep _rh="" _rp=""
        raw_ep=$(trim_ws "$REPLY")
        if [[ $raw_ep =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]+)$ ]]; then
          _rh=${BASH_REMATCH[1]}
          _rp=${BASH_REMATCH[2]}
        elif [[ $raw_ep =~ ^([^:]+):([0-9]+)$ ]]; then
          _rh=${BASH_REMATCH[1]}
          _rp=${BASH_REMATCH[2]}
        fi
        if [[ -n $_rp ]] && valid_port "$_rp"; then
          connect_host=$_rh
          connect_port=$((10#$_rp))
        else
          connect_host=$raw_ep
          connect_port=0
        fi
        ;;
      2)
        if [[ $proto == vless && $tr == xhttp ]]; then
          local sp="" sp_rc=0
          build_xhttp_split_extra "$tag" "$connect_host" sp || sp_rc=$?
          if ((sp_rc == 0)); then
            extra_ovr=$sp
          elif ((sp_rc == 1)); then
            pause
          fi
        fi
        ;;
    esac
  done
}

# ═══════════════════════════════════════════════════════════════════════════════
# 7. 入站编辑、删除、证书管理面板与日志查看
# ═══════════════════════════════════════════════════════════════════════════════
_read_inbound_rows() { # 填充全局数组 _INBOUND_ROWS
  _INBOUND_ROWS=()
  [[ -s $CONF ]] || return 0
  local line
  while IFS= read -r line; do
    [[ -n $line ]] && _INBOUND_ROWS+=("$line")
  done < <(jq -r "$_JQ_INB_L4"'
    (.inbounds // [])[] |
    [
      (.tag // ""),
      (.protocol // ""),
      (.port // 0 | tostring),
      (.listen // "::"),
      (.streamSettings.method // .streamSettings.network // "raw"),
      (.streamSettings.security // "none"),
      (.settings.decryption // "none"),
      ((.streamSettings.tlsSettings.alpn // []) | join(",")),
      inb_l4
    ] | @tsv
  ' "$CONF" 2>/dev/null)
}

select_inbound_tag() { # $1=action_title $2=out_tag -> 0=ok 2=cancel
  local act_title=$1 o_tag=$2
  _read_inbound_rows

  if ((${#_INBOUND_ROWS[@]} == 0)); then
    c_note "当前没有任何入站配置，请先添加入站。"
    pause
    return 2
  fi

  if ((${#_INBOUND_ROWS[@]} == 1)); then
    local only_tag
    IFS=$'\t' read -r only_tag _ <<<"${_INBOUND_ROWS[0]}"
    printf -v "$o_tag" '%s' "$only_tag"
    return 0
  fi

  title "$act_title"
  local i=1 line
  for line in "${_INBOUND_ROWS[@]}"; do
    printf "    ${C}[%d]${N}  %s\n" "$i" "$(_inbound_summary_line "$line")"
    ((++i))
  done
  printf "    ${D}[0]  返回${N}\n"

  local pick
  while :; do
    ask_c "选择入站序号" "1" || return 2
    pick=$(trim_ws "$REPLY")
    if [[ $pick =~ ^[0-9]+$ ]] && ((pick >= 1 && pick <= ${#_INBOUND_ROWS[@]})); then
      local t
      IFS=$'\t' read -r t _ <<<"${_INBOUND_ROWS[$((pick - 1))]}"
      printf -v "$o_tag" '%s' "$t"
      return 0
    fi
    c_warning "请输入 1-${#_INBOUND_ROWS[@]}。"
  done
}

edit_inbound_menu() { # $1=tag
  local tag=$1
  while :; do
    local meta
    meta=$(jq -r --arg t "$tag" "$_JQ_INB_L4"'
      ([(.inbounds // [])[] | select(.tag == $t)] | .[0] // {}) as $inb |
      [
        ($inb.protocol // ""),
        ($inb.port // 0 | tostring),
        ($inb.streamSettings.method // $inb.streamSettings.network // "raw"),
        ($inb.streamSettings.security // "none"),
        (($inb.streamSettings.tlsSettings.alpn // []) | join(",")),
        ($inb | inb_l4)
      ] | join("\t")
    ' "$CONF")
    local proto port tr sec alpn_csv l4
    IFS=$'\t' read -r proto port tr sec alpn_csv l4 <<<"$meta"
    [[ -n $proto ]] || return 0

    title "编辑入站 · ${tag}"
    ui_kv "协议" "$(proto_label "$proto")"
    ui_kv "当前端口" "${port} (${l4^^})"
    ui_kv "传输 / 安全" "${tr^^} · ${sec^^}"
    if [[ $proto == vless && $tr == xhttp && $sec == tls ]]; then
      ui_kv "ALPN" "${alpn_csv:-h2,http/1.1}"
    fi
    echo
    printf "    ${C}[1]${N}  修改监听端口\n"
    printf "    ${C}[2]${N}  重置认证凭据 (UUID / 密码)\n"
    local opt3_label="" opt4_label=""
    if [[ $sec == reality ]]; then
      opt3_label="更换 Reality 目标域名 (SNI)"
      opt4_label="重新生成 Reality x25519 密钥对"
    elif [[ $sec == tls ]]; then
      opt3_label="更换 TLS 证书"
    fi
    [[ -n $opt3_label ]] && printf "    ${C}[3]${N}  %s\n" "$opt3_label"
    [[ -n $opt4_label ]] && printf "    ${C}[4]${N}  %s\n" "$opt4_label"
    [[ $proto == vless && $tr == xhttp ]] && printf "    ${C}[5]${N}  修改 XHTTP Path / Host / Mode\n"
    [[ $proto == vless && $tr == xhttp && $sec == tls ]] && printf "    ${C}[6]${N}  切换 HTTP/3 / ALPN 协议版本\n"
    printf "    ${D}[0]  返回${N}\n"

    prompt_key || return 0
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 0 ;;
      1)
        local new_p=""
        ask_port "$l4" new_p "$port" "$tag" || continue
        conf_apply_jq '(.inbounds[] | select(.tag == $t) | .port) = $p' --arg t "$tag" --argjson p "$new_p" \
          && c_tip "端口已更新为 ${new_p}。" || true
        pause
        ;;
      2)
        case $proto in
          vless)
            local nu; nu=$(xr_uuid)
            conf_apply_jq '(.inbounds[] | select(.tag == $t) | .settings) |= (if has("users") then .users[0].id = $u else .clients[0].id = $u end)' \
              --arg t "$tag" --arg u "$nu" && c_tip "UUID 已重置：${nu}" || true
            ;;
          hysteria)
            local npw=""
            ask_cred "新连接密码" "$(rnd 16)" npw || continue
            conf_apply_jq '(.inbounds[] | select(.tag == $t) | .settings.users[0].auth) = $pw' \
              --arg t "$tag" --arg pw "$npw" && c_tip "连接密码已更新。" || true
            ;;
          socks)
            local nu="" np=""
            ask_cred "新用户名" "u$(rnd 5)" nu || continue
            ask_cred "新密码" "$(rnd 12)" np || continue
            conf_apply_jq '(.inbounds[] | select(.tag == $t) | .settings) |= (if has("users") then .users[0] = {user:$u, pass:$p} else .accounts[0] = {user:$u, pass:$p} end)' \
              --arg t "$tag" --arg u "$nu" --arg p "$np" && c_tip "SOCKS5 凭据已更新。" || true
            ;;
        esac
        pause
        ;;
      3)
        if [[ $sec == reality ]]; then
          local nsni=""
          ask_sni "新 Reality 目标域名 (SNI)" nsni || continue
          check_reality_sni "$nsni"
          conf_apply_jq '(.inbounds[] | select(.tag == $t) | .streamSettings.realitySettings) |= (.target = ($s + ":443") | .serverNames = [$s])' \
            --arg t "$tag" --arg s "$nsni" && c_tip "Reality SNI 已更新为 ${nsni}。" || true
          pause
        elif [[ $sec == tls ]]; then
          local nsni="" ncrt="" nkey=""
          cert_pick "$DEFAULT_SNI" nsni ncrt nkey || continue
          conf_apply_jq '(.inbounds[] | select(.tag == $t) | .streamSettings.tlsSettings) |= (.certificates = [{certificateFile: $c, keyFile: $k}] + (if $s != "" then {serverName: $s} else {} end))' \
            --arg t "$tag" --arg c "$ncrt" --arg k "$nkey" --arg s "$nsni" \
            && c_tip "TLS 证书已更新。" || true
          pause
        fi
        ;;
      4)
        if [[ $sec == reality ]]; then
          local npv="" npb="" nsid=""
          xr_x25519_gen npv npb || { pause; continue; }
          nsid=$(xr_sid)
          conf_apply_jq '(.inbounds[] | select(.tag == $t) | .streamSettings.realitySettings) |= (.privateKey = $pv | .shortIds = [$sid])' \
            --arg t "$tag" --arg pv "$npv" --arg sid "$nsid" \
            && c_tip "Reality 密钥对与 ShortID 已重新生成。" || true
          pause
        fi
        ;;
      5)
        if [[ $proto == vless && $tr == xhttp ]]; then
          local npath="" nhost=""
          ask_path "新 XHTTP Path" "/$(rnd 8)" npath || continue
          ask_valid "新 XHTTP Host（留空不限）" "" valid_sni "Host 格式无效" "empty_ok trim" || continue
          nhost=$REPLY
          conf_apply_jq '(.inbounds[] | select(.tag == $t) | .streamSettings.xhttpSettings) |= (del(.host) + {path: $p} + (if $h != "" then {host: $h} else {} end))' \
            --arg t "$tag" --arg p "$npath" --arg h "$nhost" \
            && c_tip "XHTTP 参数已更新。" || true
          pause
        fi
        ;;
      6)
        if [[ $proto == vless && $tr == xhttp && $sec == tls ]]; then
          local nalpn="" nl4=""
          pick_xhttp_alpn nalpn nl4 || continue
          if port_in_conf "$port" "$nl4" "$tag"; then
            c_caution "当前端口 ${port} 与其他入站在 ${nl4^^} 层存在冲突，请先修改端口后再切换。"
            pause
            continue
          fi
          conf_apply_jq '(.inbounds[] | select(.tag == $t) | .streamSettings.tlsSettings.alpn) = $a' \
            --arg t "$tag" --argjson a "$nalpn" \
            && c_tip "ALPN 已切换为 $(jq -r 'join(",")' <<<"$nalpn")。" || true
          pause
        fi
        ;;
    esac
  done
}

delete_inbound_flow() {
  local tag=""
  select_inbound_tag "删除入站" tag || return 0
  echo
  c_caution "确认删除入站 ${tag}？删除后该端口将立即停止监听，已下发客户端配置将失效。"
  confirm "确认删除 ${tag}？" || return 0
  if conf_apply_jq 'del(.inbounds[] | select(.tag == $t))' --arg t "$tag"; then
    unset "_VENC_SESSION_CACHE[$tag]"
    TOAST_KIND="tip"
    TOAST_MSG="已删除入站：${tag}"
  fi
}

cert_manage_menu() {
  while :; do
    title "TLS 证书管理中心"
    cert_list_local
    if ((${#_LOCAL_CERTS[@]} == 0)); then
      c_note "当前 ${CERT_DIR} 下暂无托管证书。"
    else
      local idx=1 item d c_p k_p kd exp
      for item in "${_LOCAL_CERTS[@]}"; do
        IFS='|' read -r d c_p k_p kd exp <<<"$item"
        printf "    ${C}[%d]${N}  %-26s ${D}%s · 截止 %s${N}\n" "$idx" "$d" "$kd" "$exp"
        ((++idx))
      done
    fi
    echo
    printf "  %s\n" "$RULE"
    printf "    ${C}[1]${N}  签发 / 生成新证书\n"
    printf "    ${C}[2]${N}  立即续期所有 ACME 证书\n"
    printf "    ${C}[3]${N}  删除本地托管证书目录\n"
    printf "    ${D}[0]  返回主菜单${N}\n"

    prompt_key || return 0
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 0 ;;
      1)
        local s="" c="" k=""
        echo
        cert_pick "$DEFAULT_SNI" s c k || true
        pause
        ;;
      2)
        if [[ -x $ACME_BIN ]]; then
          c_note "正在触发 acme.sh 强制续期检查…"
          "$ACME_BIN" --cron --force || c_warning "部分证书续期返回非零状态，请确认详情。"
        else
          c_note "尚未安装 acme.sh。"
        fi
        pause
        ;;
      3)
        ((${#_LOCAL_CERTS[@]} == 0)) && continue
        local pick
        ask_c "输入要删除的证书序号" "" || continue
        pick=$(trim_ws "$REPLY")
        if [[ $pick =~ ^[0-9]+$ ]] && ((pick >= 1 && pick <= ${#_LOCAL_CERTS[@]})); then
          local d c_p
          IFS='|' read -r d c_p _ _ _ <<<"${_LOCAL_CERTS[$((pick - 1))]}"
          local dir_p; dir_p=$(dirname "$c_p")
          c_caution "确认删除证书目录 ${dir_p}？若仍有入站引用该证书，服务将无法启动。"
          if confirm "确认删除？"; then
            rm -rf -- "$dir_p"
            c_tip "已删除 ${dir_p}。"
          fi
        fi
        pause
        ;;
    esac
  done
}

# ═══════════════════════════════════════════════════════════════════════════════
# 8. 服务控制、日志查看、卸载与主面板
# ═══════════════════════════════════════════════════════════════════════════════
core_service_menu() {
  while :; do
    title "内核与服务管理"
    local st="已停止" en="关闭"
    svc_ctl is-active && st="运行中"
    svc_ctl is-enabled && en="开启"
    ui_kv "内核版本" "$(get_xray_version)"
    ui_kv "服务状态" "$st"
    ui_kv "开机自启" "$en"
    echo
    printf "    ${C}[1]${N}  启动服务        ${C}[4]${N}  切换开机自启\n"
    printf "    ${C}[2]${N}  停止服务        ${C}[5]${N}  安装 / 升级 Xray-core\n"
    printf "    ${C}[3]${N}  重启服务        ${C}[6]${N}  校验当前配置文件\n"
    printf "    ${D}[0]  返回主菜单${N}\n"

    prompt_key || return 0
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 0 ;;
      1) svc_ctl start && c_tip "服务已启动。" || c_caution "服务启动失败，请查看日志。"; pause ;;
      2) svc_ctl stop && c_note "服务已停止。" || c_caution "停止服务失败。"; pause ;;
      3) svc_ctl restart && c_tip "服务已重启。" || c_caution "服务重启失败，请查看日志。"; pause ;;
      4)
        if svc_ctl is-enabled; then
          svc_ctl disable && c_note "已关闭开机自启。"
        else
          svc_ctl enable && c_tip "已开启开机自启。"
        fi
        pause
        ;;
      5) install_or_upgrade_xray ;;
      6)
        if [[ -x $XR_BIN && -s $CONF ]]; then
          local out
          if out=$("$XR_BIN" run -test -c "$CONF" 2>&1); then
            c_tip "配置校验通过：${CONF}"
          else
            c_caution "配置校验未通过：" "$out"
          fi
        else
          c_warning "内核或配置文件尚未就绪。"
        fi
        pause
        ;;
    esac
  done
}

view_logs() {
  title "Xray 运行日志"
  printf "    ${C}[1]${N}  查看最近 40 行日志\n"
  printf "    ${C}[2]${N}  实时追踪日志 (Ctrl+C 停止)\n"
  printf "    ${D}[0]  返回${N}\n"
  prompt_key || return 0
  case $REPLY in
    1)
      echo
      if [[ $OS_TYPE == debian ]]; then
        journalctl -u xray -n 40 --no-pager 2>/dev/null || c_note "暂无 journald 日志。"
      else
        [[ -f $XR_LOG ]] && tail -n 40 "$XR_LOG" || c_note "暂无日志文件 ${XR_LOG}。"
      fi
      pause
      ;;
    2)
      echo
      c_note "正在实时追踪日志，按 Ctrl+C 返回…"
      if [[ $OS_TYPE == debian ]]; then
        journalctl -u xray -f --no-pager 2>/dev/null || true
      else
        tail -f "$XR_LOG" 2>/dev/null || true
      fi
      ;;
  esac
}

uninstall_xray() {
  title "卸载与彻底清理"
  c_caution "此操作将停止并移除 Xray-core 内核、服务单元、配置及快捷命令 xm！"
  echo
  ui_kv "主程序" "$XR_BIN"
  ui_kv "配置文件" "$CONF"
  ui_kv "证书目录" "$CERT_DIR"
  ui_kv "快捷命令" "$SHORTCUT_LINK"
  echo

  confirm "确认彻底卸载 Xray-core 面板与内核？" || return 0
  svc_ctl stop || true
  svc_ctl disable || true
  if [[ $OS_TYPE == debian ]]; then
    rm -f "$SERVICE_PATH"
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl reset-failed xray >/dev/null 2>&1 || true
  else
    rm -f "$SERVICE_PATH" "$XR_LOG"
  fi
  rm -f "$XR_BIN" "${XR_BIN}.new" "$SHORTCUT_LINK"
  rm -rf "$XR_SHARE" "$INSTALL_DIR"
  if [[ -d $CERT_DIR ]] && confirm "是否同时删除 ${CERT_DIR} 下的 TLS 证书文件？"; then
    rm -rf "$XR_DIR"
  else
    rm -f "$CONF"
    c_note "证书目录已保留：${CERT_DIR}"
  fi
  c_tip "Xray-core 已卸载完成。"
  exit 0
}

add_inbound_menu() {
  [[ -x $XR_BIN ]] || {
    c_important "尚未安装 Xray-core 内核，正在进入内核安装流程…"
    install_or_upgrade_xray
    [[ -x $XR_BIN ]] || return 0
  }
  title "添加入站协议"
  printf "    ${C}[1]${N}  VLESS ${D}(RAW / XHTTP × REALITY / TLS / VLESS Encryption)${N}\n"
  printf "    ${C}[2]${N}  Hysteria2 ${D}(原生 QUIC + TLS + 可选 Salamander 混淆)${N}\n"
  printf "    ${C}[3]${N}  SOCKS5 ${D}(密码鉴权 + 本机/公网 + RAW/TLS)${N}\n"
  printf "    ${D}[0]  返回主菜单${N}\n"

  local tag="" rc=0
  while :; do
    prompt_key || return 0
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return 0 ;;
      1) wizard_add_vless tag; rc=$?; break ;;
      2) wizard_add_hysteria tag; rc=$?; break ;;
      3) wizard_add_socks tag; rc=$?; break ;;
      *) c_warning "请输入 1-3 或 0。" ;;
    esac
  done
  if ((rc == 0)) && [[ -n $tag ]]; then
    show_inbound_detail "$tag"
  elif ((rc == 1)); then
    pause
  fi
}

header() {
  ui_refresh
  clr
  local ver st_txt st_col en_txt cnt ip_txt
  ver=$(get_xray_version)
  if svc_ctl is-active; then
    st_txt="● 运行中"
    st_col=$C_TIP
  elif [[ -x $XR_BIN ]]; then
    st_txt="○ 已停止"
    st_col=$C_WARNING
  else
    st_txt="○ 未安装"
    st_col=$D
  fi
  svc_ctl is-enabled && en_txt="开" || en_txt="关"
  cnt=0
  [[ -s $CONF ]] && cnt=$(jq '(.inbounds // []) | length' "$CONF" 2>/dev/null || echo 0)
  detect_public_ips
  ip_txt="${_PUBLIC_IPV4:-${_PUBLIC_IPV6:-未知}}"

  local v_lbl="" sc_lbl=""
  [[ ! $ver =~ ^(未安装|未知)$ ]] && v_lbl="v${ver#v}"
  [[ -L $SHORTCUT_LINK ]] && sc_lbl="xm"

  local left_plain="Xray-core  ${st_txt}${v_lbl:+  $v_lbl}${sc_lbl:+ · $sc_lbl}"
  _str_width "$left_plain"
  local fill=$((UI_W - 4 - _W))
  ((fill < 2)) && fill=2

  printf "${C}╭─${N} ${B}Xray-core${N}  ${st_col}%s${N}" "$st_txt"
  [[ -n $v_lbl ]] && printf "  ${D}%s${N}" "$v_lbl"
  [[ -n $sc_lbl ]] && printf " ${D}· %s${N}" "$sc_lbl"
  printf " ${C}%s${N}\n" "$(_repeat_ch '─' "$fill")"

  printf "${C}│${N}  ${D}%s · %s · 入站 %s 个 · 自启 %s${N}\n" "${OS_SHORT:-$OS_NAME}" "$ip_txt" "$cnt" "$en_txt"
  printf "${C}╰%s${N}\n\n" "$(_repeat_ch '─' $((UI_W - 1)))"
}

title() {
  header
  printf "  ${C}▸${N} ${B}%s${N}\n\n" "$1"
}

bye() {
  clr
  c_note "$1"
  exit 0
}

render_inbound_overview() {
  printf "  ${D}当前入站${N}\n"
  _read_inbound_rows
  if ((${#_INBOUND_ROWS[@]} == 0)); then
    printf "    ${D}暂无入站（按 [1] 快速创建）${N}\n\n"
    return 0
  fi
  local line idx=1
  for line in "${_INBOUND_ROWS[@]}"; do
    printf "    ${C}#%d${N}  %s\n" "$idx" "$(_inbound_summary_line "$line")"
    ((++idx))
  done
  echo
}

TOAST_KIND=""
TOAST_MSG=""

main() {
  check_tty
  init_runtime
  check_root
  check_os
  acquire_lock
  ensure_deps || exit 1
  setup_shortcut
  conf_ensure_init
  [[ -x $XR_BIN ]] && xr_probe_schema

  while :; do
    header
    render_inbound_overview
    printf "  ${D}操作菜单${N}\n"
    printf "    ${C}[1]${N}  "; pad_print "添加入站" 24; printf "${C}[5]${N}  内核与服务管理\n"
    printf "    ${C}[2]${N}  "; pad_print "入站详情与分享链接" 24; printf "${C}[6]${N}  TLS 证书管理\n"
    printf "    ${C}[3]${N}  "; pad_print "编辑入站参数" 24; printf "${C}[7]${N}  查看运行日志\n"
    printf "    ${C}[4]${N}  "; pad_print "删除入站" 24; printf "${C_CAUTION}[8]${N}  彻底卸载\n"
    printf "    "; pad_print "" 29; printf "${D}[0]  退出面板${N}\n"
    echo
    printf "  %s\n" "$RULE"
    printf "  ${D}单键直达 · 按 [0/q/Esc] 退出${N}\n"
    show_toast "$TOAST_KIND" "$TOAST_MSG"
    TOAST_KIND=""
    TOAST_MSG=""

    prompt_key || bye "已退出 Xray-core 管理面板。"
    case $REPLY in
      "" | ENTER) continue ;;
      0 | q | Q | ESC)
        if [[ -L $SHORTCUT_LINK ]]; then
          bye "已退出 Xray-core 管理面板（输入 xm 可再次打开）。"
        else
          bye "已退出 Xray-core 管理面板。"
        fi
        ;;
      1) add_inbound_menu ;;
      2)
        local t=""
        select_inbound_tag "查看入站详情与分享链接" t && show_inbound_detail "$t"
        ;;
      3)
        local t=""
        select_inbound_tag "编辑入站参数" t && edit_inbound_menu "$t"
        ;;
      4) delete_inbound_flow ;;
      5) core_service_menu ;;
      6) cert_manage_menu ;;
      7) view_logs ;;
      8) uninstall_xray ;;
      *)
        TOAST_KIND="warning"
        TOAST_MSG="无效按键，请按 0-8。"
        ;;
    esac
  done
}

if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
