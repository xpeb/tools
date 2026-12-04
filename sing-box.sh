#!/bin/sh
# sing-box 极简纯交互式管理脚本 (/usr/local/bin/sbm)
# 兼容: Debian / Ubuntu / RHEL (systemd) · Alpine (OpenRC) · amd64 / arm64
# 协议: VLESS (REALITY / WS+TLS) · AnyTLS · Hysteria 2 · TUIC v5 · Shadowsocks 2022

# ───────── [Sec 0] POSIX sh 自举头 ─────────
_clean_path="/usr/local/sbin:/usr/sbin:/sbin:/usr/local/bin:/usr/bin:/bin"
_rest="${PATH:-}"
while [ -n "$_rest" ]; do
  _p="${_rest%%:*}"
  if [ "$_p" = "$_rest" ]; then
    _rest=""
  else
    _rest="${_rest#*:}"
  fi
  case "$_p" in
    /*)
      case ":$_clean_path:" in
        *":$_p:"*) ;;
        *) _clean_path="${_clean_path}:${_p}" ;;
      esac
      ;;
  esac
done
PATH="$_clean_path"
unset _clean_path _rest _p; export PATH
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
readonly PANEL_SIG="sing-box 极简纯交互式管理脚本"
readonly SCRIPT_URL="https://raw.githubusercontent.com/xpeb/vps-tools/main/sing-box.sh"
readonly SCRIPT_LINK="/usr/local/bin/sbm"
readonly OFFICIAL_REPO="SagerNet/sing-box"
readonly ACME_BIN="/root/.acme.sh/acme.sh"

readonly SB_BIN="/usr/local/bin/sing-box"
readonly SB_ETC="/usr/local/etc/sing-box"
readonly SB_CONFIG="${SB_ETC}/config.json"
readonly SB_STATE="${SB_ETC}/state.json"
readonly CERT_DIR="${SB_ETC}/certs"
readonly LOG_DIR="/var/log/sing-box"
readonly ERROR_LOG="${LOG_DIR}/sing-box.log"
readonly SB_USER="sing-box"
readonly SB_GROUP="sing-box"

if [[ -d /run ]]; then
  LOCK_FILE="/run/sbm.lock"
elif [[ -d /var/run ]]; then
  LOCK_FILE="/var/run/sbm/sbm.lock"
else
  LOCK_FILE="/tmp/sbm-lock-root/sbm.lock"
fi
RUN_TMP=""
STAGED_BIN=""
LOCK_FD_OPEN=0
LOCK_DIR_FALLBACK=""
LOCK_DIR_OWNED=0
LAST_CREATED_CERT_DIR=""

OS_TYPE=""    # alpine | debian | rhel
PKG_MGR=""    # apk | apt | dnf | yum
OS_ID=""
OS_SHORT=""
ARCH_TGZ_SUFFIX=""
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
    printf '  sing-box 管理面板 · %s\n\n' "$1"
  else
    printf '  sing-box 管理面板  快捷指令：sbm\n\n'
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
    read_key || { echo; return 1; }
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
  elif [[ $p == http://* ]]; then
    c_warn "GH_PROXY 使用明文 http://，存在中间人篡改风险，建议使用 https://。"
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
  if [[ -n ${STAGED_BIN:-} && -f $STAGED_BIN ]]; then
    rm -f -- "$STAGED_BIN" 2>/dev/null || true
    STAGED_BIN=""
  fi
  if [[ -n ${RUN_TMP:-} && -d $RUN_TMP ]]; then
    rm -rf -- "$RUN_TMP" 2>/dev/null || true
  fi
  if ((LOCK_FD_OPEN)); then
    exec 9>&- 2>/dev/null || true
    LOCK_FD_OPEN=0
  fi
  if ((LOCK_DIR_OWNED)) && [[ -n ${LOCK_DIR_FALLBACK:-} && -d $LOCK_DIR_FALLBACK ]]; then
    rm -f -- "${LOCK_DIR_FALLBACK}/pid" 2>/dev/null || true
    rmdir "$LOCK_DIR_FALLBACK" 2>/dev/null || true
    LOCK_DIR_OWNED=0
  fi
}

init_runtime() {
  local tmp_base="/tmp"
  [[ -n ${TMPDIR:-} && -d $TMPDIR ]] && tmp_base="${TMPDIR%/}"
  RUN_TMP=$(mktemp -d "${tmp_base}/sbm-run.XXXXXX") || {
    c_danger "无法创建临时工作目录。"
    exit 1
  }
  chmod 700 "$RUN_TMP" 2>/dev/null || true
  trap cleanup_runtime EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

_ensure_safe_lock_dir() {
  local d
  d=$(dirname "$LOCK_FILE")
  [[ $d == "/run" ]] && return 0
  if [[ -e $d || -L $d ]]; then
    if [[ ! -d $d || -L $d ]]; then
      c_danger "并发锁目录路径不安全: ${d}"
      exit 1
    fi
    local owner_uid=""
    owner_uid=$(stat -c '%u' "$d" 2>/dev/null || ls -ldn "$d" 2>/dev/null | awk '{print $3}')
    if [[ $owner_uid != "0" ]]; then
      c_danger "并发锁目录属主非 root: ${d}"
      exit 1
    fi
  else
    mkdir -m 700 -p "$d" || {
      c_danger "无法创建并发锁目录: ${d}"
      exit 1
    }
  fi
  chown root:root "$d" 2>/dev/null || true
  chmod 700 "$d" || {
    c_danger "无法设置并发锁目录权限: ${d}"
    exit 1
  }
}

acquire_lock() {
  ((LOCK_FD_OPEN)) && return 0
  _ensure_safe_lock_dir
  if ! command -v flock >/dev/null 2>&1; then
    LOCK_DIR_FALLBACK="${LOCK_FILE}.d"
    if ! ((LOCK_DIR_OWNED)); then
      if ! mkdir "$LOCK_DIR_FALLBACK" 2>/dev/null; then
        local lock_pid=""
        if [[ -f "${LOCK_DIR_FALLBACK}/pid" && ! -L "${LOCK_DIR_FALLBACK}/pid" ]]; then
          lock_pid=$(tr -cd '0-9' <"${LOCK_DIR_FALLBACK}/pid" 2>/dev/null || true)
        fi
        if [[ -n $lock_pid ]] && ! kill -0 "$lock_pid" 2>/dev/null; then
          rm -f -- "${LOCK_DIR_FALLBACK}/pid" 2>/dev/null || true
          rmdir "$LOCK_DIR_FALLBACK" 2>/dev/null || true
          if mkdir "$LOCK_DIR_FALLBACK" 2>/dev/null; then
            printf '%s\n' "$$" >"${LOCK_DIR_FALLBACK}/pid"
            LOCK_DIR_OWNED=1
            export SBM_LOCK_HELD=1
            return 0
          fi
        fi
        c_danger "检测到另一个 sbm 实例正在运行，请勿并发写入配置！"
        exit 1
      fi
      printf '%s\n' "$$" >"${LOCK_DIR_FALLBACK}/pid"
      LOCK_DIR_OWNED=1
    fi
    export SBM_LOCK_HELD=1
    return 0
  fi
  exec 9>"$LOCK_FILE" || {
    c_danger "无法打开并发锁文件: ${LOCK_FILE}"
    exit 1
  }
  LOCK_FD_OPEN=1
  if ! flock -n 9; then
    c_danger "检测到另一个 sbm 实例正在运行，请勿并发写入配置！"
    exit 1
  fi
  export SBM_LOCK_HELD=1
  if ((LOCK_DIR_OWNED)) && [[ -n ${LOCK_DIR_FALLBACK:-} && -d $LOCK_DIR_FALLBACK ]]; then
    rm -f -- "${LOCK_DIR_FALLBACK}/pid" 2>/dev/null || true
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
    x86_64 | amd64)  ARCH_TGZ_SUFFIX="linux-amd64.tar.gz"; ARCH_LABEL="amd64" ;;
    aarch64 | arm64) ARCH_TGZ_SUFFIX="linux-arm64.tar.gz"; ARCH_LABEL="arm64" ;;
    *) c_danger "不支持的系统架构: $(uname -m)（仅支持 amd64 / arm64）"; exit 1 ;;
  esac

  [[ -r /etc/os-release ]] || { c_danger "无法识别操作系统（缺少 /etc/os-release）！"; exit 1; }
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  local ver="${VERSION_ID:-}" id_like="${ID_LIKE:-}"

  case "$OS_ID" in
    alpine)
      OS_TYPE="alpine"; PKG_MGR="apk"; OS_SHORT="Alpine ${ver}"; SERVICE_PATH="/etc/init.d/sing-box"
      command -v rc-service >/dev/null 2>&1 || { c_danger "未检测到 OpenRC (rc-service)。"; exit 1; }
      ;;
    debian | ubuntu)
      OS_TYPE="debian"; PKG_MGR="apt"; OS_SHORT="${OS_ID^} ${ver}"; SERVICE_PATH="/etc/systemd/system/sing-box.service"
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
      OS_SHORT="${NAME:-$OS_ID} ${ver}"; SERVICE_PATH="/etc/systemd/system/sing-box.service"
      ;;
    *)
      if [[ $id_like == *debian* || $id_like == *ubuntu* ]] && command -v apt-get >/dev/null 2>&1; then
        OS_TYPE="debian"; PKG_MGR="apt"; OS_SHORT="${NAME:-$OS_ID} ${ver}"; SERVICE_PATH="/etc/systemd/system/sing-box.service"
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
        OS_SHORT="${NAME:-$OS_ID} ${ver}"; SERVICE_PATH="/etc/systemd/system/sing-box.service"
      else
        c_danger "仅支持 Debian / Ubuntu / RHEL (systemd) 与 Alpine (OpenRC)。"
        exit 1
      fi
      ;;
  esac

  if [[ $OS_TYPE == alpine ]] || compgen -G '/lib/ld-musl-*' >/dev/null 2>&1; then
    ARCH_TGZ_SUFFIX="linux-${ARCH_LABEL}-musl.tar.gz"
  fi

  if [[ $OS_TYPE != alpine ]]; then
    if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
      c_danger "未检测到运行中的 systemd，无法托管 sing-box 服务。"
      exit 1
    fi
  fi
}

# ───────── [Sec 4] 依赖引导与 /usr/local/bin/sbm 注册 ─────────
ensure_deps() {
  local pkgs=() c log="${RUN_TMP}/deps.log"
  for c in curl jq openssl tar ss flock setcap ps; do
    command -v "$c" >/dev/null 2>&1 && continue
    case "$c" in
      ss)     [[ $PKG_MGR == dnf || $PKG_MGR == yum ]] && pkgs+=(iproute) || pkgs+=(iproute2) ;;
      flock)  [[ $PKG_MGR == apk ]] && pkgs+=(flock) || pkgs+=(util-linux) ;;
      setcap) [[ $PKG_MGR == apt ]] && pkgs+=(libcap2-bin) || { [[ $PKG_MGR == apk ]] && pkgs+=(libcap-setcap) || pkgs+=(libcap); } ;;
      ps)     [[ $PKG_MGR == dnf || $PKG_MGR == yum ]] && pkgs+=(procps-ng) || pkgs+=(procps) ;;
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
    if [[ -e $SCRIPT_LINK || -L $SCRIPT_LINK ]]; then
      if [[ ! -f $SCRIPT_LINK ]] || ! grep -q "$PANEL_SIG" "$SCRIPT_LINK" 2>/dev/null; then
        c_warn "检测到 ${SCRIPT_LINK} 已存在且非本面板脚本。"
        confirm "是否替换为本面板快捷命令 sbm？" || return 0
      fi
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
      if curl -fsSL --connect-timeout 4 --max-time 12 "$u" -o "${RUN_TMP}/sbm.sh" 2>/dev/null \
        && grep -q "$PANEL_SIG" "${RUN_TMP}/sbm.sh"; then
        dl_ok=1
        break
      fi
    done < <(gh_urls "$SCRIPT_URL")
    if ((dl_ok)); then
      if [[ -e $SCRIPT_LINK || -L $SCRIPT_LINK ]]; then
        if [[ ! -f $SCRIPT_LINK ]] || ! grep -q "$PANEL_SIG" "$SCRIPT_LINK" 2>/dev/null; then
          c_warn "检测到 ${SCRIPT_LINK} 已存在且非本面板脚本。"
          confirm "是否替换为本面板快捷命令 sbm？" || return 0
        fi
      fi
      if [[ -L $SCRIPT_LINK || ! -x $SCRIPT_LINK ]] || ! cmp -s "${RUN_TMP}/sbm.sh" "$SCRIPT_LINK" 2>/dev/null; then
        mkdir -p /usr/local/bin
        chmod 755 /usr/local /usr/local/bin 2>/dev/null || true
        local tmp_link="${SCRIPT_LINK}.tmp.$$"
        if install -m 755 "${RUN_TMP}/sbm.sh" "$tmp_link" 2>/dev/null && mv -f "$tmp_link" "$SCRIPT_LINK"; then
          c_tip "已自动注册/更新快捷命令 ${SCRIPT_LINK}（输入 sbm 启动）"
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
ensure_sb_user() {
  if ! getent group "$SB_GROUP" >/dev/null 2>&1 && ! grep -q "^${SB_GROUP}:" /etc/group 2>/dev/null; then
    if [[ $OS_TYPE == alpine ]]; then
      addgroup -S "$SB_GROUP" >/dev/null 2>&1 || true
    else
      groupadd -r "$SB_GROUP" >/dev/null 2>&1 || true
    fi
  fi
  if ! id "$SB_USER" >/dev/null 2>&1; then
    if [[ $OS_TYPE == alpine ]]; then
      adduser -S -D -H -s /sbin/nologin -G "$SB_GROUP" "$SB_USER" >/dev/null 2>&1 || true
    else
      local nologin="/usr/sbin/nologin"
      [[ -x $nologin ]] || nologin="/sbin/nologin"
      useradd -r -M -s "$nologin" -g "$SB_GROUP" "$SB_USER" >/dev/null 2>&1 || true
    fi
  fi
  id "$SB_USER" >/dev/null 2>&1 || {
    c_danger "创建系统运行用户 ${SB_USER} 失败。"
    return 1
  }
}

ensure_dirs() {
  ensure_sb_user || return 1
  mkdir -p "$SB_ETC" "$CERT_DIR" "$LOG_DIR"
  chmod 755 /usr/local /usr/local/bin /usr/local/etc 2>/dev/null || true
  chown root:"$SB_GROUP" "$SB_ETC" "$CERT_DIR" || {
    c_danger "设置 ${SB_ETC} / ${CERT_DIR} 目录属主失败。"
    return 1
  }
  chmod 750 "$SB_ETC" "$CERT_DIR"
  if [[ -L $LOG_DIR ]]; then
    c_danger "日志目录不能为符号链接: ${LOG_DIR}"
    return 1
  fi
  chown root:"$SB_GROUP" "$LOG_DIR" || {
    c_danger "设置 ${LOG_DIR} 目录属主失败。"
    return 1
  }
  chmod 750 "$LOG_DIR"
  if [[ -L $ERROR_LOG ]]; then
    c_danger "检测到不安全的日志符号链接，已拒绝操作: ${ERROR_LOG}"
    return 1
  fi
  if [[ ! -e $ERROR_LOG ]]; then
    : >"$ERROR_LOG" || {
      c_danger "创建日志文件失败: ${ERROR_LOG}"
      return 1
    }
  elif [[ ! -f $ERROR_LOG ]]; then
    c_danger "日志路径不是常规文件: ${ERROR_LOG}"
    return 1
  fi
  chown "${SB_USER}:${SB_GROUP}" "$ERROR_LOG" && chmod 640 "$ERROR_LOG" || {
    c_danger "设置 ${ERROR_LOG} 权限失败。"
    return 1
  }
  command -v restorecon >/dev/null 2>&1 && restorecon -RF "$SB_ETC" "$LOG_DIR" 2>/dev/null || true
}

_list_sb_pids() {
  local sb_uid="" ps_out=""
  sb_uid=$(id -u "$SB_USER" 2>/dev/null || true)
  [[ $sb_uid =~ ^[0-9]+$ ]] || return 0
  if ps_out=$(ps -eo pid,uid,args 2>/dev/null) || ps_out=$(ps -o pid,uid,args 2>/dev/null); then
    awk -v u="$sb_uid" -v b="$SB_BIN" '$1 ~ /^[0-9]+$/ && $2 == u && $3 == b {print $1}' <<<"$ps_out"
    return 0
  fi
  local pdir="" pid="" p_uid="" p_arg0=""
  for pdir in /proc/[0-9]*; do
    [[ -d $pdir ]] || continue
    pid="${pdir#/proc/}"
    p_uid=$(awk '/^Uid:/{print $2; exit}' "${pdir}/status" 2>/dev/null || true)
    [[ $p_uid == "$sb_uid" ]] || continue
    IFS= read -r -d '' p_arg0 <"${pdir}/cmdline" 2>/dev/null || true
    [[ $p_arg0 == "$SB_BIN" ]] && printf '%s\n' "$pid"
  done
}

sb_proc_alive() {
  svc_ctl is-active || return 1
  if [[ -n $(_list_sb_pids) ]]; then
    return 0
  fi
  if [[ $OS_TYPE != alpine ]] && command -v systemctl >/dev/null 2>&1; then
    local main_pid=""
    main_pid=$(systemctl show -p MainPID --value sing-box 2>/dev/null || true)
    [[ $main_pid =~ ^[1-9][0-9]*$ ]] && kill -0 "$main_pid" 2>/dev/null && return 0
  fi
  return 1
}

openrc_supports_caps() {
  command -v supervise-daemon >/dev/null 2>&1 || return 1
  local help_out=""
  help_out=$(RC_SVCNAME=sing-box supervise-daemon sing-box --help 2>&1 || true)
  [[ $help_out == *capabilities* ]]
}

apply_sb_caps() {
  [[ -x $SB_BIN ]] || return 0
  if [[ $OS_TYPE == alpine ]] && ! openrc_supports_caps; then
    chown root:"$SB_GROUP" "$SB_BIN" && chmod 750 "$SB_BIN" || {
      c_warn "设置 ${SB_BIN} 权限失败。"
      return 1
    }
    setcap cap_net_bind_service=+ep "$SB_BIN" 2>/dev/null || {
      c_warn "为 ${SB_BIN} 设置 cap_net_bind_service 失败，低端口绑定可能受限。"
      return 1
    }
  fi
}

_kill_orphan_sb_procs() {
  local pids="" p=""
  pids=$(_list_sb_pids)
  [[ -n $pids ]] || return 0
  for p in $pids; do kill -TERM "$p" 2>/dev/null || true; done
  sleep_frac 0.3
  pids=$(_list_sb_pids)
  for p in $pids; do kill -KILL "$p" 2>/dev/null || true; done
}

svc_ctl() {
  local action="$1"
  (
    exec 9>&- 2>/dev/null || true
    if [[ $OS_TYPE == alpine ]]; then
      case "$action" in
        is-active)  rc-service sing-box status >/dev/null 2>&1 ;;
        is-enabled) rc-update show default 2>/dev/null | awk '$1=="sing-box"{f=1} END{exit !f}' ;;
        enable)     rc-update add sing-box default >/dev/null 2>&1 ;;
        disable)    rc-update del sing-box default >/dev/null 2>&1 ;;
        start)
          local st_rc=0
          rc-service sing-box status >/dev/null 2>&1 || st_rc=$?
          if ((st_rc != 0 && st_rc != 3)); then
            rc-service sing-box zap >/dev/null 2>&1 || true
            _kill_orphan_sb_procs
          fi
          rc-service sing-box start >/dev/null 2>&1
          ;;
        stop)
          [[ -f $SERVICE_PATH ]] || { _kill_orphan_sb_procs; exit 0; }
          if rc-service sing-box status >/dev/null 2>&1; then
            rc-service sing-box stop >/dev/null 2>&1 || rc-service sing-box zap >/dev/null 2>&1 || true
          else
            local st_rc=$?
            ((st_rc == 3)) && { _kill_orphan_sb_procs; exit 0; }
            rc-service sing-box stop >/dev/null 2>&1 || true
            rc-service sing-box zap >/dev/null 2>&1 || true
          fi
          _kill_orphan_sb_procs
          ! rc-service sing-box status >/dev/null 2>&1
          ;;
        restart)
          rc-service sing-box stop >/dev/null 2>&1 || true
          local st_rc=0
          rc-service sing-box status >/dev/null 2>&1 || st_rc=$?
          if ((st_rc != 3)); then
            rc-service sing-box zap >/dev/null 2>&1 || true
          fi
          _kill_orphan_sb_procs
          rc-service sing-box start >/dev/null 2>&1
          ;;
        *) rc-service sing-box "$action" >/dev/null 2>&1 ;;
      esac
    else
      case "$action" in
        is-active | is-enabled) systemctl "$action" --quiet sing-box 2>/dev/null ;;
        stop)
          if systemctl is-active --quiet sing-box 2>/dev/null; then
            systemctl stop sing-box >/dev/null 2>&1 || true
          fi
          _kill_orphan_sb_procs
          ! systemctl is-active --quiet sing-box 2>/dev/null
          ;;
        restart)
          systemctl daemon-reload >/dev/null 2>&1 || true
          systemctl reset-failed sing-box >/dev/null 2>&1 || true
          systemctl restart sing-box >/dev/null 2>&1
          ;;
        *) systemctl "$action" sing-box >/dev/null 2>&1 ;;
      esac
    fi
  )
}

install_service_unit() {
  ensure_dirs || return 1
  apply_sb_caps || true
  local is_new_unit=0
  [[ ! -f $SERVICE_PATH ]] && is_new_unit=1
  if [[ $OS_TYPE == alpine ]]; then
    local cap_line="" hard_nofile="" rc_nofile=1048576
    openrc_supports_caps && cap_line='capabilities="^cap_net_bind_service"'
    hard_nofile=$(awk '/^Max open files/{print $5; exit}' /proc/1/limits 2>/dev/null || true)
    [[ $hard_nofile =~ ^[0-9]+$ ]] || hard_nofile=$(ulimit -Hn 2>/dev/null || true)
    if [[ $hard_nofile =~ ^[0-9]+$ ]] && ((hard_nofile >= 1024 && hard_nofile < rc_nofile)); then
      rc_nofile="$hard_nofile"
    fi
    cat <<INIT >"$SERVICE_PATH"
#!/sbin/openrc-run
name="sing-box"
supervisor="supervise-daemon"
respawn_delay=3
command="${SB_BIN}"
command_args="run -c ${SB_CONFIG}"
command_user="${SB_USER}:${SB_GROUP}"
${cap_line}
output_log="${ERROR_LOG}"
error_log="${ERROR_LOG}"
rc_ulimit="-n ${rc_nofile}"

depend() {
  need net
  after firewall
}

start_pre() {
  if [ -L "${LOG_DIR}" ]; then
    return 1
  fi
  mkdir -p "${LOG_DIR}"
  chown root:"${SB_GROUP}" "${LOG_DIR}"
  chmod 750 "${LOG_DIR}"
  if [ -L "${ERROR_LOG}" ]; then
    return 1
  fi
  if [ ! -e "${ERROR_LOG}" ]; then
    : >"${ERROR_LOG}"
  elif [ ! -f "${ERROR_LOG}" ]; then
    return 1
  fi
  chown "${SB_USER}:${SB_GROUP}" "${ERROR_LOG}"
  chmod 640 "${ERROR_LOG}"
}
INIT
    chmod 755 "$SERVICE_PATH"
    ((is_new_unit)) && { svc_ctl enable || true; }
  else
    cat <<UNIT >"$SERVICE_PATH"
[Unit]
Description=sing-box Service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target
StartLimitIntervalSec=0

[Service]
User=${SB_USER}
Group=${SB_GROUP}
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=${SB_BIN} run -c ${SB_CONFIG}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3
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
    cat <<LOGROTATE >/etc/logrotate.d/sing-box
${ERROR_LOG} {
    daily
    rotate 7
    size 20M
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    create 0640 ${SB_USER} ${SB_GROUP}
}
LOGROTATE
    chmod 644 /etc/logrotate.d/sing-box
  fi
}

fmt_status() {
  local v=""
  v=$(get_local_version)
  if sb_proc_alive; then
    printf '%s%s%s 运行中  %s' "$G" "$CH_ON" "$N" "$v"
  elif svc_ctl is-active; then
    printf '%s%s%s 异常重启中  %s' "$Y" "$CH_OFF" "$N" "$v"
  elif [[ -f $SERVICE_PATH && -x $SB_BIN ]]; then
    printf '%s%s%s 已停止  %s' "$R" "$CH_OFF" "$N" "$v"
  elif [[ -x $SB_BIN ]]; then
    printf '%s%s%s 未注册服务  %s' "$Y" "$CH_OFF" "$N" "$v"
  else
    printf '%s%s%s 未安装' "$R" "$CH_OFF" "$N"
  fi
}

# ───────── [Sec 6] sing-box 内核管理 (无 geoip/geosite) ─────────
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
    nap = split(ap, ppa, "."); nbp = split(bp, ppb, ".")
    np = (nap > nbp ? nap : nbp)
    for (i = 1; i <= np; i++) {
      if (i > nap) exit 1
      if (i > nbp) exit 0
      xa = ppa[i]; xb = ppb[i]
      numa = (xa ~ /^[0-9]+$/); numb = (xb ~ /^[0-9]+$/)
      if (numa && numb) {
        if (xa + 0 > xb + 0) exit 0
        if (xa + 0 < xb + 0) exit 1
      } else if (numa != numb) {
        exit (numa ? 1 : 0)
      } else {
        if (xa > xb) exit 0
        if (xa < xb) exit 1
      }
    }
    exit 0
  }'
}

get_local_version() {
  [[ -x $SB_BIN ]] || { LOCAL_VER=""; printf '未安装'; return 0; }
  local out="" v=""
  out=$("$SB_BIN" version 2>/dev/null | head -n 1 || true)
  [[ $out =~ sing-box[[:space:]]+version[[:space:]]+v?([0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.]+)?) ]] && v="${BASH_REMATCH[1]}"
  if [[ -n $v ]]; then
    LOCAL_VER="$v"
    printf 'v%s' "$v"
  else
    LOCAL_VER=""
    printf '未知'
  fi
}

verify_sb_compat() {
  local bin="$1" magic="" out="" rc=0
  magic=$(LC_ALL=C head -c 4 "$bin" 2>/dev/null || true)
  [[ $magic == $'\x7fELF' ]] || { c_danger "下载的文件不是有效的 Linux ELF 可执行程序！"; return 1; }
  out=$("$bin" version 2>&1) || rc=$?
  if ((rc != 0)) || [[ ! $out =~ ^sing-box[[:space:]]+version[[:space:]]+ ]]; then
    c_danger "sing-box 二进制兼容性检查失败: ${out}"
    return 1
  fi
}

fetch_sb_release() {
  LATEST_TAG=""; LATEST_VER=""; CANDIDATE_URLS=(); CANDIDATE_SHA=()
  local api_direct="https://api.github.com/repos/${OFFICIAL_REPO}/releases/latest" api_json="" eff_url="" u="" api_sha="" sha_from_proxy=0
  while IFS= read -r u; do
    [[ -n $u ]] || continue
    api_json=$(curl -fsSL --connect-timeout 4 --max-time 8 "$u" 2>/dev/null || true)
    if [[ -n $api_json ]] && jq -e '(.tag_name // "") | type == "string" and length > 0' >/dev/null 2>&1 <<<"$api_json"; then
      LATEST_TAG=$(jq -r '.tag_name' <<<"$api_json")
      if [[ $LATEST_TAG =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z._-]+)?$ ]]; then
        LATEST_VER="${LATEST_TAG#v}"
        local asset_name="sing-box-${LATEST_VER}-${ARCH_TGZ_SUFFIX}"
        api_sha=$(jq -r --arg n "$asset_name" '
          (.assets // [])[] | select(.name == $n) | (.digest // "")
        ' <<<"$api_json" 2>/dev/null | head -n 1 || true)
        api_sha="${api_sha#sha256:}"
        api_sha="${api_sha,,}"
        [[ $api_sha =~ ^[0-9a-f]{64}$ ]] || api_sha=""
        [[ -n $GH_PROXY && $u == "${GH_PROXY}"* ]] && sha_from_proxy=1 || sha_from_proxy=0
        break
      fi
      LATEST_TAG=""; LATEST_VER=""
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
        LATEST_VER="${LATEST_TAG#v}"
        break
      fi
      LATEST_TAG=""; LATEST_VER=""
    done < <(gh_urls "$rel_page")
  fi

  [[ -n $LATEST_TAG ]] || { c_danger "无法获取 sing-box 最新版本信息，请检查网络。"; return 1; }
  LATEST_VER="${LATEST_TAG#v}"

  local asset_name="sing-box-${LATEST_VER}-${ARCH_TGZ_SUFFIX}"
  local raw_url="https://github.com/${OFFICIAL_REPO}/releases/download/${LATEST_TAG}/${asset_name}"
  CANDIDATE_URLS=()
  while IFS= read -r u; do
    [[ -n $u ]] || continue
    CANDIDATE_URLS+=("$u")
    if [[ -n $api_sha ]]; then
      if ((!sha_from_proxy)) || [[ -n $GH_PROXY && $u == "${GH_PROXY}"* ]]; then
        CANDIDATE_SHA["$u"]="$api_sha"
      fi
    fi
  done < <(gh_urls "$raw_url")
}

_restore_sb_bin() {
  local bak="$1" rb="${SB_BIN}.rb.$$"
  if install -m 755 -o root -g root "$bak" "$rb" && mv -f "$rb" "$SB_BIN"; then
    command -v restorecon >/dev/null 2>&1 && restorecon -F "$SB_BIN" 2>/dev/null || true
    apply_sb_caps || true
    return 0
  fi
  rm -f -- "$rb" 2>/dev/null || true
  return 1
}

_restore_service_unit() {
  local bak="$1" mode=644
  [[ $OS_TYPE == alpine ]] && mode=755
  install -m "$mode" -o root -g root "$bak" "$SERVICE_PATH" 2>/dev/null || return 1
  [[ $OS_TYPE != alpine ]] && systemctl daemon-reload >/dev/null 2>&1 || true
  return 0
}

deploy_or_upgrade_sb() {
  local is_upgrade=0
  [[ -x $SB_BIN ]] && is_upgrade=1
  header "$( ((is_upgrade)) && echo "升级内核" || echo "安装内核" )"

  local cur_v
  get_local_version >/dev/null
  cur_v=$(get_local_version)
  c_info "正在查询最新版本 (${OFFICIAL_REPO})…"
  fetch_sb_release || { pause; return 1; }

  ui_kv "系统" "${OS_SHORT} (${ARCH_LABEL})"
  ui_kv "当前" "$cur_v"
  ui_kv "最新" "v${LATEST_VER}"
  echo

  if ! ver_ge "$LATEST_VER" "1.12.0"; then
    c_warn "检测到版本 v${LATEST_VER} 低于推荐基线 1.12.0，部分现代特性可能不兼容。"
  fi

  if ((is_upgrade)) && [[ $LOCAL_VER == "$LATEST_VER" ]]; then
    c_tip "当前已是最新版本 v${LATEST_VER}。"
    confirm "是否仍要覆盖安装？" || return 2
  elif ((is_upgrade)); then
    c_info "准备自动升级至 v${LATEST_VER}…"
  else
    c_info "准备自动安装 sing-box v${LATEST_VER}…"
  fi

  local asset_name="sing-box-${LATEST_VER}-${ARCH_TGZ_SUFFIX}"
  local dl_dir="${RUN_TMP}/sb_dl"
  rm -rf -- "$dl_dir" && mkdir -p "${dl_dir}/ext"
  mkdir -p /usr/local/bin && chmod 755 /usr/local /usr/local/bin 2>/dev/null || true
  local u dl_ok=0 expected_sha="" actual_sha="" no_dgst_prompted=0 no_dgst_allow=0 staged_bin="${SB_BIN}.new.$$" extracted_bin="" tar_err=""
  STAGED_BIN="$staged_bin"
  c_info "正在下载 ${asset_name}…"
  for u in "${CANDIDATE_URLS[@]}"; do
    rm -rf -- "${dl_dir}/sb.tar.gz" "${dl_dir}/ext" "$staged_bin"
    mkdir -p "${dl_dir}/ext"
    curl -fsSL --connect-timeout 10 --max-time 180 -o "${dl_dir}/sb.tar.gz" "$u" 2>/dev/null || continue
    expected_sha="${CANDIDATE_SHA[$u]:-}"
    if [[ -n $expected_sha ]]; then
      actual_sha=$(sha256sum "${dl_dir}/sb.tar.gz" 2>/dev/null | awk '{print tolower($1)}')
      if [[ $actual_sha != "$expected_sha" ]]; then
        c_warn "SHA256 校验未通过，尝试下一地址…"
        continue
      fi
      c_tip "SHA256 校验通过"
    else
      if ((!no_dgst_prompted)); then
        no_dgst_prompted=1
        c_warn "未获取到对应版本的 SHA256 摘要，无法校验安装包完整性。"
        confirm "是否仍继续安装未校验摘要的包？" && no_dgst_allow=1
      fi
      ((no_dgst_allow)) || break
    fi
    if tar_err=$(tar -xzof "${dl_dir}/sb.tar.gz" -C "${dl_dir}/ext" 2>&1); then
      extracted_bin=$(find "${dl_dir}/ext" -maxdepth 3 -type f -name 'sing-box' ! -type l 2>/dev/null | head -n 1 || true)
      if [[ -n $extracted_bin && -f $extracted_bin && ! -L $extracted_bin ]]; then
        if install -m 755 -o root -g root "$extracted_bin" "$staged_bin" 2>/dev/null \
          && verify_sb_compat "$staged_bin"; then
          dl_ok=1
          break
        fi
        rm -f -- "$staged_bin"
      fi
    else
      c_warn "解压安装包失败: ${tar_err%%$'\n'*}"
    fi
  done

  ((dl_ok == 1)) || { rm -f -- "$staged_bin"; STAGED_BIN=""; c_danger "下载、校验或二进制兼容性检查失败！"; pause; return 1; }
  ensure_base_files || { rm -f -- "$staged_bin"; STAGED_BIN=""; pause; return 1; }

  local test_out=""
  if ! test_out=$("$staged_bin" check -c "$SB_CONFIG" 2>&1); then
    c_danger "新版本对当前 config.json 校验失败，已保留原内核："
    printf '  %s\n' "$test_out" | head -n 10 >&2
    rm -f -- "$staged_bin"
    STAGED_BIN=""
    pause
    return 1
  fi

  local bin_bak="${RUN_TMP}/sing-box.bak.$$" svc_bak="${RUN_TMP}/sing-box.service.bak.$$" had_service=0 had_logrotate=0
  [[ -f $SERVICE_PATH ]] && had_service=1
  [[ -f /etc/logrotate.d/sing-box ]] && had_logrotate=1
  if ((is_upgrade)); then
    if ! cp -f "$SB_BIN" "$bin_bak" 2>/dev/null; then
      rm -f -- "$staged_bin" "$bin_bak"
      STAGED_BIN=""
      c_danger "备份旧版内核失败，已中止升级！"
      pause
      return 1
    fi
    if ((had_service)) && ! cp -f "$SERVICE_PATH" "$svc_bak" 2>/dev/null; then
      rm -f -- "$staged_bin" "$bin_bak" "$svc_bak"
      STAGED_BIN=""
      c_danger "备份服务单元文件失败，已中止升级！"
      pause
      return 1
    fi
  fi

  if ! mv -f "$staged_bin" "$SB_BIN"; then
    rm -f -- "$staged_bin" "$bin_bak" "$svc_bak"
    STAGED_BIN=""
    c_danger "安装二进制至 ${SB_BIN} 失败！"
    pause
    return 1
  fi
  STAGED_BIN=""
  command -v restorecon >/dev/null 2>&1 && restorecon -F "$SB_BIN" 2>/dev/null || true
  apply_sb_caps || true

  install_service_unit || {
    c_danger "写入服务单元配置失败！"
    if ((is_upgrade)) && [[ -f $bin_bak ]]; then
      _restore_sb_bin "$bin_bak" || true
      ((had_service)) && [[ -f $svc_bak ]] && _restore_service_unit "$svc_bak" || true
    else
      rm -f -- "$SB_BIN"
      if ((!had_service)) && [[ -f $SERVICE_PATH ]]; then
        rm -f -- "$SERVICE_PATH"
        [[ $OS_TYPE != alpine ]] && systemctl daemon-reload >/dev/null 2>&1 || true
      fi
      ((!had_logrotate)) && rm -f -- /etc/logrotate.d/sing-box
    fi
    rm -f -- "$bin_bak" "$svc_bak"
    pause
    return 1
  }
  if svc_ctl restart; then
    sleep_frac 0.8
    if sb_proc_alive; then
      rm -f -- "$bin_bak" "$svc_bak"
      c_tip "sing-box v${LATEST_VER} 部署成功并已以 ${SB_USER} 运行。"
      LOCAL_VER="$LATEST_VER"
      sleep_frac 0.9
      return 0
    fi
  fi

  c_danger "内核启动未保持存活，请检查日志 (${ERROR_LOG})。"
  if ((is_upgrade)) && [[ -f $bin_bak ]]; then
    c_warn "正在自动回滚至旧版本内核 ${cur_v}…"
    _restore_sb_bin "$bin_bak" || c_danger "回滚旧版本二进制失败！"
    if ((had_service)) && [[ -f $svc_bak ]]; then
      _restore_service_unit "$svc_bak" || true
    fi
    if svc_ctl restart && sleep_frac 0.8 && sb_proc_alive; then
      c_info "已回滚并恢复旧版本运行。"
    else
      c_danger "回滚后服务仍未恢复存活，请检查 ${ERROR_LOG}。"
    fi
  else
    svc_ctl stop || true
    svc_ctl disable || true
    rm -f -- "$SB_BIN"
    if ((!had_service)) && [[ -f $SERVICE_PATH ]]; then
      rm -f -- "$SERVICE_PATH"
      [[ $OS_TYPE != alpine ]] && systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    ((!had_logrotate)) && rm -f -- /etc/logrotate.d/sing-box
  fi
  rm -f -- "$bin_bak" "$svc_bak"
  pause
  return 1
}

# ───────── [Sec 7] 单一 config.json + state.json 原子事务引擎 ─────────
ensure_base_files() {
  ensure_dirs || return 1
  if [[ ! -s $SB_CONFIG ]] || ! jq -e 'type == "object"' "$SB_CONFIG" >/dev/null 2>&1; then
    [[ -s $SB_CONFIG ]] && {
      local bak_c=""
      bak_c="${SB_CONFIG}.bak.$(date +%s)"
      cp -f "$SB_CONFIG" "$bak_c" 2>/dev/null || true
      c_warn "检测到损坏的 config.json，已备份至 ${bak_c} 并重建。"
    }
    local tmp_c="${SB_ETC}/.config.init.$$.json"
    cat <<JSON >"$tmp_c"
{
  "log": {
    "level": "warn",
    "output": "${ERROR_LOG}",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "type": "local",
        "tag": "local"
      }
    ]
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      {
        "action": "sniff"
      }
    ],
    "default_domain_resolver": "local"
  }
}
JSON
    chown root:"$SB_GROUP" "$tmp_c" && chmod 640 "$tmp_c" && mv -f "$tmp_c" "$SB_CONFIG" || {
      rm -f -- "$tmp_c" 2>/dev/null || true
      c_danger "写入 ${SB_CONFIG} 失败。"
      return 1
    }
    if [[ -x $SB_BIN ]]; then
      get_local_version >/dev/null
      if [[ $LOCAL_VER =~ ^[0-9] ]] && ! ver_ge "$LOCAL_VER" "1.12.0"; then
        c_warn "当前 sing-box v${LOCAL_VER} 低于 1.12.0，默认配置语法可能不兼容。"
      fi
    fi
  else
    chown root:"$SB_GROUP" "$SB_CONFIG" && chmod 640 "$SB_CONFIG" || {
      c_danger "设置 ${SB_CONFIG} 权限失败。"
      return 1
    }
  fi

  if [[ ! -s $SB_STATE ]] || ! jq -e 'type == "object"' "$SB_STATE" >/dev/null 2>&1; then
    [[ -s $SB_STATE ]] && {
      local bak_s=""
      bak_s="${SB_STATE}.bak.$(date +%s)"
      cp -f "$SB_STATE" "$bak_s" 2>/dev/null || true
      c_warn "检测到损坏的 state.json，已备份至 ${bak_s} 并重建。"
    }
    local tmp_s="${SB_ETC}/.state.init.$$.json"
    cat <<'JSON' >"$tmp_s"
{
  "schema": 1,
  "disabled": [],
  "meta": {}
}
JSON
    chown root:root "$tmp_s" && chmod 600 "$tmp_s" && mv -f "$tmp_s" "$SB_STATE" || {
      rm -f -- "$tmp_s" 2>/dev/null || true
      c_danger "写入 ${SB_STATE} 失败。"
      return 1
    }
  else
    chown root:root "$SB_STATE" && chmod 600 "$SB_STATE" || {
      c_danger "设置 ${SB_STATE} 权限失败。"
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
  local tmp_state="${SB_ETC}/.state.tmp.$$.json"
  _stage_json_obj "$new_state" "$tmp_state" "state.json" || return 1
  if ! chown root:root "$tmp_state" || ! chmod 600 "$tmp_state" || ! mv -f "$tmp_state" "$SB_STATE"; then
    rm -f -- "$tmp_state" 2>/dev/null || true
    c_danger "写入 ${SB_STATE} 失败。"
    return 1
  fi
  c_tip "状态已保存（未重启在线服务）。"
}

commit_tx() {
  local has_state=0
  (($# >= 2)) && has_state=1
  local new_cfg="${1:-}" new_state="${2:-}"
  ensure_base_files || return 1

  local tmp_cfg="${SB_ETC}/.config.tmp.$$.json"
  local tmp_state="${SB_ETC}/.state.tmp.$$.json"
  _stage_json_obj "$new_cfg" "$tmp_cfg" "config.json" || return 1

  if ((has_state)); then
    if ! _stage_json_obj "$new_state" "$tmp_state" "state.json"; then
      rm -f -- "$tmp_cfg"
      return 1
    fi
  fi

  if [[ -x $SB_BIN ]]; then
    local test_out=""
    if ! test_out=$("$SB_BIN" check -c "$tmp_cfg" 2>&1); then
      rm -f -- "$tmp_cfg" "$tmp_state"
      c_danger "sing-box 配置校验 (sing-box check) 未通过，已保留原配置："
      printf '  %s\n' "$test_out" | head -n 12 >&2
      return 1
    fi
  else
    c_warn "尚未安装 sing-box 主程序，仅执行 JSON 结构校验。"
  fi

  local prev_cfg="${SB_ETC}/.config.prev.$$.json" prev_state="${SB_ETC}/.state.prev.$$.json"
  if ! cp -f "$SB_CONFIG" "$prev_cfg" || ! cp -f "$SB_STATE" "$prev_state"; then
    rm -f -- "$tmp_cfg" "$tmp_state" "$prev_cfg" "$prev_state" 2>/dev/null || true
    c_danger "备份现有配置/状态失败，已中止提交。"
    return 1
  fi

  if ! chown root:"$SB_GROUP" "$tmp_cfg" || ! chmod 640 "$tmp_cfg" || ! mv -f "$tmp_cfg" "$SB_CONFIG"; then
    rm -f -- "$tmp_cfg" "$tmp_state" "$prev_cfg" "$prev_state" 2>/dev/null || true
    c_danger "提交 ${SB_CONFIG} 失败。"
    return 1
  fi

  if ((has_state)); then
    if ! chown root:root "$tmp_state" || ! chmod 600 "$tmp_state" || ! mv -f "$tmp_state" "$SB_STATE"; then
      rm -f -- "$tmp_state" 2>/dev/null || true
      install -m 640 -o root -g "$SB_GROUP" "$prev_cfg" "${SB_ETC}/.config.rb.$$.json" 2>/dev/null \
        && mv -f "${SB_ETC}/.config.rb.$$.json" "$SB_CONFIG" 2>/dev/null || true
      rm -f -- "$prev_cfg" "$prev_state" "${SB_ETC}/.config.rb.$$.json" 2>/dev/null || true
      c_danger "提交 ${SB_STATE} 失败，已回滚配置。"
      return 1
    fi
  fi

  if svc_ctl is-active; then
    if svc_ctl restart; then
      sleep_frac 0.8
      if sb_proc_alive; then
        rm -f -- "$prev_cfg" "$prev_state" 2>/dev/null || true
        c_tip "配置已校验生效并重启服务。"
        return 0
      fi
    fi
    c_danger "服务重启未保持运行，正在自动恢复先前配置…"
    local rb_cfg="${SB_ETC}/.config.rb.$$.json" rb_state="${SB_ETC}/.state.rb.$$.json" rb_ok=1
    if ! install -m 640 -o root -g "$SB_GROUP" "$prev_cfg" "$rb_cfg" || ! mv -f "$rb_cfg" "$SB_CONFIG"; then
      rm -f -- "$rb_cfg" 2>/dev/null || true
      rb_ok=0
    fi
    if ! install -m 600 -o root -g root "$prev_state" "$rb_state" || ! mv -f "$rb_state" "$SB_STATE"; then
      rm -f -- "$rb_state" 2>/dev/null || true
      rb_ok=0
    fi
    rm -f -- "$prev_cfg" "$prev_state" 2>/dev/null || true
    if ((rb_ok)) && svc_ctl restart && sleep_frac 0.8 && sb_proc_alive; then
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
  local out=""
  [[ -s $SB_CONFIG ]] && out=$(jq -r '(.inbounds // []) | length' "$SB_CONFIG" 2>/dev/null || true)
  [[ $out =~ ^[0-9]+$ ]] && printf '%s' "$out" || printf '0'
}

disabled_inbound_count() {
  local out=""
  [[ -s $SB_STATE ]] && out=$(jq -r '(.disabled // []) | length' "$SB_STATE" 2>/dev/null || true)
  [[ $out =~ ^[0-9]+$ ]] && printf '%s' "$out" || printf '0'
}

get_outbound_ip_strategy() {
  [[ -f $SB_CONFIG ]] || { printf 'AsIs'; return 0; }
  local ds=""
  ds=$(jq -r '
    (if (.route.default_domain_resolver | type) == "object" then .route.default_domain_resolver.strategy else null end)
    // .dns.strategy
    // "AsIs"
  ' "$SB_CONFIG" 2>/dev/null | head -n 1 || true)
  printf '%s' "${ds:-AsIs}"
}

fmt_ip_strategy() {
  case "${1:-$(get_outbound_ip_strategy)}" in
    prefer_ipv4) printf '优先 IPv4 (prefer_ipv4)' ;;
    prefer_ipv6) printf '优先 IPv6 (prefer_ipv6)' ;;
    ipv4_only)   printf '仅 IPv4 (ipv4_only)' ;;
    ipv6_only)   printf '仅 IPv6 (ipv6_only)' ;;
    *)           printf '系统默认 (AsIs)' ;;
  esac
}

set_outbound_ip_strategy() {
  local ds="$1" new_cfg="" base_cfg=""
  ensure_base_files || return 1
  base_cfg=$(jq '
    .dns = (.dns // {})
    | .dns.servers = (
        if any(.dns.servers[]?; .type == "local") then
          (.dns.servers | map(if .type == "local" and ((.tag // "") == "") then .tag = "local" else . end))
        else
          ((.dns.servers // []) + [{"type": "local", "tag": "local"}])
        end
      )
    | .route = (.route // {"rules": [{"action": "sniff"}]})
    | if any(.outbounds[]?; .tag == "direct" and .type == "direct") then .
      else .outbounds = ([{"type": "direct", "tag": "direct"}] + (.outbounds // []))
      end
  ' "$SB_CONFIG") || { c_danger "读取出站配置失败。"; return 1; }
  local local_tag=""
  local_tag=$(jq -r '[.dns.servers[]? | select(.type == "local")][0].tag // "local"' <<<"$base_cfg") || { c_danger "读取 DNS 配置失败。"; return 1; }
  if [[ $ds == "AsIs" ]]; then
    new_cfg=$(jq --arg lt "$local_tag" '
      .dns |= del(.strategy)
      | .route.default_domain_resolver = (
          if (.route.default_domain_resolver | type) == "object" then
            (.route.default_domain_resolver | del(.strategy) | .server = (.server // $lt)
             | if (keys == ["server"]) then .server else . end)
          elif (.route.default_domain_resolver | type) == "string" and (.route.default_domain_resolver | length) > 0 then
            .route.default_domain_resolver
          else
            $lt
          end
        )
      | (.outbounds[] | select(.tag == "direct" and .type == "direct")) |= del(.domain_resolver)
    ' <<<"$base_cfg") || { c_danger "更新出站策略配置失败。"; return 1; }
  else
    new_cfg=$(jq --arg ds "$ds" --arg lt "$local_tag" '
      .dns.strategy = $ds
      | .route.default_domain_resolver = (
          if (.route.default_domain_resolver | type) == "object" then
            (.route.default_domain_resolver | .server = (.server // $lt) | .strategy = $ds)
          elif (.route.default_domain_resolver | type) == "string" and (.route.default_domain_resolver | length) > 0 then
            {"server": .route.default_domain_resolver, "strategy": $ds}
          else
            {"server": $lt, "strategy": $ds}
          end
        )
      | (.outbounds[] | select(.tag == "direct" and .type == "direct")) |= del(.domain_resolver)
    ' <<<"$base_cfg") || { c_danger "更新出站策略配置失败。"; return 1; }
  fi
  commit_tx "$new_cfg"
}

# ───────── [Sec 8] 三模式统一证书引擎 ─────────
set_cert_perms() {
  local dir="$1"
  [[ -d $dir && ! -L $dir ]] || { c_danger "证书目录无效或为符号链接: ${dir}"; return 1; }
  chown root:"$SB_GROUP" "$dir" || { c_danger "设置证书目录属主失败: ${dir}"; return 1; }
  chmod 750 "$dir"
  if [[ -e ${dir}/fullchain.pem ]]; then
    [[ -f ${dir}/fullchain.pem && ! -L ${dir}/fullchain.pem ]] || { c_danger "拒绝符号链接或非常规证书文件: ${dir}/fullchain.pem"; return 1; }
    chown root:"$SB_GROUP" "${dir}/fullchain.pem" || { c_danger "设置证书属主失败。"; return 1; }
    chmod 644 "${dir}/fullchain.pem"
  fi
  if [[ -e ${dir}/privkey.pem ]]; then
    [[ -f ${dir}/privkey.pem && ! -L ${dir}/privkey.pem ]] || { c_danger "拒绝符号链接或非常规私钥文件: ${dir}/privkey.pem"; return 1; }
    chown root:"$SB_GROUP" "${dir}/privkey.pem" || { c_danger "设置私钥属主失败。"; return 1; }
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
  local path="$1" out=""
  [[ -s $SB_CONFIG && -s $SB_STATE ]] || { printf '%s' "-1"; return 1; }
  out=$(jq -r --arg p "$path" --slurpfile st "$SB_STATE" '
    select(type == "object")
    | ($st[0] | select(type == "object")) as $s
    | (
        [ .inbounds[]?.tls.certificate_path | select(. == $p) ]
        + [ $s.disabled[]?.tls.certificate_path | select(. == $p) ]
      ) | length
  ' "$SB_CONFIG" 2>/dev/null) || { printf '%s' "-1"; return 1; }
  [[ $out =~ ^[0-9]+$ ]] || { printf '%s' "-1"; return 1; }
  printf '%s' "$out"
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
    refs=$(count_cert_refs "${d}/fullchain.pem") || refs="未知"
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
  if (exec 9>&- 2>/dev/null || true; umask 022; curl -fsSL --connect-timeout 10 --max-time 60 https://get.acme.sh | sh -s >"$log" 2>&1) && [[ -x $ACME_BIN ]]; then
    (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --set-default-ca --server letsencrypt >/dev/null 2>&1) || true
    c_tip "acme.sh 安装完成"
    return 0
  fi
  c_danger "acme.sh 安装失败："
  tail -n 10 "$log" 2>/dev/null >&2 || true
  return 1
}

_cert_matches_host() {
  local cert="$1" host="${2,,}"
  if openssl x509 -in "$cert" -noout -checkhost "$host" >/dev/null 2>&1 </dev/null; then
    return 0
  fi
  local help_out=""
  help_out=$(openssl x509 -help 2>&1 || true)
  [[ $help_out == *"-checkhost"* ]] && return 1
  local san_list="" cn="" item=""
  san_list=$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null </dev/null \
    | tr ',' '\n' | sed -n 's/^[[:space:]]*DNS:[[:space:]]*//p' || true)
  if [[ -n $san_list ]]; then
    while IFS= read -r item; do
      item="${item//[[:space:]]/}"; item="${item,,}"
      [[ -z $item ]] && continue
      if [[ $item == "$host" ]]; then return 0; fi
      if [[ $item == \*.* && $host == *."${item#*.}" && ${host%."${item#*.}"} != *.* ]]; then return 0; fi
    done <<<"$san_list"
    return 1
  fi
  cn=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null </dev/null \
    | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' | head -n 1 || true)
  cn="${cn//[[:space:]]/}"; cn="${cn,,}"
  [[ -n $cn ]] && { [[ $cn == "$host" ]] || [[ $cn == \*.* && $host == *."${cn#*.}" && ${host%."${cn#*.}"} != *.* ]]; }
}

