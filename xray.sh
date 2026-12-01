#!/usr/bin/env bash
# Xray-core v26+ 现代化交互式管理面板（Debian systemd / Alpine OpenRC）
# 以 /etc/xray/config.json 为唯一配置源（SSOT）+ /etc/xray/meta.json 旁路元数据
# 核心协议：VLESS (RAW/XHTTP × Reality/TLS/VLESS Encryption) / Hysteria2 / SOCKS5

export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

XR_BIN=/usr/local/bin/xray
XR_DIR=/etc/xray
CERT_DIR=/etc/xray/cert
CONF=/etc/xray/config.json
META=/etc/xray/meta.json
XR_LOG=/var/log/xray.log
ACME_HOME=/root/.acme.sh
ACME_BIN=/root/.acme.sh/acme.sh
SCRIPT_URL="https://raw.githubusercontent.com/xpeb/tools/main/xray.sh"
DEFAULT_SNI=www.apache.org

[[ $EUID -eq 0 ]] || { echo "请使用 root 权限运行此脚本"; exit 1; }
[[ -t 0 ]] || { echo "请勿通过管道直接执行，请使用 bash <(curl -fsSL ...) 运行"; exit 1; }
if command -v apt-get >/dev/null && command -v systemctl >/dev/null; then
  OS=debian
elif command -v apk >/dev/null && command -v rc-service >/dev/null; then
  OS=alpine
else
  echo "当前系统不受支持，仅兼容 Debian (systemd) 与 Alpine (OpenRC)"
  exit 1
fi

# ───────── 1. UI 样式与交互引擎 ─────────
B=$'\e[1m' D=$'\e[2m' G=$'\e[32m' R=$'\e[31m' Y=$'\e[33m' C=$'\e[36m' N=$'\e[0m'
RL_B=$'\001\e[1m\002' RL_D=$'\001\e[2m\002' RL_N=$'\001\e[0m\002'
_UTF8_CHAR="中"
UI_W=60
RULE=""

# 让 read -e (Readline) 支持单键 Esc 取消，同时保留方向键序列
set -o emacs 2>/dev/null || true
bind "set keyseq-timeout 80" 2>/dev/null || true
bind '"\e": "\C-a\C-k0\n"' 2>/dev/null || true

info() { printf "  ${D}·${N} %s\n" "$*"; }
note() { printf "  ${C}i${N} %s\n" "$*"; }
warn() { printf "  ${Y}!${N} %s\n" "$*"; }
ok() { printf "  ${G}✓${N} %s\n" "$*"; }
err() { printf "  ${R}✗${N} %s\n" "$*"; }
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

trim_ws() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

read_key() { # -> REPLY (ESC|ENTER|char); EOF returns 1
  local k seq ch
  IFS= read -rsn1 k || return 1
  if [[ $k == $'\e' ]]; then
    if IFS= read -rsn1 -t 0.08 seq 2>/dev/null; then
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
  [[ -z $k ]] && { REPLY="ENTER"; return 0; }
  REPLY=$k
}

prompt_key() {
  echo
  printf "${C}›${N} "
  read_key || return 1
  echo
}

pause() {
  echo
  printf "${D}  按任意键继续…${N}"
  read_key >/dev/null 2>&1 || true
  echo
}

ask() { # $1=prompt $2=default -> REPLY
  local p
  if [[ -n $2 ]]; then
    p="  ${RL_B}$1${RL_N} ${RL_D}[$2]${RL_N}: "
    read -erp "$p" REPLY || return 1
    REPLY=${REPLY:-$2}
  else
    p="  ${RL_B}$1${RL_N}: "
    read -erp "$p" REPLY || return 1
  fi
}

ask_c() {
  ask "$1" "$2" || return 2
  if [[ ${3:-} == keep_q ]]; then
    [[ $REPLY != 0 ]] || return 2
  else
    [[ $REPLY != 0 && $REPLY != q && $REPLY != Q ]] || return 2
  fi
}

# $1=prompt $2=default $3=validator $4=errmsg [$5=flags: empty_ok|reject_same|clear_dash|trim|keep_q|rand=<fn>]
ask_valid() {
  local prompt=$1 def=$2 check=$3 errmsg=$4 opts=${5:-} rand_fn="" qmode=""
  [[ $opts =~ rand=([^[:space:]]+) ]] && rand_fn=${BASH_REMATCH[1]}
  [[ $opts == *keep_q* ]] && qmode="keep_q"
  while :; do
    ask_c "$prompt" "$def" "$qmode" || return 2
    [[ $opts == *trim* ]] && REPLY=$(trim_ws "$REPLY")
    if [[ $opts == *reject_same* && $REPLY == "$def" ]]; then
      return 1
    fi
    if [[ -n $rand_fn && $REPLY =~ ^[Rr]$ ]]; then
      REPLY=$($rand_fn)
      return 0
    fi
    if [[ $opts == *clear_dash* && $REPLY == - ]]; then
      [[ -z $def && $opts == *reject_same* ]] && return 1
      REPLY=""
      return 0
    fi
    if [[ -z $REPLY && $opts == *empty_ok* ]]; then
      return 0
    fi
    if [[ -z $check ]] || "$check" "$REPLY"; then
      return 0
    fi
    err "$errmsg"
  done
}

confirm() {
  printf "  ${Y}?${N} %s ${D}[y/N]${N}: " "$1"
  local rc=0
  read_key || rc=$?
  echo
  ((rc == 0)) && [[ $REPLY =~ ^[Yy]$ ]]
}

# ───────── 2. 校验与基础工具 ─────────
rnd() { tr -dc 'A-Za-z0-9' </dev/urandom | head -c "${1:-16}"; }
valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
valid_sni() { [[ ${#1} -le 253 && $1 =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z][A-Za-z0-9-]{0,61}[A-Za-z0-9]$ ]]; }
valid_host_or_ip() {
  valid_sni "$1" && return 0
  [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && {
    local a b c d
    IFS=. read -r a b c d <<<"$1"
    ((10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255)) && return 0
  }
  [[ $1 == *:* && $1 =~ ^[0-9a-fA-F:]+$ && ${#1} -le 45 ]]
}
valid_path() { [[ $1 == /* && ! $1 =~ [[:space:]] ]]; }
valid_cred() { [[ -n $1 && ! $1 =~ [[:cntrl:]] && $1 =~ [^[:space:]] ]]; }
valid_uuid() { [[ $1 =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]; }
valid_sid() { [[ $1 =~ ^([0-9a-fA-F]{2}){1,8}$ ]]; }
valid_email() { [[ -n $1 && ! $1 =~ [[:space:][:cntrl:]] && $1 == *@*.* ]]; }
valid_tag() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,47}$ ]]; }
valid_sha256() { [[ $1 =~ ^[0-9a-fA-F]{64}$ ]]; }
valid_domain_rule() { [[ -n $1 && ! $1 =~ [[:space:][:cntrl:]] ]]; }
valid_ip_rule() { [[ -n $1 && ! $1 =~ [[:space:][:cntrl:]] ]]; }
valid_cdn_addrs() {
  local raw=${1//，/,} tok
  local IFS=,
  for tok in $raw; do
    tok=$(trim_ws "$tok")
    [[ -z $tok ]] && continue
    valid_host_or_ip "$tok" || return 1
  done
  return 0
}
_cdn_addrs_json() {
  local raw=${1//，/,} tok arr=()
  local IFS=,
  for tok in $raw; do
    tok=$(trim_ws "$tok")
    [[ -n $tok ]] && arr+=("$tok")
  done
  if ((${#arr[@]} == 0)); then
    printf '[]'
  else
    printf '%s\n' "${arr[@]}" | jq -R . | jq -sc .
  fi
}

xr_installed() { [[ -x $XR_BIN ]]; }
xr_version() { "$XR_BIN" version 2>/dev/null | awk 'NR==1{print $2}'; }
xr_uuid() { "$XR_BIN" uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid; }
xr_sid() { openssl rand -hex 4; }
os_label() { [[ $OS == debian ]] && echo "Debian (systemd)" || echo "Alpine (OpenRC)"; }

# ───────── 3. 锁与双文件原子事务引擎 (config.json + meta.json) ─────────
LOCK_DIR=/run/xr-panel.lock
LOCK_OWNED=0
RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/xr-panel.XXXXXX") || { echo "无法创建临时目录"; exit 1; }

TX_ACTIVE=0
TX_CONF="$RUN_TMP/tx.config.json"
TX_META="$RUN_TMP/tx.meta.json"
TX_BAK_CONF="$RUN_TMP/bak.config.json"
TX_BAK_META="$RUN_TMP/bak.meta.json"
TX_CONF_WRITTEN=0
TX_WAS_ENABLED=0

active_conf() { ((TX_ACTIVE)) && printf '%s' "$TX_CONF" || printf '%s' "$CONF"; }
active_meta() { ((TX_ACTIVE)) && printf '%s' "$TX_META" || printf '%s' "$META"; }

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
  err "检测到另一个面板实例正在运行${old_pid:+（PID: $old_pid）}，请勿并发操作"
  exit 1
}

init_store() {
  mkdir -p "$XR_DIR" "$CERT_DIR" && chmod 700 "$XR_DIR" "$CERT_DIR"
  if [[ ! -s $CONF ]] || ! jq empty "$CONF" >/dev/null 2>&1; then
    cat >"$CONF" <<'EOF'
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    },
    {
      "protocol": "blackhole",
      "tag": "block"
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "domain": [
          "domain:localhost"
        ],
        "outboundTag": "block"
      },
      {
        "type": "field",
        "ip": [
          "0.0.0.0/8",
          "127.0.0.0/8",
          "10.0.0.0/8",
          "100.64.0.0/10",
          "172.16.0.0/12",
          "192.168.0.0/16",
          "169.254.0.0/16",
          "::/128",
          "::1/128",
          "fc00::/7",
          "fe80::/10"
        ],
        "outboundTag": "block"
      }
    ]
  }
}
EOF
    chmod 600 "$CONF"
  fi
  if [[ ! -s $META ]] || ! jq empty "$META" >/dev/null 2>&1; then
    printf '{"schema_version":2,"inbounds":{},"acme":{}}\n' >"$META"
    chmod 600 "$META"
  fi
}

_jq_edit_file() { # $1=file jq_args...
  local target=$1 t
  shift
  t=$(mktemp "$RUN_TMP/jq.XXXXXX") || return 1
  jq "$@" "$target" >"$t" && chmod 600 "$t" && mv "$t" "$target"
}

cfg_mut() { _jq_edit_file "$(active_conf)" "$@"; }
meta_mut() { _jq_edit_file "$(active_meta)" "$@"; }

tx_begin() {
  init_store
  cp "$CONF" "$TX_BAK_CONF" && cp "$META" "$TX_BAK_META" || return 1
  cp "$CONF" "$TX_CONF" && cp "$META" "$TX_META" || return 1
  TX_ACTIVE=1
  TX_CONF_WRITTEN=0
  TX_WAS_ENABLED=0
  svc_ctl is-enabled && TX_WAS_ENABLED=1 || true
}

_meta_prune() { # 清理 meta.json 中已不存在于 config.json 的孤立入站元数据
  local cf=$1 mf=$2
  local tags
  tags=$(jq -c '[(.inbounds // [])[] | .tag // empty]' "$cf" 2>/dev/null) || return 0
  _jq_edit_file "$mf" --argjson tags "$tags" '
    .schema_version = 2
    | .inbounds = ((.inbounds // {}) | with_entries(select(.key as $k | $tags | index($k))))
  ' 2>/dev/null || true
}

tx_clear() {
  TX_ACTIVE=0
  TX_CONF_WRITTEN=0
  rm -f "$TX_CONF" "$TX_META" "$TX_BAK_CONF" "$TX_BAK_META" 2>/dev/null || true
}

tx_rollback() {
  local msg=${1:-}
  ((TX_ACTIVE)) || return 0
  [[ -f $TX_BAK_CONF ]] && cp "$TX_BAK_CONF" "$CONF" 2>/dev/null && chmod 600 "$CONF" 2>/dev/null || true
  [[ -f $TX_BAK_META ]] && cp "$TX_BAK_META" "$META" 2>/dev/null && chmod 600 "$META" 2>/dev/null || true
  if ((TX_CONF_WRITTEN)) && xr_installed; then
    if (($(inb_total_count "$CONF") == 0)); then
      svc_ctl stop || true
      ((TX_WAS_ENABLED == 0)) && svc_ctl disable || true
    else
      svc_ctl restart || true
    fi
  fi
  cert_gc 2>/dev/null || true
  tx_clear
  [[ -n $msg ]] && err "$msg" || true
}

tx_commit() {
  ((TX_ACTIVE)) || return 1
  info "正在校验配置…"
  _meta_prune "$TX_CONF" "$TX_META"
  local out v i ok_cnt=0 n_inb
  if ! out=$("$XR_BIN" run -test -c "$TX_CONF" 2>&1); then
    err "配置校验失败："
    printf '%s\n' "$out"
    v=$(xr_version)
    if [[ $v =~ ^([0-9]+) ]] && ((BASH_REMATCH[1] < 26)); then
      warn "内核 v$v 低于 v26，请先更新内核"
    fi
    return 1
  fi
  if ! { chmod 600 "$TX_CONF" && chmod 600 "$TX_META" && mv "$TX_CONF" "$CONF" && mv "$TX_META" "$META"; }; then
    err "保存配置失败"
    return 1
  fi
  TX_CONF_WRITTEN=1
  n_inb=$(inb_total_count "$CONF")
  if ((n_inb == 0)); then
    svc_ctl stop || true
    tx_clear
    cert_gc 2>/dev/null || true
    ok "无活跃入站，服务已停止"
    return 0
  fi
  if ! svc_ctl restart; then
    err "服务重启失败，请查看运行日志"
    return 1
  fi
  for i in 1 2 3 4 5 6; do
    sleep_frac 0.5
    if svc_ctl is-active; then
      ((++ok_cnt))
      if ((ok_cnt >= 2)); then
        svc_ctl enable || warn "开启自启失败，请手动检查"
        tx_clear
        cert_gc 2>/dev/null || true
        ok "配置已应用"
        return 0
      fi
    else
      ok_cnt=0
    fi
  done
  err "服务启动异常，请查看运行日志"
  return 1
}

# 直接对正式配置执行校验并重启（用于服务管理 / 更新内核）
apply_live() {
  init_store
  info "正在校验配置…"
  local out v i ok_cnt=0 n_inb
  if ! out=$("$XR_BIN" run -test -c "$CONF" 2>&1); then
    err "配置校验失败："
    printf '%s\n' "$out"
    v=$(xr_version)
    if [[ $v =~ ^([0-9]+) ]] && ((BASH_REMATCH[1] < 26)); then
      warn "内核 v$v 低于 v26，请先更新内核"
    fi
    return 1
  fi
  n_inb=$(inb_total_count "$CONF")
  if ((n_inb == 0)); then
    svc_ctl stop || true
    ok "无活跃入站，服务已停止"
    return 0
  fi
  svc_ctl restart || { err "服务重启失败"; return 1; }
  for i in 1 2 3 4 5 6; do
    sleep_frac 0.5
    if svc_ctl is-active; then
      ((++ok_cnt))
      if ((ok_cnt >= 2)); then
        svc_ctl enable || warn "开启自启失败"
        ok "服务运行正常"
        return 0
      fi
    else
      ok_cnt=0
    fi
  done
  err "服务启动异常，请查看运行日志"
  return 1
}

cleanup() {
  trap - EXIT INT TERM
  ((TX_ACTIVE)) && tx_rollback ""
  [[ -n ${RUN_TMP:-} ]] && rm -rf "$RUN_TMP"
  [[ ${LOCK_OWNED:-0} == 1 && -n ${LOCK_DIR:-} ]] && rm -rf "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT
trap 'echo; exit 130' INT
trap 'exit 143' TERM

# ───────── 4. 系统环境、服务、网络与内核安装 ─────────
ensure_deps() {
  local pk=() c log="$RUN_TMP/deps.log"
  for c in curl jq openssl unzip ss; do
    command -v "$c" >/dev/null && continue
    [[ $c == ss ]] && pk+=(iproute2) || pk+=("$c")
  done
  [[ -s /etc/ssl/certs/ca-certificates.crt ]] || pk+=(ca-certificates)
  [[ ${#pk[@]} -eq 0 ]] && return 0
  info "正在安装必要依赖：${pk[*]}…"
  if [[ $OS == debian ]]; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >"$log" 2>&1 \
      && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${pk[@]}" >>"$log" 2>&1
  else
    apk add --no-cache "${pk[@]}" >"$log" 2>&1
  fi || {
    err "依赖安装失败，请检查软件源或网络连接"
    tail -n 20 "$log" 2>/dev/null
    exit 1
  }
}

install_pkg() { # 按需安装单个工具依赖（如 socat）
  local pkg=$1 log="$RUN_TMP/pkg.log"
  info "正在安装 $pkg…"
  if [[ $OS == debian ]]; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >"$log" 2>&1 \
      && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$pkg" >>"$log" 2>&1
  else
    apk add --no-cache "$pkg" >"$log" 2>&1
  fi || {
    err "安装 $pkg 失败"
    tail -n 15 "$log" 2>/dev/null
    return 1
  }
}

svc_install() {
  if [[ $OS == debian ]]; then
    [[ -f /etc/systemd/system/xray.service && ${1:-} != force ]] && return 0
    cat >/etc/systemd/system/xray.service <<EOF
[Unit]
Description=Xray Service
After=network.target nss-lookup.target

[Service]
ExecStart=$XR_BIN run -c $CONF
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
  else
    [[ -f /etc/init.d/xray && ${1:-} != force ]] && return 0
    cat >/etc/init.d/xray <<EOF
#!/sbin/openrc-run
name="xray"
command="$XR_BIN"
command_args="run -c $CONF"
command_background=true
pidfile="/run/xray.pid"
rc_ulimit="-n 1048576"
output_log="$XR_LOG"
error_log="$XR_LOG"
depend() {
  need net
  after firewall
  use dns logger
}
start_pre() {
  if [ -f "$XR_LOG" ] && [ "\$(wc -c < "$XR_LOG" 2>/dev/null || echo 0)" -gt 20971520 ]; then
    tail -c 2097152 "$XR_LOG" > "$XR_LOG.tmp" 2>/dev/null && mv -f "$XR_LOG.tmp" "$XR_LOG" || : > "$XR_LOG"
  fi
  touch "$XR_LOG" && chmod 600 "$XR_LOG"
}
EOF
    chmod 755 /etc/init.d/xray
    if [[ -d /etc/logrotate.d ]]; then
      cat >/etc/logrotate.d/xray <<EOF
$XR_LOG {
  weekly
  rotate 4
  compress
  missingok
  notifempty
  copytruncate
}
EOF
    fi
  fi
}

svc_ctl() {
  if [[ $OS == debian ]]; then
    case $1 in
      is-active | is-enabled) systemctl "$1" --quiet xray ;;
      stop)
        systemctl is-active --quiet xray || return 0
        systemctl stop xray >/dev/null 2>&1
        ;;
      *) systemctl "$1" xray >/dev/null 2>&1 ;;
    esac
  else
    case $1 in
      is-active) rc-service xray status >/dev/null 2>&1 ;;
      is-enabled) rc-update show default 2>/dev/null | awk '$1=="xray"{f=1} END{exit !f}' ;;
      enable) rc-update add xray default >/dev/null 2>&1 ;;
      disable) rc-update del xray default >/dev/null 2>&1 ;;
      restart)
        rc-service xray stop >/dev/null 2>&1 || true
        rc-service xray start >/dev/null 2>&1 \
          || { rc-service xray zap >/dev/null 2>&1 || true; rc-service xray start >/dev/null 2>&1; }
        ;;
      stop)
        rc-service xray status >/dev/null 2>&1 || return 0
        rc-service xray stop >/dev/null 2>&1
        ;;
    esac
  fi
}

svc_reload_cmd() {
  [[ $OS == debian ]] && echo "systemctl restart xray" || echo "rc-service xray restart"
}

svc_logs() {
  local out=""
  if [[ $OS == debian ]]; then
    out=$(journalctl -u xray -n 40 --no-pager -o cat 2>/dev/null)
  elif [[ -f $XR_LOG ]]; then
    out=$(tail -n 40 "$XR_LOG" 2>/dev/null)
  fi
  if [[ -n $out ]]; then
    printf "  ${D}最近 40 条日志：${N}\n  %s\n%s\n" "$RULE" "$out"
  else
    info "暂无运行日志"
  fi
}

_fetch_ip() {
  local ip u a b c d colons
  for u in "https://api${1#-}.ipify.org" "https://ip.sb" "https://ifconfig.me"; do
    ip=$(curl -fsS "$1" -m 2 "$u" 2>/dev/null | tr -d '[:space:]') || continue
    if [[ $1 == -4 && $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      IFS=. read -r a b c d <<<"$ip"
      ((10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255)) && { echo "$ip"; return 0; }
    elif [[ $1 == -6 && $ip =~ ^[0-9a-fA-F:]+$ && ${#ip} -le 45 \
      && $ip != :: && $ip != ::1 && $ip != *:::* && $ip != *::*::* \
      && ($ip != :* || $ip == ::*) && ($ip != *: || $ip == *::) \
      && ! $ip =~ [0-9a-fA-F]{5} ]]; then
      colons=${ip//[^:]/}
      if [[ $ip == *::* ]] || ((${#colons} == 7)); then
        echo "$ip"; return 0
      fi
    fi
  done
}

detect_ips() {
  [[ -n ${IP_DETECTED:-} ]] && return
  IP_DETECTED=1
  printf "  ${D}· 正在检测公网 IP…${N}"
  _fetch_ip -4 >"$RUN_TMP/ip4" &
  _fetch_ip -6 >"$RUN_TMP/ip6" &
  wait
  printf "\r\033[K"
  [[ -s $RUN_TMP/ip4 ]] && PUBIP4=$(<"$RUN_TMP/ip4") || PUBIP4=""
  [[ -s $RUN_TMP/ip6 ]] && PUBIP6=$(<"$RUN_TMP/ip6") || PUBIP6=""
}

_listen_mode() {
  if ! grep -q . /proc/net/if_inet6 2>/dev/null; then
    echo v4
  elif [[ $(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null) == 1 ]] && ip -4 addr show scope global 2>/dev/null | grep -q .; then
    if ip -6 addr show scope global 2>/dev/null | grep -q .; then
      echo dual_split
    else
      echo v4
    fi
  else
    echo dual
  fi
}

_listen_label() {
  case $(_listen_mode) in
    v4) echo "仅 IPv4 (0.0.0.0)" ;;
    dual_split) echo "分栈双听 (0.0.0.0 + ::)" ;;
    *) echo "双栈监听 (::)" ;;
  esac
}

_valid_ver() { [[ $1 =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-[A-Za-z0-9.]+)?$ ]]; }

_download_xray() {
  local base_url="https://github.com/XTLS/Xray-core/releases/download/v$1/Xray-linux-$2.zip"
  local expected actual
  command -v sha256sum >/dev/null || { err "缺少 sha256sum 工具，无法校验安装包"; return 1; }
  info "正在下载 Xray-core v$1（$2）…"
  curl -fsSL --connect-timeout 15 --max-time 300 -o "$3/xr.zip" "$base_url" 2>/dev/null || { err "安装包下载失败"; return 1; }
  info "正在校验安装包 SHA256…"
  curl -fsSL --connect-timeout 10 --max-time 30 -o "$3/xr.zip.dgst" "$base_url.dgst" 2>/dev/null || { err "校验文件下载失败，已中止安装"; return 1; }
  expected=$(awk -F'=' '/^SHA2?-?256[[:space:]]*=/{gsub(/[[:space:]]/, "", $2); print tolower($2); exit}' "$3/xr.zip.dgst")
  [[ -n $expected ]] || { err "无法解析安装包 SHA256 校验值"; return 1; }
  actual=$(sha256sum "$3/xr.zip" | awk '{print tolower($1)}')
  [[ $expected == "$actual" ]] || { err "安装包 SHA256 校验未通过，文件可能已损坏"; return 1; }
  info "正在安装二进制文件与系统服务…"
  if ! unzip -qo "$3/xr.zip" xray -d "$3" 2>/dev/null \
    || ! install -m755 "$3/xray" "$XR_BIN.new" 2>/dev/null \
    || ! mv -f "$XR_BIN.new" "$XR_BIN" 2>/dev/null; then
    rm -f "$XR_BIN.new"
    err "解压或写入可执行文件失败"
    return 1
  fi
}

install_xray() {
  local arch ver tmp eff_url v rc=0 was_installed=0
  xr_installed && was_installed=1
  case $(uname -m) in
    x86_64 | amd64) arch=64 ;;
    aarch64 | arm64) arch=arm64-v8a ;;
    armv7l) arch=arm32-v7a ;;
    i386 | i686) arch=32 ;;
    *) err "不支持的系统架构：$(uname -m)"; return 1 ;;
  esac
  info "正在查询最新 Xray-core 版本…"
  eff_url=$(curl -fsSLI -m 10 -o /dev/null -w '%{url_effective}' https://github.com/XTLS/Xray-core/releases/latest 2>/dev/null)
  ver=${eff_url##*/}
  ver=${ver#v}
  if ! _valid_ver "$ver"; then
    ver=$(curl -fsSL -m 10 https://api.github.com/repos/XTLS/Xray-core/releases/latest 2>/dev/null | jq -r '.tag_name // empty' | sed 's/^v//')
  fi
  _valid_ver "$ver" || { err "获取最新版本信息失败，请检查网络连接"; return 1; }
  if ((was_installed == 1)) && [[ $(xr_version) == "$ver" ]]; then
    ok "当前已是最新版本 v$ver"
    confirm "是否强制重新安装？" || return 2
  fi
  tmp=$(mktemp -d "$RUN_TMP/dl.XXXXXX") || { err "创建临时下载目录失败"; return 1; }
  _download_xray "$ver" "$arch" "$tmp" || rc=$?
  rm -rf "$tmp"
  ((rc == 0)) || return 1
  init_store
  ((was_installed == 0)) && svc_install force || svc_install
  v=$(xr_version)
  [[ -n $v ]] || { err "安装完成但无法执行 Xray-core"; return 1; }
  ok "Xray-core v$v 安装完成"
}

# ───────── 5. Xray 密钥派生与协议辅助 ─────────
declare -A _PUB_CACHE=()

xr_x25519_gen() { # $1=priv_var $2=pub_var
  local _xx_out _xx_priv _xx_pub
  _xx_out=$("$XR_BIN" x25519 2>/dev/null) || { err "生成 Reality 密钥失败"; return 1; }
  _xx_priv=$(awk -F': *' '/^Private([[:space:]]*[Kk]ey)?:[[:space:]]*/{print $2; exit}' <<<"$_xx_out" | tr -d '[:space:]')
  _xx_pub=$(awk -F': *' '/^(Public ?[Kk]ey|Password([[:space:]]*\(PublicKey\))?):[[:space:]]*/{print $2; exit}' <<<"$_xx_out" | tr -d '[:space:]')
  [[ -n $_xx_priv && -n $_xx_pub ]] || { err "解析 xray x25519 输出失败"; return 1; }
  _PUB_CACHE["$_xx_priv"]=$_xx_pub
  printf -v "$1" '%s' "$_xx_priv"
  printf -v "$2" '%s' "$_xx_pub"
}

xr_x25519_pub() { # $1=priv -> stdout publicKey（利用 xray x25519 -i 实时派生，零漂移）
  local priv=$1 out pub
  [[ -n $priv ]] || return 1
  if [[ -n ${_PUB_CACHE["$priv"]:-} ]]; then
    printf '%s' "${_PUB_CACHE["$priv"]}"
    return 0
  fi
  out=$("$XR_BIN" x25519 -i "$priv" 2>/dev/null) || return 1
  pub=$(awk -F': *' '/^(Public ?[Kk]ey|Password([[:space:]]*\(PublicKey\))?):[[:space:]]*/{print $2; exit}' <<<"$out" | tr -d '[:space:]')
  [[ -n $pub ]] || return 1
  _PUB_CACHE["$priv"]=$pub
  printf '%s' "$pub"
}

xr_vlessenc_gen() { # $1=pq|x25519 $2=native|xorpub|random $3=dec_var $4=enc_var
  local _xve_auth=$1 _xve_mode=$2 _xve_out _xve_parsed _xve_dec _xve_enc
  _xve_out=$("$XR_BIN" vlessenc 2>/dev/null) || {
    err "生成 VLESS Encryption 密钥失败，请确认当前内核版本支持 vlessenc"
    return 1
  }
  _xve_parsed=$(awk -F'"' -v target="$_xve_auth" '
    /^Authentication:/ {
      if ($0 ~ /ML-KEM-768/ || ($0 ~ /Post-Quantum/ && $0 !~ /not Post-Quantum/)) sec="pq"
      else if ($0 ~ /X25519/) sec="x25519"
      else sec=""
      next
    }
    sec == target && $2 == "decryption" { dec=$4 }
    sec == target && $2 == "encryption" { enc=$4 }
    END { print dec "\t" enc }
  ' <<<"$_xve_out")
  IFS=$'\t' read -r _xve_dec _xve_enc <<<"$_xve_parsed"
  if [[ -z $_xve_dec || -z $_xve_enc ]]; then
    err "解析 xray vlessenc 输出失败"
    return 1
  fi
  [[ $_xve_dec =~ ^([^.]+)\.(native|xorpub|random)\.(.+)$ ]] && _xve_dec="${BASH_REMATCH[1]}.$_xve_mode.${BASH_REMATCH[3]}"
  [[ $_xve_enc =~ ^([^.]+)\.(native|xorpub|random)\.(.+)$ ]] && _xve_enc="${BASH_REMATCH[1]}.$_xve_mode.${BASH_REMATCH[3]}"
  printf -v "$3" '%s' "$_xve_dec"
  printf -v "$4" '%s' "$_xve_enc"
}

proto_label() {
  case $1 in
    vless) echo "VLESS" ;;
    hysteria2 | hysteria) echo "Hysteria2" ;;
    socks) echo "SOCKS5" ;;
    *) echo "$1" ;;
  esac
}

proto_l4() {
  case $1 in
    hysteria2 | hysteria) echo udp ;;
    socks) echo both ;;
    *) echo tcp ;;
  esac
}

l4_label() {
  case $1 in
    udp) echo UDP ;;
    both) echo TCP+UDP ;;
    *) echo TCP ;;
  esac
}

vless_enc_label() {
  local s=$1 alg="X25519" mode=""
  ((${#s} > 200)) && alg="ML-KEM-768"
  IFS=. read -r _ mode _ <<<"$s"
  printf '%s · %s' "$alg" "${mode:-native}"
}

vless_sec_label() { # $1=sec(reality|tls|none) $2=dec
  local sec=$1 dec=${2:-none}
  if [[ -n $dec && $dec != none ]]; then
    case $sec in
      reality) echo "VLESS Encryption + Reality" ;;
      tls) echo "VLESS Encryption + TLS" ;;
      *) echo "VLESS Encryption" ;;
    esac
  else
    case $sec in
      tls) echo "TLS" ;;
      reality) echo "Reality" ;;
      *) echo "无加密" ;;
    esac
  fi
}

