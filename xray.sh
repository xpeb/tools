#!/usr/bin/env bash
# Xray-core 极简交互式运维面板 (Debian / Ubuntu systemd · Alpine OpenRC)
# 支持入站: Socks5 / VLESS / Hysteria2
# 支持传输: RAW / XHTTP(HTTP/3) / Hysteria(QUIC)
# 支持安全: REALITY / TLS / VLESS Encryption (ML-KEM-768 & X25519)
# 快捷命令: /usr/local/bin/xm（不占用 /usr/local/bin/xray）

umask 077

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
ACME_BIN="/root/.acme.sh/acme.sh"

XRAY_BIN="/usr/local/bin/xray"
XRAY_ETC="/usr/local/etc/xray"
XRAY_CONFIG="${XRAY_ETC}/config.json"
XRAY_SHARE="/usr/local/share/xray"
CERT_DIR="${XRAY_ETC}/certs"
BACKUP_DIR="${XRAY_ETC}/backups"
LOG_DIR="/var/log/xray"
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

# ───────── 极简无边框 UI 与纯前缀 GitHub Callouts ─────────
B=$'\e[1m' D=$'\e[2m'
C=$'\e[36m' G=$'\e[32m' M=$'\e[35m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'
RL_B=$'\001\e[1m\002' RL_D=$'\001\e[2m\002' RL_N=$'\001\e[0m\002'
UI_W=60
RULE=""

# GitHub Callouts: NOTE / TIP / IMPORTANT / WARNING / CAUTION
c_info()      { printf "  ${C}[信息]${N} %s\n" "$*"; }
c_tip()       { printf "  ${G}[提示]${N} %s\n" "$*"; }
c_important() { printf "  ${M}[重要]${N} %s\n" "$*"; }
c_warn()      { printf "  ${Y}[警告]${N} %s\n" "$*"; }
c_danger()    { printf "  ${R}[危险]${N} %s\n" "$*" >&2; }

clr() { clear 2>/dev/null || printf '\033[H\033[2J'; }
sleep_frac() { sleep "$1" 2>/dev/null || sleep 1; }

_repeat_ch() {
  local out=""
  (($2 <= 0)) && return 0
  printf -v out '%*s' "$2" ''
  printf '%s' "${out// /$1}"
}

ui_refresh() {
  local cols=""
  [[ -t 1 ]] && cols=$(stty size 2>/dev/null | awk '{print $2}') || true
  [[ $cols =~ ^[0-9]+$ ]] || cols=${COLUMNS:-60}
  ((cols < 56)) && cols=56
  ((cols > 72)) && cols=72
  UI_W=$cols
  RULE="${D}$(_repeat_ch '─' $((UI_W - 4)))${N}"
}

ui_kv() {
  printf "  ${D}%-12s${N} %s%s${N}\n" "$1" "${3:-}" "$2"
}