_atomic_replace_cert_pair() {
  local out_dir="$1" src_c="${2:-}" src_k="${3:-}"
  local dst_c="${out_dir}/fullchain.pem" dst_k="${out_dir}/privkey.pem"
  local bak_c="${RUN_TMP}/cert_c.bak.$$" had_c=0
  [[ -f $dst_c ]] && { cp -f "$dst_c" "$bak_c" 2>/dev/null || return 1; had_c=1; }
  if [[ -n $src_c ]] && ! mv -f "$src_c" "$dst_c"; then
    rm -f -- "$bak_c" 2>/dev/null || true
    return 1
  fi
  if [[ -n $src_k ]] && ! mv -f "$src_k" "$dst_k"; then
    if ((had_c)); then
      install -m 644 -o root -g "$SB_GROUP" "$bak_c" "$dst_c" 2>/dev/null || true
    else
      rm -f -- "$dst_c" 2>/dev/null || true
    fi
    rm -f -- "$bak_c" 2>/dev/null || true
    return 1
  fi
  rm -f -- "$bak_c" 2>/dev/null || true
  return 0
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
        apk)
          apk add --no-cache dcron >/dev/null 2>&1 || true
          rc-update add dcron default >/dev/null 2>&1 || true
          rc-service dcron start >/dev/null 2>&1 || true
          ;;
        apt)
          DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 \
            && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cron >/dev/null 2>&1 || true
          systemctl enable --now cron >/dev/null 2>&1 || true
          ;;
        dnf | yum)
          "$PKG_MGR" install -y -q cronie >/dev/null 2>&1 || true
          systemctl enable --now crond >/dev/null 2>&1 || true
          ;;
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

  local acme_had_ecc=0 acme_had_rsa=0
  [[ -e "/root/.acme.sh/${dom}_ecc" ]] && acme_had_ecc=1
  [[ -e "/root/.acme.sh/${dom}" ]] && acme_had_rsa=1

  c_info "正在申请 ${dom} 证书…"
  local rc=0 issued_fresh=0
  (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --issue -d "$dom" --standalone --server letsencrypt --keylength ec-256 ${v6_flag[@]+"${v6_flag[@]}"}) || rc=$?
  if ((rc == 0)); then
    issued_fresh=1
  elif ((rc == 2)); then
    c_info "${dom} 证书已存在且有效，同步安装。"
  else
    printf '\n' >&2
    c_danger "ACME HTTP-01 申请失败，请检查域名解析与 80/tcp 连通性。"
    if ((acme_had_ecc == 0)) && [[ -e "/root/.acme.sh/${dom}_ecc" ]]; then
      (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --remove -d "$dom" --ecc >/dev/null 2>&1) || true
      rm -rf -- "/root/.acme.sh/${dom}_ecc" 2>/dev/null || true
    fi
    if ((acme_had_rsa == 0)) && [[ -e "/root/.acme.sh/${dom}" ]]; then
      (exec 9>&- 2>/dev/null || true; "$ACME_BIN" --remove -d "$dom" >/dev/null 2>&1) || true
      rm -rf -- "/root/.acme.sh/${dom}" 2>/dev/null || true
    fi
    return 1
  fi

  mkdir -p "$out_dir"
  set_cert_perms "$out_dir" || {
    if ((dir_existed == 0)); then
      ((issued_fresh)) && _cleanup_acme_cert_files "$dom"
      rm -rf -- "$out_dir" 2>/dev/null || true
    fi
    return 1
  }
  local -a ecc_flag=()
  [[ -d "/root/.acme.sh/${dom}_ecc" ]] && ecc_flag=(--ecc)
  local reload_cmd="chown root:${SB_GROUP} '${out_dir}' '${out_dir}/privkey.pem' '${out_dir}/fullchain.pem' && chmod 750 '${out_dir}' && chmod 640 '${out_dir}/privkey.pem' && chmod 644 '${out_dir}/fullchain.pem' && ( if [ -z \"\${SBM_LOCK_HELD:-}\" ] && command -v flock >/dev/null 2>&1; then exec 9>'${LOCK_FILE}' && flock -w 15 9 || true; fi; if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then systemctl is-active --quiet sing-box && systemctl restart sing-box >/dev/null 2>&1 || true; elif command -v rc-service >/dev/null 2>&1; then (exec 9>&- 2>/dev/null || true; rc-service sing-box status >/dev/null 2>&1 && rc-service sing-box restart >/dev/null 2>&1) || true; fi )"
  (
    exec 9>&- 2>/dev/null || true
    "$ACME_BIN" --install-cert -d "$dom" ${ecc_flag[@]+"${ecc_flag[@]}"} \
      --fullchain-file "${out_dir}/fullchain.pem" \
      --key-file "${out_dir}/privkey.pem" \
      --reloadcmd "$reload_cmd"
  ) || {
    c_danger "安装证书至 ${out_dir} 失败！"
    if ((dir_existed == 0)); then
      ((issued_fresh)) && _cleanup_acme_cert_files "$dom"
      rm -rf -- "$out_dir" 2>/dev/null || true
    fi
    return 1
  }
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
    if ! _cert_matches_host "$c_path" "$sni_raw"; then
      c_warn "提示: 输入的 SNI (${sni_raw}) 未匹配到证书 SAN/CN。"
      confirm "仍继续导入？" || return 2
    fi
  elif ! openssl x509 -in "$c_path" -noout -checkip "$sni_raw" >/dev/null 2>&1 </dev/null; then
    c_warn "提示: 输入的 IP (${sni_raw}) 未匹配到证书 SAN IP。"
    confirm "仍继续导入？" || return 2
  fi

  sni_slug="${sni_raw//[^A-Za-z0-9._-]/_}"
  [[ -n $sni_slug ]] || sni_slug="imported.local"
  local out_dir="${CERT_DIR}/${sni_slug}" dir_existed=0 prev_mode=""
  [[ -d $out_dir ]] && { dir_existed=1; prev_mode=$(get_cert_dir_mode "$out_dir"); }
  if [[ -f ${out_dir}/fullchain.pem ]] && { ! [[ $c_path -ef ${out_dir}/fullchain.pem ]] || [[ $prev_mode != "import" ]]; }; then
    c_warn "证书目录 ${out_dir} 已存在（当前类型: $(_fmt_cert_mode_label "$prev_mode")）。"
    confirm "是否覆盖该目录？" || return 2
  fi
  mkdir -p "$out_dir"
  local tmp_c="${out_dir}/.fullchain.tmp.$$.pem" tmp_k="${out_dir}/.privkey.tmp.$$.pem"
  local src_c="" src_k=""
  if ! [[ $c_path -ef ${out_dir}/fullchain.pem ]]; then
    install -m 644 -o root -g "$SB_GROUP" "$c_path" "$tmp_c" || { rm -f -- "$tmp_c" 2>/dev/null || true; ((dir_existed == 0)) && rm -rf -- "$out_dir" 2>/dev/null || true; c_danger "导入证书文件失败！"; return 1; }
    src_c="$tmp_c"
  fi
  if ! [[ $k_path -ef ${out_dir}/privkey.pem ]]; then
    install -m 640 -o root -g "$SB_GROUP" "$k_path" "$tmp_k" || { rm -f -- "$tmp_c" "$tmp_k" 2>/dev/null || true; ((dir_existed == 0)) && rm -rf -- "$out_dir" 2>/dev/null || true; c_danger "导入私钥文件失败！"; return 1; }
    src_k="$tmp_k"
  fi
  if ! _atomic_replace_cert_pair "$out_dir" "$src_c" "$src_k"; then
    rm -f -- "$tmp_c" "$tmp_k" 2>/dev/null || true
    ((dir_existed == 0)) && rm -rf -- "$out_dir" 2>/dev/null || true
    c_danger "写入证书/私钥文件失败！"
    return 1
  fi
  [[ $prev_mode == "acme" ]] && _cleanup_acme_cert_files "$(basename "$out_dir")"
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
    cn_line="O = sing-box Self-Signed"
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
    && _atomic_replace_cert_pair "$out_dir" "$tmp_c" "$tmp_k"; then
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
    c_important "TLS / QUIC 协议需绑定证书与私钥。"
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
      if ! verify_cert_pair "$SELECTED_CERT" "$SELECTED_KEY"; then
        SELECTED_CERT=""; SELECTED_KEY=""
        pause
        continue
      fi
      local bname
      bname=$(basename "$d")
      SELECTED_CERT_MODE=$(get_cert_dir_mode "$d")
      SELECTED_SNI=$(_extract_cert_dns_sni "$SELECTED_CERT" || true)
      if [[ -z $SELECTED_SNI && $SELECTED_CERT_MODE != "self" ]] && sanitize_domain "$bname" >/dev/null 2>&1; then
        SELECTED_SNI=$(sanitize_domain "$bname")
      fi
      if ! set_cert_perms "$d"; then
        SELECTED_CERT=""; SELECTED_KEY=""; SELECTED_SNI=""; SELECTED_CERT_MODE=""
        pause
        continue
      fi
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
      pause
      continue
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
  [[ $ip == *:* && $ip != *:::* && $ip =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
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

_extract_sock_addr() {
  local ep="$1" port="$2" addr=""
  addr="${ep%:"${port}"}"
  [[ $addr == "$ep" ]] && addr="${ep%."${port}"}"
  addr="${addr#[}"; addr="${addr%]}"
  addr="${addr%%%*}"
  [[ $addr == "*" ]] && addr="::"
  printf '%s' "$addr"
}

_port_in_use() {
  local proto="$1" port="$((10#$2))" target_listen="${3:-}" ignore_listen="${4:-}"
  local cmd_out="" flag=""
  if command -v ss >/dev/null 2>&1; then
    flag="-ltnH"
    [[ $proto == "udp" ]] && flag="-lunH"
    cmd_out=$(ss "$flag" 2>/dev/null | awk -v p="$port" '$4 ~ ("[:.]" p "$"){print $4}' || true)
  elif command -v netstat >/dev/null 2>&1; then
    flag="-ltn"
    [[ $proto == "udp" ]] && flag="-lun"
    cmd_out=$(netstat "$flag" 2>/dev/null | awk -v p="$port" 'NR>2 && $4 ~ ("[:.]" p "$"){print $4}' || true)
  else
    return 1
  fi
  [[ -n $cmd_out ]] || return 1
  [[ -n $target_listen || -n $ignore_listen ]] || return 0
  local ep="" addr=""
  while IFS= read -r ep; do
    [[ -n $ep ]] || continue
    addr=$(_extract_sock_addr "$ep" "$port")
    if [[ -n $ignore_listen && $addr == "$ignore_listen" ]]; then
      continue
    fi
    if [[ -z $target_listen ]] || _listens_overlap "$target_listen" "$addr"; then
      return 0
    fi
  done <<<"$cmd_out"
  return 1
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

gen_ss2022_psk() {
  local method="$1" bytes=16
  case "$method" in
    2022-blake3-aes-128-gcm) bytes=16 ;;
    2022-blake3-aes-256-gcm | 2022-blake3-chacha20-poly1305) bytes=32 ;;
  esac
  openssl rand -base64 "$bytes" 2>/dev/null | tr -d '\r\n'
}

gen_uuid() {
  local u=""
  [[ -x $SB_BIN ]] && u=$("$SB_BIN" generate uuid 2>/dev/null | tr -d '[:space:]' || true)
  [[ -n $u ]] || u=$(cat /proc/sys/kernel/random/uuid 2>/dev/null | tr -d '[:space:]' || true)
  if [[ -z $u ]]; then
    local h; h=$(gen_hex 16)
    u="${h:0:8}-${h:8:4}-4${h:13:3}-8${h:17:3}-${h:20:12}"
  fi
  printf '%s' "$u"
}

gen_reality_keypair() {
  [[ -x $SB_BIN ]] || { c_danger "请先安装 sing-box 内核再生成 REALITY 密钥对。"; return 1; }
  local out priv pub
  out=$("$SB_BIN" generate reality-keypair 2>/dev/null || true)
  priv=$(awk -F':' '/Private[[:space:]]*[Kk]ey/ || /PrivateKey/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' <<<"$out")
  pub=$(awk -F':' '/Public[[:space:]]*[Kk]ey/ || /PublicKey/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' <<<"$out")
  [[ -n $priv && -n $pub ]] || { c_danger "解析 sing-box generate reality-keypair 输出失败: ${out}"; return 1; }
  printf '%s\t%s' "$priv" "$pub"
}

readonly JQ_L4_DEF='
  def net_l4:
    ((if . == null then ["tcp", "udp"] elif type == "array" then . else [.] end) | map(ascii_downcase)) as $n
    | if (($n | index("tcp")) != null and ($n | index("udp")) != null) then "tcp/udp"
      elif ($n | index("udp")) != null then "udp"
      else "tcp" end;
  def l4:
    if (.type == "hysteria2" or .type == "hysteria" or .type == "tuic") then "udp"
    elif (.type == "shadowsocks" or .type == "socks" or .type == "mixed") then (.network | net_l4)
    else "tcp" end;
'

get_inbound_l4_needs() {
  jq -r "${JQ_L4_DEF} l4" <<<"$1" 2>/dev/null || echo "tcp"
}

_listens_overlap() {
  local l1="${1:-::}" l2="${2:-::}"
  [[ -n $l1 ]] || l1="::"
  [[ -n $l2 ]] || l2="::"
  [[ $l1 == "$l2" || $l1 == "::" || $l2 == "::" ]] && return 0
  if [[ $l1 == "0.0.0.0" ]] && is_ipv4 "$l2"; then return 0; fi
  if [[ $l2 == "0.0.0.0" ]] && is_ipv4 "$l1"; then return 0; fi
  return 1
}

check_port_conflict() {
  validate_port "${1:-}" || { c_warn "节点端口配置无效: ${1:-空}"; return 1; }
  local port="$((10#$1))" need_l4="$2" ignore_tag="${3:-}" target_listen="${4:-::}" conflict_msg="" ignore_active_l4="" ignore_listen=""
  if [[ -n $ignore_tag && -f $SB_CONFIG ]] && svc_ctl is-active 2>/dev/null; then
    local ig_rec=""
    ig_rec=$(jq -r --arg t "$ignore_tag" --argjson p "$port" "${JQ_L4_DEF}"'
      (.inbounds // [])[] | select(.tag == $t and .listen_port == $p) | "\(l4)\u001f\(.listen // "::")"
    ' "$SB_CONFIG" 2>/dev/null | head -n 1 || true)
    if [[ -n $ig_rec ]]; then
      ignore_active_l4="${ig_rec%%$'\x1f'*}"
      ignore_listen="${ig_rec#*$'\x1f'}"
    fi
  fi
  local ig_tcp_l="" ig_udp_l=""
  [[ $ignore_active_l4 == *tcp* ]] && ig_tcp_l="$ignore_listen"
  [[ $ignore_active_l4 == *udp* ]] && ig_udp_l="$ignore_listen"
  [[ $need_l4 == *tcp* ]] && _port_in_use tcp "$port" "$target_listen" "$ig_tcp_l" && conflict_msg="本机已有进程监听 ${port}/tcp"
  [[ $need_l4 == *udp* ]] && _port_in_use udp "$port" "$target_listen" "$ig_udp_l" && conflict_msg="${conflict_msg:+${conflict_msg}；}本机已有进程监听 ${port}/udp"

  local tag inb_l4 state_tag inb_listen
  while IFS=$'\x1f' read -r tag inb_l4 state_tag inb_listen; do
    [[ -n $tag && $tag != "$ignore_tag" ]] || continue
    [[ $inb_l4 == "$need_l4" || $inb_l4 == "tcp/udp" || $need_l4 == "tcp/udp" ]] || continue
    _listens_overlap "$target_listen" "$inb_listen" || continue
    conflict_msg="${conflict_msg:+${conflict_msg}；}与节点 [${tag}(${state_tag}/${inb_l4}/${inb_listen})] 冲突"
  done < <(
    [[ -s $SB_CONFIG ]] && jq -r --argjson p "$port" "${JQ_L4_DEF}"'
      (.inbounds // [])[] | select(.listen_port == $p) | "\(.tag)\u001f\(l4)\u001f启用\u001f\(.listen // "::")"
    ' "$SB_CONFIG" 2>/dev/null || true
    [[ -s $SB_STATE ]] && jq -r --argjson p "$port" "${JQ_L4_DEF}"'
      (.disabled // [])[] | select(.listen_port == $p) | "\(.tag)\u001f\(l4)\u001f停用\u001f\(.listen // "::")"
    ' "$SB_STATE" 2>/dev/null || true
  )

  if [[ -n $conflict_msg ]]; then
    c_warn "端口冲突: ${conflict_msg}"
    return 1
  fi
}

alloc_unique_tag() {
  local base="$1" port="$2" candidate="${1}-${2}" n=2
  while jq -e --arg t "$candidate" '.inbounds[]? | select(.tag == $t)' "$SB_CONFIG" >/dev/null 2>&1 \
    || jq -e --arg t "$candidate" '.disabled[]? | select(.tag == $t)' "$SB_STATE" >/dev/null 2>&1; do
    candidate="${base}-${port}-${n}"
    ((n++))
  done
  printf '%s' "$candidate"
}

choose_port() {
  local def_port="$1" need_l4="$2" ignore_tag="${3:-}" target_listen="${4:-}"
  [[ -n $target_listen ]] || target_listen=$(default_public_listen)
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

build_vless_reality_inbound() {
  local tag="$1" port="$((10#$2))" uuid="$3" r_server="$4" r_port="$((10#$5))" \
        r_sni="$6" r_priv="$7" r_sid="$8" listen="${9:-}"
  [[ -n $listen ]] || listen=$(default_public_listen)
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" --arg uuid "$uuid" \
    --arg r_server "$r_server" --argjson r_port "$r_port" --arg r_sni "$r_sni" \
    --arg r_priv "$r_priv" --arg r_sid "$r_sid" \
    '{
      type: "vless",
      tag: $tag,
      listen: $listen,
      listen_port: $port,
      users: [{uuid: $uuid, flow: "xtls-rprx-vision"}],
      tls: {
        enabled: true,
        server_name: $r_sni,
        reality: {
          enabled: true,
          handshake: {
            server: $r_server,
            server_port: $r_port
          },
          private_key: $r_priv,
          short_id: [$r_sid]
        }
      }
    }'
}

build_vless_ws_tls_inbound() {
  local tag="$1" port="$((10#$2))" uuid="$3" ws_path="$4" ws_host="$5" \
        cert="$6" key="$7" sni="$8" listen="${9:-}"
  [[ -n $listen ]] || listen=$(default_public_listen)
  if [[ -n $sni ]]; then
    sni=$(sanitize_domain "$sni" 2>/dev/null) || sni=""
  fi
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" --arg uuid "$uuid" \
    --arg ws_path "$ws_path" \
    --arg cert "$cert" --arg key "$key" --arg sni "$sni" \
    '{
      type: "vless",
      tag: $tag,
      listen: $listen,
      listen_port: $port,
      users: [{uuid: $uuid}],
      tls: (
        {
          enabled: true,
          certificate_path: $cert,
          key_path: $key,
          alpn: ["http/1.1"]
        }
        + (if $sni != "" then {server_name: $sni} else {} end)
      ),
      transport: {
        type: "ws",
        path: $ws_path
      }
    }'
}

build_anytls_inbound() {
  local tag="$1" port="$((10#$2))" pass="$3" cert="$4" key="$5" sni="$6" listen="${7:-}"
  [[ -n $listen ]] || listen=$(default_public_listen)
  if [[ -n $sni ]]; then
    sni=$(sanitize_domain "$sni" 2>/dev/null) || sni=""
  fi
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" --arg pass "$pass" \
    --arg cert "$cert" --arg key "$key" --arg sni "$sni" \
    '{
      type: "anytls",
      tag: $tag,
      listen: $listen,
      listen_port: $port,
      users: [{password: $pass}],
      tls: (
        {
          enabled: true,
          certificate_path: $cert,
          key_path: $key
        }
        + (if $sni != "" then {server_name: $sni} else {} end)
      )
    }'
}

build_hysteria2_inbound() {
  local tag="$1" port="$((10#$2))" pass="$3" cert="$4" key="$5" sni="$6" listen="${7:-}"
  [[ -n $listen ]] || listen=$(default_public_listen)
  if [[ -n $sni ]]; then
    sni=$(sanitize_domain "$sni" 2>/dev/null) || sni=""
  fi
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" --arg pass "$pass" \
    --arg cert "$cert" --arg key "$key" --arg sni "$sni" \
    '{
      type: "hysteria2",
      tag: $tag,
      listen: $listen,
      listen_port: $port,
      users: [{password: $pass}],
      tls: (
        {
          enabled: true,
          alpn: ["h3"],
          certificate_path: $cert,
          key_path: $key
        }
        + (if $sni != "" then {server_name: $sni} else {} end)
      )
    }'
}

build_tuic_inbound() {
  local tag="$1" port="$((10#$2))" uuid="$3" pass="$4" cc="$5" cert="$6" key="$7" sni="$8" listen="${9:-}"
  [[ -n $listen ]] || listen=$(default_public_listen)
  if [[ -n $sni ]]; then
    sni=$(sanitize_domain "$sni" 2>/dev/null) || sni=""
  fi
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg uuid "$uuid" --arg pass "$pass" --arg cc "$cc" \
    --arg cert "$cert" --arg key "$key" --arg sni "$sni" \
    '{
      type: "tuic",
      tag: $tag,
      listen: $listen,
      listen_port: $port,
      users: [{uuid: $uuid, password: $pass}],
      congestion_control: $cc,
      tls: (
        {
          enabled: true,
          alpn: ["h3"],
          certificate_path: $cert,
          key_path: $key
        }
        + (if $sni != "" then {server_name: $sni} else {} end)
      )
    }'
}

build_ss2022_inbound() {
  local tag="$1" port="$((10#$2))" method="$3" pass="$4" listen="${5:-}"
  [[ -n $listen ]] || listen=$(default_public_listen)
  jq -n \
    --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
    --arg method "$method" --arg pass "$pass" \
    '{
      type: "shadowsocks",
      tag: $tag,
      listen: $listen,
      listen_port: $port,
      method: $method,
      password: $pass
    }'
}