# ───────── 6. 端口检测与基础输入辅助 ─────────
port_free() { # $1=port $2=tcp|udp|both [$3=ignore_tag]
  local p=$1 l4=${2:-both} ignore=${3:-} ss_opt="-lntu" cf
  valid_port "$p" || return 1
  case $l4 in
    tcp) ss_opt="-lnt" ;;
    udp) ss_opt="-lnu" ;;
  esac
  cf=$(active_conf)
  # 若编辑现有入站时不拦截自身当前占用端口
  local self_port=""
  if [[ -n $ignore && -f $cf ]]; then
    self_port=$(jq -r --arg t "$ignore" '[(.inbounds // [])[] | select(.tag == $t) | .port] | .[0] // empty' "$cf" 2>/dev/null)
  fi
  if [[ $self_port != "$p" ]]; then
    ! ss "$ss_opt" 2>/dev/null | awk 'NR>1{print $(NF-1)}' | grep -qE ":$p$" || return 1
  fi
  ! jq -e --argjson p "$p" --arg l4 "$l4" --arg ign "$ignore" '
    def l4of:
      if .protocol == "hysteria" then "udp"
      elif .protocol == "socks" then "both"
      else "tcp" end;
    any((.inbounds // [])[];
      .tag != $ign and .tag != ($ign + "-v6")
      and .port == $p
      and ($l4 == "both" or l4of == "both" or l4of == $l4))
  ' "$cf" >/dev/null 2>&1
}

