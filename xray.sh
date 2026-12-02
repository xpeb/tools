#!/bin/sh
# Xray-core 极简纯交互式管理脚本 (/usr/local/bin/xm)
# 兼容: Debian / Ubuntu / RHEL (systemd) · Alpine (OpenRC) · amd64 / arm64
# 协议: Socks5 / VLESS (RAW / XHTTP 含 H3) / Hysteria2 · REALITY / TLS / VLESS Encryption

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

# ───────── [Sec 1] 全局常量、路径契约与版本门槛 ─────────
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
readonly BACKUP_DIR="${XRAY_ETC}/backups"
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

# ───────── [Sec 2] 终端能力探测、UI 原语与 5 类 Callout ─────────
USE_COLOR=0
USE_UTF8=0
B="" D="" C="" G="" M="" Y="" R="" N=""
CH_RULE="-"
CH_ON="*"
CH_OFF="-"
CH_BULLET="*"
UI_W=60
RULE=""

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
    B=$'\e[1m' D=$'\e[2m'
    C=$'\e[36m' G=$'\e[32m' M=$'\e[35m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'
  else
    B="" D="" C="" G="" M="" Y="" R="" N=""
  fi

  local loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
  if [[ $loc == *UTF-8* || $loc == *utf-8* || $loc == *UTF8* || $loc == *utf8* ]]; then
    USE_UTF8=1
    CH_RULE="─"
    CH_ON="●"
    CH_OFF="○"
    CH_BULLET="•"
  else
    USE_UTF8=0
    CH_RULE="-"
    CH_ON="*"
    CH_OFF="-"
    CH_BULLET="*"
  fi
}

# 统一 5 类 GitHub Callout: NOTE / TIP / IMPORTANT / WARNING / CAUTION
c_info()      { printf '  %s[信息]%s %s\n' "$C" "$N" "$*"; }
c_tip()       { printf '  %s[提示]%s %s\n' "$G" "$N" "$*"; }
c_important() { printf '  %s[重要]%s %s\n' "$M" "$N" "$*"; }
c_warn()      { printf '  %s[警告]%s %s\n' "$Y" "$N" "$*"; }
c_danger()    { printf '  %s[危险]%s %s\n' "$R" "$N" "$*" >&2; }

clr() { clear 2>/dev/null || printf '\033[H\033[2J'; }
sleep_frac() { sleep "$1" 2>/dev/null || sleep 1; }

_repeat_ch() {
  local ch="$1" cnt="$2" out=""
  ((cnt <= 0)) && return 0
  printf -v out '%*s' "$cnt" ''
  printf '%s' "${out// /$ch}"
}

ui_refresh() {
  local cols=""
  [[ -t 1 ]] && cols=$(stty size 2>/dev/null | awk '{print $2}') || true
  [[ $cols =~ ^[0-9]+$ ]] || cols=${COLUMNS:-60}
  ((cols < 56)) && cols=56
  ((cols > 72)) && cols=72
  UI_W=$cols
  RULE="${D}$(_repeat_ch "$CH_RULE" $((UI_W - 4)))${N}"
}

header() {
  ui_refresh
  clr
  echo
  if [[ -n ${1:-} ]]; then
    printf '  %sXray-core 极简管理面板%s %s· %s%s\n' "$B" "$N" "$D" "$1" "$N"
  else
    printf '  %sXray-core 极简管理面板%s  %s快捷指令：xm%s\n' "$B" "$N" "$C" "$N"
  fi
  printf '  %s\n' "$RULE"
}

title() {
  header "$1"
}

ui_kv() {
  local key="$1" val="$2" color="${3:-}"
  local ascii_only="${key//[^ -~]/}"
  local bytes=0 ascii_len=0 cjk_cnt=0 disp_w=0 pad=0
  LC_ALL=C eval 'bytes=${#key}'
  ascii_len=${#ascii_only}
  cjk_cnt=$(((bytes - ascii_len) / 3))
  disp_w=$((ascii_len + cjk_cnt * 2))
  pad=$((10 - disp_w))
  ((pad < 1)) && pad=1
  printf '  %s%s%*s%s%s%s%s\n' "$D" "$key" "$pad" "" "$N" "$color" "$val" "$N"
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
  printf '\n  %s%s:%s ' "$B" "$label" "$N"
  read_key || return 1
  printf '%s\n' "$REPLY"
}

pause() {
  printf '\n  %s按任意键继续…%s' "$D" "$N"
  read_key >/dev/null 2>&1 || true
  echo
}

ask() {
  local prompt="$1" def="${2:-}" ans=""
  if [[ -n $def ]]; then
    printf '  %s %s[%s]%s: ' "$prompt" "$D" "$def" "$N"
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
  local prompt="$1" ans=""
  printf '  %s %s[y/N]%s: ' "$prompt" "$D" "$N"
  IFS= read -r ans || return 1
  [[ $ans == [Yy] ]]
}

confirm_y() {
  local prompt="$1" ans=""
  printf '  %s %s[Y/n]%s: ' "$prompt" "$D" "$N"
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
  if ! command -v flock >/dev/null 2>&1; then
    return 0
  fi
  local lock_dir
  lock_dir=$(dirname "$LOCK_FILE")
  mkdir -p "$lock_dir" 2>/dev/null || true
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
    x86_64 | amd64)
      ARCH_ZIP="Xray-linux-64.zip"
      ARCH_LABEL="amd64"
      ;;
    aarch64 | arm64)
      ARCH_ZIP="Xray-linux-arm64-v8a.zip"
      ARCH_LABEL="arm64"
      ;;
    *)
      c_danger "不支持的系统架构: $(uname -m)（仅支持 amd64 / arm64）"
      exit 1
      ;;
  esac

  [[ -r /etc/os-release ]] || {
    c_danger "无法识别操作系统（缺少 /etc/os-release）！"
    exit 1
  }
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  local ver="${VERSION_ID:-}" id_like="${ID_LIKE:-}"

  case "$OS_ID" in
    alpine)
      OS_TYPE="alpine"
      PKG_MGR="apk"
      OS_SHORT="Alpine ${ver}"
      SERVICE_PATH="/etc/init.d/xray"
      command -v rc-service >/dev/null 2>&1 || {
        c_danger "未检测到 OpenRC (rc-service)，无法托管 Xray 服务。"
        exit 1
      }
      ;;
    debian | ubuntu)
      OS_TYPE="debian"
      PKG_MGR="apt"
      OS_SHORT="${OS_ID^} ${ver}"
      SERVICE_PATH="/etc/systemd/system/xray.service"
      ;;
    rhel | centos | rocky | almalinux | fedora | ol)
      OS_TYPE="rhel"
      command -v dnf >/dev/null 2>&1 && PKG_MGR="dnf" || PKG_MGR="yum"
      OS_SHORT="${NAME:-$OS_ID} ${ver}"
      SERVICE_PATH="/etc/systemd/system/xray.service"
      ;;
    *)
      if [[ $id_like == *debian* || $id_like == *ubuntu* ]] && command -v apt-get >/dev/null 2>&1; then
        OS_TYPE="debian"
        PKG_MGR="apt"
        OS_SHORT="${NAME:-$OS_ID} ${ver}"
        SERVICE_PATH="/etc/systemd/system/xray.service"
      elif [[ $id_like == *rhel* || $id_like == *fedora* || $id_like == *centos* ]]; then
        OS_TYPE="rhel"
        command -v dnf >/dev/null 2>&1 && PKG_MGR="dnf" || PKG_MGR="yum"
        OS_SHORT="${NAME:-$OS_ID} ${ver}"
        SERVICE_PATH="/etc/systemd/system/xray.service"
      else
        c_danger "当前系统不受支持 (${PRETTY_NAME:-$OS_ID})，仅支持 Debian / Ubuntu / RHEL (systemd) 与 Alpine (OpenRC)。"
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
      ss)
        [[ $PKG_MGR == dnf || $PKG_MGR == yum ]] && pkgs+=(iproute) || pkgs+=(iproute2)
        ;;
      flock)
        [[ $PKG_MGR == apk ]] && pkgs+=(util-linux-misc) || pkgs+=(util-linux)
        ;;
      setcap)
        [[ $PKG_MGR == apt ]] && pkgs+=(libcap2-bin) || pkgs+=(libcap)
        ;;
      *)
        pkgs+=("$c")
        ;;
    esac
  done
  [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/ssl/cert.pem || -s /etc/pki/tls/certs/ca-bundle.crt ]] || pkgs+=(ca-certificates)
  [[ ${#pkgs[@]} -eq 0 ]] && return 0

  c_info "正在安装必要运行依赖: ${pkgs[*]}…"
  case "$PKG_MGR" in
    apk)
      apk add --no-cache "${pkgs[@]}" >"$log" 2>&1
      ;;
    apt)
      DEBIAN_FRONTEND=noninteractive apt-get update -qq >"$log" 2>&1 \
        && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${pkgs[@]}" >>"$log" 2>&1
      ;;
    dnf | yum)
      "$PKG_MGR" install -y -q "${pkgs[@]}" >"$log" 2>&1
      ;;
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
    if [[ $OS_TYPE == alpine ]]; then
      addgroup -S "$XRAY_GROUP" >/dev/null 2>&1 || true
    else
      groupadd -r "$XRAY_GROUP" >/dev/null 2>&1 || true
    fi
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
  mkdir -p "$XRAY_ETC" "$CERT_DIR" "$BACKUP_DIR" "$LOG_DIR"
  chmod 755 /usr/local /usr/local/etc /var/log 2>/dev/null || true
  chown root:"$XRAY_GROUP" "$XRAY_ETC" "$CERT_DIR" 2>/dev/null || true
  chmod 750 "$XRAY_ETC" "$CERT_DIR"
  chown root:root "$BACKUP_DIR" 2>/dev/null || true
  chmod 700 "$BACKUP_DIR"
  chown "${XRAY_USER}:${XRAY_GROUP}" "$LOG_DIR" 2>/dev/null || true
  chmod 750 "$LOG_DIR"
  chown -R "${XRAY_USER}:${XRAY_GROUP}" "$LOG_DIR" 2>/dev/null || true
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
  # 子 shell 关闭锁 FD 9，防止后台守护进程 (如 OpenRC supervise-daemon) 继承并发锁
  (
    exec 9>&- 2>/dev/null || true
    if [[ $OS_TYPE == alpine ]]; then
      case "$action" in
        is-active)  rc-service xray status >/dev/null 2>&1 ;;
        is-enabled) rc-update show default 2>/dev/null | awk '$1=="xray"{f=1} END{exit !f}' ;;
        enable)     rc-update add xray default >/dev/null 2>&1 ;;
        disable)    rc-update del xray default >/dev/null 2>&1 ;;
        stop)
          rc-service xray stop >/dev/null 2>&1 || { rc-service xray status >/dev/null 2>&1; (($? == 3)); }
          ;;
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
  local suffix=""
  svc_ctl is-enabled && suffix=" (${XRAY_USER} · 开机自启)" || suffix=" (${XRAY_USER} · 未设自启)"
  if xray_proc_alive; then
    printf '%s%s 运行中%s%s%s%s' "$G" "$CH_ON" "$N" "$D" "$suffix" "$N"
  elif svc_ctl is-active; then
    printf '%s%s 异常重启中%s%s%s%s' "$Y" "$CH_OFF" "$N" "$D" "$suffix" "$N"
  elif [[ -f $SERVICE_PATH && -x $XRAY_BIN ]]; then
    printf '%s%s 已停止%s%s%s%s' "$R" "$CH_OFF" "$N" "$D" "$suffix" "$N"
  elif [[ -x $XRAY_BIN ]]; then
    printf '%s%s 未注册服务%s' "$Y" "$CH_OFF" "$N"
  else
    printf '%s%s 未安装%s' "$D" "$CH_OFF" "$N"
  fi
}