commit_new_inbound() {
  local inb_json="$1" reality_pbk="$2" cert_mode="$3" ws_host="${4:-}"
  local tag="" new_cfg="" new_state=""
  tag=$(jq -r '.tag // ""' <<<"$inb_json") || return 1
  [[ -n $tag ]] || { c_danger "节点配置缺少 tag。"; return 1; }
  new_cfg=$(jq --argjson inb "$inb_json" '.inbounds = ((.inbounds // []) + [$inb])' "$SB_CONFIG") || { c_danger "构造 config.json 失败。"; return 1; }
  new_state=$(jq \
    --arg t "$tag" --arg pbk "$reality_pbk" --arg cm "$cert_mode" --arg wh "$ws_host" \
    '.meta[$t] = ({reality_pbk: $pbk, cert_mode: $cm} + (if $wh != "" then {ws_host: $wh} else {} end))' "$SB_STATE") || { c_danger "构造 state.json 失败。"; return 1; }
  commit_tx "$new_cfg" "$new_state"
}

_commit_updated_inbound() {
  local state_flag="$1" old_tag="$2" new_inb="$3" new_meta="$4"
  ensure_base_files || return 1
  local new_tag="" new_cfg="" new_state=""
  new_tag=$(jq -r '.tag // ""' <<<"$new_inb") || return 1
  [[ -n $new_tag ]] || { c_danger "节点配置缺少 tag。"; return 1; }
  if [[ $old_tag == "$new_tag" ]]; then
    new_state=$(jq --arg t "$old_tag" --argjson m "$new_meta" '.meta[$t] = $m' "$SB_STATE") || { c_danger "更新 state.json 失败。"; return 1; }
  else
    new_state=$(jq --arg ot "$old_tag" --arg nt "$new_tag" --argjson m "$new_meta" \
      'del(.meta[$ot]) | .meta[$nt] = $m' "$SB_STATE") || { c_danger "更新 state.json 失败。"; return 1; }
  fi
  if [[ $state_flag == "active" ]]; then
    new_cfg=$(jq --arg ot "$old_tag" --argjson inb "$new_inb" \
      '.inbounds |= map(if .tag == $ot then $inb else . end)' "$SB_CONFIG") || { c_danger "更新 config.json 失败。"; return 1; }
    commit_tx "$new_cfg" "$new_state"
  else
    new_state=$(jq --arg ot "$old_tag" --argjson inb "$new_inb" \
      '.disabled |= map(if .tag == $ot then $inb else . end)' <<<"$new_state") || { c_danger "更新停用节点失败。"; return 1; }
    commit_state_only "$new_state"
  fi
}

