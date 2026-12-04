#!/bin/sh
# Xray-core 极简纯交互式管理脚本 (/usr/local/bin/xm)
# 兼容: Debian / Ubuntu / RHEL (systemd) · Alpine (OpenRC) · amd64 / arm64
# 协议: VLESS (RAW/REALITY/ENC/REALITY+ENC, XHTTP/TLS H2/H3) · Hysteria2 · Socks5

# ───────── [Sec 0] POSIX sh 自举头 ─────────
for _p in /usr/local/sbin /usr/sbin /sbin /usr/local/bin /usr/bin /bin; do
  case ":${PATH:-}:" in *":${_p}:"*) ;; *) PATH="${PATH:+${PATH}:}${_p}" ;; esac
done
unset _p; export PATH
if [ -z "${BASH_VERSION:-}" ]; then
  case "${0##*/}" in sh|dash|ash|busybox|"") false ;; *) [ -f "$0" ] && [ -r "$0" ] ;; esac || {
    printf '  [危险] 请通过 bash <(curl -fsSL ...) 或保存脚本为文件后执行。\n' >&2; exit 1
  }
  command -v bash >/dev/null 2>&1 && exec bash "$0" "$@"
  [ "$(id -u)" -ne 0 ] && { printf '  [危险] 请使用 root 权限运行本脚本（如 sudo -i 后再执行）。\n' >&2; exit 1; }
  if command -v apk >/dev/null 2>&1; then
    printf '  [信息] 检测到系统缺少 bash，正在通过 apk 引导安装…\n'
    apk_err=$(apk add --no-cache bash 2>&1) || {
      printf '  [危险] bash 安装失败，请检查 Alpine 软件源配置。\n' >&2
      printf '%s\n' "$apk_err" >&2
      exit 1
    }
    exec bash "$0" "$@"
  fi
  printf '  [危险] 未检测到 bash，请先手动安装 bash 后重试。\n' >&2; exit 1
fi
set +o posix 2>/dev/null || true
set -uo pipefail
if [[ -z ${BASH_SOURCE[0]:-} ]]; then
  printf '  [危险] 不支持通过管道 (curl | bash) 执行；请使用 bash <(curl -fsSL ...) 或保存脚本为文件后执行。\n' >&2
  exit 1
fi
umask 077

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
LOCK_DIR_FALLBACK=""
LOCK_DIR_OWNED=0
LAST_CREATED_CERT_DIR=""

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
IS_UTF8=0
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
    IS_UTF8=1
    CH_ON="●"
    CH_OFF="○"
  else
    IS_UTF8=0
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

ui_section() { printf '\n  %s\n' "$1"; }