ask_port() { # $1=l4(tcp|udp|both) $2=out_var [$3=def_or_cur_port [$4=ignore_tag]]
  local _ap_l4=$1 _ap_var=$2 _ap_def=${3:-} _ap_ign=${4:-} _ap_txt _ap_p
  _ap_txt=$(l4_label "$_ap_l4")
  if [[ -z $_ap_ign && -n $_ap_def ]] && ! port_free "$_ap_def" "$_ap_l4"; then
    _ap_def=""
  fi
  if [[ -z $_ap_def ]]; then
    while :; do
      _ap_def=$((20000 + RANDOM % 30000))
      port_free "$_ap_def" "$_ap_l4" && break
    done
  fi
  while :; do
    ask_valid "监听端口（$_ap_txt）" "$_ap_def" valid_port "端口无效，请输入 1-65535 整数" "${4:+reject_same }trim" || return $?
    _ap_p=$((10#$REPLY))
    if port_free "$_ap_p" "$_ap_l4" "$_ap_ign"; then
      printf -v "$_ap_var" '%s' "$_ap_p"
      return 0
    fi
    err "端口 $_ap_p（$_ap_txt）已被占用，请更换其他端口"
  done
}

ask_sni() { # $1=prompt $2=out_var [$3=default [$4=opts]]
  local _as_var=$2 _as_def=${3:-$DEFAULT_SNI}
  ask_valid "$1" "$_as_def" valid_sni "域名 / SNI 格式无效（如 example.com）" "${4:-} trim" || return $?
  printf -v "$_as_var" '%s' "$REPLY"
}

ask_path() { # $1=prompt $2=default $3=out_var [$4=opts]
  local _ath_var=$3
  ask_valid "$1" "$2" valid_path "路径须以 / 开头且不能包含空白字符" "${4:-} trim" || return $?
  printf -v "$_ath_var" '%s' "$REPLY"
}

ask_cred() { # $1=prompt $2=default $3=out_var [$4=opts]
  local _ac_var=$3
  ask_valid "$1" "$2" valid_cred "不能为空或纯空白" "${4:-} keep_q" || return $?
  printf -v "$_ac_var" '%s' "$REPLY"
}

check_reality_sni() {
  local sni=$1 rc=0
  curl -sI -m 3 -o /dev/null --tlsv1.3 "https://$sni" 2>/dev/null || rc=$?
  ((rc != 0 && rc != 2)) && warn "本机访问 https://$sni (TLS 1.3) 未成功响应，请确认目标域名可达且支持 TLS 1.3"
  return 0
}

# ───────── 7. 证书与 ACME 生命周期管理 ─────────
cert_sha256() { # $1=crt_file -> stdout 64-hex
  [[ -f $1 ]] || return 1
  openssl x509 -in "$1" -outform DER 2>/dev/null | sha256sum | awk '{print tolower($1)}'
}

cert_self_issue() { # $1=sni $2=crt_var $3=key_var
  local _csi_sni=$1 _csi_crt="$CERT_DIR/$1.crt" _csi_key="$CERT_DIR/$1.key" _csi_pubc="" _csi_pubk=""
  if [[ -f $_csi_crt && -f $_csi_key ]]; then
    _csi_pubc=$(openssl x509 -noout -pubkey -in "$_csi_crt" 2>/dev/null || true)
    _csi_pubk=$(openssl pkey -pubout -in "$_csi_key" 2>/dev/null || true)
    if [[ -n $_csi_pubc && $_csi_pubc == "$_csi_pubk" ]] && openssl x509 -noout -checkend 86400 -in "$_csi_crt" >/dev/null 2>&1; then
      printf -v "$2" '%s' "$_csi_crt"
      printf -v "$3" '%s' "$_csi_key"
      return 0
    fi
    rm -f "$_csi_crt" "$_csi_key"
  fi
  local _csi_ossl=(req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1
    -keyout "$_csi_key" -out "$_csi_crt" -days 3650 -subj "/CN=$_csi_sni")
  openssl "${_csi_ossl[@]}" -addext "subjectAltName=DNS:$_csi_sni" >/dev/null 2>&1 \
    || openssl "${_csi_ossl[@]}" >/dev/null 2>&1 \
    || { err "自签证书生成失败"; rm -f "$_csi_crt" "$_csi_key"; return 1; }
  chmod 600 "$_csi_key"
  chmod 644 "$_csi_crt"
  printf -v "$2" '%s' "$_csi_crt"
  printf -v "$3" '%s' "$_csi_key"
}

cert_validate_pem() { # $1=crt $2=key
  local crt=$1 key=$2 pub_c pub_k
  if [[ ! -f $crt || ! -f $key ]]; then
    err "证书或私钥文件不存在"
    return 1
  fi
  if ! openssl x509 -noout -in "$crt" >/dev/null 2>&1 || ! openssl pkey -noout -in "$key" >/dev/null 2>&1; then
    err "证书或私钥格式无效（须为标准 PEM 格式）"
    return 1
  fi
  pub_c=$(openssl x509 -noout -pubkey -in "$crt" 2>/dev/null)
  pub_k=$(openssl pkey -pubout -in "$key" 2>/dev/null)
  if [[ -z $pub_c || $pub_c != "$pub_k" ]]; then
    err "证书与私钥不匹配"
    return 1
  fi
  openssl x509 -noout -checkend 0 -in "$crt" >/dev/null 2>&1 || warn "注意：所选证书已过期"
}

cert_acme_installed() { [[ -x $ACME_BIN ]]; }

cert_acme_ensure() {
  cert_acme_installed && return 0
  local email=""
  ask_valid "ACME 邮箱（0/q 取消）" "" valid_email "邮箱格式无效" "trim" || return $?
  email=$REPLY
  info "正在安装 acme.sh…"
  if ! curl -fsSL --connect-timeout 15 --max-time 60 https://get.acme.sh | sh -s "email=$email" >/dev/null 2>&1; then
    err "acme.sh 安装失败，请检查网络连接"
    return 1
  fi
  [[ -x $ACME_BIN ]] || { err "未找到 $ACME_BIN"; return 1; }
  "$ACME_BIN" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
  meta_mut --arg e "$email" '.acme.email = $e | .acme.provider = "letsencrypt"' 2>/dev/null || true
  ok "acme.sh 安装完成"
}

cert_acme_issue() { # $1=domain $2=crt_var $3=key_var -> returns 0|1|2
  local _cai_dom=$1 _cai_crt="$CERT_DIR/$1.crt" _cai_key="$CERT_DIR/$1.key" _cai_rc=0 _cai_mode="" _cai_rcmd _cai_dt=""
  cert_acme_ensure || return $?
  _cai_rcmd=$(svc_reload_cmd)
  echo
  printf "    ${D}ACME 验证方式（%s）：${N}\n" "$_cai_dom"
  printf "    ${C}[1]${N}  HTTP-01 Standalone  ${D}临时监听 80（默认）${N}\n"
  printf "    ${C}[2]${N}  HTTP-01 Webroot     ${D}已有网站目录${N}\n"
  printf "    ${C}[3]${N}  DNS-01 API          ${D}DNS 验证（免 80 端口）${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "") continue ;;
      0 | q | Q | ESC) return 2 ;;
      1 | ENTER) _cai_mode=standalone; break ;;
      2) _cai_mode=webroot; break ;;
      3) _cai_mode=dns; break ;;
      *) err "无效选项，请按 1-3" ;;
    esac
  done

  if [[ $_cai_mode == standalone ]]; then
    if ss -lnt 2>/dev/null | awk 'NR>1{print $(NF-1)}' | grep -qE ':80$'; then
      err "80 端口当前已被占用，请释放 80 端口或改用 Webroot / DNS-01 模式"
      return 1
    fi
    command -v socat >/dev/null || install_pkg socat || return 1
    info "HTTP-01 Standalone 签发中：$_cai_dom…"
    "$ACME_BIN" --issue -d "$_cai_dom" --standalone --keylength ec-256 || _cai_rc=$?
  elif [[ $_cai_mode == webroot ]]; then
    local _cai_wr=""
    ask_path "网站根目录（0/q 取消）" "/var/www/html" _cai_wr || return 2
    [[ -d $_cai_wr ]] || { err "目录不存在：$_cai_wr"; return 1; }
    info "HTTP-01 Webroot 签发中：$_cai_dom…"
    "$ACME_BIN" --issue -d "$_cai_dom" -w "$_cai_wr" --keylength ec-256 || _cai_rc=$?
  else
    local _cai_k1 _cai_v1 _cai_k2 _cai_v2
    echo
    printf "    ${D}DNS API 提供商：${N}\n"
    printf "    ${C}[1]${N}  Cloudflare (dns_cf)  ${D}回车默认${N}\n"
    printf "    ${C}[2]${N}  自定义 acme.sh DNS 插件 (如 dns_dp / dns_ali)\n"
    printf "    ${D}[0]  取消${N}\n"
    while :; do
      prompt_key || return 2
      case $REPLY in
        "") continue ;;
        0 | q | Q | ESC) return 2 ;;
        1 | ENTER) _cai_dt=dns_cf; break ;;
        2)
          ask_valid "输入 acme.sh DNS 插件名（如 dns_ali）" "" valid_cred "插件名无效" "trim" || return 2
          _cai_dt=$REPLY
          break
          ;;
        *) err "无效选项，请按 1 或 2" ;;
      esac
    done
    if [[ $_cai_dt == dns_cf ]]; then
      ask_cred "Cloudflare API Token (CF_Token)" "" _cai_v1 || return 2
      ask_c "Cloudflare Account ID（CF_Account_ID，可留空）" "" || return 2
      _cai_v2=$(trim_ws "$REPLY")
      export CF_Token="$_cai_v1"
      [[ -n $_cai_v2 ]] && export CF_Account_ID="$_cai_v2"
    else
      ask_cred "环境变量 1 名称（如 Ali_Key）" "" _cai_k1 || return 2
      ask_cred "环境变量 1 值" "" _cai_v1 || return 2
      ask_c "环境变量 2 名称（如 Ali_Secret，可留空）" "" || return 2
      _cai_k2=$(trim_ws "$REPLY")
      [[ -n $_cai_k2 ]] && { ask_cred "环境变量 2 值" "" _cai_v2 || return 2; }
      export "$_cai_k1=$_cai_v1"
      [[ -n $_cai_k2 ]] && export "$_cai_k2=$_cai_v2"
    fi
    info "DNS-01 ($_cai_dt) 签发中：$_cai_dom…"
    "$ACME_BIN" --issue --dns "$_cai_dt" -d "$_cai_dom" --keylength ec-256 || _cai_rc=$?
  fi

  # acme.sh 返回 2 表示证书已在有效期且未到期（--force 可重签），此处视作已有证书继续安装
  if ((_cai_rc != 0 && _cai_rc != 2)); then
    err "ACME 签发失败（退出码: $_cai_rc）"
    return 1
  fi
  info "正在安装证书至 $CERT_DIR…"
  if ! "$ACME_BIN" --install-cert -d "$_cai_dom" --ecc \
    --key-file "$_cai_key" --fullchain-file "$_cai_crt" \
    --reloadcmd "$_cai_rcmd"; then
    err "安装 ACME 证书失败"
    return 1
  fi
  chmod 600 "$_cai_key"
  chmod 644 "$_cai_crt"
  meta_mut --arg d "$_cai_dt" 'if $d != "" then .acme.dns_provider = $d else . end' 2>/dev/null || true
  ok "ACME 证书已签发：$_cai_dom"
  printf -v "$2" '%s' "$_cai_crt"
  printf -v "$3" '%s' "$_cai_key"
}

# 统一证书向导：$1=allow_cancel(0|1) $2=default_sni $3=sni_var $4=crt_var $5=key_var $6=host_var $7=insec_var $8=mode_var [$9=fixed_sni]
cert_pick() {
  local _cp_cc=${1:-1} _cp_def=${2:-$DEFAULT_SNI} _cp_fixed=${9:-} _cp_sfx="" _cp_sni="" _cp_crt="" _cp_key="" _cp_host="" _cp_insec=0 _cp_cm="" _cp_rc=0
  ((_cp_cc)) && _cp_sfx="（0/q 取消）"
  if [[ -n $_cp_fixed ]]; then
    _cp_sni=$_cp_fixed
  else
    ask_sni "域名 / SNI$_cp_sfx" _cp_sni "$_cp_def" || return 2
  fi
  echo
  printf "    ${D}TLS 证书方式：${N}\n"
  printf "    ${C}[1]${N}  自动自签      ${D}免解析（默认）${N}\n"
  printf "    ${C}[2]${N}  ACME 签发     ${D}Let's Encrypt${N}\n"
  printf "    ${C}[3]${N}  手动指定 PEM  ${D}已有证书文件${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "") continue ;;
      0 | q | Q | ESC) return 2 ;;
      1 | ENTER)
        cert_self_issue "$_cp_sni" _cp_crt _cp_key || return 1
        _cp_insec=1; _cp_host=""; _cp_cm="self"
        info "已使用自签证书（$_cp_sni）"
        break
        ;;
      2)
        _cp_rc=0
        cert_acme_issue "$_cp_sni" _cp_crt _cp_key || _cp_rc=$?
        ((_cp_rc == 0)) || return "$_cp_rc"
        _cp_insec=0; _cp_host=$_cp_sni; _cp_cm="acme"
        break
        ;;
      3)
        while :; do
          ask_c "证书路径$_cp_sfx" "" || return 2
          _cp_crt=$(trim_ws "$REPLY")
          ask_c "私钥路径$_cp_sfx" "" || return 2
          _cp_key=$(trim_ws "$REPLY")
          cert_validate_pem "$_cp_crt" "$_cp_key" && break
        done
        _cp_insec=0; _cp_host=$_cp_sni; _cp_cm="custom"
        break
        ;;
      *) err "无效选项，请按 1-3" ;;
    esac
  done
  printf -v "$3" '%s' "$_cp_sni"
  printf -v "$4" '%s' "$_cp_crt"
  printf -v "$5" '%s' "$_cp_key"
  printf -v "$6" '%s' "$_cp_host"
  printf -v "$7" '%s' "$_cp_insec"
  printf -v "$8" '%s' "$_cp_cm"
}