_format_stack_desc() {
  local inb="$1" ptype=""
  ptype=$(jq -r '.type' <<<"$inb")
  case "$ptype" in
    vless)
      if jq -e '.tls.reality.enabled // false' >/dev/null 2>&1 <<<"$inb"; then
        printf 'VLESS/TCP/REALITY'
      elif [[ $(jq -r '.transport.type // ""' <<<"$inb") == "ws" ]]; then
        printf 'VLESS/WS/TLS'
      elif jq -e '.tls.enabled // false' >/dev/null 2>&1 <<<"$inb"; then
        printf 'VLESS/TCP/TLS'
      else
        printf 'VLESS/TCP'
      fi
      ;;
    anytls)      printf 'AnyTLS' ;;
    hysteria2)   printf 'Hysteria 2' ;;
    tuic)        printf 'TUIC v5' ;;
    shadowsocks) printf 'Shadowsocks 2022' ;;
    *)           printf '%s' "${ptype^^}" ;;
  esac
}

find_inbound_record() {
  local tag="$1" inb=""
  inb=$(jq -c --arg t "$tag" '.inbounds[]? | select(.tag == $t)' "$SB_CONFIG" 2>/dev/null || true)
  [[ -n $inb ]] && { printf 'active\x1f%s' "$inb"; return 0; }
  inb=$(jq -c --arg t "$tag" '.disabled[]? | select(.tag == $t)' "$SB_STATE" 2>/dev/null || true)
  [[ -n $inb ]] && { printf 'disabled\x1f%s' "$inb"; return 0; }
  return 1
}

