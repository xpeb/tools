#!/usr/bin/env bash
# Xray-core 极简交互式运维面板 (Debian / Ubuntu systemd · Alpine OpenRC)
# 支持入站: Socks5 / VLESS / Hysteria2
# 支持传输: RAW / XHTTP(HTTP/3) / Hysteria(QUIC)
# 支持安全: REALITY / TLS / VLESS Encryption (ML-KEM-768 & X25519)
# 快捷命令: /usr/local/bin/xm（不占用 /usr/local/bin/xray）

if [ -z "${BASH_VERSION:-}" ]; then
  if [ ! -t 0 ] && [ ! -f "$0" ]; then
    echo "[危险] 请勿通过管道直接执行，请使用 bash <(curl -fsSL ...) 运行" >&2
    exit 1
  fi
  if [ -f /etc/alpine-release ] && ! command -v bash >/dev/null 2>&1 && [ "$(id -u)" -eq 0 ]; then
    apk add --no-cache bash >/dev/null 2>&1
  fi
  if [ -f "$0" ] && command -v bash >/dev/null 2>&1; then
    exec bash "$0" "$@"
  fi
  echo "[危险] 请先安装 bash 并使用 bash 运行此脚本！" >&2
  exit 1
fi

umask 077

# 补齐 su 切换 root 后可能缺失的 sbin 路径
for _p in /usr/local/sbin /usr/sbin /sbin /usr/local/bin /usr/bin /bin; do
  case ":${PATH:-}:" in
    *":${_p}:"*) ;;
    *) PATH="${PATH:+${PATH}:}${_p}" ;;
  esac
done
unset _p
export PATH

# ───────── 全局常量与路径 ─────────
PANEL_SIG="Xray-core 极简交互式运维面板"
SCRIPT_URL="https://raw.githubusercontent.com/xpeb/vps-tools/main/xray.sh"
SCRIPT_LINK="/usr/local/bin/xm"
OFFICIAL_REPO="XTLS/Xray-core"
GEODATA_REPO="Loyalsoldier/v2ray-rules-dat"

XRAY_BIN="/usr/local/bin/xray"
XRAY_ETC="/usr/local/etc/xray"
XRAY_CONFIG="${XRAY_ETC}/config.json"
XRAY_SHARE="/usr/local/share/xray"
CERT_DIR="${XRAY_ETC}/certs"
BACKUP_DIR="${XRAY_ETC}/backups"
LOG_DIR="/var/log/xray"
ACCESS_LOG="${LOG_DIR}/access.log"
ERROR_LOG="${LOG_DIR}/error.log"

LOCK_DIR="/run/xm-panel.lock"
[[ -d /run ]] || LOCK_DIR="${TMPDIR:-/tmp}/xm-panel.lock"
LOCK_OWNED=0
RUN_TMP=""

OS_TYPE=""
OS_ID=""
OS_NAME=""
OS_SHORT=""
SERVICE_PATH=""
IS_MUSL=0
LOCAL_VER=""
LATEST_TAG=""
LATEST_VER=""
CANDIDATE_URLS=()
declare -A CANDIDATE_SHA=()

# ───────── 极简 UI 与 GitHub Callout（纯前缀风格） ─────────
B=$'\e[1m' D=$'\e[2m'
C=$'\e[36m' G=$'\e[32m' M=$'\e[35m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'
RL_B=$'\001\e[1m\002' RL_D=$'\001\e[2m\002' RL_N=$'\001\e[0m\002'
_UTF8_CHAR="中"
UI_W=60
RULE=""

# 对应 GitHub Callouts: [信息] NOTE / [提示] TIP / [重要] IMPORTANT / [警告] WARNING / [危险] CAUTION
c_info()      { printf "  ${C}[信息]${N} %s\n" "$*"; }
c_tip()       { printf "  ${G}[提示]${N} %s\n" "$*"; }
c_important() { printf "  ${M}[重要]${N} %s\n" "$*"; }
c_warn()      { printf "  ${Y}[警告]${N} %s\n" "$*"; }
c_danger()    { printf "  ${R}[危险]${N} %s\n" "$*" >&2; }

clr() { clear 2>/dev/null || printf '\033[H\033[2J'; }
sleep_frac() { sleep "$1" 2>/dev/null || sleep 1; }

show_toast() {
  [[ -n ${2:-} ]] || return 0
  echo
  "$1" "$2"
}

_repeat_ch() {
  local out=""
  (($2 <= 0)) && return 0
  printf -v out '%*s' "$2" ''
  printf '%s' "${out// /$1}"
}

_str_width() {
  local s=$1 ascii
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
  [[ $cols =~ ^[0-9]+$ ]] || cols=${COLUMNS:-60}
  ((cols < 56)) && cols=56
  ((cols > 72)) && cols=72
  UI_W=$cols
  RULE="${D}$(_repeat_ch '─' $((UI_W - 2)))${N}"
}

pad_print() {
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

read_key() {
  local k seq ch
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

ask() {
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

confirm() {
  printf "  ${Y}?${N} %s ${D}[y/N]${N}: " "$1"
  local rc=0
  read_key || rc=$?
  echo
  ((rc == 0)) && [[ $REPLY =~ ^[Yy]$ ]]
}

confirm_y() {
  printf "  ${Y}?${N} %s ${D}[Y/n]${N}: " "$1"
  local rc=0
  read_key || rc=$?
  echo
  ((rc == 0)) && [[ $REPLY != [Nn] && $REPLY != "ESC" ]]
}

# ───────── 运行时环境、锁与依赖 ─────────
normalize_gh_proxy() {
  local p="${1:-${GH_PROXY:-}}"
  p="${p#"${p%%[![:space:]]*}"}"
  p="${p%"${p##*[![:space:]]}"}"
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
  if ((LOCK_OWNED == 1)) && [[ -n ${LOCK_DIR:-} ]]; then
    rm -rf -- "$LOCK_DIR" 2>/dev/null || true
    LOCK_OWNED=0
  fi
}

init_runtime() {
  GH_PROXY=$(normalize_gh_proxy "${GH_PROXY:-}")
  RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/xm-panel.XXXXXX") || {
    c_danger "无法创建临时工作目录！"
    exit 1
  }
  trap 'cleanup_runtime' EXIT
  trap 'cleanup_runtime; exit 130' INT
  trap 'cleanup_runtime; exit 143' TERM HUP
}

acquire_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    printf '%s\n' "$$" >"${LOCK_DIR}/pid"
    LOCK_OWNED=1
    return 0
  fi
  local holder=""
  [[ -f ${LOCK_DIR}/pid ]] && holder=$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)
  if [[ -n $holder && $holder =~ ^[0-9]+$ ]] && kill -0 "$holder" 2>/dev/null; then
    c_danger "另一个管理面板实例正在运行 (PID: ${holder})，请勿并发修改配置！"
    exit 1
  fi
  rm -rf -- "$LOCK_DIR" 2>/dev/null || true
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    printf '%s\n' "$$" >"${LOCK_DIR}/pid"
    LOCK_OWNED=1
    return 0
  fi
  c_danger "无法获取并发锁: ${LOCK_DIR}"
  exit 1
}

check_root() {
  if [[ $EUID -ne 0 ]]; then
    c_danger "请使用 root 权限运行本脚本（如 sudo -i 后再执行）。"
    exit 1
  fi
}

check_os() {
  [[ -r /etc/os-release ]] || {
    c_danger "无法识别操作系统（缺少 /etc/os-release）！"
    exit 1
  }
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_NAME="${PRETTY_NAME:-$OS_ID}"
  case "$OS_ID" in
    alpine)
      OS_TYPE="alpine"
      OS_SHORT="Alpine ${VERSION_ID:-}"
      SERVICE_PATH="/etc/init.d/xray"
      IS_MUSL=1
      ;;
    debian | ubuntu)
      OS_TYPE="debian"
      OS_SHORT="${OS_ID^} ${VERSION_ID:-}"
      SERVICE_PATH="/etc/systemd/system/xray.service"
      command -v systemctl >/dev/null 2>&1 || {
        c_danger "未检测到 systemd，无法托管 Xray 服务。"
        exit 1
      }
      ;;
    *)
      if [[ "${ID_LIKE:-}" == *debian* || "${ID_LIKE:-}" == *ubuntu* ]] && command -v apt-get >/dev/null 2>&1 && command -v systemctl >/dev/null 2>&1; then
        OS_TYPE="debian"
        OS_SHORT="${NAME:-$OS_ID}"
        SERVICE_PATH="/etc/systemd/system/xray.service"
      else
        c_danger "当前系统不受支持 (${OS_NAME})，仅支持 Debian / Ubuntu (systemd) 与 Alpine (OpenRC)。"
        exit 1
      fi
      ;;
  esac
  if command -v ldd >/dev/null 2>&1 && ldd --version 2>&1 | grep -qi musl; then
    IS_MUSL=1
  fi
}

