#!/bin/sh
# Xray-core 极简纯交互式管理脚本 (/usr/local/bin/xm)
# 兼容: Debian / Ubuntu / RHEL (systemd) · Alpine (OpenRC) · amd64 / arm64
# 协议: VLESS (RAW/REALITY/ENC, XHTTP/TLS H2/H3) · Hysteria2 · Socks5

# ───────── [Sec 0] POSIX sh 自举头 ─────────
if [ -z "${BASH_VERSION:-}" ]; then
  if [ ! -r "$0" ]; then
    printf '  [危险] 请通过 bash <(curl -fsSL ...) 或保存脚本为文件后执行。\n' >&2
    exit 1
  fi
  if command -v bash >/dev/null 2>&1; then
    exec bash "$0" "$@"
  fi
  if [ "$(id -u)" -ne 0 ]; then
    printf '  [危险] 请使用 root 权限运行本脚本（如 sudo -i 后再执行）。\n' >&2
    exit 1
  fi
  if command -v apk >/dev/null 2>&1; then
    printf '  [信息] 检测到系统缺少 bash，正在通过 apk 引导安装…\n'
    apk add --no-cache bash >/dev/null 2>&1 || {
      printf '  [危险] bash 安装失败，请检查 Alpine 软件源配置。\n' >&2
      exit 1
    }
    exec bash "$0" "$@"
  fi
  printf '  [危险] 未检测到 bash，请先手动安装 bash 后重试。\n' >&2
  exit 1
fi

set -uo pipefail
umask 077

for _p in /usr/local/sbin /usr/sbin /sbin /usr/local/bin /usr/bin /bin; do
  case ":${PATH:-}:" in
    *":${_p}:"*) ;;
    *) PATH="${PATH:+${PATH}:}${_p}" ;;
  esac
done
unset _p
export PATH

# ───────── [Sec 1] 全局常量与路径契约 ─────────
readonly PANEL_SIG="Xray-core 极简纯交互式管理脚本"
readonly SCRIPT_URL="https://raw.githubusercontent.com/xpeb/vps-tools/main/xray.sh"
readonly SCRIPT_LINK="/usr/local/bin/xm"
readonly OFFICIAL_REPO="XTLS/Xray-core"
readonly ACME_BIN="/root/.acme.sh/acme.sh"

readonly XRAY_BIN="/usr/local/bin/xray"
readonly XRAY_ETC="/usr/local/etc/xray"
readonly XRAY_CONFIG="${XRAY_ETC}/config.json"
readonly XRAY_STATE="${XRAY_ETC}/state.json"
readonly CERT_DIR="${XRAY_ETC}/certs"
readonly LOG_DIR="/var/log/xray"
readonly ERROR_LOG="${LOG_DIR}/error.log"
readonly XRAY_USER="xray"
readonly XRAY_GROUP="xray"

LOCK_FILE="/run/xm.lock"
[[ -d /run ]] || LOCK_FILE="${TMPDIR:-/tmp}/xm.lock"
RUN_TMP=""
LOCK_FD_OPEN=0

OS_TYPE=""    # alpine | debian | rhel
PKG_MGR=""    # apk | apt | dnf | yum
OS_ID=""
OS_SHORT=""
ARCH_ZIP=""
ARCH_LABEL=""
SERVICE_PATH=""
LOCAL_VER=""
LATEST_TAG=""
LATEST_VER=""
GH_PROXY="${GH_PROXY:-}"
SELECTED_CERT=""
SELECTED_KEY=""
SELECTED_SNI=""
SELECTED_CERT_MODE=""
WIZ_PORT=""

CANDIDATE_URLS=()
declare -A CANDIDATE_SHA=()

# ───────── [Sec 2] 素净极简 UI 原语与 5 类 Callout ─────────
USE_COLOR=0
G="" Y="" R="" N=""
CH_ON="*"
CH_OFF="-"

init_ui() {
  USE_COLOR=0
  if [[ -z ${NO_COLOR:-} && -t 1 ]]; then
    local ncolors=0
    if command -v tput >/dev/null 2>&1; then
      ncolors=$(tput colors 2>/dev/null || echo 0)
    elif [[ ${TERM:-} != "dumb" && -n ${TERM:-} ]]; then
      ncolors=8
    fi
    [[ $ncolors =~ ^[0-9]+$ ]] && ((ncolors >= 8)) && USE_COLOR=1
  fi

  if ((USE_COLOR)); then
    G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'
  else
    G="" Y="" R="" N=""
  fi

  local loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
  if [[ $loc == *UTF-8* || $loc == *utf-8* || $loc == *UTF8* || $loc == *utf8* ]]; then
    CH_ON="●"
    CH_OFF="○"
  else
    CH_ON="*"
    CH_OFF="-"
  fi
}

# 素净无彩色 Callout: NOTE / TIP / IMPORTANT / WARNING / CAUTION
c_info()      { printf '  [信息] %s\n' "$*"; }
c_tip()       { printf '  [提示] %s\n' "$*"; }
c_important() { printf '  [重要] %s\n' "$*"; }
c_warn()      { printf '  [警告] %s\n' "$*"; }
c_danger()    { printf '  [危险] %s\n' "$*" >&2; }

clr() { clear 2>/dev/null || printf '\033[H\033[2J'; }
sleep_frac() { sleep "$1" 2>/dev/null || sleep 1; }

header() {
  clr
  echo
  if [[ -n ${1:-} ]]; then
    printf '  Xray-core 管理面板 · %s\n\n' "$1"
  else
    printf '  Xray-core 管理面板  快捷指令：xm\n\n'
  fi
}

ui_kv() {
  local key="$1" val="$2"
  local ascii_only="${key//[^ -~]/}"
  local bytes=0 ascii_len=0 cjk_cnt=0 disp_w=0 pad=0
  LC_ALL=C eval 'bytes=${#key}'
  ascii_len=${#ascii_only}
  cjk_cnt=$(((bytes - ascii_len) / 3))
  disp_w=$((ascii_len + cjk_cnt * 2))
  pad=$((7 - disp_w))
  ((pad < 1)) && pad=1
  printf '  %s%*s%s\n' "$key" "$pad" "" "$val"
}

read_key() {
  local k="" seq="" ch=""
  IFS= read -rsn1 k || return 1
  if [[ $k == $'\e' ]]; then
    if IFS= read -rsn1 -t 0.05 seq 2>/dev/null; then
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
  if [[ -z $k ]]; then
    REPLY="ENTER"
    return 0
  fi
  REPLY="$k"
}

prompt_key() {
  local label="${1:-请选择}"
  printf '\n  %s: ' "$label"
  read_key || return 1
  printf '%s\n' "$REPLY"
}

pause() {
  printf '\n  按任意键继续…'
  read_key >/dev/null 2>&1 || true
  echo
}

ask() {
  local prompt="$1" def="${2:-}" ans=""
  if [[ -n $def ]]; then
    printf '  %s [%s]: ' "$prompt" "$def"
  else
    printf '  %s: ' "$prompt"
  fi
  IFS= read -r ans || return 1
  ans="${ans#"${ans%%[![:space:]]*}"}"
  ans="${ans%"${ans##*[![:space:]]}"}"
  REPLY="${ans:-$def}"
}

ask_c() {
  while true; do
    ask "$@" || return 1
    [[ $REPLY == "0" ]] && return 1
    [[ -n $REPLY ]] && return 0
    c_warn "输入不能为空（输入 0 返回）。"
  done
}

confirm() {
  local ans=""
  printf '  %s [y/N]: ' "$1"
  IFS= read -r ans || return 1
  [[ $ans == [Yy] ]]
}

confirm_y() {
  local ans=""
  printf '  %s [Y/n]: ' "$1"
  IFS= read -r ans || return 1
  [[ -z $ans || $ans == [Yy] ]]
}

# ───────── [Sec 3] 并发锁、临时目录清理与 OS/Arch 探测 ─────────
normalize_gh_proxy() {
  local p="${GH_PROXY:-}"
  p="${p#"${p%%[![:space:]]*}"}"
  p="${p%"${p##*[![:space:]]}"}"
  [[ -n $p && $p != */ ]] && p="${p}/"
  GH_PROXY="$p"
}

cleanup_runtime() {
  if [[ -n ${RUN_TMP:-} && -d $RUN_TMP ]]; then
    rm -rf -- "$RUN_TMP" 2>/dev/null || true
  fi
  if ((LOCK_FD_OPEN)); then
    exec 9>&- 2>/dev/null || true
    LOCK_FD_OPEN=0
  fi
}

init_runtime() {
  RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/xm-run.XXXXXX") || {
    c_danger "无法创建临时工作目录。"
    exit 1
  }
  chmod 700 "$RUN_TMP" 2>/dev/null || true
  trap cleanup_runtime EXIT INT TERM HUP
}

acquire_lock() {
  ((LOCK_FD_OPEN)) && return 0
  command -v flock >/dev/null 2>&1 || return 0
  mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
  exec 9>"$LOCK_FILE" || {
    c_danger "无法打开并发锁文件: ${LOCK_FILE}"
    exit 1
  }
  LOCK_FD_OPEN=1
  if ! flock -n 9; then
    c_danger "检测到另一个 xm 实例正在运行，请勿并发写入配置！"
    exit 1
  fi
}

check_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    c_danger "请使用 root 权限运行本脚本（如 sudo -i 后再执行）。"
    exit 1
  fi
}

check_os_arch() {
  case "$(uname -m)" in
    x86_64 | amd64)  ARCH_ZIP="Xray-linux-64.zip"; ARCH_LABEL="amd64" ;;
    aarch64 | arm64) ARCH_ZIP="Xray-linux-arm64-v8a.zip"; ARCH_LABEL="arm64" ;;
    *) c_danger "不支持的系统架构: $(uname -m)（仅支持 amd64 / arm64）"; exit 1 ;;
  esac

  [[ -r /etc/os-release ]] || { c_danger "无法识别操作系统（缺少 /etc/os-release）！"; exit 1; }
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  local ver="${VERSION_ID:-}" id_like="${ID_LIKE:-}"

  case "$OS_ID" in
    alpine)
      OS_TYPE="alpine"; PKG_MGR="apk"; OS_SHORT="Alpine ${ver}"; SERVICE_PATH="/etc/init.d/xray"
      command -v rc-service >/dev/null 2>&1 || { c_danger "未检测到 OpenRC (rc-service)。"; exit 1; }
      ;;
    debian | ubuntu)
      OS_TYPE="debian"; PKG_MGR="apt"; OS_SHORT="${OS_ID^} ${ver}"; SERVICE_PATH="/etc/systemd/system/xray.service"
      ;;
    rhel | centos | rocky | almalinux | fedora | ol)
      OS_TYPE="rhel"
      command -v dnf >/dev/null 2>&1 && PKG_MGR="dnf" || PKG_MGR="yum"
      OS_SHORT="${NAME:-$OS_ID} ${ver}"; SERVICE_PATH="/etc/systemd/system/xray.service"
      ;;
    *)
      if [[ $id_like == *debian* || $id_like == *ubuntu* ]] && command -v apt-get >/dev/null 2>&1; then
        OS_TYPE="debian"; PKG_MGR="apt"; OS_SHORT="${NAME:-$OS_ID} ${ver}"; SERVICE_PATH="/etc/systemd/system/xray.service"
      elif [[ $id_like == *rhel* || $id_like == *fedora* || $id_like == *centos* ]]; then
        OS_TYPE="rhel"
        command -v dnf >/dev/null 2>&1 && PKG_MGR="dnf" || PKG_MGR="yum"
        OS_SHORT="${NAME:-$OS_ID} ${ver}"; SERVICE_PATH="/etc/systemd/system/xray.service"
      else
        c_danger "仅支持 Debian / Ubuntu / RHEL (systemd) 与 Alpine (OpenRC)。"
        exit 1
      fi
      ;;
  esac

  if [[ $OS_TYPE != alpine ]] && ! command -v systemctl >/dev/null 2>&1; then
    c_danger "未检测到 systemd，无法托管 Xray 服务。"
    exit 1
  fi
}