ui_kv() {
  local key="$1" val="$2"
  local ascii_only="${key//[^ -~]/}"
  local ascii_len=${#ascii_only} wide_cnt=0 disp_w=0 pad=0
  if ((IS_UTF8)); then
    local chars=${#key}
    wide_cnt=$((chars - ascii_len))
    ((wide_cnt < 0)) && wide_cnt=0
  else
    local LC_ALL=C
    local bytes=${#key}
    wide_cnt=$(((bytes - ascii_len) / 3))
  fi
  disp_w=$((ascii_len + wide_cnt * 2))
  pad=$((9 - disp_w))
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
        while IFS= read -rsn1 -t 0.05 ch 2>/dev/null; do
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
  while true; do
    read_key || return 1
    [[ -z $REPLY || $REPLY == "ENTER" ]] && continue
    [[ $REPLY == "ESC" ]] && REPLY="0"
    printf '%s\n' "$REPLY"
    return 0
  done
}

# 编号即时选择：单字符可唯一确定时（含 <=9 项及无歧义前缀）无需回车
prompt_index() {
  local label="$1" max="$2" buf="" ch=""
  printf '\n  %s: ' "$label"
  while true; do
    read_key || { echo; return 1; }
    ch="$REPLY"
    if [[ $ch == "ESC" ]]; then
      local _i
      for ((_i = 0; _i < ${#buf}; _i++)); do printf '\b \b'; done
      printf '0\n'
      REPLY="0"
      return 0
    fi
    if [[ -z $buf ]]; then
      if [[ $ch == "0" ]]; then
        printf '0\n'
        REPLY="0"
        return 0
      elif [[ $ch =~ ^[1-9]$ ]] && ((10#$ch <= max)); then
        buf="$ch"
        printf '%s' "$ch"
        if ((10#$buf * 10 > max)); then
          printf '\n'
          REPLY="$buf"
          return 0
        fi
      fi
    else
      if [[ $ch == "ENTER" ]]; then
        printf '\n'
        REPLY="$buf"
        return 0
      elif [[ $ch == $'\x7f' || $ch == $'\b' ]]; then
        buf="${buf%?}"
        printf '\b \b'
      elif [[ $ch =~ ^[0-9]$ ]] && ((10#"${buf}${ch}" <= max)); then
        buf="${buf}${ch}"
        printf '%s' "$ch"
        if ((10#$buf * 10 > max)); then
          printf '\n'
          REPLY="$buf"
          return 0
        fi
      fi
    fi
  done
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
  read_key || { echo; return 1; }
  ans="$REPLY"
  if [[ $ans == [Yy] ]]; then
    printf '%s\n' "$ans"
    return 0
  fi
  printf 'n\n'
  return 1
}

# ───────── [Sec 3] 并发锁、临时目录清理与 OS/Arch 探测 ─────────
normalize_gh_proxy() {
  local p="${GH_PROXY:-}"
  p="${p#"${p%%[![:space:]]*}"}"
  p="${p%"${p##*[![:space:]]}"}"
  if [[ -n $p && ! $p =~ ^https?:// ]]; then
    c_warn "GH_PROXY 必须以 http:// 或 https:// 开头，已忽略无效配置。"
    p=""
  fi
  [[ -n $p && $p != */ ]] && p="${p}/"
  GH_PROXY="$p"
}

gh_urls() {
  local raw="$1"
  [[ -n $GH_PROXY ]] && printf '%s\n' "${GH_PROXY}${raw}"
  printf '%s\n' "$raw"
}

cleanup_runtime() {
  if [[ -n ${RUN_TMP:-} && -d $RUN_TMP ]]; then
    rm -rf -- "$RUN_TMP" 2>/dev/null || true
  fi
  if ((LOCK_FD_OPEN)); then
    exec 9>&- 2>/dev/null || true
    LOCK_FD_OPEN=0
  fi
  if ((LOCK_DIR_OWNED)) && [[ -n ${LOCK_DIR_FALLBACK:-} && -d $LOCK_DIR_FALLBACK ]]; then
    rmdir "$LOCK_DIR_FALLBACK" 2>/dev/null || true
    LOCK_DIR_OWNED=0
  fi
}

init_runtime() {
  RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/xm-run.XXXXXX") || {
    c_danger "无法创建临时工作目录。"
    exit 1
  }
  chmod 700 "$RUN_TMP" 2>/dev/null || true
  trap cleanup_runtime EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

acquire_lock() {
  ((LOCK_FD_OPEN)) && return 0
  mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
  if ! command -v flock >/dev/null 2>&1; then
    LOCK_DIR_FALLBACK="${LOCK_FILE}.d"
    if ! ((LOCK_DIR_OWNED)); then
      if ! mkdir "$LOCK_DIR_FALLBACK" 2>/dev/null; then
        c_danger "检测到另一个 xm 实例正在运行，请勿并发写入配置！"
        exit 1
      fi
      LOCK_DIR_OWNED=1
    fi
    return 0
  fi
  exec 9>"$LOCK_FILE" || {
    c_danger "无法打开并发锁文件: ${LOCK_FILE}"
    exit 1
  }
  LOCK_FD_OPEN=1
  if ! flock -n 9; then
    c_danger "检测到另一个 xm 实例正在运行，请勿并发写入配置！"
    exit 1
  fi
  if ((LOCK_DIR_OWNED)) && [[ -n ${LOCK_DIR_FALLBACK:-} && -d $LOCK_DIR_FALLBACK ]]; then
    rmdir "$LOCK_DIR_FALLBACK" 2>/dev/null || true
    LOCK_DIR_OWNED=0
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
      if command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
      elif command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
      else
        c_danger "未检测到 dnf 或 yum 包管理器。"
        exit 1
      fi
      OS_SHORT="${NAME:-$OS_ID} ${ver}"; SERVICE_PATH="/etc/systemd/system/xray.service"
      ;;
    *)
      if [[ $id_like == *debian* || $id_like == *ubuntu* ]] && command -v apt-get >/dev/null 2>&1; then
        OS_TYPE="debian"; PKG_MGR="apt"; OS_SHORT="${NAME:-$OS_ID} ${ver}"; SERVICE_PATH="/etc/systemd/system/xray.service"
      elif [[ $id_like == *rhel* || $id_like == *fedora* || $id_like == *centos* ]]; then
        OS_TYPE="rhel"
        if command -v dnf >/dev/null 2>&1; then
          PKG_MGR="dnf"
        elif command -v yum >/dev/null 2>&1; then
          PKG_MGR="yum"
        else
          c_danger "未检测到 dnf 或 yum 包管理器。"
          exit 1
        fi
        OS_SHORT="${NAME:-$OS_ID} ${ver}"; SERVICE_PATH="/etc/systemd/system/xray.service"
      else
        c_danger "仅支持 Debian / Ubuntu / RHEL (systemd) 与 Alpine (OpenRC)。"
        exit 1
      fi
      ;;
  esac

  if [[ $OS_TYPE != alpine ]]; then
    if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
      c_danger "未检测到运行中的 systemd，无法托管 Xray 服务。"
      exit 1
    fi
  fi
}

# ───────── [Sec 4] 依赖引导与 /usr/local/bin/xm 注册 ─────────
ensure_deps() {
  local pkgs=() c log="${RUN_TMP}/deps.log"
  for c in curl jq openssl unzip ss flock setcap; do
    command -v "$c" >/dev/null 2>&1 && continue
    case "$c" in
      ss)     [[ $PKG_MGR == dnf || $PKG_MGR == yum ]] && pkgs+=(iproute) || pkgs+=(iproute2) ;;
      flock)  [[ $PKG_MGR == apk ]] && pkgs+=(flock) || pkgs+=(util-linux) ;;
      setcap) [[ $PKG_MGR == apt ]] && pkgs+=(libcap2-bin) || { [[ $PKG_MGR == apk ]] && pkgs+=(libcap-setcap) || pkgs+=(libcap); } ;;
      *)      pkgs+=("$c") ;;
    esac
  done
  [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/ssl/cert.pem || -s /etc/pki/tls/certs/ca-bundle.crt ]] || pkgs+=(ca-certificates)
  [[ ${#pkgs[@]} -eq 0 ]] && return 0

  c_info "正在安装必要运行依赖: ${pkgs[*]}…"
  (
    exec 9>&- 2>/dev/null || true
    umask 022
    case "$PKG_MGR" in
      apk) apk add --no-cache "${pkgs[@]}" >"$log" 2>&1 ;;
      apt)
        DEBIAN_FRONTEND=noninteractive apt-get update -qq >"$log" 2>&1 \
          && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${pkgs[@]}" >>"$log" 2>&1
        ;;
      dnf | yum) "$PKG_MGR" install -y -q "${pkgs[@]}" >"$log" 2>&1 ;;
    esac
  ) || {
    c_danger "依赖安装失败，请检查软件源或网络连接！"
    tail -n 12 "$log" 2>/dev/null >&2 || true
    return 1
  }
  acquire_lock
}

setup_shortcut() {
  local self_src="${BASH_SOURCE[0]:-}" self=""
  [[ -n $self_src ]] || return 0
  self=$(readlink -f "$self_src" 2>/dev/null || printf '%s' "$self_src")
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
      chmod 755 /usr/local /usr/local/bin 2>/dev/null || true
      local tmp_link="${SCRIPT_LINK}.tmp.$$"
      if install -m 755 "$self" "$tmp_link" 2>/dev/null && mv -f "$tmp_link" "$SCRIPT_LINK"; then
        c_tip "已注册快捷命令 ${SCRIPT_LINK}"
      else
        rm -f -- "$tmp_link" 2>/dev/null || true
      fi
    fi
  elif [[ -n ${SCRIPT_URL:-} ]]; then
    local u dl_ok=0
    while IFS= read -r u; do
      [[ -n $u ]] || continue
      if curl -fsSL --connect-timeout 4 --max-time 12 "$u" -o "${RUN_TMP}/xm.sh" 2>/dev/null \
        && grep -q "$PANEL_SIG" "${RUN_TMP}/xm.sh"; then
        dl_ok=1
        break
      fi
    done < <(gh_urls "$SCRIPT_URL")
    if ((dl_ok)); then
      if [[ -e $SCRIPT_LINK || -L $SCRIPT_LINK ]] && ! grep -q "$PANEL_SIG" "$SCRIPT_LINK" 2>/dev/null; then
        c_warn "检测到 ${SCRIPT_LINK} 已存在且非本面板脚本。"
        confirm "是否替换为本面板快捷命令 xm？" || return 0
      fi
      if [[ -L $SCRIPT_LINK || ! -x $SCRIPT_LINK ]] || ! cmp -s "${RUN_TMP}/xm.sh" "$SCRIPT_LINK" 2>/dev/null; then
        mkdir -p /usr/local/bin
        chmod 755 /usr/local /usr/local/bin 2>/dev/null || true
        local tmp_link="${SCRIPT_LINK}.tmp.$$"
        if install -m 755 "${RUN_TMP}/xm.sh" "$tmp_link" 2>/dev/null && mv -f "$tmp_link" "$SCRIPT_LINK"; then
          c_tip "已自动注册/更新快捷命令 ${SCRIPT_LINK}（输入 xm 启动）"
        else
          rm -f -- "$tmp_link" 2>/dev/null || true
          c_warn "写入 ${SCRIPT_LINK} 失败。"
        fi
      fi
    else
      c_warn "下载快捷命令脚本失败，跳过同步 ${SCRIPT_LINK}。"
    fi
  fi
}

# ───────── [Sec 5] 跨 Init 服务抽象与最小权限初始化 ─────────
ensure_xray_user() {
  if ! getent group "$XRAY_GROUP" >/dev/null 2>&1 && ! grep -q "^${XRAY_GROUP}:" /etc/group 2>/dev/null; then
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
  id "$XRAY_USER" >/dev/null 2>&1 || {
    c_danger "创建系统运行用户 ${XRAY_USER} 失败。"
    return 1
  }
}

ensure_dirs() {
  ensure_xray_user || return 1
  mkdir -p "$XRAY_ETC" "$CERT_DIR" "$LOG_DIR"
  chmod 755 /usr/local /usr/local/bin /usr/local/etc /var/log 2>/dev/null || true
  chown root:"$XRAY_GROUP" "$XRAY_ETC" "$CERT_DIR" || {
    c_danger "设置 ${XRAY_ETC} / ${CERT_DIR} 目录属主失败。"
    return 1
  }
  chmod 750 "$XRAY_ETC" "$CERT_DIR"
  chown -R "${XRAY_USER}:${XRAY_GROUP}" "$LOG_DIR" || {
    c_danger "设置 ${LOG_DIR} 目录属主失败。"
    return 1
  }
  chmod 750 "$LOG_DIR"
  [[ -f $ERROR_LOG ]] && chmod 640 "$ERROR_LOG" 2>/dev/null || true
  command -v restorecon >/dev/null 2>&1 && restorecon -RF "$XRAY_ETC" "$LOG_DIR" 2>/dev/null || true
}

xray_proc_alive() {
  svc_ctl is-active || return 1
  (ps -eo user,args 2>/dev/null || ps -o user,args 2>/dev/null) \
    | awk -v u="$XRAY_USER" -v b="$XRAY_BIN" '$1==u && $2==b{f=1} END{exit !f}'
}

openrc_supports_caps() {
  command -v supervise-daemon >/dev/null 2>&1 || return 1
  local help_out=""
  help_out=$(RC_SVCNAME=xray supervise-daemon xray --help 2>&1 || true)
  [[ $help_out == *capabilities* ]]
}

apply_xray_caps() {
  [[ -x $XRAY_BIN ]] || return 0
  if [[ $OS_TYPE == alpine ]] && ! openrc_supports_caps; then
    setcap cap_net_bind_service=+ep "$XRAY_BIN" 2>/dev/null || {
      c_warn "为 ${XRAY_BIN} 设置 cap_net_bind_service 失败，低端口绑定可能受限。"
      return 1
    }
  fi
}

_kill_orphan_xray_procs() {
  local pids="" p=""
  pids=$( (ps -eo pid,user,args 2>/dev/null || ps -o pid,user,args 2>/dev/null) \
    | awk -v u="$XRAY_USER" -v b="$XRAY_BIN" '$1 ~ /^[0-9]+$/ && $2==u && $3==b{print $1}' )
  [[ -n $pids ]] || return 0
  for p in $pids; do kill -TERM "$p" 2>/dev/null || true; done
  sleep_frac 0.3
  pids=$( (ps -eo pid,user,args 2>/dev/null || ps -o pid,user,args 2>/dev/null) \
    | awk -v u="$XRAY_USER" -v b="$XRAY_BIN" '$1 ~ /^[0-9]+$/ && $2==u && $3==b{print $1}' )
  for p in $pids; do kill -KILL "$p" 2>/dev/null || true; done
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
        start)
          if ! rc-service xray status >/dev/null 2>&1; then
            local st_rc=$?
            if ((st_rc != 3)); then
              rc-service xray zap >/dev/null 2>&1 || true
              _kill_orphan_xray_procs
            fi
          fi
          rc-service xray start >/dev/null 2>&1
          ;;
        stop)
          [[ -f $SERVICE_PATH ]] || { _kill_orphan_xray_procs; exit 0; }
          if rc-service xray status >/dev/null 2>&1; then
            rc-service xray stop >/dev/null 2>&1 || rc-service xray zap >/dev/null 2>&1 || true
          else
            local st_rc=$?
            ((st_rc == 3)) && { _kill_orphan_xray_procs; exit 0; }
            rc-service xray stop >/dev/null 2>&1 || true
            rc-service xray zap >/dev/null 2>&1 || true
          fi
          _kill_orphan_xray_procs
          ! rc-service xray status >/dev/null 2>&1
          ;;
        restart)
          rc-service xray stop >/dev/null 2>&1 || true
          if ! rc-service xray status >/dev/null 2>&1; then
            local st_rc=$?
            ((st_rc != 3)) && { rc-service xray zap >/dev/null 2>&1 || true; }
          else
            rc-service xray zap >/dev/null 2>&1 || true
          fi
          _kill_orphan_xray_procs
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
  ensure_dirs || return 1
  apply_xray_caps || true
  local is_new_unit=0
  [[ ! -f $SERVICE_PATH ]] && is_new_unit=1
  if [[ $OS_TYPE == alpine ]]; then
    local cap_line="" hard_nofile="" rc_nofile=1048576
    openrc_supports_caps && cap_line='capabilities="^cap_net_bind_service"'
    hard_nofile=$(ulimit -Hn 2>/dev/null || true)
    if [[ $hard_nofile =~ ^[0-9]+$ ]] && ((hard_nofile < rc_nofile)); then
      rc_nofile="$hard_nofile"
    fi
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
rc_ulimit="-n ${rc_nofile}"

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
    ((is_new_unit)) && { svc_ctl enable || true; }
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
    ((is_new_unit)) && { svc_ctl enable || true; }
  fi

  if [[ -d /etc/logrotate.d ]]; then
    cat <<LOGROTATE >/etc/logrotate.d/xray
${ERROR_LOG} {
    su ${XRAY_USER} ${XRAY_GROUP}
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
    split(a, sa, "-"); split(b, sb, "-")
    na = split(sa[1], pa, /[^0-9]+/); nb = split(sb[1], pb, /[^0-9]+/)
    n = (na > nb ? na : nb)
    for (i = 1; i <= n; i++) {
      va = (i <= na && pa[i] != "" ? pa[i] + 0 : 0)
      vb = (i <= nb && pb[i] != "" ? pb[i] + 0 : 0)
      if (va > vb) exit 0; if (va < vb) exit 1
    }
    ap = (index(a, "-") > 0 ? substr(a, index(a, "-") + 1) : "")
    bp = (index(b, "-") > 0 ? substr(b, index(b, "-") + 1) : "")
    if (ap == "" && bp == "") exit 0
    if (ap == "") exit 0
    if (bp == "") exit 1
    if (ap >= bp) exit 0
    exit 1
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
  local api_direct="https://api.github.com/repos/${OFFICIAL_REPO}/releases/latest" api_json="" eff_url="" u=""
  while IFS= read -r u; do
    [[ -n $u ]] || continue
    api_json=$(curl -fsSL --connect-timeout 4 --max-time 8 "$u" 2>/dev/null || true)
    if [[ -n $api_json ]] && jq -e '(.tag_name // "") | type == "string" and length > 0' >/dev/null 2>&1 <<<"$api_json"; then
      LATEST_TAG=$(jq -r '.tag_name' <<<"$api_json")
      [[ $LATEST_TAG =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z._-]+)?$ ]] && break
      LATEST_TAG=""
    fi
  done < <(gh_urls "$api_direct")

  if [[ -z $LATEST_TAG ]]; then
    local rel_page="https://github.com/${OFFICIAL_REPO}/releases/latest" probe_u=""
    while IFS= read -r probe_u; do
      [[ -n $probe_u ]] || continue
      eff_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 6 --max-time 10 "$probe_u" 2>/dev/null || true)
      [[ -n $eff_url && $eff_url == */tag/* ]] || eff_url=$(curl -fsSL -r 0-0 -o /dev/null -w '%{url_effective}' --connect-timeout 6 --max-time 10 "$probe_u" 2>/dev/null || true)
      LATEST_TAG=$(printf '%s' "$eff_url" | awk -F'/tag/' '/\/tag\// {gsub(/[\r\n?[:space:]#].*/, "", $2); print $2; exit}')
      if [[ $LATEST_TAG =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z._-]+)?$ ]]; then
        break
      fi
      LATEST_TAG=""
    done < <(gh_urls "$rel_page")
  fi

  [[ -n $LATEST_TAG ]] || { c_danger "无法获取 Xray-core 最新版本信息，请检查网络。"; return 1; }
  LATEST_VER="${LATEST_TAG#v}"

  local raw_url="https://github.com/${OFFICIAL_REPO}/releases/download/${LATEST_TAG}/${ARCH_ZIP}"
  CANDIDATE_URLS=()
  while IFS= read -r u; do
    [[ -n $u ]] || continue
    CANDIDATE_URLS+=("$u")
  done < <(gh_urls "$raw_url")

  local dgst_txt="" sha=""
  for u in "${CANDIDATE_URLS[@]}"; do
    dgst_txt=$(curl -fsSL --connect-timeout 6 --max-time 10 "${u}.dgst" 2>/dev/null || true)
    sha=$(awk -F'=' '/^(SHA256|SHA2-256)=/{gsub(/[[:space:]]/, "", $2); print tolower($2); exit}' <<<"$dgst_txt")
    if [[ $sha =~ ^[0-9a-f]{64}$ ]]; then
      CANDIDATE_SHA["$u"]="$sha"
    fi
  done
}

_restore_xray_bin() {
  local bak="$1" rb="${XRAY_BIN}.rb.$$"
  if install -m 755 -o root -g root "$bak" "$rb" && mv -f "$rb" "$XRAY_BIN"; then
    command -v restorecon >/dev/null 2>&1 && restorecon -F "$XRAY_BIN" 2>/dev/null || true
    apply_xray_caps || true
    return 0
  fi
  rm -f -- "$rb" 2>/dev/null || true
  return 1
}

deploy_or_upgrade_xray() {
  local is_upgrade=0
  [[ -x $XRAY_BIN ]] && is_upgrade=1
  header "$( ((is_upgrade)) && echo "升级内核" || echo "安装内核" )"

  local cur_v
  get_local_version >/dev/null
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
    c_info "准备自动升级至 v${LATEST_VER}…"
  else
    c_info "准备自动安装 Xray-core v${LATEST_VER}…"
  fi

  local dl_dir="${RUN_TMP}/xray_dl"
  rm -rf -- "$dl_dir" && mkdir -p "${dl_dir}/ext"
  mkdir -p /usr/local/bin && chmod 755 /usr/local /usr/local/bin 2>/dev/null || true
  local u dl_ok=0 expected_sha="" actual_sha="" no_dgst_prompted=0 no_dgst_allow=0 staged_bin="${XRAY_BIN}.new.$$"
  c_info "正在下载 ${ARCH_ZIP}…"
  for u in "${CANDIDATE_URLS[@]}"; do
    rm -f -- "${dl_dir}/xray.zip" "${dl_dir}/ext/xray" "$staged_bin"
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
      if ((!no_dgst_prompted)); then
        no_dgst_prompted=1
        c_warn "未获取到对应源的 .dgst 摘要，无法校验 SHA256。"
        confirm "是否仍继续安装未校验摘要的包？" && no_dgst_allow=1
      fi
      ((no_dgst_allow)) || continue
    fi
    if unzip -oq "${dl_dir}/xray.zip" xray -d "${dl_dir}/ext" 2>/dev/null \
      && [[ -f ${dl_dir}/ext/xray && ! -L ${dl_dir}/ext/xray ]]; then
      if install -m 755 -o root -g root "${dl_dir}/ext/xray" "$staged_bin" 2>/dev/null \
        && verify_xray_compat "$staged_bin"; then
        dl_ok=1
        break
      fi
      rm -f -- "$staged_bin"
    fi
  done

  ((dl_ok == 1)) || { rm -f -- "$staged_bin"; c_danger "下载、校验或二进制兼容性检查失败！"; pause; return 1; }
  ensure_base_files || { rm -f -- "$staged_bin"; pause; return 1; }

  local bin_bak="${XRAY_BIN}.bak.$$" svc_bak="${SERVICE_PATH}.bak.$$" had_service=0
  [[ -f $SERVICE_PATH ]] && had_service=1
  if ((is_upgrade)); then
    if ! cp -f "$XRAY_BIN" "$bin_bak" 2>/dev/null; then
      rm -f -- "$staged_bin" "$bin_bak"
      c_danger "备份旧版内核失败，已中止升级！"
      pause
      return 1
    fi
    if ((had_service)) && ! cp -f "$SERVICE_PATH" "$svc_bak" 2>/dev/null; then
      rm -f -- "$staged_bin" "$bin_bak" "$svc_bak"
      c_danger "备份服务单元文件失败，已中止升级！"
      pause
      return 1
    fi
  fi

  if ! mv -f "$staged_bin" "$XRAY_BIN"; then
    rm -f -- "$staged_bin" "$bin_bak" "$svc_bak"
    c_danger "安装二进制至 ${XRAY_BIN} 失败！"
    pause
    return 1
  fi
  command -v restorecon >/dev/null 2>&1 && restorecon -F "$XRAY_BIN" 2>/dev/null || true
  apply_xray_caps || true

  local test_out=""
  if ! test_out=$("$XRAY_BIN" run -test -c "$XRAY_CONFIG" 2>&1); then
    c_danger "新版本对当前 config.json 校验失败，正在回滚："
    printf '  %s\n' "$test_out" | head -n 10 >&2
    if grep -qiE 'geoip|geosite' <<<"$test_out" \
      && { [[ ! -f ${XRAY_ETC}/geoip.dat && ! -f /usr/local/share/xray/geoip.dat ]] || [[ ! -f ${XRAY_ETC}/geosite.dat && ! -f /usr/local/share/xray/geosite.dat ]]; }; then
      c_warn "提示: 本脚本不自动下载 geoip.dat / geosite.dat，若配置包含 geoip:/geosite: 规则请手动补全数据文件。"
    fi
    if ((is_upgrade)) && [[ -f $bin_bak ]]; then
      if _restore_xray_bin "$bin_bak"; then
        c_info "已回滚至旧版本内核 ${cur_v}"
      else
        c_danger "回滚旧版本内核失败！"
      fi
    else
      rm -f -- "$XRAY_BIN"
    fi
    rm -f -- "$bin_bak" "$svc_bak"
    pause
    return 1
  fi

  install_service_unit || {
    c_danger "写入服务单元配置失败！"
    if ((is_upgrade)) && [[ -f $bin_bak ]]; then
      _restore_xray_bin "$bin_bak" || true
      ((had_service)) && [[ -f $svc_bak ]] && mv -f "$svc_bak" "$SERVICE_PATH" 2>/dev/null || true
      [[ $OS_TYPE != alpine ]] && systemctl daemon-reload >/dev/null 2>&1 || true
    else
      rm -f -- "$XRAY_BIN"
    fi
    rm -f -- "$bin_bak" "$svc_bak"
    pause
    return 1
  }
  if svc_ctl restart; then
    sleep_frac 0.8
    if xray_proc_alive; then
      rm -f -- "$bin_bak" "$svc_bak"
      c_tip "Xray-core v${LATEST_VER} 部署成功并已以 ${XRAY_USER} 运行。"
      LOCAL_VER="$LATEST_VER"
      sleep_frac 0.9
      return 0
    fi
  fi

  c_danger "内核启动未保持存活，请检查日志 (${ERROR_LOG})。"
  if ((is_upgrade)) && [[ -f $bin_bak ]]; then
    c_warn "正在自动回滚至旧版本内核 ${cur_v}…"
    _restore_xray_bin "$bin_bak" || c_danger "回滚旧版本二进制失败！"
    if ((had_service)) && [[ -f $svc_bak ]]; then
      mv -f "$svc_bak" "$SERVICE_PATH" 2>/dev/null || true
      [[ $OS_TYPE != alpine ]] && systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if svc_ctl restart && sleep_frac 0.8 && xray_proc_alive; then
      c_info "已回滚并恢复旧版本运行。"
    else
      c_danger "回滚后服务仍未恢复存活，请检查 ${ERROR_LOG}。"
    fi
  else
    svc_ctl stop || true
    svc_ctl disable || true
    rm -f -- "$XRAY_BIN"
    if ((!had_service)) && [[ -f $SERVICE_PATH ]]; then
      rm -f -- "$SERVICE_PATH"
      [[ $OS_TYPE != alpine ]] && systemctl daemon-reload >/dev/null 2>&1 || true
    fi
  fi
  rm -f -- "$bin_bak" "$svc_bak"
  pause
  return 1
}

# ───────── [Sec 7] 单一 config.json + state.json 原子事务引擎 ─────────
ensure_base_files() {
  ensure_dirs || return 1
  if [[ ! -s $XRAY_CONFIG ]] || ! jq -e 'type == "object"' "$XRAY_CONFIG" >/dev/null 2>&1; then
    [[ -s $XRAY_CONFIG ]] && {
      local bak_c=""
      bak_c="${XRAY_CONFIG}.bak.$(date +%s)"
      cp -f "$XRAY_CONFIG" "$bak_c" 2>/dev/null || true
      c_warn "检测到损坏的 config.json，已备份至 ${bak_c} 并重建。"
    }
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
    chown root:"$XRAY_GROUP" "$tmp_c" && chmod 640 "$tmp_c" && mv -f "$tmp_c" "$XRAY_CONFIG" || {
      rm -f -- "$tmp_c" 2>/dev/null || true
      c_danger "写入 ${XRAY_CONFIG} 失败。"
      return 1
    }
  else
    chown root:"$XRAY_GROUP" "$XRAY_CONFIG" && chmod 640 "$XRAY_CONFIG" || {
      c_danger "设置 ${XRAY_CONFIG} 权限失败。"
      return 1
    }
  fi

  if [[ ! -s $XRAY_STATE ]] || ! jq -e 'type == "object"' "$XRAY_STATE" >/dev/null 2>&1; then
    [[ -s $XRAY_STATE ]] && {
      local bak_s=""
      bak_s="${XRAY_STATE}.bak.$(date +%s)"
      cp -f "$XRAY_STATE" "$bak_s" 2>/dev/null || true
      c_warn "检测到损坏的 state.json，已备份至 ${bak_s} 并重建。"
    }
    local tmp_s="${XRAY_ETC}/.state.init.$$.json"
    cat <<'JSON' >"$tmp_s"
{
  "schema": 1,
  "disabled": [],
  "meta": {}
}
JSON
    chown root:root "$tmp_s" && chmod 600 "$tmp_s" && mv -f "$tmp_s" "$XRAY_STATE" || {
      rm -f -- "$tmp_s" 2>/dev/null || true
      c_danger "写入 ${XRAY_STATE} 失败。"
      return 1
    }
  else
    chown root:root "$XRAY_STATE" && chmod 600 "$XRAY_STATE" || {
      c_danger "设置 ${XRAY_STATE} 权限失败。"
      return 1
    }
  fi
}

_stage_json_obj() {
  local json_str="$1" out_path="$2" label="$3"
  if [[ -z $json_str ]] || ! printf '%s\n' "$json_str" | jq -e 'select(type == "object")' >"$out_path" 2>/dev/null; then
    rm -f -- "$out_path"
    c_danger "${label} 序列化或校验失败，已中止提交。"
    return 1
  fi
}

commit_state_only() {
  local new_state="$1"
  ensure_base_files || return 1
  local tmp_state="${XRAY_ETC}/.state.tmp.$$.json"
  _stage_json_obj "$new_state" "$tmp_state" "state.json" || return 1
  if ! chown root:root "$tmp_state" || ! chmod 600 "$tmp_state" || ! mv -f "$tmp_state" "$XRAY_STATE"; then
    rm -f -- "$tmp_state" 2>/dev/null || true
    c_danger "写入 ${XRAY_STATE} 失败。"
    return 1
  fi
  c_tip "状态已保存（未重启在线服务）。"
}

commit_tx() {
  local new_cfg="$1" new_state="${2:-}"
  ensure_base_files || return 1

  local tmp_cfg="${XRAY_ETC}/.config.tmp.$$.json"
  local tmp_state="${XRAY_ETC}/.state.tmp.$$.json"
  _stage_json_obj "$new_cfg" "$tmp_cfg" "config.json" || return 1

  if [[ -n $new_state ]]; then
    if ! _stage_json_obj "$new_state" "$tmp_state" "state.json"; then
      rm -f -- "$tmp_cfg"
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

  local prev_cfg="${XRAY_ETC}/.config.prev.$$.json" prev_state="${XRAY_ETC}/.state.prev.$$.json"
  if ! cp -f "$XRAY_CONFIG" "$prev_cfg" || ! cp -f "$XRAY_STATE" "$prev_state"; then
    rm -f -- "$tmp_cfg" "$tmp_state" "$prev_cfg" "$prev_state" 2>/dev/null || true
    c_danger "备份现有配置/状态失败，已中止提交。"
    return 1
  fi

  if ! chown root:"$XRAY_GROUP" "$tmp_cfg" || ! chmod 640 "$tmp_cfg" || ! mv -f "$tmp_cfg" "$XRAY_CONFIG"; then
    rm -f -- "$tmp_cfg" "$tmp_state" "$prev_cfg" "$prev_state" 2>/dev/null || true
    c_danger "提交 ${XRAY_CONFIG} 失败。"
    return 1
  fi

  if [[ -n $new_state ]]; then
    if ! chown root:root "$tmp_state" || ! chmod 600 "$tmp_state" || ! mv -f "$tmp_state" "$XRAY_STATE"; then
      rm -f -- "$tmp_state" 2>/dev/null || true
      install -m 640 -o root -g "$XRAY_GROUP" "$prev_cfg" "${XRAY_ETC}/.config.rb.$$.json" 2>/dev/null \
        && mv -f "${XRAY_ETC}/.config.rb.$$.json" "$XRAY_CONFIG" 2>/dev/null || true
      rm -f -- "$prev_cfg" "$prev_state" "${XRAY_ETC}/.config.rb.$$.json" 2>/dev/null || true
      c_danger "提交 ${XRAY_STATE} 失败，已回滚配置。"
      return 1
    fi
  fi

  if svc_ctl is-active; then
    if svc_ctl restart; then
      sleep_frac 0.8
      if xray_proc_alive; then
        rm -f -- "$prev_cfg" "$prev_state" 2>/dev/null || true
        c_tip "配置已校验生效并重启服务。"
        return 0
      fi
    fi
    c_danger "服务重启未保持运行，正在自动恢复先前配置…"
    local rb_cfg="${XRAY_ETC}/.config.rb.$$.json" rb_state="${XRAY_ETC}/.state.rb.$$.json" rb_ok=1
    if ! install -m 640 -o root -g "$XRAY_GROUP" "$prev_cfg" "$rb_cfg" || ! mv -f "$rb_cfg" "$XRAY_CONFIG"; then
      rm -f -- "$rb_cfg" 2>/dev/null || true
      rb_ok=0
    fi
    if ! install -m 600 -o root -g root "$prev_state" "$rb_state" || ! mv -f "$rb_state" "$XRAY_STATE"; then
      rm -f -- "$rb_state" 2>/dev/null || true
      rb_ok=0
    fi
    rm -f -- "$prev_cfg" "$prev_state" 2>/dev/null || true
    if ((rb_ok)) && svc_ctl restart && sleep_frac 0.8 && xray_proc_alive; then
      c_info "已恢复先前配置并重启服务成功。"
    else
      c_danger "回滚后服务仍未恢复存活，请检查 ${ERROR_LOG}。"
    fi
    return 1
  fi

  rm -f -- "$prev_cfg" "$prev_state" 2>/dev/null || true
  c_info "配置校验通过并已保存（服务当前未运行）。"
}

active_inbound_count() {
  [[ -f $XRAY_CONFIG ]] && jq -r '(.inbounds // []) | length' "$XRAY_CONFIG" 2>/dev/null || echo 0
}

disabled_inbound_count() {
  [[ -f $XRAY_STATE ]] && jq -r '(.disabled // []) | length' "$XRAY_STATE" 2>/dev/null || echo 0
}

get_outbound_ip_strategy() {
  [[ -f $XRAY_CONFIG ]] || { printf 'AsIs'; return 0; }
  local ds=""
  ds=$(jq -r '
    ((.outbounds // [])[] | select(.tag == "direct" and .protocol == "freedom") | .streamSettings.sockopt.domainStrategy)
    // "AsIs"
  ' "$XRAY_CONFIG" 2>/dev/null | head -n 1 || true)
  printf '%s' "${ds:-AsIs}"
}

fmt_ip_strategy() {
  case "${1:-$(get_outbound_ip_strategy)}" in
    UseIPv4v6) printf '优先 IPv4 (UseIPv4v6)' ;;
    UseIPv6v4) printf '优先 IPv6 (UseIPv6v4)' ;;
    UseIPv4)   printf '仅 IPv4 (UseIPv4)' ;;
    UseIPv6)   printf '仅 IPv6 (UseIPv6)' ;;
    *)         printf '系统默认 (AsIs)' ;;
  esac
}

set_outbound_ip_strategy() {
  local ds="$1" new_cfg="" base_cfg=""
  ensure_base_files || return 1
  base_cfg=$(jq '
    if any(.outbounds[]?; .tag == "direct" and .protocol == "freedom") then .
    else .outbounds = ([{tag: "direct", protocol: "freedom"}] + (.outbounds // []))
    end
  ' "$XRAY_CONFIG") || { c_danger "读取出站配置失败。"; return 1; }
  if [[ $ds == "AsIs" ]]; then
    new_cfg=$(jq '
      (.outbounds[] | select(.tag == "direct" and .protocol == "freedom")) |= (
        if .streamSettings?.sockopt? then
          .streamSettings.sockopt |= del(.domainStrategy)
          | if (.streamSettings.sockopt | length) == 0 then .streamSettings |= del(.sockopt) else . end
          | if (.streamSettings | length) == 0 then del(.streamSettings) else . end
        else . end
      )
      | if .dns == {"servers": ["localhost"]} then del(.dns) else . end
    ' <<<"$base_cfg") || { c_danger "更新出站策略配置失败。"; return 1; }
  else
    new_cfg=$(jq --arg ds "$ds" '
      (.outbounds[] | select(.tag == "direct" and .protocol == "freedom")) |= (
        .streamSettings = ((.streamSettings // {}) + {sockopt: ((.streamSettings.sockopt // {}) + {domainStrategy: $ds})})
      )
      | .dns //= {"servers": ["localhost"]}
    ' <<<"$base_cfg") || { c_danger "更新出站策略配置失败。"; return 1; }
  fi
  commit_tx "$new_cfg"
}

# ───────── [Sec 8] 三模式统一证书引擎 ─────────
set_cert_perms() {
  local dir="$1"
  [[ -d $dir && ! -L $dir ]] || { c_danger "证书目录无效或为符号链接: ${dir}"; return 1; }
  chown root:"$XRAY_GROUP" "$dir" || { c_danger "设置证书目录属主失败: ${dir}"; return 1; }
  chmod 750 "$dir"
  if [[ -e ${dir}/fullchain.pem ]]; then
    [[ -f ${dir}/fullchain.pem && ! -L ${dir}/fullchain.pem ]] || { c_danger "拒绝符号链接或非常规证书文件: ${dir}/fullchain.pem"; return 1; }
    chown root:"$XRAY_GROUP" "${dir}/fullchain.pem" || { c_danger "设置证书属主失败。"; return 1; }
    chmod 644 "${dir}/fullchain.pem"
  fi
  if [[ -e ${dir}/privkey.pem ]]; then
    [[ -f ${dir}/privkey.pem && ! -L ${dir}/privkey.pem ]] || { c_danger "拒绝符号链接或非常规私钥文件: ${dir}/privkey.pem"; return 1; }
    chown root:"$XRAY_GROUP" "${dir}/privkey.pem" || { c_danger "设置私钥属主失败。"; return 1; }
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

is_inbound_self_signed() {
  local cert_mode="${1:-}" cert_path="${2:-}"
  [[ $cert_mode == "self" ]] || { [[ -n $cert_path ]] && is_self_signed_cert "$cert_path"; }
}

get_cert_dir_mode() {
  local dir="$1" bname="" recorded=""
  if [[ -f ${dir}/.mode && ! -L ${dir}/.mode ]]; then
    recorded=$(tr -d '[:space:]' <"${dir}/.mode" 2>/dev/null || true)
    case "$recorded" in
      self | acme | import) printf '%s' "$recorded"; return 0 ;;
    esac
  fi
  bname=$(basename "$dir")
  if is_self_signed_cert "${dir}/fullchain.pem"; then
    printf 'self'
  elif [[ -d "/root/.acme.sh/${bname}_ecc" || -d "/root/.acme.sh/${bname}" ]]; then
    printf 'acme'
  else
    printf 'import'
  fi
}

_fmt_cert_mode_label() {
  case "$1" in
    self) printf '自签' ;;
    acme) printf 'ACME' ;;
    *)    printf '导入' ;;
  esac
}

_extract_cert_dns_sni() {
  local cert="$1" san="" cn=""
  [[ -r $cert ]] || return 1
  while IFS= read -r san; do
    san="${san//[[:space:]]/}"
    if [[ -n $san && $san != *'*'* ]] && sanitize_domain "$san" >/dev/null 2>&1; then
      sanitize_domain "$san"
      return 0
    fi
  done < <(
    openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null \
      | tr ',' '\n' | sed -n 's/^[[:space:]]*DNS:[[:space:]]*//p' || true
  )
  cn=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null \
    | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' | head -n 1 || true)
  cn="${cn//[[:space:]]/}"
  if [[ -n $cn && $cn != *'*'* ]] && sanitize_domain "$cn" >/dev/null 2>&1; then
    sanitize_domain "$cn"
    return 0
  fi
  return 1
}

_cert_sha256_pin() {
  local cert="$1" fp=""
  [[ -r $cert ]] || return 1
  fp=$(openssl x509 -in "$cert" -noout -fingerprint -sha256 2>/dev/null | sed -E 's/.*=//; s/://g' | tr 'A-F' 'a-f' || true)
  [[ $fp =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$fp"
}

verify_cert_pair() {
  local cert="$1" key="$2"
  [[ -f $cert && -r $cert && -f $key && -r $key ]] || { c_danger "证书或私钥不存在或不可读（必须为常规文件）。"; return 1; }
  openssl x509 -in "$cert" -noout >/dev/null 2>&1 </dev/null || { c_danger "无效的 X.509 PEM 证书: ${cert}"; return 1; }
  openssl pkey -in "$key" -noout -passin pass: >/dev/null 2>&1 </dev/null || { c_danger "无效或带口令保护的私钥: ${key}"; return 1; }
  local pub_c pub_k
  pub_c=$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null </dev/null | openssl sha256 2>/dev/null || true)
  pub_k=$(openssl pkey -in "$key" -pubout -passin pass: 2>/dev/null </dev/null | openssl sha256 2>/dev/null || true)
  [[ -n $pub_c && $pub_c == "$pub_k" ]] || { c_danger "证书公钥与私钥不匹配！"; return 1; }
  openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 </dev/null || { c_danger "证书已过期！"; return 1; }
}

sanitize_domain() {
  local d="${1,,}"
  d="${d#http://}"; d="${d#https://}"; d="${d%%/*}"; d="${d%%:*}"
  [[ $d =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+([a-z]{2,63}|xn--[a-z0-9]{1,59})$ ]] || return 1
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
  ensure_dirs || return 1
  local -a rows=()
  local d name exp mode_tag refs max_w=18
  for d in "${CERT_DIR}"/*; do
    [[ -d $d && ! -L $d && -f ${d}/fullchain.pem && ! -L ${d}/fullchain.pem && -f ${d}/privkey.pem && ! -L ${d}/privkey.pem ]] || continue
    name=$(basename "$d")
    ((${#name} > max_w)) && max_w=${#name}
    exp=$(openssl x509 -in "${d}/fullchain.pem" -noout -enddate 2>/dev/null | sed 's/notAfter=//' || echo "未知")
    mode_tag=$(_fmt_cert_mode_label "$(get_cert_dir_mode "$d")")
    refs=$(count_cert_refs "${d}/fullchain.pem")
    rows+=("${name}"$'\x1f'"${mode_tag}"$'\x1f'"${refs}"$'\x1f'"${exp}")
  done
  if ((${#rows[@]} == 0)); then
    c_info "暂无托管证书"
    return 0
  fi
  local r
  for r in "${rows[@]}"; do
    IFS=$'\x1f' read -r name mode_tag refs exp <<<"$r"
    printf '  %-*s  [%s · 引用:%s]  到期: %s\n' "$max_w" "$name" "$mode_tag" "$refs" "$exp"
  done
}

ensure_acme_sh() {
  if [[ -x $ACME_BIN ]]; then
    (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --set-default-ca --server letsencrypt >/dev/null 2>&1) || true
    return 0
  fi
  c_info "正在安装 acme.sh 客户端…"
  local log="${RUN_TMP}/acme_install.log"
  if (exec 9>&- 2>/dev/null || true; umask 022; curl -fsSL https://get.acme.sh | sh -s >"$log" 2>&1) && [[ -x $ACME_BIN ]]; then
    (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --set-default-ca --server letsencrypt >/dev/null 2>&1) || true
    c_tip "acme.sh 安装完成"
    return 0
  fi
  c_danger "acme.sh 安装失败："
  tail -n 10 "$log" 2>/dev/null >&2 || true
  return 1
}

issue_acme_cert() {
  ensure_dirs || return 1
  local dom=""
  while true; do
    ask_c "输入已解析到本机的域名 (0 返回)" || return 2
    dom=$(sanitize_domain "$REPLY") && break
    c_warn "域名格式无效（HTTP-01 不可使用纯 IP 或通配符）。"
  done

  local out_dir="${CERT_DIR}/${dom}" dir_existed=0
  [[ -d $out_dir ]] && dir_existed=1
  if [[ -f ${out_dir}/fullchain.pem ]]; then
    c_warn "证书目录 ${out_dir} 已存在（当前类型: $(_fmt_cert_mode_label "$(get_cert_dir_mode "$out_dir")")）。"
    confirm "是否覆盖该目录？" || return 2
  fi

  c_important "HTTP-01 模式需公网 80/tcp 直达本机且未被占用。"
  if port_in_use_tcp 80; then
    c_warn "本机 80/tcp 已被占用，请先停止占用服务后重试。"
    return 1
  fi

  if ! command -v socat >/dev/null 2>&1; then
    c_info "正在安装 socat…"
    (
      exec 9>&- 2>/dev/null || true
      umask 022
      case "$PKG_MGR" in
        apk) apk add --no-cache socat >/dev/null 2>&1 ;;
        apt) DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat >/dev/null 2>&1 ;;
        dnf | yum) "$PKG_MGR" install -y -q socat >/dev/null 2>&1 ;;
      esac
    ) || true
    command -v socat >/dev/null 2>&1 || { c_danger "socat 安装失败。"; return 1; }
  fi

  if ! command -v crontab >/dev/null 2>&1 && ! command -v crond >/dev/null 2>&1; then
    c_info "检测到缺少 cron，正在尝试安装以支持自动续签…"
    (
      exec 9>&- 2>/dev/null || true
      umask 022
      case "$PKG_MGR" in
        apk) apk add --no-cache dcron >/dev/null 2>&1 || true ;;
        apt) DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cron >/dev/null 2>&1 || true ;;
        dnf | yum) "$PKG_MGR" install -y -q cronie >/dev/null 2>&1 || true ;;
      esac
    ) || true
    command -v crontab >/dev/null 2>&1 || command -v crond >/dev/null 2>&1 \
      || c_warn "未能安装 cron，自动定时续签将不可用（后续需手动执行续签）。"
  fi

  ensure_acme_sh || return $?

  local -a v6_flag=()
  if [[ -r /proc/net/if_inet6 ]] && command -v ip >/dev/null 2>&1 \
    && [[ -z $(ip -4 route show default 2>/dev/null || true) ]] \
    && [[ -n $(ip -6 route show default 2>/dev/null || true) ]]; then
    v6_flag=(--listen-v6)
  fi

  c_info "正在申请 ${dom} 证书…"
  local rc=0
  (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --issue -d "$dom" --standalone --server letsencrypt --keylength ec-256 "${v6_flag[@]}") || rc=$?
  if ((rc == 2)); then
    c_info "${dom} 证书已存在且有效，同步安装。"
  elif ((rc != 0)); then
    c_danger "ACME HTTP-01 申请失败，请检查域名解析与 80/tcp 连通性。"
    return 1
  fi

  mkdir -p "$out_dir"
  set_cert_perms "$out_dir" || return 1
  local -a ecc_flag=()
  [[ -d "/root/.acme.sh/${dom}_ecc" ]] && ecc_flag=(--ecc)
  local reload_cmd="chown root:${XRAY_GROUP} '${out_dir}' '${out_dir}/privkey.pem' '${out_dir}/fullchain.pem' && chmod 750 '${out_dir}' && chmod 640 '${out_dir}/privkey.pem' && chmod 644 '${out_dir}/fullchain.pem' && ( { command -v flock >/dev/null 2>&1 && exec 9>'${LOCK_FILE}' && flock -w 15 9; } || true; if command -v systemctl >/dev/null 2>&1; then systemctl is-active --quiet xray && systemctl restart xray >/dev/null 2>&1 || true; elif command -v rc-service >/dev/null 2>&1; then (exec 9>&- 2>/dev/null || true; rc-service xray status >/dev/null 2>&1 && rc-service xray restart >/dev/null 2>&1) || true; fi )"
  (
    exec 9>&- 2>/dev/null || true
    "$ACME_BIN" --install-cert -d "$dom" "${ecc_flag[@]}" \
      --fullchain-file "${out_dir}/fullchain.pem" \
      --key-file "${out_dir}/privkey.pem" \
      --reloadcmd "$reload_cmd"
  ) || { c_danger "安装证书至 ${out_dir} 失败！"; ((dir_existed == 0)) && rm -rf -- "$out_dir" 2>/dev/null || true; return 1; }
  printf 'acme\n' >"${out_dir}/.mode" && chmod 644 "${out_dir}/.mode"
  set_cert_perms "$out_dir" || return 1

  ((dir_existed == 0)) && LAST_CREATED_CERT_DIR="$out_dir"
  SELECTED_CERT="${out_dir}/fullchain.pem"; SELECTED_KEY="${out_dir}/privkey.pem"
  SELECTED_SNI="$dom"; SELECTED_CERT_MODE="acme"
  c_tip "ACME 证书签发并配置自动续签完成。"
}

import_manual_cert() {
  ensure_dirs || return 1
  local c_path="" k_path="" sni_raw="" sni_slug=""
  ask_c "输入证书路径 (fullchain.pem，0 返回)" || return 2
  c_path="$REPLY"
  ask_c "输入私钥路径 (privkey.pem，0 返回)" || return 2
  k_path="$REPLY"
  verify_cert_pair "$c_path" "$k_path" || return 1

  local def_cn=""
  def_cn=$(_extract_cert_dns_sni "$c_path" || true)
  while true; do
    ask_c "输入具体连接域名 / SNI（不可含 *，0 返回）" "$def_cn" || return 2
    sni_raw="${REPLY//[[:space:]]/}"
    [[ $sni_raw == *'*'* ]] && { c_warn "通配符证书请填写具体子域名。"; continue; }
    if sanitize_domain "$sni_raw" >/dev/null 2>&1 || is_ipv4 "$sni_raw" || is_ipv6 "$sni_raw"; then
      break
    fi
    c_warn "域名或 IP 格式无效。"
  done

  if sanitize_domain "$sni_raw" >/dev/null 2>&1; then
    local cert_txt=""
    cert_txt=$(openssl x509 -in "$c_path" -noout -text 2>/dev/null </dev/null || true)
    if openssl x509 -in "$c_path" -noout -checkhost "$sni_raw" >/dev/null 2>&1 </dev/null; then
      :
    elif ! grep -qiF "$sni_raw" <<<"$cert_txt"; then
      c_warn "提示: 输入的 SNI (${sni_raw}) 未匹配到证书 SAN/CN。"
      confirm "仍继续导入？" || return 2
    fi
  elif ! openssl x509 -in "$c_path" -noout -checkip "$sni_raw" >/dev/null 2>&1 </dev/null; then
    c_warn "提示: 输入的 IP (${sni_raw}) 未匹配到证书 SAN IP。"
    confirm "仍继续导入？" || return 2
  fi

  sni_slug="${sni_raw//[^A-Za-z0-9._-]/_}"
  [[ -n $sni_slug ]] || sni_slug="imported.local"
  local out_dir="${CERT_DIR}/${sni_slug}" dir_existed=0
  [[ -d $out_dir ]] && dir_existed=1
  if [[ -f ${out_dir}/fullchain.pem ]] && ! [[ $c_path -ef ${out_dir}/fullchain.pem ]]; then
    c_warn "证书目录 ${out_dir} 已存在（当前类型: $(_fmt_cert_mode_label "$(get_cert_dir_mode "$out_dir")")）。"
    confirm "是否覆盖该目录？" || return 2
  fi
  mkdir -p "$out_dir"
  local tmp_c="${out_dir}/.fullchain.tmp.$$.pem" tmp_k="${out_dir}/.privkey.tmp.$$.pem"
  if ! [[ $c_path -ef ${out_dir}/fullchain.pem ]]; then
    install -m 644 -o root -g "$XRAY_GROUP" "$c_path" "$tmp_c" || { rm -f -- "$tmp_c" 2>/dev/null || true; c_danger "导入证书文件失败！"; return 1; }
  fi
  if ! [[ $k_path -ef ${out_dir}/privkey.pem ]]; then
    install -m 640 -o root -g "$XRAY_GROUP" "$k_path" "$tmp_k" || { rm -f -- "$tmp_c" "$tmp_k" 2>/dev/null || true; c_danger "导入私钥文件失败！"; return 1; }
  fi
  [[ -f $tmp_c ]] && { mv -f "$tmp_c" "${out_dir}/fullchain.pem" || { rm -f -- "$tmp_c" "$tmp_k" 2>/dev/null || true; c_danger "写入证书文件失败！"; return 1; }; }
  [[ -f $tmp_k ]] && { mv -f "$tmp_k" "${out_dir}/privkey.pem" || { rm -f -- "$tmp_k" 2>/dev/null || true; c_danger "写入私钥文件失败！"; return 1; }; }
  printf 'import\n' >"${out_dir}/.mode" && chmod 644 "${out_dir}/.mode"
  set_cert_perms "$out_dir" || return 1

  ((dir_existed == 0)) && LAST_CREATED_CERT_DIR="$out_dir"
  SELECTED_CERT="${out_dir}/fullchain.pem"; SELECTED_KEY="${out_dir}/privkey.pem"
  if sanitize_domain "$sni_raw" >/dev/null 2>&1; then
    SELECTED_SNI=$(sanitize_domain "$sni_raw")
  else
    SELECTED_SNI=$(_extract_cert_dns_sni "$SELECTED_CERT" || true)
  fi
  SELECTED_CERT_MODE="import"
  c_tip "外部证书校验通过并已托管至 ${out_dir}。"
}

issue_self_signed_cert() {
  ensure_dirs || return 1
  local def_ip="" cn=""
  def_ip=$(detect_public_ip 4 || true)
  while true; do
    ask_c "输入自签证书域名或服务器 IP (0 返回)" "${def_ip:-example.com}" || return 2
    cn="${REPLY//[[:space:]]/}"
    if sanitize_domain "$cn" >/dev/null 2>&1 || is_ipv4 "$cn" || is_ipv6 "$cn"; then
      break
    fi
    c_warn "域名或 IP 格式无效。"
  done

  local out_dir="${CERT_DIR}/self-${cn//[^A-Za-z0-9._-]/_}" dir_existed=0
  [[ -d $out_dir ]] && dir_existed=1
  if [[ -f ${out_dir}/fullchain.pem ]]; then
    c_warn "证书目录 ${out_dir} 已存在。"
    confirm "是否重新生成并覆盖？" || return 2
  fi
  mkdir -p "$out_dir"
  local san="DNS:${cn}" cn_line="CN = ${cn}"
  if is_ipv4 "$cn" || is_ipv6 "$cn"; then san="IP:${cn}"; fi
  if ((${#cn} > 64)); then
    cn_line="O = Xray Self-Signed"
  fi

  local ext_cfg="${RUN_TMP}/selfsign.cnf"
  cat <<CNF >"$ext_cfg"
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no
[req_distinguished_name]
${cn_line}
[v3_req]
subjectAltName = ${san}
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
CNF

  local tmp_k="${out_dir}/.privkey.tmp.$$.pem" tmp_c="${out_dir}/.fullchain.tmp.$$.pem"
  c_info "正在生成 ECC P-256 自签证书 (SAN: ${san})…"
  if openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 -keyout "$tmp_k" -out "$tmp_c" -config "$ext_cfg" >/dev/null 2>&1 \
    && mv -f "$tmp_k" "${out_dir}/privkey.pem" && mv -f "$tmp_c" "${out_dir}/fullchain.pem"; then
    printf 'self\n' >"${out_dir}/.mode" && chmod 644 "${out_dir}/.mode"
    set_cert_perms "$out_dir" || return 1
    ((dir_existed == 0)) && LAST_CREATED_CERT_DIR="$out_dir"
    SELECTED_CERT="${out_dir}/fullchain.pem"; SELECTED_KEY="${out_dir}/privkey.pem"
    if sanitize_domain "$cn" >/dev/null 2>&1; then
      SELECTED_SNI=$(sanitize_domain "$cn")
    else
      SELECTED_SNI=""
    fi
    SELECTED_CERT_MODE="self"
    c_tip "自签证书生成完成。"
    c_warn "自签证书无公共 CA 信任链，交付链接将自动附带 insecure 标记。"
    return 0
  fi
  rm -f -- "$tmp_k" "$tmp_c" 2>/dev/null || true
  ((dir_existed == 0)) && rm -rf -- "$out_dir" 2>/dev/null || true
  c_danger "OpenSSL 自签证书生成失败！"
  return 1
}

pick_or_create_cert() {
  SELECTED_CERT=""; SELECTED_KEY=""; SELECTED_SNI=""; SELECTED_CERT_MODE=""; LAST_CREATED_CERT_DIR=""
  ensure_dirs || return 1
  local certs=() d
  for d in "${CERT_DIR}"/*; do
    [[ -d $d && ! -L $d && -f ${d}/fullchain.pem && ! -L ${d}/fullchain.pem && -f ${d}/privkey.pem && ! -L ${d}/privkey.pem ]] && certs+=("$d")
  done

  while true; do
    echo
    c_important "TLS / Hysteria 2 需绑定证书与私钥。"
    local i n_reuse=${#certs[@]}
    local opt_acme=$((n_reuse + 1)) opt_imp=$((n_reuse + 2)) opt_self=$((n_reuse + 3))
    local idx_w=$((opt_self >= 10 ? 4 : 3)) badge=""
    for ((i = 0; i < n_reuse; i++)); do
      local bn tag_s
      bn=$(basename "${certs[$i]}")
      tag_s=$(_fmt_cert_mode_label "$(get_cert_dir_mode "${certs[$i]}")")
      printf -v badge '[%d]' $((i + 1))
      printf '  %-*s 复用证书: %s [%s]\n' "$idx_w" "$badge" "$bn" "$tag_s"
    done
    printf -v badge '[%d]' "$opt_acme"; printf '  %-*s ACME HTTP-01 自动申请\n' "$idx_w" "$badge"
    printf -v badge '[%d]' "$opt_imp";  printf '  %-*s 导入已有证书\n' "$idx_w" "$badge"
    printf -v badge '[%d]' "$opt_self"; printf '  %-*s 一键生成自签名证书\n' "$idx_w" "$badge"
    printf '  %-*s 返回\n' "$idx_w" "[0]"
    prompt_index "请选择 [0-${opt_self}]" "$opt_self" || return 2
    [[ $REPLY == "0" ]] && return 2

    if [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= n_reuse)); then
      d="${certs[$((REPLY - 1))]}"
      SELECTED_CERT="${d}/fullchain.pem"; SELECTED_KEY="${d}/privkey.pem"
      verify_cert_pair "$SELECTED_CERT" "$SELECTED_KEY" || return 1
      local bname
      bname=$(basename "$d")
      SELECTED_CERT_MODE=$(get_cert_dir_mode "$d")
      SELECTED_SNI=$(_extract_cert_dns_sni "$SELECTED_CERT" || true)
      if [[ -z $SELECTED_SNI && $SELECTED_CERT_MODE != "self" ]] && sanitize_domain "$bname" >/dev/null 2>&1; then
        SELECTED_SNI=$(sanitize_domain "$bname")
      fi
      set_cert_perms "$d" || return 1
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
  [[ ${1:-} =~ ^[1-9][0-9]{0,4}$ ]] && ((1 <= 10#$1 && 10#$1 <= 65535))
}

validate_uuid() {
  [[ ${1:-} =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

validate_tag() {
  [[ ${1:-} =~ ^[A-Za-z0-9._-]{1,32}$ ]]
}

default_public_listen() {
  if [[ -r /proc/net/if_inet6 ]] \
    && [[ $(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1) != "1" ]] \
    && [[ $(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0) != "1" ]] \
    && awk '$4 == "00" && $1 !~ /^0{31}1$/ {f=1; exit} END{exit !f}' /proc/net/if_inet6 2>/dev/null; then
    if ! command -v ip >/dev/null 2>&1 || [[ -n $(ip -6 route show default 2>/dev/null || true) ]]; then
      printf '::'
      return 0
    fi
  fi
  printf '0.0.0.0'
}

is_ipv4() {
  local ip="${1:-}" IFS='.'
  local -a o=()
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  read -r -a o <<<"$ip"
  ((${#o[@]} == 4)) || return 1
  local seg
  for seg in "${o[@]}"; do
    [[ $seg =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    ((seg >= 0 && seg <= 255)) || return 1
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
      for (i = 1; i <= 4; i++) if (v4[i] !~ /^(0|[1-9][0-9]{0,2})$/ || v4[i] + 0 > 255) exit 1
      max_hex = n - 1; max_segs = 7
    } else {
      max_hex = n; max_segs = 8
    }
    non_empty = 0
    for (i = 1; i <= max_hex; i++) {
      if (p[i] != "") {
        if (p[i] !~ /^[0-9A-Fa-f]{1,4}$/) exit 1
        non_empty++
      }
    }
    if (has_v4) non_empty++
    if (n_cc == 0 && (n != max_segs || non_empty != max_segs)) exit 1
    if (n_cc == 1 && non_empty > max_segs - 1) exit 1
    exit 0
  }'
}

_port_in_use() {
  local proto="$1" port="$((10#$2))"
  if command -v ss >/dev/null 2>&1; then
    local flag="-ltnH"
    [[ $proto == "udp" ]] && flag="-lunH"
    ss "$flag" 2>/dev/null | awk -v p="$port" '$4 ~ ("[:.]" p "$"){f=1} END{exit !f}'
  elif command -v netstat >/dev/null 2>&1; then
    local flag="-ltn"
    [[ $proto == "udp" ]] && flag="-lun"
    netstat "$flag" 2>/dev/null | awk -v p="$port" 'NR>2 && $4 ~ ("[:.]" p "$"){f=1} END{exit !f}'
  else
    return 1
  fi
}
port_in_use_tcp() { _port_in_use tcp "$1"; }
port_in_use_udp() { _port_in_use udp "$1"; }
url_encode()      { jq -rn --arg v "${1:-}" '$v | @uri'; }

format_host_port() {
  if is_ipv6 "$1"; then printf '[%s]:%s' "$1" "$2"; else printf '%s:%s' "$1" "$2"; fi
}

detect_public_ip() {
  local ver="${1:-4}" u="" ip="" cache_file=""
  if [[ -n ${RUN_TMP:-} && -d $RUN_TMP ]]; then
    cache_file="${RUN_TMP}/ip${ver}.cache"
    if [[ -s $cache_file ]]; then
      ip=$(tr -d '[:space:]' <"$cache_file" 2>/dev/null || true)
      if [[ -n $ip ]]; then printf '%s' "$ip"; return 0; fi
    fi
  fi
  if [[ $ver == 4 && -n $CACHED_IP4 ]]; then printf '%s' "$CACHED_IP4"; return 0; fi
  if [[ $ver == 6 && -n $CACHED_IP6 ]]; then printf '%s' "$CACHED_IP6"; return 0; fi
  local urls=("https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com")
  [[ $ver == 6 ]] && urls=("https://api64.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com")

  for u in "${urls[@]}"; do
    ip=$(curl "-${ver}fsSL" --connect-timeout 3 --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ $ver == 4 ]] && is_ipv4 "$ip"; then
      CACHED_IP4="$ip"
      [[ -n $cache_file ]] && printf '%s' "$ip" >"$cache_file" 2>/dev/null || true
      printf '%s' "$ip"; return 0
    elif [[ $ver == 6 ]] && is_ipv6 "$ip"; then
      CACHED_IP6="$ip"
      [[ -n $cache_file ]] && printf '%s' "$ip" >"$cache_file" 2>/dev/null || true
      printf '%s' "$ip"; return 0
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
    elif .protocol == "socks" then
      if (.settings.udp // false) then "tcp/udp" else "tcp" end
    elif (.streamSettings.network // "raw") == "xhttp" and (.streamSettings.security // "none") == "tls" then
      ((.streamSettings.tlsSettings.alpn // []) | map(tostring)) as $a
      | if ($a | any(. == "h3")) then
          if ($a | all(. == "h3")) then "udp" else "tcp/udp" end
        else "tcp" end
    else "tcp" end;
'

get_inbound_l4_needs() {
  jq -r "${JQ_L4_DEF} l4" <<<"$1" 2>/dev/null || echo "tcp"
}

_listens_overlap() {
  local l1="${1:-0.0.0.0}" l2="${2:-0.0.0.0}"
  [[ -n $l1 ]] || l1="0.0.0.0"
  [[ -n $l2 ]] || l2="0.0.0.0"
  [[ $l1 == "$l2" || $l1 == "::" || $l2 == "::" ]] && return 0
  if [[ $l1 == "0.0.0.0" ]] && is_ipv4 "$l2"; then return 0; fi
  if [[ $l2 == "0.0.0.0" ]] && is_ipv4 "$l1"; then return 0; fi
  return 1
}

_listen_covers() {
  local src="${1:-}" dst="${2:-}"
  [[ -n $src ]] || return 1
  [[ -n $dst ]] || dst="::"
  [[ $src == "::" || $src == "$dst" ]] && return 0
  if [[ $src == "0.0.0.0" ]] && is_ipv4 "$dst"; then return 0; fi
  return 1
}

check_port_conflict() {
  local port="$((10#$1))" need_l4="$2" ignore_tag="${3:-}" target_listen="${4:-::}" conflict_msg="" ignore_active_l4="" ignore_listen=""
  if [[ -n $ignore_tag && -f $XRAY_CONFIG ]] && svc_ctl is-active 2>/dev/null; then
    local ig_rec=""
    ig_rec=$(jq -r --arg t "$ignore_tag" --argjson p "$port" "${JQ_L4_DEF}"'
      (.inbounds // [])[] | select(.tag == $t and .port == $p) | "\(l4)\u001f\(.listen // "0.0.0.0")"
    ' "$XRAY_CONFIG" 2>/dev/null | head -n 1 || true)
    if [[ -n $ig_rec ]]; then
      ignore_active_l4="${ig_rec%%$'\x1f'*}"
      ignore_listen="${ig_rec#*$'\x1f'}"
      _listen_covers "$ignore_listen" "$target_listen" || ignore_active_l4=""
    fi
  fi
  [[ $need_l4 == *tcp* && $ignore_active_l4 != *tcp* ]] && port_in_use_tcp "$port" && conflict_msg="本机已有进程监听 ${port}/tcp"
  [[ $need_l4 == *udp* && $ignore_active_l4 != *udp* ]] && port_in_use_udp "$port" && conflict_msg="${conflict_msg:+${conflict_msg}；}本机已有进程监听 ${port}/udp"

  local tag inb_l4 state_tag inb_listen
  while IFS=$'\x1f' read -r tag inb_l4 state_tag inb_listen; do
    [[ -n $tag && $tag != "$ignore_tag" ]] || continue
    [[ $inb_l4 == "$need_l4" || $inb_l4 == "tcp/udp" || $need_l4 == "tcp/udp" ]] || continue
    _listens_overlap "$target_listen" "$inb_listen" || continue
    conflict_msg="${conflict_msg:+${conflict_msg}；}与节点 [${tag}(${state_tag}/${inb_l4}/${inb_listen})] 冲突"
  done < <(
    [[ -s $XRAY_CONFIG ]] && jq -r --argjson p "$port" "${JQ_L4_DEF}"'
      (.inbounds // [])[] | select(.port == $p) | "\(.tag)\u001f\(l4)\u001f启用\u001f\(.listen // "0.0.0.0")"
    ' "$XRAY_CONFIG" 2>/dev/null || true
    [[ -s $XRAY_STATE ]] && jq -r --argjson p "$port" "${JQ_L4_DEF}"'
      (.disabled // [])[] | select(.port == $p) | "\(.tag)\u001f\(l4)\u001f停用\u001f\(.listen // "0.0.0.0")"
    ' "$XRAY_STATE" 2>/dev/null || true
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
  local def_port="$1" need_l4="$2" ignore_tag="${3:-}" target_listen="${4:-::}"
  while true; do
    ask_c "监听端口 (1-65535，0 返回)" "$def_port" || return 2
    validate_port "$REPLY" || { c_warn "端口无效，请输入 1-65535 整数（不可含前导零）。"; continue; }
    WIZ_PORT="$((10#$REPLY))"
    if ! check_port_conflict "$WIZ_PORT" "$need_l4" "$ignore_tag" "$target_listen"; then
      confirm "仍使用端口 ${WIZ_PORT}？" || continue
    fi
    return 0
  done
}

build_vless_inbound() {
  local tag="$1" port="$((10#$2))" uuid="$3" flow="$4" dec="$5" net="$6" sec="$7" \
        x_path="$8" x_alpn="$9" r_target="${10}" r_sni="${11}" r_priv="${12}" r_sid="${13}" \
        cert="${14}" key="${15}" t_sni="${16}" listen="${17:-}"
  [[ -n $listen ]] || listen=$(default_public_listen)
  if [[ -n $t_sni ]]; then
    t_sni=$(sanitize_domain "$t_sni" 2>/dev/null) || t_sni=""
  fi
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" --arg uuid "$uuid" --arg flow "$flow" \
    --arg dec "$dec" --arg net "$net" --arg sec "$sec" \
    --arg x_path "$x_path" --arg x_alpn "$x_alpn" \
    --arg r_target "$r_target" --arg r_sni "$r_sni" --arg r_priv "$r_priv" --arg r_sid "$r_sid" \
    --arg cert "$cert" --arg key "$key" --arg t_sni "$t_sni" \
    '{
      tag: $tag,
      listen: $listen,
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
      ),
      sniffing: {
        enabled: true,
        destOverride: ["http", "tls", "quic"]
      }
    }'
}

build_hysteria_inbound() {
  local tag="$1" port="$((10#$2))" auth="$3" cert="$4" key="$5" sni="$6" listen="${7:-}"
  [[ -n $listen ]] || listen=$(default_public_listen)
  if [[ -n $sni ]]; then
    sni=$(sanitize_domain "$sni" 2>/dev/null) || sni=""
  fi
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" --arg auth "$auth" \
    --arg cert "$cert" --arg key "$key" --arg sni "$sni" \
    '{
      tag: $tag,
      listen: $listen,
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
      },
      sniffing: {
        enabled: true,
        destOverride: ["http", "tls", "quic"]
      }
    }'
}

_resolve_socks_udp_ip() {
  local listen="$1"
  if [[ $listen == "127.0.0.1" || $listen == "::1" ]]; then
    printf '%s' "$listen"
    return 0
  fi
  if [[ $listen != "0.0.0.0" && $listen != "::" && -n $listen ]]; then
    printf '%s' "$listen"
    return 0
  fi
  if [[ $listen == "::" ]]; then
    local strat=""
    strat=$(get_outbound_ip_strategy 2>/dev/null || echo "AsIs")
    if [[ $strat == "UseIPv6" || $strat == "UseIPv6v4" ]]; then
      detect_public_ip 6 2>/dev/null && return 0
      detect_public_ip 4 2>/dev/null && return 0
    else
      detect_public_ip 4 2>/dev/null && return 0
      detect_public_ip 6 2>/dev/null && return 0
    fi
    return 1
  fi
  detect_public_ip 4 2>/dev/null && return 0
  return 1
}

build_socks_inbound() {
  local tag="$1" listen="$2" port="$((10#$3))" auth="$4" user="$5" pass="$6"
  local udp_flag=true udp_ip=""
  if [[ $listen != "127.0.0.1" ]]; then
    udp_ip=$(_resolve_socks_udp_ip "$listen" || true)
    if [[ -z $udp_ip ]]; then
      udp_flag=false
      c_warn "未能探测到公网 IP，Socks5 UDP 转发已自动禁用。" >&2
    elif [[ $listen == "::" ]]; then
      c_info "双栈 Socks5 (::) UDP Associate 返回地址已设为: ${udp_ip}" >&2
    fi
  fi
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg auth "$auth" --arg user "$user" --arg pass "$pass" \
    --argjson udp "$udp_flag" --arg udp_ip "$udp_ip" \
    '{
      tag: $tag,
      listen: $listen,
      port: $port,
      protocol: "socks",
      settings: (
        {auth: $auth, udp: $udp}
        + (if ($udp and $udp_ip != "") then {ip: $udp_ip} else {} end)
        + (if $auth == "password" then {accounts: [{user: $user, pass: $pass}]} else {} end)
      ),
      sniffing: {
        enabled: true,
        destOverride: ["http", "tls", "quic"]
      }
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

_commit_updated_inbound() {
  local state_flag="$1" old_tag="$2" new_inb="$3" new_meta="$4"
  ensure_base_files
  local new_tag new_cfg new_state
  new_tag=$(jq -r '.tag' <<<"$new_inb")
  if [[ $old_tag == "$new_tag" ]]; then
    new_state=$(jq --arg t "$old_tag" --argjson m "$new_meta" '.meta[$t] = $m' "$XRAY_STATE")
  else
    new_state=$(jq --arg ot "$old_tag" --arg nt "$new_tag" --argjson m "$new_meta" \
      'del(.meta[$ot]) | .meta[$nt] = $m' "$XRAY_STATE")
  fi
  if [[ $state_flag == "active" ]]; then
    new_cfg=$(jq --arg ot "$old_tag" --argjson inb "$new_inb" \
      '.inbounds |= map(if .tag == $ot then $inb else . end)' "$XRAY_CONFIG")
    commit_tx "$new_cfg" "$new_state"
  else
    new_state=$(jq --arg ot "$old_tag" --argjson inb "$new_inb" \
      '.disabled |= map(if .tag == $ot then $inb else . end)' <<<"$new_state")
    commit_state_only "$new_state"
  fi
}

_format_stack_desc() {
  local proto="$1" net="$2" sec="$3" dec="$4"
  case "$proto" in
    vless)
      if [[ $dec != "none" && -n $dec ]]; then
        if [[ $sec != "none" && -n $sec ]]; then
          printf 'VLESS/%s/%s+Encryption' "${net^^}" "${sec^^}"
        else
          printf 'VLESS/%s/Encryption' "${net^^}"
        fi
      else
        printf 'VLESS/%s/%s' "${net^^}" "${sec^^}"
      fi
      ;;
    hysteria) printf 'Hysteria 2' ;;
    *) printf '%s' "${proto^^}" ;;
  esac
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
        [[ -n $r_pbk ]] || r_pbk="MISSING_REALITY_PBK"
        q+="&sni=$(url_encode "$r_sni")&fp=chrome&pbk=$(url_encode "$r_pbk")&sid=$(url_encode "$r_sid")"
      elif [[ $sec == "tls" ]]; then
        local t_sni t_alpn cert_path c_mode
        t_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
        t_alpn=$(jq -r '(.streamSettings.tlsSettings.alpn // []) | join(",")' <<<"$inb")
        cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")
        c_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
        [[ -n $t_sni ]] && sanitize_domain "$t_sni" >/dev/null 2>&1 && q+="&sni=$(url_encode "$t_sni")"
        [[ -n $t_alpn ]] && q+="&alpn=$(url_encode "$t_alpn")"
        if is_inbound_self_signed "$c_mode" "$cert_path"; then
          local fp_sha256=""
          fp_sha256=$(_cert_sha256_pin "$cert_path" || true)
          [[ -n $fp_sha256 ]] && q+="&pcs=$(url_encode "$fp_sha256")"
          q+="&allowInsecure=1"
        fi
      fi

      if [[ $net == "xhttp" ]]; then
        local x_mode x_path x_host
        x_mode=$(jq -r '.streamSettings.xhttpSettings.mode // "auto"' <<<"$inb")
        x_path=$(jq -r '.streamSettings.xhttpSettings.path // "/"' <<<"$inb")
        x_host=$(jq -r '.streamSettings.xhttpSettings.host // ""' <<<"$inb")
        q+="&mode=$(url_encode "$x_mode")&path=$(url_encode "$x_path")"
        [[ -n $x_host ]] && q+="&host=$(url_encode "$x_host")"
      fi

      uuid=$(jq -r '.settings.clients[0].id // ""' <<<"$inb")
      flow=$(jq -r '.settings.clients[0].flow // ""' <<<"$inb")
      [[ -n $flow ]] && q+="&flow=$(url_encode "$flow")"
      printf 'vless://%s@%s?%s#%s' "$uuid" "$hp" "$q" "$(url_encode "$tag")"
      ;;
    hysteria)
      local auth h_sni cert_path c_mode hy_q=""
      auth=$(jq -r '.settings.users[0].auth // ""' <<<"$inb")
      h_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
      cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")
      c_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
      [[ -n $h_sni ]] && sanitize_domain "$h_sni" >/dev/null 2>&1 && hy_q="sni=$(url_encode "$h_sni")"
      if is_inbound_self_signed "$c_mode" "$cert_path"; then
        local fp_sha256=""
        fp_sha256=$(_cert_sha256_pin "$cert_path" || true)
        [[ -n $fp_sha256 ]] && hy_q="${hy_q:+${hy_q}&}pinSHA256=$(url_encode "$fp_sha256")"
        hy_q="${hy_q:+${hy_q}&}insecure=1"
      fi
      printf 'hy2://%s@%s%s#%s' "$(url_encode "$auth")" "$hp" "${hy_q:+/?${hy_q}}" "$(url_encode "$tag")"
      ;;
    socks)
      local auth_m u p
      auth_m=$(jq -r '.settings.auth // "noauth"' <<<"$inb")
      if [[ $auth_m == "noauth" ]]; then
        printf 'socks://%s#%s' "$hp" "$(url_encode "$tag")"
      else
        u=$(jq -r '.settings.accounts[0].user // ""' <<<"$inb")
        p=$(jq -r '.settings.accounts[0].pass // ""' <<<"$inb")
        printf 'socks://%s:%s@%s#%s' "$(url_encode "$u")" "$(url_encode "$p")" "$hp" "$(url_encode "$tag")"
      fi
      ;;
  esac
}

_print_inbound_config_kv() {
  local inb="$1" state_flag="$2"
  local proto port listen net sec dec l4_need stack_desc status_txt
  proto=$(jq -r '.protocol' <<<"$inb")
  port=$(jq -r '.port' <<<"$inb")
  listen=$(jq -r '.listen // "0.0.0.0"' <<<"$inb")
  net=$(jq -r '.streamSettings.network // "raw"' <<<"$inb")
  sec=$(jq -r '.streamSettings.security // "none"' <<<"$inb")
  dec=$(jq -r '.settings.decryption // "none"' <<<"$inb")
  l4_need=$(get_inbound_l4_needs "$inb")
  stack_desc=$(_format_stack_desc "$proto" "$net" "$sec" "$dec")
  if [[ $state_flag == "active" ]]; then
    status_txt="${G}${CH_ON}${N} 启用"
  else
    status_txt="${Y}${CH_OFF}${N} 停用"
  fi

  ui_kv "状态" "$status_txt"
  ui_kv "协议" "${stack_desc} (${l4_need})"
  ui_kv "监听" "$(format_host_port "$listen" "$port")"

  case "$proto" in
    vless)
      local uuid flow
      uuid=$(jq -r '.settings.clients[0].id // ""' <<<"$inb")
      flow=$(jq -r '.settings.clients[0].flow // ""' <<<"$inb")
      ui_kv "UUID" "$uuid"
      [[ -n $flow ]] && ui_kv "流控" "$flow"
      if [[ $sec == "reality" ]]; then
        ui_kv "伪装目标" "$(jq -r '.streamSettings.realitySettings.target // ""' <<<"$inb")"
        ui_kv "SNI" "$(jq -r '.streamSettings.realitySettings.serverNames[0] // ""' <<<"$inb")"
        ui_kv "ShortID" "$(jq -r '.streamSettings.realitySettings.shortIds[0] // ""' <<<"$inb")"
      elif [[ $sec == "tls" ]]; then
        local alpn sni cert
        alpn=$(jq -r '(.streamSettings.tlsSettings.alpn // []) | join(",")' <<<"$inb")
        sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
        cert=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")
        [[ -n $alpn ]] && ui_kv "ALPN" "$alpn"
        [[ -n $sni ]] && ui_kv "SNI" "$sni"
        [[ -n $cert ]] && ui_kv "证书" "$(basename "$(dirname "$cert")")"
      fi
      if [[ $dec != "none" ]]; then
        ui_kv "加密" "ML-KEM-768 xorpub"
      fi
      if [[ $net == "xhttp" ]]; then
        local xp xm xh
        xp=$(jq -r '.streamSettings.xhttpSettings.path // "/"' <<<"$inb")
        xm=$(jq -r '.streamSettings.xhttpSettings.mode // "auto"' <<<"$inb")
        xh=$(jq -r '.streamSettings.xhttpSettings.host // ""' <<<"$inb")
        ui_kv "路径" "${xp} (${xm})"
        [[ -n $xh ]] && ui_kv "Host" "$xh"
      fi
      ;;
    hysteria)
      local hsni hcert hauth
      hsni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
      hcert=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")
      hauth=$(jq -r '.settings.users[0].auth // ""' <<<"$inb")
      ui_kv "认证密钥" "$hauth"
      [[ -n $hsni ]] && ui_kv "SNI" "$hsni"
      [[ -n $hcert ]] && ui_kv "证书" "$(basename "$(dirname "$hcert")")"
      ;;
    socks)
      local sa su
      sa=$(jq -r '.settings.auth // "noauth"' <<<"$inb")
      if [[ $sa == "password" ]]; then
        su=$(jq -r '.settings.accounts[0].user // ""' <<<"$inb")
        ui_kv "认证" "密码 (${su})"
      else
        ui_kv "认证" "免认证"
      fi
      ;;
  esac
  return 0
}

print_inbound_delivery() {
  local tag="$1" rec="" state_flag="" inb="" meta=""
  rec=$(find_inbound_record "$tag") || { c_warn "未找到节点: ${tag}"; return 1; }
  state_flag="${rec%%$'\x1f'*}"
  inb="${rec#*$'\x1f'}"
  meta=$(jq -c --arg t "$tag" '.meta[$t] // {}' "$XRAY_STATE" 2>/dev/null || echo "{}")

  local port listen sec l4_need cert_mode cert_path dec
  port=$(jq -r '.port' <<<"$inb")
  listen=$(jq -r '.listen // "0.0.0.0"' <<<"$inb")
  sec=$(jq -r '.streamSettings.security // "none"' <<<"$inb")
  dec=$(jq -r '.settings.decryption // "none"' <<<"$inb")
  l4_need=$(get_inbound_l4_needs "$inb")
  cert_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
  cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")

  header "节点详情 · ${tag}"
  _print_inbound_config_kv "$inb" "$state_flag"
  echo

  [[ $dec != "none" ]] && c_info "VLESS Encryption 长参数已执行 URL 编码。"
  if [[ $sec == "reality" ]] && [[ -z $(jq -r '.reality_pbk // ""' <<<"$meta") ]]; then
    c_warn "缺少 REALITY 公钥元数据 (reality_pbk)，请轮换密钥以补全分享链接。"
  fi
  if is_inbound_self_signed "$cert_mode" "$cert_path"; then
    c_warn "自签证书已自动附带 insecure 标记。"
  fi
  [[ $listen != "127.0.0.1" ]] && c_tip "请放行端口: ${port}/${l4_need}"

  local -a hosts=()
  if [[ $listen == "127.0.0.1" ]]; then
    hosts=("127.0.0.1")
  elif [[ $listen != "0.0.0.0" && $listen != "::" ]]; then
    hosts=("$listen")
  else
    local t_sni=""
    [[ $sec == "tls" ]] && t_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
    if [[ -n $t_sni ]] && sanitize_domain "$t_sni" >/dev/null 2>&1 && ! is_inbound_self_signed "$cert_mode" "$cert_path"; then
      hosts=("$t_sni")
    else
      local ip4="" ip6="" ip_pref=""
      ip_pref=$(get_outbound_ip_strategy)
      if [[ $listen == "::" && ( $ip_pref == "UseIPv6v4" || $ip_pref == "UseIPv6" ) ]]; then
        ip6=$(detect_public_ip 6 || true)
        ip4=$(detect_public_ip 4 || true)
        [[ -n $ip6 ]] && hosts+=("$ip6")
        [[ -n $ip4 ]] && hosts+=("$ip4")
      else
        ip4=$(detect_public_ip 4 || true)
        [[ -n $ip4 ]] && hosts+=("$ip4")
        if [[ $listen == "::" ]]; then
          ip6=$(detect_public_ip 6 || true)
          [[ -n $ip6 ]] && hosts+=("$ip6")
        fi
      fi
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

# ───────── [Sec 10] 极简 5 入口交互菜单 ─────────
_cleanup_acme_cert_files() {
  local dom="$1"
  [[ -n $dom ]] || return 0
  if [[ -x $ACME_BIN ]]; then
    (
      exec 9>&- 2>/dev/null || true
      [[ -d "/root/.acme.sh/${dom}_ecc" ]] && "$ACME_BIN" --remove -d "$dom" --ecc >/dev/null 2>&1 || true
      [[ -d "/root/.acme.sh/${dom}" ]] && "$ACME_BIN" --remove -d "$dom" >/dev/null 2>&1 || true
    ) || true
  fi
  rm -rf -- "/root/.acme.sh/${dom}_ecc" "/root/.acme.sh/${dom}" 2>/dev/null || true
}

_wiz_pick_cert() {
  local rc=0
  pick_or_create_cert || rc=$?
  ((rc == 0)) && return 0
  ((rc == 2)) || pause
  return 1
}

_prompt_xhttp_alpn() {
  while true; do
    echo
    printf '  [1] HTTP/2 (TCP, 兼容 CDN)\n'
    printf '  [2] HTTP/3 (UDP/QUIC 直连)\n'
    printf '  [0] 返回\n'
    prompt_key "选择传输协议 [0-2]" || return 1
    case "$REPLY" in
      0) return 1 ;;
      1) SELECTED_XHTTP_ALPN="h2"; SELECTED_XHTTP_L4="tcp"; return 0 ;;
      2) SELECTED_XHTTP_ALPN="h3"; SELECTED_XHTTP_L4="udp"; return 0 ;;
      *) c_warn "无效选项，请输入 0-2。" ;;
    esac
  done
}

_prompt_xhttp_path() {
  local def="${1:-/$(gen_hex 4)}" p=""
  while true; do
    ask_c "XHTTP 路径 (0 返回)" "$def" || return 1
    p="$REPLY"
    if [[ $p =~ [[:space:]?#] || $p =~ [[:cntrl:]] ]]; then
      c_warn "路径不可包含空格、?、# 或控制字符。"
      continue
    fi
    [[ $p == /* ]] || p="/${p}"
    REPLY="$p"
    return 0
  done
}

_prompt_reality_target_and_sni() {
  local def_t="${1:-www.apple.com:443}" def_s="${2:-}" t="" h="" p="" s=""
  while true; do
    ask_c "伪装目标站 (target，默认自动补 :443，0 返回)" "$def_t" || return 1
    t="$REPLY"
    if [[ $t =~ [[:space:]] || $t =~ [[:cntrl:]] || $t == *://* || $t == */* ]]; then
      c_warn "目标站格式无效（不可含空白或协议路径，示例: www.apple.com:443）。"
      continue
    fi
    if is_ipv6 "$t"; then
      h="$t"
      t="[${t}]:443"
      break
    elif [[ $t =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
      h="${BASH_REMATCH[1]}"; p="${BASH_REMATCH[2]}"
      is_ipv6 "$h" && validate_port "$p" && break
    elif [[ $t == *:* && $t != *:*:* ]]; then
      h="${t%%:*}"; p="${t#*:}"
      if { sanitize_domain "$h" >/dev/null 2>&1 || is_ipv4 "$h"; } && validate_port "$p"; then
        break
      fi
    elif sanitize_domain "$t" >/dev/null 2>&1 || is_ipv4 "$t"; then
      h="$t"; t="${t}:443"
      break
    fi
    c_warn "目标站格式无效（示例: www.apple.com 或 www.apple.com:443）。"
  done
  local s_def=""
  sanitize_domain "$h" >/dev/null 2>&1 && s_def=$(sanitize_domain "$h")
  [[ $t == "$def_t" && -n $def_s ]] && s_def="$def_s"
  while true; do
    ask_c "SNI 域名 (0 返回)" "$s_def" || return 1
    s="$REPLY"
    if [[ ! $s =~ [[:space:]] && ! $s =~ [[:cntrl:]] && $s != *://* && $s != */* && $s != *:* ]] \
      && sanitize_domain "$s" >/dev/null 2>&1; then
      SELECTED_REALITY_TARGET="$t"
      SELECTED_REALITY_SNI=$(sanitize_domain "$s")
      return 0
    fi
    c_warn "SNI 域名格式无效（需合法域名，不可含空格或端口）。"
  done
}

_prompt_socks_creds() {
  local def_u="${1:-user_$(gen_hex 2)}" def_p="${2:-$(gen_pass 16)}" u="" p=""
  while true; do
    ask_c "用户名 (0 返回)" "$def_u" || return 1
    u="$REPLY"
    if [[ $u =~ [[:space:]:] || $u =~ [[:cntrl:]] ]]; then
      c_warn "用户名不可包含空格、冒号(:)或控制字符。"
      continue
    fi
    break
  done
  while true; do
    ask_c "密码 (0 返回)" "$def_p" || return 1
    p="$REPLY"
    if [[ $p =~ [[:cntrl:]] ]]; then
      c_warn "密码不可包含控制字符。"
      continue
    fi
    SELECTED_SOCKS_USER="$u"
    SELECTED_SOCKS_PASS="$p"
    return 0
  done
}

wizard_add_node() {
  [[ -x $XRAY_BIN ]] || {
    c_warn "尚未安装 Xray-core 内核，请先在 [5] 系统运维 安装内核。"
    sleep_frac 1.0
    return 0
  }
  ensure_base_files

  local preset=""
  while true; do
    header "新建节点"
    printf '  VLESS 协议\n'
    printf '  [1] %-38s %s\n' "VLESS + RAW + REALITY"                "免域名伪装直连 (推荐)"
    printf '  [2] %-38s %s\n' "VLESS + RAW + Encryption"             "后量子加密免证书"
    printf '  [3] %-38s %s\n' "VLESS + XHTTP + TLS"                  "支持 HTTP/2 CDN 与 H3"
    printf '  [4] %-38s %s\n' "VLESS + XHTTP + Encryption"           "XHTTP 后量子加密免证书"
    printf '  [5] %-38s %s\n' "VLESS + RAW + Encryption + REALITY"   "后量子加密 + REALITY 伪装"
    printf '  [6] %-38s %s\n' "VLESS + XHTTP + Encryption + REALITY" "XHTTP 后量子加密 + REALITY"
    ui_section "其他协议"
    printf '  [7] %-38s %s\n' "Hysteria 2"                           "QUIC 高速传输"
    printf '  [8] %-38s %s\n' "Socks5"                               "本地或认证代理"
    echo
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-8]" || return 0
    preset="$REPLY"
    case "$preset" in
      0) return 0 ;;
      1 | 2 | 3 | 4 | 5 | 6 | 7 | 8) break ;;
      *) c_warn "无效选项，请输入 0-8。"; sleep_frac 0.4 ;;
    esac
  done

  local inb_json="" tag="" uuid="" pair="" enc_pair="" dec="none" c_enc="" r_pbk="" c_mode="" x_path=""
  local SELECTED_XHTTP_ALPN="" SELECTED_XHTTP_L4="" SELECTED_REALITY_TARGET="" SELECTED_REALITY_SNI=""
  local SELECTED_SOCKS_USER="" SELECTED_SOCKS_PASS=""
  LAST_CREATED_CERT_DIR=""
  case "$preset" in
    1) # VLESS + RAW + REALITY + Vision
      choose_port 443 tcp || return 0
      _prompt_reality_target_and_sni "www.apple.com:443" || return 0
      pair=$(gen_reality_keypair) || { pause; return 0; }
      r_pbk="${pair#*$'\t'}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "xtls-rprx-vision" "none" \
        "raw" "reality" "" "" "$SELECTED_REALITY_TARGET" "$SELECTED_REALITY_SNI" "${pair%%$'\t'*}" "$(gen_hex 4)" "" "" "")
      ;;
    2) # VLESS + RAW + Encryption + Vision
      choose_port 8443 tcp || return 0
      pair=$(gen_vlessenc_xorpub_pair) || { pause; return 0; }
      dec="${pair%%$'\t'*}"
      c_enc="${pair#*$'\t'}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "xtls-rprx-vision" "$dec" \
        "raw" "none" "" "" "" "" "" "" "" "" "")
      ;;
    3) # VLESS + XHTTP + TLS (H2 TCP / H3 UDP)
      _prompt_xhttp_alpn || return 0
      choose_port 443 "$SELECTED_XHTTP_L4" || return 0
      _prompt_xhttp_path "/$(gen_hex 4)" || return 0
      x_path="$REPLY"
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "" "none" \
        "xhttp" "tls" "$x_path" "$SELECTED_XHTTP_ALPN" "" "" "" "" "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI")
      ;;
    4) # VLESS + XHTTP + Encryption (无 TLS、无 Vision)
      choose_port 8080 tcp || return 0
      _prompt_xhttp_path "/$(gen_hex 4)" || return 0
      x_path="$REPLY"
      pair=$(gen_vlessenc_xorpub_pair) || { pause; return 0; }
      dec="${pair%%$'\t'*}"
      c_enc="${pair#*$'\t'}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "" "$dec" \
        "xhttp" "none" "$x_path" "" "" "" "" "" "" "" "")
      ;;
    5) # VLESS + RAW + Encryption + REALITY + Vision
      choose_port 443 tcp || return 0
      _prompt_reality_target_and_sni "www.apple.com:443" || return 0
      pair=$(gen_reality_keypair) || { pause; return 0; }
      r_pbk="${pair#*$'\t'}"
      enc_pair=$(gen_vlessenc_xorpub_pair) || { pause; return 0; }
      dec="${enc_pair%%$'\t'*}"
      c_enc="${enc_pair#*$'\t'}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "xtls-rprx-vision" "$dec" \
        "raw" "reality" "" "" "$SELECTED_REALITY_TARGET" "$SELECTED_REALITY_SNI" "${pair%%$'\t'*}" "$(gen_hex 4)" "" "" "")
      ;;
    6) # VLESS + XHTTP + Encryption + REALITY (无 Vision)
      choose_port 443 tcp || return 0
      _prompt_xhttp_path "/$(gen_hex 4)" || return 0
      x_path="$REPLY"
      _prompt_reality_target_and_sni "www.apple.com:443" || return 0
      pair=$(gen_reality_keypair) || { pause; return 0; }
      r_pbk="${pair#*$'\t'}"
      enc_pair=$(gen_vlessenc_xorpub_pair) || { pause; return 0; }
      dec="${enc_pair%%$'\t'*}"
      c_enc="${enc_pair#*$'\t'}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_inbound "$tag" "$WIZ_PORT" "$uuid" "" "$dec" \
        "xhttp" "reality" "$x_path" "" "$SELECTED_REALITY_TARGET" "$SELECTED_REALITY_SNI" "${pair%%$'\t'*}" "$(gen_hex 4)" "" "" "")
      ;;
    7) # Hysteria 2
      get_local_version >/dev/null
      if [[ $LOCAL_VER =~ ^[0-9] ]] && ! ver_ge "$LOCAL_VER" "26.0.0"; then
        c_warn "当前 Xray-core v${LOCAL_VER} 可能不支持原生 hysteria（建议 >= v26.x）。"
        confirm "仍继续创建 Hysteria 2 节点？" || return 0
      fi
      choose_port 8443 udp || return 0
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      tag=$(alloc_unique_tag "hy2" "$WIZ_PORT")
      inb_json=$(build_hysteria_inbound "$tag" "$WIZ_PORT" "$(gen_pass 20)" "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI")
      ;;
    8) # Socks5
      choose_port 1080 tcp/udp || return 0
      local s_listen="127.0.0.1" s_auth="noauth" s_user="" s_pass=""
      while true; do
        echo
        printf '  [1] 仅本机监听 (127.0.0.1，免认证)\n'
        printf '  [2] 允许公网访问 (密码认证)\n'
        printf '  [0] 返回\n'
        prompt_key "选择访问范围 [0-2]" || return 0
        case "$REPLY" in
          0) return 0 ;;
          1) break ;;
          2)
            s_listen=$(default_public_listen)
            s_auth="password"
            _prompt_socks_creds || return 0
            s_user="$SELECTED_SOCKS_USER"
            s_pass="$SELECTED_SOCKS_PASS"
            break
            ;;
          *) c_warn "无效选项，请输入 0-2。" ;;
        esac
      done
      tag=$(alloc_unique_tag "socks" "$WIZ_PORT")
      inb_json=$(build_socks_inbound "$tag" "$s_listen" "$WIZ_PORT" "$s_auth" "$s_user" "$s_pass")
      ;;
  esac

  if commit_new_inbound "$inb_json" "$c_enc" "$r_pbk" "$c_mode"; then
    LAST_CREATED_CERT_DIR=""
    print_inbound_delivery "$tag"
  elif [[ -n ${LAST_CREATED_CERT_DIR:-} && -d $LAST_CREATED_CERT_DIR ]]; then
    if (($(count_cert_refs "${LAST_CREATED_CERT_DIR}/fullchain.pem") == 0)); then
      local c_dom=""
      c_dom=$(basename "$LAST_CREATED_CERT_DIR")
      [[ $c_mode == "acme" ]] && _cleanup_acme_cert_files "$c_dom"
      rm -rf -- "$LAST_CREATED_CERT_DIR" 2>/dev/null || true
      c_info "已清理未提交节点新建的证书目录: ${c_dom}"
    fi
    LAST_CREATED_CERT_DIR=""
  fi
  pause
}