show_toast() {
  [[ -n ${2:-} ]] || return 0
  echo
  "$1" "$2"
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
      confirm "是否强制替换为本面板快捷命令 xm？" || return 0
    fi
    if [[ -L $SCRIPT_LINK ]] || [[ ! -x $SCRIPT_LINK ]] || ! cmp -s "$self" "$SCRIPT_LINK" 2>/dev/null; then
      local existed=0
      [[ -e $SCRIPT_LINK || -L $SCRIPT_LINK ]] && existed=1
      mkdir -p /usr/local/bin
      rm -f "$SCRIPT_LINK" 2>/dev/null || true
      if install -m 755 "$self" "$SCRIPT_LINK" 2>/dev/null; then
        ((existed)) && c_info "已同步更新快捷命令 xm" || c_tip "已注册快捷命令 ${SCRIPT_LINK}（主程序仍保留 ${XRAY_BIN}）"
        sleep_frac 0.5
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
        c_warn "快捷命令下载失败，可稍后手动保存至 ${SCRIPT_LINK}"
      fi
      sleep_frac 0.5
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

port_in_use_tcp() { ss -ltnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${1}$"; }
port_in_use_udp() { ss -lunH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${1}$"; }

sanitize_domain() {
  local d="${1//[[:space:]]/}"
  d="${d,,}"
  d="${d#http://}"
  d="${d#https://}"
  d="${d%%/*}"
  d="${d%%:*}"
  d="${d%.}"
  [[ -n $d && $d == *.* ]] || return 1
  [[ $d =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && return 1
  [[ ${d##*.} =~ ^[0-9]+$ ]] && return 1
  if ((${#d} <= 253)) && [[ $d =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] && [[ $d != *..* && $d != *.-* && $d != *-.* ]]; then
    echo "$d"
    return 0
  fi
  return 1
}

url_encode() { jq -rn --arg v "${1:-}" '$v | @uri'; }

detect_public_ip() {
  local ip="" url
  for url in "https://api.ipify.org" "https://icanhazip.com" "https://ifconfig.me/ip"; do
    ip=$(curl -4fsSL --connect-timeout 3 --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && { printf '%s' "$ip"; return 0; }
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
        rc-service xray stop >/dev/null 2>&1 || { rc-service xray status >/dev/null 2>&1; (($? == 3)); }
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
  touch "${ERROR_LOG}"
  chmod 600 "${ERROR_LOG}"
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
${ERROR_LOG} {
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
  [[ -x $XRAY_BIN ]] || { LOCAL_VER=""; echo "未安装"; return; }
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
  [[ $magic == $'\x7fELF' ]] || { c_danger "下载的文件不是有效的 Linux ELF 可执行程序"; return 1; }
  out=$("$bin" version 2>&1 || true)
  [[ $out == *"Xray"* ]] || { c_danger "Xray 二进制兼容性预检失败：${out}"; return 1; }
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
    *) c_danger "不支持的系统架构: $(uname -m)"; return 1 ;;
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

  local raw_url="https://github.com/${OFFICIAL_REPO}/releases/download/${LATEST_TAG}/${arch_zip}"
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
  local f base_u="https://github.com/${GEODATA_REPO}/releases/latest/download" ok_cnt=0
  for f in geoip.dat geosite.dat; do
    c_info "正在更新 ${f}…"
    local dl_ok=0 u
    for u in "${GH_PROXY}${base_u}/${f}" "${base_u}/${f}"; do
      [[ -n $u ]] || continue
      if curl -fsSL --connect-timeout 10 --max-time 120 -o "${RUN_TMP}/${f}" "$u" 2>/dev/null \
        && [[ -s ${RUN_TMP}/${f} ]]; then
        install -m 644 "${RUN_TMP}/${f}" "${XRAY_SHARE}/${f}.new" && mv -f "${XRAY_SHARE}/${f}.new" "${XRAY_SHARE}/${f}"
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

# ───────── 单一 config.json 引擎与快照备份 ─────────
ensure_base_config() {
  ensure_dirs
  if [[ ! -s $XRAY_CONFIG ]] || ! jq empty "$XRAY_CONFIG" >/dev/null 2>&1; then
    local tmp="${RUN_TMP}/base_config.json"
    cat <<'JSON' >"$tmp"
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [],
  "outbounds": [
    {
      "protocol": "freedom"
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
  install -m 600 "$XRAY_CONFIG" "${BACKUP_DIR}/config_${ts}_${label}.json"
  local files=() i
  mapfile -t files < <(ls -1t "${BACKUP_DIR}"/config_*.json 2>/dev/null || true)
  for ((i = 15; i < ${#files[@]}; i++)); do
    rm -f -- "${files[$i]}"
  done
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

# ───────── 密钥生成与单一 config.json 实时推导 ─────────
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
  [[ -x $XRAY_BIN ]] || { c_danger "需要先安装 Xray-core 主程序才能生成 REALITY x25519 密钥对！"; return 1; }
  local out priv pub
  out=$("$XRAY_BIN" x25519 2>/dev/null || true)
  priv=$(_parse_x25519_field "$out" priv)
  pub=$(_parse_x25519_field "$out" pub)
  [[ -n $priv && -n $pub ]] || { c_danger "解析 xray x25519 输出失败：${out}"; return 1; }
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
  [[ -n $dec && $dec != "none" ]] || { printf 'none'; return 0; }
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
  local suite="${1:-mlkem768}" mode="${2:-random}" rtt_sec="${3:-600s}"
  [[ -x $XRAY_BIN ]] || { c_danger "需要先安装 Xray-core 主程序才能执行 xray vlessenc！"; return 1; }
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
is_self_signed_cert() {
  local cert="$1" subj iss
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
  openssl x509 -in "$cert" -noout >/dev/null 2>&1 || { c_danger "证书文件不是有效的 X.509 PEM 格式：${cert}"; return 1; }
  openssl pkey -in "$key" -noout >/dev/null 2>&1 || { c_danger "私钥文件无效或受密码保护：${key}"; return 1; }
  local pub_c pub_k
  pub_c=$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null | openssl sha256 2>/dev/null || true)
  pub_k=$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl sha256 2>/dev/null || true)
  [[ -n $pub_c && $pub_c == "$pub_k" ]] || { c_danger "证书与私钥不匹配，请核对文件配对关系！"; return 1; }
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
    printf "  ${C}•${N} %-24s ${D}[%s] 到期: %s${N}\n" "$name" "$issuer_type" "$exp"
  done
  ((found)) || c_info "暂无面板托管证书（目录：${CERT_DIR}）"
}

issue_self_signed_cert() {
  ensure_dirs
  ask_c "输入自签证书域名或服务器 IP（如 example.com）" || return 1
  local cn="${REPLY//[[:space:]]/}"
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
    c_warn "自签证书无公共 CA 信任链，仅推荐用于 Hysteria2（客户端开启 insecure=1）或测试。"
    SELECTED_CERT="${out_dir}/fullchain.pem"
    SELECTED_KEY="${out_dir}/privkey.pem"
    SELECTED_SNI="$cn"
    return 0
  fi
  c_danger "OpenSSL 自签证书生成失败！"
  return 1
}

ensure_acme_sh() {
  [[ -x $ACME_BIN ]] && return 0
  c_info "正在安装 acme.sh 客户端…"
  local email="" log="${RUN_TMP}/acme_install.log"
  ask "输入 ACME 注册邮箱（用于到期提醒）" "admin@example.com" || return 1
  email="$REPLY"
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
  printf "  ${C}[1]${N} HTTP-01 Standalone（需公网 TCP 80 端口直达本机）\n"
  printf "  ${C}[2]${N} DNS-01 API（Cloudflare / 通用 DNS API，无需 80 端口）\n"
  printf "  ${D}[0] 返回${N}\n"
  prompt_key || return 1
  local mode="$REPLY" out_dir="${CERT_DIR}/${dom}" rc=0

  case "$mode" in
    1)
      c_important "HTTP-01 Standalone 模式要求公网 TCP 80 端口可直达本机，且未被占用。"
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
        command -v socat >/dev/null 2>&1 || { c_danger "socat 安装失败，无法启动 HTTP-01 临时监听！"; return 1; }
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
    --reloadcmd "$reload_cmd" || { c_danger "证书安装至 ${out_dir} 失败！"; return 1; }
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
  c_important "TLS / Hysteria2 / XHTTP(H3) 必须绑定有效证书与私钥。"
  local i
  for ((i = 0; i < ${#certs[@]}; i++)); do
    printf "  ${C}[%d]${N} 使用已有证书：%s\n" $((i + 1)) "$(basename "${certs[$i]}")"
  done
  printf "  ${C}[A]${N} ACME 自动申请域名证书 (Let's Encrypt)\n"
  printf "  ${C}[S]${N} OpenSSL 一键生成自签证书\n"
  printf "  ${C}[M]${N} 手动指定已有证书路径\n"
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
    title "证书管理"
    list_managed_certs
    echo
    printf "  ${C}[1]${N} ACME 申请   ${C}[2]${N} 自签证书   ${C}[3]${N} 校验导入\n"
    printf "  ${C}[4]${N} 全部续期    ${R}[5]${N} 删除证书   ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      1) issue_acme_cert || true; pause ;;
      2) issue_self_signed_cert || true; pause ;;
      3) import_manual_cert || true; pause ;;
      4)
        if [[ -x $ACME_BIN ]]; then
          "$ACME_BIN" --cron --home /root/.acme.sh || true
        else
          c_info "尚未安装 acme.sh。"
        fi
        pause
        ;;
      5)
        ask_c "输入要删除的托管证书名称（如 example.com）" || continue
        local target="${CERT_DIR}/$(basename "$REPLY")"
        if [[ -d $target ]]; then
          c_danger "删除前请确保没有入站节点仍引用 ${target}！"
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

# ───────── 最小化入站构造器（仅保留必要字段） ─────────
choose_port_auto_tag() {
  local default_port="$1" base_tag="$2" proto_kind="$3" # tcp|udp|both
  while true; do
    ask_c "监听端口 (1-65535，0 取消)" "$default_port" || return 1
    if ! validate_port "$REPLY"; then
      c_warn "端口无效，请输入 1-65535 整数。"
      continue
    fi
    WIZ_PORT="$REPLY"
    local conflict=0
    [[ $proto_kind == tcp || $proto_kind == both ]] && port_in_use_tcp "$WIZ_PORT" && conflict=1
    [[ $proto_kind == udp || $proto_kind == both ]] && port_in_use_udp "$WIZ_PORT" && conflict=1
    if ((conflict)) || jq -e --argjson p "$WIZ_PORT" '.inbounds[]? | select(.port == $p)' "$XRAY_CONFIG" >/dev/null 2>&1; then
      c_warn "端口 ${WIZ_PORT} 已被监听或已在 config.json 中存在！"
      confirm "仍坚持使用端口 ${WIZ_PORT}？" || continue
    fi
    break
  done

  WIZ_TAG="${base_tag}-${WIZ_PORT}"
  local n=2
  while jq -e --arg t "$WIZ_TAG" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" >/dev/null 2>&1; do
    WIZ_TAG="${base_tag}-${WIZ_PORT}-${n}"
    ((n++))
  done
}

build_vless_inbound_json() {
  local tag="$1" port="$2" uuid="$3" flow="$4" dec="$5" net="$6" sec="$7" \
        x_path="$8" x_h3="$9" r_target="${10}" r_sni="${11}" r_priv="${12}" r_sid="${13}" \
        cert="${14}" key="${15}" t_sni="${16}"
  jq -n \
    --arg tag "$tag" \
    --argjson port "$port" \
    --arg uuid "$uuid" \
    --arg flow "$flow" \
    --arg dec "$dec" \
    --arg net "$net" \
    --arg sec "$sec" \
    --arg x_path "$x_path" \
    --argjson x_h3 "$x_h3" \
    --arg r_target "$r_target" \
    --arg r_sni "$r_sni" \
    --arg r_priv "$r_priv" \
    --arg r_sid "$r_sid" \
    --arg cert "$cert" \
    --arg key "$key" \
    --arg t_sni "$t_sni" \
    '
    {
      tag: $tag,
      port: $port,
      protocol: "vless",
      settings: {
        clients: [({id: $uuid} + (if $flow != "" then {flow: $flow} else {} end))],
        decryption: $dec
      },
      streamSettings: (
        {network: $net, security: $sec}
        + (if $net == "xhttp" then {
            xhttpSettings: (
              {path: $x_path}
              + (if $x_h3 == 1 then {extra: {alpn: ["h3"]}} else {} end)
            )
          } else {} end)
        + (if $sec == "reality" then {
            realitySettings: {
              target: $r_target,
              serverNames: [$r_sni],
              privateKey: $r_priv,
              shortIds: [$r_sid]
            }
          } elif $sec == "tls" then {
            tlsSettings: (
              {certificates: [{certificateFile: $cert, keyFile: $key}]}
              + (if $x_h3 == 1 then {alpn: ["h3"]} else {} end)
              + (if $t_sni != "" then {serverName: $t_sni} else {} end)
            )
          } else {} end)
      )
    }
    '
}

build_hysteria_inbound_json() {
  local tag="$1" port="$2" auth="$3" cert="$4" key="$5" sni="$6"
  jq -n \
    --arg tag "$tag" \
    --argjson port "$port" \
    --arg auth "$auth" \
    --arg cert "$cert" \
    --arg key "$key" \
    --arg sni "$sni" \
    '
    {
      tag: $tag,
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
    }
    '
}

build_socks_inbound_json() {
  local tag="$1" listen="$2" port="$3" auth="$4" user="$5" pass="$6"
  jq -n \
    --arg tag "$tag" \
    --arg listen "$listen" \
    --argjson port "$port" \
    --arg auth "$auth" \
    --arg user "$user" \
    --arg pass "$pass" \
    '
    {
      tag: $tag,
      listen: $listen,
      port: $port,
      protocol: "socks",
      settings: (
        {auth: $auth, udp: true}
        + (if $auth == "password" then {accounts: [{user: $user, pass: $pass}]} else {} end)
      )
    }
    '
}

wizard_add_preset() {
  ensure_base_config
  title "新增入站节点 (1-8 一步直达)"
  printf "  ${C}[1]${N} VLESS · RAW · REALITY          ${D}(免证书 · 默认 Vision)${N}\n"
  printf "  ${C}[2]${N} VLESS · RAW · TLS              ${D}(绑定域名证书 · Vision)${N}\n"
  printf "  ${C}[3]${N} VLESS · RAW · VLESS Encryption ${D}(免证书 · 后量子加密)${N}\n"
  printf "  ${C}[4]${N} VLESS · XHTTP · REALITY        ${D}(免证书 · 抗干扰)${N}\n"
  printf "  ${C}[5]${N} VLESS · XHTTP(H3) · TLS        ${D}(HTTP/3 QUIC · UDP)${N}\n"
  printf "  ${C}[6]${N} VLESS · XHTTP · VLESS Enc      ${D}(免证书 · 可过反代)${N}\n"
  printf "  ${C}[7]${N} Hysteria2 · TLS                ${D}(QUIC 高速 · UDP)${N}\n"
  printf "  ${C}[8]${N} Socks5                         ${D}(默认本地 127.0.0.1)${N}\n"
  printf "  ${D}[0] 返回${N}\n"

  prompt_key || return 0
  local choice="$REPLY"
  [[ $choice =~ ^[1-8]$ ]] || return 0

  local inbound_json="" port_hint=""
  case "$choice" in
    1 | 2 | 3 | 4 | 5 | 6)
      local net="raw" sec="reality" flow="" dec="none" x_path="" x_h3=0 port_kind="tcp" base_tag=""
      local r_target="www.microsoft.com:443" r_sni="www.microsoft.com" r_priv="" r_pub="" r_sid=""
      local cert="" key="" t_sni=""

      case "$choice" in
        1) net="raw";   sec="reality"; flow="xtls-rprx-vision"; base_tag="vless-reality" ;;
        2) net="raw";   sec="tls";     flow="xtls-rprx-vision"; base_tag="vless-tls" ;;
        3) net="raw";   sec="none";    base_tag="vless-enc" ;;
        4) net="xhttp"; sec="reality"; x_path="/$(gen_hex 6)"; base_tag="vless-xhttp-reality" ;;
        5) net="xhttp"; sec="tls";     x_path="/$(gen_hex 6)"; x_h3=1; port_kind="udp"; base_tag="vless-xhttp-h3" ;;
        6) net="xhttp"; sec="none";    x_path="/$(gen_hex 6)"; base_tag="vless-xhttp-enc" ;;
      esac

      if [[ $sec == reality ]]; then
        ask "REALITY 回落目标 (target)" "$r_target" || return 0
        r_target="$REPLY"
        r_sni="${r_target%%:*}"
        local kp
        kp=$(gen_reality_keypair) || { pause; return 0; }
        r_priv="${kp%%$'\t'*}"
        r_sid=$(gen_hex 8)
      elif [[ $sec == tls ]]; then
        pick_or_create_cert || { pause; return 0; }
        cert="$SELECTED_CERT"
        key="$SELECTED_KEY"
        t_sni="$SELECTED_SNI"
      else
        dec=$(gen_vlessenc_server_dec "mlkem768" "random" "600s") || { pause; return 0; }
      fi

      choose_port_auto_tag "443" "$base_tag" "$port_kind" || return 0
      local uuid
      uuid=$(gen_uuid)
      inbound_json=$(build_vless_inbound_json \
        "$WIZ_TAG" "$WIZ_PORT" "$uuid" "$flow" "$dec" "$net" "$sec" \
        "$x_path" "$x_h3" "$r_target" "$r_sni" "$r_priv" "$r_sid" "$cert" "$key" "$t_sni")
      port_hint=$( ((x_h3)) && echo "UDP ${WIZ_PORT}" || echo "TCP ${WIZ_PORT}" )
      ;;

    7)
      pick_or_create_cert || { pause; return 0; }
      choose_port_auto_tag "443" "hy2" "udp" || return 0
      local auth_pw
      auth_pw=$(gen_pass 24)
      inbound_json=$(build_hysteria_inbound_json \
        "$WIZ_TAG" "$WIZ_PORT" "$auth_pw" "$SELECTED_CERT" "$SELECTED_KEY" "$SELECTED_SNI")
      port_hint="UDP ${WIZ_PORT}"
      ;;

    8)
      printf "  ${C}[1]${N} 127.0.0.1（本机回环，推荐）   ${C}[2]${N} 0.0.0.0（公网监听）\n"
      ask_c "监听地址" "1" || return 0
      local s_listen="127.0.0.1" s_auth="password" s_user="xmuser" s_pass=""
      [[ $REPLY == 2 ]] && s_listen="0.0.0.0"
      choose_port_auto_tag "1080" "socks" "both" || return 0
      if [[ $s_listen == "0.0.0.0" ]]; then
        c_important "公网 Socks5 已默认开启强密码鉴权；如确实需无认证请确认。"
        if ! confirm_y "保持强密码鉴权？"; then
          c_danger "高危：公网无密码 Socks5 极易被滥用为开放代理！"
          confirm "确认放弃鉴权？" || return 0
          s_auth="noauth"
        fi
      fi
      [[ $s_auth == "password" ]] && s_pass=$(gen_pass 16)
      inbound_json=$(build_socks_inbound_json "$WIZ_TAG" "$s_listen" "$WIZ_PORT" "$s_auth" "$s_user" "$s_pass")
      [[ $s_listen == "0.0.0.0" ]] && port_hint="TCP/UDP ${WIZ_PORT}"
      ;;
  esac

  local new_cfg
  new_cfg=$(jq --argjson inb "$inbound_json" '.inbounds = ((.inbounds // []) + [$inb])' "$XRAY_CONFIG")
  if commit_xray_config "$new_cfg"; then
    [[ -n $port_hint ]] && c_important "请确认安全组/防火墙已放行 ${port_hint} 端口。"
    echo
    print_inbound_links "$WIZ_TAG"
  fi
  pause
}

# ───────── 分享链接与节点详情（纯文本，兼容历史/极简字段） ─────────
print_inbound_links() {
  local tag="$1" inb=""
  inb=$(jq -c --arg t "$tag" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" 2>/dev/null || true)
  [[ -n $inb ]] || { c_warn "未找到节点: ${tag}"; return 1; }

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

  printf "  ${B}%s${N} ${D}(%s :%s)${N}\n" "$tag" "${proto^^}" "$port"

  case "$proto" in
    vless)
      net=$(jq -r '.streamSettings.network // "raw"' <<<"$inb")
      sec=$(jq -r '.streamSettings.security // "none"' <<<"$inb")
      local dec client_enc="none"
      dec=$(jq -r '.settings.decryption // "none"' <<<"$inb")
      if [[ $dec != "none" ]]; then
        client_enc=$(derive_vless_client_enc "$dec" 2>/dev/null || true)
        [[ -n $client_enc ]] || { c_warn "无法推导客户端 encryption 串"; client_enc="DERIVE_FAILED"; }
      fi
      local q_common="encryption=$(url_encode "$client_enc")&security=${sec}&type=${net}"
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

      local idx=1 uuid flow email q_user label
      while IFS=$'\x1f' read -r uuid flow email; do
        [[ -n $uuid ]] || continue
        q_user="$q_common"
        [[ -n $flow ]] && q_user+="&flow=$(url_encode "$flow")"
        label="$tag"
        [[ -n $email ]] && label="${tag}-${email}"
        printf "  ${D}[%d]${N} vless://%s@%s:%s?%s#%s\n" "$idx" "$uuid" "$host" "$port" "$q_user" "$(url_encode "$label")"
        ((idx++))
      done < <(jq -r '.settings.clients[]? | "\(.id)\u001f\(.flow // "")\u001f\(.email // "")"' <<<"$inb")
      ;;

    hysteria)
      local h_sni h_obfs cert_path insecure_q=""
      h_sni=$(jq -r '.streamSettings.tlsSettings.serverName // ""' <<<"$inb")
      h_obfs=$(jq -r '.streamSettings.finalmask.udp[]? | select(.type=="salamander") | .settings.password // ""' <<<"$inb" | head -n 1)
      cert_path=$(jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // ""' <<<"$inb")
      is_self_signed_cert "$cert_path" && insecure_q="&insecure=1"
      local idx=1 auth email link label
      while IFS=$'\x1f' read -r auth email; do
        [[ -n $auth ]] || continue
        link="hy2://$(url_encode "$auth")@${host}:${port}?alpn=h3"
        [[ -n $h_sni ]] && link+="&sni=$(url_encode "$h_sni")"
        [[ -n $h_obfs ]] && link+="&obfs=salamander&obfs-password=$(url_encode "$h_obfs")"
        label="$tag"
        [[ -n $email ]] && label="${tag}-${email}"
        link+="${insecure_q}#$(url_encode "$label")"
        printf "  ${D}[%d]${N} %s\n" "$idx" "$link"
        ((idx++))
      done < <(jq -r '.settings.users[]? | "\(.auth)\u001f\(.email // "")"' <<<"$inb")
      ;;

    socks)
      local auth_m
      auth_m=$(jq -r '.settings.auth // "noauth"' <<<"$inb")
      if [[ $auth_m == "noauth" ]]; then
        printf "  ${D}[1]${N} socks://%s:%s#%s\n" "$host" "$port" "$(url_encode "$tag")"
      else
        local idx=1 u p b64
        while IFS=$'\x1f' read -r u p; do
          [[ -n $u ]] || continue
          b64=$(printf '%s:%s' "$u" "$p" | base64 -w 0 2>/dev/null || printf '%s:%s' "$u" "$p" | base64 | tr -d '\n')
          printf "  ${D}[%d]${N} socks://%s@%s:%s#%s\n" "$idx" "$b64" "$host" "$port" "$(url_encode "${tag}-${u}")"
          ((idx++))
        done < <(jq -r '.settings.accounts[]? | "\(.user)\u001f\(.pass)"' <<<"$inb")
      fi
      ;;
  esac
  echo
}

toggle_vless_security_opts() {
  local tag="$1" inb net dec
  inb=$(jq -c --arg t "$tag" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG")
  net=$(jq -r '.streamSettings.network // "raw"' <<<"$inb")
  dec=$(jq -r '.settings.decryption // "none"' <<<"$inb")

  title "调整 VLESS 安全参数 [${tag}]"
  ui_kv "VLESS Enc" "$( [[ $dec == "none" ]] && echo "未启用" || echo "已启用 (${dec%%.*})" )"
  ui_kv "流控 Vision" "$(jq -r '.settings.clients[0].flow // "未启用"' <<<"$inb")"
  echo
  printf "  ${C}[1]${N} 启用/更换 VLESS Encryption (ML-KEM-768 native，兼容 Vision)\n"
  printf "  ${C}[2]${N} 启用/更换 VLESS Encryption (ML-KEM-768 random，全流随机化)\n"
  printf "  ${C}[3]${N} 关闭 VLESS Encryption (恢复 decryption=none)\n"
  [[ $net == "raw" ]] && printf "  ${C}[4]${N} 切换 xtls-rprx-vision 开关\n"
  printf "  ${D}[0] 返回${N}\n"
  prompt_key || return 0
  local new_cfg="" new_dec=""
  case "$REPLY" in
    1)
      new_dec=$(gen_vlessenc_server_dec "mlkem768" "native" "600s") || { pause; return 0; }
      new_cfg=$(jq --arg t "$tag" --arg d "$new_dec" '.inbounds |= map(if .tag == $t then .settings.decryption = $d else . end)' "$XRAY_CONFIG")
      ;;
    2)
      new_dec=$(gen_vlessenc_server_dec "mlkem768" "random" "600s") || { pause; return 0; }
      new_cfg=$(jq --arg t "$tag" --arg d "$new_dec" '.inbounds |= map(if .tag == $t then .settings.decryption = $d | .settings.clients |= map(del(.flow)) else . end)' "$XRAY_CONFIG")
      ;;
    3)
      new_cfg=$(jq --arg t "$tag" '.inbounds |= map(if .tag == $t then .settings.decryption = "none" else . end)' "$XRAY_CONFIG")
      ;;
    4)
      [[ $net == "raw" ]] || return 0
      local cur_fl
      cur_fl=$(jq -r '.settings.clients[0].flow // ""' <<<"$inb")
      if [[ -n $cur_fl ]]; then
        new_cfg=$(jq --arg t "$tag" '.inbounds |= map(if .tag == $t then .settings.clients |= map(del(.flow)) else . end)' "$XRAY_CONFIG")
      else
        new_cfg=$(jq --arg t "$tag" '.inbounds |= map(if .tag == $t then .settings.clients |= map(.flow = "xtls-rprx-vision") else . end)' "$XRAY_CONFIG")
      fi
      ;;
    *) return 0 ;;
  esac
  [[ -n $new_cfg ]] && commit_xray_config "$new_cfg" || true
  pause
}

node_detail_menu() {
  local tag="$1"
  while true; do
    local inb proto
    inb=$(jq -c --arg t "$tag" '.inbounds[]? | select(.tag == $t)' "$XRAY_CONFIG" 2>/dev/null || true)
    [[ -n $inb ]] || return 0
    proto=$(jq -r '.protocol' <<<"$inb")

    title "节点详情 [${tag}]"
    print_inbound_links "$tag"
    printf "  ${C}[1]${N} 新增用户    ${R}[2]${N} 删除用户"
    [[ $proto == "vless" ]] && printf "    ${C}[3]${N} 加密/流控"
    printf "\n  ${C}[4]${N} 查看 JSON   ${R}[D]${N} 删除节点    ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      1)
        local new_cfg=""
        case "$proto" in
          vless)
            local u flow
            u=$(gen_uuid)
            flow=$(jq -r '.settings.clients[0].flow // ""' <<<"$inb")
            new_cfg=$(jq --arg t "$tag" --arg id "$u" --arg fl "$flow" '
              .inbounds |= map(if .tag == $t then
                .settings.clients += [({id: $id} + (if $fl != "" then {flow: $fl} else {} end))]
              else . end)
            ' "$XRAY_CONFIG")
            ;;
          hysteria)
            local pw
            pw=$(gen_pass 24)
            new_cfg=$(jq --arg t "$tag" --arg pw "$pw" '
              .inbounds |= map(if .tag == $t then .settings.users += [{auth: $pw}] else . end)
            ' "$XRAY_CONFIG")
            ;;
          socks)
            local su sp
            ask_c "输入新用户名" "user$((RANDOM % 900 + 100))" || continue
            su="$REPLY"
            sp=$(gen_pass 16)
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
            (( $(jq '.settings.clients | length' <<<"$inb") <= 1 )) && { c_warn "至少保留 1 个用户！"; pause; continue; }
            new_cfg=$(jq --arg t "$tag" --argjson i "$idx" '.inbounds |= map(if .tag == $t then .settings.clients |= del(.[$i]) else . end)' "$XRAY_CONFIG")
            ;;
          hysteria)
            (( $(jq '.settings.users | length' <<<"$inb") <= 1 )) && { c_warn "至少保留 1 个用户！"; pause; continue; }
            new_cfg=$(jq --arg t "$tag" --argjson i "$idx" '.inbounds |= map(if .tag == $t then .settings.users |= del(.[$i]) else . end)' "$XRAY_CONFIG")
            ;;
          socks)
            (( $(jq '(.settings.accounts // []) | length' <<<"$inb") <= 1 )) && { c_warn "至少保留 1 个账号！"; pause; continue; }
            new_cfg=$(jq --arg t "$tag" --argjson i "$idx" '.inbounds |= map(if .tag == $t then .settings.accounts |= del(.[$i]) else . end)' "$XRAY_CONFIG")
            ;;
        esac
        [[ -n $new_cfg ]] && commit_xray_config "$new_cfg" || true
        pause
        ;;
      3)
        [[ $proto == "vless" ]] && toggle_vless_security_opts "$tag"
        ;;
      4)
        clr
        jq '.' <<<"$inb"
        pause
        ;;
      [Dd])
        c_danger "删除节点 [${tag}] 将立即断开该端口上的全部连接！"
        if confirm "确认删除节点 [${tag}]？"; then
          local new_cfg
          new_cfg=$(jq --arg t "$tag" 'del(.inbounds[] | select(.tag == $t))' "$XRAY_CONFIG")
          commit_xray_config "$new_cfg" || true
          pause
          return 0
        fi
        ;;
    esac
  done
}