# ───────── [Sec 6] Xray 内核管理 (无 geoip/geosite) ─────────
ver_ge() {
  awk -v a="${1#v}" -v b="${2#v}" 'BEGIN {
    na = split(a, pa, /[^0-9]+/)
    nb = split(b, pb, /[^0-9]+/)
    n = (na > nb ? na : nb)
    for (i = 1; i <= n; i++) {
      va = (i <= na && pa[i] != "" ? pa[i] + 0 : 0)
      vb = (i <= nb && pb[i] != "" ? pb[i] + 0 : 0)
      if (va > vb) exit 0
      if (va < vb) exit 1
    }
    exit 0
  }'
}

get_local_version() {
  [[ -x $XRAY_BIN ]] || { LOCAL_VER=""; echo "未安装"; return 0; }
  local out="" v=""
  out=$("$XRAY_BIN" version 2>/dev/null | head -n 1 || true)
  if [[ $out =~ Xray[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.]+)?) ]]; then
    v="${BASH_REMATCH[1]}"
  fi
  if [[ -n $v ]]; then
    LOCAL_VER="$v"
    printf '%s' "$v"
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
  LATEST_TAG=""
  LATEST_VER=""
  CANDIDATE_URLS=()
  CANDIDATE_SHA=()

  local api_direct="https://api.github.com/repos/${OFFICIAL_REPO}/releases/latest"
  local api_json="" eff_url=""
  api_json=$(curl -fsSL --connect-timeout 6 --max-time 10 "$api_direct" 2>/dev/null || true)
  if [[ -z $api_json && -n $GH_PROXY ]]; then
    api_json=$(curl -fsSL --connect-timeout 6 --max-time 10 "${GH_PROXY}${api_direct}" 2>/dev/null || true)
  fi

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

  [[ -n $LATEST_TAG ]] || { c_danger "无法获取 Xray-core 最新版本信息，请检查网络或配置 GH_PROXY。"; return 1; }
  LATEST_VER="${LATEST_TAG#v}"

  local raw_url="https://github.com/${OFFICIAL_REPO}/releases/download/${LATEST_TAG}/${ARCH_ZIP}"
  local dgst_url="${raw_url}.dgst"
  local dl_url="$raw_url"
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
  return 0
}

deploy_or_upgrade_xray() {
  local is_upgrade=0
  [[ -x $XRAY_BIN ]] && is_upgrade=1
  title "$( ((is_upgrade)) && echo "平滑升级 Xray-core" || echo "安装部署 Xray-core" )"

  local cur_v
  cur_v=$(get_local_version)
  c_info "正在查询官方最新稳定版 (${OFFICIAL_REPO})…"
  fetch_xray_release || { pause; return 1; }

  ui_kv "系统架构" "${OS_SHORT} (${ARCH_LABEL})"
  ui_kv "当前版本" "$cur_v"
  ui_kv "最新版本" "v${LATEST_VER}" "$C"
  echo

  if ((is_upgrade)) && [[ $cur_v == "$LATEST_VER" ]]; then
    c_tip "当前已是最新版本 v${LATEST_VER}。"
    confirm "是否仍要重新下载并覆盖安装？" || return 0
  elif ((is_upgrade)); then
    confirm_y "确认从 v${cur_v} 升级至 v${LATEST_VER}？" || return 0
  else
    confirm_y "确认下载并安装 Xray-core v${LATEST_VER}？" || return 0
  fi

  local dl_dir="${RUN_TMP}/xray_dl"
  rm -rf -- "$dl_dir" && mkdir -p "${dl_dir}/ext"
  local u dl_ok=0 expected_sha="" actual_sha=""
  c_info "正在下载官方压缩包 (${ARCH_ZIP})…"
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
      c_tip "SHA256 完整性校验通过"
    else
      c_warn "未获取到上游 .dgst 摘要，无法校验 SHA256。"
      confirm "是否仍继续安装此包？" || continue
    fi
    # 仅解压并部署 xray 单文件，不包含 geoip.dat / geosite.dat
    if unzip -oq "${dl_dir}/xray.zip" xray -d "${dl_dir}/ext" 2>/dev/null && [[ -f ${dl_dir}/ext/xray ]]; then
      chmod 755 "${dl_dir}/ext/xray"
      if verify_xray_compat "${dl_dir}/ext/xray"; then
        dl_ok=1
        break
      fi
    fi
  done

  if ((dl_ok != 1)); then
    c_danger "下载、校验或二进制兼容性检查失败！"
    pause
    return 1
  fi

  ensure_base_files

  local bin_bak="${RUN_TMP}/xray.bak"
  if ((is_upgrade)); then
    cp -f "$XRAY_BIN" "$bin_bak"
    backup_snapshot "pre-upgrade" >/dev/null
  fi

  install -m 755 -o root -g root "${dl_dir}/ext/xray" "${XRAY_BIN}.new" \
    && mv -f "${XRAY_BIN}.new" "$XRAY_BIN"
  command -v restorecon >/dev/null 2>&1 && restorecon -F "$XRAY_BIN" 2>/dev/null || true
  apply_xray_caps

  local test_out=""
  if ! test_out=$("$XRAY_BIN" run -test -c "$XRAY_CONFIG" 2>&1); then
    c_danger "新版本对当前 config.json 校验失败，正在自动回滚内核："
    printf '  %s\n' "$test_out" | head -n 10 >&2
    if ((is_upgrade)) && [[ -f $bin_bak ]]; then
      install -m 755 -o root -g root "$bin_bak" "$XRAY_BIN"
      command -v restorecon >/dev/null 2>&1 && restorecon -F "$XRAY_BIN" 2>/dev/null || true
      apply_xray_caps
      c_info "已回滚至旧版本内核 v${cur_v}"
    fi
    pause
    return 1
  fi

  install_service_unit
  if svc_ctl restart; then
    sleep_frac 0.8
    if xray_proc_alive; then
      c_tip "Xray-core v${LATEST_VER} 部署成功并正在以 ${XRAY_USER} 用户运行！"
      LOCAL_VER="$LATEST_VER"
      pause
      return 0
    fi
  fi

  c_danger "内核启动未保持存活，请检查日志 (${ERROR_LOG})。"
  if ((is_upgrade)) && [[ -f $bin_bak ]]; then
    c_warn "正在自动回滚至旧版本内核 v${cur_v}…"
    install -m 755 -o root -g root "$bin_bak" "$XRAY_BIN"
    command -v restorecon >/dev/null 2>&1 && restorecon -F "$XRAY_BIN" 2>/dev/null || true
    apply_xray_caps
    svc_ctl restart || true
  fi
  pause
  return 1
}