MODIFIED_TAG=""

_edit_listen_addr() {
  local cur="$1"
  while true; do
    echo
    printf '  [1] 双栈公网 (::)\n'
    printf '  [2] IPv4 公网 (0.0.0.0)\n'
    printf '  [3] 仅本机回环 (127.0.0.1)\n'
    printf '  [0] 返回\n'
    prompt_key "选择监听地址 [0-3] (当前 ${cur})" || return 1
    case "$REPLY" in
      0) return 1 ;;
      1) REPLY="::"; return 0 ;;
      2) REPLY="0.0.0.0"; return 0 ;;
      3) REPLY="127.0.0.1"; return 0 ;;
      *) c_warn "无效选项，请输入 0-3。" ;;
    esac
  done
}

_edit_rename_tag() {
  local old_tag="$1" nt=""
  while true; do
    ask_c "新节点标识 (字母/数字/._-，最长32位，0 返回)" "$old_tag" || return 1
    nt="$REPLY"
    [[ $nt == "$old_tag" ]] && return 1
    if ! validate_tag "$nt"; then
      c_warn "标识格式无效，仅允许字母、数字及 . _ -"
      continue
    fi
    if jq -e --arg t "$nt" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" >/dev/null 2>&1 \
      || jq -e --arg t "$nt" '.disabled[]? | select(.tag == $t)' "$XRAY_STATE" >/dev/null 2>&1; then
      c_warn "节点标识 [${nt}] 已存在，请更换。"
      continue
    fi
    REPLY="$nt"
    return 0
  done
}