# ───────── [Sec 4] 依赖引导与 /usr/local/bin/xm 注册 ─────────
ensure_deps() {
  local pkgs=() c log="${RUN_TMP}/deps.log"
  for c in curl jq openssl unzip ss flock setcap; do
    command -v "$c" >/dev/null 2>&1 && continue
    case "$c" in
      ss)     [[ $PKG_MGR == dnf || $PKG_MGR == yum ]] && pkgs+=(iproute) || pkgs+=(iproute2) ;;
      flock)  [[ $PKG_MGR == apk ]] && pkgs+=(util-linux-misc) || pkgs+=(util-linux) ;;
      setcap) [[ $PKG_MGR == apt ]] && pkgs+=(libcap2-bin) || pkgs+=(libcap) ;;
      *)      pkgs+=("$c") ;;
    esac
  done
  [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/ssl/cert.pem || -s /etc/pki/tls/certs/ca-bundle.crt ]] || pkgs+=(ca-certificates)
  [[ ${#pkgs[@]} -eq 0 ]] && return 0

  c_info "正在安装必要运行依赖: ${pkgs[*]}…"
  case "$PKG_MGR" in
    apk) apk add --no-cache "${pkgs[@]}" >"$log" 2>&1 ;;
    apt)
      DEBIAN_FRONTEND=noninteractive apt-get update -qq >"$log" 2>&1 \
        && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${pkgs[@]}" >>"$log" 2>&1
      ;;
    dnf | yum) "$PKG_MGR" install -y -q "${pkgs[@]}" >"$log" 2>&1 ;;
  esac || {
    c_danger "依赖安装失败，请检查软件源或网络连接！"
    tail -n 12 "$log" 2>/dev/null >&2 || true
    return 1
  }
  acquire_lock
}

setup_shortcut() {
  local self=""
  self=$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]:-$0}")
  if [[ $self == /* && -f $self && ! $self =~ ^/(dev|proc)/ ]]; then
    if [[ $self == "$SCRIPT_LINK" ]]; then
      chmod 755 "$SCRIPT_LINK" 2>/dev/null || true
      return 0
    fi
    if [[ -e $SCRIPT_LINK || -L $SCRIPT_LINK ]] && ! grep -q "$PANEL_SIG" "$SCRIPT_LINK" 2>/dev/null; then
      c_warn "检测到 ${SCRIPT_LINK} 已存在且非本面板脚本。"
      confirm "是否替换为本面板快捷命令 xm？" || return 0
    fi
    if [[ -L $SCRIPT_LINK || ! -x $SCRIPT_LINK ]] || ! cmp -s "$self" "$SCRIPT_LINK" 2>/dev/null; then
      mkdir -p /usr/local/bin
      rm -f -- "$SCRIPT_LINK" 2>/dev/null || true
      install -m 755 "$self" "$SCRIPT_LINK" 2>/dev/null && c_tip "已注册快捷命令 ${SCRIPT_LINK}" || true
    fi
  elif [[ ! -x $SCRIPT_LINK && -n ${SCRIPT_URL:-} ]]; then
    echo
    if confirm_y "是否安装快捷命令 ${SCRIPT_LINK}？"; then
      local u dl_ok=0
      for u in "${GH_PROXY}${SCRIPT_URL}" "$SCRIPT_URL"; do
        [[ -n $u ]] || continue
        if curl -fsSL --connect-timeout 6 --max-time 20 "$u" -o "${RUN_TMP}/xm.sh" 2>/dev/null \
          && grep -q "$PANEL_SIG" "${RUN_TMP}/xm.sh"; then
          dl_ok=1
          break
        fi
      done
      if ((dl_ok)); then
        mkdir -p /usr/local/bin
        install -m 755 "${RUN_TMP}/xm.sh" "$SCRIPT_LINK" 2>/dev/null \
          && c_tip "已注册快捷命令 ${SCRIPT_LINK}，后续直接输入 xm 即可启动。" \
          || c_warn "写入 ${SCRIPT_LINK} 失败。"
      else
        c_warn "快捷命令下载失败，可稍后手动保存至 ${SCRIPT_LINK}。"
      fi
      sleep_frac 0.4
    fi
  fi
}

# ───────── [Sec 5] 跨 Init 服务抽象与最小权限初始化 ─────────
ensure_xray_user() {
  if ! getent group "$XRAY_GROUP" >/dev/null 2>&1; then
    [[ $OS_TYPE == alpine ]] && addgroup -S "$XRAY_GROUP" >/dev/null 2>&1 || groupadd -r "$XRAY_GROUP" >/dev/null 2>&1 || true
  fi
  if ! id "$XRAY_USER" >/dev/null 2>&1; then
    if [[ $OS_TYPE == alpine ]]; then
      adduser -S -D -H -s /sbin/nologin -G "$XRAY_GROUP" "$XRAY_USER" >/dev/null 2>&1 || true
    else
      local nologin="/usr/sbin/nologin"
      [[ -x $nologin ]] || nologin="/sbin/nologin"
      useradd -r -M -s "$nologin" -g "$XRAY_GROUP" "$XRAY_USER" >/dev/null 2>&1 || true
    fi
  fi
}

ensure_dirs() {
  ensure_xray_user
  mkdir -p "$XRAY_ETC" "$CERT_DIR" "$LOG_DIR"
  chmod 755 /usr/local /usr/local/etc /var/log 2>/dev/null || true
  chown root:"$XRAY_GROUP" "$XRAY_ETC" "$CERT_DIR" 2>/dev/null || true
  chmod 750 "$XRAY_ETC" "$CERT_DIR"
  chown -R "${XRAY_USER}:${XRAY_GROUP}" "$LOG_DIR" 2>/dev/null || true
  chmod 750 "$LOG_DIR"
  [[ -f $ERROR_LOG ]] && chmod 640 "$ERROR_LOG" 2>/dev/null || true
  command -v restorecon >/dev/null 2>&1 && restorecon -RF "$XRAY_ETC" "$LOG_DIR" 2>/dev/null || true
}

xray_proc_alive() {
  svc_ctl is-active || return 1
  ps -eo user,args 2>/dev/null | awk -v u="$XRAY_USER" -v b="$XRAY_BIN" '$1==u && $2==b{f=1} END{exit !f}'
}

openrc_supports_caps() {
  command -v supervise-daemon >/dev/null 2>&1 \
    && RC_SVCNAME=xray supervise-daemon xray --help 2>&1 | grep -q 'capabilities'
}

apply_xray_caps() {
  [[ -x $XRAY_BIN ]] || return 0
  if [[ $OS_TYPE == alpine ]] && ! openrc_supports_caps; then
    setcap cap_net_bind_service=+ep "$XRAY_BIN" 2>/dev/null || true
  fi
}

svc_ctl() {
  local action="$1"
  (
    exec 9>&- 2>/dev/null || true
    if [[ $OS_TYPE == alpine ]]; then
      case "$action" in
        is-active)  rc-service xray status >/dev/null 2>&1 ;;
        is-enabled) rc-update show default 2>/dev/null | awk '$1=="xray"{f=1} END{exit !f}' ;;
        enable)     rc-update add xray default >/dev/null 2>&1 ;;
        disable)    rc-update del xray default >/dev/null 2>&1 ;;
        stop)       rc-service xray stop >/dev/null 2>&1 || { rc-service xray status >/dev/null 2>&1; (($? == 3)); } ;;
        restart)
          rc-service xray stop >/dev/null 2>&1 || rc-service xray zap >/dev/null 2>&1 || true
          rc-service xray start >/dev/null 2>&1
          ;;
        *) rc-service xray "$action" >/dev/null 2>&1 ;;
      esac
    else
      case "$action" in
        is-active | is-enabled) systemctl "$action" --quiet xray 2>/dev/null ;;
        stop)
          systemctl is-active --quiet xray 2>/dev/null || exit 0
          systemctl stop xray >/dev/null 2>&1
          ;;
        restart)
          systemctl daemon-reload >/dev/null 2>&1 || true
          systemctl reset-failed xray >/dev/null 2>&1 || true
          systemctl restart xray >/dev/null 2>&1
          ;;
        *) systemctl "$action" xray >/dev/null 2>&1 ;;
      esac
    fi
  )
}

install_service_unit() {
  ensure_dirs
  apply_xray_caps
  if [[ $OS_TYPE == alpine ]]; then
    local cap_line=""
    openrc_supports_caps && cap_line='capabilities="^cap_net_bind_service"'
    cat <<INIT >"$SERVICE_PATH"
#!/sbin/openrc-run
name="Xray-core"
supervisor="supervise-daemon"
respawn_delay=3
command="${XRAY_BIN}"
command_args="run -config ${XRAY_CONFIG}"
command_user="${XRAY_USER}:${XRAY_GROUP}"
${cap_line}
output_log="${ERROR_LOG}"
error_log="${ERROR_LOG}"
rc_ulimit="-n 1048576"

depend() {
  need net
  after firewall
}

start_pre() {
  mkdir -p "${LOG_DIR}"
  chown "${XRAY_USER}:${XRAY_GROUP}" "${LOG_DIR}"
  chmod 750 "${LOG_DIR}"
  touch "${ERROR_LOG}"
  chown "${XRAY_USER}:${XRAY_GROUP}" "${ERROR_LOG}"
  chmod 640 "${ERROR_LOG}"
}
INIT
    chmod 755 "$SERVICE_PATH"
    svc_ctl enable || true
  else
    cat <<UNIT >"$SERVICE_PATH"
[Unit]
Description=Xray Service
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target
StartLimitIntervalSec=0

[Service]
User=${XRAY_USER}
Group=${XRAY_GROUP}
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=${XRAY_BIN} run -config ${XRAY_CONFIG}
Restart=on-failure
RestartSec=3
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT
    chmod 644 "$SERVICE_PATH"
    systemctl daemon-reload >/dev/null 2>&1 || true
    svc_ctl enable || true
  fi

  if [[ -d /etc/logrotate.d ]]; then
    cat <<LOGROTATE >/etc/logrotate.d/xray
${ERROR_LOG} {
    daily
    rotate 7
    size 20M
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    create 0640 ${XRAY_USER} ${XRAY_GROUP}
}
LOGROTATE
    chmod 644 /etc/logrotate.d/xray
  fi
}

fmt_status() {
  local v=""
  v=$(get_local_version)
  if xray_proc_alive; then
    printf '%s%s%s 运行中  %s' "$G" "$CH_ON" "$N" "$v"
  elif svc_ctl is-active; then
    printf '%s%s%s 异常重启中  %s' "$Y" "$CH_OFF" "$N" "$v"
  elif [[ -f $SERVICE_PATH && -x $XRAY_BIN ]]; then
    printf '%s%s%s 已停止  %s' "$R" "$CH_OFF" "$N" "$v"
  elif [[ -x $XRAY_BIN ]]; then
    printf '%s%s%s 未注册服务  %s' "$Y" "$CH_OFF" "$N" "$v"
  else
    printf '%s%s%s 未安装' "$R" "$CH_OFF" "$N"
  fi
}

# ───────── [Sec 6] Xray 内核管理 (无 geoip/geosite) ─────────
ver_ge() {
  awk -v a="${1#v}" -v b="${2#v}" 'BEGIN {
    na = split(a, pa, /[^0-9]+/); nb = split(b, pb, /[^0-9]+/)
    n = (na > nb ? na : nb)
    for (i = 1; i <= n; i++) {
      va = (i <= na && pa[i] != "" ? pa[i] + 0 : 0)
      vb = (i <= nb && pb[i] != "" ? pb[i] + 0 : 0)
      if (va > vb) exit 0; if (va < vb) exit 1
    }
    exit 0
  }'
}

get_local_version() {
  [[ -x $XRAY_BIN ]] || { LOCAL_VER=""; printf '未安装'; return 0; }
  local out="" v=""
  out=$("$XRAY_BIN" version 2>/dev/null | head -n 1 || true)
  [[ $out =~ Xray[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.]+)?) ]] && v="${BASH_REMATCH[1]}"
  if [[ -n $v ]]; then
    LOCAL_VER="$v"
    printf 'v%s' "$v"
  else
    LOCAL_VER=""
    printf '未知'
  fi
}

verify_xray_compat() {
  local bin="$1" magic="" out=""
  magic=$(LC_ALL=C head -c 4 "$bin" 2>/dev/null || true)
  [[ $magic == $'\x7fELF' ]] || { c_danger "下载的文件不是有效的 Linux ELF 可执行程序！"; return 1; }
  out=$("$bin" version 2>&1 || true)
  [[ $out == *"Xray"* ]] || { c_danger "Xray 二进制兼容性检查失败: ${out}"; return 1; }
}

fetch_xray_release() {
  LATEST_TAG=""; LATEST_VER=""; CANDIDATE_URLS=(); CANDIDATE_SHA=()
  local api_direct="https://api.github.com/repos/${OFFICIAL_REPO}/releases/latest" api_json="" eff_url=""
  api_json=$(curl -fsSL --connect-timeout 6 --max-time 10 "$api_direct" 2>/dev/null || true)
  [[ -z $api_json && -n $GH_PROXY ]] && api_json=$(curl -fsSL --connect-timeout 6 --max-time 10 "${GH_PROXY}${api_direct}" 2>/dev/null || true)

  if [[ -n $api_json ]] && jq -e '.tag_name' >/dev/null 2>&1 <<<"$api_json"; then
    LATEST_TAG=$(jq -r '.tag_name // empty' <<<"$api_json")
  else
    local rel_page="https://github.com/${OFFICIAL_REPO}/releases/latest" probe_u
    for probe_u in "${GH_PROXY}${rel_page}" "$rel_page"; do
      [[ -n $probe_u ]] || continue
      eff_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 8 --max-time 12 "$probe_u" 2>/dev/null || true)
      LATEST_TAG=$(printf '%s' "$eff_url" | awk -F'/tag/' '/\/tag\// {gsub(/[\r\n?[:space:]#].*/, "", $2); print $2; exit}')
      [[ -n $LATEST_TAG ]] && break
    done
  fi

  [[ -n $LATEST_TAG ]] || { c_danger "无法获取 Xray-core 最新版本信息，请检查网络。"; return 1; }
  LATEST_VER="${LATEST_TAG#v}"

  local raw_url="https://github.com/${OFFICIAL_REPO}/releases/download/${LATEST_TAG}/${ARCH_ZIP}"
  local dgst_url="${raw_url}.dgst" dl_url="$raw_url"
  [[ -n $GH_PROXY ]] && dl_url="${GH_PROXY}${raw_url}"
  CANDIDATE_URLS=("$dl_url")
  [[ -n $GH_PROXY ]] && CANDIDATE_URLS+=("$raw_url")

  local dgst_txt="" sha="" u
  for u in "${GH_PROXY}${dgst_url}" "$dgst_url"; do
    [[ -n $u ]] || continue
    dgst_txt=$(curl -fsSL --connect-timeout 6 --max-time 10 "$u" 2>/dev/null || true)
    [[ -n $dgst_txt ]] && break
  done
  if [[ -n $dgst_txt ]]; then
    sha=$(awk -F'=' '/^(SHA256|SHA2-256)=/{gsub(/[[:space:]]/, "", $2); print tolower($2); exit}' <<<"$dgst_txt")
    if [[ $sha =~ ^[0-9a-f]{64}$ ]]; then
      CANDIDATE_SHA["$dl_url"]="$sha"
      CANDIDATE_SHA["$raw_url"]="$sha"
    fi
  fi
}