format_share_link_for_host() {
  local inb="$1" meta="$2" host="$3"
  local ptype port tag hp
  ptype=$(jq -r '.type' <<<"$inb")
  port=$(jq -r '.listen_port' <<<"$inb")
  tag=$(jq -r '.tag' <<<"$inb")
  hp=$(format_host_port "$host" "$port")

  case "$ptype" in
    vless)
      local uuid flow tr_type is_reality q=""
      uuid=$(jq -r '.users[0].uuid // ""' <<<"$inb")
      flow=$(jq -r '.users[0].flow // ""' <<<"$inb")
      tr_type=$(jq -r '.transport.type // "tcp"' <<<"$inb")
      is_reality=$(jq -r '.tls.reality.enabled // false' <<<"$inb")

      if [[ $is_reality == "true" ]]; then
        local r_sni r_sid r_pbk
        r_sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
        r_sid=$(jq -r '.tls.reality.short_id[0] // ""' <<<"$inb")
        r_pbk=$(jq -r '.reality_pbk // ""' <<<"$meta")
        [[ -n $r_pbk ]] || r_pbk="MISSING_REALITY_PBK"
        q="encryption=none&security=reality&type=tcp&sni=$(url_encode "$r_sni")&fp=chrome&pbk=$(url_encode "$r_pbk")"
        [[ -n $r_sid ]] && q+="&sid=$(url_encode "$r_sid")"
      else
        local t_sni t_alpn cert_path c_mode
        t_sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
        t_alpn=$(jq -r '(.tls.alpn // []) | join(",")' <<<"$inb")
        cert_path=$(jq -r '.tls.certificate_path // ""' <<<"$inb")
        c_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
        q="encryption=none&security=tls&type=$(url_encode "$tr_type")"
        if [[ $tr_type == "ws" ]]; then
          local ws_path ws_host
          ws_path=$(jq -r '.transport.path // "/"' <<<"$inb")
          ws_host=$(jq -r '.ws_host // ""' <<<"$meta")
          [[ -n $ws_host ]] || ws_host=$(jq -r '.transport.headers.Host // ""' <<<"$inb")
          q+="&path=$(url_encode "$ws_path")"
          [[ -n $ws_host ]] && q+="&host=$(url_encode "$ws_host")"
        fi
        [[ -n $t_sni ]] && sanitize_domain "$t_sni" >/dev/null 2>&1 && q+="&sni=$(url_encode "$t_sni")"
        [[ -n $t_alpn ]] && q+="&alpn=$(url_encode "$t_alpn")"
        if is_inbound_self_signed "$c_mode" "$cert_path"; then
          local fp_sha256=""
          fp_sha256=$(_cert_sha256_pin "$cert_path" || true)
          [[ -n $fp_sha256 ]] && q+="&pcs=$(url_encode "$fp_sha256")"
          q+="&insecure=1&allowInsecure=1"
        fi
      fi
      [[ -n $flow ]] && q+="&flow=$(url_encode "$flow")"
      printf 'vless://%s@%s?%s#%s' "$uuid" "$hp" "$q" "$(url_encode "$tag")"
      ;;
    anytls)
      local pass a_sni cert_path c_mode aq=""
      pass=$(jq -r '.users[0].password // ""' <<<"$inb")
      a_sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
      cert_path=$(jq -r '.tls.certificate_path // ""' <<<"$inb")
      c_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
      [[ -n $a_sni ]] && sanitize_domain "$a_sni" >/dev/null 2>&1 && aq="sni=$(url_encode "$a_sni")"
      if is_inbound_self_signed "$c_mode" "$cert_path"; then
        aq="${aq:+${aq}&}insecure=1"
      fi
      printf 'anytls://%s@%s%s#%s' "$(url_encode "$pass")" "$hp" "${aq:+/?${aq}}" "$(url_encode "$tag")"
      ;;
    hysteria2)
      local pass h_sni obfs_t obfs_p cert_path c_mode hy_q=""
      pass=$(jq -r '.users[0].password // ""' <<<"$inb")
      h_sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
      obfs_t=$(jq -r '.obfs.type // ""' <<<"$inb")
      obfs_p=$(jq -r '.obfs.password // ""' <<<"$inb")
      cert_path=$(jq -r '.tls.certificate_path // ""' <<<"$inb")
      c_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
      [[ -n $h_sni ]] && sanitize_domain "$h_sni" >/dev/null 2>&1 && hy_q="sni=$(url_encode "$h_sni")"
      if [[ -n $obfs_t && -n $obfs_p ]]; then
        hy_q="${hy_q:+${hy_q}&}obfs=$(url_encode "$obfs_t")&obfs-password=$(url_encode "$obfs_p")"
      fi
      if is_inbound_self_signed "$c_mode" "$cert_path"; then
        local fp_sha256=""
        fp_sha256=$(_cert_sha256_pin "$cert_path" || true)
        [[ -n $fp_sha256 ]] && hy_q="${hy_q:+${hy_q}&}pinSHA256=$(url_encode "$fp_sha256")"
        hy_q="${hy_q:+${hy_q}&}insecure=1"
      fi
      printf 'hy2://%s@%s%s#%s' "$(url_encode "$pass")" "$hp" "${hy_q:+/?${hy_q}}" "$(url_encode "$tag")"
      ;;
    tuic)
      local uuid pass cc t_sni t_alpn cert_path c_mode tq=""
      uuid=$(jq -r '.users[0].uuid // ""' <<<"$inb")
      pass=$(jq -r '.users[0].password // ""' <<<"$inb")
      cc=$(jq -r '.congestion_control // "bbr"' <<<"$inb")
      t_sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
      t_alpn=$(jq -r '(.tls.alpn // ["h3"]) | if length > 0 then join(",") else "h3" end' <<<"$inb")
      cert_path=$(jq -r '.tls.certificate_path // ""' <<<"$inb")
      c_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
      tq="congestion_control=$(url_encode "$cc")&alpn=$(url_encode "$t_alpn")&udp_relay_mode=native"
      [[ -n $t_sni ]] && sanitize_domain "$t_sni" >/dev/null 2>&1 && tq+="&sni=$(url_encode "$t_sni")"
      if is_inbound_self_signed "$c_mode" "$cert_path"; then
        tq+="&allow_insecure=1"
      fi
      printf 'tuic://%s:%s@%s?%s#%s' "$uuid" "$(url_encode "$pass")" "$hp" "$tq" "$(url_encode "$tag")"
      ;;
    shadowsocks)
      local method pass
      method=$(jq -r '.method // ""' <<<"$inb")
      pass=$(jq -r '.password // ""' <<<"$inb")
      if [[ $method == 2022-* ]]; then
        printf 'ss://%s:%s@%s#%s' "$(url_encode "$method")" "$(url_encode "$pass")" "$hp" "$(url_encode "$tag")"
      else
        local userinfo_b64
        userinfo_b64=$(printf '%s:%s' "$method" "$pass" | base64 | tr -d '\r\n=' | tr '+/' '-_')
        printf 'ss://%s@%s#%s' "$userinfo_b64" "$hp" "$(url_encode "$tag")"
      fi
      ;;
  esac
}