inbounds_and_share_menu() {
  ensure_base_config
  while true; do
    title "节点与分享"
    local cnt
    cnt=$(inbound_count)
    if ((cnt == 0)); then
      c_info "暂无入站节点，按 [+] 立即创建。"
    else
      jq -r '.inbounds | to_entries[] |
        "  [\(.key + 1)] \(.value.tag) · \(.value.protocol | ascii_upcase) · \(.value.listen // "*"):\(.value.port) · \(.value.streamSettings.network // "raw")/\(.value.streamSettings.security // "none")"
      ' "$XRAY_CONFIG" 2>/dev/null
    fi
    echo
    printf "  ${C}[+]${N} 新增节点    ${C}[A]${N} 全部导出链接"
    ((cnt > 0)) && printf "    ${D}[1-%s] 管理节点${N}" "$cnt"
    printf "    ${D}[0] 返回${N}\n"

    ask_c "选择操作或节点序号" || return 0
    case "$REPLY" in
      [+] | n | N) wizard_add_preset ;;
      [Aa])
        ((cnt == 0)) && { c_warn "暂无节点。"; pause; continue; }
        title "全部节点分享链接"
        local t
        while IFS= read -r t; do
          [[ -n $t ]] && print_inbound_links "$t"
        done < <(jq -r '.inbounds[].tag' "$XRAY_CONFIG")
        pause
        ;;
      *)
        if [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= cnt)); then
          local t
          t=$(jq -r --argjson i $((REPLY - 1)) '.inbounds[$i].tag' "$XRAY_CONFIG")
          node_detail_menu "$t"
        else
          c_warn "无效输入。"
          sleep_frac 0.5
        fi
        ;;
    esac
  done
}