ensure_deps() {
  local pkgs=() c log="${RUN_TMP}/deps.log"
  for c in curl jq openssl unzip tar awk ss; do
    command -v "$c" >/dev/null 2>&1 && continue
    case "$c" in
      ss) pkgs+=(iproute2) ;;
      awk) [[ $OS_TYPE == debian ]] && pkgs+=(mawk) || pkgs+=(gawk) ;;
      *) pkgs+=("$c") ;;
    esac
  done
  [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/ssl/cert.pem ]] || pkgs+=(ca-certificates)
  [[ ${#pkgs[@]} -eq 0 ]] && return 0

  c_info "正在安装必要基础依赖：${pkgs[*]}…"
  if [[ $OS_TYPE == alpine ]]; then
    apk add --no-cache "${pkgs[@]}" >"$log" 2>&1
  else
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >"$log" 2>&1 \
      && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${pkgs[@]}" >>"$log" 2>&1
  fi || {
    c_danger "依赖安装失败，请检查软件源或网络连接！"
    tail -n 15 "$log" 2>/dev/null || true
    return 1
  }
}

setup_shortcut() {
  local self=""
  self=$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "${BASH_SOURCE[0]:-$0}")
  if [[ $self == /* && -f $self && ! $self =~ ^/(dev|proc)/ ]]; then
    [[ $self == "$SCRIPT_LINK" ]] && {
      chmod 755 "$SCRIPT_LINK" 2>/dev/null || true
      return 0
    }
    if [[ -e $SCRIPT_LINK || -L $SCRIPT_LINK ]] && ! grep -q "$PANEL_SIG" "$SCRIPT_LINK" 2>/dev/null; then
      c_danger "检测到 ${SCRIPT_LINK} 已存在且非本面板脚本，跳过自动覆盖。"
      if confirm "是否强制替换为本面板快捷命令 xm？"; then
        :
      else
        return 0
      fi
    fi
    if [[ -L $SCRIPT_LINK ]] || [[ ! -x $SCRIPT_LINK ]] || ! cmp -s "$self" "$SCRIPT_LINK" 2>/dev/null; then
      local existed=0
      [[ -e $SCRIPT_LINK || -L $SCRIPT_LINK ]] && existed=1
      mkdir -p /usr/local/bin
      rm -f "$SCRIPT_LINK" 2>/dev/null || true
      if install -m 755 "$self" "$SCRIPT_LINK" 2>/dev/null; then
        ((existed)) && c_info "已同步更新快捷命令 xm" || c_tip "已注册快捷命令 ${SCRIPT_LINK}（主程序仍保留 ${XRAY_BIN}）"
        sleep_frac 0.6
      fi
    fi
  elif [[ ! -x $SCRIPT_LINK && -n ${SCRIPT_URL:-} ]]; then
    echo
    if confirm_y "是否注册交互面板快捷命令 /usr/local/bin/xm？"; then
      local dl_ok=0 u
      for u in "${GH_PROXY}${SCRIPT_URL}" "$SCRIPT_URL"; do
        [[ -n $u ]] || continue
        if curl -fsSL --connect-timeout 6 --max-time 20 "$u" -o "${RUN_TMP}/xm.sh" 2>/dev/null \
          && head -n 1 "${RUN_TMP}/xm.sh" | grep -q '^#!' \
          && grep -q "$PANEL_SIG" "${RUN_TMP}/xm.sh"; then
          dl_ok=1
          break
        fi
      done
      if ((dl_ok == 1)); then
        mkdir -p /usr/local/bin
        install -m 755 "${RUN_TMP}/xm.sh" "$SCRIPT_LINK" 2>/dev/null \
          && c_tip "快捷命令 xm 已注册，后续可直接输入 xm 打开面板" \
          || c_warn "写入 ${SCRIPT_LINK} 失败"
      else
        c_warn "快捷命令下载失败，可稍后手动将脚本保存至 ${SCRIPT_LINK}"
      fi
      sleep_frac 0.6
    fi
  fi
}

ensure_dirs() {
  mkdir -p "$XRAY_ETC" "$XRAY_SHARE" "$CERT_DIR" "$BACKUP_DIR" "$LOG_DIR"
  chmod 755 "$XRAY_ETC" "$XRAY_SHARE"
  chmod 700 "$CERT_DIR" "$BACKUP_DIR" "$LOG_DIR"
}

# ───────── 通用校验与网络工具 ─────────
validate_port() {
  local p="${1:-}"
  [[ $p =~ ^[0-9]+$ && ! $p =~ ^0[0-9] ]] && ((p >= 1 && p <= 65535))
}

port_in_use_tcp() {
  ss -ltnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${1}$"
}

port_in_use_udp() {
  ss -lunH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${1}$"
}

sanitize_domain() {
  local d="${1//[[:space:]]/}"
  d="${d,,}"
  d="${d#http://}"
  d="${d#https://}"
  d="${d%%/*}"
  d="${d%%:*}"
  d="${d%.}"
  [[ -n $d ]] || return 1
  [[ $d == *.* ]] || return 1
  [[ $d =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && return 1
  [[ ${d##*.} =~ ^[0-9]+$ ]] && return 1
  if ((${#d} <= 253)) && [[ $d =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] && [[ $d != *..* && $d != *.-* && $d != *-.* ]]; then
    echo "$d"
    return 0
  fi
  return 1
}

url_encode() {
  jq -rn --arg v "${1:-}" '$v | @uri'
}

detect_public_ip() {
  local ip=""
  for url in "https://api.ipify.org" "https://icanhazip.com" "https://ifconfig.me/ip"; do
    ip=$(curl -4fsSL --connect-timeout 3 --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && {
      printf '%s' "$ip"
      return 0
    }
  done
  ip=$(curl -6fsSL --connect-timeout 3 --max-time 4 "https://api64.ipify.org" 2>/dev/null | tr -d '[:space:]' || true)
  [[ -n $ip ]] && printf '%s' "$ip" || printf 'YOUR_SERVER_IP'
}

gen_hex() {
  local bytes="${1:-8}" val=""
  val=$(openssl rand -hex "$bytes" 2>/dev/null || true)
  [[ -n $val ]] || val=$(LC_ALL=C tr -dc '0-9a-f' </dev/urandom 2>/dev/null | head -c $((bytes * 2)) || true)
  printf '%s' "$val"
}

gen_pass() {
  local len="${1:-20}" val=""
  val=$(openssl rand -base64 32 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c "$len" || true)
  [[ -n $val ]] || val=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c "$len" || true)
  printf '%s' "$val"
}

# ───────── 服务托管与状态检测 ─────────
svc_ctl() {
  if [[ $OS_TYPE == alpine ]]; then
    case "$1" in
      is-active) rc-service xray status >/dev/null 2>&1 ;;
      is-enabled) rc-update show default 2>/dev/null | awk '$1=="xray"{f=1} END{exit !f}' ;;
      enable) rc-update add xray default >/dev/null 2>&1 ;;
      disable) rc-update del xray default >/dev/null 2>&1 ;;
      restart)
        rc-service xray stop >/dev/null 2>&1 || rc-service xray zap >/dev/null 2>&1 || true
        rc-service xray start >/dev/null 2>&1
        ;;
      stop)
        rc-service xray stop >/dev/null 2>&1 || {
          rc-service xray status >/dev/null 2>&1
          (($? == 3))
        }
        ;;
      *) rc-service xray "$1" >/dev/null 2>&1 ;;
    esac
  else
    case "$1" in
      is-active | is-enabled) systemctl "$1" --quiet xray 2>/dev/null ;;
      stop)
        systemctl is-active --quiet xray 2>/dev/null || return 0
        systemctl stop xray >/dev/null 2>&1
        ;;
      restart)
        systemctl daemon-reload >/dev/null 2>&1
        systemctl restart xray >/dev/null 2>&1
        ;;
      *) systemctl "$1" xray >/dev/null 2>&1 ;;
    esac
  fi
}

fmt_status() {
  if svc_ctl is-active; then
    printf '%s● 运行中%s' "$G" "$N"
  elif [[ -f $SERVICE_PATH && -x $XRAY_BIN ]]; then
    printf '%s○ 已停止%s' "$R" "$N"
  elif [[ -x $XRAY_BIN ]]; then
    printf '%s○ 未注册服务%s' "$Y" "$N"
  else
    printf '%s○ 未安装%s' "$D" "$N"
  fi
}

install_service_unit() {
  ensure_dirs
  if [[ $OS_TYPE == alpine ]]; then
    cat <<INIT >"$SERVICE_PATH"
#!/sbin/openrc-run
name="Xray-core"
supervisor="supervise-daemon"
respawn_delay=3
command="${XRAY_BIN}"
command_args="run -config ${XRAY_CONFIG}"
output_log="${ERROR_LOG}"
error_log="${ERROR_LOG}"
rc_ulimit="-n 1048576"
export XRAY_LOCATION_ASSET="${XRAY_SHARE}"
depend() {
  need net
  after firewall
}
start_pre() {
  mkdir -p "${LOG_DIR}"
  touch "${ACCESS_LOG}" "${ERROR_LOG}"
  chmod 600 "${ACCESS_LOG}" "${ERROR_LOG}"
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

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
Environment=XRAY_LOCATION_ASSET=${XRAY_SHARE}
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
    systemctl daemon-reload >/dev/null 2>&1
    svc_ctl enable || true
  fi

  if [[ -d /etc/logrotate.d ]]; then
    cat <<LOGROTATE >/etc/logrotate.d/xray
${ACCESS_LOG} ${ERROR_LOG} {
    daily
    rotate 7
    size 20M
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
LOGROTATE
  fi
}

# ───────── Xray-core 版本、下载、升级与 GeoData ─────────
get_local_version() {
  [[ -x $XRAY_BIN ]] || {
    LOCAL_VER=""
    echo "未安装"
    return
  }
  local out="" v=""
  out=$("$XRAY_BIN" version 2>/dev/null | head -n 1 || true)
  if [[ $out =~ Xray[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.]+)?) ]]; then
    v="${BASH_REMATCH[1]}"
  fi
  if [[ -n $v ]]; then
    LOCAL_VER="$v"
    echo "$v"
  else
    echo "未知"
  fi
}

verify_xray_compat() {
  local bin="$1" magic="" out=""
  magic=$(LC_ALL=C head -c 4 "$bin" 2>/dev/null || true)
  [[ $magic == $'\x7fELF' ]] || {
    c_danger "下载的文件不是有效的 Linux ELF 可执行程序"
    return 1
  }
  out=$("$bin" version 2>&1 || true)
  if [[ $out != *"Xray"* ]]; then
    c_danger "Xray 二进制兼容性预检失败：${out}"
    return 1
  fi
  return 0
}

fetch_xray_release() {
  local arch_zip=""
  case "$(uname -m)" in
    x86_64 | amd64) arch_zip="Xray-linux-64.zip" ;;
    aarch64 | arm64) arch_zip="Xray-linux-arm64-v8a.zip" ;;
    armv7l | armv7) arch_zip="Xray-linux-arm32-v7a.zip" ;;
    i386 | i686) arch_zip="Xray-linux-32.zip" ;;
    s390x) arch_zip="Xray-linux-s390x.zip" ;;
    riscv64) arch_zip="Xray-linux-riscv64.zip" ;;
    *)
      c_danger "不支持的系统架构: $(uname -m)"
      return 1
      ;;
  esac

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
    local rel_page="https://github.com/${OFFICIAL_REPO}/releases/latest"
    local probe_u
    for probe_u in "${GH_PROXY}${rel_page}" "$rel_page"; do
      [[ -n $probe_u ]] || continue
      eff_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 8 --max-time 12 "$probe_u" 2>/dev/null || true)
      LATEST_TAG=$(printf '%s' "$eff_url" | awk -F'/tag/' '/\/tag\// {gsub(/[\r\n?[:space:]#].*/, "", $2); print $2; exit}')
      [[ -n $LATEST_TAG ]] && break
    done
  fi

  [[ -n $LATEST_TAG ]] || {
    c_danger "无法获取 Xray-core 最新版本信息，请检查网络或配置 GH_PROXY。"
    return 1
  }
  LATEST_VER="${LATEST_TAG#v}"

  local raw_url="https://github.com/${OFFICIAL_REPO}/releases/download/${LATEST_TAG}/${arch_zip}"
  local dgst_url="${raw_url}.dgst"
  local dl_url="$raw_url"
  [[ -n $GH_PROXY ]] && dl_url="${GH_PROXY}${raw_url}"
  CANDIDATE_URLS=("$dl_url")
  [[ -n $GH_PROXY ]] && CANDIDATE_URLS+=("$raw_url")

  local dgst_txt="" sha=""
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
  c_info "正在查询 GitHub 官方最新版本 (${OFFICIAL_REPO})…"
  fetch_xray_release || { pause; return 1; }

  ui_kv "当前版本" "$cur_v"
  ui_kv "最新版本" "v${LATEST_VER}" "$C"
  echo

  if ((is_upgrade)) && [[ $cur_v == "$LATEST_VER" ]]; then
    c_tip "当前已是最新版本 v${LATEST_VER}。"
    confirm "是否仍要重新下载并覆盖安装？" || return 0
  elif ((is_upgrade)); then
    confirm_y "确认从 v${cur_v} 平滑升级到 v${LATEST_VER}？" || return 0
  else
    confirm_y "确认下载并安装 Xray-core v${LATEST_VER}？" || return 0
  fi

  local dl_dir="${RUN_TMP}/xray_dl"
  rm -rf "$dl_dir" && mkdir -p "${dl_dir}/ext"
  local u dl_ok=0 expected_sha="" actual_sha=""
  c_info "正在下载官方程序包 (${LATEST_TAG})…"
  for u in "${CANDIDATE_URLS[@]}"; do
    rm -f "${dl_dir}/xray.zip"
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
      c_warn "未获取到上游 .dgst 摘要，跳过 SHA256 校验"
    fi
    if unzip -oq "${dl_dir}/xray.zip" -d "${dl_dir}/ext" 2>/dev/null && [[ -f ${dl_dir}/ext/xray ]]; then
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

  ensure_dirs
  ensure_base_config

  local bin_bak="${RUN_TMP}/xray.bak"
  if ((is_upgrade)); then
    cp -f "$XRAY_BIN" "$bin_bak"
    backup_config_snapshot "pre-upgrade"
  fi

  install -m 755 "${dl_dir}/ext/xray" "${XRAY_BIN}.new" && mv -f "${XRAY_BIN}.new" "$XRAY_BIN"
  [[ -f ${dl_dir}/ext/geoip.dat ]] && install -m 644 "${dl_dir}/ext/geoip.dat" "${XRAY_SHARE}/geoip.dat"
  [[ -f ${dl_dir}/ext/geosite.dat ]] && install -m 644 "${dl_dir}/ext/geosite.dat" "${XRAY_SHARE}/geosite.dat"

  local test_out=""
  if ! test_out=$("$XRAY_BIN" run -test -c "$XRAY_CONFIG" 2>&1); then
    c_danger "新版本对现有 config.json 校验失败，正在自动回滚内核："
    printf '  %s\n' "$test_out" >&2
    if ((is_upgrade)) && [[ -f $bin_bak ]]; then
      install -m 755 "$bin_bak" "$XRAY_BIN"
      c_info "已回滚至旧版本内核 v${cur_v}"
    fi
    pause
    return 1
  fi

  install_service_unit
  svc_ctl restart && c_tip "Xray-core v${LATEST_VER} 部署成功并已启动！" \
    || c_warn "内核已更新，但服务启动异常，请查看运行日志。"
  LOCAL_VER="$LATEST_VER"
  pause
}

update_geodata() {
  title "更新 GeoIP / GeoSite 路由库"
  ensure_dirs
  local f base_u="https://github.com/${GEODATA_REPO}/releases/latest/download"
  local ok_cnt=0
  for f in geoip.dat geosite.dat; do
    c_info "正在更新 ${f}…"
    local dl_ok=0 u
    for u in "${GH_PROXY}${base_u}/${f}" "${base_u}/${f}"; do
      [[ -n $u ]] || continue
      if curl -fsSL --connect-timeout 10 --max-time 120 -o "${RUN_TMP}/${f}" "$u" 2>/dev/null \
        && [[ -s ${RUN_TMP}/${f} ]]; then
        install -m 644 "${RUN_TMP}/${f}" "${XRAY_SHARE}/${f}.new" \
          && mv -f "${XRAY_SHARE}/${f}.new" "${XRAY_SHARE}/${f}"
        dl_ok=1
        ((ok_cnt++))
        c_tip "${f} 更新完成"
        break
      fi
    done
    ((dl_ok == 1)) || c_warn "${f} 下载失败"
  done
  if ((ok_cnt > 0)) && svc_ctl is-active; then
    svc_ctl restart && c_info "已重启 Xray 使新数据生效"
  fi
  pause
}

# ───────── 单一 config.json 配置引擎与快照备份 ─────────
ensure_base_config() {
  ensure_dirs
  if [[ ! -s $XRAY_CONFIG ]] || ! jq empty "$XRAY_CONFIG" >/dev/null 2>&1; then
    local tmp="${RUN_TMP}/base_config.json"
    cat <<JSON >"$tmp"
{
  "log": {
    "loglevel": "warning",
    "access": "${ACCESS_LOG}",
    "error": "${ERROR_LOG}"
  },
  "inbounds": [],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "blocked",
      "protocol": "blackhole"
    }
  ]
}
JSON
    install -m 600 "$tmp" "$XRAY_CONFIG"
  fi
}