cert_gc() {
  [[ -d $CERT_DIR && -f $(active_conf) ]] || return 0
  local f used
  used=$(jq -r '
    [
      (.inbounds // [])[]
      | .streamSettings.tlsSettings.certificates[]?
      | .certificateFile, .keyFile
    ] | map(select(type == "string" and length > 0)) | .[]
  ' "$(active_conf)" 2>/dev/null)
  for f in "$CERT_DIR"/*.crt "$CERT_DIR"/*.key; do
    [[ -e $f ]] || continue
    grep -Fqx "$f" <<<"$used" || rm -f "$f"
  done
}

cert_menu() {
  local c toast_fn="" toast_msg="" cf f dom exp cnt src
  while :; do
    title "证书中心"
    cf=$(active_conf)
    printf "  "
    pad_print "域名 / 文件" 24 "$D" "$N"
    pad_print "类型" 10 "$D" "$N"
    pad_print "到期时间" 18 "$D" "$N"
    printf "${D}%s${N}\n  %s\n" "引用" "$RULE"

    local any=0
    for f in "$CERT_DIR"/*.crt; do
      [[ -e $f ]] || continue
      any=1
      dom=$(basename "$f" .crt)
      exp=$(openssl x509 -noout -enddate -in "$f" 2>/dev/null | sed 's/^notAfter=//; s/ GMT$//')
      cnt=$(jq -r --arg f "$f" '[(.inbounds // [])[] | select(any(.streamSettings.tlsSettings.certificates[]?; .certificateFile == $f))] | length' "$cf" 2>/dev/null)
      src="自签/本地"
      if cert_acme_installed && "$ACME_BIN" --list 2>/dev/null | awk 'NR>1{print $1}' | grep -Fqx "$dom"; then
        src="ACME"
      fi
      printf "  "
      pad_print "$dom" 24 "$B" "$N"
      pad_print "$src" 10 "$C" "$N"
      pad_print "${exp:-?}" 18 "$D" "$N"
      printf "${D}%s 个入站${N}\n" "$cnt"
    done
    ((any == 0)) && info "暂无托管证书"

    echo
    printf "  %s\n" "$RULE"
    printf "    ${C}[1]${N}  "; pad_print "ACME 申请证书" 18; printf "${C}[3]${N}  清理未用证书\n"
    printf "    ${C}[2]${N}  "; pad_print "立即续签 ACME" 18; printf "${D}[0]  返回${N}\n"
    show_toast "$toast_fn" "$toast_msg"
    toast_fn=""; toast_msg=""
    prompt_key || return
    c=$REPLY
    case $c in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return ;;
      1)
        echo
        local dom_in crt_out key_out rc=0
        ask_sni "域名（0/q 取消）" dom_in "" || continue
        cert_acme_issue "$dom_in" crt_out key_out || rc=$?
        if ((rc == 0)); then
          toast_fn=ok; toast_msg="证书已写入 $crt_out"
        elif ((rc != 2)); then
          pause
        fi
        ;;
      2)
        if ! cert_acme_installed; then
          toast_fn=warn; toast_msg="尚未安装 acme.sh"
        else
          echo
          info "正在运行 acme.sh 续签检查…"
          "$ACME_BIN" --cron --home "$ACME_HOME" && { toast_fn=ok; toast_msg="ACME 续签检查完成"; } || { toast_fn=err; toast_msg="ACME 续签检查失败"; }
        fi
        ;;
      3)
        cert_gc
        toast_fn=ok; toast_msg="已清理未用证书"
        ;;
      *) toast_fn=err; toast_msg="无效按键" ;;
    esac
  done
}

# ───────── 8. 入站管理（SSOT: config.json + meta.json）─────────
inb_total_count() {
  local cf=${1:-$(active_conf)}
  [[ -f $cf ]] && jq '(.inbounds // []) | length' "$cf" 2>/dev/null || echo 0
}

# 列出逻辑入站（自动隐藏被主 tag 配对的 -v6 监听项）
inb_list_json() { # -> jq lines: tag \x1f kind \x1f port \x1f l4 \x1f users_cnt \x1f summary
  local cf mf
  cf=$(active_conf)
  mf=$(active_meta)
  jq -r --slurpfile m "$mf" '
    def is_managed:
      (.protocol == "vless" and ((.streamSettings.method // .streamSettings.network // "raw") | IN("raw", "xhttp")) and ((.streamSettings.security // "none") | IN("reality", "tls", "none")))
      or (.protocol == "hysteria" and ((.settings.version // 2) == 2))
      or (.protocol == "socks");
    (.inbounds // []) as $all |
    ([$all[] | .tag // ""]) as $tags |
    $all[] |
    (.tag // "") as $tag |
    select(($tag | endswith("-v6") and (($tag | sub("-v6$"; "")) as $base | ($tags | index($base)) != null)) | not) |
    (if is_managed | not then "unmanaged"
     elif .protocol == "hysteria" then "hysteria2"
     else .protocol end) as $kind |
    (if $kind == "hysteria2" then "UDP"
     elif $kind == "socks" then "TCP+UDP"
     else "TCP" end) as $l4 |
    (($m[0].inbounds[$tag]) // {}) as $meta |
    ((.settings.users // []) | length) as $ucnt |
    (if $kind == "unmanaged" then
       "[只读] " + (.protocol // "?") + " · " + (.streamSettings.method // .streamSettings.network // "raw")
     elif $kind == "socks" then
       (if .listen == "127.0.0.1" then "本机 · " else "公网 · " end) + ($ucnt | tostring) + " 用户"
     elif $kind == "hysteria2" then
       (if ($meta.insecure // 0) == 1 then "自签 TLS · " else "TLS · " end)
       + ($meta.host // "公网IP") + " · " + ($ucnt | tostring) + " 用户"
     else
       (.streamSettings.security // "none") as $sec |
       ((.settings.decryption // "none") != "none") as $enc |
       (if (.streamSettings.method // .streamSettings.network // "raw") == "xhttp" then "XHTTP" else "RAW" end) as $tr |
       ($meta.cdn_domain // "") as $cdom |
       (($meta.cdn_addrs // []) | length) as $cnum |
       (if $cdom != "" then
          "CDN · \($tr)+" + (if $sec == "tls" then "TLS" else "回源" end) + " · \($cdom)" + (if $cnum > 0 then " (\($cnum)优选)" else "" end)
        elif $enc and $sec == "reality" then "VEnc+Reality · \($tr) · " + (.streamSettings.realitySettings.serverNames[0] // "")
        elif $enc and $sec == "tls" then "VEnc+" + (if ($meta.insecure // 0) == 1 then "自签TLS" else "TLS" end) + " · \($tr)"
        elif $enc then "VLESS Enc · \($tr)"
        elif $sec == "tls" then (if ($meta.insecure // 0) == 1 then "自签TLS" else "TLS" end) + " · \($tr)"
        elif $tr == "XHTTP" then "XHTTP+Reality · " + (.streamSettings.xhttpSettings.path // "/")
        else "Reality · " + (.streamSettings.realitySettings.serverNames[0] // "")
        end) + " · " + ($ucnt | tostring) + " 用户"
     end) as $sum |
    [$tag, $kind, (.port // 0 | tostring), $l4, ($ucnt | tostring), $sum] | join("\u001f")
  ' "$cf"
}

# 将单个入站按当前监听模式同步（dual_split 时维护 tag + tag-v6）
inb_upsert() { # $1=base_inbound_json $2=meta_obj_json $3=is_local(0|1)
  local inb_json=$1 meta_json=$2 is_local=${3:-0} tag lmode
  tag=$(jq -r '.tag' <<<"$inb_json")
  lmode=$(_listen_mode)
  cfg_mut --arg t "$tag" --argjson obj "$inb_json" --arg lm "$lmode" --argjson loc "$is_local" '
    def pair:
      if $loc == 1 then [$obj + {listen: "127.0.0.1"}]
      elif $lm == "v4" then [$obj + {listen: "0.0.0.0"}]
      elif $lm == "dual_split" then [
        $obj + {listen: "0.0.0.0"},
        $obj + {tag: ($t + "-v6"), listen: "::"}
      ]
      else [$obj + {listen: "::"}] end;
    .inbounds = (
      [(.inbounds // [])[] | select(.tag != $t and .tag != ($t + "-v6"))]
      + pair
    )
  ' || return 1
  if [[ -n $meta_json && $meta_json != "{}" ]]; then
    meta_mut --arg t "$tag" --argjson m "$meta_json" '.inbounds[$t] = $m'
  else
    meta_mut --arg t "$tag" 'del(.inbounds[$t])'
  fi
}

# 对已有入站执行变更，并自动同步 -v6 配对监听（若存在）：$1=tag [extra jq args...] $last=jq_expr
inb_patch() {
  local tag=$1
  shift
  (($# >= 1)) || return 1
  local jq_args=("${@:1:$#-1}") expr="${!#}"
  cfg_mut --arg t "$tag" "${jq_args[@]}" "
    .inbounds = [(.inbounds // [])[] | if (.tag == \$t or .tag == (\$t + \"-v6\")) then ($expr) else . end]
  "
}

inb_delete() { # $1=tag
  local tag=$1
  cfg_mut --arg t "$tag" '
    .inbounds = [(.inbounds // [])[] | select(.tag != $t and .tag != ($t + "-v6"))]
    | if .routing.rules then
        .routing.rules = [.routing.rules[] | select(((.inboundTag // []) | index($t)) == null)]
      else . end
  ' || return 1
  meta_mut --arg t "$tag" 'del(.inbounds[$t])'
}

# ── 交互式选择器：传输方式 / 传输安全 / VLESS 加密 ──
pick_vless_sec() { # $1=default_sec(reality|tls|none) $2=sec_var
  local _pvs_def=${1:-reality} _pvs_dn=1 _pvs_sec=""
  case $_pvs_def in
    tls) _pvs_dn=2 ;;
    none) _pvs_dn=3 ;;
  esac
  printf "    ${C}[1]${N}  Reality      ${D}免证书（推荐）${N}\n"
  printf "    ${C}[2]${N}  TLS          ${D}标准证书 / 自签${N}\n"
  printf "    ${C}[3]${N}  none         ${D}无外层加密${N}\n"
  printf "    ${D}[0]  取消 · 默认 [%s]${N}\n" "$_pvs_dn"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "") continue ;;
      0 | q | Q | ESC) return 2 ;;
      ENTER) REPLY=$_pvs_dn ;;
    esac
    case $REPLY in
      1) _pvs_sec=reality; break ;;
      2) _pvs_sec=tls; break ;;
      3) _pvs_sec=none; break ;;
      *) err "无效选项，请按 1-3" ;;
    esac
  done
  printf -v "$2" '%s' "$_pvs_sec"
}

pick_vless_enc_toggle() { # $1=outer_sec(reality|tls|none) $2=use_enc_var(0|1)
  local _pvet_sec=$1 _pvet_ue=0
  if [[ $_pvet_sec == none ]]; then
    warn "无外层 TLS/Reality，建议开启协议加密"
    printf "    ${C}[1]${N}  开启 VLESS Encryption  ${D}推荐 · 默认${N}\n"
    printf "    ${C}[2]${N}  不开启 (none)          ${D}保持明文${N}\n"
  else
    printf "    ${C}[1]${N}  不开启 (none)          ${D}默认${N}\n"
    printf "    ${C}[2]${N}  开启 VLESS Encryption  ${D}叠加协议加密${N}\n"
  fi
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "") continue ;;
      0 | q | Q | ESC) return 2 ;;
      1 | ENTER) [[ $_pvet_sec == none ]] && _pvet_ue=1 || _pvet_ue=0; break ;;
      2) [[ $_pvet_sec == none ]] && _pvet_ue=0 || _pvet_ue=1; break ;;
      *) err "无效选项，请按 1 或 2" ;;
    esac
  done
  printf -v "$2" '%s' "$_pvet_ue"
}

pick_vless_enc() { # $1=outer_sec(none|reality|tls) $2=dec_var $3=enc_var
  local _pve_sec=$1 _pve_auth="" _pve_mode=""
  printf "    ${D}密钥套件：${N}\n"
  printf "    ${C}[1]${N}  ML-KEM-768 + X25519  ${D}抗量子 · 默认${N}\n"
  printf "    ${C}[2]${N}  X25519               ${D}轻量短链${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "") continue ;;
      0 | q | Q | ESC) return 2 ;;
      1 | ENTER) _pve_auth=pq; break ;;
      2) _pve_auth=x25519; break ;;
      *) err "无效选项，请按 1 或 2" ;;
    esac
  done
  echo
  printf "    ${D}流量外观：${N}\n"
  if [[ $_pve_sec == none ]]; then
    printf "    ${C}[1]${N}  random   ${D}全随机 · 默认${N}\n"
    printf "    ${C}[2]${N}  xorpub   ${D}混淆公钥${N}\n"
    printf "    ${C}[3]${N}  native   ${D}TLS 帧头${N}\n"
  else
    printf "    ${C}[1]${N}  native   ${D}原生帧头 · 默认${N}\n"
    printf "    ${C}[2]${N}  xorpub   ${D}混淆公钥${N}\n"
    printf "    ${C}[3]${N}  random   ${D}全随机${N}\n"
  fi
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "") continue ;;
      0 | q | Q | ESC) return 2 ;;
      1 | ENTER) [[ $_pve_sec == none ]] && _pve_mode=random || _pve_mode=native; break ;;
      2) _pve_mode=xorpub; break ;;
      3) [[ $_pve_sec == none ]] && _pve_mode=native || _pve_mode=random; break ;;
      *) err "无效选项，请按 1-3" ;;
    esac
  done
  xr_vlessenc_gen "$_pve_auth" "$_pve_mode" "$2" "$3" || return 1
}

pick_vless_tr() { # $1=default $2=out_var
  printf "    ${C}[1]${N}  RAW (Vision)  ${D}推荐${N}\n"
  printf "    ${C}[2]${N}  XHTTP\n"
  printf "    ${D}[0]  取消 · 默认 [%s]${N}\n" "$1"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "") continue ;;
      ENTER) printf -v "$2" '%s' "$1"; return 0 ;;
      0 | q | Q | ESC) return 2 ;;
      1) printf -v "$2" '%s' "raw"; return 0 ;;
      2) printf -v "$2" '%s' "xhttp"; return 0 ;;
      *) err "无效选项，请按 1 或 2" ;;
    esac
  done
}

# ── 添加各现代协议入站 ──
wizard_add_vless() { # $1=out_tag_var
  local _wav_port _wav_tr _wav_sec _wav_ue=0 _wav_dec="none" _wav_enc="" _wav_sni="" _wav_priv="" _wav_pub="" _wav_sid="" _wav_crt="" _wav_key="" _wav_host="" _wav_insec=0 _wav_cm="" _wav_path="" _wav_xhost="" _wav_uuid="" _wav_email=""
  ui_step 1 4 "监听端口"
  ask_port tcp _wav_port || return 2
  ui_step 2 4 "传输方式"
  pick_vless_tr "raw" _wav_tr || return 2
  local _wav_total=4 _wav_step=3
  [[ $_wav_tr == xhttp ]] && ((++_wav_total))
  ui_step "$_wav_step" "$_wav_total" "传输安全"
  pick_vless_sec "reality" _wav_sec || return 2
  [[ $_wav_sec == reality || $_wav_sec == tls ]] && ((++_wav_total))
  ((++_wav_step))
  ui_step "$_wav_step" "$_wav_total" "VLESS Encryption"
  pick_vless_enc_toggle "$_wav_sec" _wav_ue || return 2
  ((_wav_ue == 1)) && ((++_wav_total))

  if [[ $_wav_tr == xhttp ]]; then
    ((++_wav_step))
    ui_step "$_wav_step" "$_wav_total" "XHTTP 配置"
    ask_path "XHTTP 路径" "/$(rnd 8)" _wav_path || return 2
    ask_valid "XHTTP Host（留空不限）" "" valid_sni "Host 格式无效" "empty_ok trim" || return 2
    _wav_xhost=$REPLY
  fi
  if [[ $_wav_sec == reality ]]; then
    ((++_wav_step))
    ui_step "$_wav_step" "$_wav_total" "Reality 域名"
    ask_sni "Reality 域名" _wav_sni || return 2
    check_reality_sni "$_wav_sni"
    xr_x25519_gen _wav_priv _wav_pub || return 1
    _wav_sid=$(xr_sid)
  elif [[ $_wav_sec == tls ]]; then
    ((++_wav_step))
    ui_step "$_wav_step" "$_wav_total" "TLS 证书"
    cert_pick 1 "$DEFAULT_SNI" _wav_sni _wav_crt _wav_key _wav_host _wav_insec _wav_cm || return $?
  fi
  if ((_wav_ue == 1)); then
    ((++_wav_step))
    ui_step "$_wav_step" "$_wav_total" "VLESS Encryption 密钥"
    pick_vless_enc "$_wav_sec" _wav_dec _wav_enc || return $?
  fi
  _wav_uuid=$(xr_uuid)
  _wav_email="u1"
  local _wav_tag="vless-$_wav_port" _wav_inb _wav_meta
  _wav_inb=$(jq -n \
    --arg tag "$_wav_tag" --argjson port "$_wav_port" --arg tr "$_wav_tr" --arg sec "$_wav_sec" \
    --arg dec "$_wav_dec" --arg uuid "$_wav_uuid" --arg email "$_wav_email" \
    --arg sni "$_wav_sni" --arg priv "$_wav_priv" --arg sid "$_wav_sid" \
    --arg crt "$_wav_crt" --arg key "$_wav_key" --arg path "$_wav_path" --arg xhost "$_wav_xhost" '
    {
      tag: $tag, port: $port, protocol: "vless",
      settings: {
        users: [(if $tr == "xhttp" then {id: $uuid, email: $email} else {id: $uuid, flow: "xtls-rprx-vision", email: $email} end)],
        decryption: $dec
      },
      streamSettings: (
        {method: $tr, security: $sec}
        + (if $sec == "reality" then {
            realitySettings: {show: false, target: ($sni + ":443"), serverNames: [$sni], privateKey: $priv, shortIds: [$sid]}
          } elif $sec == "tls" then {
            tlsSettings: {minVersion: "1.2", alpn: ["h2", "http/1.1"], certificates: [{certificateFile: $crt, keyFile: $key}]}
          } else {} end)
        + (if $tr == "xhttp" then {
            xhttpSettings: ({path: $path} + (if $xhost != "" then {host: $xhost} else {} end))
          } else {} end)
      ),
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}
    }
  ')
  _wav_meta=$(jq -n --arg enc "$_wav_enc" --arg host "$_wav_host" --arg cmode "$_wav_cm" --argjson insec "$_wav_insec" '
    (if $enc != "" then {enc: $enc} else {} end)
    + (if $cmode != "" then {cert_mode: $cmode, insecure: $insec} else {} end)
    + (if $host != "" then {host: $host} else {} end)
  ')
  inb_upsert "$_wav_inb" "$_wav_meta" 0 || return 1
  printf -v "$1" '%s' "$_wav_tag"
}

wizard_add_preset_reality() { # $1=out_tag_var
  local _wpr_port _wpr_sni _wpr_priv="" _wpr_pub="" _wpr_sid _wpr_uuid _wpr_tag _wpr_inb
  ui_step 1 2 "监听端口"
  ask_port tcp _wpr_port 443 || return 2
  ui_step 2 2 "Reality 域名"
  ask_sni "Reality 域名" _wpr_sni || return 2
  check_reality_sni "$_wpr_sni"
  xr_x25519_gen _wpr_priv _wpr_pub || return 1
  _wpr_sid=$(xr_sid)
  _wpr_uuid=$(xr_uuid)
  _wpr_tag="vless-$_wpr_port"
  _wpr_inb=$(jq -n \
    --arg tag "$_wpr_tag" --argjson port "$_wpr_port" --arg uuid "$_wpr_uuid" \
    --arg sni "$_wpr_sni" --arg priv "$_wpr_priv" --arg sid "$_wpr_sid" '
    {
      tag: $tag, port: $port, protocol: "vless",
      settings: {users: [{id: $uuid, flow: "xtls-rprx-vision", email: "u1"}], decryption: "none"},
      streamSettings: {
        method: "raw", security: "reality",
        realitySettings: {show: false, target: ($sni + ":443"), serverNames: [$sni], privateKey: $priv, shortIds: [$sid]}
      },
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}
    }
  ')
  inb_upsert "$_wpr_inb" '{}' 0 || return 1
  printf -v "$1" '%s' "$_wpr_tag"
}

wizard_add_cdn() { # $1=out_tag_var
  local _wac_dom="" _wac_tls=1 _wac_port _wac_cport=443 _wac_addrs="" _wac_addrs_json="[]"
  local _wac_sni="" _wac_crt="" _wac_key="" _wac_host="" _wac_insec=0 _wac_cm="" _wac_path _wac_uuid _wac_tag _wac_inb _wac_meta _wac_sec="tls"
  ui_step 1 4 "CDN 域名"
  ask_sni "CDN 域名（已解析并开启代理）" _wac_dom "" || return 2
  ui_step 2 4 "回源方式"
  printf "    ${C}[1]${N}  源站 TLS     ${D}Cloudflare Full/Strict · 默认 443${N}\n"
  printf "    ${C}[2]${N}  源站无 TLS   ${D}Flexible / Origin Rule · 默认 8080${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "") continue ;;
      0 | q | Q | ESC) return 2 ;;
      1 | ENTER) _wac_tls=1; _wac_sec="tls"; break ;;
      2) _wac_tls=0; _wac_sec="none"; break ;;
      *) err "无效选项，请按 1 或 2" ;;
    esac
  done
  echo
  ask_port tcp _wac_port "$( ((_wac_tls)) && echo 443 || echo 8080 )" || return 2
  if ((_wac_tls == 1)); then
    if [[ ! " 443 2053 2083 2087 2096 8443 " == *" $_wac_port "* ]]; then
      note "非 Cloudflare 标准 HTTPS 端口（443/2053/2083/2087/2096/8443）需配置 Origin Rule"
    fi
    echo
    cert_pick 1 "$_wac_dom" _wac_sni _wac_crt _wac_key _wac_host _wac_insec _wac_cm "$_wac_dom" || return $?
  else
    if [[ ! " 80 8080 8880 2052 2082 2086 2095 " == *" $_wac_port "* ]]; then
      note "非 Cloudflare 标准 HTTP 端口（80/8080/8880/2052/2082/2086/2095）需配置 Origin Rule"
    fi
  fi
  ui_step 3 4 "边缘端口"
  ask_valid "客户端连接 CF 端口" "443" valid_port "端口无效" "trim" || return 2
  _wac_cport=$((10#$REPLY))
  ui_step 4 4 "优选 IP / 域名"
  ask_valid "优选地址（逗号分隔多个，留空用 CDN 域名）" "" valid_cdn_addrs "包含无效 IP 或域名" "empty_ok trim" || return 2
  _wac_addrs=$REPLY
  _wac_addrs_json=$(_cdn_addrs_json "$_wac_addrs")
  _wac_path="/$(rnd 8)"
  _wac_uuid=$(xr_uuid)
  _wac_tag="vless-$_wac_port"
  _wac_inb=$(jq -n \
    --arg tag "$_wac_tag" --argjson port "$_wac_port" --arg sec "$_wac_sec" \
    --arg uuid "$_wac_uuid" --arg crt "$_wac_crt" --arg key "$_wac_key" \
    --arg path "$_wac_path" --arg xhost "$_wac_dom" '
    {
      tag: $tag, port: $port, protocol: "vless",
      settings: {users: [{id: $uuid, email: "u1"}], decryption: "none"},
      streamSettings: (
        {method: "xhttp", security: $sec, xhttpSettings: {path: $path, host: $xhost}}
        + (if $sec == "tls" then {
            tlsSettings: {minVersion: "1.2", alpn: ["h2", "http/1.1"], certificates: [{certificateFile: $crt, keyFile: $key}]}
          } else {} end)
      ),
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}
    }
  ')
  _wac_meta=$(jq -n \
    --arg dom "$_wac_dom" --argjson cport "$_wac_cport" --argjson addrs "$_wac_addrs_json" \
    --arg cmode "$_wac_cm" --argjson insec "$_wac_insec" '
    {cdn_domain: $dom, cdn_port: $cport, cdn_addrs: $addrs}
    + (if $cmode != "" then {cert_mode: $cmode, insecure: $insec} else {} end)
  ')
  inb_upsert "$_wac_inb" "$_wac_meta" 0 || return 1
  printf -v "$1" '%s' "$_wac_tag"
}

wizard_add_hy2() { # $1=out_tag_var
  local _wah_port _wah_sni="" _wah_crt="" _wah_key="" _wah_host="" _wah_insec=0 _wah_cm="" _wah_pw=""
  ui_step 1 3 "监听端口"
  ask_port udp _wah_port || return 2
  ui_step 2 3 "域名与 TLS 证书"
  cert_pick 1 "$DEFAULT_SNI" _wah_sni _wah_crt _wah_key _wah_host _wah_insec _wah_cm || return $?
  ui_step 3 3 "连接密码"
  ask_cred "连接密码" "$(rnd 16)" _wah_pw || return 2
  local _wah_tag="hy2-$_wah_port" _wah_inb _wah_meta
  _wah_inb=$(jq -n \
    --arg tag "$_wah_tag" --argjson port "$_wah_port" --arg pw "$_wah_pw" --arg crt "$_wah_crt" --arg key "$_wah_key" '
    {
      tag: $tag, port: $port, protocol: "hysteria",
      settings: {version: 2, users: [{auth: $pw, email: "u1"}]},
      streamSettings: {
        method: "hysteria",
        hysteriaSettings: {version: 2, udpIdleTimeout: 60},
        security: "tls",
        tlsSettings: {minVersion: "1.3", alpn: ["h3"], certificates: [{certificateFile: $crt, keyFile: $key}]}
      },
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}
    }
  ')
  _wah_meta=$(jq -n --arg host "$_wah_host" --arg cmode "$_wah_cm" --argjson insec "$_wah_insec" '
    {cert_mode: $cmode, insecure: $insec} + (if $host != "" then {host: $host} else {} end)
  ')
  inb_upsert "$_wah_inb" "$_wah_meta" 0 || return 1
  printf -v "$1" '%s' "$_wah_tag"
}

wizard_add_socks() { # $1=out_tag_var
  warn "SOCKS5 为明文协议，建议仅本机监听"
  ui_step 1 3 "监听端口"
  local _was_port _was_loc=0 _was_host="" _was_u="" _was_p=""
  ask_port both _was_port || return 2
  ui_step 2 3 "监听范围"
  printf "    ${C}[1]${N}  公网监听  ${D}默认${N}\n"
  printf "    ${C}[2]${N}  仅本机 127.0.0.1  ${D}推荐${N}\n"
  printf "    ${D}[0]  取消${N}\n"
  while :; do
    prompt_key || return 2
    case $REPLY in
      "") continue ;;
      0 | q | Q | ESC) return 2 ;;
      1 | ENTER) _was_loc=0; break ;;
      2) _was_loc=1; _was_host="127.0.0.1"; break ;;
      *) err "无效选项，请按 1 或 2" ;;
    esac
  done
  ui_step 3 3 "认证凭据"
  ask_cred "用户名" "u$(rnd 5)" _was_u || return 2
  ask_cred "密码" "$(rnd 12)" _was_p || return 2
  local _was_tag="socks-$_was_port" _was_inb _was_meta
  _was_inb=$(jq -n --arg tag "$_was_tag" --argjson port "$_was_port" --arg u "$_was_u" --arg p "$_was_p" '
    {
      tag: $tag, port: $port, protocol: "socks",
      settings: {auth: "password", users: [{user: $u, pass: $p}], udp: true},
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}
    }
  ')
  _was_meta=$(jq -n --arg host "$_was_host" 'if $host != "" then {host: $host} else {} end')
  inb_upsert "$_was_inb" "$_was_meta" "$_was_loc" || return 1
  printf -v "$1" '%s' "$_was_tag"
}

# ── 分享链接生成与详情展示 ──
link_build() { # $1=tag $2=user_idx $3=raw_ip [$4=port_override [$5=remark_suffix]] -> stdout URI
  local tag=$1 uidx=$2 ip=$3 port_ovr=${4:-0} rm_suf=${5:-} cf mf pbk="" pcs="" tsni=""
  cf=$(active_conf)
  mf=$(active_meta)
  local priv crt
  priv=$(jq -r --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t) | .streamSettings.realitySettings.privateKey // empty] | .[0] // empty' "$cf")
  if [[ -n $priv ]]; then
    pbk=$(xr_x25519_pub "$priv" 2>/dev/null || true)
  fi
  crt=$(jq -r --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.certificates[0].certificateFile // empty] | .[0] // empty' "$cf")
  local insec cdom
  insec=$(jq -r --arg t "$tag" '.inbounds[$t].insecure // 0' "$mf")
  cdom=$(jq -r --arg t "$tag" '.inbounds[$t].cdn_domain // empty' "$mf")
  if [[ -z $cdom && $insec == 1 && -n $crt && -f $crt ]]; then
    pcs=$(cert_sha256 "$crt" 2>/dev/null || true)
  fi
  tsni=$(_tls_sni_of "$tag" 2>/dev/null || true)
  jq -r --arg t "$tag" --argjson ui "$uidx" --arg ip "$ip" --argjson povr "$port_ovr" --arg suf "$rm_suf" \
    --arg pbk "$pbk" --arg pcs "$pcs" --arg tsni "$tsni" --slurpfile m "$mf" '
    def br: if test(":") then "[" + . + "]" else . end;
    def e: (. // "") | @uri;
    ([(.inbounds // [])[] | select(.tag == $t)] | .[0] // {}) as $inb |
    (($m[0].inbounds[$t]) // {}) as $meta |
    ($ip | br) as $h |
    ($meta.cdn_domain // "") as $cdom |
    (if $povr > 0 then $povr elif ($cdom != "" and ($meta.cdn_port // 0) > 0) then $meta.cdn_port else $inb.port end) as $cport |
    (($inb.settings.users // [])[$ui] // {}) as $u |
    ((($u.email // "") | if . != "" then ($t + "-" + .) else $t end) + $suf) as $remark |
    if $inb.protocol == "socks" then
      "socks5://\($u.user | e):\($u.pass | e)@\($h):\($inb.port)#\($t | e)"
    elif $inb.protocol == "hysteria" then
      "hysteria2://\($u.auth | e)@\($h):\($inb.port)/?sni=\(($meta.host // $tsni // $inb.streamSettings.tlsSettings.serverName // "") | e)&insecure=\($meta.insecure // 0)#\($remark | e)"
    elif $inb.protocol == "vless" then
      ($inb.streamSettings.security // "none") as $raw_sec |
      (if $cdom != "" then
         (if ($raw_sec == "none" and ($cport | IN(80,8080,8880,2052,2082,2086,2095))) then "none" else "tls" end)
       else $raw_sec end) as $sec |
      ($inb.streamSettings.method // $inb.streamSettings.network // "raw") as $tr |
      ($meta.enc // "none") as $enc |
      ($inb.streamSettings.realitySettings.serverNames[0] // "") as $rsni |
      ($inb.streamSettings.realitySettings.shortIds[0] // "") as $sid |
      (if $cdom != "" then $cdom else ($inb.streamSettings.xhttpSettings.host // "") end) as $xhost |
      "vless://\($u.id | e)@\($h):\($cport)?encryption=\($enc | e)"
      + (if $tr != "xhttp" then "&flow=xtls-rprx-vision" else "" end)
      + "&security=\($sec | e)"
      + (if $sec == "reality" then
          "&sni=\($rsni | e)&fp=chrome&pbk=\($pbk | e)&sid=\($sid | e)"
        elif $sec == "tls" then
          "&sni=\((if $cdom != "" then $cdom else ($meta.host // $tsni // "") end) | e)&fp=chrome"
          + (if $cdom == "" and $pcs != "" then "&pcs=\($pcs | e)" else "" end)
          + "&allowInsecure=" + (if $cdom != "" then "0" else (($meta.insecure // 0) | tostring) end)
        else "" end)
      + (if $tr == "xhttp" then
          "&type=xhttp"
          + (if $xhost != "" then "&host=\($xhost | e)" else "" end)
          + "&path=\(($inb.streamSettings.xhttpSettings.path // "/") | e)&mode=auto"
        else
          "&type=tcp"
        end)
      + "#\($remark | e)"
    else "" end
  ' "$cf"
}

# 解决连接显示里 SNI：对于 self-signed TLS，meta.host 为空，则从证书 CN 提取 SNI
_tls_sni_of() { # $1=tag
  local tag=$1 cf mf host crt
  cf=$(active_conf); mf=$(active_meta)
  host=$(jq -r --arg t "$tag" '.inbounds[$t].cdn_domain // .inbounds[$t].host // empty' "$mf")
  if [[ -n $host ]]; then
    printf '%s' "$host"; return 0
  fi
  crt=$(jq -r --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.certificates[0].certificateFile // empty] | .[0] // empty' "$cf")
  if [[ -n $crt && -f $crt ]]; then
    openssl x509 -noout -subject -in "$crt" 2>/dev/null | sed -n 's/.*CN *= *\([^,/]*\).*/\1/p' | head -n1
  fi
}

show_inbound_links() { # $1=tag [$2=only_user_idx]
  local tag=$1 only_ui=${2:-} cf mf raw
  cf=$(active_conf); mf=$(active_meta)
  raw=$(jq -r --arg t "$tag" --slurpfile m "$mf" '
    ([(.inbounds // [])[] | select(.tag == $t)] | .[0] // {}) as $inb |
    (($m[0].inbounds[$t]) // {}) as $meta |
    [
      ($inb.protocol // ""),
      ($inb.port // 0 | tostring),
      ($inb.listen // "::"),
      ($inb.streamSettings.method // $inb.streamSettings.network // "raw"),
      ($inb.streamSettings.security // "none"),
      ($inb.settings.decryption // "none"),
      ($inb.streamSettings.realitySettings.serverNames[0] // ""),
      ($inb.streamSettings.realitySettings.privateKey // ""),
      ($inb.streamSettings.realitySettings.shortIds[0] // ""),
      ($inb.streamSettings.xhttpSettings.path // ""),
      ($inb.streamSettings.xhttpSettings.host // ""),
      ($meta.enc // ""),
      ($meta.host // ""),
      ($meta.insecure // 0 | tostring),
      ($meta.cert_mode // ""),
      ($meta.cdn_domain // ""),
      ($meta.cdn_port // 443 | tostring),
      ((($inb.settings.users // []) | length) | tostring)
    ] | join("\u001f")
  ' "$cf")
  local proto port listen tr sec dec rsni priv sid path xhost enc mhost insec cmode cdom cport ucnt
  IFS=$'\x1f' read -r proto port listen tr sec dec rsni priv sid path xhost enc mhost insec cmode cdom cport ucnt <<<"$raw"
  [[ -n $proto ]] || { err "未找到入站：$tag"; return 1; }
  local l4; l4=$(proto_l4 "$proto")
  printf "  ${C}▸${N} ${B}%s${N}  ${D}%s · %s/%s · %s 用户${N}\n\n" "$tag" "$(proto_label "$proto")" "$port" "$(l4_label "$l4")" "$ucnt"

  local tls_sni="" pbk=""
  if [[ $proto == vless ]]; then
    local tr_txt; [[ $tr == xhttp ]] && tr_txt="XHTTP" || tr_txt="RAW (Vision)"
    ui_kv "传输模式" "$tr_txt · $(vless_sec_label "$sec" "$dec")"
    if [[ $tr == xhttp ]]; then
      ui_kv "Path" "${path:-/}"
      [[ -n ${cdom:-$xhost} ]] && ui_kv "Host" "${cdom:-$xhost}"
    fi
    if [[ -n $cdom ]]; then
      ui_kv "CDN 域名" "$cdom（边缘端口: $cport）"
    fi
    if [[ -n $dec && $dec != none && -n $enc ]]; then
      ui_kv "加密套件" "$(vless_enc_label "$enc")"
      ((${#enc} <= 200)) && ui_kv "Encryption" "$enc" || ui_kv "Encryption" "已内置于分享链接（ML-KEM-768）"
    fi
    if [[ $sec == reality ]]; then
      pbk=$(xr_x25519_pub "$priv" 2>/dev/null || echo "?")
      ui_kv "SNI" "$rsni"
      ui_kv "PublicKey" "$pbk"
      ui_kv "ShortID" "$sid"
    elif [[ $sec == tls && -z $cdom ]]; then
      tls_sni=$(_tls_sni_of "$tag")
      ui_kv "SNI" "${tls_sni:-?}"
      ui_kv "证书模式" "$([[ $insec == 1 ]] && echo "自签证书 (insecure=1)" || echo "${cmode:-自定义}/正式证书")"
    fi
  elif [[ $proto == hysteria ]]; then
    tls_sni=$(_tls_sni_of "$tag")
    ui_kv "SNI" "${tls_sni:-?}"
    ui_kv "证书模式" "$([[ $insec == 1 ]] && echo "自签证书 (insecure=1)" || echo "${cmode:-自定义}/正式证书")"
  elif [[ $proto == socks ]]; then
    ui_kv "监听范围" "$([[ $listen == 127.0.0.1 ]] && echo "仅本机 127.0.0.1" || echo "公网监听")"
  fi

  local start=0 end=$((ucnt - 1)) ui lnk4 lnk6 lmode
  if [[ -n $only_ui ]]; then
    start=$only_ui; end=$only_ui
  fi
  if [[ -n $cdom ]]; then
    local addrs=() a
    while IFS= read -r a; do
      [[ -n $a ]] && addrs+=("$a")
    done < <(jq -r --arg t "$tag" '(.inbounds[$t].cdn_addrs // [])[]' "$mf")
    ((${#addrs[@]} == 0)) && addrs=("$cdom")
    for ((ui = start; ui <= end; ui++)); do
      echo
      if ((ucnt > 1)); then
        printf "  ${C}── 用户 #%s ──${N}\n" "$((ui + 1))"
      fi
      local ai=1 suf=""
      for a in "${addrs[@]}"; do
        ((${#addrs[@]} > 1)) && suf="-优选$ai" || suf="-CDN"
        lnk4=$(link_build "$tag" "$ui" "$a" "$cport" "$suf")
        printf "  ${D}优选 #%s（%s:%s）${N}\n  ${G}%s${N}\n" "$ai" "$a" "$cport" "$lnk4"
        ((++ai))
      done
    done
  elif [[ -n $mhost ]]; then
    for ((ui = start; ui <= end; ui++)); do
      echo
      printf "  ${D}用户 #%s 连接地址（%s）${N}\n" "$((ui + 1))" "$mhost"
      lnk4=$(link_build "$tag" "$ui" "$mhost")
      printf "  ${G}%s${N}\n" "$lnk4"
    done
  else
    detect_ips
    lmode=$(_listen_mode)
    for ((ui = start; ui <= end; ui++)); do
      echo
      if ((ucnt > 1)); then
        printf "  ${C}── 用户 #%s ──${N}\n" "$((ui + 1))"
      fi
      if [[ $lmode != v4 && -n $PUBIP4 && -n $PUBIP6 ]]; then
        lnk4=$(link_build "$tag" "$ui" "$PUBIP4")
        lnk6=$(link_build "$tag" "$ui" "$PUBIP6")
        printf "  ${D}IPv4 链接${N}\n  ${G}%s${N}\n\n  ${D}IPv6 链接${N}\n  ${G}%s${N}\n" "$lnk4" "$lnk6"
      elif [[ -n $PUBIP4 ]]; then
        lnk4=$(link_build "$tag" "$ui" "$PUBIP4")
        printf "  ${D}IPv4 链接${N}\n  ${G}%s${N}\n" "$lnk4"
      elif [[ $lmode != v4 && -n $PUBIP6 ]]; then
        lnk6=$(link_build "$tag" "$ui" "$PUBIP6")
        printf "  ${D}IPv6 链接${N}\n  ${G}%s${N}\n" "$lnk6"
      else
        warn "未检测到可用公网 IP，以下链接中的 YOUR_IP 请手动替换"
        lnk4=$(link_build "$tag" "$ui" "YOUR_IP")
        printf "  ${G}%s${N}\n" "$lnk4"
      fi
    done
  fi
  if [[ $proto == vless && -n $enc && ${#enc} -gt 200 ]]; then
    echo
    note "ML-KEM-768 分享链接较长，建议直接复制链接导入客户端"
  fi
}

# ── 入站多用户管理 ──
user_menu() { # $1=tag  (在 tx_begin 上下文内调用 -> dirty_var=$2)
  local tag=$1 dirty_var=$2 cf c toast_fn="" toast_msg=""
  while :; do
    cf=$(active_conf)
    title "用户管理 · $tag"
    local lines=() line idx=1
    while IFS= read -r line; do
      [[ -n $line ]] && lines+=("$line")
    done < <(jq -r --arg t "$tag" '
      ([(.inbounds // [])[] | select(.tag == $t)] | .[0] // {}) as $inb |
      ($inb.settings.users // []) | to_entries[] |
      [
        (.key + 1 | tostring),
        (if $inb.protocol == "socks" then (.value.user // "")
         else (.value.email // ("u" + (.key + 1 | tostring))) end),
        (if $inb.protocol == "socks" then "密码: " + (.value.pass // "")
         elif $inb.protocol == "hysteria" then "Auth: " + (.value.auth // "")
         else (.value.id // "") + (if (.value.flow // "") != "" then " (" + .value.flow + ")" else "" end) end)
      ] | join("\u001f")
    ' "$cf")
    local n=${#lines[@]}
    for line in "${lines[@]}"; do
      local ui_n uname uinfo
      IFS=$'\x1f' read -r ui_n uname uinfo <<<"$line"
      printf "    "
      pad_print "[$ui_n]" 5 "$C" "$N"
      pad_print "$uname" 14 "$B" "$N"
      printf "${D}%s${N}\n" "$uinfo"
    done
    echo
    printf "  %s\n" "$RULE"
    printf "  ${D}操作：${N}${C}[1-%s]${N} ${D}链接  ${C}[a]${N} 添加  ${C}[r]${N} 重置  ${C}[d]${N} 删除  ${D}[0/q] 返回${N}\n" "$n"
    show_toast "$toast_fn" "$toast_msg"
    toast_fn=""; toast_msg=""
    if ((n <= 9)); then
      prompt_key || return
      c=$REPLY
    else
      echo
      ask "选项（1-$n / a / r / d / 0/q 返回）" "" || return
      c=$(trim_ws "$REPLY")
    fi
    case $c in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return ;;
      a | A)
        local proto tr
        proto=$(jq -r --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t) | .protocol] | .[0]' "$cf")
        tr=$(jq -r --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t) | (.streamSettings.method // .streamSettings.network // "raw")] | .[0]' "$cf")
        echo
        if [[ $proto == vless ]]; then
          local nu ne="u$((n + 1))"
          ask_valid "新 UUID（r 随机，0/q 取消）" "$(xr_uuid)" valid_uuid "UUID 格式无效" "rand=xr_uuid trim" || continue
          nu=$REPLY
          ask_cred "备注" "$ne" ne || continue
          inb_patch "$tag" --arg id "$nu" --arg em "$ne" --arg tr "$tr" '
            .settings.users += [(if $tr == "xhttp" then {id: $id, email: $em} else {id: $id, flow: "xtls-rprx-vision", email: $em} end)]
          ' && { printf -v "$dirty_var" '%s' 1; toast_fn=ok; toast_msg="已添加用户 $ne"; }
        elif [[ $proto == hysteria ]]; then
          local npw ne="u$((n + 1))"
          ask_cred "新连接密码 (auth)" "$(rnd 16)" npw || continue
          ask_cred "用户备注 (email)" "$ne" ne || continue
          inb_patch "$tag" --arg pw "$npw" --arg em "$ne" '.settings.users += [{auth: $pw, email: $em}]' \
            && { printf -v "$dirty_var" '%s' 1; toast_fn=ok; toast_msg="已添加用户 $ne"; }
        elif [[ $proto == socks ]]; then
          local nu np
          ask_cred "新用户名" "u$(rnd 5)" nu || continue
          ask_cred "新密码" "$(rnd 12)" np || continue
          inb_patch "$tag" --arg u "$nu" --arg p "$np" '.settings.users += [{user: $u, pass: $p}]' \
            && { printf -v "$dirty_var" '%s' 1; toast_fn=ok; toast_msg="已添加 SOCKS 用户 $nu"; }
        fi
        ;;
      r | R)
        local target_ui=""
        if ((n == 1)); then
          target_ui=0
        else
          ask_c "重置用户编号 [1-$n]（0/q 取消）" "" || continue
          [[ $REPLY =~ ^[0-9]+$ ]] && ((10#$REPLY >= 1 && 10#$REPLY <= n)) || { toast_fn=err; toast_msg="编号无效"; continue; }
          target_ui=$((10#$REPLY - 1))
        fi
        local proto
        proto=$(jq -r --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t) | .protocol] | .[0]' "$cf")
        if [[ $proto == vless ]]; then
          inb_patch "$tag" --argjson ui "$target_ui" --arg id "$(xr_uuid)" '.settings.users[$ui].id = $id' \
            && { printf -v "$dirty_var" '%s' 1; toast_fn=ok; toast_msg="已重置用户 #$((target_ui + 1)) UUID"; }
        elif [[ $proto == hysteria ]]; then
          inb_patch "$tag" --argjson ui "$target_ui" --arg pw "$(rnd 16)" '.settings.users[$ui].auth = $pw' \
            && { printf -v "$dirty_var" '%s' 1; toast_fn=ok; toast_msg="已重置用户 #$((target_ui + 1)) 密码"; }
        elif [[ $proto == socks ]]; then
          inb_patch "$tag" --argjson ui "$target_ui" --arg pw "$(rnd 12)" '.settings.users[$ui].pass = $pw' \
            && { printf -v "$dirty_var" '%s' 1; toast_fn=ok; toast_msg="已重置用户 #$((target_ui + 1)) 密码"; }
        fi
        ;;
      d | D)
        if ((n <= 1)); then
          toast_fn=warn; toast_msg="至少保留 1 个用户"
          continue
        fi
        ask_c "删除用户编号 [1-$n]（0/q 取消）" "" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((10#$REPLY >= 1 && 10#$REPLY <= n)) || { toast_fn=err; toast_msg="编号无效"; continue; }
        local dui=$((10#$REPLY - 1))
        inb_patch "$tag" --argjson ui "$dui" 'del(.settings.users[$ui])' \
          && { printf -v "$dirty_var" '%s' 1; toast_fn=ok; toast_msg="已删除用户 #$((dui + 1))"; }
        ;;
      [1-9] | [1-9][0-9])
        if ((10#$c <= n)); then
          title "用户分享链接"
          show_inbound_links "$tag" "$((10#$c - 1))"
          pause
        else
          toast_fn=err; toast_msg="无效编号"
        fi
        ;;
      *) toast_fn=err; toast_msg="无效按键" ;;
    esac
  done
}

# ── 编辑入站 ──
inb_edit() { # $1=tag [$2=out_toast_var]
  local tag=$1 _ie_tvar=${2:-} dirty=0 cf mf c toast_fn="" toast_msg=""
  tx_begin || return 1
  while :; do
    cf=$(active_conf); mf=$(active_meta)
    local raw
    raw=$(jq -r --arg t "$tag" --slurpfile m "$mf" '
      ([(.inbounds // [])[] | select(.tag == $t)] | .[0] // {}) as $inb |
      (($m[0].inbounds[$t]) // {}) as $meta |
      [
        ($inb.protocol // ""),
        ($inb.port // 0 | tostring),
        ($inb.listen // "::"),
        ($inb.streamSettings.method // $inb.streamSettings.network // "raw"),
        ($inb.streamSettings.security // "none"),
        ($inb.settings.decryption // "none"),
        ($inb.streamSettings.realitySettings.serverNames[0] // ""),
        ($inb.streamSettings.realitySettings.shortIds[0] // ""),
        ($inb.streamSettings.xhttpSettings.path // ""),
        ($inb.streamSettings.xhttpSettings.host // ""),
        ($meta.enc // ""),
        ($meta.host // ""),
        ($meta.insecure // 0 | tostring),
        ($meta.cdn_domain // ""),
        ($meta.cdn_port // 443 | tostring),
        (($meta.cdn_addrs // []) | join(",")),
        ((($inb.settings.users // []) | length) | tostring)
      ] | join("\u001f")
    ' "$cf")
    local proto port listen tr sec dec rsni sid path xhost enc mhost insec cdom cport caddrs ucnt
    IFS=$'\x1f' read -r proto port listen tr sec dec rsni sid path xhost enc mhost insec cdom cport caddrs ucnt <<<"$raw"

    local title_txt="编辑入站 · $tag"
    ((dirty)) && title_txt+="  ${Y}[未保存]${N}"
    title "$title_txt"

    local FIELDS=()
    if [[ $proto == vless ]]; then
      local tr_disp sec_disp venc_disp cdn_disp
      [[ $tr == xhttp ]] && tr_disp="XHTTP" || tr_disp="RAW (Vision)"
      case $sec in
        reality) sec_disp="Reality" ;;
        tls) sec_disp="TLS" ;;
        *) sec_disp="无外层加密 (none)" ;;
      esac
      [[ -n $dec && $dec != none ]] && venc_disp=$(vless_enc_label "${enc:-$dec}") || venc_disp="已关闭"
      FIELDS=("port:监听端口:$port" "users:用户管理:${ucnt} 个用户" "transport:传输方式:$tr_disp" "security:传输安全:$sec_disp" "vlessenc:VLESS 加密:$venc_disp")
      [[ $tr == xhttp ]] && FIELDS+=("path:XHTTP 路径:${path:-/}" "xhost:XHTTP Host:${xhost:-不限}")
      if [[ $tr == xhttp || -n $cdom ]]; then
        if [[ -n $cdom ]]; then
          local c_cnt=0
          [[ -n $caddrs ]] && c_cnt=$(awk -F',' '{print NF}' <<<"$caddrs")
          cdn_disp="$cdom :$cport (${c_cnt}优选)"
        else
          cdn_disp="未启用"
        fi
        FIELDS+=("cdn:CDN / 优选:$cdn_disp")
      fi
      if [[ $sec == reality ]]; then
        FIELDS+=("sni:Reality 伪装域名:$rsni" "sid:ShortID:$sid" "reality:Reality 密钥:重新生成")
      elif [[ $sec == tls ]]; then
        local csni; csni=$(_tls_sni_of "$tag")
        FIELDS+=("cert:TLS 证书:$([[ $insec == 1 ]] && echo "自签 (${csni})" || echo "${csni:-自定义/ACME}")")
      fi
    elif [[ $proto == hysteria ]]; then
      local csni; csni=$(_tls_sni_of "$tag")
      FIELDS=("port:监听端口:$port" "users:用户管理:${ucnt} 个用户" "cert:TLS 证书:$([[ $insec == 1 ]] && echo "自签 (${csni})" || echo "${csni:-自定义/ACME}")")
    elif [[ $proto == socks ]]; then
      FIELDS=("port:监听端口:$port" "users:用户管理:${ucnt} 个用户" "listen:监听范围:$([[ $listen == 127.0.0.1 ]] && echo "仅本机 127.0.0.1" || echo "公网监听")")
    fi

    local i=1 f k lbl val
    for f in "${FIELDS[@]}"; do
      k=${f%%:*}
      lbl=${f#*:}; val=${lbl#*:}; lbl=${lbl%%:*}
      printf "    "
      pad_print "[$i]" 5 "$C" "$N"
      pad_print "$lbl" 18
      printf "${D}%s${N}\n" "$val"
      ((i++))
    done
    echo
    printf "  %s\n" "$RULE"
    if ((dirty)); then
      printf "  ${C}[1-%s]${N} 修改  ${G}[s]${N} 保存  ${D}[0/q] 放弃${N}\n" "${#FIELDS[@]}"
    else
      printf "  ${C}[1-%s]${N} 修改  ${D}[0/q] 返回${N}\n" "${#FIELDS[@]}"
    fi
    show_toast "$toast_fn" "$toast_msg"
    toast_fn=""; toast_msg=""
    if ((${#FIELDS[@]} <= 9)); then
      prompt_key || { tx_rollback "已取消修改"; return; }
      c=$REPLY
    else
      echo
      ask "选项（1-${#FIELDS[@]}，$( ((dirty)) && echo 's 保存，' )0/q 返回）" "" || { tx_rollback "已取消修改"; return; }
      c=$(trim_ws "$REPLY")
    fi
    case $c in
      "" | ENTER) continue ;;
      0 | q | Q | ESC)
        if ((dirty)); then
          confirm "当前有未保存的修改，确认放弃？" || continue
        fi
        tx_rollback ""
        return
        ;;
      s | S)
        ((dirty)) && break
        toast_fn=err; toast_msg="当前没有未保存的修改"
        ;;
      [1-9] | [1-9][0-9])
        if ((10#$c > ${#FIELDS[@]})); then
          toast_fn=err; toast_msg="无效选项"
          continue
        fi
        k=${FIELDS[$((10#$c - 1))]%%:*}
        echo
        case $k in
          port)
            local np l4; l4=$(proto_l4 "$proto")
            ask_port "$l4" np "$port" "$tag" || continue
            inb_patch "$tag" --argjson p "$np" '.port = $p' && { dirty=1; toast_fn=note; toast_msg="端口已更新为 $np"; }
            ;;
          users)
            user_menu "$tag" dirty
            ;;
          listen)
            printf "    ${C}[1]${N}  公网监听\n    ${C}[2]${N}  仅本机 127.0.0.1\n    ${D}[0]  取消${N}\n"
            local nloc=""
            while :; do
              prompt_key || break
              case $REPLY in
                "") continue ;;
                0 | q | Q | ESC) break ;;
                1) nloc=0; break ;;
                2) nloc=1; break ;;
                *) err "无效选项" ;;
              esac
            done
            [[ -n $nloc ]] || continue
            local base_obj cur_m
            base_obj=$(jq -c --arg t "$tag" '[(.inbounds // [])[] | select(.tag == $t)] | .[0] | del(.listen)' "$cf")
            cur_m=$(jq -c --arg t "$tag" '(.inbounds[$t] // {})' "$mf")
            if ((nloc == 1)); then
              cur_m=$(jq -c '.host = "127.0.0.1"' <<<"$cur_m")
            else
              cur_m=$(jq -c 'del(.host)' <<<"$cur_m")
            fi
            inb_upsert "$base_obj" "$cur_m" "$nloc" && { dirty=1; toast_fn=note; toast_msg="监听范围已更新"; }
            ;;
          transport)
            local ntr=""
            pick_vless_tr "$tr" ntr || continue
            [[ $ntr == "$tr" ]] && continue
            if [[ $ntr == xhttp ]]; then
              local np nx=""
              ask_path "XHTTP 路径（0 取消）" "${path:-/$(rnd 8)}" np || continue
              ask_valid "XHTTP Host（留空不限，0 取消）" "" valid_sni "Host 格式无效" "empty_ok trim" || continue
              nx=$REPLY
              inb_patch "$tag" --arg p "$np" --arg h "$nx" '
                .streamSettings.method = "xhttp"
                | del(.streamSettings.network)
                | .streamSettings.xhttpSettings = ({path: $p} + (if $h != "" then {host: $h} else {} end))
                | .settings.users = [(.settings.users // [])[] | del(.flow)]
              ' && { dirty=1; toast_fn=note; toast_msg="传输方式已切换为 XHTTP"; }
            else
              inb_patch "$tag" '
                .streamSettings.method = "raw"
                | del(.streamSettings.network, .streamSettings.xhttpSettings)
                | .settings.users = [(.settings.users // [])[] | . + {flow: "xtls-rprx-vision"}]
              ' && { dirty=1; toast_fn=note; toast_msg="传输方式已切换为 RAW (Vision)"; }
            fi
            ;;
          path)
            local np
            ask_path "新路径（0 取消）" "${path:-/}" np "reject_same" || continue
            inb_patch "$tag" --arg p "$np" '.streamSettings.xhttpSettings.path = $p' \
              && { dirty=1; toast_fn=note; toast_msg="路径已更新为 $np"; }
            ;;
          xhost)
            ask_valid "新 XHTTP Host（输入 - 清空，0 取消）" "$xhost" valid_sni "Host 格式无效" "reject_same clear_dash trim" || continue
            if [[ -z $REPLY ]]; then
              inb_patch "$tag" 'del(.streamSettings.xhttpSettings.host)' && { dirty=1; toast_fn=note; toast_msg="已清空 XHTTP Host 限制"; }
            else
              inb_patch "$tag" --arg h "$REPLY" '.streamSettings.xhttpSettings.host = $h' && { dirty=1; toast_fn=note; toast_msg="XHTTP Host 已更新"; }
            fi
            ;;
          security)
            local nsec="" ndec=$dec nenc=$enc nsni="" npriv="" npub="" nsid="" ncrt="" nkeyf="" nhost="" ninsec=0 ncmode="" rc=0
            pick_vless_sec "$sec" nsec || continue
            [[ $nsec == "$sec" ]] && continue
            if [[ $nsec == none && ($ndec == none || -z $ndec) ]]; then
              echo
              warn "将传输安全设为 none 且未开启 VLESS Encryption，连接将为明文"
              if confirm "是否同时启用 VLESS Encryption 以保障传输安全？"; then
                pick_vless_enc "$nsec" ndec nenc || rc=$?
                ((rc == 0)) || { ((rc != 2)) && pause; continue; }
              fi
            elif [[ $nsec == none && -n $ndec && $ndec != none && $nenc == *.native.* ]]; then
              echo
              warn "当前密钥为 native 外观，无外层 TLS / Reality 保护时建议使用 random 外观"
              if confirm "是否自动将加密外观切换为 random（客户端需同步更新）？"; then
                [[ $ndec =~ ^([^.]+)\.native\.(.+)$ ]] && ndec="${BASH_REMATCH[1]}.random.${BASH_REMATCH[2]}"
                [[ $nenc =~ ^([^.]+)\.native\.(.+)$ ]] && nenc="${BASH_REMATCH[1]}.random.${BASH_REMATCH[2]}"
              fi
            fi
            if [[ $nsec == reality && $sec != reality ]]; then
              echo
              ask_sni "Reality 伪装域名（0 取消）" nsni "${rsni:-$DEFAULT_SNI}" || continue
              check_reality_sni "$nsni"
              xr_x25519_gen npriv npub || { pause; continue; }
              nsid=$(xr_sid)
            elif [[ $nsec == tls && $sec != tls ]]; then
              echo
              cert_pick 1 "${rsni:-$DEFAULT_SNI}" nsni ncrt nkeyf nhost ninsec ncmode || rc=$?
              ((rc == 0)) || { ((rc != 2)) && pause; continue; }
            fi
            inb_patch "$tag" \
              --arg sec "$nsec" --arg dec "$ndec" \
              --arg nsni "$nsni" --arg priv "$npriv" --arg sid "$nsid" \
              --arg crt "$ncrt" --arg kf "$nkeyf" '
              .settings.decryption = $dec
              | .streamSettings.security = $sec
              | (if $sec == "reality" then
                   del(.streamSettings.tlsSettings)
                   | (if $nsni != "" then .streamSettings.realitySettings = {show: false, target: ($nsni + ":443"), serverNames: [$nsni], privateKey: $priv, shortIds: [$sid]} else . end)
                 elif $sec == "tls" then
                   del(.streamSettings.realitySettings)
                   | (if $crt != "" then .streamSettings.tlsSettings = {minVersion: "1.2", alpn: ["h2", "http/1.1"], certificates: [{certificateFile: $crt, keyFile: $kf}]} else . end)
                 else
                   del(.streamSettings.realitySettings, .streamSettings.tlsSettings)
                 end)
            ' || continue
            meta_mut --arg t "$tag" --arg sec "$nsec" --arg dec "$ndec" --arg enc "$nenc" \
              --arg host "$nhost" --arg cmode "$ncmode" --argjson insec "$ninsec" '
              .inbounds[$t] = (
                ((.inbounds[$t] // {})
                 | (if ($dec != "none" and $dec != "") then .enc = $enc else del(.enc) end)
                 | (if $sec == "tls" then
                      (if $cmode != "" then . + {cert_mode: $cmode, insecure: $insec} + (if $host != "" then {host: $host} else del(.host) end) else . end)
                    else del(.cert_mode, .insecure, .host) end))
              )
              | if (.inbounds[$t] | length) == 0 then del(.inbounds[$t]) else . end
            ' && { dirty=1; toast_fn=note; toast_msg="传输安全已切换为 $nsec"; }
            ;;
          vlessenc)
            local ndec="" nenc="" rc=0 act=regen
            if [[ -n $dec && $dec != none ]]; then
              printf "    ${C}[1]${N}  重新生成 VLESS Encryption 密钥  ${D}回车默认${N}\n"
              printf "    ${C}[2]${N}  关闭 VLESS Encryption (none)\n"
              printf "    ${D}[0]  取消${N}\n"
              act=""
              while :; do
                prompt_key || break
                case $REPLY in
                  "") continue ;;
                  0 | q | Q | ESC) break ;;
                  1 | ENTER) act=regen; break ;;
                  2) act=disable; break ;;
                  *) err "无效选项" ;;
                esac
              done
              [[ -n $act ]] || continue
            fi
            if [[ $act == disable ]]; then
              inb_patch "$tag" '.settings.decryption = "none"' \
                && meta_mut --arg t "$tag" 'if .inbounds[$t] then .inbounds[$t] |= del(.enc) | if (.inbounds[$t] | length) == 0 then del(.inbounds[$t]) else . end else . end' \
                && { dirty=1; toast_fn=note; toast_msg="已关闭 VLESS Encryption"; }
            else
              pick_vless_enc "$sec" ndec nenc || rc=$?
              ((rc == 0)) || { ((rc != 2)) && pause; continue; }
              inb_patch "$tag" --arg dec "$ndec" '.settings.decryption = $dec' \
                && meta_mut --arg t "$tag" --arg enc "$nenc" '.inbounds[$t].enc = $enc' \
                && { dirty=1; toast_fn=note; toast_msg="已启用/更新 VLESS Encryption 密钥"; }
            fi
            ;;
          sni)
            local nsni=""
            ask_sni "新 Reality 伪装域名（0 取消）" nsni "$rsni" "reject_same" || continue
            check_reality_sni "$nsni"
            inb_patch "$tag" --arg s "$nsni" '.streamSettings.realitySettings.target = ($s + ":443") | .streamSettings.realitySettings.serverNames = [$s]' \
              && { dirty=1; toast_fn=note; toast_msg="Reality SNI 已更新为 $nsni"; }
            ;;
          sid)
            ask_valid "新 ShortID（输入 r 随机，偶数十六进制 2-16 位，0 取消）" "$sid" valid_sid "ShortID 格式无效" "reject_same rand=xr_sid trim" || continue
            inb_patch "$tag" --arg s "$REPLY" '.streamSettings.realitySettings.shortIds = [$s]' \
              && { dirty=1; toast_fn=note; toast_msg="ShortID 已更新"; }
            ;;
          reality)
            local npriv="" npub="" nsid=""
            xr_x25519_gen npriv npub || { pause; continue; }
            nsid=$(xr_sid)
            inb_patch "$tag" --arg p "$npriv" --arg s "$nsid" '.streamSettings.realitySettings.privateKey = $p | .streamSettings.realitySettings.shortIds = [$s]' \
              && { dirty=1; toast_fn=note; toast_msg="已重新生成 Reality 密钥对与 ShortID"; }
            ;;
          cert)
            local nsni="" ncrt="" nkf="" nhost="" ninsec=0 ncmode="" rc=0
            cert_pick 1 "$(_tls_sni_of "$tag" || echo "$DEFAULT_SNI")" nsni ncrt nkf nhost ninsec ncmode || rc=$?
            ((rc == 0)) || { ((rc != 2)) && pause; continue; }
            inb_patch "$tag" --arg c "$ncrt" --arg k "$nkf" '.streamSettings.tlsSettings.certificates = [{certificateFile: $c, keyFile: $k}]' \
              && meta_mut --arg t "$tag" --arg host "$nhost" --arg cm "$ncmode" --argjson insec "$ninsec" '
                .inbounds[$t] = ((.inbounds[$t] // {}) + {cert_mode: $cm, insecure: $insec} | if $host != "" then .host = $host else del(.host) end)
              ' && { dirty=1; toast_fn=note; toast_msg="TLS 证书已更新"; }
            ;;
          cdn)
            if [[ -n $cdom ]]; then
              printf "    ${C}[1]${N}  修改优选地址    ${C}[3]${N}  修改边缘端口\n"
              printf "    ${C}[2]${N}  修改 CDN 域名   ${C}[4]${N}  关闭 CDN 模式\n"
              printf "    ${D}[0]  取消${N}\n"
              local cact=""
              while :; do
                prompt_key || break
                case $REPLY in
                  "") continue ;;
                  0 | q | Q | ESC) break ;;
                  1) cact=addrs; break ;;
                  2) cact=dom; break ;;
                  3) cact=port; break ;;
                  4) cact=off; break ;;
                  *) err "无效选项" ;;
                esac
              done
              case $cact in
                addrs)
                  ask_valid "优选地址（逗号分隔，- 清空，0/q 取消）" "$caddrs" valid_cdn_addrs "包含无效 IP 或域名" "empty_ok clear_dash trim" || continue
                  local aj; aj=$(_cdn_addrs_json "$REPLY")
                  meta_mut --arg t "$tag" --argjson a "$aj" '.inbounds[$t].cdn_addrs = $a' \
                    && { dirty=1; toast_fn=note; toast_msg="优选地址已更新"; }
                  ;;
                dom)
                  local ndom=""
                  ask_sni "新 CDN 域名（0/q 取消）" ndom "$cdom" "reject_same" || continue
                  meta_mut --arg t "$tag" --arg d "$ndom" '.inbounds[$t].cdn_domain = $d' \
                    && { [[ $tr == xhttp ]] && inb_patch "$tag" --arg h "$ndom" '.streamSettings.xhttpSettings.host = $h' || true; } \
                    && { dirty=1; toast_fn=note; toast_msg="CDN 域名已更新为 $ndom"; }
                  ;;
                port)
                  ask_valid "边缘连接端口（0/q 取消）" "$cport" valid_port "端口无效" "trim" || continue
                  meta_mut --arg t "$tag" --argjson p "$((10#$REPLY))" '.inbounds[$t].cdn_port = $p' \
                    && { dirty=1; toast_fn=note; toast_msg="边缘端口已更新为 $((10#$REPLY))"; }
                  ;;
                off)
                  meta_mut --arg t "$tag" 'if .inbounds[$t] then .inbounds[$t] |= del(.cdn_domain, .cdn_port, .cdn_addrs) | if (.inbounds[$t] | length) == 0 then del(.inbounds[$t]) else . end else . end' \
                    && { dirty=1; toast_fn=note; toast_msg="已关闭 CDN 模式"; }
                  ;;
              esac
            else
              local ndom="" ncp=443 naj
              ask_sni "CDN 域名（0/q 取消）" ndom "${xhost:-$DEFAULT_SNI}" || continue
              ask_valid "边缘连接端口" "443" valid_port "端口无效" "trim" || continue
              ncp=$((10#$REPLY))
              ask_valid "优选地址（逗号分隔，可留空）" "" valid_cdn_addrs "包含无效 IP 或域名" "empty_ok trim" || continue
              naj=$(_cdn_addrs_json "$REPLY")
              meta_mut --arg t "$tag" --arg d "$ndom" --argjson p "$ncp" --argjson a "$naj" '
                .inbounds[$t] = ((.inbounds[$t] // {}) + {cdn_domain: $d, cdn_port: $p, cdn_addrs: $a})
              ' && { [[ $tr == xhttp ]] && inb_patch "$tag" --arg h "$ndom" '.streamSettings.xhttpSettings.host = $h' || true; } \
                && { dirty=1; toast_fn=note; toast_msg="已启用 CDN：$ndom"; }
            fi
            ;;
        esac
        ;;
      *) toast_fn=err; toast_msg="无效按键" ;;
    esac
  done
  echo
  if tx_commit; then
    [[ -n $_ie_tvar ]] && printf -v "$_ie_tvar" '%s' "入站 $tag 已更新"
  else
    tx_rollback "配置校验或启动失败，已回滚全部修改"
    pause
  fi
}

# ── 入站管理菜单 ──
_pick_managed_inbound() { # $1=prompt $2=tag_var $3=kind_var [$4=include_unmanaged(0|1)]
  local _pmi_prompt=$1 _pmi_inc=${4:-0} _pmi_lines=() _pmi_line _pmi_tags=() _pmi_kinds=()
  while IFS= read -r _pmi_line; do
    [[ -n $_pmi_line ]] && _pmi_lines+=("$_pmi_line")
  done < <(inb_list_json)
  for _pmi_line in "${_pmi_lines[@]}"; do
    local _pmi_t _pmi_k
    IFS=$'\x1f' read -r _pmi_t _pmi_k _ <<<"$_pmi_line"
    [[ $_pmi_inc == 0 && $_pmi_k == unmanaged ]] && continue
    _pmi_tags+=("$_pmi_t"); _pmi_kinds+=("$_pmi_k")
  done
  local _pmi_n=${#_pmi_tags[@]}
  ((_pmi_n > 0)) || { err "暂无可操作的入站"; return 1; }
  echo
  local _pmi_i
  for ((_pmi_i = 0; _pmi_i < _pmi_n; _pmi_i++)); do
    printf "    ${C}[%s]${N}  %s  ${D}(%s)${N}\n" "$((_pmi_i + 1))" "${_pmi_tags[$_pmi_i]}" "$(proto_label "${_pmi_kinds[$_pmi_i]}")"
  done
  if ((_pmi_n <= 9)); then
    echo
    printf "  ${D}%s [1-%s]%s  [0/q] 返回${N}" "$_pmi_prompt" "$_pmi_n" "$( ((_pmi_n == 1)) && echo '（回车默认 1）' )"
    while :; do
      prompt_key || return 1
      case $REPLY in
        "") continue ;;
        0 | q | Q | ESC) return 1 ;;
        ENTER) ((_pmi_n == 1)) && { printf -v "$2" '%s' "${_pmi_tags[0]}"; printf -v "$3" '%s' "${_pmi_kinds[0]}"; return 0; } ;;
        [1-9])
          if ((REPLY <= _pmi_n)); then
            printf -v "$2" '%s' "${_pmi_tags[$((REPLY - 1))]}"
            printf -v "$3" '%s' "${_pmi_kinds[$((REPLY - 1))]}"
            return 0
          fi
          ;;
      esac
      err "请输入 1-$_pmi_n"
    done
  else
    echo
    while :; do
      ask_c "$_pmi_prompt（1-$_pmi_n，0/q 返回）" "" || return 1
      if [[ $REPLY =~ ^[0-9]{1,4}$ ]] && ((10#$REPLY >= 1 && 10#$REPLY <= _pmi_n)); then
        printf -v "$2" '%s' "${_pmi_tags[$((10#$REPLY - 1))]}"
        printf -v "$3" '%s' "${_pmi_kinds[$((10#$REPLY - 1))]}"
        return 0
      fi
      err "编号无效"
    done
  fi
}

inb_add_menu() {
  local c toast_msg="" ptype="" plabel="" tag="" rc=0
  while :; do
    title "添加节点"
    printf "    ${C}[1]${N}  "; pad_print "VLESS Reality" 17; printf "${D}免证书 · Vision（推荐）${N}\n"
    printf "    ${C}[2]${N}  "; pad_print "VLESS XHTTP CDN" 17; printf "${D}套 Cloudflare / 优选 IP${N}\n"
    printf "    ${C}[3]${N}  "; pad_print "Hysteria2" 17; printf "${D}QUIC + TLS${N}\n"
    printf "    ${C}[4]${N}  "; pad_print "SOCKS5" 17; printf "${D}账号密码 · 支持仅本机${N}\n"
    printf "    ${C}[5]${N}  "; pad_print "VLESS 自定义" 17; printf "${D}传输/安全/加密全手动${N}\n"
    echo
    printf "    ${D}[0]  返回${N}\n"
    show_toast err "$toast_msg"
    toast_msg=""
    prompt_key || return
    c=$REPLY
    case $c in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return ;;
      1) ptype=reality; plabel="VLESS Reality"; break ;;
      2) ptype=cdn; plabel="VLESS XHTTP CDN"; break ;;
      3) ptype=hysteria2; plabel="Hysteria2"; break ;;
      4) ptype=socks; plabel="SOCKS5"; break ;;
      5) ptype=vless; plabel="VLESS 自定义"; break ;;
      *) toast_msg="无效选项，请按 1-5" ;;
    esac
  done

  title "添加 $plabel"
  info "回车采用默认值，0/q/Esc 取消"
  tx_begin || return
  case $ptype in
    reality) wizard_add_preset_reality tag || rc=$? ;;
    cdn) wizard_add_cdn tag || rc=$? ;;
    hysteria2) wizard_add_hy2 tag || rc=$? ;;
    socks) wizard_add_socks tag || rc=$? ;;
    vless) wizard_add_vless tag || rc=$? ;;
  esac
  if ((rc == 2)); then
    tx_rollback ""
    return
  elif ((rc != 0)); then
    tx_rollback ""
    pause
    return
  fi
  echo
  if tx_commit; then
    echo
    show_inbound_links "$tag"
  else
    tx_rollback "配置未生效，已撤销本次添加"
  fi
  pause
}

# ───────── 9. 出站与路由编排 ─────────
out_menu() {
  local c toast_fn="" toast_msg="" cf
  while :; do
    title "出站管理"
    cf=$(active_conf)
    local lines=() line
    while IFS= read -r line; do
      [[ -n $line ]] && lines+=("$line")
    done < <(jq -r '
      (.outbounds // []) | to_entries[] |
      .value as $o |
      [
        (.key + 1 | tostring),
        ($o.tag // "(untagged)"),
        ($o.protocol // "?"),
        (if $o.protocol == "freedom" then
           "策略: " + ($o.streamSettings.sockopt.domainStrategy // "AsIs")
         elif $o.protocol == "blackhole" then "丢弃流量"
         elif $o.protocol == "socks" then
           ($o.settings.address // $o.settings.servers[0].address // "?") + ":" + (($o.settings.port // $o.settings.servers[0].port // 0) | tostring)
         elif $o.protocol == "vless" then
           ($o.settings.address // "?") + ":" + (($o.settings.port // 0) | tostring) + " · " + ($o.streamSettings.security // "none")
         elif $o.protocol == "hysteria" then
           ($o.settings.address // "?") + ":" + (($o.settings.port // 0) | tostring) + " · QUIC"
         else "自定义出站" end)
      ] | join("\u001f")
    ' "$cf")
    local i t p s
    for line in "${lines[@]}"; do
      IFS=$'\x1f' read -r i t p s <<<"$line"
      printf "  "
      pad_print "$i" 4 "$C" "$N"
      pad_print "$t" 15 "$B" "$N"
      pad_print "$p" 11
      printf "${D}%s${N}\n" "$s"
    done
    echo
    printf "  %s\n" "$RULE"
    printf "    ${C}[1]${N}  调整 direct IP 策略   ${C}[3]${N}  删除出站\n"
    printf "    ${C}[2]${N}  新增代理出站          ${D}[0]  返回${N}\n"
    show_toast "$toast_fn" "$toast_msg"
    toast_fn=""; toast_msg=""
    prompt_key || return
    c=$REPLY
    case $c in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return ;;
      1)
        echo
        printf "    ${D}direct IP 解析偏好：${N}\n"
        printf "    ${C}[1]${N}  AsIs       ${D}系统默认${N}\n"
        printf "    ${C}[2]${N}  UseIPv4v6  ${D}优先 IPv4${N}\n"
        printf "    ${C}[3]${N}  UseIPv6v4  ${D}优先 IPv6${N}\n"
        printf "    ${C}[4]${N}  UseIPv4    ${D}仅 IPv4${N}\n"
        printf "    ${C}[5]${N}  UseIPv6    ${D}仅 IPv6${N}\n"
        printf "    ${D}[0]  取消${N}\n"
        local ds=""
        while :; do
          prompt_key || break
          case $REPLY in
            "") continue ;;
            0 | q | Q | ESC) break ;;
            1) ds=AsIs; break ;;
            2) ds=UseIPv4v6; break ;;
            3) ds=UseIPv6v4; break ;;
            4) ds=UseIPv4; break ;;
            5) ds=UseIPv6; break ;;
            *) err "无效选项" ;;
          esac
        done
        [[ -n $ds ]] || continue
        tx_begin || continue
        cfg_mut --arg ds "$ds" '
          .outbounds = [(.outbounds // [])[] |
            if .tag == "direct" then
              if $ds == "AsIs" then
                del(.streamSettings.sockopt.domainStrategy)
                | if (.streamSettings.sockopt? | length) == 0 then del(.streamSettings.sockopt) else . end
                | if (.streamSettings? | length) == 0 then del(.streamSettings) else . end
              else .streamSettings.sockopt.domainStrategy = $ds end
            else . end]
        ' && tx_commit && { toast_fn=ok; toast_msg="direct 策略已更新为 $ds"; } || { tx_rollback "更新失败"; pause; }
        ;;
      2)
        echo
        printf "    ${D}出站协议：${N}\n"
        printf "    ${C}[1]${N}  VLESS      ${D}RAW/XHTTP · Reality/TLS/none${N}\n"
        printf "    ${C}[2]${N}  Hysteria2  ${D}QUIC + TLS${N}\n"
        printf "    ${C}[3]${N}  SOCKS5     ${D}本地 WARP / 隧道${N}\n"
        printf "    ${D}[0]  取消${N}\n"
        local op=""
        while :; do
          prompt_key || break
          case $REPLY in
            "") continue ;;
            0 | q | Q | ESC) break ;;
            1) op=vless; break ;;
            2) op=hysteria2; break ;;
            3) op=socks; break ;;
            *) err "无效选项" ;;
          esac
        done
        [[ -n $op ]] || continue
        local otag="" oaddr="" oport="" oobj=""
        ask_valid "出站 Tag（唯一标识，如 warp）" "out-${op}" valid_tag "Tag 须为字母数字及 ._- 组合" "trim" || continue
        otag=$REPLY
        if jq -e --arg t "$otag" 'any((.outbounds // [])[]; .tag == $t)' "$cf" >/dev/null 2>&1; then
          toast_fn=err; toast_msg="Tag $otag 已存在"
          continue
        fi
        ask_valid "服务器地址 (IP 或域名)" "127.0.0.1" valid_host_or_ip "地址格式无效" "trim" || continue
        oaddr=$REPLY
        ask_valid "端口" "40000" valid_port "端口无效" "trim" || continue
        oport=$((10#$REPLY))
        if [[ $op == socks ]]; then
          local ou="" opw=""
          ask_c "用户名（无认证请留空）" "" || continue
          ou=$(trim_ws "$REPLY")
          [[ -n $ou ]] && { ask_cred "密码" "" opw || continue; }
          oobj=$(jq -n --arg t "$otag" --arg a "$oaddr" --argjson p "$oport" --arg u "$ou" --arg pw "$opw" '
            {protocol: "socks", tag: $t, settings: ({address: $a, port: $p} + (if $u != "" then {user: $u, pass: $pw} else {} end))}
          ')
        elif [[ $op == hysteria2 ]]; then
          local opw="" osni="" opcs=""
          ask_cred "连接密码 (auth)" "" opw || continue
          ask_sni "TLS SNI" osni "$(valid_sni "$oaddr" && echo "$oaddr" || echo "$DEFAULT_SNI")" || continue
          ask_valid "自签证书 SHA256 指纹（可选，正式证书请留空）" "" valid_sha256 "须为 64 位十六进制 SHA256" "empty_ok trim" || continue
          opcs=${REPLY,,}
          oobj=$(jq -n --arg t "$otag" --arg a "$oaddr" --argjson p "$oport" --arg pw "$opw" --arg sni "$osni" --arg pcs "$opcs" '
            {
              protocol: "hysteria", tag: $t,
              settings: {version: 2, address: $a, port: $p},
              streamSettings: {
                method: "hysteria", security: "tls",
                tlsSettings: ({serverName: $sni, alpn: ["h3"]} + (if $pcs != "" then {pinnedPeerCertSha256: $pcs} else {} end)),
                hysteriaSettings: {version: 2, auth: $pw}
              }
            }
          ')
        else
          local oid="" oenc="none" otr="" osec="" osni="" opbk="" osid="" opcs="" opath="" ohost=""
          ask_valid "用户 UUID" "" valid_uuid "UUID 格式无效" "trim" || continue
          oid=$REPLY
          echo
          printf "    ${D}传输方式：${N}\n"
          pick_vless_tr "raw" otr || continue
          echo
          printf "    ${D}传输安全：${N}\n"
          pick_vless_sec "reality" osec || continue
          echo
          ask_c "VLESS Encryption 密钥（不开启请直接回车留空）" "" || continue
          [[ -n $(trim_ws "$REPLY") ]] && oenc=$(trim_ws "$REPLY")
          if [[ $osec == reality ]]; then
            ask_sni "SNI" osni "$DEFAULT_SNI" || continue
            ask_cred "PublicKey (pbk)" "" opbk || continue
            ask_valid "ShortID (sid，可留空)" "" valid_sid "ShortID 须为偶数十六进制" "empty_ok trim" || continue
            osid=$REPLY
          elif [[ $osec == tls ]]; then
            ask_sni "SNI" osni "$(valid_sni "$oaddr" && echo "$oaddr" || echo "$DEFAULT_SNI")" || continue
            ask_valid "自签证书 SHA256 指纹（可选，正式证书请留空）" "" valid_sha256 "须为 64 位十六进制 SHA256" "empty_ok trim" || continue
            opcs=${REPLY,,}
          fi
          if [[ $otr == xhttp ]]; then
            ask_path "XHTTP 路径" "/" opath || continue
            ask_valid "XHTTP Host（留空不限）" "" valid_sni "Host 无效" "empty_ok trim" || continue
            ohost=$REPLY
          fi
          oobj=$(jq -n --arg t "$otag" --arg a "$oaddr" --argjson p "$oport" --arg id "$oid" --arg enc "$oenc" \
            --arg tr "$otr" --arg sec "$osec" --arg sni "$osni" --arg pbk "$opbk" --arg sid "$osid" \
            --arg pcs "$opcs" --arg path "$opath" --arg host "$ohost" '
            {
              protocol: "vless", tag: $t,
              settings: ({address: $a, port: $p, id: $id, encryption: $enc} + (if $tr != "xhttp" then {flow: "xtls-rprx-vision"} else {} end)),
              streamSettings: (
                {method: $tr, security: $sec}
                + (if $sec == "reality" then {
                    realitySettings: {serverName: $sni, fingerprint: "chrome", publicKey: $pbk, shortId: $sid}
                  } elif $sec == "tls" then {
                    tlsSettings: ({serverName: $sni, fingerprint: "chrome"} + (if $pcs != "" then {pinnedPeerCertSha256: $pcs} else {} end))
                  } else {} end)
                + (if $tr == "xhttp" then {
                    xhttpSettings: ({path: $path, mode: "auto"} + (if $host != "" then {host: $host} else {} end))
                  } else {} end)
              )
            }
          ')
        fi
        tx_begin || continue
        cfg_mut --argjson o "$oobj" '.outbounds = ((.outbounds // []) + [$o])' \
          && tx_commit && { toast_fn=ok; toast_msg="已添加出站 $otag"; } || { tx_rollback "添加出站失败"; pause; }
        ;;
      3)
        ask_c "删除出站序号 [1-${#lines[@]}]（0/q 取消）" "" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((10#$REPLY >= 1 && 10#$REPLY <= ${#lines[@]})) || { toast_fn=err; toast_msg="序号无效"; continue; }
        local dtag
        IFS=$'\x1f' read -r _ dtag _ <<<"${lines[$((10#$REPLY - 1))]}"
        if [[ $dtag == direct || $dtag == block ]]; then
          toast_fn=err; toast_msg="内置出站 $dtag 不可删除"
          continue
        fi
        if jq -e --arg t "$dtag" 'any((.routing.rules // [])[]; .outboundTag == $t)' "$cf" >/dev/null 2>&1; then
          toast_fn=err; toast_msg="出站 $dtag 仍被路由规则引用，请先删除对应规则"
          continue
        fi
        tx_begin || continue
        cfg_mut --arg t "$dtag" '.outbounds = [(.outbounds // [])[] | select(.tag != $t)]' \
          && tx_commit && { toast_fn=ok; toast_msg="已删除出站 $dtag"; } || { tx_rollback "删除失败"; pause; }
        ;;
      *) toast_fn=err; toast_msg="无效按键" ;;
    esac
  done
}

route_menu() {
  local c toast_fn="" toast_msg="" cf
  while :; do
    title "路由规则管理"
    cf=$(active_conf)
    local rds
    rds=$(jq -r '.routing.domainStrategy // "AsIs"' "$cf")
    ui_kv "域名策略" "$rds"
    echo
    local lines=() line
    while IFS= read -r line; do
      [[ -n $line ]] && lines+=("$line")
    done < <(jq -r '
      (.routing.rules // []) | to_entries[] |
      .value as $r |
      (if (($r.domain // []) == ["domain:localhost"]) or ((($r.ip // []) | index("127.0.0.0/8")) != null) then "[系统] " else "" end) as $sys |
      [
        (.key + 1 | tostring),
        ($r.outboundTag // "?"),
        ($sys + (
          [
            (if ($r.inboundTag // []) | length > 0 then "入站:" + (($r.inboundTag) | join(",")) else empty end),
            (if ($r.domain // []) | length > 0 then "域名:" + (($r.domain) | join(",")) else empty end),
            (if ($r.ip // []) | length > 0 then "IP:" + ((($r.ip) | length | tostring) + " 条") else empty end)
          ] | join(" · ")
        ))
      ] | join("\u001f")
    ' "$cf")
    local idx ot desc
    for line in "${lines[@]}"; do
      IFS=$'\x1f' read -r idx ot desc <<<"$line"
      printf "  "
      pad_print "$idx" 4 "$C" "$N"
      pad_print "-> $ot" 16 "$B" "$N"
      printf "${D}%s${N}\n" "$desc"
    done
    echo
    printf "  %s\n" "$RULE"
    printf "    ${C}[1]${N}  切换域名策略   ${C}[3]${N}  删除规则\n"
    printf "    ${C}[2]${N}  新增规则       ${D}[0]  返回${N}\n"
    show_toast "$toast_fn" "$toast_msg"
    toast_fn=""; toast_msg=""
    prompt_key || return
    c=$REPLY
    case $c in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return ;;
      1)
        echo
        printf "    ${C}[1]${N}  IPIfNonMatch  ${D}推荐，域名未命中时再解析 IP 匹配${N}\n"
        printf "    ${C}[2]${N}  AsIs          ${D}仅按原始目标匹配${N}\n"
        printf "    ${C}[3]${N}  IPOnDemand    ${D}遇到 IP 规则立即解析域名${N}\n"
        printf "    ${D}[0]  取消${N}\n"
        local nds=""
        while :; do
          prompt_key || break
          case $REPLY in
            "") continue ;;
            0 | q | Q | ESC) break ;;
            1) nds=IPIfNonMatch; break ;;
            2) nds=AsIs; break ;;
            3) nds=IPOnDemand; break ;;
          esac
        done
        [[ -n $nds ]] || continue
        tx_begin || continue
        cfg_mut --arg ds "$nds" '.routing.domainStrategy = $ds' \
          && tx_commit && { toast_fn=ok; toast_msg="路由策略已切换为 $nds"; } || { tx_rollback "更新失败"; pause; }
        ;;
      2)
        local otags=() ot=""
        mapfile -t otags < <(jq -r '(.outbounds // [])[] | .tag // empty' "$cf")
        echo
        printf "    ${D}目标出站 Tag：${N}\n"
        local oi
        for ((oi = 0; oi < ${#otags[@]}; oi++)); do
          printf "    ${C}[%s]${N}  %s\n" "$((oi + 1))" "${otags[$oi]}"
        done
        ask_c "选择出站编号 [1-${#otags[@]}]（0/q 取消）" "1" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((10#$REPLY >= 1 && 10#$REPLY <= ${#otags[@]})) || { toast_fn=err; toast_msg="编号无效"; continue; }
        ot=${otags[$((10#$REPLY - 1))]}

        echo
        printf "    ${D}匹配条件类型：${N}\n"
        printf "    ${C}[1]${N}  按入站 Tag 分流（如将某端口整体转发到落地出站）\n"
        printf "    ${C}[2]${N}  按域名匹配（逗号分隔，如 domain:google.com,full:ip.sb）\n"
        printf "    ${C}[3]${N}  按 IP / CIDR 匹配（逗号分隔，如 1.1.1.1,8.8.8.0/24）\n"
        printf "    ${D}[0]  取消${N}\n"
        local rtype="" robj=""
        while :; do
          prompt_key || break
          case $REPLY in
            "") continue ;;
            0 | q | Q | ESC) break ;;
            1) rtype=inb; break ;;
            2) rtype=dom; break ;;
            3) rtype=ip; break ;;
          esac
        done
        [[ -n $rtype ]] || continue
        if [[ $rtype == inb ]]; then
          local itag="" ikind=""
          _pick_managed_inbound "选择要绑定该出口的入站" itag ikind 1 || continue
          # 若存在 -v6 配对入站，一并绑定
          local has_v6=0
          jq -e --arg t "${itag}-v6" 'any((.inbounds // [])[]; .tag == $t)' "$cf" >/dev/null 2>&1 && has_v6=1
          robj=$(jq -n --arg ot "$ot" --arg it "$itag" --argjson v6 "$has_v6" '
            {type: "field", inboundTag: (if $v6 == 1 then [$it, ($it + "-v6")] else [$it] end), outboundTag: $ot}
          ')
        elif [[ $rtype == dom ]]; then
          ask_valid "域名列表（逗号分隔）" "" valid_domain_rule "域名规则不能为空或含空白" "trim" || continue
          robj=$(jq -n --arg ot "$ot" --arg csv "$REPLY" '{type: "field", domain: ($csv | split(",") | map(select(length > 0))), outboundTag: $ot}')
        else
          ask_valid "IP/CIDR 列表（逗号分隔）" "" valid_ip_rule "IP 规则不能为空或含空白" "trim" || continue
          robj=$(jq -n --arg ot "$ot" --arg csv "$REPLY" '{type: "field", ip: ($csv | split(",") | map(select(length > 0))), outboundTag: $ot}')
        fi
        tx_begin || continue
        cfg_mut --argjson r "$robj" '.routing.rules = ((.routing.rules // []) + [$r])' \
          && tx_commit && { toast_fn=ok; toast_msg="已新增路由规则 -> $ot"; } || { tx_rollback "添加规则失败"; pause; }
        ;;
      3)
        ask_c "删除规则编号 [1-${#lines[@]}]（0/q 取消）" "" || continue
        [[ $REPLY =~ ^[0-9]+$ ]] && ((10#$REPLY >= 1 && 10#$REPLY <= ${#lines[@]})) || { toast_fn=err; toast_msg="编号无效"; continue; }
        local ridx=$((10#$REPLY - 1)) rdesc
        IFS=$'\x1f' read -r _ _ rdesc <<<"${lines[$ridx]}"
        if [[ $rdesc == "[系统] "* ]]; then
          confirm "该规则为系统防环回/防内网安全规则，确认仍要删除？" || continue
        fi
        tx_begin || continue
        cfg_mut --argjson i "$ridx" 'del(.routing.rules[$i])' \
          && tx_commit && { toast_fn=ok; toast_msg="已删除规则 #$((ridx + 1))"; } || { tx_rollback "删除规则失败"; pause; }
        ;;
      *) toast_fn=err; toast_msg="无效按键" ;;
    esac
  done
}

outbound_routing_menu() {
  local c toast_msg=""
  while :; do
    title "出站与路由"
    printf "    ${C}[1]${N}  出站管理   ${D}direct 策略 · 代理出站${N}\n"
    printf "    ${C}[2]${N}  路由规则   ${D}入站 / 域名 / IP 分流${N}\n"
    echo
    printf "    ${D}[0]  返回${N}\n"
    show_toast err "$toast_msg"
    toast_msg=""
    prompt_key || return
    c=$REPLY
    case $c in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return ;;
      1) out_menu ;;
      2) route_menu ;;
      *) toast_msg="无效按键" ;;
    esac
  done
}

# ───────── 10. 服务管理、卸载与主界面 ─────────
service_menu() {
  local c st auto toast_fn="" toast_msg="" urc xr_bak=""
  while :; do
    title "服务与系统"
    st="${D}○ 已停止${N}"
    svc_ctl is-active && st="${G}● 运行中${N}"
    auto="${D}已关闭${N}"
    svc_ctl is-enabled && auto="${G}已开启${N}"

    ui_kv "运行状态" "$st"
    ui_kv "开机自启" "$auto"
    ui_kv "监听模式" "$(_listen_label)"
    ui_kv "主配置源" "$CONF（$(inb_total_count) 个入站）"
    echo
    printf "    ${C}[1]${N}  "; pad_print "重载配置" 18; printf "${C}[4]${N}  运行日志\n"
    printf "    ${C}[2]${N}  "; pad_print "停止服务" 18; printf "${C}[5]${N}  更新内核\n"
    printf "    ${C}[3]${N}  "; pad_print "切换自启" 18; printf "${R}[6]${N}  彻底卸载\n"
    echo
    printf "    ${D}[0]  返回${N}\n"
    show_toast "$toast_fn" "$toast_msg"
    toast_fn=""; toast_msg=""
    prompt_key || return
    c=$REPLY
    case $c in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) return ;;
      1)
        echo
        if apply_live; then
          (($(inb_total_count) == 0)) && { toast_fn=note; toast_msg="无活跃入站，服务已停止"; } \
            || { toast_fn=ok; toast_msg="配置已重载"; }
        else
          pause
        fi
        ;;
      2)
        svc_ctl stop && { toast_fn=ok; toast_msg="服务已停止"; } || { toast_fn=err; toast_msg="停止失败"; }
        ;;
      3)
        if svc_ctl is-enabled; then
          svc_ctl disable && { toast_fn=ok; toast_msg="已关闭自启"; } || { toast_fn=err; toast_msg="操作失败"; }
        else
          svc_ctl enable && { toast_fn=ok; toast_msg="已开启自启"; } || { toast_fn=err; toast_msg="操作失败"; }
        fi
        ;;
      4) title "运行日志"; svc_logs; pause ;;
      5)
        title "更新内核"
        urc=0; xr_bak=""
        xr_installed && { xr_bak="$RUN_TMP/xray.bak"; cp -a "$XR_BIN" "$xr_bak" 2>/dev/null || xr_bak=""; }
        install_xray || urc=$?
        if ((urc == 0)); then
          echo
          if ! apply_live && [[ -n $xr_bak && -f $xr_bak ]]; then
            warn "新内核应用失败，回滚旧版…"
            install -m755 "$xr_bak" "$XR_BIN" 2>/dev/null && apply_live || err "回滚旧内核失败"
          fi
          rm -f "$xr_bak"; toast_fn=ok; toast_msg="内核更新完成"
        elif ((urc == 1)); then
          rm -f "$xr_bak"; pause
        else
          rm -f "$xr_bak"
        fi
        ;;
      6) uninstall ;;
      *) toast_fn=err; toast_msg="无效选项" ;;
    esac
  done
}

uninstall() {
  title "${R}彻底卸载${N}"
  local n svc_file="/etc/init.d/xray"
  n=$(inb_total_count "$CONF")
  [[ $OS == debian ]] && svc_file="/etc/systemd/system/xray.service"
  warn "卸载将清除 Xray-core 及其全部配置与证书（不可恢复）"
  ((n > 0)) && warn "当前仍有 $n 个入站配置，卸载后将一并删除"
  echo
  ui_kv "内核文件" "$XR_BIN"
  ui_kv "快捷命令" "/usr/local/bin/xr"
  ui_kv "配置目录" "$XR_DIR（含 config.json / meta.json / 证书）"
  ui_kv "服务文件" "$svc_file"
  [[ $OS == alpine ]] && ui_kv "运行日志" "$XR_LOG"
  echo
  confirm "确认彻底卸载 Xray-core？" || return
  echo
  info "正在停止服务并清理文件…"
  svc_ctl stop || true
  svc_ctl disable || true
  rm -f /etc/systemd/system/xray.service /etc/init.d/xray /etc/logrotate.d/xray \
    "$XR_BIN" /usr/local/bin/xr "$XR_LOG" /run/xray.pid
  rm -rf "$XR_DIR"
  if [[ $OS == debian ]]; then
    systemctl daemon-reload
    systemctl reset-failed xray 2>/dev/null || true
  fi
  ok "已彻底卸载并清理全部数据"
  exit 0
}

header() {
  ui_refresh
  clr
  if xr_installed; then
    local st="${D}○ 已停止${N}" v auto="关闭" lmode="双栈" inb_n=0
    svc_ctl is-active && st="${G}● 运行中${N}"
    svc_ctl is-enabled && auto="开启"
    case $(_listen_mode) in
      v4) lmode="仅 IPv4" ;;
      dual_split) lmode="分栈" ;;
    esac
    v=$(xr_version); v=${v:-?}
    [[ -f $CONF ]] && inb_n=$(jq '[(.inbounds // [])[] | select((.tag // "") | endswith("-v6") | not)] | length' "$CONF" 2>/dev/null || echo 0)
    printf "  ${B}Xray${N} ${D}v%s${N}  %s  ${D}· %s 入站 · 自启 %s · %s · %s${N}\n" "$v" "$st" "$inb_n" "$auto" "$lmode" "$(os_label)"
    printf "  %s\n" "$RULE"
    if [[ $v =~ ^([0-9]+) ]] && ((BASH_REMATCH[1] < 26)); then
      echo
      warn "内核 v$v 低于 v26，请按 [s] 更新内核"
    fi
  else
    printf "  ${B}Xray${N}  ${D}未安装 · %s${N}\n" "$(os_label)"
    printf "  %s\n" "$RULE"
  fi
  echo
}

title() {
  header
  printf "  ${B}%s${N}\n\n" "$1"
}

main_menu() {
  local c toast_fn="" toast_msg="" lines line tag kind port l4 ucnt sum
  while :; do
    header
    init_store
    lines=()
    while IFS= read -r line; do
      [[ -n $line ]] && lines+=("$line")
    done < <(inb_list_json)

    local n=${#lines[@]}
    if ((n == 0)); then
      info "暂无节点，按 ${B}a${N} 添加"
    else
      printf "  "
      pad_print "#" 4 "$D" "$N"
      pad_print "Tag" 14 "$D" "$N"
      pad_print "端口" 14 "$D" "$N"
      printf "${D}%s${N}\n  %s\n" "摘要" "$RULE"
      local i=1
      for line in "${lines[@]}"; do
        IFS=$'\x1f' read -r tag kind port l4 ucnt sum <<<"$line"
        printf "  "
        pad_print "$i" 4 "$C" "$N"
        pad_print "$tag" 14 "$B" "$N"
        pad_print "$port/$l4" 14
        printf "${D}%s${N}\n" "$sum"
        ((i++))
      done
    fi

    echo
    printf "  %s\n" "$RULE"
    if ((n > 0 && n <= 9)); then
      printf "  ${C}[1-%s]${N} 链接  ${C}[a]${N} 添加  ${C}[e]${N} 编辑  ${C}[d]${N} 删除\n" "$n"
    elif ((n > 9)); then
      printf "  ${C}[l]${N} 链接  ${C}[a]${N} 添加  ${C}[e]${N} 编辑  ${C}[d]${N} 删除\n"
    else
      printf "  ${C}[a]${N} 添加节点\n"
    fi
    printf "  ${C}[o]${N} 出站/路由  ${C}[c]${N} 证书  ${C}[s]${N} 服务/内核/卸载  ${D}[0/q] 退出${N}\n"
    show_toast "$toast_fn" "$toast_msg"
    toast_fn=""; toast_msg=""
    prompt_key || exit 0
    c=$REPLY
    case $c in
      "" | ENTER) continue ;;
      0 | q | Q | ESC) clr; exit 0 ;;
      a | A) inb_add_menu ;;
      e | E)
        ((n > 0)) || { toast_fn=err; toast_msg="暂无节点"; continue; }
        local etag="" ekind="" etoast=""
        _pick_managed_inbound "选择节点" etag ekind || continue
        inb_edit "$etag" etoast
        [[ -n $etoast ]] && { toast_fn=ok; toast_msg=$etoast; }
        ;;
      d | D)
        ((n > 0)) || { toast_fn=err; toast_msg="暂无节点"; continue; }
        local dtag="" dkind=""
        _pick_managed_inbound "删除节点" dtag dkind || continue
        echo
        confirm "确认删除 ${B}$dtag${N}？" || continue
        tx_begin || continue
        inb_delete "$dtag" || { tx_rollback "删除失败"; pause; continue; }
        echo
        tx_commit && { toast_fn=ok; toast_msg="已删除 $dtag"; } || { tx_rollback "配置应用失败，已撤销删除"; pause; }
        ;;
      o | O) outbound_routing_menu ;;
      c | C) cert_menu ;;
      s | S) service_menu ;;
      l | L)
        ((n > 0)) || { toast_fn=err; toast_msg="暂无节点"; continue; }
        local ltag="" lkind=""
        _pick_managed_inbound "查看链接" ltag lkind 0 || continue
        title "分享链接 · $ltag"
        show_inbound_links "$ltag"
        pause
        ;;
      [1-9])
        if ((n > 0 && n <= 9 && c <= n)); then
          IFS=$'\x1f' read -r tag kind _ <<<"${lines[$((c - 1))]}"
          if [[ $kind == unmanaged ]]; then
            toast_fn=warn; toast_msg="$tag 为只读外部配置"
          else
            title "分享链接 · $tag"
            show_inbound_links "$tag"
            pause
          fi
        else
          toast_fn=err; toast_msg="无效编号"
        fi
        ;;
      *) toast_fn=err; toast_msg="无效按键" ;;
    esac
  done
}

# ───────── 入口 ─────────
acquire_lock
ensure_deps
if ! xr_installed; then
  header
  info "尚未安装 Xray-core"
  echo
  confirm "是否立即下载并安装？" || exit 0
  echo
  install_xray || exit 1
  sleep_frac 0.6
fi
init_store
if [[ $0 != bash && $0 != -bash && -f $0 && $(readlink -f "$0") != /usr/local/bin/xr ]] \
  && head -n 1 "$0" 2>/dev/null | grep -q '^#!'; then
  if [[ ! -x /usr/local/bin/xr ]] || ! cmp -s "$0" /usr/local/bin/xr 2>/dev/null; then
    local_xr_existed=0
    [[ -x /usr/local/bin/xr ]] && local_xr_existed=1
    install -m755 "$0" /usr/local/bin/xr 2>/dev/null && {
      ((local_xr_existed)) && note "已同步更新快捷命令 xr" || note "已创建快捷命令 xr，后续可直接输入 xr 启动面板"
      sleep_frac 0.8
    }
  fi
elif [[ ! -x /usr/local/bin/xr && (! -f $0 || $0 == bash || $0 == -bash) && -n $SCRIPT_URL ]]; then
  echo
  if confirm "是否安装快捷命令 xr（便于后续一键启动）？"; then
    if curl -fsSL "$SCRIPT_URL" -o "$RUN_TMP/xr.sh" 2>/dev/null && head -n 1 "$RUN_TMP/xr.sh" | grep -q '^#!'; then
      install -m755 "$RUN_TMP/xr.sh" /usr/local/bin/xr 2>/dev/null && ok "快捷命令 xr 已安装"
    else
      err "快捷命令下载失败"
    fi
    sleep_frac 0.8
  fi
fi
main_menu