# ───────── 服务与日志、内核与配置、卸载 ─────────
service_and_logs_menu() {
  while true; do
    title "服务与日志"
    ui_kv "运行状态" "$(fmt_status)"
    ui_kv "开机自启" "$(svc_ctl is-enabled && echo "开启" || echo "关闭")"
    ui_kv "配置文件" "$XRAY_CONFIG"
    echo
    printf "  ${C}[1]${N} 启动   ${C}[2]${N} 停止   ${C}[3]${N} 重启   ${C}[4]${N} 切换自启\n"
    printf "  ${C}[5]${N} 校验配置       ${C}[6]${N} 实时日志   ${C}[7]${N} 最近日志   ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      1) [[ -x $XRAY_BIN ]] || { c_danger "未安装 Xray-core"; pause; continue; }
         svc_ctl start && c_tip "服务已启动" || c_danger "启动失败，请查看日志"; pause ;;
      2) svc_ctl stop && c_info "服务已停止" || c_warn "停止失败"; pause ;;
      3) [[ -x $XRAY_BIN ]] || { c_danger "未安装 Xray-core"; pause; continue; }
         svc_ctl restart && c_tip "服务已重启" || c_danger "重启失败，请查看日志"; pause ;;
      4) svc_ctl is-enabled && { svc_ctl disable && c_info "已关闭自启"; } || { svc_ctl enable && c_tip "已开启自启"; }; pause ;;
      5)
        if [[ -x $XRAY_BIN && -f $XRAY_CONFIG ]]; then
          "$XRAY_BIN" run -test -c "$XRAY_CONFIG" && c_tip "config.json 校验通过！" || c_danger "配置校验存在错误！"
        else
          c_warn "缺少 Xray 主程序或 config.json。"
        fi
        pause
        ;;
      6)
        if [[ $OS_TYPE == alpine ]]; then
          [[ -f $ERROR_LOG ]] || { c_info "暂无日志文件。"; pause; continue; }
          c_info "按 Ctrl+C 退出日志跟踪…"
          trap ':' INT
          tail -n 40 -f "$ERROR_LOG" || true
          trap 'cleanup_runtime; exit 130' INT
        else
          c_info "按 Ctrl+C 退出日志跟踪…"
          trap ':' INT
          journalctl -u xray -n 40 -f --no-pager || true
          trap 'cleanup_runtime; exit 130' INT
        fi
        ;;
      7)
        if [[ $OS_TYPE == alpine ]]; then
          tail -n 60 "$ERROR_LOG" 2>/dev/null || c_info "暂无日志"
        else
          journalctl -u xray -n 60 --no-pager 2>/dev/null || c_info "暂无日志"
        fi
        pause
        ;;
    esac
  done
}