modify_inbound_menu() {
  local tag="$1"
  MODIFIED_TAG="$tag"
  local SELECTED_XHTTP_ALPN="" SELECTED_XHTTP_L4="" SELECTED_REALITY_TARGET="" SELECTED_REALITY_SNI=""
  local SELECTED_SOCKS_USER="" SELECTED_SOCKS_PASS=""

  while true; do
    local rec="" st="" inb="" meta=""
    rec=$(find_inbound_record "$tag") || return 0
    st="${rec%%$'\x1f'*}"
    inb="${rec#*$'\x1f'}"
    meta=$(jq -c --arg t "$tag" '.meta[$t] // {}' "$XRAY_STATE" 2>/dev/null || echo "{}")

    local proto net sec dec port listen l4_need
    proto=$(jq -r '.protocol' <<<"$inb")
    net=$(jq -r '.streamSettings.network // "raw"' <<<"$inb")
    sec=$(jq -r '.streamSettings.security // "none"' <<<"$inb")
    dec=$(jq -r '.settings.decryption // "none"' <<<"$inb")
    port=$(jq -r '.port' <<<"$inb")
    listen=$(jq -r '.listen // "0.0.0.0"' <<<"$inb")
    l4_need=$(get_inbound_l4_needs "$inb")

    header "修改节点 · ${tag}"
    _print_inbound_config_kv "$inb" "$st"
    echo

    local -a actions=() labels=()
    actions+=("port"); labels+=("修改监听端口 (${port}/${l4_need})")
    if [[ $proto == "vless" ]]; then
      if [[ $net == "xhttp" ]]; then
        actions+=("xhttp_path"); labels+=("修改 XHTTP 路径与模式")
        [[ $sec == "tls" ]] && { actions+=("xhttp_alpn"); labels+=("切换传输协议 (H2 TCP / H3 UDP)"); }
      fi
      if [[ $sec == "reality" ]]; then
        actions+=("reality_target"); labels+=("修改伪装目标与 SNI")
        actions+=("reality_keys");   labels+=("轮换 REALITY 密钥与 ShortID")
      elif [[ $sec == "tls" ]]; then
        actions+=("tls_cert"); labels+=("更换 TLS 证书 / SNI")
      fi
      [[ $dec != "none" ]] && { actions+=("vless_enc"); labels+=("轮换 VLESS Encryption 密钥"); }
      actions+=("uuid"); labels+=("修改 / 重置 UUID")
    elif [[ $proto == "hysteria" ]]; then
      actions+=("hy2_auth"); labels+=("修改认证密码")
      actions+=("tls_cert"); labels+=("更换 TLS 证书 / SNI")
    elif [[ $proto == "socks" ]]; then
      actions+=("socks_auth"); labels+=("修改认证方式与账密")
    fi
    actions+=("listen"); labels+=("切换监听地址 (${listen})")
    actions+=("rename"); labels+=("重命名节点标识 (${tag})")

    printf '  修改项\n'
    local i max_op=${#actions[@]}
    for ((i = 0; i < max_op; i++)); do
      printf '  [%d] %s\n' $((i + 1)) "${labels[$i]}"
    done
    echo
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-${max_op}]" || return 0
    [[ $REPLY == "0" ]] && return 0
    if [[ ! $REPLY =~ ^[0-9]+$ ]] || ((REPLY < 1 || REPLY > max_op)); then
      c_warn "无效选项，请输入 0-${max_op}。"
      sleep_frac 0.3
      continue
    fi

    local act="${actions[$((REPLY - 1))]}"
    local new_inb="$inb" new_meta="$meta"
    case "$act" in
      port)
        choose_port "$port" "$l4_need" "$tag" "$listen" || continue
        new_inb=$(jq --argjson p "$WIZ_PORT" '.port = $p' <<<"$inb")
        ;;
      reality_target)
        local cur_t cur_s
        cur_t=$(jq -r '.streamSettings.realitySettings.target // "www.apple.com:443"' <<<"$inb")
        cur_s=$(jq -r '.streamSettings.realitySettings.serverNames[0] // ""' <<<"$inb")
        _prompt_reality_target_and_sni "$cur_t" "$cur_s" || continue
        new_inb=$(jq --arg t "$SELECTED_REALITY_TARGET" --arg s "$SELECTED_REALITY_SNI" \
          '.streamSettings.realitySettings.target = $t | .streamSettings.realitySettings.serverNames = [$s]' <<<"$inb")
        ;;
      reality_keys)
        local pair new_sid
        pair=$(gen_reality_keypair) || { pause; continue; }
        new_sid=$(gen_hex 4)
        new_inb=$(jq --arg priv "${pair%%$'\t'*}" --arg sid "$new_sid" \
          '.streamSettings.realitySettings.privateKey = $priv | .streamSettings.realitySettings.shortIds = [$sid]' <<<"$inb")
        new_meta=$(jq --arg pbk "${pair#*$'\t'}" '.reality_pbk = $pbk' <<<"$meta")
        ;;
      xhttp_path)
        local cur_xp cur_xm cur_xh new_xp new_xm="auto" new_xh=""
        cur_xp=$(jq -r '.streamSettings.xhttpSettings.path // "/"' <<<"$inb")
        cur_xm=$(jq -r '.streamSettings.xhttpSettings.mode // "auto"' <<<"$inb")
        cur_xh=$(jq -r '.streamSettings.xhttpSettings.host // ""' <<<"$inb")
        _prompt_xhttp_path "$cur_xp" || continue
        new_xp="$REPLY"
        while true; do
          echo
          printf '  [1] auto (推荐)\n'
          printf '  [2] packet-up\n'
          printf '  [3] stream-up\n'
          printf '  [4] stream-one\n'
          printf '  [0] 返回\n'
          prompt_key "选择传输模式 [0-4] (当前 ${cur_xm})" || { new_xm=""; break; }
          case "$REPLY" in
            0) new_xm=""; break ;;
            1) new_xm="auto"; break ;;
            2) new_xm="packet-up"; break ;;
            3) new_xm="stream-up"; break ;;
            4) new_xm="stream-one"; break ;;
            *) c_warn "无效选项，请输入 0-4。" ;;
          esac
        done
        [[ -n $new_xm ]] || continue
        while true; do
          ask "伪装 Host（可选，输入 - 清空，0 返回，回车保留）" "$cur_xh" || { new_xh="__CANCEL__"; break; }
          if [[ $REPLY == "0" ]]; then
            new_xh="__CANCEL__"
            break
          elif [[ $REPLY == "-" ]]; then
            new_xh=""
            break
          elif [[ -n $REPLY ]] && { [[ $REPLY =~ [[:space:]] || $REPLY =~ [[:cntrl:]] || $REPLY == *://* || $REPLY == */* ]]; }; then
            c_warn "Host 格式无效（不可包含空格、控制字符、协议前缀或路径 /）。"
            continue
          fi
          new_xh="$REPLY"
          break
        done
        [[ $new_xh == "__CANCEL__" ]] && continue
        new_inb=$(jq --arg p "$new_xp" --arg m "$new_xm" --arg h "$new_xh" \
          '.streamSettings.xhttpSettings = ({path: $p, mode: $m} + (if $h != "" then {host: $h} else {} end))' <<<"$inb")
        ;;
      xhttp_alpn)
        _prompt_xhttp_alpn || continue
        if [[ $SELECTED_XHTTP_L4 != "$l4_need" ]] && ! check_port_conflict "$port" "$SELECTED_XHTTP_L4" "$tag" "$listen"; then
          confirm "仍强制切换为 ${SELECTED_XHTTP_ALPN^^} (${SELECTED_XHTTP_L4})？" || continue
        fi
        new_inb=$(jq --arg a "$SELECTED_XHTTP_ALPN" '.streamSettings.tlsSettings.alpn = [$a]' <<<"$inb")
        ;;
      tls_cert)
        _wiz_pick_cert || continue
        local valid_sni=""
        sanitize_domain "$SELECTED_SNI" >/dev/null 2>&1 && valid_sni=$(sanitize_domain "$SELECTED_SNI")
        new_inb=$(jq --arg c "$SELECTED_CERT" --arg k "$SELECTED_KEY" --arg s "$valid_sni" \
          '.streamSettings.tlsSettings.certificates = [{certificateFile: $c, keyFile: $k}]
           | (if $s != "" then .streamSettings.tlsSettings.serverName = $s else del(.streamSettings.tlsSettings.serverName) end)' <<<"$inb")
        new_meta=$(jq --arg cm "$SELECTED_CERT_MODE" '.cert_mode = $cm' <<<"$meta")
        ;;
      vless_enc)
        local pair
        pair=$(gen_vlessenc_xorpub_pair) || { pause; continue; }
        new_inb=$(jq --arg dec "${pair%%$'\t'*}" '.settings.decryption = $dec' <<<"$inb")
        new_meta=$(jq --arg ce "${pair#*$'\t'}" '.client_enc = $ce' <<<"$meta")
        ;;
      uuid)
        local new_uuid=""
        while true; do
          ask_c "输入新 UUID (回车用随机生成，0 返回)" "$(gen_uuid)" || { new_uuid=""; break; }
          validate_uuid "$REPLY" && { new_uuid="$REPLY"; break; }
          c_warn "UUID 格式无效（需标准 36 位 UUID）。"
        done
        [[ -n $new_uuid ]] || continue
        new_inb=$(jq --arg u "$new_uuid" '.settings.clients[0].id = $u' <<<"$inb")
        ;;
      hy2_auth)
        local new_hy_auth=""
        while true; do
          ask_c "输入新认证密码 (回车用随机生成，0 返回)" "$(gen_pass 20)" || { new_hy_auth=""; break; }
          if [[ $REPLY =~ [[:cntrl:]] ]]; then
            c_warn "认证密码不可包含控制字符。"
            continue
          fi
          new_hy_auth="$REPLY"
          break
        done
        [[ -n $new_hy_auth ]] || continue
        new_inb=$(jq --arg a "$new_hy_auth" '.settings.users[0].auth = $a' <<<"$inb")
        ;;
      socks_auth)
        local cur_u cur_p mode_s="" udp_flag=true udp_ip=""
        cur_u=$(jq -r '.settings.accounts[0].user // ""' <<<"$inb")
        cur_p=$(jq -r '.settings.accounts[0].pass // ""' <<<"$inb")
        while true; do
          echo
          printf '  [1] 密码认证\n'
          printf '  [2] 免认证 (建议仅 127.0.0.1)\n'
          printf '  [0] 返回\n'
          prompt_key "选择认证方式 [0-2]" || { mode_s=""; break; }
          case "$REPLY" in
            0) mode_s=""; break ;;
            1) mode_s="password"; break ;;
            2) mode_s="noauth"; break ;;
            *) c_warn "无效选项，请输入 0-2。" ;;
          esac
        done
        [[ -n $mode_s ]] || continue
        if [[ $listen != "127.0.0.1" ]]; then
          udp_ip=$(_resolve_socks_udp_ip "$listen" || true)
          if [[ -z $udp_ip ]]; then
            udp_flag=false
            c_warn "未能探测到公网 IP，Socks5 UDP 转发已自动禁用。"
          elif [[ $listen == "::" ]]; then
            c_info "双栈 Socks5 (::) UDP Associate 返回地址已设为: ${udp_ip}"
          fi
        fi
        if [[ $mode_s == "noauth" ]]; then
          if [[ $listen != "127.0.0.1" ]]; then
            confirm "当前监听 ${listen} 对外开放，确定启用免认证？" || continue
          fi
          new_inb=$(jq --argjson udp "$udp_flag" --arg ip "$udp_ip" \
            '.settings = ({auth: "noauth", udp: $udp} + (if ($udp and $ip != "") then {ip: $ip} else {} end))' <<<"$inb")
        else
          _prompt_socks_creds "${cur_u:-user_$(gen_hex 2)}" "${cur_p:-$(gen_pass 16)}" || continue
          new_inb=$(jq --arg u "$SELECTED_SOCKS_USER" --arg p "$SELECTED_SOCKS_PASS" \
            --argjson udp "$udp_flag" --arg ip "$udp_ip" \
            '.settings = ({auth: "password", udp: $udp, accounts: [{user: $u, pass: $p}]} + (if ($udp and $ip != "") then {ip: $ip} else {} end))' <<<"$inb")
        fi
        ;;
      listen)
        _edit_listen_addr "$listen" || continue
        local new_l="$REPLY"
        if [[ $new_l != "$listen" ]] && ! check_port_conflict "$port" "$l4_need" "$tag" "$new_l"; then
          confirm "仍强制切换监听地址为 ${new_l}？" || continue
        fi
        if [[ $proto == "socks" && $new_l != "127.0.0.1" ]] && [[ $(jq -r '.settings.auth // "noauth"' <<<"$inb") == "noauth" ]]; then
          confirm "当前监听 ${new_l} 对外开放，确定保持 Socks5 免认证？" || continue
        fi
        if [[ $proto == "socks" ]]; then
          local udp_flag=true udp_ip=""
          if [[ $new_l != "127.0.0.1" ]]; then
            udp_ip=$(_resolve_socks_udp_ip "$new_l" || true)
            if [[ -z $udp_ip ]]; then
              udp_flag=false
              c_warn "未能探测到公网 IP，Socks5 UDP 转发已自动禁用。"
            elif [[ $new_l == "::" ]]; then
              c_info "双栈 Socks5 (::) UDP Associate 返回地址已设为: ${udp_ip}"
            fi
          fi
          new_inb=$(jq --arg l "$new_l" --argjson udp "$udp_flag" --arg ip "$udp_ip" \
            '.listen = $l | .settings.udp = $udp | (if ($udp and $ip != "") then .settings.ip = $ip else del(.settings.ip) end)' <<<"$inb")
        else
          new_inb=$(jq --arg l "$new_l" '.listen = $l' <<<"$inb")
        fi
        ;;
      rename)
        _edit_rename_tag "$tag" || continue
        new_inb=$(jq --arg t "$REPLY" '.tag = $t' <<<"$inb")
        ;;
    esac

    if _commit_updated_inbound "$st" "$tag" "$new_inb" "$new_meta"; then
      tag=$(jq -r '.tag' <<<"$new_inb")
      MODIFIED_TAG="$tag"
      sleep_frac 0.8
    else
      pause
    fi
  done
}