_print_inbound_config_kv() {
  local inb="$1" state_flag="$2" meta="${3:-}"
  [[ -n $meta ]] || meta="{}"
  local ptype port listen l4_need stack_desc status_txt
  ptype=$(jq -r '.type' <<<"$inb")
  port=$(jq -r '.listen_port' <<<"$inb")
  listen=$(jq -r '.listen // "::"' <<<"$inb")
  l4_need=$(get_inbound_l4_needs "$inb")
  stack_desc=$(_format_stack_desc "$inb")
  if [[ $state_flag == "active" ]]; then
    status_txt="${G}${CH_ON}${N} 启用"
  else
    status_txt="${Y}${CH_OFF}${N} 停用"
  fi

  ui_kv "状态" "$status_txt"
  ui_kv "协议" "${stack_desc} (${l4_need})"
  ui_kv "监听" "$(format_host_port "$listen" "$port")"

  case "$ptype" in
    vless)
      local uuid flow is_reality tr_type
      uuid=$(jq -r '.users[0].uuid // ""' <<<"$inb")
      flow=$(jq -r '.users[0].flow // ""' <<<"$inb")
      is_reality=$(jq -r '.tls.reality.enabled // false' <<<"$inb")
      tr_type=$(jq -r '.transport.type // ""' <<<"$inb")
      ui_kv "UUID" "$uuid"
      [[ -n $flow ]] && ui_kv "流控" "$flow"
      if [[ $is_reality == "true" ]]; then
        local hs_srv hs_port
        hs_srv=$(jq -r '.tls.reality.handshake.server // ""' <<<"$inb")
        hs_port=$(jq -r '.tls.reality.handshake.server_port // 443' <<<"$inb")
        ui_kv "伪装目标" "$(format_host_port "$hs_srv" "$hs_port")"
        ui_kv "SNI" "$(jq -r '.tls.server_name // ""' <<<"$inb")"
        ui_kv "ShortID" "$(jq -r '.tls.reality.short_id[0] // ""' <<<"$inb")"
      else
        local alpn sni cert
        alpn=$(jq -r '(.tls.alpn // []) | join(",")' <<<"$inb")
        sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
        cert=$(jq -r '.tls.certificate_path // ""' <<<"$inb")
        [[ -n $alpn ]] && ui_kv "ALPN" "$alpn"
        [[ -n $sni ]] && ui_kv "SNI" "$sni"
        [[ -n $cert ]] && ui_kv "证书" "$(basename "$(dirname "$cert")")"
      fi
      if [[ $tr_type == "ws" ]]; then
        local xp xh
        xp=$(jq -r '.transport.path // "/"' <<<"$inb")
        xh=$(jq -r '.ws_host // ""' <<<"$meta")
        [[ -n $xh ]] || xh=$(jq -r '.transport.headers.Host // ""' <<<"$inb")
        ui_kv "WS路径" "$xp"
        [[ -n $xh ]] && ui_kv "WS Host" "$xh"
      fi
      ;;
    anytls)
      local pass sni cert
      pass=$(jq -r '.users[0].password // ""' <<<"$inb")
      sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
      cert=$(jq -r '.tls.certificate_path // ""' <<<"$inb")
      ui_kv "认证密码" "$pass"
      [[ -n $sni ]] && ui_kv "SNI" "$sni"
      [[ -n $cert ]] && ui_kv "证书" "$(basename "$(dirname "$cert")")"
      ;;
    hysteria2)
      local pass sni cert obfs_t obfs_p up_m down_m
      pass=$(jq -r '.users[0].password // ""' <<<"$inb")
      sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
      cert=$(jq -r '.tls.certificate_path // ""' <<<"$inb")
      obfs_t=$(jq -r '.obfs.type // ""' <<<"$inb")
      obfs_p=$(jq -r '.obfs.password // ""' <<<"$inb")
      up_m=$(jq -r '.up_mbps // ""' <<<"$inb")
      down_m=$(jq -r '.down_mbps // ""' <<<"$inb")
      ui_kv "认证密码" "$pass"
      [[ -n $sni ]] && ui_kv "SNI" "$sni"
      [[ -n $cert ]] && ui_kv "证书" "$(basename "$(dirname "$cert")")"
      [[ -n $obfs_t ]] && ui_kv "混淆" "${obfs_t} (${obfs_p})"
      [[ -n $up_m || -n $down_m ]] && ui_kv "限速" "上行 ${up_m:-不限} / 下行 ${down_m:-不限} Mbps"
      ;;
    tuic)
      local uuid pass cc sni cert
      uuid=$(jq -r '.users[0].uuid // ""' <<<"$inb")
      pass=$(jq -r '.users[0].password // ""' <<<"$inb")
      cc=$(jq -r '.congestion_control // "bbr"' <<<"$inb")
      sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
      cert=$(jq -r '.tls.certificate_path // ""' <<<"$inb")
      ui_kv "UUID" "$uuid"
      ui_kv "认证密码" "$pass"
      ui_kv "拥塞控制" "$cc"
      [[ -n $sni ]] && ui_kv "SNI" "$sni"
      [[ -n $cert ]] && ui_kv "证书" "$(basename "$(dirname "$cert")")"
      ;;
    shadowsocks)
      local method pass
      method=$(jq -r '.method // ""' <<<"$inb")
      pass=$(jq -r '.password // ""' <<<"$inb")
      ui_kv "加密算法" "$method"
      ui_kv "通信密钥" "$pass"
      ;;
  esac
  return 0
}