backup_manage_menu() {
  ensure_dirs
  while true; do
    title "配置快照与回滚"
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
    printf "  ${C}[B]${N} 创建快照   ${C}[R]${N} 回滚快照   ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      [Bb]) backup_config_snapshot "manual" && c_tip "已创建手动快照。"; pause ;;
      [Rr])
        ((${#files[@]} == 0)) && { c_warn "无可用快照。"; pause; continue; }
        ask_c "输入快照序号 (1-${#files[@]})" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= ${#files[@]})) || { c_warn "无效序号"; pause; continue; }
        local pick="${files[$((REPLY - 1))]}"
        confirm "确认回滚到 $(basename "$pick")？" && commit_xray_config "$(cat "$pick")" || true
        pause
        ;;
    esac
  done
}

core_and_config_menu() {
  ensure_base_config
  while true; do
    local lvl
    lvl=$(jq -r '.log.loglevel // "warning"' "$XRAY_CONFIG")
    title "内核与配置"
    ui_kv "内核版本" "$(get_local_version)" "$C"
    ui_kv "主程序" "$XRAY_BIN"
    ui_kv "日志级别" "$lvl"
    echo
    printf "  ${C}[1]${N} 安装 / 平滑升级 Xray-core   ${C}[2]${N} 更新 GeoIP / GeoSite\n"
    printf "  ${C}[3]${N} 查看原始 config.json        ${C}[4]${N} 调整日志级别\n"
    printf "  ${C}[5]${N} 快照备份与回滚              ${C}[6]${N} 设置 GH_PROXY\n"
    printf "  ${D}[0] 返回${N}\n"
    prompt_key || return 0
    case "$REPLY" in
      0 | q | Q | ESC) return 0 ;;
      1) deploy_or_upgrade_xray ;;
      2) update_geodata ;;
      3) clr; cat "$XRAY_CONFIG"; pause ;;
      4)
        ask_c "输入日志级别 (debug/info/warning/error/none)" "$lvl" || continue
        case "$REPLY" in
          debug | info | warning | error | none)
            commit_xray_config "$(jq --arg l "$REPLY" '.log.loglevel = $l' "$XRAY_CONFIG")" || true
            ;;
          *) c_warn "无效级别。" ;;
        esac
        pause
        ;;
      5) backup_manage_menu ;;
      6)
        ask "输入 GH_PROXY 地址（留空取消加速）" "${GH_PROXY:-}" || continue
        GH_PROXY=$(normalize_gh_proxy "$REPLY")
        c_info "当前 GH_PROXY: ${GH_PROXY:-未启用}"
        pause
        ;;
    esac
  done
}