manage_nodes_menu() {
  ensure_base_files
  while true; do
    header "节点管理"
    local -a tags=() rows=()
    local st tag proto port net sec dec stack max_tag=12 max_stack=18
    while IFS=$'\x1f' read -r st tag proto port net sec dec; do
      [[ -n $tag ]] || continue
      stack=$(_format_stack_desc "$proto" "$net" "$sec" "$dec")
      tags+=("$tag")
      ((${#tag} > max_tag)) && max_tag=${#tag}
      ((${#stack} > max_stack)) && max_stack=${#stack}
      rows+=("${st}"$'\x1f'"${tag}"$'\x1f'"${stack}"$'\x1f'"${port}")
    done < <(
      jq -r '
        (.inbounds // [])[] |
        "active\u001f\(.tag)\u001f\(.protocol)\u001f\(.port)\u001f\(.streamSettings.network // "raw")\u001f\(.streamSettings.security // "none")\u001f\(.settings.decryption // "none")"
      ' "$XRAY_CONFIG" 2>/dev/null
      jq -r '
        (.disabled // [])[] |
        "disabled\u001f\(.tag)\u001f\(.protocol)\u001f\(.port)\u001f\(.streamSettings.network // "raw")\u001f\(.streamSettings.security // "none")\u001f\(.settings.decryption // "none")"
      ' "$XRAY_STATE" 2>/dev/null
    )

    local total=${#tags[@]}
    if ((total == 0)); then
      c_info "暂无节点，请先通过 [1] 新建节点。"
      sleep_frac 0.9
      return 0
    fi

    local idx=1 idx_w=$((${#total} + 2)) badge="" row="" mark=""
    ((idx_w < 3)) && idx_w=3
    for row in "${rows[@]}"; do
      IFS=$'\x1f' read -r st tag stack port <<<"$row"
      mark="${G}${CH_ON}${N} 启用"
      [[ $st == "disabled" ]] && mark="${Y}${CH_OFF}${N} 停用"
      printf -v badge '[%d]' "$idx"
      printf '  %-*s %-*s  %b  %-*s  :%s\n' "$idx_w" "$badge" "$max_tag" "$tag" "$mark" "$max_stack" "$stack" "$port"
      ((idx++))
    done
    echo
    printf '  %-*s 返回\n' "$idx_w" "[0]"

    prompt_index "选择节点 [1-${total}] (0 返回)" "$total" || return 0
    [[ $REPLY == "0" ]] && return 0

    local sel_tag="${tags[$((REPLY - 1))]}"
    while true; do
      local rec inb
      rec=$(find_inbound_record "$sel_tag") || break
      st="${rec%%$'\x1f'*}"
      inb="${rec#*$'\x1f'}"

      print_inbound_delivery "$sel_tag"
      printf '  [1] 修改配置\n'
      printf '  [2] %s\n' "$([[ $st == active ]] && echo "停用节点" || echo "启用节点")"
      printf '  [3] 删除节点\n'
      echo
      printf '  [0] 返回\n'
      prompt_key "请选择 [0-3]" || break

      case "$REPLY" in
        0) break ;;
        1)
          modify_inbound_menu "$sel_tag"
          sel_tag="$MODIFIED_TAG"
          ;;
        2)
          local tx_ok=0
          if [[ $st == "active" ]]; then
            local new_cfg new_state
            new_cfg=$(jq --arg t "$sel_tag" '.inbounds |= map(select(.tag != $t))' "$XRAY_CONFIG")
            new_state=$(jq --arg t "$sel_tag" --argjson inb "$inb" '.disabled = (((.disabled // []) | map(select(.tag != $t))) + [$inb])' "$XRAY_STATE")
            commit_tx "$new_cfg" "$new_state" && tx_ok=1 || true
          else
            local need_l4 p inb_listen
            need_l4=$(get_inbound_l4_needs "$inb")
            p=$(jq -r '.port' <<<"$inb")
            inb_listen=$(jq -r '.listen // "0.0.0.0"' <<<"$inb")
            if ! check_port_conflict "$p" "$need_l4" "$sel_tag" "$inb_listen"; then
              confirm "仍强制启用？" || continue
            fi
            local new_cfg new_state
            new_cfg=$(jq --argjson inb "$inb" '.inbounds = ((.inbounds // []) + [$inb])' "$XRAY_CONFIG")
            new_state=$(jq --arg t "$sel_tag" '.disabled |= map(select(.tag != $t))' "$XRAY_STATE")
            commit_tx "$new_cfg" "$new_state" && tx_ok=1 || true
          fi
          if ((tx_ok)); then sleep_frac 0.8; else pause; fi
          ;;
        3)
          if confirm "确认永久删除节点 [${sel_tag}]？"; then
            local new_cfg new_state del_ok=0
            new_cfg=$(jq --arg t "$sel_tag" '.inbounds |= map(select(.tag != $t))' "$XRAY_CONFIG")
            new_state=$(jq --arg t "$sel_tag" '.disabled |= map(select(.tag != $t)) | del(.meta[$t])' "$XRAY_STATE")
            if [[ $st == "active" ]]; then
              commit_tx "$new_cfg" "$new_state" && del_ok=1 || true
            else
              commit_state_only "$new_state" && del_ok=1 || true
            fi
            if ((del_ok)); then
              sleep_frac 0.8
              break
            else
              pause
            fi
          fi
          ;;
        *) c_warn "无效选项，请输入 0-3。"; sleep_frac 0.3 ;;
      esac
    done
  done
}

_cert_menu_action() {
  local fn="$1" reload_if_ref="${2:-0}" c_rc=0
  "$fn" || c_rc=$?
  if ((c_rc == 0 && reload_if_ref)) && [[ -n ${SELECTED_CERT:-} ]] && (($(count_cert_refs "$SELECTED_CERT") > 0)) && svc_ctl is-active; then
    svc_ctl restart && c_tip "已重启 Xray 服务以应用新证书。" || c_warn "证书已更新，但重启 Xray 服务失败。"
  fi
  case "$c_rc" in
    0) sleep_frac 0.9 ;;
    1) pause ;;
  esac
}

cert_manage_menu() {
  while true; do
    header "证书管理"
    printf '  托管证书\n'
    list_managed_certs
    ui_section "证书操作"
    printf '  [1] ACME HTTP-01 申请\n'
    printf '  [2] 导入已有证书\n'
    printf '  [3] 一键自签证书\n'
    printf '  [4] 全部证书续期\n'
    printf '  [5] 删除未引用证书\n'
    echo
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-5]" || return 0
    case "$REPLY" in
      0) return 0 ;;
      1) _cert_menu_action issue_acme_cert 0 ;;
      2) _cert_menu_action import_manual_cert 1 ;;
      3) _cert_menu_action issue_self_signed_cert 1 ;;
      4)
        if [[ -x $ACME_BIN ]]; then
          local cron_rc=0
          (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --cron --home /root/.acme.sh) || cron_rc=$?
          if ((cron_rc == 0)); then
            c_tip "ACME 证书续期检查完成。"
          else
            c_warn "ACME 续期执行返回非零状态 (${cron_rc})，请检查上方输出。"
          fi
          pause
        else
          c_info "尚未安装 acme.sh。"
          sleep_frac 0.8
        fi
        ;;
      5)
        local -a cert_dirs=()
        local cd_i
        for cd_i in "${CERT_DIR}"/*; do
          [[ -d $cd_i && ! -L $cd_i && -f ${cd_i}/fullchain.pem && ! -L ${cd_i}/fullchain.pem && -f ${cd_i}/privkey.pem && ! -L ${cd_i}/privkey.pem ]] && cert_dirs+=("$cd_i")
        done
        if ((${#cert_dirs[@]} == 0)); then
          c_info "暂无可删除的托管证书。"
          sleep_frac 0.9
          continue
        fi
        local n_certs=${#cert_dirs[@]}
        local idx_w=$((${#n_certs} + 2)) badge="" c_name="" c_refs=0 max_cname=18
        ((idx_w < 3)) && idx_w=3
        for cd_i in "${cert_dirs[@]}"; do
          c_name=$(basename "$cd_i")
          ((${#c_name} > max_cname)) && max_cname=${#c_name}
        done
        echo
        for ((cd_i = 0; cd_i < n_certs; cd_i++)); do
          c_name=$(basename "${cert_dirs[$cd_i]}")
          c_refs=$(count_cert_refs "${cert_dirs[$cd_i]}/fullchain.pem")
          printf -v badge '[%d]' $((cd_i + 1))
          printf '  %-*s %-*s  [引用:%s]\n' "$idx_w" "$badge" "$max_cname" "$c_name" "$c_refs"
        done
        echo
        printf '  %-*s 返回\n' "$idx_w" "[0]"
        prompt_index "选择删除序号 [1-${n_certs}] (0 返回)" "$n_certs" || continue
        [[ $REPLY == "0" ]] && continue
        local target="${cert_dirs[$((REPLY - 1))]}"
        local refs c_mode="" c_dom=""
        refs=$(count_cert_refs "${target}/fullchain.pem")
        if ((refs > 0)); then
          c_danger "仍被 ${refs} 个节点引用，请先删除节点。"
          sleep_frac 1.0
          continue
        fi
        c_dom=$(basename "$target")
        c_mode=$(get_cert_dir_mode "$target")
        if confirm "确认删除 ${c_dom}？"; then
          [[ $c_mode == "acme" ]] && _cleanup_acme_cert_files "$c_dom"
          rm -rf -- "$target"
          c_tip "已删除证书。"
          sleep_frac 0.8
        fi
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

ip_priority_menu() {
  while true; do
    local cur_ds def_l
    cur_ds=$(get_outbound_ip_strategy)
    def_l=$(default_public_listen)
    header "网络设置"
    ui_kv "出站策略" "$(fmt_ip_strategy "$cur_ds")"
    ui_kv "默认监听" "${def_l} ($([[ $def_l == "::" ]] && echo "双栈" || echo "仅 IPv4"))"
    ui_section "出站 IPv4 / IPv6 优先级"
    printf '  [1] 优先 IPv4 (双栈回退 IPv6)\n'
    printf '  [2] 优先 IPv6 (双栈回退 IPv4)\n'
    printf '  [3] 仅使用 IPv4\n'
    printf '  [4] 仅使用 IPv6\n'
    printf '  [5] 系统默认 (AsIs)\n'
    echo
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-5]" || return 0
    local next_ds=""
    case "$REPLY" in
      0) return 0 ;;
      1) next_ds="UseIPv4v6" ;;
      2) next_ds="UseIPv6v4" ;;
      3) next_ds="UseIPv4" ;;
      4) next_ds="UseIPv6" ;;
      5) next_ds="AsIs" ;;
      *) c_warn "无效选项，请输入 0-5。"; sleep_frac 0.3; continue ;;
    esac
    if set_outbound_ip_strategy "$next_ds"; then
      sleep_frac 0.8
      return 0
    else
      pause
    fi
  done
}

sys_ops_menu() {
  while true; do
    local is_alive=0 is_en=0 is_act=0
    xray_proc_alive && is_alive=1 || true
    svc_ctl is-active && is_act=1 || true
    svc_ctl is-enabled && is_en=1 || true

    header "系统运维"
    ui_kv "状态" "$(fmt_status)"
    ui_kv "自启" "$( ((is_en)) && echo "已开启" || echo "未开启" )"
    ui_kv "配置" "$XRAY_CONFIG"
    ui_kv "日志" "$ERROR_LOG"
    ui_section "服务控制"
    printf '  [1] %s\n' "$( ((is_alive)) && echo "重启服务" || { ((is_act)) && echo "重启异常服务" || echo "启动服务"; } )"
    printf '  [2] 停止服务\n'
    printf '  [3] %s\n' "$( ((is_en)) && echo "关闭开机自启" || echo "开启开机自启" )"
    ui_section "内核与维护"
    printf '  [4] 安装 / 升级内核\n'
    printf '  [5] 查看最近 40 行日志\n'
    printf '  [6] 校验配置 (xray run -test)\n'
    printf '  [7] 彻底卸载\n'
    echo
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-7]" || return 0
    case "$REPLY" in
      0) return 0 ;;
      1)
        [[ -x $XRAY_BIN ]] || { c_warn "尚未安装内核。"; sleep_frac 0.9; continue; }
        install_service_unit || { pause; continue; }
        if ((is_alive || is_act)); then
          svc_run_and_verify restart "服务已重启。" "重启失败，请查看日志。" && sleep_frac 0.8 || pause
        else
          svc_run_and_verify start "服务已启动。" "启动失败，请查看日志。" && sleep_frac 0.8 || pause
        fi
        ;;
      2) svc_ctl stop && { c_tip "服务已停止。"; sleep_frac 0.8; } || { c_warn "停止失败。"; pause; } ;;
      3)
        local rc_e=0
        if ((is_en)); then
          svc_ctl disable && c_info "已关闭开机自启。" || rc_e=1
        else
          [[ -x $XRAY_BIN ]] || { c_warn "尚未安装内核。"; sleep_frac 0.9; continue; }
          [[ -f $SERVICE_PATH ]] || install_service_unit || { pause; continue; }
          svc_ctl enable && c_tip "已开启开机自启。" || rc_e=1
        fi
        if ((rc_e == 0)); then
          sleep_frac 0.8
        else
          c_danger "修改开机自启状态失败，请检查服务管理器状态。"
          pause
        fi
        ;;
      4) deploy_or_upgrade_xray || true ;;
      5)
        echo
        if [[ -s $ERROR_LOG ]]; then
          tail -n 40 "$ERROR_LOG"
          pause
        else
          c_info "日志文件为空或尚未生成。"
          sleep_frac 0.8
        fi
        ;;
      6)
        [[ -x $XRAY_BIN ]] || { c_warn "尚未安装 Xray-core。"; sleep_frac 0.9; continue; }
        local out=""
        if out=$("$XRAY_BIN" run -test -c "$XRAY_CONFIG" 2>&1); then
          c_tip "校验通过: ${out:-Configuration OK}"
        else
          c_danger "校验未通过:"
          printf '  %s\n' "$out" >&2
        fi
        pause
        ;;
      7)
        c_danger "将停止服务并删除 Xray 二进制、配置、证书、日志与 ${SCRIPT_LINK}！"
        if confirm "确认彻底卸载？"; then
          svc_ctl stop || true
          svc_ctl disable || true
          if [[ -d $CERT_DIR ]]; then
            local cd_u=""
            for cd_u in "${CERT_DIR}"/*; do
              [[ -d $cd_u && ! -L $cd_u ]] || continue
              [[ $(get_cert_dir_mode "$cd_u") == "acme" ]] && _cleanup_acme_cert_files "$(basename "$cd_u")"
            done
          fi
          rm -f -- "$SERVICE_PATH" "$XRAY_BIN" "$SCRIPT_LINK" /etc/logrotate.d/xray
          if [[ $OS_TYPE != alpine ]]; then
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl reset-failed xray >/dev/null 2>&1 || true
          fi
          rm -rf -- "$XRAY_ETC" "$LOG_DIR"
          if [[ $OS_TYPE == alpine ]]; then
            id "$XRAY_USER" >/dev/null 2>&1 && deluser "$XRAY_USER" >/dev/null 2>&1 || true
            getent group "$XRAY_GROUP" >/dev/null 2>&1 && delgroup "$XRAY_GROUP" >/dev/null 2>&1 || true
          else
            id "$XRAY_USER" >/dev/null 2>&1 && userdel "$XRAY_USER" >/dev/null 2>&1 || true
            getent group "$XRAY_GROUP" >/dev/null 2>&1 && groupdel "$XRAY_GROUP" >/dev/null 2>&1 || true
          fi
          if [[ -d /root/.acme.sh ]]; then
            c_info "提示: /root/.acme.sh 目录保留（仅清理了与 ${CERT_DIR} 关联的 ACME 证书条目）。"
          fi
          cleanup_runtime
          rm -f -- "$LOCK_FILE"
          rmdir "${LOCK_FILE}.d" 2>/dev/null || true
          c_tip "卸载完成。"
          exit 0
        fi
        ;;
      *) c_warn "无效选项，请输入 0-7。"; sleep_frac 0.3 ;;
    esac
  done
}

main() {
  if (($# > 0)); then
    if (($# == 1)) && [[ $1 == "-h" || $1 == "--help" ]]; then
      printf '%s\n' "$PANEL_SIG"
      printf '用法: %s\n' "${0##*/}"
      printf '本工具为纯交互式管理面板，直接运行即可进入主菜单。\n'
      return 0
    fi
    printf '  [危险] 未知或多余参数: %s（使用 --help 查看用法）\n' "$*" >&2
    return 1
  fi

  init_ui
  check_root
  normalize_gh_proxy
  check_os_arch
  init_runtime
  acquire_lock
  ensure_deps || exit 1
  setup_shortcut
  ensure_base_files || exit 1

  while true; do
    header
    ui_kv "系统" "${OS_SHORT} (${ARCH_LABEL})"
    ui_kv "状态" "$(fmt_status)"
    ui_kv "出站" "$(fmt_ip_strategy)"
    ui_kv "节点" "$(active_inbound_count) 启用 / $(disabled_inbound_count) 停用"
    echo
    printf '  [1] 新建节点   8 种协议向导快速部署\n'
    printf '  [2] 节点管理   查看 / 修改 / 启停 / 删除\n'
    printf '  [3] 证书管理   ACME / 导入 / 自签 / 续期\n'
    printf '  [4] 网络设置   IPv4 / IPv6 出站优先级\n'
    printf '  [5] 系统运维   内核 / 服务 / 日志 / 卸载\n'
    echo
    printf '  [0] 退出\n'
    prompt_key "请选择 [0-5]" || { echo; return 1; }
    case "$REPLY" in
      1) wizard_add_node ;;
      2) manage_nodes_menu ;;
      3) cert_manage_menu ;;
      4) ip_priority_menu ;;
      5) sys_ops_menu ;;
      0)
        echo
        c_info "已退出，输入 xm 可随时重新进入。"
        echo
        break
        ;;
      *) c_warn "无效选项，请输入 0-5。"; sleep_frac 0.3 ;;
    esac
  done
}

main "$@"