print_inbound_delivery() {
  local tag="$1" rec="" state_flag="" inb="" meta=""
  rec=$(find_inbound_record "$tag") || { c_warn "未找到节点: ${tag}"; return 1; }
  state_flag="${rec%%$'\x1f'*}"
  inb="${rec#*$'\x1f'}"
  meta=$(jq -c --arg t "$tag" '.meta[$t] // {}' "$SB_STATE" 2>/dev/null || echo "{}")

  local ptype port listen l4_need cert_mode cert_path is_reality
  ptype=$(jq -r '.type' <<<"$inb")
  port=$(jq -r '.listen_port' <<<"$inb")
  listen=$(jq -r '.listen // "::"' <<<"$inb")
  l4_need=$(get_inbound_l4_needs "$inb")
  cert_mode=$(jq -r '.cert_mode // ""' <<<"$meta")
  cert_path=$(jq -r '.tls.certificate_path // ""' <<<"$inb")
  is_reality=$(jq -r '.tls.reality.enabled // false' <<<"$inb")

  header "节点详情 · ${tag}"
  _print_inbound_config_kv "$inb" "$state_flag" "$meta"
  echo

  if [[ $is_reality == "true" ]] && [[ -z $(jq -r '.reality_pbk // ""' <<<"$meta") ]]; then
    c_warn "缺少 REALITY 公钥元数据 (reality_pbk)，请轮换密钥以补全分享链接。"
  fi
  if [[ -n $cert_path ]] && is_inbound_self_signed "$cert_mode" "$cert_path"; then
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
    [[ $is_reality != "true" ]] && t_sni=$(jq -r '.tls.server_name // ""' <<<"$inb")
    if [[ -n $t_sni ]] && sanitize_domain "$t_sni" >/dev/null 2>&1 && ! is_inbound_self_signed "$cert_mode" "$cert_path"; then
      hosts=("$t_sni")
    else
      local ip4="" ip6="" ip_pref=""
      ip_pref=$(get_outbound_ip_strategy)
      if [[ $listen == "::" && ( $ip_pref == "prefer_ipv6" || $ip_pref == "ipv6_only" ) ]]; then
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

_prompt_ws_path() {
  local def="${1:-/$(gen_hex 4)}" p=""
  while true; do
    ask_c "WebSocket 路径 (0 返回)" "$def" || return 1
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
  local def_t="${1:-www.apple.com:443}" def_s="${2:-}" t="" h="" p="443" s=""
  while true; do
    ask_c "伪装目标站 (默认自动补 :443，0 返回)" "$def_t" || return 1
    t="$REPLY"
    if [[ $t =~ [[:space:]] || $t =~ [[:cntrl:]] || $t == *://* || $t == */* ]]; then
      c_warn "目标站格式无效（不可含空白或协议路径，示例: www.apple.com:443）。"
      continue
    fi
    if is_ipv6 "$t"; then
      h="$t"; p="443"; break
    elif [[ $t =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
      h="${BASH_REMATCH[1]}"; p="${BASH_REMATCH[2]}"
      is_ipv6 "$h" && validate_port "$p" && break
    elif [[ $t == *:* && $t != *:*:* ]]; then
      h="${t%%:*}"; p="${t#*:}"
      if { sanitize_domain "$h" >/dev/null 2>&1 || is_ipv4 "$h"; } && validate_port "$p"; then
        break
      fi
    elif sanitize_domain "$t" >/dev/null 2>&1 || is_ipv4 "$t"; then
      h="$t"; p="443"; break
    fi
    c_warn "目标站格式无效（示例: www.apple.com 或 www.apple.com:443）。"
  done
  local s_def=""
  sanitize_domain "$h" >/dev/null 2>&1 && s_def=$(sanitize_domain "$h")
  [[ $(format_host_port "$h" "$p") == "$def_t" && -n $def_s ]] && s_def="$def_s"
  while true; do
    ask_c "SNI 域名 (0 返回)" "$s_def" || return 1
    s="$REPLY"
    if [[ ! $s =~ [[:space:]] && ! $s =~ [[:cntrl:]] && $s != *://* && $s != */* && $s != *:* ]] \
      && sanitize_domain "$s" >/dev/null 2>&1; then
      SELECTED_REALITY_SERVER="$h"
      SELECTED_REALITY_PORT="$((10#$p))"
      SELECTED_REALITY_SNI=$(sanitize_domain "$s")
      return 0
    fi
    c_warn "SNI 域名格式无效（需合法域名，不可含空格或端口）。"
  done
}

_cleanup_unused_last_cert() {
  local c_mode="${1:-}" c_refs="" c_dom=""
  [[ -n ${LAST_CREATED_CERT_DIR:-} && -d $LAST_CREATED_CERT_DIR ]] || { LAST_CREATED_CERT_DIR=""; return 0; }
  if c_refs=$(count_cert_refs "${LAST_CREATED_CERT_DIR}/fullchain.pem") && ((c_refs == 0)); then
    c_dom=$(basename "$LAST_CREATED_CERT_DIR")
    [[ $c_mode == "acme" ]] && _cleanup_acme_cert_files "$c_dom"
    rm -rf -- "$LAST_CREATED_CERT_DIR" 2>/dev/null || true
    c_info "已清理未提交节点新建的证书目录: ${c_dom}"
  fi
  LAST_CREATED_CERT_DIR=""
}

wizard_add_node() {
  [[ -x $SB_BIN ]] || {
    c_warn "尚未安装 sing-box 内核，请先在 [5] 系统运维 安装内核。"
    sleep_frac 1.0
    return 0
  }
  ensure_base_files || { pause; return 0; }

  local preset=""
  while true; do
    header "新建节点"
    printf '  TCP / TLS 协议\n'
    printf '  [1] %-34s %s\n' "VLESS + TCP + REALITY"   "免域名伪装直连 (推荐)"
    printf '  [2] %-34s %s\n' "VLESS + WebSocket + TLS" "支持 CDN 中转"
    printf '  [3] %-34s %s\n' "AnyTLS"                  "现代 TLS 协议 (1.12+)"
    ui_section "QUIC / 高速协议"
    printf '  [4] %-34s %s\n' "Hysteria 2"              "QUIC 高速传输"
    printf '  [5] %-34s %s\n' "TUIC v5"                 "QUIC 多路复用 (BBR)"
    printf '  [6] %-34s %s\n' "Shadowsocks 2022"        "AEAD-2022 轻量加密"
    echo
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-6]" || return 0
    preset="$REPLY"
    case "$preset" in
      0) return 0 ;;
      1 | 2 | 3 | 4 | 5 | 6) break ;;
      *) c_warn "无效选项，请输入 0-6。"; sleep_frac 0.4 ;;
    esac
  done

  local inb_json="" tag="" uuid="" pair="" r_pbk="" c_mode="" ws_path="" def_listen=""
  local SELECTED_REALITY_SERVER="" SELECTED_REALITY_PORT="443" SELECTED_REALITY_SNI=""
  LAST_CREATED_CERT_DIR=""
  def_listen=$(default_public_listen)
  case "$preset" in
    1) # VLESS + TCP + REALITY + Vision
      choose_port 443 tcp "" "$def_listen" || return 0
      _prompt_reality_target_and_sni "www.apple.com:443" || return 0
      pair=$(gen_reality_keypair) || { pause; return 0; }
      r_pbk="${pair#*$'\t'}"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless" "$WIZ_PORT")
      inb_json=$(build_vless_reality_inbound "$tag" "$WIZ_PORT" "$uuid" \
        "$SELECTED_REALITY_SERVER" "$SELECTED_REALITY_PORT" "$SELECTED_REALITY_SNI" \
        "${pair%%$'\t'*}" "$(gen_hex 4)" "$def_listen") || { c_danger "构造节点配置失败。"; pause; return 0; }
      ;;
    2) # VLESS + WebSocket + TLS
      choose_port 443 tcp "" "$def_listen" || return 0
      _prompt_ws_path "/$(gen_hex 4)" || return 0
      ws_path="$REPLY"
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "vless-ws" "$WIZ_PORT")
      inb_json=$(build_vless_ws_tls_inbound "$tag" "$WIZ_PORT" "$uuid" "$ws_path" "" \
        "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI" "$def_listen") || { _cleanup_unused_last_cert "$c_mode"; c_danger "构造节点配置失败。"; pause; return 0; }
      ;;
    3) # AnyTLS
      get_local_version >/dev/null
      if [[ $LOCAL_VER =~ ^[0-9] ]] && ! ver_ge "$LOCAL_VER" "1.12.0"; then
        c_warn "当前 sing-box v${LOCAL_VER} 可能不支持 AnyTLS（需 >= v1.12.0）。"
        confirm "仍继续创建 AnyTLS 节点？" || return 0
      fi
      choose_port 443 tcp "" "$def_listen" || return 0
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      tag=$(alloc_unique_tag "anytls" "$WIZ_PORT")
      inb_json=$(build_anytls_inbound "$tag" "$WIZ_PORT" "$(gen_pass 20)" \
        "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI" "$def_listen") || { _cleanup_unused_last_cert "$c_mode"; c_danger "构造节点配置失败。"; pause; return 0; }
      ;;
    4) # Hysteria 2
      choose_port 8443 udp "" "$def_listen" || return 0
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      tag=$(alloc_unique_tag "hy2" "$WIZ_PORT")
      inb_json=$(build_hysteria2_inbound "$tag" "$WIZ_PORT" "$(gen_pass 20)" \
        "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI" "$def_listen") || { _cleanup_unused_last_cert "$c_mode"; c_danger "构造节点配置失败。"; pause; return 0; }
      ;;
    5) # TUIC v5
      choose_port 8443 udp "" "$def_listen" || return 0
      _wiz_pick_cert || return 0
      c_mode="$SELECTED_CERT_MODE"
      uuid=$(gen_uuid)
      tag=$(alloc_unique_tag "tuic" "$WIZ_PORT")
      inb_json=$(build_tuic_inbound "$tag" "$WIZ_PORT" "$uuid" "$(gen_pass 20)" "bbr" \
        "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI" "$def_listen") || { _cleanup_unused_last_cert "$c_mode"; c_danger "构造节点配置失败。"; pause; return 0; }
      ;;
    6) # Shadowsocks 2022
      choose_port 8388 tcp/udp "" "$def_listen" || return 0
      local ss_method="2022-blake3-aes-128-gcm"
      tag=$(alloc_unique_tag "ss2022" "$WIZ_PORT")
      inb_json=$(build_ss2022_inbound "$tag" "$WIZ_PORT" "$ss_method" "$(gen_ss2022_psk "$ss_method")" "$def_listen") || { c_danger "构造节点配置失败。"; pause; return 0; }
      ;;
  esac

  if commit_new_inbound "$inb_json" "$r_pbk" "$c_mode"; then
    LAST_CREATED_CERT_DIR=""
    print_inbound_delivery "$tag"
  else
    _cleanup_unused_last_cert "$c_mode"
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
    if jq -e --arg t "$nt" '.inbounds[]? | select(.tag == $t)' "$SB_CONFIG" >/dev/null 2>&1 \
      || jq -e --arg t "$nt" '.disabled[]? | select(.tag == $t)' "$SB_STATE" >/dev/null 2>&1; then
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
  local SELECTED_REALITY_SERVER="" SELECTED_REALITY_PORT="443" SELECTED_REALITY_SNI=""

  while true; do
    LAST_CREATED_CERT_DIR=""
    local rec="" st="" inb="" meta=""
    rec=$(find_inbound_record "$tag") || return 0
    st="${rec%%$'\x1f'*}"
    inb="${rec#*$'\x1f'}"
    meta=$(jq -c --arg t "$tag" '.meta[$t] // {}' "$SB_STATE" 2>/dev/null || echo "{}")

    local ptype port listen l4_need is_reality tr_type
    ptype=$(jq -r '.type' <<<"$inb")
    port=$(jq -r '.listen_port' <<<"$inb")
    listen=$(jq -r '.listen // "::"' <<<"$inb")
    l4_need=$(get_inbound_l4_needs "$inb")
    is_reality=$(jq -r '.tls.reality.enabled // false' <<<"$inb")
    tr_type=$(jq -r '.transport.type // ""' <<<"$inb")

    header "修改节点 · ${tag}"
    _print_inbound_config_kv "$inb" "$st" "$meta"
    echo

    local -a actions=() labels=()
    actions+=("port"); labels+=("修改监听端口 (${port}/${l4_need})")
    case "$ptype" in
      vless)
        if [[ $is_reality == "true" ]]; then
          actions+=("reality_target"); labels+=("修改伪装目标与 SNI")
          actions+=("reality_keys");   labels+=("轮换 REALITY 密钥与 ShortID")
        else
          [[ $tr_type == "ws" ]] && { actions+=("ws_opts"); labels+=("修改 WebSocket 路径与 Host"); }
          actions+=("tls_cert"); labels+=("更换 TLS 证书 / SNI")
        fi
        actions+=("uuid"); labels+=("修改 / 重置 UUID")
        ;;
      anytls)
        actions+=("user_pass"); labels+=("修改认证密码")
        actions+=("tls_cert");  labels+=("更换 TLS 证书 / SNI")
        ;;
      hysteria2)
        actions+=("user_pass"); labels+=("修改认证密码")
        actions+=("tls_cert");  labels+=("更换 TLS 证书 / SNI")
        actions+=("hy2_obfs");  labels+=("配置 Salamander 混淆")
        actions+=("hy2_bw");    labels+=("设置上下行限速 (Mbps)")
        ;;
      tuic)
        actions+=("uuid");      labels+=("修改 / 重置 UUID")
        actions+=("user_pass"); labels+=("修改认证密码")
        actions+=("tuic_cc");   labels+=("切换拥塞控制 (bbr / cubic / new_reno)")
        actions+=("tls_cert");  labels+=("更换 TLS 证书 / SNI")
        ;;
      shadowsocks)
        actions+=("ss_method"); labels+=("切换加密算法并轮换密钥")
        actions+=("ss_psk");    labels+=("轮换通信密钥 (PSK)")
        ;;
    esac
    actions+=("listen"); labels+=("切换监听地址 (${listen})")
    actions+=("rename"); labels+=("重命名节点标识 (${tag})")

    printf '  修改项\n'
    local i max_op=${#actions[@]}
    for ((i = 0; i < max_op; i++)); do
      printf '  [%d] %s\n' $((i + 1)) "${labels[$i]}"
    done
    echo
    printf '  [0] 返回\n'
    prompt_index "请选择 [0-${max_op}]" "$max_op" || return 0
    [[ $REPLY == "0" ]] && return 0

    local act="${actions[$((REPLY - 1))]}"
    local new_inb="$inb" new_meta="$meta"
    case "$act" in
      port)
        choose_port "$port" "$l4_need" "$tag" "$listen" || continue
        new_inb=$(jq --argjson p "$WIZ_PORT" '.listen_port = $p' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
      reality_target)
        local cur_srv cur_p cur_s
        cur_srv=$(jq -r '.tls.reality.handshake.server // "www.apple.com"' <<<"$inb")
        cur_p=$(jq -r '.tls.reality.handshake.server_port // 443' <<<"$inb")
        cur_s=$(jq -r '.tls.server_name // ""' <<<"$inb")
        _prompt_reality_target_and_sni "$(format_host_port "$cur_srv" "$cur_p")" "$cur_s" || continue
        new_inb=$(jq --arg srv "$SELECTED_REALITY_SERVER" --argjson rp "$SELECTED_REALITY_PORT" --arg s "$SELECTED_REALITY_SNI" \
          '.tls.server_name = $s | .tls.reality.handshake = {server: $srv, server_port: $rp}' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
      reality_keys)
        local pair new_sid
        pair=$(gen_reality_keypair) || { pause; continue; }
        new_sid=$(gen_hex 4)
        new_inb=$(jq --arg priv "${pair%%$'\t'*}" --arg sid "$new_sid" \
          '.tls.reality.private_key = $priv | .tls.reality.short_id = [$sid]' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        new_meta=$(jq --arg pbk "${pair#*$'\t'}" '.reality_pbk = $pbk' <<<"$meta") || { c_danger "构造元数据失败。"; pause; continue; }
        ;;
      ws_opts)
        local cur_xp cur_xh new_xp new_xh=""
        cur_xp=$(jq -r '.transport.path // "/"' <<<"$inb")
        cur_xh=$(jq -r '.ws_host // ""' <<<"$meta")
        [[ -n $cur_xh ]] || cur_xh=$(jq -r '.transport.headers.Host // ""' <<<"$inb")
        _prompt_ws_path "$cur_xp" || continue
        new_xp="$REPLY"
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
        new_inb=$(jq --arg p "$new_xp" '
          .transport = ((.transport // {}) + {type: "ws", path: $p})
          | if .transport.headers.Host? then
              .transport.headers |= del(.Host)
              | if (.transport.headers | length) == 0 then .transport |= del(.headers) else . end
            else . end
        ' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        new_meta=$(jq --arg h "$new_xh" '
          if $h != "" then .ws_host = $h else del(.ws_host) end
        ' <<<"$meta") || { c_danger "构造元数据失败。"; pause; continue; }
        ;;
      tls_cert)
        _wiz_pick_cert || continue
        local valid_sni=""
        sanitize_domain "$SELECTED_SNI" >/dev/null 2>&1 && valid_sni=$(sanitize_domain "$SELECTED_SNI")
        new_inb=$(jq --arg c "$SELECTED_CERT" --arg k "$SELECTED_KEY" --arg s "$valid_sni" \
          '.tls |= (del(.acme) | .certificate_path = $c | .key_path = $k
            | (if $s != "" then .server_name = $s else del(.server_name) end))' <<<"$inb") || { _cleanup_unused_last_cert "$SELECTED_CERT_MODE"; c_danger "构造配置失败。"; pause; continue; }
        new_meta=$(jq --arg cm "$SELECTED_CERT_MODE" '.cert_mode = $cm' <<<"$meta") || { _cleanup_unused_last_cert "$SELECTED_CERT_MODE"; c_danger "构造元数据失败。"; pause; continue; }
        ;;
      uuid)
        if ! jq -e '(.users // []) | type == "array" and length > 0' >/dev/null 2>&1 <<<"$inb"; then
          c_warn "当前节点配置缺少 users 数组条目，无法直接修改 UUID。"
          pause
          continue
        fi
        local new_uuid=""
        while true; do
          ask_c "输入新 UUID (回车用随机生成，0 返回)" "$(gen_uuid)" || { new_uuid=""; break; }
          validate_uuid "$REPLY" && { new_uuid="$REPLY"; break; }
          c_warn "UUID 格式无效（需标准 36 位 UUID）。"
        done
        [[ -n $new_uuid ]] || continue
        new_inb=$(jq --arg u "$new_uuid" '.users[0].uuid = $u' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
      user_pass)
        if ! jq -e '(.users // []) | type == "array" and length > 0' >/dev/null 2>&1 <<<"$inb"; then
          c_warn "当前节点配置缺少 users 数组条目，无法直接修改密码。"
          pause
          continue
        fi
        local new_pass=""
        while true; do
          ask_c "输入新认证密码 (回车用随机生成，0 返回)" "$(gen_pass 20)" || { new_pass=""; break; }
          if [[ $REPLY =~ [[:cntrl:]] ]]; then
            c_warn "认证密码不可包含控制字符。"
            continue
          fi
          new_pass="$REPLY"
          break
        done
        [[ -n $new_pass ]] || continue
        new_inb=$(jq --arg a "$new_pass" '.users[0].password = $a' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
      hy2_obfs)
        local cur_obfs="" obfs_cancel=0
        cur_obfs=$(jq -r '.obfs.password // ""' <<<"$inb")
        while true; do
          echo
          printf '  [1] 启用 / 轮换 Salamander 混淆\n'
          printf '  [2] 关闭 Salamander 混淆\n'
          printf '  [0] 返回\n'
          prompt_key "请选择 [0-2]" || { obfs_cancel=1; break; }
          case "$REPLY" in
            0) obfs_cancel=1; break ;;
            1)
              local obfs_prompt="输入混淆密码 (回车随机生成，0 返回)" obfs_def=""
              if [[ -n $cur_obfs ]]; then
                obfs_prompt="输入混淆密码 (回车保留当前，0 返回)"
                obfs_def="$cur_obfs"
              else
                obfs_def=$(gen_pass 16)
              fi
              while true; do
                ask_c "$obfs_prompt" "$obfs_def" || { obfs_cancel=1; break; }
                if [[ $REPLY =~ [[:cntrl:]] ]]; then
                  c_warn "混淆密码不可包含控制字符。"
                  continue
                fi
                new_inb=$(jq --arg p "$REPLY" '.obfs = {type: "salamander", password: $p}' <<<"$inb") || { c_danger "构造配置失败。"; obfs_cancel=1; }
                break
              done
              break
              ;;
            2)
              new_inb=$(jq 'del(.obfs)' <<<"$inb") || { c_danger "构造配置失败。"; obfs_cancel=1; }
              break
              ;;
            *) c_warn "无效选项，请输入 0-2。" ;;
          esac
        done
        ((obfs_cancel)) && continue
        ;;
      hy2_bw)
        local cur_up cur_down new_up="" new_down="" bw_cancel=0
        cur_up=$(jq -r '.up_mbps // ""' <<<"$inb")
        cur_down=$(jq -r '.down_mbps // ""' <<<"$inb")
        while true; do
          ask "上行限速 Mbps（输入 - 清空限速，0 返回，回车保留）" "${cur_up:--}" || { bw_cancel=1; break; }
          if [[ $REPLY == "0" ]]; then
            bw_cancel=1; break
          elif [[ $REPLY == "-" ]]; then
            new_up=""; break
          elif [[ $REPLY =~ ^[1-9][0-9]*$ ]]; then
            new_up="$REPLY"; break
          fi
          c_warn "请输入正整数、-（清空限速）或 0（返回）。"
        done
        ((bw_cancel)) && continue
        while true; do
          ask "下行限速 Mbps（输入 - 清空限速，0 返回，回车保留）" "${cur_down:--}" || { bw_cancel=1; break; }
          if [[ $REPLY == "0" ]]; then
            bw_cancel=1; break
          elif [[ $REPLY == "-" ]]; then
            new_down=""; break
          elif [[ $REPLY =~ ^[1-9][0-9]*$ ]]; then
            new_down="$REPLY"; break
          fi
          c_warn "请输入正整数、-（清空限速）或 0（返回）。"
        done
        ((bw_cancel)) && continue
        new_inb=$(jq --arg u "$new_up" --arg d "$new_down" '
          (if $u != "" then .up_mbps = ($u | tonumber) else del(.up_mbps) end)
          | (if $d != "" then .down_mbps = ($d | tonumber) else del(.down_mbps) end)
        ' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
      tuic_cc)
        local cur_cc new_cc=""
        cur_cc=$(jq -r '.congestion_control // "bbr"' <<<"$inb")
        while true; do
          echo
          printf '  [1] bbr (推荐)\n'
          printf '  [2] cubic\n'
          printf '  [3] new_reno\n'
          printf '  [0] 返回\n'
          prompt_key "选择拥塞控制 [0-3] (当前 ${cur_cc})" || { new_cc=""; break; }
          case "$REPLY" in
            0) new_cc=""; break ;;
            1) new_cc="bbr"; break ;;
            2) new_cc="cubic"; break ;;
            3) new_cc="new_reno"; break ;;
            *) c_warn "无效选项，请输入 0-3。" ;;
          esac
        done
        [[ -n $new_cc ]] || continue
        new_inb=$(jq --arg cc "$new_cc" '.congestion_control = $cc' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
      ss_method)
        local cur_m new_m=""
        cur_m=$(jq -r '.method // "2022-blake3-aes-128-gcm"' <<<"$inb")
        while true; do
          echo
          printf '  [1] 2022-blake3-aes-128-gcm (16 字节密钥，推荐)\n'
          printf '  [2] 2022-blake3-aes-256-gcm (32 字节密钥)\n'
          printf '  [3] 2022-blake3-chacha20-poly1305 (32 字节密钥)\n'
          printf '  [0] 返回\n'
          prompt_key "选择加密算法 [0-3] (当前 ${cur_m})" || { new_m=""; break; }
          case "$REPLY" in
            0) new_m=""; break ;;
            1) new_m="2022-blake3-aes-128-gcm"; break ;;
            2) new_m="2022-blake3-aes-256-gcm"; break ;;
            3) new_m="2022-blake3-chacha20-poly1305"; break ;;
            *) c_warn "无效选项，请输入 0-3。" ;;
          esac
        done
        [[ -n $new_m ]] || continue
        new_inb=$(jq --arg m "$new_m" --arg p "$(gen_ss2022_psk "$new_m")" '.method = $m | .password = $p' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
      ss_psk)
        local cur_m
        cur_m=$(jq -r '.method // "2022-blake3-aes-128-gcm"' <<<"$inb")
        new_inb=$(jq --arg p "$(gen_ss2022_psk "$cur_m")" '.password = $p' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
      listen)
        _edit_listen_addr "$listen" || continue
        local new_l="$REPLY"
        if [[ $new_l != "$listen" ]] && ! check_port_conflict "$port" "$l4_need" "$tag" "$new_l"; then
          confirm "仍强制切换监听地址为 ${new_l}？" || continue
        fi
        new_inb=$(jq --arg l "$new_l" '.listen = $l' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
      rename)
        _edit_rename_tag "$tag" || continue
        new_inb=$(jq --arg t "$REPLY" '.tag = $t' <<<"$inb") || { c_danger "构造配置失败。"; pause; continue; }
        ;;
    esac

    local cmp_new_inb="" cmp_old_inb="" cmp_new_meta="" cmp_old_meta=""
    cmp_new_inb=$(jq -cS . <<<"$new_inb" 2>/dev/null || printf '%s' "$new_inb")
    cmp_old_inb=$(jq -cS . <<<"$inb" 2>/dev/null || printf '%s' "$inb")
    cmp_new_meta=$(jq -cS . <<<"$new_meta" 2>/dev/null || printf '%s' "$new_meta")
    cmp_old_meta=$(jq -cS . <<<"$meta" 2>/dev/null || printf '%s' "$meta")
    if [[ $cmp_new_inb == "$cmp_old_inb" && $cmp_new_meta == "$cmp_old_meta" ]]; then
      c_info "配置未变更。"
      sleep_frac 0.6
      continue
    fi
    if _commit_updated_inbound "$st" "$tag" "$new_inb" "$new_meta"; then
      LAST_CREATED_CERT_DIR=""
      tag=$(jq -r '.tag' <<<"$new_inb")
      MODIFIED_TAG="$tag"
      sleep_frac 0.8
    else
      _cleanup_unused_last_cert "${SELECTED_CERT_MODE:-}"
      pause
    fi
  done
}