_restore_xray_bin() {
  local bak="$1"
  install -m 755 -o root -g root "$bak" "$XRAY_BIN"
  command -v restorecon >/dev/null 2>&1 && restorecon -F "$XRAY_BIN" 2>/dev/null || true
  apply_xray_caps
}

deploy_or_upgrade_xray() {
  local is_upgrade=0
  [[ -x $XRAY_BIN ]] && is_upgrade=1
  header "$( ((is_upgrade)) && echo "升级内核" || echo "安装内核" )"

  local cur_v
  cur_v=$(get_local_version)
  c_info "正在查询最新版本 (${OFFICIAL_REPO})…"
  fetch_xray_release || { pause; return 1; }

  ui_kv "系统" "${OS_SHORT} (${ARCH_LABEL})"
  ui_kv "当前" "$cur_v"
  ui_kv "最新" "v${LATEST_VER}"
  echo

  if ((is_upgrade)) && [[ $LOCAL_VER == "$LATEST_VER" ]]; then
    c_tip "当前已是最新版本 v${LATEST_VER}。"
    confirm "是否仍要覆盖安装？" || return 2
  elif ((is_upgrade)); then
    confirm_y "确认升级至 v${LATEST_VER}？" || return 2
  else
    confirm_y "确认安装 Xray-core v${LATEST_VER}？" || return 2
  fi

  local dl_dir="${RUN_TMP}/xray_dl"
  rm -rf -- "$dl_dir" && mkdir -p "${dl_dir}/ext"
  local u dl_ok=0 expected_sha="" actual_sha=""
  c_info "正在下载 ${ARCH_ZIP}…"
  for u in "${CANDIDATE_URLS[@]}"; do
    rm -f -- "${dl_dir}/xray.zip"
    curl -fsSL --connect-timeout 10 --max-time 180 -o "${dl_dir}/xray.zip" "$u" 2>/dev/null || continue
    expected_sha="${CANDIDATE_SHA[$u]:-}"
    if [[ -n $expected_sha ]]; then
      actual_sha=$(sha256sum "${dl_dir}/xray.zip" 2>/dev/null | awk '{print tolower($1)}')
      if [[ $actual_sha != "$expected_sha" ]]; then
        c_warn "SHA256 校验未通过，尝试下一地址…"
        continue
      fi
      c_tip "SHA256 校验通过"
    else
      c_warn "未获取到上游 .dgst 摘要，无法校验 SHA256。"
      confirm "是否仍继续安装此包？" || continue
    fi
    if unzip -oq "${dl_dir}/xray.zip" xray -d "${dl_dir}/ext" 2>/dev/null && [[ -f ${dl_dir}/ext/xray ]]; then
      chmod 755 "${dl_dir}/ext/xray"
      if verify_xray_compat "${dl_dir}/ext/xray"; then
        dl_ok=1
        break
      fi
    fi
  done

  ((dl_ok == 1)) || { c_danger "下载、校验或二进制兼容性检查失败！"; pause; return 1; }
  ensure_base_files

  local bin_bak="${RUN_TMP}/xray.bak"
  ((is_upgrade)) && cp -f "$XRAY_BIN" "$bin_bak"

  install -m 755 -o root -g root "${dl_dir}/ext/xray" "${XRAY_BIN}.new" && mv -f "${XRAY_BIN}.new" "$XRAY_BIN"
  command -v restorecon >/dev/null 2>&1 && restorecon -F "$XRAY_BIN" 2>/dev/null || true
  apply_xray_caps

  local test_out=""
  if ! test_out=$("$XRAY_BIN" run -test -c "$XRAY_CONFIG" 2>&1); then
    c_danger "新版本对当前 config.json 校验失败，正在回滚："
    printf '  %s\n' "$test_out" | head -n 10 >&2
    if ((is_upgrade)) && [[ -f $bin_bak ]]; then
      _restore_xray_bin "$bin_bak"
      c_info "已回滚至旧版本内核 ${cur_v}"
    fi
    pause
    return 1
  fi

  install_service_unit
  if svc_ctl restart; then
    sleep_frac 0.8
    if xray_proc_alive; then
      c_tip "Xray-core v${LATEST_VER} 部署成功并已以 ${XRAY_USER} 运行。"
      LOCAL_VER="$LATEST_VER"
      pause
      return 0
    fi
  fi

  c_danger "内核启动未保持存活，请检查日志 (${ERROR_LOG})。"
  if ((is_upgrade)) && [[ -f $bin_bak ]]; then
    c_warn "正在自动回滚至旧版本内核 ${cur_v}…"
    _restore_xray_bin "$bin_bak"
    svc_ctl restart || true
  fi
  pause
  return 1
}