uninstall_xray() {
  title "${R}彻底卸载 Xray-core${N}"
  c_danger "此操作将停止并删除 Xray-core 服务、主程序 (${XRAY_BIN}) 与快捷命令 (${SCRIPT_LINK})！"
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

# ───────── 无边框极简主面板 (5+1) ─────────
header() {
  ui_refresh
  clr
  local ver v_lbl="" shortcut_tag="" auto_lbl="自启关闭" inb_lbl
  ver=$(get_local_version)
  [[ ! $ver =~ ^(未安装|未知)$ ]] && v_lbl="  ${D}v${ver}${N}"
  [[ -x $SCRIPT_LINK ]] && shortcut_tag="  ${D}· xm${N}"
  svc_ctl is-enabled && auto_lbl="自启开启"
  inb_lbl=$(inbound_summary_str)

  echo
  printf "  ${B}Xray-core${N}  %s%s%s\n" "$(fmt_status)" "$v_lbl" "$shortcut_tag"
  printf "  ${D}%s · 入站 %s · %s${N}\n" "${OS_SHORT:-$OS_NAME}" "$inb_lbl" "$auto_lbl"
  printf "  %s\n\n" "$RULE"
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
  [[ -t 0 ]] || { c_danger "请勿通过管道直接执行，请使用 bash <(curl -fsSL ...) 运行"; exit 1; }
  if (($# > 0)); then
    c_tip "本面板为纯交互式工具（无需 CLI 参数），即将进入主面板…"
    sleep_frac 0.6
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
    printf "    ${C}[1]${N}  节点与分享      ${D}(增删节点 · 用户 · 分享链接)${N}\n"
    printf "    ${C}[2]${N}  证书管理        ${D}(ACME · 自签 · 手动导入)${N}\n"
    printf "    ${C}[3]${N}  服务与日志      ${D}(启停 · 自启 · 校验 · 日志)${N}\n"
    printf "    ${C}[4]${N}  内核与配置      ${D}(安装升级 · Geo · 快照回滚)${N}\n"
    printf "    ${R}[5]${N}  彻底卸载\n"
    printf "    ${D}[0]  退出面板${N}\n"
    echo
    printf "  %s\n" "$RULE"
    show_toast "$toast_fn" "$toast_msg"
    toast_fn=""
    toast_msg=""

    prompt_key || bye "已退出 Xray-core 管理面板"
    case "$REPLY" in
      "" | ENTER) continue ;;
      0 | q | Q | ESC)
        [[ -x $SCRIPT_LINK ]] && bye "已退出（输入 xm 可再次打开）" || bye "已退出 Xray-core 管理面板"
        ;;
      1) inbounds_and_share_menu ;;
      2) cert_manage_menu ;;
      3) service_and_logs_menu ;;
      4) core_and_config_menu ;;
      5) uninstall_xray ;;
      *) toast_fn=c_danger; toast_msg="无效按键，请按 0-5" ;;
    esac
  done
}

if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