manage_nodes_menu() {
  ensure_base_files || { pause; return 0; }
  while true; do
    header "节点管理"
    local -a tags=() rows=()
    local st tag stack port max_tag=12 max_stack=18 inb_line=""
    while IFS=$'\x1f' read -r st inb_line; do
      [[ -n $inb_line ]] || continue
      tag=$(jq -r '.tag // ""' <<<"$inb_line")
      [[ -n $tag ]] || continue
      port=$(jq -r '.listen_port // ""' <<<"$inb_line")
      stack=$(_format_stack_desc "$inb_line")
      tags+=("$tag")
      ((${#tag} > max_tag)) && max_tag=${#tag}
      ((${#stack} > max_stack)) && max_stack=${#stack}
      rows+=("${st}"$'\x1f'"${tag}"$'\x1f'"${stack}"$'\x1f'"${port}")
    done < <(
      jq -r '(.inbounds // [])[] | "active\u001f\(.)"' "$SB_CONFIG" 2>/dev/null || true
      jq -r '(.disabled // [])[] | "disabled\u001f\(.)"' "$SB_STATE" 2>/dev/null || true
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
            local new_cfg="" new_state=""
            if new_cfg=$(jq --arg t "$sel_tag" '.inbounds |= map(select(.tag != $t))' "$SB_CONFIG") \
              && new_state=$(jq --arg t "$sel_tag" --argjson inb "$inb" '.disabled = (((.disabled // []) | map(select(.tag != $t))) + [$inb])' "$SB_STATE"); then
              commit_tx "$new_cfg" "$new_state" && tx_ok=1 || true
            else
              c_danger "构造停用配置失败。"
            fi
          else
            local need_l4 p inb_listen
            need_l4=$(get_inbound_l4_needs "$inb")
            p=$(jq -r '.listen_port' <<<"$inb")
            inb_listen=$(jq -r '.listen // "::"' <<<"$inb")
            if ! check_port_conflict "$p" "$need_l4" "$sel_tag" "$inb_listen"; then
              confirm "仍强制启用？" || continue
            fi
            local new_cfg="" new_state=""
            if new_cfg=$(jq --argjson inb "$inb" '.inbounds = ((.inbounds // []) + [$inb])' "$SB_CONFIG") \
              && new_state=$(jq --arg t "$sel_tag" '.disabled |= map(select(.tag != $t))' "$SB_STATE"); then
              commit_tx "$new_cfg" "$new_state" && tx_ok=1 || true
            else
              c_danger "构造启用配置失败。"
            fi
          fi
          if ((tx_ok)); then sleep_frac 0.8; else pause; fi
          ;;
        3)
          if confirm "确认永久删除节点 [${sel_tag}]？"; then
            local new_cfg="" new_state="" del_ok=0
            if new_cfg=$(jq --arg t "$sel_tag" '.inbounds |= map(select(.tag != $t))' "$SB_CONFIG") \
              && new_state=$(jq --arg t "$sel_tag" '.disabled |= map(select(.tag != $t)) | del(.meta[$t])' "$SB_STATE"); then
              if [[ $st == "active" ]]; then
                commit_tx "$new_cfg" "$new_state" && del_ok=1 || true
              else
                commit_state_only "$new_state" && del_ok=1 || true
              fi
            else
              c_danger "构造删除配置失败。"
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
  local fn="$1" reload_if_ref="${2:-0}" c_rc=0 c_refs=""
  "$fn" || c_rc=$?
  if ((c_rc == 0 && reload_if_ref)) && [[ -n ${SELECTED_CERT:-} ]] && c_refs=$(count_cert_refs "$SELECTED_CERT") && ((c_refs > 0)) && svc_ctl is-active; then
    svc_ctl restart && c_tip "已重启 sing-box 服务以应用新证书。" || c_warn "证书已更新，但重启 sing-box 服务失败。"
  fi
  case "$c_rc" in
    0) sleep_frac 0.9 ;;
    1) pause ;;
  esac
}

cert_manage_menu() {
  ensure_base_files || { pause; return 0; }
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
          c_refs=$(count_cert_refs "${cert_dirs[$cd_i]}/fullchain.pem") || c_refs="未知"
          printf -v badge '[%d]' $((cd_i + 1))
          printf '  %-*s %-*s  [引用:%s]\n' "$idx_w" "$badge" "$max_cname" "$c_name" "$c_refs"
        done
        echo
        printf '  %-*s 返回\n' "$idx_w" "[0]"
        prompt_index "选择删除序号 [1-${n_certs}] (0 返回)" "$n_certs" || continue
        [[ $REPLY == "0" ]] && continue
        local target="${cert_dirs[$((REPLY - 1))]}"
        local refs c_mode="" c_dom=""
        if ! refs=$(count_cert_refs "${target}/fullchain.pem"); then
          c_danger "读取配置/状态引用失败，已阻止删除证书以防误删。"
          pause
          continue
        fi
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
    if sb_proc_alive; then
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
      1) next_ds="prefer_ipv4" ;;
      2) next_ds="prefer_ipv6" ;;
      3) next_ds="ipv4_only" ;;
      4) next_ds="ipv6_only" ;;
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
    sb_proc_alive && is_alive=1 || true
    svc_ctl is-active && is_act=1 || true
    svc_ctl is-enabled && is_en=1 || true

    header "系统运维"
    ui_kv "状态" "$(fmt_status)"
    ui_kv "自启" "$( ((is_en)) && echo "已开启" || echo "未开启" )"
    ui_kv "配置" "$SB_CONFIG"
    ui_kv "日志" "$ERROR_LOG"
    ui_section "服务控制"
    printf '  [1] %s\n' "$( ((is_alive)) && echo "重启服务" || { ((is_act)) && echo "重启异常服务" || echo "启动服务"; } )"
    printf '  [2] 停止服务\n'
    printf '  [3] %s\n' "$( ((is_en)) && echo "关闭开机自启" || echo "开启开机自启" )"
    ui_section "内核与维护"
    printf '  [4] 安装 / 升级内核\n'
    printf '  [5] 查看最近 40 行日志\n'
    printf '  [6] 校验配置 (sing-box check)\n'
    printf '  [7] 彻底卸载\n'
    echo
    printf '  [0] 返回\n'
    prompt_key "请选择 [0-7]" || return 0
    case "$REPLY" in
      0) return 0 ;;
      1)
        [[ -x $SB_BIN ]] || { c_warn "尚未安装内核。"; sleep_frac 0.9; continue; }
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
          [[ -x $SB_BIN ]] || { c_warn "尚未安装内核。"; sleep_frac 0.9; continue; }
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
      4) deploy_or_upgrade_sb || true ;;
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
        [[ -x $SB_BIN ]] || { c_warn "尚未安装 sing-box。"; sleep_frac 0.9; continue; }
        local out=""
        if out=$("$SB_BIN" check -c "$SB_CONFIG" 2>&1); then
          c_tip "校验通过: ${out:-Configuration OK}"
        else
          c_danger "校验未通过:"
          printf '  %s\n' "$out" >&2
        fi
        pause
        ;;
      7)
        c_danger "将停止服务并删除 sing-box 二进制、配置、证书、日志与 ${SCRIPT_LINK}！"
        if confirm "确认彻底卸载？"; then
          svc_ctl stop || true
          svc_ctl disable || true
          _kill_orphan_sb_procs
          if [[ -d $CERT_DIR ]]; then
            local cd_u=""
            for cd_u in "${CERT_DIR}"/*; do
              [[ -d $cd_u && ! -L $cd_u ]] || continue
              [[ $(get_cert_dir_mode "$cd_u") == "acme" ]] && _cleanup_acme_cert_files "$(basename "$cd_u")"
            done
          fi
          rm -f -- "$SERVICE_PATH" "${SERVICE_PATH}.bak."* "$SB_BIN" "${SB_BIN}.bak."* "${SB_BIN}.new."* "${SB_BIN}.rb."* "$SCRIPT_LINK" /etc/logrotate.d/sing-box
          if [[ $OS_TYPE != alpine ]]; then
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl reset-failed sing-box >/dev/null 2>&1 || true
          fi
          rm -rf -- "$SB_ETC" "$LOG_DIR"
          if [[ $OS_TYPE == alpine ]]; then
            id "$SB_USER" >/dev/null 2>&1 && deluser "$SB_USER" >/dev/null 2>&1 || true
            getent group "$SB_GROUP" >/dev/null 2>&1 && delgroup "$SB_GROUP" >/dev/null 2>&1 || true
          else
            id "$SB_USER" >/dev/null 2>&1 && userdel "$SB_USER" >/dev/null 2>&1 || true
            getent group "$SB_GROUP" >/dev/null 2>&1 && groupdel "$SB_GROUP" >/dev/null 2>&1 || true
          fi
          if [[ -d /root/.acme.sh ]]; then
            c_info "提示: /root/.acme.sh 目录保留（仅清理了与 ${CERT_DIR} 关联的 ACME 证书条目）。"
          fi
          cleanup_runtime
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
    printf '  [1] 新建节点   6 种协议向导快速部署\n'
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
        c_info "已退出，输入 sbm 可随时重新进入。"
        echo
        break
        ;;
      *) c_warn "无效选项，请输入 0-5。"; sleep_frac 0.3 ;;
    esac
  done
}

main "$@"