backup_config_snapshot() {
  local label="${1:-manual}" ts
  [[ -f $XRAY_CONFIG ]] || return 0
  ensure_dirs
  ts=$(date '+%Y%m%d_%H%M%S')
  local dest="${BACKUP_DIR}/config_${ts}_${label}.json"
  install -m 600 "$XRAY_CONFIG" "$dest"
  # 仅保留最近 15 份快照
  local files=()
  mapfile -t files < <(ls -1t "${BACKUP_DIR}"/config_*.json 2>/dev/null || true)
  if ((${#files[@]} > 15)); then
    local i
    for ((i = 15; i < ${#files[@]}; i++)); do
      rm -f -- "${files[$i]}"
    done
  fi
}

commit_xray_config() {
  local new_json="$1"
  local tmp_cfg="${RUN_TMP}/config.new.json"
  printf '%s\n' "$new_json" | jq '.' >"$tmp_cfg" 2>/dev/null || {
    c_danger "JSON 序列化失败，已中止写入。"
    return 1
  }
  if [[ -x $XRAY_BIN ]]; then
    local test_out=""
    if ! test_out=$("$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
      c_danger "Xray 配置校验未通过，已保留原配置未做修改："
      printf '  %s\n' "$test_out" | head -n 12 >&2
      return 1
    fi
  else
    c_warn "尚未安装 Xray-core 主程序，仅执行 JSON 结构校验（安装核心后将自动加载）。"
  fi
  ensure_dirs
  backup_config_snapshot "auto"
  install -m 600 "$tmp_cfg" "$XRAY_CONFIG"
  if svc_ctl is-active; then
    svc_ctl restart && c_tip "配置校验通过并已热重启生效。" || c_warn "配置已保存，但服务重启异常，请检查运行日志。"
  else
    c_info "配置校验通过并已保存至 ${XRAY_CONFIG}。"
  fi
}

inbound_count() {
  [[ -f $XRAY_CONFIG ]] && jq -r '(.inbounds // []) | length' "$XRAY_CONFIG" 2>/dev/null || echo 0
}

inbound_summary_str() {
  [[ -f $XRAY_CONFIG ]] || { echo "无"; return; }
  local cnt
  cnt=$(inbound_count)
  ((cnt == 0)) && { echo "0 个"; return; }
  local parts
  parts=$(jq -r '
    (.inbounds // []) | group_by(.protocol)
    | map("\(.[0].protocol | ascii_upcase)×\(length)")
    | join(" · ")
  ' "$XRAY_CONFIG" 2>/dev/null || true)
  printf '%s 个 (%s)' "$cnt" "${parts:-未知}"
}

# ───────── 密钥生成与单一 config.json 确定性推导 ─────────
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

_parse_x25519_field() {
  local out="$1" kind="$2"
  if [[ $kind == priv ]]; then
    awk -F':' '/Private[[:space:]]*[Kk]ey/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' <<<"$out"
  else
    awk -F':' '/(Password|Public[[:space:]]*[Kk]ey)/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' <<<"$out"
  fi
}

gen_reality_keypair() {
  [[ -x $XRAY_BIN ]] || {
    c_danger "需要先安装 Xray-core 主程序才能生成 REALITY x25519 密钥对！"
    return 1
  }
  local out priv pub
  out=$("$XRAY_BIN" x25519 2>/dev/null || true)
  priv=$(_parse_x25519_field "$out" priv)
  pub=$(_parse_x25519_field "$out" pub)
  [[ -n $priv && -n $pub ]] || {
    c_danger "解析 xray x25519 输出失败：${out}"
    return 1
  }
  printf '%s\t%s' "$priv" "$pub"
}

derive_reality_pubkey() {
  local priv="$1" out=""
  [[ -n $priv && -x $XRAY_BIN ]] || return 1
  out=$("$XRAY_BIN" x25519 -i "$priv" 2>/dev/null || true)
  _parse_x25519_field "$out" pub
}

derive_vless_client_enc() {
  local dec="${1:-}"
  [[ -n $dec && $dec != "none" ]] || {
    printf 'none'
    return 0
  }
  [[ -x $XRAY_BIN ]] || return 1
  local IFS='.'
  local -a parts=()
  read -r -a parts <<<"$dec"
  local n=${#parts[@]}
  ((n >= 4)) || return 1

  local prefix="${parts[0]}" mode="${parts[1]}" sec="${parts[2]}" key="${parts[$((n - 1))]}"
  local rtt="0rtt"
  [[ $sec == "0s" ]] && rtt="1rtt"

  local mid="" i
  for ((i = 3; i < n - 1; i++)); do
    mid+=".${parts[$i]}"
  done

  local pub="" out=""
  if ((${#key} >= 70)); then
    out=$("$XRAY_BIN" mlkem768 -i "$key" 2>/dev/null || true)
    pub=$(awk -F':' '/Client/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' <<<"$out")
  else
    out=$("$XRAY_BIN" x25519 -i "$key" 2>/dev/null || true)
    pub=$(_parse_x25519_field "$out" pub)
  fi
  [[ -n $pub ]] || return 1
  printf '%s.%s.%s%s.%s' "$prefix" "$mode" "$rtt" "$mid" "$pub"
}

gen_vlessenc_server_dec() {
  local suite="${1:-mlkem768}" mode="${2:-native}" rtt_sec="${3:-600s}"
  [[ -x $XRAY_BIN ]] || {
    c_danger "需要先安装 Xray-core 主程序才能执行 xray vlessenc！"
    return 1
  }
  local out="" raw_dec=""
  if command -v timeout >/dev/null 2>&1; then
    out=$(timeout 3 "$XRAY_BIN" vlessenc </dev/null 2>/dev/null || true)
  else
    out=$("$XRAY_BIN" vlessenc </dev/null 2>/dev/null || true)
  fi
  if [[ $suite == mlkem768 ]]; then
    raw_dec=$(awk '/ML-KEM-768/{f=1} f && /"decryption"/{print; exit}' <<<"$out" | sed -E 's/.*"decryption"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')
  else
    raw_dec=$(awk '(/Authentication:.*X25519/ || /^[[:space:]]*X25519/) && !/ML-KEM/{f=1} f && /"decryption"/{print; exit}' <<<"$out" | sed -E 's/.*"decryption"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')
  fi

  # 若当前 xray vlessenc 格式与正则不匹配，回退使用 mlkem768 / x25519 构造标准串
  if [[ -z $raw_dec ]]; then
    local seed=""
    if [[ $suite == mlkem768 ]]; then
      seed=$("$XRAY_BIN" mlkem768 2>/dev/null | awk -F':' '/Seed/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
    else
      seed=$(_parse_x25519_field "$("$XRAY_BIN" x25519 2>/dev/null || true)" priv)
    fi
    [[ -n $seed ]] || return 1
    raw_dec="mlkem768x25519plus.${mode}.${rtt_sec}.${seed}"
  else
    local IFS='.'
    local -a parts=()
    read -r -a parts <<<"$raw_dec"
    if ((${#parts[@]} >= 4)); then
      parts[1]="$mode"
      [[ -n $rtt_sec ]] && parts[2]="$rtt_sec"
      raw_dec=$(IFS='.'; printf '%s' "${parts[*]}")
    fi
  fi
  printf '%s' "$raw_dec"
}

# ───────── 三合一 TLS 证书管理 ─────────
cert_info_line() {
  local cert="$1"
  openssl x509 -in "$cert" -noout -enddate -subject 2>/dev/null | tr '\n' ' ' || true
}

verify_cert_pair() {
  local cert="$1" key="$2"
  [[ -r $cert && -r $key ]] || {
    c_danger "证书或私钥文件不存在或不可读。"
    return 1
  }
  openssl x509 -in "$cert" -noout >/dev/null 2>&1 || {
    c_danger "证书文件不是有效的 X.509 PEM 格式：${cert}"
    return 1
  }
  openssl pkey -in "$key" -noout >/dev/null 2>&1 || {
    c_danger "私钥文件无效或受密码保护：${key}"
    return 1
  }
  local pub_c pub_k
  pub_c=$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null | openssl sha256 2>/dev/null || true)
  pub_k=$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl sha256 2>/dev/null || true)
  if [[ -z $pub_c || $pub_c != "$pub_k" ]]; then
    c_danger "证书与私钥不匹配，请核对文件配对关系！"
    return 1
  fi
  return 0
}

is_self_signed_cert() {
  local cert="$1" subj iss
  [[ -r $cert ]] || return 1
  subj=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null || true)
  iss=$(openssl x509 -in "$cert" -noout -issuer 2>/dev/null || true)
  subj="${subj#subject=}"
  iss="${iss#issuer=}"
  [[ -n $subj && $subj == "$iss" ]]
}

list_managed_certs() {
  ensure_dirs
  local d found=0
  for d in "${CERT_DIR}"/*; do
    [[ -d $d && -f ${d}/fullchain.pem && -f ${d}/privkey.pem ]] || continue
    found=1
    local name exp issuer_type="CA/导入"
    name=$(basename "$d")
    exp=$(openssl x509 -in "${d}/fullchain.pem" -noout -enddate 2>/dev/null | sed 's/notAfter=//' || echo "未知")
    is_self_signed_cert "${d}/fullchain.pem" && issuer_type="自签"
    printf "  ${C}•${N} %-26s ${D}[%s] 到期: %s${N}\n" "$name" "$issuer_type" "$exp"
  done
  ((found)) || c_info "暂无面板托管证书（目录：${CERT_DIR}）"
}

issue_self_signed_cert() {
  ensure_dirs
  local cn=""
  ask_c "输入自签证书域名或服务器 IP（如 example.com）" || return 1
  cn="${REPLY//[[:space:]]/}"
  [[ -n $cn ]] || return 1

  local out_dir="${CERT_DIR}/${cn}"
  mkdir -p "$out_dir" && chmod 700 "$out_dir"
  local san="DNS:${cn}"
  [[ $cn =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || $cn == *:* ]] && san="IP:${cn}"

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

  c_info "正在生成 ECDSA P-256 十年期自签证书…"
  if openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 -keyout "${out_dir}/privkey.pem" -out "${out_dir}/fullchain.pem" \
    -config "$ext_cfg" >/dev/null 2>&1; then
    chmod 600 "${out_dir}/privkey.pem"
    chmod 644 "${out_dir}/fullchain.pem"
    c_tip "自签证书生成成功：${out_dir}"
    c_warn "自签证书无公共 CA 信任链，仅推荐用于 Hysteria2（客户端需开启 insecure=1）或内网测试。"
    SELECTED_CERT="${out_dir}/fullchain.pem"
    SELECTED_KEY="${out_dir}/privkey.pem"
    SELECTED_SNI="$cn"
    return 0
  fi
  c_danger "OpenSSL 自签证书生成失败！"
  return 1
}

ACME_BIN="/root/.acme.sh/acme.sh"

ensure_acme_sh() {
  [[ -x $ACME_BIN ]] && return 0
  c_info "正在安装 acme.sh 客户端…"
  local email=""
  ask "输入 ACME 注册邮箱（用于到期提醒）" "admin@example.com" || return 1
  email="$REPLY"
  local log="${RUN_TMP}/acme_install.log"
  if curl -fsSL https://get.acme.sh | sh -s email="$email" >"$log" 2>&1 && [[ -x $ACME_BIN ]]; then
    "$ACME_BIN" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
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
  ensure_acme_sh || return 1

  while true; do
    ask_c "输入已解析到本机的域名（如 node.example.com，输入 0 返回）" || return 1
    dom=$(sanitize_domain "$REPLY") && break
    c_warn "域名格式无效（不可填写纯 IP），请重试。"
  done

  echo
  printf "  ${C}[1]${N} HTTP-01 Standalone（需临时占用 TCP 80 端口，自动签发）\n"
  printf "  ${C}[2]${N} DNS-01 API（支持 Cloudflare / 通用 DNS API，无需 80 端口）\n"
  printf "  ${D}[0] 返回${N}\n"
  prompt_key || return 1
  local mode="$REPLY"
  local out_dir="${CERT_DIR}/${dom}"
  local rc=0

  case "$mode" in
    1)
      c_important "HTTP-01 Standalone 模式要求公网 TCP 80 端口可直达本机，且未被 Nginx/Caddy 占用。"
      if port_in_use_tcp 80; then
        c_danger "检测到本机 TCP 80 端口已被占用，请先停止占用服务或改用 DNS-01 模式！"
        return 1
      fi
      if ! command -v socat >/dev/null 2>&1; then
        c_info "正在安装 HTTP-01 所需组件 socat…"
        if [[ $OS_TYPE == alpine ]]; then
          apk add --no-cache socat >/dev/null 2>&1 || true
        else
          (DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat >/dev/null 2>&1 \
            || (DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 \
              && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat >/dev/null 2>&1)) || true
        fi
        command -v socat >/dev/null 2>&1 || {
          c_danger "socat 安装失败，无法启动 HTTP-01 临时监听！"
          return 1
        }
      fi
      c_info "正在向 Let's Encrypt 申请 ${dom} 证书…"
      "$ACME_BIN" --issue -d "$dom" --standalone --keylength ec-256 || rc=$?
      if ((rc == 2)); then
        c_info "${dom} 证书已存在且仍在有效期内，直接同步安装。"
      elif ((rc != 0)); then
        c_danger "ACME HTTP-01 证书申请失败（若为非 80 端口映射的 NAT 机请改用 DNS-01 模式）。"
        return 1
      fi
      ;;
    2)
      local dns_plugin="" env_k=""
      printf "  ${C}[1]${N} Cloudflare (CF_Token)   ${C}[2]${N} 自定义 acme.sh DNS 插件\n"
      prompt_key || return 1
      if [[ $REPLY == 1 ]]; then
        dns_plugin="dns_cf"
        ask_c "输入 Cloudflare API Token (Zone:DNS:Edit)" || return 1
        export CF_Token="$REPLY"
      else
        ask_c "输入 DNS 插件名称（如 dns_dp / dns_ali）" || return 1
        dns_plugin="$REPLY"
        ask_c "输入环境变量名（如 Ali_Key）" || return 1
        env_k="$REPLY"
        ask_c "输入 ${env_k} 值" || return 1
        export "${env_k}=${REPLY}"
        if confirm "是否需要设置第二个环境变量（如 Ali_Secret）？"; then
          ask_c "输入第二个环境变量名" || return 1
          env_k="$REPLY"
          ask_c "输入 ${env_k} 值" || return 1
          export "${env_k}=${REPLY}"
        fi
      fi
      c_info "正在通过 ${dns_plugin} 申请 ${dom} 证书…"
      "$ACME_BIN" --issue --dns "$dns_plugin" -d "$dom" --keylength ec-256 || rc=$?
      if ((rc == 2)); then
        c_info "${dom} 证书已存在且仍在有效期内，直接同步安装。"
      elif ((rc != 0)); then
        c_danger "ACME DNS-01 证书申请失败！"
        return 1
      fi
      ;;
    *) return 1 ;;
  esac

  local reload_cmd="systemctl restart xray >/dev/null 2>&1 || true"
  [[ $OS_TYPE == alpine ]] && reload_cmd="rc-service xray restart >/dev/null 2>&1 || true"

  mkdir -p "$out_dir" && chmod 700 "$out_dir"
  "$ACME_BIN" --install-cert -d "$dom" --ecc \
    --fullchain-file "${out_dir}/fullchain.pem" \
    --key-file "${out_dir}/privkey.pem" \
    --reloadcmd "$reload_cmd" || {
    c_danger "证书安装至 ${out_dir} 失败！"
    return 1
  }
  chmod 600 "${out_dir}/privkey.pem"
  chmod 644 "${out_dir}/fullchain.pem"
  c_tip "ACME 证书已签发并配置自动续期重载：${out_dir}"
  SELECTED_CERT="${out_dir}/fullchain.pem"
  SELECTED_KEY="${out_dir}/privkey.pem"
  SELECTED_SNI="$dom"
}

import_manual_cert() {
  local c_path="" k_path="" sni=""
  ask_c "输入完整证书文件路径 (fullchain.pem)" || return 1
  c_path="$REPLY"
  ask_c "输入私钥文件路径 (privkey.pem)" || return 1
  k_path="$REPLY"
  verify_cert_pair "$c_path" "$k_path" || return 1

  sni=$(openssl x509 -in "$c_path" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' | head -n 1 || true)
  ask "输入证书匹配域名 / SNI" "${sni:-example.com}" || return 1
  SELECTED_SNI="$REPLY"
  SELECTED_CERT="$c_path"
  SELECTED_KEY="$k_path"
  c_tip "外部证书校验通过！"
}

pick_or_create_cert() {
  SELECTED_CERT=""
  SELECTED_KEY=""
  SELECTED_SNI=""
  local certs=() d
  ensure_dirs
  for d in "${CERT_DIR}"/*; do
    [[ -d $d && -f ${d}/fullchain.pem && -f ${d}/privkey.pem ]] && certs+=("$d")
  done

  echo
  c_important "TLS / Hysteria2 / XHTTP(HTTP/3) 必须绑定有效的 X.509 证书与私钥。"
  if ((${#certs[@]} > 0)); then
    local i
    for ((i = 0; i < ${#certs[@]}; i++)); do
      printf "  ${C}[%d]${N} 使用已有托管证书：%s\n" $((i + 1)) "$(basename "${certs[$i]}")"
    done
  fi
  printf "  ${C}[A]${N} ACME 自动申请域名证书 (Let's Encrypt)\n"
  printf "  ${C}[S]${N} OpenSSL 一键生成自签证书 (测试 / Hysteria2)\n"
  printf "  ${C}[M]${N} 手动指定已有证书与私钥路径\n"
  printf "  ${D}[0] 取消${N}\n"
  ask_c "选择证书来源" || return 1

  case "$REPLY" in
    [Aa]) issue_acme_cert ;;
    [Ss]) issue_self_signed_cert ;;
    [Mm]) import_manual_cert ;;
    *)
      if [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= ${#certs[@]})); then
        d="${certs[$((REPLY - 1))]}"
        SELECTED_CERT="${d}/fullchain.pem"
        SELECTED_KEY="${d}/privkey.pem"
        SELECTED_SNI=$(basename "$d")
        verify_cert_pair "$SELECTED_CERT" "$SELECTED_KEY"
      else
        c_warn "无效选择。"
        return 1
      fi
      ;;
  esac
}

cert_manage_menu() {
  while true; do
    title "TLS 证书管理 (三合一)"
    list_managed_certs
    echo
    printf "  ${C}[1]${N} ACME 自动申请域名证书 (HTTP-01 / DNS-01)\n"
    printf "  ${C}[2]${N} OpenSSL 一键生成 ECDSA 自签证书\n"
    printf "  ${C}[3]${N} 校验外部证书路径\n"
    printf "  ${C}[4]${N} 立即手动续期全部 ACME 证书\n"
    printf "  ${R}[5]${N} 删除面板托管证书\n"
    printf "  ${D}[0] 返回主面板${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      1) issue_acme_cert || true; pause ;;
      2) issue_self_signed_cert || true; pause ;;
      3) import_manual_cert || true; pause ;;
      4)
        if [[ -x /root/.acme.sh/acme.sh ]]; then
          /root/.acme.sh/acme.sh --cron --home /root/.acme.sh || true
        else
          c_info "尚未安装 acme.sh。"
        fi
        pause
        ;;
      5)
        ask_c "输入要删除的托管证书名称（如 example.com）" || continue
        local target="${CERT_DIR}/$(basename "$REPLY")"
        if [[ -d $target ]]; then
          c_danger "删除前请确保没有任何入站节点仍引用 ${target}！"
          if confirm "确认删除 ${target}？"; then
            rm -rf -- "$target"
            c_tip "已删除托管证书。"
          fi
        else
          c_warn "未找到该证书目录。"
        fi
        pause
        ;;
    esac
  done
}

# ───────── 入站构造器与智能联动向导 ─────────
choose_port_and_tag() {
  local default_port="$1" default_tag="$2" proto_kind="$3" # tcp|udp|both
  while true; do
    ask_c "监听端口 (1-65535，0 取消)" "$default_port" || return 1
    if ! validate_port "$REPLY"; then
      c_warn "端口无效，请输入 1-65535 整数。"
      continue
    fi
    WIZ_PORT="$REPLY"
    local conflict=0
    if [[ $proto_kind == tcp || $proto_kind == both ]] && port_in_use_tcp "$WIZ_PORT"; then conflict=1; fi
    if [[ $proto_kind == udp || $proto_kind == both ]] && port_in_use_udp "$WIZ_PORT"; then conflict=1; fi
    if ((conflict)) || jq -e --argjson p "$WIZ_PORT" '.inbounds[]? | select(.port == $p)' "$XRAY_CONFIG" >/dev/null 2>&1; then
      c_warn "端口 ${WIZ_PORT} 当前已被系统监听或已在 config.json 中存在！"
      confirm "是否仍坚持使用端口 ${WIZ_PORT}？" || continue
    fi
    break
  done

  while true; do
    ask_c "节点标识 Tag（唯一名称，0 取消）" "${default_tag}-${WIZ_PORT}" || return 1
    local t="${REPLY//[[:space:]]/}"
    [[ -n $t ]] || continue
    if jq -e --arg t "$t" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" >/dev/null 2>&1; then
      c_warn "节点 Tag [${t}] 已存在，请更换唯一标识。"
      continue
    fi
    WIZ_TAG="$t"
    break
  done
}

wizard_vless_encryption() {
  local default_mode="$1"
  WIZ_VLESS_DEC="none"
  echo
  c_info "配置 VLESS Encryption（基于 xray vlessenc 原生后量子/X25519 流加密）："
  printf "  ${C}[1]${N} ML-KEM-768 + X25519 抗量子混合加密（推荐）\n"
  printf "  ${C}[2]${N} X25519 经典加密\n"
  ask_c "选择加密套件" "1" || return 1
  local suite="mlkem768"
  [[ $REPLY == 2 ]] && suite="x25519"

  printf "  ${C}[1]${N} native（原生握手，兼容 xtls-rprx-vision）\n"
  printf "  ${C}[2]${N} xorpub（混淆握手公钥）\n"
  printf "  ${C}[3]${N} random（全流随机化外观，抗特征识别）\n"
  ask_c "选择外观伪装模式" "$default_mode" || return 1
  local mode="native"
  case "$REPLY" in
    2) mode="xorpub" ;;
    3) mode="random" ;;
  esac

  WIZ_VLESS_DEC=$(gen_vlessenc_server_dec "$suite" "$mode" "600s") || return 1
  c_tip "已生成 VLESS Encryption 服务端密钥串 (${suite} / ${mode})。"
}

wizard_add_vless() {
  ensure_base_config
  local net="raw" sec="reality" flow="" listen_ip="0.0.0.0"

  ui_step 1 4 "选择传输方式 (Transport)"
  printf "  ${C}[1]${N} RAW (TCP 原生传输，配合 Vision 性能最佳)\n"
  printf "  ${C}[2]${N} XHTTP (SplitHTTP · 支持 HTTP/3 QUIC 与 CDN 穿透)\n"
  printf "  ${D}[0] 取消${N}\n"
  ask_c "选择传输方式" "1" || return 0
  [[ $REPLY == 2 ]] && net="xhttp"

  ui_step 2 4 "选择传输安全 (Security)"
  printf "  ${C}[1]${N} REALITY（无需域名与证书，抗主动探测，默认推荐）\n"
  printf "  ${C}[2]${N} TLS（需绑定域名证书，支持 XHTTP HTTP/3）\n"
  printf "  ${C}[3]${N} 无外层 TLS + VLESS Encryption（零证书后量子原生强加密）\n"
  printf "  ${D}[0] 取消${N}\n"
  ask_c "选择传输安全" "1" || return 0
  case "$REPLY" in
    1) sec="reality" ;;
    2) sec="tls" ;;
    3) sec="none" ;;
    *) return 0 ;;
  esac

  local use_vlessenc=0
  WIZ_VLESS_DEC="none"
  if [[ $sec == none ]]; then
    use_vlessenc=1
    wizard_vless_encryption "3" || return 0
  else
    echo
    if confirm "是否额外叠加 VLESS Encryption（后量子双重加密）？"; then
      use_vlessenc=1
      wizard_vless_encryption "1" || return 0
    fi
  fi

  local xhttp_mode="auto" xhttp_path="/$(gen_hex 6)" xhttp_host="" xhttp_h3=0
  local port_kind="tcp"
  if [[ $net == xhttp ]]; then
    echo
    c_info "配置 XHTTP 传输参数："
    printf "  ${C}[1]${N} auto（自动协商，推荐）  ${C}[2]${N} packet-up  ${C}[3]${N} stream-up  ${C}[4]${N} stream-one\n"
    ask_c "选择 XHTTP mode" "1" || return 0
    case "$REPLY" in
      2) xhttp_mode="packet-up" ;;
      3) xhttp_mode="stream-up" ;;
      4) xhttp_mode="stream-one" ;;
      *) xhttp_mode="auto" ;;
    esac
    ask "输入 XHTTP 路径 (path)" "$xhttp_path" || return 0
    xhttp_path="$REPLY"
    [[ $xhttp_path == /* ]] || xhttp_path="/${xhttp_path}"
    ask "输入伪装 Host（留空表示不强制）" "" || return 0
    xhttp_host="$REPLY"

    if [[ $sec == tls ]]; then
      echo
      if confirm_y "是否启用 XHTTP over HTTP/3 (QUIC/UDP，alpn=h3)？"; then
        xhttp_h3=1
        port_kind="udp"
      fi
    fi
  fi

  ui_step 3 4 "配置安全参数与端口"
  local r_target="www.microsoft.com:443" r_sni="www.microsoft.com" r_priv="" r_pub="" r_sid=""
  local cert_file="" key_file="" tls_sni=""

  if [[ $sec == reality ]]; then
    ask "输入 REALITY 回落目标 (target)" "$r_target" || return 0
    r_target="$REPLY"
    ask "输入 REALITY serverName (SNI)" "${r_target%%:*}" || return 0
    r_sni="$REPLY"
    local kp=""
    kp=$(gen_reality_keypair) || return 0
    r_priv="${kp%%$'\t'*}"
    r_pub="${kp##*$'\t'}"
    r_sid=$(gen_hex 8)
    c_tip "已自动生成 REALITY x25519 密钥对与 shortId (${r_sid})。"
  elif [[ $sec == tls ]]; then
    pick_or_create_cert || return 0
    cert_file="$SELECTED_CERT"
    key_file="$SELECTED_KEY"
    tls_sni="$SELECTED_SNI"
  fi

  if [[ $net == raw ]] && [[ $WIZ_VLESS_DEC == "none" || $WIZ_VLESS_DEC == *.native.* ]] && { [[ $sec == reality || $sec == tls || $WIZ_VLESS_DEC == *.native.* ]]; }; then
    if confirm_y "是否启用 XTLS 流控 (xtls-rprx-vision，推荐)？"; then
      flow="xtls-rprx-vision"
    fi
  fi

  local def_tag="vless-${net}-${sec}"
  ((xhttp_h3)) && def_tag="vless-xhttp-h3"
  [[ $sec == none ]] && def_tag="vless-${net}-enc"
  choose_port_and_tag "443" "$def_tag" "$port_kind" || return 0

  ui_step 4 4 "创建初始用户并写入 config.json"
  local uuid="" email="default"
  uuid=$(gen_uuid)
  ask "输入首个用户备注 (email)" "admin" || return 0
  email="${REPLY:-admin}"

  local inbound_json=""
  inbound_json=$(jq -n \
    --arg tag "$WIZ_TAG" \
    --arg listen "$listen_ip" \
    --argjson port "$WIZ_PORT" \
    --arg uuid "$uuid" \
    --arg flow "$flow" \
    --arg email "$email" \
    --arg dec "$WIZ_VLESS_DEC" \
    --arg net "$net" \
    --arg sec "$sec" \
    --arg x_mode "$xhttp_mode" \
    --arg x_path "$xhttp_path" \
    --arg x_host "$xhttp_host" \
    --argjson x_h3 "$xhttp_h3" \
    --arg r_target "$r_target" \
    --arg r_sni "$r_sni" \
    --arg r_priv "$r_priv" \
    --arg r_sid "$r_sid" \
    --arg cert "$cert_file" \
    --arg key "$key_file" \
    --arg t_sni "$tls_sni" \
    '
    {
      tag: $tag,
      listen: $listen,
      port: $port,
      protocol: "vless",
      settings: {
        clients: [
          ({id: $uuid, email: $email} + (if $flow != "" then {flow: $flow} else {} end))
        ],
        decryption: $dec
      },
      streamSettings: (
        {
          network: $net,
          security: $sec
        }
        + (if $net == "xhttp" then {
            xhttpSettings: (
              {mode: $x_mode, path: $x_path}
              + (if $x_host != "" then {host: $x_host} else {} end)
              + (if $x_h3 == 1 then {extra: {alpn: ["h3"]}} else {} end)
            )
          } else {} end)
        + (if $sec == "reality" then {
            realitySettings: {
              show: false,
              target: $r_target,
              xver: 0,
              serverNames: [$r_sni],
              privateKey: $r_priv,
              shortIds: [$r_sid]
            }
          } elif $sec == "tls" then {
            tlsSettings: (
              {
                certificates: [{certificateFile: $cert, keyFile: $key}],
                alpn: (if $x_h3 == 1 then ["h3"] else ["h2", "http/1.1"] end)
              }
              + (if $t_sni != "" then {serverName: $t_sni} else {} end)
            )
          } else {} end)
      ),
      sniffing: {
        enabled: true,
        destOverride: ["http", "tls", "quic"]
      }
    }
    ')

  local new_cfg
  new_cfg=$(jq --argjson inb "$inbound_json" '.inbounds = ((.inbounds // []) + [$inb])' "$XRAY_CONFIG")
  if commit_xray_config "$new_cfg"; then
    ((xhttp_h3)) && c_important "HTTP/3 基于 QUIC，请确保系统与云厂商安全组放行 UDP ${WIZ_PORT} 端口！" \
      || c_important "请确保系统与云厂商安全组放行 TCP ${WIZ_PORT} 端口。"
    echo
    print_inbound_links "$WIZ_TAG"
  fi
  pause
}

wizard_add_hysteria() {
  ensure_base_config
  ui_step 1 3 "绑定 Hysteria2 TLS 证书"
  c_important "Hysteria2 基于 QUIC + TLS (alpn=h3)，需绑定域名证书或自签证书。"
  pick_or_create_cert || return 0
  local cert_file="$SELECTED_CERT" key_file="$SELECTED_KEY" tls_sni="$SELECTED_SNI"

  ui_step 2 3 "配置监听端口与传输增强 (Salamander / Brutal)"
  choose_port_and_tag "443" "hy2" "udp" || return 0

  local obfs_pw="" cong="bbr" up_mbps="" down_mbps=""
  if confirm "是否启用 Salamander UDP 混淆（防止特征识别）？"; then
    ask "输入 Salamander 混淆密码（留空随机生成）" "$(gen_pass 16)" || return 0
    obfs_pw="$REPLY"
  fi
  echo
  printf "  ${C}[1]${N} bbr（自适应拥塞控制，推荐）   ${C}[2]${N} brutal（指定上下行带宽 Mbps）\n"
  ask_c "选择 QUIC 拥塞控制算法" "1" || return 0
  if [[ $REPLY == 2 ]]; then
    cong="brutal"
    ask "上行带宽 (例如 100mbps)" "100mbps" || return 0
    up_mbps="$REPLY"
    ask "下行带宽 (例如 500mbps)" "500mbps" || return 0
    down_mbps="$REPLY"
  fi

  ui_step 3 3 "创建首个 Hysteria2 凭据并写入 config.json"
  local auth_pw email="admin"
  ask "输入认证密码 (auth，留空自动生成强密码)" "$(gen_pass 24)" || return 0
  auth_pw="$REPLY"
  ask "输入用户备注 (email)" "admin" || return 0
  email="${REPLY:-admin}"

  local inbound_json=""
  inbound_json=$(jq -n \
    --arg tag "$WIZ_TAG" \
    --argjson port "$WIZ_PORT" \
    --arg auth "$auth_pw" \
    --arg email "$email" \
    --arg cert "$cert_file" \
    --arg key "$key_file" \
    --arg sni "$tls_sni" \
    --arg obfs "$obfs_pw" \
    --arg cong "$cong" \
    --arg up "$up_mbps" \
    --arg down "$down_mbps" \
    '
    {
      tag: $tag,
      listen: "0.0.0.0",
      port: $port,
      protocol: "hysteria",
      settings: {
        version: 2,
        users: [
          {auth: $auth, level: 0, email: $email}
        ]
      },
      streamSettings: (
        {
          network: "hysteria",
          security: "tls",
          tlsSettings: (
            {
              certificates: [{certificateFile: $cert, keyFile: $key}],
              alpn: ["h3"]
            } + (if $sni != "" then {serverName: $sni} else {} end)
          ),
          hysteriaSettings: {
            version: 2,
            auth: $auth
          }
        }
        + (if $obfs != "" or $cong == "brutal" then {
            finalmask: (
              (if $obfs != "" then {
                udp: [{type: "salamander", settings: {password: $obfs}}]
              } else {} end)
              + (if $cong == "brutal" then {
                quicParams: {congestion: "brutal", brutalUp: $up, brutalDown: $down}
              } else {} end)
            )
          } else {} end)
      )
    }
    ')

  local new_cfg
  new_cfg=$(jq --argjson inb "$inbound_json" '.inbounds = ((.inbounds // []) + [$inb])' "$XRAY_CONFIG")
  if commit_xray_config "$new_cfg"; then
    c_important "Hysteria2 基于 UDP QUIC，请确保系统与云厂商安全组放行 UDP ${WIZ_PORT} 端口！"
    echo
    print_inbound_links "$WIZ_TAG"
  fi
  pause
}

wizard_add_socks() {
  ensure_base_config
  ui_step 1 3 "配置 Socks5 监听地址与安全边界"
  printf "  ${C}[1]${N} 127.0.0.1（仅本机回环，安全推荐）\n"
  printf "  ${C}[2]${N} 0.0.0.0（公网监听，必须启用强密码鉴权）\n"
  ask_c "选择监听地址" "1" || return 0
  local listen_ip="127.0.0.1"
  [[ $REPLY == 2 ]] && listen_ip="0.0.0.0"

  local use_tls=0 cert_file="" key_file="" tls_sni=""
  if confirm "是否为 Socks5 启用外层 TLS 加密？（常规本地代理解除勾选即可）"; then
    use_tls=1
    pick_or_create_cert || return 0
    cert_file="$SELECTED_CERT"
    key_file="$SELECTED_KEY"
    tls_sni="$SELECTED_SNI"
  fi

  ui_step 2 3 "配置端口与 UDP 转发"
  choose_port_and_tag "1080" "socks" "both" || return 0
  local udp_on="true"
  confirm_y "是否开启 Socks5 UDP 转发？" || udp_on="false"

  ui_step 3 3 "配置账号密码鉴权"
  local auth_mode="password" s_user="" s_pass=""
  if [[ $listen_ip == "0.0.0.0" ]]; then
    c_important "公网监听 Socks5 强制建议配置账号密码，否则极易被扫描滥用成为开放代理！"
    if ! confirm_y "启用账号密码认证？"; then
      c_danger "高危操作：公网无密码 Socks5 将直接暴露服务器网络出口！"
      confirm "确认放弃认证并继续？（不推荐）" || return 0
      auth_mode="noauth"
    fi
  else
    confirm_y "是否为 Socks5 配置账号密码认证？" || auth_mode="noauth"
  fi

  if [[ $auth_mode == "password" ]]; then
    ask "输入用户名" "xmuser" || return 0
    s_user="${REPLY:-xmuser}"
    ask "输入密码" "$(gen_pass 16)" || return 0
    s_pass="$REPLY"
  fi

  local inbound_json=""
  inbound_json=$(jq -n \
    --arg tag "$WIZ_TAG" \
    --arg listen "$listen_ip" \
    --argjson port "$WIZ_PORT" \
    --arg auth "$auth_mode" \
    --arg user "$s_user" \
    --arg pass "$s_pass" \
    --argjson udp "$udp_on" \
    --argjson use_tls "$use_tls" \
    --arg cert "$cert_file" \
    --arg key "$key_file" \
    --arg sni "$tls_sni" \
    '
    {
      tag: $tag,
      listen: $listen,
      port: $port,
      protocol: "socks",
      settings: (
        {auth: $auth, udp: $udp}
        + (if $auth == "password" then {accounts: [{user: $user, pass: $pass}]} else {} end)
      ),
      streamSettings: (
        {network: "raw", security: (if $use_tls == 1 then "tls" else "none" end)}
        + (if $use_tls == 1 then {
            tlsSettings: (
              {certificates: [{certificateFile: $cert, keyFile: $key}]}
              + (if $sni != "" then {serverName: $sni} else {} end)
            )
          } else {} end)
      )
    }
    ')

  local new_cfg
  new_cfg=$(jq --argjson inb "$inbound_json" '.inbounds = ((.inbounds // []) + [$inb])' "$XRAY_CONFIG")
  if commit_xray_config "$new_cfg"; then
    [[ $listen_ip == "0.0.0.0" ]] && c_warn "已公网监听 Socks5 (${WIZ_PORT})，请确认防火墙与端口策略。"
    echo
    print_inbound_links "$WIZ_TAG"
  fi
  pause
}

# ───────── 分享链接与用户管理（纯文本，无二维码） ─────────
print_inbound_links() {
  local tag="$1" inb=""
  inb=$(jq -c --arg t "$tag" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" 2>/dev/null || true)
  [[ -n $inb ]] || {
    c_warn "未找到节点: ${tag}"
    return 1
  }

  local proto port listen net sec
  proto=$(jq -r '.protocol' <<<"$inb")
  port=$(jq -r '.port' <<<"$inb")
  listen=$(jq -r '.listen // "0.0.0.0"' <<<"$inb")

  local host=""
  if [[ $listen == "127.0.0.1" ]]; then
    host="127.0.0.1"
  else
    host=$(jq -r '.streamSettings.tlsSettings.serverName // empty' <<<"$inb")
    [[ -n $host ]] || host=$(detect_public_ip)
  fi

  printf "  ${B}节点分享链接 [${tag}]${N}\n"
  echo "  $RULE"

  case "$proto" in
    vless)
      net=$(jq -r '.streamSettings.network // "raw"' <<<"$inb")
      sec=$(jq -r '.streamSettings.security // "none"' <<<"$inb")
      local dec client_enc="none"
      dec=$(jq -r '.settings.decryption // "none"' <<<"$inb")
      if [[ $dec != "none" ]]; then
        client_enc=$(derive_vless_client_enc "$dec" 2>/dev/null || true)
        if [[ -z $client_enc ]]; then
          c_warn "无法从 decryption 推导客户端 encryption 串（请检查 Xray-core 版本）。"
          client_enc="DERIVE_FAILED"
        fi
      fi
      local enc_q
      enc_q=$(url_encode "$client_enc")

      local q_common="encryption=${enc_q}&security=${sec}&type=${net}"
      if [[ $sec == "reality" ]]; then
        local r_sni r_priv r_pub r_sid
        r_sni=$(jq -r '.streamSettings.realitySettings.serverNames[0] // ""' <<<"$inb")
        r_priv=$(jq -r '.streamSettings.realitySettings.privateKey // ""' <<<"$inb")
        r_sid=$(jq -r '.streamSettings.realitySettings.shortIds[0] // ""' <<<"$inb")
        r_pub=$(derive_reality_pubkey "$r_priv" 2>/dev/null || true)
        q_common+="&sni=$(url_encode "$r_sni")&fp=chrome&pbk=$(url_encode "$r_pub")&sid=$(url_encode "$r_sid")"
      elif [[ $sec == "tls" ]]; then
        local t_sni t_alpn
        t_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
        t_alpn=$(jq -r '(.streamSettings.tlsSettings.alpn // []) | join(",")' <<<"$inb")
        [[ -n $t_sni ]] && q_common+="&sni=$(url_encode "$t_sni")"
        [[ -n $t_alpn ]] && q_common+="&alpn=$(url_encode "$t_alpn")"
      fi

      if [[ $net == "xhttp" ]]; then
        local x_mode x_path x_host x_extra
        x_mode=$(jq -r '.streamSettings.xhttpSettings.mode // "auto"' <<<"$inb")
        x_path=$(jq -r '.streamSettings.xhttpSettings.path // "/"' <<<"$inb")
        x_host=$(jq -r '.streamSettings.xhttpSettings.host // ""' <<<"$inb")
        x_extra=$(jq -c '.streamSettings.xhttpSettings.extra // empty' <<<"$inb")
        q_common+="&mode=$(url_encode "$x_mode")&path=$(url_encode "$x_path")"
        [[ -n $x_host ]] && q_common+="&host=$(url_encode "$x_host")"
        [[ -n $x_extra ]] && q_common+="&extra=$(url_encode "$x_extra")"
      fi

      local uuid flow email q_user link
      while IFS=$'\x1f' read -r uuid flow email; do
        [[ -n $uuid ]] || continue
        q_user="$q_common"
        [[ -n $flow ]] && q_user+="&flow=$(url_encode "$flow")"
        link="vless://${uuid}@${host}:${port}?${q_user}#$(url_encode "${tag}-${email:-user}")"
        printf "  ${C}%s${N}\n  %s\n\n" "${email:-user}" "$link"
      done < <(jq -r '.settings.clients[]? | "\(.id)\u001f\(.flow // "")\u001f\(.email // "user")"' <<<"$inb")
      ;;

    hysteria)
      local h_sni h_obfs cert_path insecure_q=""
      h_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
      h_obfs=$(jq -r '.streamSettings.finalmask.udp[]? | select(.type=="salamander") | .settings.password // ""' <<<"$inb" | head -n 1)
      cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")
      is_self_signed_cert "$cert_path" && insecure_q="&insecure=1"
      local auth email link
      while IFS=$'\x1f' read -r auth email; do
        [[ -n $auth ]] || continue
        link="hy2://$(url_encode "$auth")@${host}:${port}?alpn=h3"
        [[ -n $h_sni ]] && link+="&sni=$(url_encode "$h_sni")"
        [[ -n $h_obfs ]] && link+="&obfs=salamander&obfs-password=$(url_encode "$h_obfs")"
        link+="${insecure_q}#$(url_encode "${tag}-${email:-user}")"
        printf "  ${C}%s${N}\n  %s\n\n" "${email:-user}" "$link"
      done < <(jq -r '.settings.users[]? | "\(.auth)\u001f\(.email // "user")"' <<<"$inb")
      ;;

    socks)
      local auth_m
      auth_m=$(jq -r '.settings.auth // "noauth"' <<<"$inb")
      if [[ $auth_m == "noauth" ]]; then
        printf "  %s\n\n" "socks://${host}:${port}#$(url_encode "$tag")"
      else
        local u p b64
        while IFS=$'\x1f' read -r u p; do
          [[ -n $u ]] || continue
          b64=$(printf '%s:%s' "$u" "$p" | base64 -w 0 2>/dev/null || printf '%s:%s' "$u" "$p" | base64 | tr -d '\n')
          printf "  ${C}%s${N}\n  socks://%s@%s:%s#%s\n\n" "$u" "$b64" "$host" "$port" "$(url_encode "${tag}-${u}")"
        done < <(jq -r '.settings.accounts[]? | "\(.user)\u001f\(.pass)"' <<<"$inb")
      fi
      ;;
  esac
}

manage_inbound_users() {
  local tag="$1" inb proto
  inb=$(jq -c --arg t "$tag" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" 2>/dev/null || true)
  [[ -n $inb ]] || return 1
  proto=$(jq -r '.protocol' <<<"$inb")

  while true; do
    inb=$(jq -c --arg t "$tag" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG")
    title "用户管理 [${tag} · ${proto^^}]"
    case "$proto" in
      vless)
        jq -r '.settings.clients | to_entries[]? | "  [\(.key + 1)] \(.value.email // "user")  (\(.value.id))"' <<<"$inb"
        ;;
      hysteria)
        jq -r '.settings.users | to_entries[]? | "  [\(.key + 1)] \(.value.email // "user")  (auth: \(.value.auth[0:6])...)"' <<<"$inb"
        ;;
      socks)
        if [[ $(jq -r '.settings.auth // "noauth"' <<<"$inb") == "noauth" ]]; then
          c_info "当前为无认证 (noauth) 模式，暂无账号列表。"
        else
          jq -r '.settings.accounts | to_entries[]? | "  [\(.key + 1)] \(.value.user)"' <<<"$inb"
        fi
        ;;
    esac
    echo
    printf "  ${C}[1]${N} 新增用户    ${R}[2]${N} 删除用户    ${C}[3]${N} 查看分享链接    ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      1)
        local new_cfg=""
        case "$proto" in
          vless)
            local u em flow
            u=$(gen_uuid)
            ask_c "输入新用户备注 (email)" "user-$((RANDOM % 900 + 100))" || continue
            em="$REPLY"
            flow=$(jq -r '.settings.clients[0].flow // ""' <<<"$inb")
            new_cfg=$(jq --arg t "$tag" --arg id "$u" --arg em "$em" --arg fl "$flow" '
              .inbounds |= map(if .tag == $t then
                .settings.clients += [({id: $id, email: $em} + (if $fl != "" then {flow: $fl} else {} end))]
              else . end)
            ' "$XRAY_CONFIG")
            ;;
          hysteria)
            local pw em
            ask "输入新用户 auth 密码" "$(gen_pass 24)" || continue
            pw="$REPLY"
            ask_c "输入新用户备注 (email)" "user-$((RANDOM % 900 + 100))" || continue
            em="$REPLY"
            new_cfg=$(jq --arg t "$tag" --arg pw "$pw" --arg em "$em" '
              .inbounds |= map(if .tag == $t then
                .settings.users += [{auth: $pw, level: 0, email: $em}]
              else . end)
            ' "$XRAY_CONFIG")
            ;;
          socks)
            local su sp
            ask_c "输入新用户名" || continue
            su="$REPLY"
            ask "输入密码" "$(gen_pass 16)" || continue
            sp="$REPLY"
            new_cfg=$(jq --arg t "$tag" --arg u "$su" --arg p "$sp" '
              .inbounds |= map(if .tag == $t then
                .settings.auth = "password" | .settings.accounts = ((.settings.accounts // []) + [{user: $u, pass: $p}])
              else . end)
            ' "$XRAY_CONFIG")
            ;;
        esac
        [[ -n $new_cfg ]] && commit_xray_config "$new_cfg" || true
        pause
        ;;
      2)
        ask_c "输入要删除的用户序号 (1..N)" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] || { c_warn "无效序号"; pause; continue; }
        local idx=$((REPLY - 1)) new_cfg=""
        case "$proto" in
          vless)
            (( $(jq '.settings.clients | length' <<<"$inb") <= 1 )) && { c_warn "至少需保留 1 个用户！"; pause; continue; }
            new_cfg=$(jq --arg t "$tag" --argjson i "$idx" '.inbounds |= map(if .tag == $t then .settings.clients |= del(.[$i]) else . end)' "$XRAY_CONFIG")
            ;;
          hysteria)
            (( $(jq '.settings.users | length' <<<"$inb") <= 1 )) && { c_warn "至少需保留 1 个用户！"; pause; continue; }
            new_cfg=$(jq --arg t "$tag" --argjson i "$idx" '.inbounds |= map(if .tag == $t then .settings.users |= del(.[$i]) else . end)' "$XRAY_CONFIG")
            ;;
          socks)
            (( $(jq '(.settings.accounts // []) | length' <<<"$inb") <= 1 )) && { c_warn "至少需保留 1 个账号！"; pause; continue; }
            new_cfg=$(jq --arg t "$tag" --argjson i "$idx" '.inbounds |= map(if .tag == $t then .settings.accounts |= del(.[$i]) else . end)' "$XRAY_CONFIG")
            ;;
        esac
        [[ -n $new_cfg ]] && commit_xray_config "$new_cfg" || true
        pause
        ;;
      3)
        title "分享链接 [${tag}]"
        print_inbound_links "$tag"
        pause
        ;;
    esac
  done
}

inbounds_menu() {
  ensure_base_config
  while true; do
    title "入站节点管理 (config.json)"
    local cnt
    cnt=$(inbound_count)
    if ((cnt == 0)); then
      c_info "当前尚未配置任何入站节点。"
    else
      jq -r '.inbounds | to_entries[] |
        "  [\(.key + 1)] \(.value.tag) · \(.value.protocol | ascii_upcase) · \(.value.listen // "0.0.0.0"):\(.value.port) · \(.value.streamSettings.network // "raw")/\(.value.streamSettings.security // "none")"
      ' "$XRAY_CONFIG" 2>/dev/null
    fi
    echo
    printf "  ${C}[A]${N} 新增 VLESS 节点    ${C}[H]${N} 新增 Hysteria2 节点    ${C}[S]${N} 新增 Socks5 节点\n"
    printf "  ${C}[U]${N} 管理用户与链接     ${R}[D]${N} 删除入站节点           ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      [Aa]) wizard_add_vless ;;
      [Hh]) wizard_add_hysteria ;;
      [Ss]) wizard_add_socks ;;
      [Uu])
        ((cnt == 0)) && { c_warn "暂无节点。"; pause; continue; }
        ask_c "输入节点序号 (1-${cnt})" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= cnt)) || { c_warn "无效序号"; pause; continue; }
        local t
        t=$(jq -r --argjson i $((REPLY - 1)) '.inbounds[$i].tag' "$XRAY_CONFIG")
        manage_inbound_users "$t"
        ;;
      [Dd])
        ((cnt == 0)) && { c_warn "暂无节点。"; pause; continue; }
        ask_c "输入要删除的节点序号 (1-${cnt})" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= cnt)) || { c_warn "无效序号"; pause; continue; }
        local idx=$((REPLY - 1)) t
        t=$(jq -r --argjson i "$idx" '.inbounds[$i].tag' "$XRAY_CONFIG")
        c_danger "删除节点 [${t}] 将立即断开该端口上的全部客户端连接！"
        if confirm "确认删除节点 [${t}]？"; then
          local new_cfg
          new_cfg=$(jq --argjson i "$idx" 'del(.inbounds[$i])' "$XRAY_CONFIG")
          commit_xray_config "$new_cfg" || true
          pause
        fi
        ;;
    esac
  done
}

share_center_menu() {
  ensure_base_config
  title "用户与分享导出"
  local cnt
  cnt=$(inbound_count)
  if ((cnt == 0)); then
    c_info "暂无入站节点，请先在 [1] 入站节点管理 中添加。"
    pause
    return 0
  fi
  local tags=() i
  mapfile -t tags < <(jq -r '.inbounds[].tag' "$XRAY_CONFIG")
  for ((i = 0; i < ${#tags[@]}; i++)); do
    printf "  ${C}[%d]${N} %s\n" $((i + 1)) "${tags[$i]}"
  done
  printf "  ${C}[A]${N} 全部导出    ${D}[0] 返回${N}\n"
  ask_c "选择要导出分享链接的节点" "A" || return 0
  echo
  if [[ $REPLY =~ ^[Aa]$ ]]; then
    for i in "${tags[@]}"; do
      print_inbound_links "$i"
    done
  elif [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= ${#tags[@]})); then
    print_inbound_links "${tags[$((REPLY - 1))]}"
  else
    c_warn "无效选择。"
  fi
  pause
}

# ───────── 服务控制、日志、基础设置、回滚与卸载 ─────────
service_menu() {
  while true; do
    title "服务控制与运行状态"
    ui_kv "运行状态" "$(fmt_status)"
    ui_kv "开机自启" "$(svc_ctl is-enabled && echo "开启" || echo "关闭")"
    ui_kv "主程序" "$XRAY_BIN"
    ui_kv "配置文件" "$XRAY_CONFIG"
    echo
    printf "  ${C}[1]${N} 启动服务   ${C}[2]${N} 停止服务   ${C}[3]${N} 重启服务\n"
    printf "  ${C}[4]${N} 切换开机自启   ${C}[5]${N} 校验 config.json   ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      1) [[ -x $XRAY_BIN ]] || { c_danger "未安装 Xray-core"; pause; continue; }
         svc_ctl start && c_tip "服务已启动" || c_danger "启动失败，请检查日志"; pause ;;
      2) svc_ctl stop && c_info "服务已停止" || c_warn "停止服务失败"; pause ;;
      3) [[ -x $XRAY_BIN ]] || { c_danger "未安装 Xray-core"; pause; continue; }
         svc_ctl restart && c_tip "服务已重启" || c_danger "重启失败，请检查日志"; pause ;;
      4)
        if svc_ctl is-enabled; then
          svc_ctl disable && c_info "已关闭开机自启"
        else
          svc_ctl enable && c_tip "已开启开机自启"
        fi
        pause
        ;;
      5)
        if [[ -x $XRAY_BIN && -f $XRAY_CONFIG ]]; then
          "$XRAY_BIN" run -test -c "$XRAY_CONFIG" && c_tip "config.json 校验通过！" || c_danger "配置校验存在错误！"
        else
          c_warn "缺少 Xray 主程序或 config.json。"
        fi
        pause
        ;;
    esac
  done
}

view_logs() {
  title "运行日志排查"
  printf "  ${C}[1]${N} 实时跟踪 error.log   ${C}[2]${N} 查看最近 60 条系统服务日志   ${D}[0] 返回${N}\n"
  prompt_key || return 0
  case "$REPLY" in
    1)
      [[ -f $ERROR_LOG ]] || { c_info "暂无 error.log 记录。"; pause; return 0; }
      c_info "按 Ctrl+C 结束跟踪…"
      trap ':' INT
      tail -n 40 -f "$ERROR_LOG" || true
      trap 'cleanup_runtime; exit 130' INT
      ;;
    2)
      if [[ $OS_TYPE == alpine ]]; then
        tail -n 60 "$ERROR_LOG" 2>/dev/null || c_info "暂无日志"
      else
        journalctl -u xray -n 60 --no-pager 2>/dev/null || tail -n 60 "$ERROR_LOG" 2>/dev/null || c_info "暂无日志"
      fi
      pause
      ;;
  esac
}

base_settings_menu() {
  ensure_base_config
  while true; do
    local lvl
    lvl=$(jq -r '.log.loglevel // "warning"' "$XRAY_CONFIG")
    title "基础设置 (日志级别与出站结构)"
    ui_kv "日志级别" "$lvl" "$C"
    ui_kv "出站策略" "极简纯转发 (direct: freedom · blocked: blackhole)"
    echo
    printf "  ${C}[1]${N} 调整日志级别 (debug / info / warning / error / none)\n"
    printf "  ${C}[2]${N} 查看原始 config.json\n"
    printf "  ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      1)
        ask_c "输入日志级别" "$lvl" || continue
        case "$REPLY" in
          debug | info | warning | error | none)
            local new_cfg
            new_cfg=$(jq --arg l "$REPLY" '.log.loglevel = $l' "$XRAY_CONFIG")
            commit_xray_config "$new_cfg" || true
            ;;
          *) c_warn "无效级别，仅支持 debug/info/warning/error/none。" ;;
        esac
        pause
        ;;
      2)
        clr
        cat "$XRAY_CONFIG"
        pause
        ;;
    esac
  done
}

backup_manage_menu() {
  ensure_dirs
  while true; do
    title "配置快照备份与回滚"
    local files=() i
    mapfile -t files < <(ls -1t "${BACKUP_DIR}"/config_*.json 2>/dev/null || true)
    if ((${#files[@]} == 0)); then
      c_info "暂无配置快照。"
    else
      for ((i = 0; i < ${#files[@]}; i++)); do
        printf "  ${C}[%d]${N} %s\n" $((i + 1)) "$(basename "${files[$i]}")"
      done
    fi
    echo
    printf "  ${C}[B]${N} 立即创建手动快照   ${C}[R]${N} 回滚至指定快照   ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      [Bb]) backup_config_snapshot "manual" && c_tip "已创建手动快照。"; pause ;;
      [Rr])
        ((${#files[@]} == 0)) && { c_warn "无可用快照。"; pause; continue; }
        ask_c "输入要恢复的快照序号 (1-${#files[@]})" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= ${#files[@]})) || { c_warn "无效序号"; pause; continue; }
        local pick="${files[$((REPLY - 1))]}"
        if confirm "确认回滚到 $(basename "$pick")？"; then
          commit_xray_config "$(cat "$pick")" || true
          pause
        fi
        ;;
    esac
  done
}

core_deploy_menu() {
  while true; do
    title "Xray-core 部署、升级与 GeoData"
    ui_kv "核心版本" "$(get_local_version)" "$C"
    ui_kv "安装路径" "$XRAY_BIN"
    ui_kv "资源目录" "$XRAY_SHARE"
    echo
    printf "  ${C}[1]${N} 安装 / 平滑升级 Xray-core 最新版\n"
    printf "  ${C}[2]${N} 更新 geoip.dat 与 geosite.dat\n"
    printf "  ${C}[3]${N} 配置临时 GitHub 加速代理 (GH_PROXY)\n"
    printf "  ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      1) deploy_or_upgrade_xray ;;
      2) update_geodata ;;
      3)
        ask "输入 GH_PROXY 地址（留空取消加速）" "${GH_PROXY:-}" || continue
        GH_PROXY=$(normalize_gh_proxy "$REPLY")
        c_info "当前 GH_PROXY: ${GH_PROXY:-未启用}"
        pause
        ;;
    esac
  done
}

uninstall_xray() {
  title "${R}卸载 Xray-core 与清理${N}"
  c_danger "此操作将停止并删除 Xray-core 服务、主程序 (${XRAY_BIN}) 与快捷命令 (${SCRIPT_LINK})！"
  ui_kv "主程序" "$XRAY_BIN"
  ui_kv "配置目录" "$XRAY_ETC"
  ui_kv "服务单元" "${SERVICE_PATH:-未识别}"
  ui_kv "快捷命令" "$SCRIPT_LINK"
  echo
  confirm "确认彻底卸载 Xray-core？" || return 0

  svc_ctl stop || true
  svc_ctl disable || true
  if [[ $OS_TYPE == alpine ]]; then
    rm -f "$SERVICE_PATH" /etc/logrotate.d/xray
  else
    rm -f "$SERVICE_PATH"
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl reset-failed xray >/dev/null 2>&1 || true
  fi
  rm -f "$XRAY_BIN" "${XRAY_BIN}.new" "$SCRIPT_LINK"
  rm -rf "$XRAY_SHARE" "$LOG_DIR"

  if [[ -d $XRAY_ETC ]] && confirm "是否同时删除配置目录与 TLS 证书 (${XRAY_ETC})？"; then
    rm -rf "$XRAY_ETC"
    c_tip "已彻底卸载并清理全部配置与证书。"
  else
    c_tip "已卸载程序，配置与证书保留于: ${XRAY_ETC}"
  fi
  exit 0
}

# ───────── 主面板与入口 ─────────
header() {
  ui_refresh
  clr
  local ver st_plain v_lbl="" shortcut_tag="" auto_lbl="关闭" inb_lbl
  ver=$(get_local_version)
  svc_ctl is-enabled && auto_lbl="开启"
  inb_lbl=$(inbound_summary_str)

  if svc_ctl is-active; then
    st_plain="● 运行中"
  elif [[ -f $SERVICE_PATH && -x $XRAY_BIN ]]; then
    st_plain="○ 已停止"
  elif [[ -x $XRAY_BIN ]]; then
    st_plain="○ 未注册服务"
  else
    st_plain="○ 未安装"
  fi
  [[ ! $ver =~ ^(未安装|未知)$ ]] && v_lbl="v${ver}"
  [[ -x $SCRIPT_LINK ]] && shortcut_tag="xm"

  _str_width "$st_plain"
  local st_w="$_W"
  local title_len=$((14 + st_w + (${#v_lbl} > 0 ? ${#v_lbl} + 2 : 0) + (${#shortcut_tag} > 0 ? ${#shortcut_tag} + 3 : 0)))
  local fill=$((UI_W - title_len))
  ((fill < 2)) && fill=2

  printf "${C}╭─${N} ${B}Xray-core${N}  %s" "$(fmt_status)"
  [[ -n $v_lbl ]] && printf "  ${D}%s${N}" "$v_lbl"
  [[ -n $shortcut_tag ]] && printf " ${D}· %s${N}" "$shortcut_tag"
  printf " ${C}%s${N}\n" "$(_repeat_ch '─' "$fill")"
  printf "${C}│${N}  ${D}%s · 入站 %s · 自启 %s${N}\n" "${OS_SHORT:-$OS_NAME}" "$inb_lbl" "$auto_lbl"
  printf "${C}╰%s${N}\n\n" "$(_repeat_ch '─' $((UI_W - 1)))"
}

title() {
  header
  printf "  ${C}▸${N} ${B}%s${N}\n\n" "$1"
}

bye() {
  clr
  c_info "$1"
  exit 0
}

main() {
  [[ -t 0 ]] || {
    c_danger "请勿通过管道直接执行，请使用 bash <(curl -fsSL ...) 运行"
    exit 1
  }
  if (($# > 0)); then
    c_tip "本面板为纯交互式工具（无需 CLI 参数），即将进入主面板…"
    sleep_frac 0.8
  fi

  init_runtime
  check_root
  check_os
  acquire_lock
  ensure_deps || exit 1
  setup_shortcut
  ensure_base_config

  local toast_fn="" toast_msg=""
  while true; do
    header
    printf "  "
    pad_print "节点与安全" 28 "$D" "$N"
    printf "${D}%s${N}\n" "核心与运维"
    printf "    ${C}[1]${N}  "; pad_print "入站节点管理" 23; printf "${C}[5]${N}  服务控制与状态\n"
    printf "    ${C}[2]${N}  "; pad_print "用户与分享导出" 23; printf "${C}[6]${N}  运行日志排查\n"
    printf "    ${C}[3]${N}  "; pad_print "TLS 证书管理" 23; printf "${C}[7]${N}  安装 / 升级 / Geo\n"
    printf "    ${C}[4]${N}  "; pad_print "基础设置" 23; printf "${C}[8]${N}  备份与回滚\n"
    printf "    ${R}[9]${N}  "; pad_print "彻底卸载" 23; printf "${D}[0]  退出面板${N}\n"
    echo
    printf "  %s\n" "$RULE"
    printf "  ${D}单键直达 · 按 [0/q/Esc] 退出${N}\n"
    show_toast "$toast_fn" "$toast_msg"
    toast_fn=""
    toast_msg=""

    prompt_key || bye "已退出 Xray-core 管理面板"
    case "$REPLY" in
      "" | ENTER) continue ;;
      0 | q | Q | ESC)
        if [[ -x $SCRIPT_LINK ]]; then
          bye "已退出 Xray-core 管理面板（输入 xm 可再次打开）"
        else
          bye "已退出 Xray-core 管理面板"
        fi
        ;;
      1) inbounds_menu ;;
      2) share_center_menu ;;
      3) cert_manage_menu ;;
      4) base_settings_menu ;;
      5) service_menu ;;
      6) view_logs ;;
      7) core_deploy_menu ;;
      8) backup_manage_menu ;;
      9) uninstall_xray ;;
      *)
        toast_fn=c_danger
        toast_msg="无效按键，请按 0-9"
        ;;
    esac
  done
}

if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