# ───────── [Sec 7] 单一 config.json + state.json 原子事务引擎 ─────────
ensure_base_files() {
  ensure_dirs
  if [[ ! -s $XRAY_CONFIG ]] || ! jq empty "$XRAY_CONFIG" >/dev/null 2>&1; then
    local tmp_c="${XRAY_ETC}/.config.init.$$"
    cat <<JSON >"$tmp_c"
{
  "log": {
    "loglevel": "warning",
    "error": "${ERROR_LOG}",
    "access": "none"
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
    local tmp_s="${XRAY_ETC}/.state.init.$$"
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

backup_snapshot() {
  local label="${1:-auto}" ts snap_dir
  ensure_dirs
  ts=$(date '+%Y%m%d_%H%M%S')
  snap_dir="${BACKUP_DIR}/snap_${ts}_${label}"
  local n=2
  while [[ -e $snap_dir ]]; do
    snap_dir="${BACKUP_DIR}/snap_${ts}_${label}_${n}"
    ((n++))
  done
  mkdir -p "$snap_dir" && chmod 700 "$snap_dir"
  [[ -f $XRAY_CONFIG ]] && install -m 600 "$XRAY_CONFIG" "${snap_dir}/config.json"
  [[ -f $XRAY_STATE ]] && install -m 600 "$XRAY_STATE" "${snap_dir}/state.json"

  local dirs=() i
  mapfile -t dirs < <(ls -1dt "${BACKUP_DIR}"/snap_* 2>/dev/null || true)
  for ((i = 10; i < ${#dirs[@]}; i++)); do
    rm -rf -- "${dirs[$i]}"
  done
  printf '%s' "$snap_dir"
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
  backup_snapshot "state" >/dev/null
  chown root:root "$tmp_state" 2>/dev/null || true
  chmod 600 "$tmp_state"
  mv -f "$tmp_state" "$XRAY_STATE"
  c_tip "节点元数据/停用配置已保存（未重启在线服务）。"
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

  local snap_dir=""
  snap_dir=$(backup_snapshot "auto")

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
        c_tip "配置校验通过，已原子替换并热重启生效。"
        return 0
      fi
    fi
    c_danger "服务重启后未能运行！正在从快照自动回滚…"
    [[ -f ${snap_dir}/config.json ]] && {
      install -m 640 -o root -g "$XRAY_GROUP" "${snap_dir}/config.json" "$XRAY_CONFIG"
    }
    [[ -f ${snap_dir}/state.json ]] && {
      install -m 600 -o root -g root "${snap_dir}/state.json" "$XRAY_STATE"
    }
    svc_ctl restart || true
    return 1
  fi

  c_info "配置校验通过并已原子写入 ${XRAY_CONFIG}（服务当前未运行）。"
  return 0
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
  subj="${subj#subject=}"
  iss="${iss#issuer=}"
  [[ -n $subj && $subj == "$iss" ]]
}

verify_cert_pair() {
  local cert="$1" key="$2"
  [[ -r $cert && -r $key ]] || { c_danger "证书或私钥文件不存在或不可读。"; return 1; }
  openssl x509 -in "$cert" -noout >/dev/null 2>&1 || { c_danger "证书不是有效的 X.509 PEM 格式: ${cert}"; return 1; }
  openssl pkey -in "$key" -noout >/dev/null 2>&1 || { c_danger "私钥无效或带有口令保护: ${key}"; return 1; }
  local pub_c pub_k
  pub_c=$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null | openssl sha256 2>/dev/null || true)
  pub_k=$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl sha256 2>/dev/null || true)
  [[ -n $pub_c && $pub_c == "$pub_k" ]] || { c_danger "证书公钥与私钥不匹配！"; return 1; }
  if ! openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1; then
    c_danger "该证书已过期！请更换有效证书。"
    return 1
  fi
}

sanitize_domain() {
  local d="${1,,}"
  d="${d#http://}"
  d="${d#https://}"
  d="${d%%/*}"
  d="${d%%:*}"
  [[ $d =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] || return 1
  printf '%s' "$d"
}

count_cert_refs() {
  local cert_file="$1"
  jq -r --arg p "$cert_file" --slurpfile st "$XRAY_STATE" '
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
    local name exp mode_tag="导入/CA" refs=0
    name=$(basename "$d")
    exp=$(openssl x509 -in "${d}/fullchain.pem" -noout -enddate 2>/dev/null | sed 's/notAfter=//' || echo "未知")
    if is_self_signed_cert "${d}/fullchain.pem"; then
      mode_tag="自签"
    elif [[ -d "/root/.acme.sh/${name}_ecc" || -d "/root/.acme.sh/${name}" ]]; then
      mode_tag="ACME"
    fi
    refs=$(count_cert_refs "${d}/fullchain.pem")
    printf '  %s%s%s %-22s %s[%s · 引用:%s] 到期: %s%s\n' \
      "$C" "$CH_BULLET" "$N" "$name" "$D" "$mode_tag" "$refs" "$exp" "$N"
  done
  ((found)) || c_info "暂无托管证书（目录: ${CERT_DIR}）"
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
  c_danger "acme.sh 安装失败，请检查网络连接："
  tail -n 10 "$log" 2>/dev/null >&2 || true
  return 1
}

issue_acme_cert() {
  ensure_dirs
  local dom=""
  while true; do
    ask_c "输入已解析到本机的域名（如 node.example.com，0 返回）" || return 2
    dom=$(sanitize_domain "$REPLY") && break
    c_warn "域名格式无效（HTTP-01 不可使用纯 IP 或通配符）。"
  done

  c_important "acme.sh HTTP-01 模式需公网 TCP 80 端口直达本机且无占用。"
  if port_in_use_tcp 80; then
    c_warn "检测到本机 TCP 80 端口已被其他进程占用！请先手动停止占用服务后重试，或改用“导入已有证书”。"
    return 1
  fi

  if ! command -v socat >/dev/null 2>&1; then
    c_info "正在安装 HTTP-01 临时监听组件 socat…"
    case "$PKG_MGR" in
      apk) apk add --no-cache socat >/dev/null 2>&1 || true ;;
      apt) DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat >/dev/null 2>&1 || true ;;
      dnf | yum) "$PKG_MGR" install -y -q socat >/dev/null 2>&1 || true ;;
    esac
    command -v socat >/dev/null 2>&1 || { c_danger "socat 安装失败，无法执行 HTTP-01 验证。"; return 1; }
  fi

  ensure_acme_sh || return $?

  c_info "正在通过 HTTP-01 向 Let's Encrypt 申请 ${dom} 证书…"
  local rc=0
  (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --issue -d "$dom" --standalone --keylength ec-256) || rc=$?
  if ((rc == 2)); then
    c_info "${dom} 证书已存在且有效，直接同步安装至统一目录。"
  elif ((rc != 0)); then
    c_danger "ACME HTTP-01 证书申请失败，请核对域名解析与 80/tcp 连通性。"
    return 1
  fi

  local out_dir="${CERT_DIR}/${dom}"
  mkdir -p "$out_dir"

  # 无 CLI 参数约束：--reloadcmd 直接内联权限修复 + 跨 Init 重启，不调用 xm
  local reload_cmd="chown root:${XRAY_GROUP} '${out_dir}/privkey.pem' '${out_dir}/fullchain.pem' && chmod 640 '${out_dir}/privkey.pem' && chmod 644 '${out_dir}/fullchain.pem' && (systemctl restart xray >/dev/null 2>&1 || rc-service xray restart >/dev/null 2>&1 || true)"

  (
    exec 9>&- 2>/dev/null || true
    "$ACME_BIN" --install-cert -d "$dom" --ecc \
      --fullchain-file "${out_dir}/fullchain.pem" \
      --key-file "${out_dir}/privkey.pem" \
      --reloadcmd "$reload_cmd"
  ) || { c_danger "证书安装至 ${out_dir} 失败！"; return 1; }
  set_cert_perms "$out_dir"

  SELECTED_CERT="${out_dir}/fullchain.pem"
  SELECTED_KEY="${out_dir}/privkey.pem"
  SELECTED_SNI="$dom"
  SELECTED_CERT_MODE="acme"
  c_tip "ACME 证书签发完成，已配置自动续签权限修复与跨 Init 重载。"
}

import_manual_cert() {
  ensure_dirs
  local c_path="" k_path="" sni_raw="" sni_slug=""
  ask_c "输入已有证书路径 (fullchain.pem，0 返回)" || return 2
  c_path="$REPLY"
  ask_c "输入已有私钥路径 (privkey.pem，0 返回)" || return 2
  k_path="$REPLY"
  verify_cert_pair "$c_path" "$k_path" || return 1

  local def_cn=""
  def_cn=$(openssl x509 -in "$c_path" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' | head -n 1 || true)
  [[ $def_cn == *'*'* ]] && def_cn=""
  while true; do
    ask_c "输入具体连接域名 / SNI（不可含通配符 *，0 返回）" "$def_cn" || return 2
    sni_raw="${REPLY//[[:space:]]/}"
    if [[ $sni_raw == *'*'* ]]; then
      c_warn "通配符证书请填写具体的子域名（如 node.example.com），否则分享链接无法连接。"
      continue
    fi
    if sanitize_domain "$sni_raw" >/dev/null 2>&1 || is_ipv4 "$sni_raw" || is_ipv6 "$sni_raw"; then
      break
    fi
    c_warn "域名或 IP 格式无效，请重新输入。"
  done

  sni_slug="${sni_raw//[^A-Za-z0-9._-]/_}"
  [[ -n $sni_slug ]] || sni_slug="imported.local"

  local out_dir="${CERT_DIR}/${sni_slug}"
  mkdir -p "$out_dir"
  install -m 644 -o root -g "$XRAY_GROUP" "$c_path" "${out_dir}/fullchain.pem"
  install -m 640 -o root -g "$XRAY_GROUP" "$k_path" "${out_dir}/privkey.pem"
  set_cert_perms "$out_dir"

  SELECTED_CERT="${out_dir}/fullchain.pem"
  SELECTED_KEY="${out_dir}/privkey.pem"
  SELECTED_SNI="$sni_raw"
  SELECTED_CERT_MODE="import"
  c_tip "外部证书校验通过并已托管至 ${out_dir}（权限 0640 root:${XRAY_GROUP}）。"
}

issue_self_signed_cert() {
  ensure_dirs
  local def_ip=""
  def_ip=$(detect_public_ip 4 || true)
  ask_c "输入自签证书域名或服务器 IP (0 返回)" "${def_ip:-example.com}" || return 2
  local cn="${REPLY//[[:space:]]/}"
  [[ -n $cn ]] || return 1

  local slug="self-${cn//[^A-Za-z0-9._-]/_}"
  local out_dir="${CERT_DIR}/${slug}"
  mkdir -p "$out_dir"

  local san="DNS:${cn}"
  if is_ipv4 "$cn" || is_ipv6 "$cn"; then
    san="IP:${cn}"
  fi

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

  c_info "正在生成 10 年期 ECC P-256 自签证书 (SAN: ${san})…"
  if openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 -keyout "${out_dir}/privkey.pem" -out "${out_dir}/fullchain.pem" \
    -config "$ext_cfg" >/dev/null 2>&1; then
    set_cert_perms "$out_dir"
    SELECTED_CERT="${out_dir}/fullchain.pem"
    SELECTED_KEY="${out_dir}/privkey.pem"
    SELECTED_SNI="$cn"
    SELECTED_CERT_MODE="self"
    c_tip "自签证书生成成功: ${out_dir}"
    c_warn "自签证书无公共 CA 信任链，交付时将自动附带 insecure 参数。"
    return 0
  fi
  c_danger "OpenSSL 自签证书生成失败！"
  return 1
}

pick_or_create_cert() {
  SELECTED_CERT=""
  SELECTED_KEY=""
  SELECTED_SNI=""
  SELECTED_CERT_MODE=""
  ensure_dirs
  local certs=() d
  for d in "${CERT_DIR}"/*; do
    [[ -d $d && -f ${d}/fullchain.pem && -f ${d}/privkey.pem ]] && certs+=("$d")
  done

  while true; do
    echo
    c_important "TLS / XHTTP(TLS) / Hysteria2 必须绑定有效证书与私钥。"
    local i n_reuse=${#certs[@]}
    for ((i = 0; i < n_reuse; i++)); do
      local bn tag_s="CA/导入"
      bn=$(basename "${certs[$i]}")
      is_self_signed_cert "${certs[$i]}/fullchain.pem" && tag_s="自签"
      printf '  %s[%d]%s 复用已有证书: %s %s[%s]%s\n' "$C" $((i + 1)) "$N" "$bn" "$D" "$tag_s" "$N"
    done
    local opt_acme=$((n_reuse + 1)) opt_imp=$((n_reuse + 2)) opt_self=$((n_reuse + 3))
    printf '  %s[%d]%s acme.sh HTTP-01 自动申请 (Let'\''s Encrypt)\n' "$C" "$opt_acme" "$N"
    printf '  %s[%d]%s 导入已有证书与私钥 (OpenSSL 严格校验)\n' "$C" "$opt_imp" "$N"
    printf '  %s[%d]%s 一键生成自签名证书 (含 SAN 扩展)\n' "$C" "$opt_self" "$N"
    printf '  %s\n' "$RULE"
    printf '  %s[0]%s 返回\n' "$D" "$N"
    ask_c "请选择 [0-${opt_self}]" || return 2

    if [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= n_reuse)); then
      d="${certs[$((REPLY - 1))]}"
      SELECTED_CERT="${d}/fullchain.pem"
      SELECTED_KEY="${d}/privkey.pem"
      verify_cert_pair "$SELECTED_CERT" "$SELECTED_KEY" || return 1
      local bname
      bname=$(basename "$d")
      if is_self_signed_cert "$SELECTED_CERT"; then
        SELECTED_CERT_MODE="self"
        SELECTED_SNI="${bname#self-}"
      elif [[ -d "/root/.acme.sh/${bname}_ecc" || -d "/root/.acme.sh/${bname}" ]]; then
        SELECTED_CERT_MODE="acme"
        SELECTED_SNI="$bname"
      else
        SELECTED_CERT_MODE="import"
        SELECTED_SNI="$bname"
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
  [[ $ip == *:* ]] || return 1
  [[ $ip != *:::* ]] || return 1
  awk -v s="$ip" 'BEGIN {
    if (s ~ /[^0-9A-Fa-f:.]/) exit 1
    n_cc = gsub(/::/, "::", s)
    if (n_cc > 1) exit 1
    if (s ~ /^:[^:]/ || s ~ /[^:]:$/) exit 1
    n = split(s, p, ":")
    has_v4 = (p[n] ~ /\./)
    if (has_v4) {
      m = split(p[n], v4, ".")
      if (m != 4) exit 1
      for (i = 1; i <= 4; i++) {
        if (v4[i] !~ /^[0-9]{1,3}$/ || v4[i] + 0 > 255) exit 1
      }
      max_hex = n - 1
      max_segs = 7
    } else {
      max_hex = n
      max_segs = 8
    }
    if (n_cc == 0 && n != max_segs) exit 1
    if (n_cc == 1 && n > max_segs) exit 1
    for (i = 1; i <= max_hex; i++) {
      if (p[i] != "" && p[i] !~ /^[0-9A-Fa-f]{1,4}$/) exit 1
    }
    exit 0
  }'
}

port_in_use_tcp() {
  ss -ltnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${1}$"
}

port_in_use_udp() {
  ss -lunH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${1}$"
}

url_encode() {
  jq -rn --arg v "${1:-}" '$v | @uri'
}

format_host_port() {
  local host="$1" port="$2"
  if is_ipv6 "$host"; then
    printf '[%s]:%s' "$host" "$port"
  else
    printf '%s:%s' "$host" "$port"
  fi
}

detect_public_ip() {
  local ver="${1:-4}" u="" ip=""
  if [[ $ver == 4 && -n $CACHED_IP4 ]]; then
    printf '%s' "$CACHED_IP4"
    return 0
  elif [[ $ver == 6 && -n $CACHED_IP6 ]]; then
    printf '%s' "$CACHED_IP6"
    return 0
  fi

  local urls=()
  if [[ $ver == 6 ]]; then
    urls=("https://api64.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com")
  else
    urls=("https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com")
  fi

  for u in "${urls[@]}"; do
    ip=$(curl "-${ver}fsSL" --connect-timeout 3 --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ $ver == 4 ]] && is_ipv4 "$ip"; then
      CACHED_IP4="$ip"
      printf '%s' "$ip"
      return 0
    elif [[ $ver == 6 ]] && is_ipv6 "$ip"; then
      CACHED_IP6="$ip"
      printf '%s' "$ip"
      return 0
    fi
  done
  return 1
}

gen_hex() {
  local bytes="${1:-8}"
  LC_ALL=C tr -dc '0-9a-f' </dev/urandom 2>/dev/null | head -c $((bytes * 2)) || true
}

gen_pass() {
  local len="${1:-20}"
  LC_ALL=C tr -dc 'A-Za-z0-9_-' </dev/urandom 2>/dev/null | head -c "$len" || true
}

gen_uuid() {
  local u=""
  [[ -x $XRAY_BIN ]] && u=$("$XRAY_BIN" uuid 2>/dev/null | tr -d '[:space:]' || true)
  [[ -n $u ]] || u=$(cat /proc/sys/kernel/random/uuid 2>/dev/null | tr -d '[:space:]' || true)
  if [[ -z $u ]]; then
    local h
    h=$(gen_hex 16)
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
  cur_v=$(get_local_version)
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
  [[ -n $dec && -n $enc ]] || { c_danger "无法解析 xray vlessenc (ML-KEM-768) 输出，请确认内核版本 >= v25.9.5。"; return 1; }

  # 统一拍板默认套件: mlkem768x25519plus.xorpub (服务端 600s / 客户端 0rtt)
  local IFS='.'
  local -a dp=() ep=()
  read -r -a dp <<<"$dec"
  read -r -a ep <<<"$enc"
  ((${#dp[@]} >= 4 && ${#ep[@]} >= 4)) || { c_danger "vlessenc 密钥串格式异常。"; return 1; }
  dp[1]="xorpub"; dp[2]="600s"
  ep[1]="xorpub"; ep[2]="0rtt"
  dec=$(IFS='.'; printf '%s' "${dp[*]}")
  enc=$(IFS='.'; printf '%s' "${ep[*]}")
  printf '%s\t%s' "$dec" "$enc"
}

get_inbound_l4_needs() {
  local inb_json="$1"
  jq -r '
    if .protocol == "hysteria" then "udp"
    elif .protocol == "socks" then "tcp"
    elif (.streamSettings.network // "raw") == "xhttp" and (.streamSettings.security // "none") == "tls" then
      ((.streamSettings.tlsSettings.alpn // []) | map(tostring)) as $a
      | if ($a | length) == 1 and $a[0] == "h3" then "udp"
        else "tcp" end
    else "tcp"
    end
  ' <<<"$inb_json" 2>/dev/null || echo "tcp"
}

l4_intersects() {
  local a="$1" b="$2"
  [[ $a == "both" || $b == "both" || $a == "$b" ]]
}

fmt_l4_label() {
  case "$1" in
    tcp)  printf '%s/tcp' "$2" ;;
    udp)  printf '%s/udp' "$2" ;;
    both) printf '%s/tcp + %s/udp' "$2" "$2" ;;
  esac
}

check_port_conflict() {
  local port="$1" need_l4="$2" ignore_tag="${3:-}"
  local conflict_msg=""

  if [[ $need_l4 == tcp || $need_l4 == both ]] && port_in_use_tcp "$port"; then
    conflict_msg="本机已有进程正在监听 ${port}/tcp"
  fi
  if [[ $need_l4 == udp || $need_l4 == both ]] && port_in_use_udp "$port"; then
    conflict_msg="${conflict_msg:+${conflict_msg}；}本机已有进程正在监听 ${port}/udp"
  fi

  local tag inb_l4 state_tag
  while IFS=$'\x1f' read -r tag inb_l4 state_tag; do
    [[ -n $tag && $tag != "$ignore_tag" ]] || continue
    if l4_intersects "$need_l4" "$inb_l4"; then
      conflict_msg="${conflict_msg:+${conflict_msg}；}与面板节点 [${tag}(${state_tag}/${inb_l4})] 冲突"
    fi
  done < <(
    jq -r --argjson p "$port" --slurpfile st "$XRAY_STATE" '
      def l4:
        if .protocol == "hysteria" then "udp"
        elif .protocol == "socks" then "tcp"
        elif (.streamSettings.network // "raw") == "xhttp" and (.streamSettings.security // "none") == "tls" then
          ((.streamSettings.tlsSettings.alpn // []) | map(tostring)) as $a
          | if ($a | length) == 1 and $a[0] == "h3" then "udp" else "tcp" end
        else "tcp" end;
      ((.inbounds // [])[] | select(.port == $p) | "\(.tag)\u001f\(l4)\u001f启用"),
      (($st[0].disabled // [])[] | select(.port == $p) | "\(.tag)\u001f\(l4)\u001f停用")
    ' "$XRAY_CONFIG" 2>/dev/null || true
  )

  if [[ -n $conflict_msg ]]; then
    c_warn "端口冲突: ${conflict_msg}"
    return 1
  fi
  return 0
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
  local def_port="$1" need_l4="$2" ignore_tag="${3:-}"
  while true; do
    ask_c "监听端口 (1-65535，0 取消)" "$def_port" || return 1
    if ! validate_port "$REPLY"; then
      c_warn "端口无效，请输入 1-65535 之间的整数。"
      continue
    fi
    WIZ_PORT="$REPLY"
    if ! check_port_conflict "$WIZ_PORT" "$need_l4" "$ignore_tag"; then
      confirm "仍坚持使用端口 ${WIZ_PORT}？" || continue
    fi
    return 0
  done
}

build_vless_inbound() {
  local tag="$1" port="$2" uuid="$3" flow="$4" dec="$5" net="$6" sec="$7" \
        x_path="$8" x_alpn_csv="$9" r_target="${10}" r_sni="${11}" r_priv="${12}" r_sid="${13}" \
        cert="${14}" key="${15}" t_sni="${16}"
  jq -n \
    --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" --arg flow "$flow" \
    --arg dec "$dec" --arg net "$net" --arg sec "$sec" \
    --arg x_path "$x_path" --arg x_alpn "$x_alpn_csv" \
    --arg r_target "$r_target" --arg r_sni "$r_sni" --arg r_priv "$r_priv" --arg r_sid "$r_sid" \
    --arg cert "$cert" --arg key "$key" --arg t_sni "$t_sni" \
    '
    ($x_alpn | split(",") | map(select(length > 0))) as $alpn_arr |
    {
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
        + (if $net == "xhttp" then {
            xhttpSettings: {path: $x_path, mode: "auto"}
          } else {} end)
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
              + (if ($alpn_arr | length) > 0 then {alpn: $alpn_arr} else {} end)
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
      settings: {
        version: 2,
        users: [{auth: $auth}]
      },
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
  local inb_json="$1" client_enc="$2" reality_pbk="$3" cert_mode="$4" host_ov="$5" remark="$6"
  local tag
  tag=$(jq -r '.tag' <<<"$inb_json")
  local new_cfg new_state
  new_cfg=$(jq --argjson inb "$inb_json" '.inbounds = ((.inbounds // []) + [$inb])' "$XRAY_CONFIG")
  new_state=$(jq \
    --arg t "$tag" --arg ce "$client_enc" --arg pbk "$reality_pbk" \
    --arg cm "$cert_mode" --arg ho "$host_ov" --arg rm "$remark" \
    '.meta[$t] = {
      client_enc: $ce,
      reality_pbk: $pbk,
      cert_mode: $cm,
      host: $ho,
      remark: $rm
    }' "$XRAY_STATE")
  commit_tx "$new_cfg" "$new_state"
}

find_inbound_record() {
  local tag="$1" inb=""
  inb=$(jq -c --arg t "$tag" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" 2>/dev/null || true)
  if [[ -n $inb ]]; then
    printf 'active\t%s' "$inb"
    return 0
  fi
  inb=$(jq -c --arg t "$tag" '.disabled[]? | select(.tag == $t)' "$XRAY_STATE" 2>/dev/null || true)
  if [[ -n $inb ]]; then
    printf 'disabled\t%s' "$inb"
    return 0
  fi
  return 1
}

format_share_link_for_host() {
  local inb="$1" meta="$2" host="$3" user_idx="$4"
  local proto port tag remark label
  proto=$(jq -r '.protocol' <<<"$inb")
  port=$(jq -r '.port' <<<"$inb")
  tag=$(jq -r '.tag' <<<"$inb")
  remark=$(jq -r '.remark // ""' <<<"$meta")
  label="${remark:-$tag}"

  local hp
  hp=$(format_host_port "$host" "$port")

  case "$proto" in
    vless)
      local net sec dec c_enc q=""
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
        local x_mode x_path x_extra
        x_mode=$(jq -r '.streamSettings.xhttpSettings.mode // "auto"' <<<"$inb")
        x_path=$(jq -r '.streamSettings.xhttpSettings.path // "/"' <<<"$inb")
        x_extra=$(jq -c '.streamSettings.xhttpSettings.extra // empty' <<<"$inb")
        q+="&mode=$(url_encode "$x_mode")&path=$(url_encode "$x_path")"
        [[ -n $x_extra ]] && q+="&extra=$(url_encode "$x_extra")"
      fi

      local uuid flow email u_label
      uuid=$(jq -r --argjson i "$user_idx" '.settings.clients[$i].id // ""' <<<"$inb")
      flow=$(jq -r --argjson i "$user_idx" '.settings.clients[$i].flow // ""' <<<"$inb")
      email=$(jq -r --argjson i "$user_idx" '.settings.clients[$i].email // ""' <<<"$inb")
      [[ -n $flow ]] && q+="&flow=$(url_encode "$flow")"
      u_label="$label"
      [[ -n $email ]] && u_label="${label}-${email}"
      printf 'vless://%s@%s?%s#%s' "$uuid" "$hp" "$q" "$(url_encode "$u_label")"
      ;;
    hysteria)
      local auth h_sni cert_path c_mode insec=""
      auth=$(jq -r --argjson i "$user_idx" '.settings.users[$i].auth // ""' <<<"$inb")
      h_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
      cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")
      c_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
      if [[ $c_mode == "self" ]] || is_self_signed_cert "$cert_path"; then
        insec="&insecure=1"
      fi
      local link="hy2://$(url_encode "$auth")@${hp}?alpn=h3"
      [[ -n $h_sni ]] && link+="&sni=$(url_encode "$h_sni")"
      link+="${insec}#$(url_encode "$label")"
      printf '%s' "$link"
      ;;
    socks)
      local auth_m u p b64
      auth_m=$(jq -r '.settings.auth // "noauth"' <<<"$inb")
      if [[ $auth_m == "noauth" ]]; then
        printf 'socks://%s#%s' "$hp" "$(url_encode "$label")"
      else
        u=$(jq -r --argjson i "$user_idx" '.settings.accounts[$i].user // ""' <<<"$inb")
        p=$(jq -r --argjson i "$user_idx" '.settings.accounts[$i].pass // ""' <<<"$inb")
        b64=$(printf '%s:%s' "$u" "$p" | base64 | tr -d '\n')
        printf 'socks://%s@%s#%s' "$b64" "$hp" "$(url_encode "${label}-${u}")"
      fi
      ;;
  esac
}

print_inbound_delivery() {
  local tag="$1" rec="" state_flag="" inb="" meta=""
  rec=$(find_inbound_record "$tag") || { c_warn "未找到节点: ${tag}"; return 1; }
  state_flag="${rec%%$'\t'*}"
  inb="${rec#*$'\t'}"
  meta=$(jq -c --arg t "$tag" '.meta[$t] // {}' "$XRAY_STATE" 2>/dev/null || echo "{}")

  local proto port listen net sec l4_need remark host_ov cert_mode cert_path dec
  proto=$(jq -r '.protocol' <<<"$inb")
  port=$(jq -r '.port' <<<"$inb")
  listen=$(jq -r '.listen // "0.0.0.0"' <<<"$inb")
  net=$(jq -r '.streamSettings.network // "raw"' <<<"$inb")
  sec=$(jq -r '.streamSettings.security // "none"' <<<"$inb")
  dec=$(jq -r '.settings.decryption // "none"' <<<"$inb")
  l4_need=$(get_inbound_l4_needs "$inb")
  remark=$(jq -r '.remark // ""' <<<"$meta")
  host_ov=$(jq -r '.host // ""' <<<"$meta")
  cert_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
  cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")

  local stack_desc="${proto^^}"
  if [[ $proto == "vless" ]]; then
    stack_desc="VLESS + ${net^^} + ${sec^^}"
    [[ $dec != "none" ]] && stack_desc+=" + ENC(xorpub)"
    local flow0
    flow0=$(jq -r '.settings.clients[0].flow // ""' <<<"$inb")
    [[ -n $flow0 ]] && stack_desc+=" + Vision"
  elif [[ $proto == "hysteria" ]]; then
    stack_desc="Hysteria 2 (QUIC/TLS)"
  fi

  title "节点交付摘要 [${tag}]"
  ui_kv "状态" "$([[ $state_flag == active ]] && echo "已启用" || echo "已停用 (未加载)")"
  [[ -n $remark ]] && ui_kv "备注" "$remark"
  ui_kv "协议栈" "$stack_desc"
  ui_kv "监听" "${listen}:${port} (${l4_need^^})"
  [[ -n $cert_mode ]] && ui_kv "证书模式" "$cert_mode"
  printf '  %s\n' "$RULE"

  if [[ $dec != "none" ]]; then
    c_info "已启用 VLESS Encryption；分享链接中已对长参数 encryption 执行 URL 百分号编码。"
  fi
  if [[ $cert_mode == "self" ]] || { [[ -n $cert_path ]] && is_self_signed_cert "$cert_path"; }; then
    c_warn "当前使用自签名证书，分享链接已自动附带 insecure 标记；请勿在不可信环境忽略中间人风险。"
  fi
  if [[ $listen != "127.0.0.1" ]]; then
    c_tip "防火墙请确认放行端口: $(fmt_l4_label "$l4_need" "$port")"
  fi

  local -a hosts=()
  if [[ $listen == "127.0.0.1" ]]; then
    hosts=("127.0.0.1")
  elif [[ -n $host_ov ]]; then
    hosts=("$host_ov")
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

  local u_cnt=1
  case "$proto" in
    vless)    u_cnt=$(jq -r '(.settings.clients // []) | length' <<<"$inb") ;;
    hysteria) u_cnt=$(jq -r '(.settings.users // []) | length' <<<"$inb") ;;
    socks)
      [[ $(jq -r '.settings.auth // "noauth"' <<<"$inb") == "password" ]] \
        && u_cnt=$(jq -r '(.settings.accounts // []) | length' <<<"$inb") || u_cnt=1
      ;;
  esac

  local h ui=0
  for h in "${hosts[@]}"; do
    local tag_ip="连接"
    is_ipv4 "$h" && tag_ip="IPv4"
    is_ipv6 "$h" && tag_ip="IPv6"
    echo
    printf '  %s%s 分享链接 (%s):%s\n' "$B" "$tag_ip" "$h" "$N"
    for ((ui = 0; ui < u_cnt; ui++)); do
      printf '  %s[%d]%s %s\n' "$D" $((ui + 1)) "$N" "$(format_share_link_for_host "$inb" "$meta" "$h" "$ui")"
    done
  done
  echo
}

# ───────── [Sec 10] ≤2 层极简交互菜单与向导 ─────────
prompt_reality_params() {
  ask_c "伪装目标站 (target，默认自动补 :443，0 返回)" "www.apple.com:443" || return 2
  local target="$REPLY"
  [[ $target == *:* ]] || target="${target}:443"
  ask_c "SNI 域名 (serverNames，0 返回)" "${target%%:*}" || return 2
  local sni="$REPLY"
  local pair=""
  pair=$(gen_reality_keypair) || return 1
  WIZ_R_TARGET="$target"
  WIZ_R_SNI="$sni"
  WIZ_R_PRIV="${pair%%$'\t'*}"
  WIZ_R_PBK="${pair#*$'\t'}"
  WIZ_R_SID=$(gen_hex 4)
}

prompt_xhttp_path() {
  ask_c "XHTTP 路径 (path，0 返回)" "/$(gen_hex 4)" || return 2
  WIZ_X_PATH="$REPLY"
  [[ $WIZ_X_PATH == /* ]] || WIZ_X_PATH="/${WIZ_X_PATH}"
}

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
    c_warn "尚未安装 Xray-core 内核，请先从 [5] 内核与配置 完成安装。"
    pause
    return 0
  }
  ensure_base_files

  local preset=""
  while true; do
    title "新建节点向导"
    printf '  %s[1]%s VLESS + RAW + REALITY + Vision   %s(主力直连/免证)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s[2]%s VLESS + RAW + VLESS-ENC + Vision %s(抗量子/免域名)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s[3]%s VLESS + RAW + TLS + Vision       %s(经典直连/需证)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s[4]%s VLESS + XHTTP + TLS (H2 / H3)    %s(CDN 或 HTTP/3)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s[5]%s VLESS + XHTTP + REALITY          %s(拟态 HTTP/2)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s[6]%s VLESS + XHTTP + VLESS-ENC        %s(纯 ENC HTTP)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s[7]%s Hysteria 2 (QUIC/TLS)            %s(高丢包 UDP)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s[8]%s Socks5 (本地/密码公网)           %s(基础隧道)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s\n' "$RULE"
    printf '  %s[0]%s 返回\n' "$D" "$N"
    prompt_key "请选择 [0-8]" || return 0
    preset="$REPLY"
    case "$preset" in
      0) return 0 ;;
      1 | 2 | 3 | 4 | 5 | 6 | 7 | 8) break ;;
      *) c_warn "无效选项，请输入 0-8。"; sleep_frac 0.3 ;;
    esac
  done

  local inb_json="" tag="" uuid="" pair="" dec="none" c_enc="" r_pbk="" c_mode="" remark=""
  local WIZ_R_TARGET="" WIZ_R_SNI="" WIZ_R_PRIV="" WIZ_R_PBK="" WIZ_R_SID="" WIZ_X_PATH=""
  local rc=0
  case "$preset" in
    1) # VLESS + RAW + REALITY + Vision
      choose_port 443 tcp || return 0
      prompt_reality_params || { rc=$?; ((rc == 1)) && pause; return $rc; }
      r_pbk="$WIZ_R_PBK"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "xtls-rprx-vision" "none" \
        "raw" "reality" "" "" "$WIZ_R_TARGET" "$WIZ_R_SNI" "$WIZ_R_PRIV" "$WIZ_R_SID" "" "" "")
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
    3) # VLESS + RAW + TLS + Vision
      choose_port 443 tcp || return 0
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "xtls-rprx-vision" "none" \
        "raw" "tls" "" "" "" "" "" "" "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI")
      ;;
    4) # VLESS + XHTTP + TLS (H2 TCP / H3 UDP, optional ENC)
      local alpn_csv="" l4_need=""
      while true; do
        echo
        printf '  %s[1]%s HTTP/2 (TCP, 兼容 CDN)\n' "$C" "$N"
        printf '  %s[2]%s HTTP/3 (UDP/QUIC 直连)\n' "$C" "$N"
        printf '  %s[0]%s 返回\n' "$D" "$N"
        prompt_key "选择 ALPN 传输模式 [0-2]" || return 0
        case "$REPLY" in
          0) return 0 ;;
          1) alpn_csv="h2"; l4_need="tcp"; break ;;
          2) alpn_csv="h3"; l4_need="udp"; break ;;
          *) c_warn "无效选项，请输入 0-2。" ;;
        esac
      done
      choose_port 443 "$l4_need" || return 0
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      prompt_xhttp_path || return 0
      if [[ $l4_need == "tcp" ]] && confirm "是否叠加 VLESS-ENC (仅用于 CDN 边缘解密隔离)？"; then
        pair=$(gen_vlessenc_xorpub_pair) || { pause; return 1; }
        dec="${pair%%$'\t'*}"
        c_enc="${pair#*$'\t'}"
      fi
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      # XHTTP 严格禁止 xtls-rprx-vision (flow 为空)
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "" "$dec" \
        "xhttp" "tls" "$WIZ_X_PATH" "$alpn_csv" "" "" "" "" "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI")
      ;;
    5) # VLESS + XHTTP + REALITY
      choose_port 443 tcp || return 0
      prompt_reality_params || { rc=$?; ((rc == 1)) && pause; return $rc; }
      prompt_xhttp_path || return 0
      r_pbk="$WIZ_R_PBK"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "" "none" \
        "xhttp" "reality" "$WIZ_X_PATH" "" "$WIZ_R_TARGET" "$WIZ_R_SNI" "$WIZ_R_PRIV" "$WIZ_R_SID" "" "" "")
      ;;
    6) # VLESS + XHTTP + ENC
      choose_port 8080 tcp || return 0
      prompt_xhttp_path || return 0
      pair=$(gen_vlessenc_xorpub_pair) || { pause; return 1; }
      dec="${pair%%$'\t'*}"
      c_enc="${pair#*$'\t'}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "" "$dec" \
        "xhttp" "none" "$WIZ_X_PATH" "" "" "" "" "" "" "" "")
      ;;
    7) # Hysteria 2
      local cur_v=""
      cur_v=$(get_local_version)
      if [[ $cur_v =~ ^[0-9] ]] && ! ver_ge "$cur_v" "26.0.0"; then
        c_warn "当前 Xray-core v${cur_v} 可能尚未内置原生 hysteria 入站（建议 >= v26.x），后续将通过 -test 实测验证。"
      fi
      choose_port 8443 udp || return 0
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      local h_auth
      h_auth=$(gen_pass 20)
      tag=$(alloc_unique_tag "hy2" "$WIZ_PORT")
      inb_json=$(build_hysteria_inbound "$tag" "$WIZ_PORT" "$h_auth" "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI")
      ;;
    8) # Socks5
      choose_port 1080 tcp || return 0
      local s_listen="127.0.0.1" s_auth="noauth" s_user="" s_pass=""
      if confirm "是否允许公网访问 (0.0.0.0)？否仅监听 127.0.0.1"; then
        s_listen="0.0.0.0"
        s_auth="password"
        ask "Socks5 用户名" "user_$(gen_hex 2)" || return 0
        s_user="$REPLY"
        ask "Socks5 密码" "$(gen_pass 16)" || return 0
        s_pass="$REPLY"
      fi
      tag=$(alloc_unique_tag "socks" "$WIZ_PORT")
      inb_json=$(build_socks_inbound "$tag" "$s_listen" "$WIZ_PORT" "$s_auth" "$s_user" "$s_pass")
      ;;
  esac

  ask "节点备注（可选，直接回车跳过）" "" || true
  remark="$REPLY"
  if commit_new_inbound "$inb_json" "$c_enc" "$r_pbk" "$c_mode" "" "$remark"; then
    print_inbound_delivery "$tag"
  fi
  pause
}

node_edit_users_inline() {
  local tag="$1" state_flag="$2" inb="$3"
  local proto op="" new_inb=""
  proto=$(jq -r '.protocol' <<<"$inb")
  while true; do
    echo
    printf '  %s[1]%s 新增用户\n' "$C" "$N"
    printf '  %s[2]%s 删除用户\n' "$R" "$N"
    printf '  %s[0]%s 返回\n' "$D" "$N"
    prompt_key "请选择 [0-2]" || return 2
    op="$REPLY"
    case "$op" in
      0) return 2 ;;
      1 | 2) break ;;
      *) c_warn "无效选项，请输入 0-2。" ;;
    esac
  done
  case "$op" in
    1)
      ask "用户标识 / 备注名（可选）" "" || return 2
      local u_label="$REPLY"
      case "$proto" in
        vless)
          local u_id flow0
          u_id=$(gen_uuid)
          flow0=$(jq -r '.settings.clients[0].flow // ""' <<<"$inb")
          new_inb=$(jq --arg id "$u_id" --arg fl "$flow0" --arg em "$u_label" '
            .settings.clients += [({id: $id} + (if $fl != "" then {flow: $fl} else {} end) + (if $em != "" then {email: $em} else {} end))]
          ' <<<"$inb")
          ;;
        hysteria)
          local h_pw
          h_pw=$(gen_pass 20)
          new_inb=$(jq --arg pw "$h_pw" --arg em "$u_label" '
            .settings.users += [({auth: $pw} + (if $em != "" then {email: $em} else {} end))]
          ' <<<"$inb")
          ;;
        socks)
          if [[ $(jq -r '.settings.auth // "noauth"' <<<"$inb") != "password" ]]; then
            c_warn "当前 Socks5 为 noauth 模式，不支持多账号；如需密码认证请删除重建。"
            return 1
          fi
          ask_c "输入新用户名 (0 返回)" || return 2
          local su="$REPLY"
          ask "输入密码" "$(gen_pass 16)" || return 2
          new_inb=$(jq --arg u "$su" --arg p "$REPLY" '.settings.accounts += [{user: $u, pass: $p}]' <<<"$inb")
          ;;
      esac
      ;;
    2)
      local cnt=0
      case "$proto" in
        vless)    cnt=$(jq -r '.settings.clients | length' <<<"$inb") ;;
        hysteria) cnt=$(jq -r '.settings.users | length' <<<"$inb") ;;
        socks)    cnt=$(jq -r '(.settings.accounts // []) | length' <<<"$inb") ;;
      esac
      if ((cnt <= 1)); then
        c_warn "至少需保留 1 个用户，不可清空。"
        return 1
      fi
      ask_c "输入要删除的用户序号 (1-${cnt}，0 返回)" || return 2
      local idx="$REPLY"
      [[ $idx =~ ^[0-9]+$ ]] && ((idx >= 1 && idx <= cnt)) || { c_warn "序号无效。"; return 1; }
      local z=$((idx - 1))
      case "$proto" in
        vless)    new_inb=$(jq --argjson i "$z" 'del(.settings.clients[$i])' <<<"$inb") ;;
        hysteria) new_inb=$(jq --argjson i "$z" 'del(.settings.users[$i])' <<<"$inb") ;;
        socks)    new_inb=$(jq --argjson i "$z" 'del(.settings.accounts[$i])' <<<"$inb") ;;
      esac
      ;;
  esac

  [[ -n $new_inb ]] || return 1
  if [[ $state_flag == "active" ]]; then
    local new_cfg
    new_cfg=$(jq --arg t "$tag" --argjson ni "$new_inb" '.inbounds |= map(if .tag == $t then $ni else . end)' "$XRAY_CONFIG")
    commit_tx "$new_cfg" "" || return 1
  else
    local new_state
    new_state=$(jq --arg t "$tag" --argjson ni "$new_inb" '.disabled |= map(if .tag == $t then $ni else . end)' "$XRAY_STATE")
    commit_state_only "$new_state" || return 1
  fi
}

manage_nodes_menu() {
  ensure_base_files
  while true; do
    title "节点管理 (最多 2 层交互)"
    local -a tags=()
    local idx=1 st tag proto port net sec rm
    while IFS=$'\x1f' read -r st tag proto port net sec rm; do
      [[ -n $tag ]] || continue
      tags+=("$tag")
      local mark="${G}${CH_ON} 启用${N}"
      [[ $st == "disabled" ]] && mark="${D}${CH_OFF} 停用${N}"
      local desc="${proto^^}:${port}"
      [[ $proto == "vless" ]] && desc="VLESS/${net^^}/${sec^^} :${port}"
      [[ -n $rm ]] && desc+=" (${rm})"
      printf '  %s[%d]%s %-14s %b  %s\n' "$C" "$idx" "$N" "$tag" "$mark" "$desc"
      ((idx++))
    done < <(
      jq -r --slurpfile st "$XRAY_STATE" '
        (.inbounds // [])[] |
        "active\u001f\(.tag)\u001f\(.protocol)\u001f\(.port)\u001f\(.streamSettings.network // "raw")\u001f\(.streamSettings.security // "none")\u001f\($st[0].meta[.tag].remark // "")"
      ' "$XRAY_CONFIG" 2>/dev/null
      jq -r '
        . as $root | (.disabled // [])[] |
        "disabled\u001f\(.tag)\u001f\(.protocol)\u001f\(.port)\u001f\(.streamSettings.network // "raw")\u001f\(.streamSettings.security // "none")\u001f\($root.meta[.tag].remark // "")"
      ' "$XRAY_STATE" 2>/dev/null
    )

    if ((${#tags[@]} == 0)); then
      c_info "当前暂无任何节点，请先通过 [1] 新建节点。"
      pause
      return 0
    fi

    echo
    ask_c "输入节点序号 [1-${#tags[@]}] (0 返回)" || return 0
    [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= ${#tags[@]})) || { c_warn "序号无效，请输入 1-${#tags[@]} 或 0。"; pause; continue; }

    local sel_tag="${tags[$((REPLY - 1))]}"
    while true; do
      local rec inb
      rec=$(find_inbound_record "$sel_tag") || break
      st="${rec%%$'\t'*}"
      inb="${rec#*$'\t'}"

      # 原地操作直接内联执行（严守 <=2 层菜单，且修改仅限启停/改端口/增删用户/改备注地址）
      print_inbound_delivery "$sel_tag"
      printf '  %s\n' "$RULE"
      printf '  %s[1]%s %s\n' "$C" "$N" "$([[ $st == active ]] && echo "停用节点" || echo "启用节点")"
      printf '  %s[2]%s 修改监听端口\n' "$C" "$N"
      printf '  %s[3]%s 增删节点用户\n' "$C" "$N"
      printf '  %s[4]%s 修改备注与交付地址\n' "$C" "$N"
      printf '  %s[5]%s 查看完整 JSON 配置\n' "$C" "$N"
      printf '  %s[6]%s 删除节点\n' "$R" "$N"
      printf '  %s\n' "$RULE"
      printf '  %s[0]%s 返回\n' "$D" "$N"
      echo
      c_info "协议/传输/安全层/证书类型如需变更，请删除后通过向导重建。"
      prompt_key "请选择 [0-6]" || break

      case "$REPLY" in
        0) break ;;
        1) # 启停切换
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
              confirm "仍强制启用该节点？" || continue
            fi
            local new_cfg new_state
            new_cfg=$(jq --argjson inb "$inb" '.inbounds = ((.inbounds // []) + [$inb])' "$XRAY_CONFIG")
            new_state=$(jq --arg t "$sel_tag" '.disabled |= map(select(.tag != $t))' "$XRAY_STATE")
            commit_tx "$new_cfg" "$new_state" || true
          fi
          pause
          ;;
        2) # 改端口
          local need_l4 old_p
          need_l4=$(get_inbound_l4_needs "$inb")
          old_p=$(jq -r '.port' <<<"$inb")
          choose_port "$old_p" "$need_l4" "$sel_tag" || continue
          if [[ $st == "active" ]]; then
            local new_cfg
            new_cfg=$(jq --arg t "$sel_tag" --argjson p "$WIZ_PORT" '.inbounds |= map(if .tag == $t then .port = $p else . end)' "$XRAY_CONFIG")
            commit_tx "$new_cfg" "" && c_tip "防火墙请同步放行: $(fmt_l4_label "$need_l4" "$WIZ_PORT")"
          else
            local new_state
            new_state=$(jq --arg t "$sel_tag" --argjson p "$WIZ_PORT" '.disabled |= map(if .tag == $t then .port = $p else . end)' "$XRAY_STATE")
            commit_state_only "$new_state" || true
          fi
          pause
          ;;
        3) # 增删用户
          local u_rc=0
          node_edit_users_inline "$sel_tag" "$st" "$inb" || u_rc=$?
          ((u_rc != 2)) && pause
          ;;
        4) # 改备注/自定义地址（仅写 state.json，不重启在线服务）
          local cur_rm cur_ho
          cur_rm=$(jq -r --arg t "$sel_tag" '.meta[$t].remark // ""' "$XRAY_STATE")
          cur_ho=$(jq -r --arg t "$sel_tag" '.meta[$t].host // ""' "$XRAY_STATE")
          ask "节点备注（留空清除）" "$cur_rm" || continue
          local new_rm="$REPLY"
          ask "自定义交付域名/IP（留空则自动双栈探测）" "$cur_ho" || continue
          local new_ho="$REPLY"
          local new_state
          new_state=$(jq --arg t "$sel_tag" --arg rm "$new_rm" --arg ho "$new_ho" '
            .meta[$t] = ((.meta[$t] // {}) + {remark: $rm, host: $ho})
          ' "$XRAY_STATE")
          commit_state_only "$new_state" || true
          pause
          ;;
        5) # 查看 JSON
          echo
          jq '.' <<<"$inb"
          pause
          ;;
        6) # 删除节点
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
        *) c_warn "无效选项，请输入 0-6。"; sleep_frac 0.3 ;;
      esac
    done
  done
}

cert_manage_menu() {
  while true; do
    title "证书管理"
    list_managed_certs
    echo
    printf '  %s[1]%s acme.sh HTTP-01 自动申请\n' "$C" "$N"
    printf '  %s[2]%s 导入已有证书与私钥\n' "$C" "$N"
    printf '  %s[3]%s 一键生成自签名证书\n' "$C" "$N"
    printf '  %s[4]%s 手动触发 ACME 全部续期\n' "$C" "$N"
    printf '  %s[5]%s 删除未引用证书\n' "$R" "$N"
    printf '  %s\n' "$RULE"
    printf '  %s[0]%s 返回\n' "$D" "$N"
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
        ask_c "输入要删除的托管证书目录名（如 example.com，0 返回）" || continue
        local target="${CERT_DIR}/$(basename "$REPLY")"
        [[ -d $target ]] || { c_warn "未找到证书目录: ${target}"; pause; continue; }
        local refs=0
        refs=$(count_cert_refs "${target}/fullchain.pem")
        if ((refs > 0)); then
          c_danger "该证书仍被 ${refs} 个节点（含停用）引用，禁止直接删除！请先删除对应节点。"
          pause
          continue
        fi
        confirm "确认删除证书目录 ${target}？" && rm -rf -- "$target" && c_tip "已删除证书。"
        pause
        ;;
      *) c_warn "无效选项，请输入 0-5。"; sleep_frac 0.3 ;;
    esac
  done
}

service_logs_menu() {
  while true; do
    title "服务与日志"
    ui_kv "运行状态" "$(fmt_status)"
    ui_kv "服务单元" "$SERVICE_PATH"
    ui_kv "错误日志" "$ERROR_LOG"
    printf '  %s\n' "$RULE"
    printf '  %s[1]%s 启动服务\n' "$C" "$N"
    printf '  %s[2]%s 重启服务\n' "$C" "$N"
    printf '  %s[3]%s 停止服务\n' "$C" "$N"
    printf '  %s[4]%s 切换开机自启\n' "$C" "$N"
    printf '  %s[5]%s 查看最近 40 行错误日志\n' "$C" "$N"
    printf '  %s\n' "$RULE"
    printf '  %s[0]%s 返回\n' "$D" "$N"
    prompt_key "请选择 [0-5]" || return 0
    case "$REPLY" in
      0) return 0 ;;
      1)
        [[ -x $XRAY_BIN ]] || { c_warn "尚未安装内核。"; pause; continue; }
        install_service_unit
        svc_ctl start && c_tip "服务已启动。" || c_danger "启动失败，请查看日志。"
        pause
        ;;
      2) svc_ctl restart && c_tip "服务已重启。" || c_danger "重启失败，请查看日志。"; pause ;;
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
        if [[ -s $ERROR_LOG ]]; then
          tail -n 40 "$ERROR_LOG"
        else
          c_info "日志文件为空或尚未生成。"
        fi
        pause
        ;;
      *) c_warn "无效选项，请输入 0-5。"; sleep_frac 0.3 ;;
    esac
  done
}

core_config_menu() {
  while true; do
    title "内核与配置"
    ui_kv "内核版本" "$(get_local_version)"
    ui_kv "配置文件" "$XRAY_CONFIG"
    ui_kv "状态侧车" "$XRAY_STATE"
    printf '  %s\n' "$RULE"
    printf '  %s[1]%s 安装 / 升级 Xray-core\n' "$C" "$N"
    printf '  %s[2]%s 校验配置文件 (xray run -test)\n' "$C" "$N"
    printf '  %s[3]%s 从快照回滚配置\n' "$C" "$N"
    printf '  %s[4]%s 彻底卸载面板与 Xray\n' "$R" "$N"
    printf '  %s\n' "$RULE"
    printf '  %s[0]%s 返回\n' "$D" "$N"
    prompt_key "请选择 [0-4]" || return 0
    case "$REPLY" in
      0) return 0 ;;
      1) deploy_or_upgrade_xray ;;
      2)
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
      3)
        local snaps=() i
        mapfile -t snaps < <(ls -1dt "${BACKUP_DIR}"/snap_* 2>/dev/null || true)
        if ((${#snaps[@]} == 0)); then
          c_info "暂无可用备份快照。"
          pause
          continue
        fi
        for ((i = 0; i < ${#snaps[@]}; i++)); do
          printf '  %s[%d]%s %s\n' "$C" $((i + 1)) "$N" "$(basename "${snaps[$i]}")"
        done
        ask_c "选择回滚快照序号 (0 返回)" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= ${#snaps[@]})) || { c_warn "序号无效。"; pause; continue; }
        local s="${snaps[$((REPLY - 1))]}"
        [[ -f ${s}/config.json ]] || { c_danger "快照缺少 config.json。"; pause; continue; }
        local s_cfg s_st
        s_cfg=$(cat "${s}/config.json")
        s_st=""
        [[ -f ${s}/state.json ]] && s_st=$(cat "${s}/state.json")
        commit_tx "$s_cfg" "$s_st" || true
        pause
        ;;
      4)
        c_danger "此操作将停止服务并删除 Xray 二进制、配置、证书、日志与 ${SCRIPT_LINK}！"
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
      *) c_warn "无效选项，请输入 0-4。"; sleep_frac 0.3 ;;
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
    local act_cnt dis_cnt
    act_cnt=$(active_inbound_count)
    dis_cnt=$(disabled_inbound_count)
    header
    ui_kv "系统" "${OS_SHORT} · ${ARCH_LABEL}"
    ui_kv "内核" "$(get_local_version)"
    ui_kv "服务" "$(fmt_status)"
    ui_kv "节点" "${act_cnt} 启用 / ${dis_cnt} 停用"
    printf '  %s\n' "$RULE"
    printf '  %s[1]%s 新建节点\n' "$C" "$N"
    printf '  %s[2]%s 节点管理  %s(查看 / 启停 / 修改 / 导出 / 删除)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s[3]%s 证书管理  %s(ACME / 导入 / 自签)%s\n' "$C" "$N" "$D" "$N"
    printf '  %s[4]%s 服务与日志\n' "$C" "$N"
    printf '  %s[5]%s 内核与配置\n' "$C" "$N"
    printf '  %s\n' "$RULE"
    printf '  %s[0]%s 退出\n' "$D" "$N"
    prompt_key "请选择 [0-5]" || break
    case "$REPLY" in
      1) wizard_add_node ;;
      2) manage_nodes_menu ;;
      3) cert_manage_menu ;;
      4) service_logs_menu ;;
      5) core_config_menu ;;
      0)
        echo
        c_info "已退出面板，后续随时输入 xm 重新进入。"
        echo
        break
        ;;
      *) c_warn "无效选项，请输入 0-5。"; sleep_frac 0.3 ;;
    esac
  done
}

main "$@"