# ───────── [Sec 7] 单一 config.json + state.json 原子事务引擎 ─────────
ensure_base_files() {
  ensure_dirs
  if [[ ! -s $XRAY_CONFIG ]] || ! jq empty "$XRAY_CONFIG" >/dev/null 2>&1; then
    local tmp_c="${XRAY_ETC}/.config.init.$$.json"
    cat <<JSON >"$tmp_c"
{
  "log": {
    "loglevel": "warning",
    "error": "${ERROR_LOG}",
    "access": "none"
  },
  "inbounds": [],
  "outbounds": [
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block",  "protocol": "blackhole" }
  ]
}
JSON
    chown root:"$XRAY_GROUP" "$tmp_c" 2>/dev/null || true
    chmod 640 "$tmp_c"
    mv -f "$tmp_c" "$XRAY_CONFIG"
  else
    chown root:"$XRAY_GROUP" "$XRAY_CONFIG" 2>/dev/null || true
    chmod 640 "$XRAY_CONFIG"
  fi

  if [[ ! -s $XRAY_STATE ]] || ! jq empty "$XRAY_STATE" >/dev/null 2>&1; then
    local tmp_s="${XRAY_ETC}/.state.init.$$.json"
    cat <<'JSON' >"$tmp_s"
{
  "schema": 1,
  "disabled": [],
  "meta": {}
}
JSON
    chown root:root "$tmp_s" 2>/dev/null || true
    chmod 600 "$tmp_s"
    mv -f "$tmp_s" "$XRAY_STATE"
  fi
}

commit_state_only() {
  local new_state="$1"
  ensure_base_files
  local tmp_state="${XRAY_ETC}/.state.tmp.$$.json"
  if ! printf '%s\n' "$new_state" | jq '.' >"$tmp_state" 2>/dev/null; then
    rm -f -- "$tmp_state"
    c_danger "state.json 序列化失败，已中止提交。"
    return 1
  fi
  chown root:root "$tmp_state" 2>/dev/null || true
  chmod 600 "$tmp_state"
  mv -f "$tmp_state" "$XRAY_STATE"
  c_tip "状态已保存（未重启在线服务）。"
}

commit_tx() {
  local new_cfg="$1" new_state="${2:-}"
  ensure_base_files

  local tmp_cfg="${XRAY_ETC}/.config.tmp.$$.json"
  local tmp_state="${XRAY_ETC}/.state.tmp.$$.json"
  if ! printf '%s\n' "$new_cfg" | jq '.' >"$tmp_cfg" 2>/dev/null; then
    rm -f -- "$tmp_cfg"
    c_danger "config.json 序列化失败，已中止提交。"
    return 1
  fi

  if [[ -n $new_state ]]; then
    if ! printf '%s\n' "$new_state" | jq '.' >"$tmp_state" 2>/dev/null; then
      rm -f -- "$tmp_cfg" "$tmp_state"
      c_danger "state.json 序列化失败，已中止提交。"
      return 1
    fi
  fi

  if [[ -x $XRAY_BIN ]]; then
    local test_out=""
    if ! test_out=$("$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
      rm -f -- "$tmp_cfg" "$tmp_state"
      c_danger "Xray 配置校验 (xray run -test) 未通过，已保留原配置："
      printf '  %s\n' "$test_out" | head -n 12 >&2
      return 1
    fi
  else
    c_warn "尚未安装 Xray-core 主程序，仅执行 JSON 结构校验。"
  fi

  local prev_cfg="${RUN_TMP}/cfg.prev.json" prev_state="${RUN_TMP}/state.prev.json"
  cp -f "$XRAY_CONFIG" "$prev_cfg"
  cp -f "$XRAY_STATE" "$prev_state"

  chown root:"$XRAY_GROUP" "$tmp_cfg" 2>/dev/null || true
  chmod 640 "$tmp_cfg"
  mv -f "$tmp_cfg" "$XRAY_CONFIG"

  if [[ -n $new_state ]]; then
    chown root:root "$tmp_state" 2>/dev/null || true
    chmod 600 "$tmp_state"
    mv -f "$tmp_state" "$XRAY_STATE"
  fi

  if svc_ctl is-active; then
    if svc_ctl restart; then
      sleep_frac 0.8
      if xray_proc_alive; then
        c_tip "配置已校验生效并重启服务。"
        return 0
      fi
    fi
    c_danger "服务重启未保持运行，正在自动恢复先前配置…"
    install -m 640 -o root -g "$XRAY_GROUP" "$prev_cfg" "$XRAY_CONFIG"
    install -m 600 -o root -g root "$prev_state" "$XRAY_STATE"
    svc_ctl restart || true
    return 1
  fi

  c_info "配置校验通过并已保存（服务当前未运行）。"
}

active_inbound_count() {
  [[ -f $XRAY_CONFIG ]] && jq -r '(.inbounds // []) | length' "$XRAY_CONFIG" 2>/dev/null || echo 0
}

disabled_inbound_count() {
  [[ -f $XRAY_STATE ]] && jq -r '(.disabled // []) | length' "$XRAY_STATE" 2>/dev/null || echo 0
}

# ───────── [Sec 8] 三模式统一证书引擎 ─────────
set_cert_perms() {
  local dir="$1"
  [[ -d $dir ]] || return 1
  chown root:"$XRAY_GROUP" "$dir" 2>/dev/null || true
  chmod 750 "$dir"
  if [[ -f ${dir}/fullchain.pem ]]; then
    chown root:"$XRAY_GROUP" "${dir}/fullchain.pem" 2>/dev/null || true
    chmod 644 "${dir}/fullchain.pem"
  fi
  if [[ -f ${dir}/privkey.pem ]]; then
    chown root:"$XRAY_GROUP" "${dir}/privkey.pem" 2>/dev/null || true
    chmod 640 "${dir}/privkey.pem"
  fi
  return 0
}

is_self_signed_cert() {
  local cert="$1" subj="" iss=""
  [[ -r $cert ]] || return 1
  subj=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null || true)
  iss=$(openssl x509 -in "$cert" -noout -issuer 2>/dev/null || true)
  [[ -n ${subj#subject=} && ${subj#subject=} == "${iss#issuer=}" ]]
}

verify_cert_pair() {
  local cert="$1" key="$2"
  [[ -r $cert && -r $key ]] || { c_danger "证书或私钥不可读。"; return 1; }
  openssl x509 -in "$cert" -noout >/dev/null 2>&1 || { c_danger "无效的 X.509 PEM 证书: ${cert}"; return 1; }
  openssl pkey -in "$key" -noout >/dev/null 2>&1 || { c_danger "无效或带口令保护的私钥: ${key}"; return 1; }
  local pub_c pub_k
  pub_c=$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null | openssl sha256 2>/dev/null || true)
  pub_k=$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl sha256 2>/dev/null || true)
  [[ -n $pub_c && $pub_c == "$pub_k" ]] || { c_danger "证书公钥与私钥不匹配！"; return 1; }
  openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 || { c_danger "证书已过期！"; return 1; }
}

sanitize_domain() {
  local d="${1,,}"
  d="${d#http://}"; d="${d#https://}"; d="${d%%/*}"; d="${d%%:*}"
  [[ $d =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] || return 1
  printf '%s' "$d"
}

count_cert_refs() {
  jq -r --arg p "$1" --slurpfile st "$XRAY_STATE" '
    (
      [ .inbounds[]?.streamSettings.tlsSettings.certificates[]?.certificateFile | select(. == $p) ]
      + [ $st[0].disabled[]?.streamSettings.tlsSettings.certificates[]?.certificateFile | select(. == $p) ]
    ) | length
  ' "$XRAY_CONFIG" 2>/dev/null || echo 0
}

list_managed_certs() {
  ensure_dirs
  local d found=0
  for d in "${CERT_DIR}"/*; do
    [[ -d $d && -f ${d}/fullchain.pem && -f ${d}/privkey.pem ]] || continue
    found=1
    local name exp mode_tag="导入" refs=0
    name=$(basename "$d")
    exp=$(openssl x509 -in "${d}/fullchain.pem" -noout -enddate 2>/dev/null | sed 's/notAfter=//' || echo "未知")
    if is_self_signed_cert "${d}/fullchain.pem"; then
      mode_tag="自签"
    elif [[ -d "/root/.acme.sh/${name}_ecc" || -d "/root/.acme.sh/${name}" ]]; then
      mode_tag="ACME"
    fi
    refs=$(count_cert_refs "${d}/fullchain.pem")
    printf '  %-20s [%s · 引用:%s] 到期: %s\n' "$name" "$mode_tag" "$refs" "$exp"
  done
  ((found)) || c_info "暂无托管证书"
}

ensure_acme_sh() {
  [[ -x $ACME_BIN ]] && return 0
  c_info "正在安装 acme.sh 客户端…"
  local email="" log="${RUN_TMP}/acme_install.log"
  while true; do
    ask "输入 ACME 注册邮箱（可选，直接回车跳过；不可用 example.com）" "" || return 2
    email="$REPLY"
    [[ -z $email ]] && break
    if [[ $email =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] && [[ ! ${email,,} =~ @example\.(com|org|net)$ ]]; then
      break
    fi
    c_warn "邮箱格式无效或使用了保留域名，请重新输入（或直接回车跳过）。"
  done
  local -a sh_args=()
  [[ -n $email ]] && sh_args=(email="$email")
  if (exec 9>&- 2>/dev/null || true; curl -fsSL https://get.acme.sh | sh -s "${sh_args[@]}" >"$log" 2>&1) && [[ -x $ACME_BIN ]]; then
    (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --set-default-ca --server letsencrypt >/dev/null 2>&1) || true
    c_tip "acme.sh 安装完成"
    return 0
  fi
  c_danger "acme.sh 安装失败："
  tail -n 10 "$log" 2>/dev/null >&2 || true
  return 1
}

issue_acme_cert() {
  ensure_dirs
  local dom=""
  while true; do
    ask_c "输入已解析到本机的域名 (0 返回)" || return 2
    dom=$(sanitize_domain "$REPLY") && break
    c_warn "域名格式无效（HTTP-01 不可使用纯 IP 或通配符）。"
  done

  c_important "HTTP-01 模式需公网 80/tcp 直达本机且未被占用。"
  if port_in_use_tcp 80; then
    c_warn "本机 80/tcp 已被占用，请先停止占用服务后重试。"
    return 1
  fi

  if ! command -v socat >/dev/null 2>&1; then
    c_info "正在安装 socat…"
    case "$PKG_MGR" in
      apk) apk add --no-cache socat >/dev/null 2>&1 || true ;;
      apt) DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat >/dev/null 2>&1 || true ;;
      dnf | yum) "$PKG_MGR" install -y -q socat >/dev/null 2>&1 || true ;;
    esac
    command -v socat >/dev/null 2>&1 || { c_danger "socat 安装失败。"; return 1; }
  fi

  ensure_acme_sh || return $?

  c_info "正在申请 ${dom} 证书…"
  local rc=0
  (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --issue -d "$dom" --standalone --keylength ec-256) || rc=$?
  if ((rc == 2)); then
    c_info "${dom} 证书已存在且有效，同步安装。"
  elif ((rc != 0)); then
    c_danger "ACME HTTP-01 申请失败，请检查域名解析与 80/tcp 连通性。"
    return 1
  fi

  local out_dir="${CERT_DIR}/${dom}"
  mkdir -p "$out_dir"
  local reload_cmd="chown root:${XRAY_GROUP} '${out_dir}/privkey.pem' '${out_dir}/fullchain.pem' && chmod 640 '${out_dir}/privkey.pem' && chmod 644 '${out_dir}/fullchain.pem' && (systemctl restart xray >/dev/null 2>&1 || rc-service xray restart >/dev/null 2>&1 || true)"
  (
    exec 9>&- 2>/dev/null || true
    "$ACME_BIN" --install-cert -d "$dom" --ecc \
      --fullchain-file "${out_dir}/fullchain.pem" \
      --key-file "${out_dir}/privkey.pem" \
      --reloadcmd "$reload_cmd"
  ) || { c_danger "安装证书至 ${out_dir} 失败！"; return 1; }
  set_cert_perms "$out_dir"

  SELECTED_CERT="${out_dir}/fullchain.pem"; SELECTED_KEY="${out_dir}/privkey.pem"
  SELECTED_SNI="$dom"; SELECTED_CERT_MODE="acme"
  c_tip "ACME 证书签发并配置自动续签完成。"
}

import_manual_cert() {
  ensure_dirs
  local c_path="" k_path="" sni_raw="" sni_slug=""
  ask_c "输入证书路径 (fullchain.pem，0 返回)" || return 2
  c_path="$REPLY"
  ask_c "输入私钥路径 (privkey.pem，0 返回)" || return 2
  k_path="$REPLY"
  verify_cert_pair "$c_path" "$k_path" || return 1

  local def_cn=""
  def_cn=$(openssl x509 -in "$c_path" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' | head -n 1 || true)
  [[ $def_cn == *'*'* ]] && def_cn=""
  while true; do
    ask_c "输入具体连接域名 / SNI（不可含 *，0 返回）" "$def_cn" || return 2
    sni_raw="${REPLY//[[:space:]]/}"
    [[ $sni_raw == *'*'* ]] && { c_warn "通配符证书请填写具体子域名。"; continue; }
    if sanitize_domain "$sni_raw" >/dev/null 2>&1 || is_ipv4 "$sni_raw" || is_ipv6 "$sni_raw"; then
      break
    fi
    c_warn "域名或 IP 格式无效。"
  done

  sni_slug="${sni_raw//[^A-Za-z0-9._-]/_}"
  [[ -n $sni_slug ]] || sni_slug="imported.local"
  local out_dir="${CERT_DIR}/${sni_slug}"
  mkdir -p "$out_dir"
  install -m 644 -o root -g "$XRAY_GROUP" "$c_path" "${out_dir}/fullchain.pem"
  install -m 640 -o root -g "$XRAY_GROUP" "$k_path" "${out_dir}/privkey.pem"
  set_cert_perms "$out_dir"

  SELECTED_CERT="${out_dir}/fullchain.pem"; SELECTED_KEY="${out_dir}/privkey.pem"
  SELECTED_SNI="$sni_raw"; SELECTED_CERT_MODE="import"
  c_tip "外部证书校验通过并已托管至 ${out_dir}。"
}

issue_self_signed_cert() {
  ensure_dirs
  local def_ip=""
  def_ip=$(detect_public_ip 4 || true)
  ask_c "输入自签证书域名或服务器 IP (0 返回)" "${def_ip:-example.com}" || return 2
  local cn="${REPLY//[[:space:]]/}"
  [[ -n $cn ]] || return 1

  local out_dir="${CERT_DIR}/self-${cn//[^A-Za-z0-9._-]/_}"
  mkdir -p "$out_dir"
  local san="DNS:${cn}"
  if is_ipv4 "$cn" || is_ipv6 "$cn"; then san="IP:${cn}"; fi

  local ext_cfg="${RUN_TMP}/selfsign.cnf"
  cat <<CNF >"$ext_cfg"
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no
[req_distinguished_name]
CN = ${cn}
[v3_req]
subjectAltName = ${san}
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
CNF

  c_info "正在生成 ECC P-256 自签证书 (SAN: ${san})…"
  if openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 -keyout "${out_dir}/privkey.pem" -out "${out_dir}/fullchain.pem" \
    -config "$ext_cfg" >/dev/null 2>&1; then
    set_cert_perms "$out_dir"
    SELECTED_CERT="${out_dir}/fullchain.pem"; SELECTED_KEY="${out_dir}/privkey.pem"
    SELECTED_SNI="$cn"; SELECTED_CERT_MODE="self"
    c_tip "自签证书生成完成。"
    c_warn "自签证书无公共 CA 信任链，交付链接将自动附带 insecure 标记。"
    return 0
  fi
  c_danger "OpenSSL 自签证书生成失败！"
  return 1
}

pick_or_create_cert() {
  SELECTED_CERT=""; SELECTED_KEY=""; SELECTED_SNI=""; SELECTED_CERT_MODE=""
  ensure_dirs
  local certs=() d
  for d in "${CERT_DIR}"/*; do
    [[ -d $d && -f ${d}/fullchain.pem && -f ${d}/privkey.pem ]] && certs+=("$d")
  done

  while true; do
    echo
    c_important "TLS / Hysteria2 需绑定证书与私钥。"
    local i n_reuse=${#certs[@]}
    for ((i = 0; i < n_reuse; i++)); do
      local bn tag_s="导入"
      bn=$(basename "${certs[$i]}")
      is_self_signed_cert "${certs[$i]}/fullchain.pem" && tag_s="自签"
      printf '  [%d] 复用证书: %s [%s]\n' $((i + 1)) "$bn" "$tag_s"
    done
    local opt_acme=$((n_reuse + 1)) opt_imp=$((n_reuse + 2)) opt_self=$((n_reuse + 3))
    printf '  [%d] ACME HTTP-01 自动申请\n' "$opt_acme"
    printf '  [%d] 导入已有证书\n' "$opt_imp"
    printf '  [%d] 一键生成自签名证书\n' "$opt_self"
    printf '  [0] 返回\n'
    ask_c "请选择 [0-${opt_self}]" || return 2

    if [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= n_reuse)); then
      d="${certs[$((REPLY - 1))]}"
      SELECTED_CERT="${d}/fullchain.pem"; SELECTED_KEY="${d}/privkey.pem"
      verify_cert_pair "$SELECTED_CERT" "$SELECTED_KEY" || return 1
      local bname
      bname=$(basename "$d")
      if is_self_signed_cert "$SELECTED_CERT"; then
        SELECTED_CERT_MODE="self"; SELECTED_SNI="${bname#self-}"
      elif [[ -d "/root/.acme.sh/${bname}_ecc" || -d "/root/.acme.sh/${bname}" ]]; then
        SELECTED_CERT_MODE="acme"; SELECTED_SNI="$bname"
      else
        SELECTED_CERT_MODE="import"; SELECTED_SNI="$bname"
      fi
      set_cert_perms "$d"
      return 0
    elif [[ $REPLY == "$opt_acme" || $REPLY == "$opt_imp" || $REPLY == "$opt_self" ]]; then
      local rc=0
      case "$REPLY" in
        "$opt_acme") issue_acme_cert || rc=$? ;;
        "$opt_imp")  import_manual_cert || rc=$? ;;
        "$opt_self") issue_self_signed_cert || rc=$? ;;
      esac
      ((rc == 0)) && return 0
      ((rc == 2)) && continue
      return 1
    else
      c_warn "无效选项，请输入 0-${opt_self}。"
    fi
  done
}

# ───────── [Sec 9] 网络探测、L4 共存检测、协议构造与纯文本交付 ─────────
CACHED_IP4=""
CACHED_IP6=""

validate_port() {
  [[ ${1:-} =~ ^[0-9]+$ ]] && ((1 <= 10#$1 && 10#$1 <= 65535))
}

is_ipv4() {
  local ip="$1" IFS='.'
  local -a o=()
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  read -r -a o <<<"$ip"
  ((${#o[@]} == 4)) || return 1
  local seg
  for seg in "${o[@]}"; do
    ((10#$seg >= 0 && 10#$seg <= 255)) || return 1
  done
}

is_ipv6() {
  local ip="${1:-}"
  [[ $ip == *:* && $ip != *:::* ]] || return 1
  awk -v s="$ip" 'BEGIN {
    if (s ~ /[^0-9A-Fa-f:.]/) exit 1
    n_cc = gsub(/::/, "::", s)
    if (n_cc > 1 || s ~ /^:[^:]/ || s ~ /[^:]:$/) exit 1
    n = split(s, p, ":")
    has_v4 = (p[n] ~ /\./)
    if (has_v4) {
      if (split(p[n], v4, ".") != 4) exit 1
      for (i = 1; i <= 4; i++) if (v4[i] !~ /^[0-9]{1,3}$/ || v4[i] + 0 > 255) exit 1
      max_hex = n - 1; max_segs = 7
    } else {
      max_hex = n; max_segs = 8
    }
    if (n_cc == 0 && n != max_segs) exit 1
    if (n_cc == 1 && n > max_segs) exit 1
    for (i = 1; i <= max_hex; i++) if (p[i] != "" && p[i] !~ /^[0-9A-Fa-f]{1,4}$/) exit 1
    exit 0
  }'
}

port_in_use_tcp() { ss -ltnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${1}$"; }
port_in_use_udp() { ss -lunH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${1}$"; }
url_encode()      { jq -rn --arg v "${1:-}" '$v | @uri'; }

format_host_port() {
  if is_ipv6 "$1"; then printf '[%s]:%s' "$1" "$2"; else printf '%s:%s' "$1" "$2"; fi
}

detect_public_ip() {
  local ver="${1:-4}" u="" ip=""
  if [[ $ver == 4 && -n $CACHED_IP4 ]]; then printf '%s' "$CACHED_IP4"; return 0; fi
  if [[ $ver == 6 && -n $CACHED_IP6 ]]; then printf '%s' "$CACHED_IP6"; return 0; fi
  local urls=("https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com")
  [[ $ver == 6 ]] && urls=("https://api64.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com")

  for u in "${urls[@]}"; do
    ip=$(curl "-${ver}fsSL" --connect-timeout 3 --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ $ver == 4 ]] && is_ipv4 "$ip"; then
      CACHED_IP4="$ip"; printf '%s' "$ip"; return 0
    elif [[ $ver == 6 ]] && is_ipv6 "$ip"; then
      CACHED_IP6="$ip"; printf '%s' "$ip"; return 0
    fi
  done
  return 1
}

gen_hex()  { LC_ALL=C tr -dc '0-9a-f' </dev/urandom 2>/dev/null | head -c $((${1:-8} * 2)) || true; }
gen_pass() { LC_ALL=C tr -dc 'A-Za-z0-9_-' </dev/urandom 2>/dev/null | head -c "${1:-20}" || true; }

gen_uuid() {
  local u=""
  [[ -x $XRAY_BIN ]] && u=$("$XRAY_BIN" uuid 2>/dev/null | tr -d '[:space:]' || true)
  [[ -n $u ]] || u=$(cat /proc/sys/kernel/random/uuid 2>/dev/null | tr -d '[:space:]' || true)
  if [[ -z $u ]]; then
    local h; h=$(gen_hex 16)
    u="${h:0:8}-${h:8:4}-4${h:13:3}-8${h:17:3}-${h:20:12}"
  fi
  printf '%s' "$u"
}

gen_reality_keypair() {
  [[ -x $XRAY_BIN ]] || { c_danger "请先安装 Xray-core 内核再生成 REALITY 密钥对。"; return 1; }
  local out priv pub
  out=$("$XRAY_BIN" x25519 2>/dev/null || true)
  priv=$(awk -F':' '/Private[[:space:]]*[Kk]ey/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' <<<"$out")
  pub=$(awk -F':' '/(Password|Public[[:space:]]*[Kk]ey)/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' <<<"$out")
  [[ -n $priv && -n $pub ]] || { c_danger "解析 xray x25519 输出失败: ${out}"; return 1; }
  printf '%s\t%s' "$priv" "$pub"
}

gen_vlessenc_xorpub_pair() {
  [[ -x $XRAY_BIN ]] || { c_danger "请先安装 Xray-core 内核再生成 VLESS Encryption 密钥对。"; return 1; }
  local cur_v=""
  get_local_version >/dev/null
  cur_v="$LOCAL_VER"
  if [[ $cur_v =~ ^[0-9] ]] && ! ver_ge "$cur_v" "25.9.5"; then
    c_danger "当前 Xray-core v${cur_v} 不支持 xray vlessenc（需 >= v25.9.5）。"
    return 1
  fi

  local out="" dec="" enc=""
  if command -v timeout >/dev/null 2>&1; then
    out=$(timeout 4 "$XRAY_BIN" vlessenc </dev/null 2>/dev/null || true)
  else
    out=$("$XRAY_BIN" vlessenc </dev/null 2>/dev/null || true)
  fi

  dec=$(awk '/ML-KEM-768/{f=1} f && /"decryption"/{print; exit}' <<<"$out" | sed -E 's/.*"decryption"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')
  enc=$(awk '/ML-KEM-768/{f=1} f && /"encryption"/{print; exit}' <<<"$out" | sed -E 's/.*"encryption"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')
  [[ -n $dec && -n $enc ]] || { c_danger "无法解析 xray vlessenc 输出（需 >= v25.9.5）。"; return 1; }

  local IFS='.'
  local -a dp=() ep=()
  read -r -a dp <<<"$dec"
  read -r -a ep <<<"$enc"
  ((${#dp[@]} >= 4 && ${#ep[@]} >= 4)) || { c_danger "vlessenc 密钥串格式异常。"; return 1; }
  dp[1]="xorpub"; dp[2]="600s"
  ep[1]="xorpub"; ep[2]="0rtt"
  printf '%s\t%s' "$(IFS='.'; printf '%s' "${dp[*]}")" "$(IFS='.'; printf '%s' "${ep[*]}")"
}

readonly JQ_L4_DEF='
  def l4:
    if .protocol == "hysteria" then "udp"
    elif .protocol == "socks" then "tcp"
    elif (.streamSettings.network // "raw") == "xhttp" and (.streamSettings.security // "none") == "tls" then
      ((.streamSettings.tlsSettings.alpn // []) | map(tostring)) as $a
      | if ($a | length) == 1 and $a[0] == "h3" then "udp" else "tcp" end
    else "tcp" end;
'

get_inbound_l4_needs() {
  jq -r "${JQ_L4_DEF} l4" <<<"$1" 2>/dev/null || echo "tcp"
}

check_port_conflict() {
  local port="$1" need_l4="$2" ignore_tag="${3:-}" conflict_msg=""
  [[ $need_l4 == "tcp" ]] && port_in_use_tcp "$port" && conflict_msg="本机已有进程监听 ${port}/tcp"
  [[ $need_l4 == "udp" ]] && port_in_use_udp "$port" && conflict_msg="${conflict_msg:+${conflict_msg}；}本机已有进程监听 ${port}/udp"

  local tag inb_l4 state_tag
  while IFS=$'\x1f' read -r tag inb_l4 state_tag; do
    [[ -n $tag && $tag != "$ignore_tag" && $inb_l4 == "$need_l4" ]] || continue
    conflict_msg="${conflict_msg:+${conflict_msg}；}与节点 [${tag}(${state_tag}/${inb_l4})] 冲突"
  done < <(
    jq -r --argjson p "$port" --slurpfile st "$XRAY_STATE" "${JQ_L4_DEF}"'
      ((.inbounds // [])[] | select(.port == $p) | "\(.tag)\u001f\(l4)\u001f启用"),
      (($st[0].disabled // [])[] | select(.port == $p) | "\(.tag)\u001f\(l4)\u001f停用")
    ' "$XRAY_CONFIG" 2>/dev/null || true
  )

  if [[ -n $conflict_msg ]]; then
    c_warn "端口冲突: ${conflict_msg}"
    return 1
  fi
}

alloc_unique_tag() {
  local base="$1" port="$2" candidate="${1}-${2}" n=2
  while jq -e --arg t "$candidate" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" >/dev/null 2>&1 \
    || jq -e --arg t "$candidate" '.disabled[]? | select(.tag == $t)' "$XRAY_STATE" >/dev/null 2>&1; do
    candidate="${base}-${port}-${n}"
    ((n++))
  done
  printf '%s' "$candidate"
}

choose_port() {
  local def_port="$1" need_l4="$2"
  while true; do
    ask_c "监听端口 (1-65535，0 返回)" "$def_port" || return 2
    validate_port "$REPLY" || { c_warn "端口无效，请输入 1-65535 整数。"; continue; }
    WIZ_PORT="$REPLY"
    if ! check_port_conflict "$WIZ_PORT" "$need_l4"; then
      confirm "仍使用端口 ${WIZ_PORT}？" || continue
    fi
    return 0
  done
}

build_vless_inbound() {
  local tag="$1" port="$2" uuid="$3" flow="$4" dec="$5" net="$6" sec="$7" \
        x_path="$8" x_alpn="$9" r_target="${10}" r_sni="${11}" r_priv="${12}" r_sid="${13}" \
        cert="${14}" key="${15}" t_sni="${16}"
  jq -n \
    --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" --arg flow "$flow" \
    --arg dec "$dec" --arg net "$net" --arg sec "$sec" \
    --arg x_path "$x_path" --arg x_alpn "$x_alpn" \
    --arg r_target "$r_target" --arg r_sni "$r_sni" --arg r_priv "$r_priv" --arg r_sid "$r_sid" \
    --arg cert "$cert" --arg key "$key" --arg t_sni "$t_sni" \
    '{
      tag: $tag,
      listen: "0.0.0.0",
      port: $port,
      protocol: "vless",
      settings: {
        clients: [({id: $uuid} + (if $flow != "" then {flow: $flow} else {} end))],
        decryption: $dec
      },
      streamSettings: (
        {network: $net, security: $sec}
        + (if $net == "xhttp" then {xhttpSettings: {path: $x_path, mode: "auto"}} else {} end)
        + (if $sec == "reality" then {
            realitySettings: {
              show: false,
              target: $r_target,
              serverNames: [$r_sni],
              privateKey: $r_priv,
              shortIds: [$r_sid]
            }
          } elif $sec == "tls" then {
            tlsSettings: (
              {certificates: [{certificateFile: $cert, keyFile: $key}]}
              + (if $x_alpn != "" then {alpn: [$x_alpn]} else {} end)
              + (if $t_sni != "" then {serverName: $t_sni} else {} end)
            )
          } else {} end)
      )
    }'
}

build_hysteria_inbound() {
  local tag="$1" port="$2" auth="$3" cert="$4" key="$5" sni="$6"
  jq -n \
    --arg tag "$tag" --argjson port "$port" --arg auth "$auth" \
    --arg cert "$cert" --arg key "$key" --arg sni "$sni" \
    '{
      tag: $tag,
      listen: "0.0.0.0",
      port: $port,
      protocol: "hysteria",
      settings: {version: 2, users: [{auth: $auth}]},
      streamSettings: {
        network: "hysteria",
        security: "tls",
        tlsSettings: (
          {certificates: [{certificateFile: $cert, keyFile: $key}], alpn: ["h3"]}
          + (if $sni != "" then {serverName: $sni} else {} end)
        ),
        hysteriaSettings: {version: 2}
      }
    }'
}

build_socks_inbound() {
  local tag="$1" listen="$2" port="$3" auth="$4" user="$5" pass="$6"
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg auth "$auth" --arg user "$user" --arg pass "$pass" \
    '{
      tag: $tag,
      listen: $listen,
      port: $port,
      protocol: "socks",
      settings: (
        {auth: $auth, udp: true}
        + (if $auth == "password" then {accounts: [{user: $user, pass: $pass}]} else {} end)
      )
    }'
}

commit_new_inbound() {
  local inb_json="$1" client_enc="$2" reality_pbk="$3" cert_mode="$4"
  local tag new_cfg new_state
  tag=$(jq -r '.tag' <<<"$inb_json")
  new_cfg=$(jq --argjson inb "$inb_json" '.inbounds = ((.inbounds // []) + [$inb])' "$XRAY_CONFIG")
  new_state=$(jq \
    --arg t "$tag" --arg ce "$client_enc" --arg pbk "$reality_pbk" --arg cm "$cert_mode" \
    '.meta[$t] = {client_enc: $ce, reality_pbk: $pbk, cert_mode: $cm}' "$XRAY_STATE")
  commit_tx "$new_cfg" "$new_state"
}

find_inbound_record() {
  local tag="$1" inb=""
  inb=$(jq -c --arg t "$tag" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" 2>/dev/null || true)
  [[ -n $inb ]] && { printf 'active\x1f%s' "$inb"; return 0; }
  inb=$(jq -c --arg t "$tag" '.disabled[]? | select(.tag == $t)' "$XRAY_STATE" 2>/dev/null || true)
  [[ -n $inb ]] && { printf 'disabled\x1f%s' "$inb"; return 0; }
  return 1
}

format_share_link_for_host() {
  local inb="$1" meta="$2" host="$3"
  local proto port tag hp
  proto=$(jq -r '.protocol' <<<"$inb")
  port=$(jq -r '.port' <<<"$inb")
  tag=$(jq -r '.tag' <<<"$inb")
  hp=$(format_host_port "$host" "$port")

  case "$proto" in
    vless)
      local net sec dec c_enc q="" uuid flow
      net=$(jq -r '.streamSettings.network // "raw"' <<<"$inb")
      sec=$(jq -r '.streamSettings.security // "none"' <<<"$inb")
      dec=$(jq -r '.settings.decryption // "none"' <<<"$inb")
      c_enc="none"
      if [[ $dec != "none" ]]; then
        c_enc=$(jq -r '.client_enc // ""' <<<"$meta")
        [[ -n $c_enc ]] || c_enc="MISSING_CLIENT_ENC"
      fi
      q="encryption=$(url_encode "$c_enc")&security=$(url_encode "$sec")&type=$(url_encode "$net")"

      if [[ $sec == "reality" ]]; then
        local r_sni r_sid r_pbk
        r_sni=$(jq -r '.streamSettings.realitySettings.serverNames[0] // ""' <<<"$inb")
        r_sid=$(jq -r '.streamSettings.realitySettings.shortIds[0] // ""' <<<"$inb")
        r_pbk=$(jq -r '.reality_pbk // ""' <<<"$meta")
        q+="&sni=$(url_encode "$r_sni")&fp=chrome&pbk=$(url_encode "$r_pbk")&sid=$(url_encode "$r_sid")"
      elif [[ $sec == "tls" ]]; then
        local t_sni t_alpn cert_path c_mode
        t_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
        t_alpn=$(jq -r '(.streamSettings.tlsSettings.alpn // []) | join(",")' <<<"$inb")
        cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")
        c_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
        [[ -n $t_sni ]] && q+="&sni=$(url_encode "$t_sni")"
        [[ -n $t_alpn ]] && q+="&alpn=$(url_encode "$t_alpn")"
        if [[ $c_mode == "self" ]] || is_self_signed_cert "$cert_path"; then
          q+="&allowInsecure=1"
        fi
      fi

      if [[ $net == "xhttp" ]]; then
        local x_mode x_path
        x_mode=$(jq -r '.streamSettings.xhttpSettings.mode // "auto"' <<<"$inb")
        x_path=$(jq -r '.streamSettings.xhttpSettings.path // "/"' <<<"$inb")
        q+="&mode=$(url_encode "$x_mode")&path=$(url_encode "$x_path")"
      fi

      uuid=$(jq -r '.settings.clients[0].id // ""' <<<"$inb")
      flow=$(jq -r '.settings.clients[0].flow // ""' <<<"$inb")
      [[ -n $flow ]] && q+="&flow=$(url_encode "$flow")"
      printf 'vless://%s@%s?%s#%s' "$uuid" "$hp" "$q" "$(url_encode "$tag")"
      ;;
    hysteria)
      local auth h_sni cert_path c_mode insec=""
      auth=$(jq -r '.settings.users[0].auth // ""' <<<"$inb")
      h_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
      cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")
      c_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
      if [[ $c_mode == "self" ]] || is_self_signed_cert "$cert_path"; then insec="&insecure=1"; fi
      local link="hy2://$(url_encode "$auth")@${hp}?alpn=h3"
      [[ -n $h_sni ]] && link+="&sni=$(url_encode "$h_sni")"
      printf '%s%s#%s' "$link" "$insec" "$(url_encode "$tag")"
      ;;
    socks)
      local auth_m u p b64
      auth_m=$(jq -r '.settings.auth // "noauth"' <<<"$inb")
      if [[ $auth_m == "noauth" ]]; then
        printf 'socks://%s#%s' "$hp" "$(url_encode "$tag")"
      else
        u=$(jq -r '.settings.accounts[0].user // ""' <<<"$inb")
        p=$(jq -r '.settings.accounts[0].pass // ""' <<<"$inb")
        b64=$(printf '%s:%s' "$u" "$p" | base64 | tr -d '\n')
        printf 'socks://%s@%s#%s' "$b64" "$hp" "$(url_encode "$tag")"
      fi
      ;;
  esac
}

print_inbound_delivery() {
  local tag="$1" rec="" state_flag="" inb="" meta=""
  rec=$(find_inbound_record "$tag") || { c_warn "未找到节点: ${tag}"; return 1; }
  state_flag="${rec%%$'\x1f'*}"
  inb="${rec#*$'\x1f'}"
  meta=$(jq -c --arg t "$tag" '.meta[$t] // {}' "$XRAY_STATE" 2>/dev/null || echo "{}")

  local proto port listen net sec l4_need cert_mode cert_path dec
  proto=$(jq -r '.protocol' <<<"$inb")
  port=$(jq -r '.port' <<<"$inb")
  listen=$(jq -r '.listen // "0.0.0.0"' <<<"$inb")
  net=$(jq -r '.streamSettings.network // "raw"' <<<"$inb")
  sec=$(jq -r '.streamSettings.security // "none"' <<<"$inb")
  dec=$(jq -r '.settings.decryption // "none"' <<<"$inb")
  l4_need=$(get_inbound_l4_needs "$inb")
  cert_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
  cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")

  local stack_desc="${proto^^}"
  if [[ $proto == "vless" ]]; then
    stack_desc="VLESS/${net^^}/${sec^^}"
    [[ $dec != "none" ]] && stack_desc="VLESS/RAW/ENC"
  elif [[ $proto == "hysteria" ]]; then
    stack_desc="Hysteria 2"
  fi

  header "节点详情 · ${tag}"
  printf '  %s · %s · %s/%s\n\n' "$stack_desc" "$([[ $state_flag == active ]] && echo "已启用" || echo "已停用")" "$port" "$l4_need"

  [[ $dec != "none" ]] && c_info "VLESS Encryption 长参数已执行 URL 编码。"
  if [[ $cert_mode == "self" ]] || { [[ -n $cert_path ]] && is_self_signed_cert "$cert_path"; }; then
    c_warn "自签证书已自动附带 insecure 标记。"
  fi
  [[ $listen != "127.0.0.1" ]] && c_tip "请放行端口: ${port}/${l4_need}"

  local -a hosts=()
  if [[ $listen == "127.0.0.1" ]]; then
    hosts=("127.0.0.1")
  else
    local t_sni=""
    [[ $sec == "tls" ]] && t_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
    if [[ -n $t_sni && $cert_mode != "self" ]]; then
      hosts=("$t_sni")
    else
      local ip4 ip6
      ip4=$(detect_public_ip 4 || true)
      ip6=$(detect_public_ip 6 || true)
      [[ -n $ip4 ]] && hosts+=("$ip4")
      [[ -n $ip6 ]] && hosts+=("$ip6")
      [[ ${#hosts[@]} -eq 0 ]] && hosts+=("<SERVER_IP>")
    fi
  fi

  echo
  local h tag_ip
  for h in "${hosts[@]}"; do
    tag_ip="连接"
    is_ipv4 "$h" && tag_ip="IPv4"
    is_ipv6 "$h" && tag_ip="IPv6"
    printf '  %s: %s\n' "$tag_ip" "$(format_share_link_for_host "$inb" "$meta" "$h")"
  done
  echo
}

# ───────── [Sec 10] 极简 4 入口交互菜单 ─────────
_wiz_pick_cert() {
  local rc=0
  pick_or_create_cert || rc=$?
  ((rc == 0)) && return 0
  ((rc == 2)) && return 2
  pause
  return 1
}

wizard_add_node() {
  [[ -x $XRAY_BIN ]] || {
    c_warn "尚未安装 Xray-core 内核，请先在 [4] 系统运维 安装内核。"
    pause
    return 0
  }
  ensure_base_files

  local preset=""
  while true; do
    header "新建节点"
    printf '  [1] VLESS + RAW + REALITY\n'
    printf '  [2] VLESS + RAW + VLESS-ENC\n'
    printf '  [3] VLESS + XHTTP + TLS (H2 / H3)\n'
    printf '  [4] Hysteria 2\n'
    printf '  [5] Socks5\n'
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-5]" || return 0
    preset="$REPLY"
    case "$preset" in
      0) return 0 ;;
      1 | 2 | 3 | 4 | 5) break ;;
      *) c_warn "无效选项，请输入 0-5。"; sleep_frac 0.3 ;;
    esac
  done

  local inb_json="" tag="" uuid="" pair="" dec="none" c_enc="" r_pbk="" c_mode=""
  case "$preset" in
    1) # VLESS + RAW + REALITY + Vision
      choose_port 443 tcp || return 0
      ask_c "伪装目标站 (target，默认自动补 :443，0 返回)" "www.apple.com:443" || return 0
      local r_target="$REPLY"
      [[ $r_target == *:* ]] || r_target="${r_target}:443"
      ask_c "SNI 域名 (0 返回)" "${r_target%%:*}" || return 0
      local r_sni="$REPLY"
      pair=$(gen_reality_keypair) || { pause; return 1; }
      r_pbk="${pair#*$'\t'}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "xtls-rprx-vision" "none" \
        "raw" "reality" "" "" "$r_target" "$r_sni" "${pair%%$'\t'*}" "$(gen_hex 4)" "" "" "")
      ;;
    2) # VLESS + RAW + ENC + Vision
      choose_port 8443 tcp || return 0
      pair=$(gen_vlessenc_xorpub_pair) || { pause; return 1; }
      dec="${pair%%$'\t'*}"
      c_enc="${pair#*$'\t'}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "xtls-rprx-vision" "$dec" \
        "raw" "none" "" "" "" "" "" "" "" "" "")
      ;;
    3) # VLESS + XHTTP + TLS (H2 TCP / H3 UDP)
      local alpn="" l4_need=""
      while true; do
        echo
        printf '  [1] HTTP/2 (TCP, 兼容 CDN)\n'
        printf '  [2] HTTP/3 (UDP/QUIC 直连)\n'
        printf '  [0] 返回\n'
        prompt_key "选择传输模式 [0-2]" || return 0
        case "$REPLY" in
          0) return 0 ;;
          1) alpn="h2"; l4_need="tcp"; break ;;
          2) alpn="h3"; l4_need="udp"; break ;;
          *) c_warn "无效选项，请输入 0-2。" ;;
        esac
      done
      choose_port 443 "$l4_need" || return 0
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      ask_c "XHTTP 路径 (0 返回)" "/$(gen_hex 4)" || return 0
      local x_path="$REPLY"
      [[ $x_path == /* ]] || x_path="/${x_path}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "" "none" \
        "xhttp" "tls" "$x_path" "$alpn" "" "" "" "" "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI")
      ;;
    4) # Hysteria 2
      get_local_version >/dev/null
      if [[ $LOCAL_VER =~ ^[0-9] ]] && ! ver_ge "$LOCAL_VER" "26.0.0"; then
        c_warn "当前 Xray-core v${LOCAL_VER} 可能不支持原生 hysteria（建议 >= v26.x）。"
      fi
      choose_port 8443 udp || return 0
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      tag=$(alloc_unique_tag "hy2" "$WIZ_PORT")
      inb_json=$(build_hysteria_inbound "$tag" "$WIZ_PORT" "$(gen_pass 20)" "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI")
      ;;
    5) # Socks5
      choose_port 1080 tcp || return 0
      local s_listen="127.0.0.1" s_auth="noauth" s_user="" s_pass=""
      if confirm "允许公网访问 (0.0.0.0)？否仅监听 127.0.0.1"; then
        s_listen="0.0.0.0"; s_auth="password"
        ask_c "用户名 (0 返回)" "user_$(gen_hex 2)" || return 0
        s_user="$REPLY"
        ask_c "密码 (0 返回)" "$(gen_pass 16)" || return 0
        s_pass="$REPLY"
      fi
      tag=$(alloc_unique_tag "socks" "$WIZ_PORT")
      inb_json=$(build_socks_inbound "$tag" "$s_listen" "$WIZ_PORT" "$s_auth" "$s_user" "$s_pass")
      ;;
  esac

  if commit_new_inbound "$inb_json" "$c_enc" "$r_pbk" "$c_mode"; then
    print_inbound_delivery "$tag"
  fi
  pause
}

manage_nodes_menu() {
  ensure_base_files
  while true; do
    header "节点管理"
    local -a tags=()
    local idx=1 st tag proto port net sec
    while IFS=$'\x1f' read -r st tag proto port net sec; do
      [[ -n $tag ]] || continue
      tags+=("$tag")
      local mark="${G}${CH_ON}${N} 启用"
      [[ $st == "disabled" ]] && mark="${Y}${CH_OFF}${N} 停用"
      local desc="${proto^^} :${port}"
      [[ $proto == "vless" ]] && desc="VLESS/${net^^}/${sec^^} :${port}"
      printf '  [%d] %-12s %b  %s\n' "$idx" "$tag" "$mark" "$desc"
      ((idx++))
    done < <(
      jq -r '
        (.inbounds // [])[] |
        "active\u001f\(.tag)\u001f\(.protocol)\u001f\(.port)\u001f\(.streamSettings.network // "raw")\u001f\(.streamSettings.security // "none")"
      ' "$XRAY_CONFIG" 2>/dev/null
      jq -r '
        (.disabled // [])[] |
        "disabled\u001f\(.tag)\u001f\(.protocol)\u001f\(.port)\u001f\(.streamSettings.network // "raw")\u001f\(.streamSettings.security // "none")"
      ' "$XRAY_STATE" 2>/dev/null
    )

    if ((${#tags[@]} == 0)); then
      c_info "暂无节点，请先通过 [1] 新建节点。"
      pause
      return 0
    fi

    echo
    ask_c "输入节点序号 [1-${#tags[@]}] (0 返回)" || return 0
    [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= ${#tags[@]})) || { c_warn "序号无效。"; pause; continue; }

    local sel_tag="${tags[$((REPLY - 1))]}"
    while true; do
      local rec inb
      rec=$(find_inbound_record "$sel_tag") || break
      st="${rec%%$'\x1f'*}"
      inb="${rec#*$'\x1f'}"

      print_inbound_delivery "$sel_tag"
      printf '  [1] %s\n' "$([[ $st == active ]] && echo "停用" || echo "启用")"
      printf '  [2] 删除\n'
      printf '  [0] 返回\n'
      prompt_key "请选择 [0-2]" || break

      case "$REPLY" in
        0) break ;;
        1)
          if [[ $st == "active" ]]; then
            local new_cfg new_state
            new_cfg=$(jq --arg t "$sel_tag" '.inbounds |= map(select(.tag != $t))' "$XRAY_CONFIG")
            new_state=$(jq --argjson inb "$inb" '.disabled = ((.disabled // []) + [$inb])' "$XRAY_STATE")
            commit_tx "$new_cfg" "$new_state" || true
          else
            local need_l4 p
            need_l4=$(get_inbound_l4_needs "$inb")
            p=$(jq -r '.port' <<<"$inb")
            if ! check_port_conflict "$p" "$need_l4" "$sel_tag"; then
              confirm "仍强制启用？" || continue
            fi
            local new_cfg new_state
            new_cfg=$(jq --argjson inb "$inb" '.inbounds = ((.inbounds // []) + [$inb])' "$XRAY_CONFIG")
            new_state=$(jq --arg t "$sel_tag" '.disabled |= map(select(.tag != $t))' "$XRAY_STATE")
            commit_tx "$new_cfg" "$new_state" || true
          fi
          pause
          ;;
        2)
          if confirm "确认永久删除节点 [${sel_tag}]？"; then
            local new_cfg new_state
            new_cfg=$(jq --arg t "$sel_tag" '.inbounds |= map(select(.tag != $t))' "$XRAY_CONFIG")
            new_state=$(jq --arg t "$sel_tag" '.disabled |= map(select(.tag != $t)) | del(.meta[$t])' "$XRAY_STATE")
            if [[ $st == "active" ]]; then
              commit_tx "$new_cfg" "$new_state" || true
            else
              commit_state_only "$new_state" || true
            fi
            pause
            break
          fi
          ;;
        *) c_warn "无效选项，请输入 0-2。"; sleep_frac 0.3 ;;
      esac
    done
  done
}

cert_manage_menu() {
  while true; do
    header "证书管理"
    list_managed_certs
    echo
    printf '  [1] ACME HTTP-01 申请\n'
    printf '  [2] 导入已有证书\n'
    printf '  [3] 一键自签证书\n'
    printf '  [4] 全部续期\n'
    printf '  [5] 删除未引用证书\n'
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-5]" || return 0
    local c_rc=0
    case "$REPLY" in
      0) return 0 ;;
      1) issue_acme_cert || c_rc=$?; ((c_rc != 2)) && pause ;;
      2) import_manual_cert || c_rc=$?; ((c_rc != 2)) && pause ;;
      3) issue_self_signed_cert || c_rc=$?; ((c_rc != 2)) && pause ;;
      4)
        if [[ -x $ACME_BIN ]]; then
          (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --cron --home /root/.acme.sh) || true
        else
          c_info "尚未安装 acme.sh。"
        fi
        pause
        ;;
      5)
        local -a cert_dirs=()
        local cd_i
        for cd_i in "${CERT_DIR}"/*; do
          [[ -d $cd_i && -f ${cd_i}/fullchain.pem && -f ${cd_i}/privkey.pem ]] && cert_dirs+=("$cd_i")
        done
        if ((${#cert_dirs[@]} == 0)); then
          c_info "暂无可删除的托管证书。"
          pause
          continue
        fi
        echo
        for ((cd_i = 0; cd_i < ${#cert_dirs[@]}; cd_i++)); do
          printf '  [%d] %s\n' $((cd_i + 1)) "$(basename "${cert_dirs[$cd_i]}")"
        done
        ask_c "输入删除序号 [1-${#cert_dirs[@]}] (0 返回)" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= ${#cert_dirs[@]})) || { c_warn "序号无效。"; pause; continue; }
        local target="${cert_dirs[$((REPLY - 1))]}"
        local refs
        refs=$(count_cert_refs "${target}/fullchain.pem")
        if ((refs > 0)); then
          c_danger "仍被 ${refs} 个节点引用，请先删除节点。"
          pause
          continue
        fi
        confirm "确认删除 $(basename "$target")？" && rm -rf -- "$target" && c_tip "已删除证书。"
        pause
        ;;
      *) c_warn "无效选项，请输入 0-5。"; sleep_frac 0.3 ;;
    esac
  done
}

svc_run_and_verify() {
  local action="$1" ok_msg="$2" err_msg="$3"
  if svc_ctl "$action"; then
    sleep_frac 0.8
    if xray_proc_alive; then
      c_tip "$ok_msg"
      return 0
    fi
  fi
  c_danger "$err_msg"
  return 1
}

sys_ops_menu() {
  while true; do
    header "系统运维"
    ui_kv "状态" "$(fmt_status)"
    ui_kv "服务" "$SERVICE_PATH"
    ui_kv "日志" "$ERROR_LOG"
    echo
    printf '  [1] 启动服务\n'
    printf '  [2] 重启服务\n'
    printf '  [3] 停止服务\n'
    printf '  [4] 切换开机自启\n'
    printf '  [5] 查看最近 40 行日志\n'
    printf '  [6] 安装 / 升级内核\n'
    printf '  [7] 校验配置 (xray run -test)\n'
    printf '  [8] 彻底卸载\n'
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-8]" || return 0
    case "$REPLY" in
      0) return 0 ;;
      1)
        [[ -x $XRAY_BIN ]] || { c_warn "尚未安装内核。"; pause; continue; }
        install_service_unit
        svc_run_and_verify start "服务已启动。" "启动失败，请查看日志。" || true
        pause
        ;;
      2) svc_run_and_verify restart "服务已重启。" "重启失败，请查看日志。" || true; pause ;;
      3) svc_ctl stop && c_tip "服务已停止。" || c_warn "停止失败。"; pause ;;
      4)
        if svc_ctl is-enabled; then
          svc_ctl disable && c_info "已关闭开机自启。"
        else
          svc_ctl enable && c_tip "已开启开机自启。"
        fi
        pause
        ;;
      5)
        echo
        [[ -s $ERROR_LOG ]] && tail -n 40 "$ERROR_LOG" || c_info "日志文件为空或尚未生成。"
        pause
        ;;
      6) deploy_or_upgrade_xray || true ;;
      7)
        [[ -x $XRAY_BIN ]] || { c_warn "尚未安装 Xray-core。"; pause; continue; }
        local out=""
        if out=$("$XRAY_BIN" run -test -c "$XRAY_CONFIG" 2>&1); then
          c_tip "校验通过: ${out:-Configuration OK}"
        else
          c_danger "校验未通过:"
          printf '  %s\n' "$out" >&2
        fi
        pause
        ;;
      8)
        c_danger "将停止服务并删除 Xray 二进制、配置、证书、日志与 ${SCRIPT_LINK}！"
        if confirm "确认彻底卸载？"; then
          svc_ctl stop || true
          svc_ctl disable || true
          rm -f -- "$SERVICE_PATH" "$XRAY_BIN" "$SCRIPT_LINK" /etc/logrotate.d/xray
          [[ $OS_TYPE != alpine ]] && systemctl daemon-reload >/dev/null 2>&1 || true
          rm -rf -- "$XRAY_ETC" "$LOG_DIR"
          c_tip "卸载完成。"
          exit 0
        fi
        ;;
      *) c_warn "无效选项，请输入 0-8。"; sleep_frac 0.3 ;;
    esac
  done
}

main() {
  init_ui
  check_root
  normalize_gh_proxy
  check_os_arch
  init_runtime
  acquire_lock
  ensure_deps || exit 1
  setup_shortcut
  ensure_base_files

  while true; do
    header
    ui_kv "系统" "${OS_SHORT} (${ARCH_LABEL})"
    ui_kv "状态" "$(fmt_status)"
    ui_kv "节点" "$(active_inbound_count) 启用 / $(disabled_inbound_count) 停用"
    echo
    printf '  [1] 新建节点\n'
    printf '  [2] 节点管理\n'
    printf '  [3] 证书管理\n'
    printf '  [4] 系统运维\n'
    printf '  [0] 退出\n'
    prompt_key "请选择 [0-4]" || break
    case "$REPLY" in
      1) wizard_add_node ;;
      2) manage_nodes_menu ;;
      3) cert_manage_menu ;;
      4) sys_ops_menu ;;
      0)
        echo
        c_info "已退出，输入 xm 可随时重新进入。"
        echo
        break
        ;;
      *) c_warn "无效选项，请输入 0-4。"; sleep_frac 0.3 ;;
    esac
  done
}

main "$@"
