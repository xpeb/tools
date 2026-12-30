#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════
# tsubasa.sh — tsubasa 隧道一键脚本（单文件，无外部依赖）
#   出口服务端 / VPN 客户端（tsubasa-tun）· 单应用 UDP 转发
#   （tsubasa-server / tsubasa-client）· 中继节点（tsubasa-middle）
# ══════════════════════════════════════════════════════════════════

if [ -z "${BASH_VERSION:-}" ]; then
  command -v apk >/dev/null 2>&1 && apk add --no-cache bash >/dev/null 2>&1
  command -v bash >/dev/null 2>&1 && exec bash "$0" "$@"
  echo "需要 bash" >&2
  exit 1
fi

umask 077
shopt -s lastpipe
export DEBIAN_FRONTEND=noninteractive

# ── 常量 ──
CORE_SCRIPT=tsubasa.sh
CORE_REPO=AFK-in-RL/tsubasa
CORE_DOC=https://github.com/AFK-in-RL/tsubasa
DIR=/etc/tsubasa
BIN_DIR=/usr/local/bin
DOC_DIR=/usr/local/share/doc/tsubasa
RUNNER=/usr/local/libexec/tsubasa-client-run
TUN_CFG=$DIR/tun.toml
SRV_CFG=$DIR/server.toml
CLI_CFG=$DIR/client.toml
CLI_ENV=$DIR/client.env
MID_CFG=$DIR/middle.toml
PEERS_CFG=$DIR/peers.toml
PREV_DIR=$DIR/.prev
BINS=(tsubasa-tun tsubasa-server tsubasa-client tsubasa-middle)

# ── 通用状态 ──
PM=
INIT=
ARCH=
IP4=
IP6=
IPDONE=
XVER=
BUF=
HRS=

if [ -t 1 ]; then
  R=$'\e[31m'
  G=$'\e[32m'
  Y=$'\e[33m'
  C=$'\e[36m'
  D=$'\e[2m'
  B=$'\e[1m'
  N=$'\e[0m'
else
  R=
  G=
  Y=
  C=
  D=
  B=
  N=
fi

# ── UI 工具 ──
cls() { printf '\033[H\033[2J'; }

mkhr() {
  printf -v HRS '%*s' "$1" ''
  HRS=${HRS// /─}
}

hr() { printf '%s%s%s\n' "$D" "$HRS" "$N"; }

say() {
  printf '%s\n' "$*"
  BUF+="$*"$'\n'
}

rule() { say "$D$HRS$N"; }

ok() { say "$G✓$N $*"; }

err() { say "$R✗$N $*"; }

warn() { say "$Y!$N $*"; }

dim() { printf '%s%s%s\n' "$D" "$*" "$N"; }

inf() { say "$(dim "$@")"; }

row() { printf '%s%s%s: %s\n' "$D" "$1" "$N" "$2"; }

kv() { say "$(row "$@")"; }

bad() { printf '%s✗%s %s\n' "$R" "$N" "$*" >&2; }

pipe_say() {
  local l
  while IFS= read -r l; do say "$l"; done
}

on_int() {
  printf '\n%s已取消%s\n' "$D" "$N"
  exit 130
}

wlen() {
  local s=$1 b
  b=$(
    LC_ALL=C
    printf '%s' "${#s}"
  )
  echo $((${#s} + (b - ${#s}) / 2))
}

padw() { # string width
  local s=$1 w=$2 n
  n=$(wlen "$s")
  printf '%s' "$s"
  while [ "$n" -lt "$w" ]; do
    printf ' '
    n=$((n + 1))
  done
}

item() {
  if [ -n "${3:-}" ]; then
    printf '%s%2s %s%s\n' "$3" "$1" "$2" "$N"
  else printf '%s%2s%s %s\n' "$C" "$1" "$N" "$2"; fi
}

ask() {
  local _d=${3:-} _r
  read -r -p "${C}›${N} $2${_d:+ ${D}[$_d]${N}}: " _r || {
    printf '\n%s已退出%s\n' "$D" "$N"
    exit 130
  }
  _r=${_r#"${_r%%[![:space:]]*}"}
  _r=${_r%"${_r##*[![:space:]]}"}
  printf -v "$1" '%s' "${_r:-$_d}"
}

yn() {
  local d=${2:-y} r h
  [ "$d" = y ] && h='Y/n' || h='y/N'
  read -r -p "${C}›${N} $1 ${D}[$h]${N}: " r || {
    printf '\n%s已退出%s\n' "$D" "$N"
    exit 130
  }
  r=${r:-$d}
  [[ $r == [Yy]* ]]
}

choose() {
  local __v=$1 __t=$2 __i=1 __c __o
  shift 2
  dim "$__t"
  for __o in "$@"; do
    item "$__i" "$__o"
    __i=$((__i + 1))
  done
  item 0 "返回"
  while :; do
    ask __c "请选择" 0
    if ! [[ $__c =~ ^[0-9]{1,4}$ ]]; then
      bad "无效选择"
      continue
    fi
    __c=$((10#$__c))
    if [ "$__c" -gt "$#" ]; then
      bad "无效选择"
      continue
    fi
    [ "$__c" -eq 0 ] && return 1
    printf -v "$__v" '%s' "$__c"
    return 0
  done
}

sel() {
  local __v
  item 0 "${2:-返回}"
  ask "$1" "请选择" 0
  __v=${!1}
  [[ $__v =~ ^[0-9]{1,4}$ ]] && printf -v "$1" '%d' "$((10#$__v))"
  return 0
}

pause() {
  [ -n "$BUF" ] || return 0
  local _
  read -r -p "${D}按回车返回${N}" _ || {
    printf '\n%s已退出%s\n' "$D" "$N"
    exit 130
  }
  BUF=
}

screen() {
  local hdr out
  BUF=
  cls
  hdr="tsubasa"
  out="${B}tsubasa${N}"
  if [ -n "$XVER" ]; then
    hdr+=" v$XVER"
    out+=" ${D}v$XVER${N}"
  fi
  if [ -n "${1:-}" ]; then
    hdr+=" › $1"
    out+=" ${D}› $1${N}"
  fi
  printf '%s\n' "$out"
  mkhr "$(wlen "$hdr")"
  hr
}

# ── 环境检测与依赖 ──
detect() {
  [ "$(id -u)" = 0 ] || {
    err "请以 root 身份运行"
    exit 1
  }
  # shellcheck disable=SC1091
  . /etc/os-release 2>/dev/null
  case " ${ID:-} ${ID_LIKE:-} " in
    *" alpine "*) PM=apk ;;
    *" debian "* | *" ubuntu "*) PM=apt ;;
    *)
      err "不支持此系统（仅支持 Debian / Ubuntu / Alpine）"
      exit 1
      ;;
  esac
  if [ "$PM" = apk ]; then
    command -v rc-service >/dev/null 2>&1 || {
      err "缺少 OpenRC"
      exit 1
    }
    INIT=openrc
  else
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
      INIT=systemd
    else
      err "缺少 systemd"
      exit 1
    fi
  fi
  ARCH=$(core_arch) || {
    err "不支持的架构 $(uname -m)（仅支持 x86_64 / aarch64）"
    exit 1
  }
}

core_arch() {
  case $(uname -m) in
    x86_64 | amd64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    *) return 1 ;;
  esac
}

pkg() {
  if [ "$PM" = apt ]; then
    apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=(curl tar ca-certificates iproute2)
  for c in curl tar ip sha256sum; do command -v "$c" >/dev/null 2>&1 || need=1; done
  [ $need = 0 ] && return 0
  dim "安装依赖…"
  pkg "${pk[@]}" || {
    err "依赖安装失败：${pk[*]}"
    exit 1
  }
}

has_v6_global() {
  ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1 && return 0
  awk '$4=="00" && $1 !~ /^f[cd]/ {f=1} END{exit !f}' /proc/net/if_inet6 2>/dev/null
}

pub_ip() {
  local f=$1 re=$2 u ip
  shift 2
  for u; do
    ip=$(curl -"$f"fsS -m4 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ $re ]] && {
      echo "$ip"
      return 0
    }
  done
  return 1
}

get_ip() {
  [ -n "$IPDONE" ] && return 0
  local u ip
  IP4=$(pub_ip 4 '^[0-9]+(\.[0-9]+){3}$' https://api.ipify.org https://ifconfig.me https://icanhazip.com)
  if [ -z "$IP6" ] && has_v6_global; then
    for u in https://api6.ipify.org https://ifconfig.me https://icanhazip.com; do
      ip=$(curl -6fsS -m4 "$u" 2>/dev/null | tr -d '[:space:]')
      valid_ipv6 "$ip" && {
        IP6=$ip
        break
      }
    done
  fi
  [ -n "$IP4" ] && IPDONE=1
  return 0
}

valid_ipv6() { [[ $1 == *:* ]] && [[ $1 =~ ^[0-9A-Fa-f:.]+$ ]]; }

fetch_file() {
  local f=$1 t=$1.tmp u
  shift
  for u; do
    if curl -fsSL --retry 2 --retry-delay 1 -m300 "$u" -o "$t" 2>/dev/null && [ -s "$t" ] && mv -f "$t" "$f"; then return 0; fi
  done
  rm -f "$t"
  return 1
}

latest_tag() {
  local t
  t=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' https://github.com/$CORE_REPO/releases/latest 2>/dev/null | sed 's#.*/##')
  [[ $t == v* ]] || return 1
  echo "${t#v}"
}

core_version() { "$BIN_DIR/tsubasa-tun" -version 2>/dev/null | awk '{print $2}'; }

refresh_ver() { XVER=$(core_version 2>/dev/null); }

# ── 随机密码 ──
gen_secret() {
  local s
  s=$(openssl rand -hex 16 2>/dev/null) || true
  [ -n "$s" ] || s=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 32)
  printf '%s' "$s"
}

# ── TOML 简单读写（本脚本写出的均为 key = value 扁平格式）──
toml_unquote() {
  local v=$1
  case $v in
    \"*)
      v=${v#\"}
      v=${v%\"}
      v=${v//\\\"/\"}
      v=${v//\\\\/\\}
      ;;
    \[*)
      v=${v%%]*}
      v="${v}]"
      ;;
    *)
      v=${v%%#*}
      v=${v%"${v##*[![:space:]]}"}
      ;;
  esac
  printf '%s' "$v"
}

toml_raw() { # 取原始值（未去引号）
  local f=$1 k=$2 line
  [ -f "$f" ] || return 1
  line=$(awk -v k="$k" '
    { l=$0; sub(/^[ \t]+/, "", l) }
    index(l, k)==1 { r=substr(l, length(k)+1); if (r ~ /^[ \t]*=/) { sub(/^[ \t]*=[ \t]*/, "", r); print r; exit } }
  ' "$f")
  [ -n "$line" ] || return 1
  printf '%s' "${line%$'\r'}"
}

toml_get() {
  local raw
  raw=$(toml_raw "$1" "$2") || return 1
  toml_unquote "$raw"
}

cget() { toml_get "$1" "$2" 2>/dev/null || printf '%s' "${3:-}"; }

cbool() { # file key default -> 1/0
  local v
  v=$(toml_get "$1" "$2" 2>/dev/null) || v=${3:-false}
  [ "$v" = true ] && echo 1 || echo 0
}

toml_set() { # file key rawvalue
  local f=$1 k=$2 v=$3 tmp
  tmp=$(mktemp "${f}.XXXXXX") || return 1
  if [ -f "$f" ]; then
    awk -v k="$k" -v v="$v" '
      { l=$0; sub(/^[ \t]+/, "", l) }
      !done && index(l, k)==1 && substr(l, length(k)+1) ~ /^[ \t]*=/ { print k " = " v; done=1; next }
      { print }
      END { if (!done) print k " = " v }
    ' "$f" >"$tmp"
  else
    printf '%s = %s\n' "$k" "$v" >"$tmp"
  fi
  chmod 600 "$tmp" 2>/dev/null
  mv -f "$tmp" "$f"
}

toml_del() { # file key
  local f=$1 k=$2 tmp
  [ -f "$f" ] || return 0
  tmp=$(mktemp "${f}.XXXXXX") || return 1
  awk -v k="$k" '
    { l=$0; sub(/^[ \t]+/, "", l) }
    !(index(l, k)==1 && substr(l, length(k)+1) ~ /^[ \t]*=/) { print }
  ' "$f" >"$tmp"
  chmod 600 "$tmp" 2>/dev/null
  mv -f "$tmp" "$f"
}

tq() { # TOML 字符串字面量
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '"%s"' "$s"
}

shq() { # shell 单引号字面量
  local s=$1
  printf "'%s'" "${s//\'/\'\\\'\'}"
}

set_str() { # file key value：非空写入，空则删除
  if [ -n "$3" ]; then toml_set "$1" "$2" "$(tq "$3")"; else toml_del "$1" "$2"; fi
}

set_bool() { # file key 1/0
  if [ "$3" = 1 ]; then toml_set "$1" "$2" true; else toml_set "$1" "$2" false; fi
}

set_num() { # file key value：非空写入数字，空则删除
  if [ -n "$3" ]; then toml_set "$1" "$2" "$3"; else toml_del "$1" "$2"; fi
}

# ── 输入校验 ──
valid_listen() { # :15300 | HOST:15300 | :15300-15307
  local s=$1 port a b
  [[ $s == *:* ]] || return 1
  port=${s##*:}
  if [[ $port =~ ^[0-9]{1,5}$ ]]; then
    [ "$((10#$port))" -ge 1 ] && [ "$((10#$port))" -le 65535 ]
    return
  fi
  if [[ $port =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]]; then
    a=$((10#${BASH_REMATCH[1]}))
    b=$((10#${BASH_REMATCH[2]}))
    [ "$a" -ge 1 ] && [ "$b" -le 65535 ] && [ "$a" -lt "$b" ] && [ $((b - a)) -lt 64 ]
    return
  fi
  return 1
}

valid_hostport_one() {
  local s=$1 host port
  [[ $s == *:* ]] || return 1
  if [[ $s == \[* ]]; then
    [[ $s =~ ^\[[0-9A-Fa-f:]+\]:([0-9]{1,5})$ ]] || return 1
    port=${BASH_REMATCH[1]}
  else
    host=${s%:*}
    port=${s##*:}
    [[ -n $host && $host != *:* && $host != *[[:space:]]* ]] || return 1
    [[ $port =~ ^[0-9]{1,5}$ ]] || return 1
  fi
  [ "$((10#$port))" -ge 1 ] && [ "$((10#$port))" -le 65535 ]
}

valid_hostport_list() {
  local x parts
  IFS=, read -ra parts <<<"$1"
  [ ${#parts[@]} -ge 1 ] || return 1
  for x in "${parts[@]}"; do valid_hostport_one "$x" || return 1; done
}

valid_cidr_any() { [[ $1 =~ ^[0-9A-Fa-f:.]+/[0-9]{1,3}$ ]]; }

valid_ipv4_cidr() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; }

valid_tun_addr() { # IPv4/xx[,IPv6/xx]
  local x p
  IFS=, read -ra p <<<"$1"
  valid_ipv4_cidr "${p[0]}" || return 1
  for x in "${p[@]:1}"; do
    [[ $x == *:* ]] && valid_cidr_any "$x" || return 1
  done
}

valid_routes() {
  local x p
  IFS=, read -ra p <<<"$1"
  [ ${#p[@]} -ge 1 ] || return 1
  for x in "${p[@]}"; do valid_cidr_any "$x" || return 1; done
}

# ── 角色与配置文件 ──
role_cfg() {
  case $1 in
    tun-server | tun-client) echo "$TUN_CFG" ;;
    server) echo "$SRV_CFG" ;;
    client) echo "$CLI_CFG" ;;
    middle) echo "$MID_CFG" ;;
  esac
}

role_svc() {
  case $1 in
    tun-server | tun-client) echo tsubasa-tun ;;
    server) echo tsubasa-server ;;
    client) echo tsubasa-client ;;
    middle) echo tsubasa-middle ;;
  esac
}

tun_mode() {
  if [ -f "$TUN_CFG" ]; then toml_get "$TUN_CFG" mode 2>/dev/null || true; fi
}

role_configured() {
  case $1 in
    tun-server) [ -f "$TUN_CFG" ] && [ "$(tun_mode)" = server ] ;;
    tun-client) [ -f "$TUN_CFG" ] && [ "$(tun_mode)" = client ] ;;
    server) [ -f "$SRV_CFG" ] ;;
    client) [ -f "$CLI_CFG" ] && [ -f "$CLI_ENV" ] ;;
    middle) [ -f "$MID_CFG" ] ;;
    *) return 1 ;;
  esac
}

svc_configured() {
  case $1 in
    tsubasa-tun) [ -f "$TUN_CFG" ] ;;
    tsubasa-server) [ -f "$SRV_CFG" ] ;;
    tsubasa-client) [ -f "$CLI_CFG" ] && [ -f "$CLI_ENV" ] ;;
    tsubasa-middle) [ -f "$MID_CFG" ] ;;
    *) return 1 ;;
  esac
}

role_name() {
  case $1 in
    tun-server) echo "出口服务端" ;;
    tun-client) echo "VPN 客户端" ;;
    server) echo "UDP 转发服务端" ;;
    client) echo "UDP 转发客户端" ;;
    middle) echo "中继节点" ;;
  esac
}

# ── 服务管理（systemd / OpenRC）──
init_do() {
  local a=$1 u=$2
  case $INIT in
    systemd)
      case $a in
        start | stop | restart | reload) systemctl "$a" "$u" >/dev/null 2>&1 ;;
        enable) systemctl enable "$u" >/dev/null 2>&1 ;;
        disable) systemctl disable "$u" >/dev/null 2>&1 ;;
        up) systemctl is-active --quiet "$u" 2>/dev/null ;;
        enabled) systemctl is-enabled --quiet "$u" 2>/dev/null ;;
      esac
      ;;
    openrc)
      case $a in
        start | stop | restart | reload) rc-service "$u" "$a" >/dev/null 2>&1 ;;
        enable) rc-update add "$u" default >/dev/null 2>&1 ;;
        disable) rc-update del "$u" default >/dev/null 2>&1 ;;
        up) rc-service "$u" status 2>/dev/null | grep -q started ;;
        enabled) rc-update show default 2>/dev/null | awk -v s="$u" '$1==s{f=1} END{exit !f}' ;;
      esac
      ;;
  esac
}

is_up() { init_do up "$1"; }
svc_enable() { init_do enable "$1"; }
svc_disable() { init_do disable "$1"; }

wait_up() {
  local u=$1 i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    sleep 0.3
    is_up "$u" && return 0
  done
  return 1
}

svc_log_tail() {
  local u=$1
  if [ "$INIT" = systemd ]; then
    journalctl -u "$u" -n 15 --no-pager 2>/dev/null
  else
    [ -f "/var/log/$u.log" ] && tail -n 15 "/var/log/$u.log"
  fi
}

svc_logs_live() {
  local u=$1
  if [ "$INIT" = systemd ]; then
    dim "实时日志 · Ctrl-C 返回"
    trap ':' INT
    journalctl -u "$u" -n 30 -f --no-pager
    trap on_int INT
  else
    if [ -f "/var/log/$u.log" ]; then
      dim "实时日志 /var/log/$u.log · Ctrl-C 返回"
      trap ':' INT
      tail -n 30 -f "/var/log/$u.log"
      trap on_int INT
    else
      dim "OpenRC 无日志文件（/var/log/$u.log 不存在）"
    fi
  fi
}

unit_file() {
  if [ "$INIT" = systemd ]; then echo "/etc/systemd/system/$1.service"; else echo "/etc/init.d/$1"; fi
}

svc_exec() { # 服务名 → ExecStart
  case $1 in
    tsubasa-tun) echo "$BIN_DIR/tsubasa-tun -config $TUN_CFG" ;;
    tsubasa-server) echo "$BIN_DIR/tsubasa-server -config $SRV_CFG" ;;
    tsubasa-client) echo "$RUNNER" ;;
    tsubasa-middle) echo "$BIN_DIR/tsubasa-middle -config $MID_CFG" ;;
  esac
}

svc_desc() {
  case $1 in
    tsubasa-tun) echo "tsubasa-tun TUN VPN (tsubasa)" ;;
    tsubasa-server) echo "tsubasa-server UDP relay (tsubasa)" ;;
    tsubasa-client) echo "tsubasa-client UDP relay (tsubasa)" ;;
    tsubasa-middle) echo "tsubasa-middle relay hop (tsubasa)" ;;
  esac
}

write_units() {
  local svc exec desc u
  if [ "$INIT" = systemd ]; then
    for svc in tsubasa-tun tsubasa-server tsubasa-client tsubasa-middle; do
      exec=$(svc_exec "$svc")
      desc=$(svc_desc "$svc")
      u=/etc/systemd/system/$svc.service
      {
        printf '[Unit]\nDescription=%s\nDocumentation=%s\nAfter=network-online.target\nWants=network-online.target\n\n' "$desc" "$CORE_DOC"
        printf '[Service]\nType=exec\nExecStart=%s\n' "$exec"
        if [ "$svc" = tsubasa-tun ]; then
          printf "ExecReload=/bin/kill -HUP \$MAINPID\n"
          printf 'Restart=on-failure\nRestartSec=5s\nKillSignal=SIGTERM\nTimeoutStopSec=20s\nLimitNOFILE=1048576\n'
          printf 'AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE\n'
          printf 'CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_CHOWN\n'
          printf 'DeviceAllow=/dev/net/tun rw\nNoNewPrivileges=yes\nProtectHome=yes\nProtectControlGroups=yes\n'
          printf 'RestrictNamespaces=yes\nLockPersonality=yes\n'
        else
          printf 'Restart=on-failure\nRestartSec=5s\nKillSignal=SIGTERM\nTimeoutStopSec=15s\nLimitNOFILE=1048576\n'
          printf 'NoNewPrivileges=yes\nProtectSystem=strict\nProtectHome=yes\nPrivateTmp=yes\nPrivateDevices=yes\n'
          printf 'ProtectControlGroups=yes\nRestrictAddressFamilies=AF_INET AF_INET6 AF_NETLINK AF_PACKET\n'
          printf 'RestrictNamespaces=yes\nRestrictSUIDSGID=yes\nLockPersonality=yes\nMemoryDenyWriteExecute=yes\n'
          printf 'SystemCallFilter=@system-service\nSystemCallErrorNumber=EPERM\n'
        fi
        printf '\n[Install]\nWantedBy=multi-user.target\n'
      } >"$u"
      chmod 644 "$u"
    done
    systemctl daemon-reload >/dev/null 2>&1
  else
    for svc in tsubasa-tun tsubasa-server tsubasa-client tsubasa-middle; do
      exec=$(svc_exec "$svc")
      desc=$(svc_desc "$svc")
      u=/etc/init.d/$svc
      {
        printf '#!/sbin/openrc-run\nname="%s"\ndescription="%s"\n' "$svc" "$desc"
        if [ "$svc" = tsubasa-tun ]; then
          printf 'command="%s"\ncommand_args="-config %s"\n' "$BIN_DIR/tsubasa-tun" "$TUN_CFG"
        else
          printf 'command="%s"\n' "${exec%% *}"
          case $exec in
            *\ *) printf 'command_args="%s"\n' "${exec#* }" ;;
          esac
        fi
        printf 'command_background=true\npidfile="/run/%s.pid"\n' "$svc"
        printf 'output_log="/var/log/%s.log"\nerror_log="/var/log/%s.log"\n' "$svc" "$svc"
        printf 'rc_ulimit="-n 1048576"\n\ndepend() {\n\tneed net\n\tafter firewall\n}\n'
        if [ "$svc" = tsubasa-tun ]; then
          printf "\nreload() {\n\tstart-stop-daemon --signal HUP --pidfile \"\$pidfile\"\n}\n"
        fi
      } >"$u"
      chmod 755 "$u"
    done
  fi
}

write_runner() {
  install -d -m 755 "${RUNNER%/*}"
  cat >"$RUNNER" <<'EOF'
#!/bin/sh
set -a
. /etc/tsubasa/client.env
set +a
exec /usr/local/bin/tsubasa-client $TSUBASA_FLAGS
EOF
  chmod 755 "$RUNNER"
}

# ── 安装 / 更新内核 ──
core_install() {
  local ver=${1:-} name tmp d b fail=0
  [ -n "$ver" ] || ver=$(latest_tag) || {
    err "获取最新版本失败"
    return 1
  }
  name=tsubasa-$ver-linux-$ARCH.tar.gz
  dim "下载 tsubasa $ver（linux-$ARCH）…"
  tmp=$(mktemp -d)
  if ! fetch_file "$tmp/$name" "https://github.com/$CORE_REPO/releases/download/v$ver/$name"; then
    err "下载失败：$name"
    rm -rf "$tmp"
    return 1
  fi
  if fetch_file "$tmp/sums" "https://github.com/$CORE_REPO/releases/download/v$ver/SHA256SUMS-$ver"; then
    local want got
    want=$(awk -v n="$name" '{ f=$2; sub(/^\*/, "", f); if (f==n) { print $1; exit } }' "$tmp/sums")
    if [ -n "$want" ]; then
      got=$(sha256sum "$tmp/$name" | awk '{print $1}')
      if [ "$got" != "$want" ]; then
        err "SHA256 校验失败：$name"
        rm -rf "$tmp"
        return 1
      fi
    else
      warn "SHA256SUMS 中无 $name，跳过校验"
    fi
  else
    warn "未能下载 SHA256SUMS-$ver，跳过校验"
  fi
  if ! tar -xzf "$tmp/$name" -C "$tmp" 2>/dev/null; then
    err "解压失败"
    rm -rf "$tmp"
    return 1
  fi
  d=$tmp/tsubasa-$ver-linux-$ARCH
  for b in "${BINS[@]}"; do
    if [ ! -x "$d/$b" ] || ! "$d/$b" -version >/dev/null 2>&1; then
      err "安装包异常：$b 缺失或无法运行"
      rm -rf "$tmp"
      return 1
    fi
  done
  mkdir -p "$DIR" "$PREV_DIR"
  chmod 700 "$DIR" "$PREV_DIR"
  for b in "${BINS[@]}"; do
    [ -f "$BIN_DIR/$b" ] && cp -p "$BIN_DIR/$b" "$PREV_DIR/$b"
  done
  for b in "${BINS[@]}"; do
    if ! { install -m 755 "$d/$b" "$BIN_DIR/$b.new" && mv -f "$BIN_DIR/$b.new" "$BIN_DIR/$b"; }; then
      err "安装失败：$b"
      fail=1
      break
    fi
  done
  if [ $fail = 1 ]; then
    for b in "${BINS[@]}"; do
      if [ -f "$PREV_DIR/$b" ]; then
        if install -m 755 "$PREV_DIR/$b" "$BIN_DIR/$b.new" && mv -f "$BIN_DIR/$b.new" "$BIN_DIR/$b"; then :; fi
      fi
    done
    rm -rf "$tmp"
    return 1
  fi
  install -d -m 755 "$DOC_DIR" "$DOC_DIR/examples"
  cp -f "$d/README.md" "$d"/docs/*.md "$DOC_DIR/" 2>/dev/null || true
  cp -f "$d"/deploy/*.example "$DOC_DIR/examples/" 2>/dev/null || true
  rm -rf "$tmp"
  write_runner
  write_units
  refresh_ver
  ok "已安装 tsubasa v$XVER"
}

restore_prev() {
  local b
  [ -x "$PREV_DIR/tsubasa-tun" ] || return 1
  for b in "${BINS[@]}"; do
    [ -f "$PREV_DIR/$b" ] || continue
    install -m 755 "$PREV_DIR/$b" "$BIN_DIR/$b.new" && mv -f "$BIN_DIR/$b.new" "$BIN_DIR/$b" || return 1
  done
  refresh_ver
  return 0
}

apply_after_update() {
  local svc
  for svc in tsubasa-tun tsubasa-server tsubasa-client tsubasa-middle; do
    is_up "$svc" || continue
    if [ "$svc" = tsubasa-tun ] && [ "$(tun_mode)" = server ]; then
      init_do reload "$svc"
      sleep 0.8
      if ! is_up "$svc"; then
        init_do restart "$svc"
      fi
    else
      init_do restart "$svc"
    fi
    if wait_up "$svc"; then ok "$svc 已运行新版本"; else warn "$svc 重启失败"; fi
  done
}

# ── 配置备份 / 恢复 ──
cfg_backup() { [ -f "$1" ] && cp -p "$1" "$1.bak"; }
cfg_restore() {
  if [ -f "$1.bak" ]; then mv -f "$1.bak" "$1"; else rm -f "$1"; fi
}
cfg_drop_bak() { rm -f "$1.bak"; }

port_hint() { # listen transport
  local r=${1##*:} proto=UDP
  [ "${2:-udp}" = udp ] || proto="UDP + TCP"
  inf "请在云安全组 / 本机防火墙放行 $proto 端口 $r"
}

# ── 配置校验 / 应用 ──
tun_check() { # file
  local out
  out=$("$BIN_DIR/tsubasa-tun" -config "$1" -check 2>&1) || {
    printf '%s\n' "$out"
    return 1
  }
}

smoke_check() { # role 临时检查（服务未运行时）：timeout 1 启动，超时=存活即成功
  local role=$1 rc out
  command -v timeout >/dev/null 2>&1 || return 0
  case $role in
    tun-server | tun-client)
      out=$(timeout 1 "$BIN_DIR/tsubasa-tun" -config "$TUN_CFG" 2>&1)
      rc=$?
      ;;
    server)
      out=$(timeout 1 "$BIN_DIR/tsubasa-server" -config "$SRV_CFG" -firewall=false 2>&1)
      rc=$?
      ;;
    middle)
      out=$(timeout 1 "$BIN_DIR/tsubasa-middle" -config "$MID_CFG" -firewall=false 2>&1)
      rc=$?
      ;;
    client)
      out=$(timeout 1 "$RUNNER" 2>&1)
      rc=$?
      ;;
    *) return 0 ;;
  esac
  case $rc in 0 | 124 | 137 | 143) return 0 ;; esac
  printf '%s\n' "$out" | tail -n 5
  return 1
}

# ── 交互输入辅助 ──
ask_listen() { # var prompt default
  local _v
  while :; do
    ask _v "$2" "$3"
    if valid_listen "$_v"; then
      printf -v "$1" '%s' "$_v"
      return 0
    fi
    bad "格式无效：应为 :端口 或 HOST:端口，端口范围如 :15300-15307"
  done
}

ask_hostport() { # var prompt default [list]
  local _v
  while :; do
    ask _v "$2" "$3"
    if [ "${4:-0}" = 1 ]; then
      valid_hostport_list "$_v" && {
        printf -v "$1" '%s' "$_v"
        return 0
      }
      bad "格式无效：应为 host:port（多个用逗号分隔）"
    else
      valid_hostport_one "$_v" && {
        printf -v "$1" '%s' "$_v"
        return 0
      }
      bad "格式无效：应为 host:port，例如 example.com:15300"
    fi
  done
}

ask_int() { # var prompt default min max
  local _v
  while :; do
    ask _v "$2" "$3"
    if [[ $_v =~ ^[0-9]{1,5}$ ]] && [ "$((10#$_v))" -ge "$4" ] && [ "$((10#$_v))" -le "$5" ]; then
      printf -v "$1" '%s' "$((10#$_v))"
      return 0
    fi
    bad "请输入 $4-$5 之间的整数"
  done
}

ask_pw() { # var prompt current [allow_empty]
  local _cur=${3:-} _r _allow=${4:-0} hint
  if [ -n "$_cur" ]; then
    hint="当前 ${_cur:0:6}…，留空保持"
  elif [ "$_allow" = 1 ]; then
    hint="留空不使用"
  else
    hint="留空随机生成"
  fi
  while :; do
    ask "$1" "$2${D}（$hint，r=随机）${N}" ""
    _r=${!1}
    if [ -z "$_r" ]; then
      if [ -n "$_cur" ]; then
        _r=$_cur
      elif [ "$_allow" = 1 ]; then
        _r=""
      else
        _r=$(gen_secret)
      fi
      break
    fi
    if [ "$_r" = r ]; then
      _r=$(gen_secret)
      break
    fi
    if [[ $_r == *[\"\\[:space:]]* ]]; then
      bad "密码不能包含引号、反斜杠或空白"
      continue
    fi
    if [ ${#_r} -lt 8 ]; then
      bad "密码至少 8 位"
      continue
    fi
    break
  done
  printf -v "$1" '%s' "$_r"
}

ask_transport() { # var prompt current
  local _cur=${3:-udp} _c=0 _i _opts=(udp auto faketcp)
  for _i in 0 1 2; do
    if [ "${_opts[$_i]}" = "$_cur" ]; then
      _c=$((_i + 1))
      break
    fi
  done
  if choose _c "$2" "udp（仅 UDP）" "auto（UDP + fake-TCP 自动）" "faketcp（仅 TCP 头伪装）"; then
    printf -v "$1" '%s' "${_opts[$((_c - 1))]}"
  else
    printf -v "$1" '%s' "$_cur"
  fi
}

ask_look() { # var prompt current
  local _cur=${3:-} _c=1
  [ "$_cur" = quic ] && _c=2
  if choose _c "$2" "无（仅 -obfs 混淆）" "quic（模拟浏览器 HTTP/3 连接）"; then
    if [ "$_c" = 2 ]; then printf -v "$1" '%s' quic; else printf -v "$1" '%s' ""; fi
  else
    printf -v "$1" '%s' "$_cur"
  fi
}

apply_tun() {
  local was=0
  chmod 600 "$TUN_CFG"
  write_units
  is_up tsubasa-tun && was=1
  if [ $was = 1 ]; then
    if [ "$(tun_mode)" = server ]; then
      init_do reload tsubasa-tun
      sleep 0.8
      if ! is_up tsubasa-tun; then
        warn "热重载失败，改为重启"
        init_do restart tsubasa-tun
      fi
    else
      init_do restart tsubasa-tun
    fi
    if wait_up tsubasa-tun; then
      ok "配置已应用（服务运行中）"
    else
      err "服务启动失败"
      svc_log_tail tsubasa-tun | pipe_say
      return 1
    fi
  else
    ok "配置已保存"
    if yn "立即启动服务？" y; then
      svc_enable tsubasa-tun
      init_do start tsubasa-tun
      if wait_up tsubasa-tun; then
        ok "服务已启动"
      else
        err "启动失败"
        svc_log_tail tsubasa-tun | pipe_say
        return 1
      fi
    fi
  fi
}

apply_role() { # role：server / client / middle
  local role=$1 svc cfg out was=0
  svc=$(role_svc "$role")
  cfg=$(role_cfg "$role")
  chmod 600 "$cfg"
  write_units
  is_up "$svc" && was=1
  if [ $was = 0 ]; then
    if ! out=$(smoke_check "$role"); then
      err "配置校验失败"
      printf '%s\n' "$out" | pipe_say
      cfg_restore "$cfg"
      if [ "$role" = client ]; then gen_client_env; fi
      return 1
    fi
  fi
  cfg_drop_bak "$cfg"
  if [ $was = 1 ]; then
    init_do restart "$svc"
    if wait_up "$svc"; then
      ok "配置已应用（服务运行中）"
    else
      err "服务启动失败"
      svc_log_tail "$svc" | pipe_say
      return 1
    fi
  else
    ok "配置已保存"
    if yn "立即启动服务？" y; then
      svc_enable "$svc"
      init_do start "$svc"
      if wait_up "$svc"; then
        ok "服务已启动"
      else
        err "启动失败"
        svc_log_tail "$svc" | pipe_say
        return 1
      fi
    fi
  fi
}

# ── 配置向导：tsubasa-tun 服务端 ──
conf_tun_server() {
  local listen tunaddr gw streams fec multi transport c2c maxrate usepeers looksite firewall pw out
  screen "出口服务端配置"
  if [ -f "$TUN_CFG" ] && [ "$(tun_mode)" != server ]; then
    warn "当前 tun.toml 为客户端模式，切换为服务端会覆盖原配置"
    yn "继续切换为服务端模式？" n || return 1
    cp -p "$TUN_CFG" "$TUN_CFG.bak"
    rm -f "$TUN_CFG"
  fi
  [ -e /dev/net/tun ] || warn "未找到 /dev/net/tun（TUN/TAP），tsubasa-tun 可能无法启动"
  ask_listen listen "监听地址:端口（:15300 或端口范围 :15300-15307）" "$(cget "$TUN_CFG" listen ':15300')"
  while :; do
    ask tunaddr "隧道网段（如 10.9.0.1/24，可逗号加 IPv6：10.9.0.1/24,fd09::1/64）" "$(cget "$TUN_CFG" tun-addr '10.9.0.1/24')"
    valid_tun_addr "$tunaddr" && break
    bad "格式无效，例如 10.9.0.1/24"
  done
  [ "$(cbool "$TUN_CFG" gateway true)" = 1 ] && gw=y || gw=n
  yn "网关模式：转发并 NAT 客户端流量（-gateway）？" "$gw" && gw=1 || gw=0
  [ "$(cbool "$TUN_CFG" streams true)" = 1 ] && streams=y || streams=n
  yn "流模式：把 TCP 连接作为流打开（-streams，yamabiko 加速必开）？" "$streams" && streams=1 || streams=0
  [ "$(cbool "$TUN_CFG" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec）？" "$fec" && fec=1 || fec=0
  [ "$(cbool "$TUN_CFG" multi true)" = 1 ] && multi=y || multi=n
  yn "多客户端（-multi，每客户端独立内网地址）？" "$multi" && multi=1 || multi=0
  ask_transport transport "传输方式（-transport）" "$(cget "$TUN_CFG" transport udp)"
  [ "$(cbool "$TUN_CFG" client-to-client false)" = 1 ] && c2c=y || c2c=n
  yn "客户端之间互通（-client-to-client）？" "$c2c" && c2c=1 || c2c=0
  while :; do
    ask maxrate "端口限速（如 100M，留空不限）" "$(cget "$TUN_CFG" max-rate '')"
    if [ -z "$maxrate" ] || [[ $maxrate =~ ^[0-9]+[kKmMgG]?$ ]]; then break; fi
    bad "格式无效，例如 100M"
  done
  [ -n "$(cget "$TUN_CFG" peers '')" ] && usepeers=y || usepeers=n
  yn "使用客户端名单 peers.toml（每客户端独立密码/地址）？" "$usepeers" && usepeers=1 || usepeers=0
  if [ $usepeers = 1 ] && [ -z "$(peers_names)" ]; then
    warn "peers 名单为空（服务端要求至少一个客户端）：先不启用，添加客户端后可在「客户端名单 peers」中启用"
    usepeers=0
  fi
  while :; do
    ask looksite "伪装站点 host:port（-look-site，留空自动，仅 look=quic 时用）" "$(cget "$TUN_CFG" look-site '')"
    if [ -z "$looksite" ] || valid_hostport_one "$looksite"; then break; fi
    bad "格式无效，例如 www.example.org:443"
  done
  [ "$(cbool "$TUN_CFG" firewall true)" = 1 ] && firewall=y || firewall=n
  yn "自动管理本机防火墙规则（-firewall）？" "$firewall" && firewall=1 || firewall=0
  if [ $usepeers = 1 ]; then
    ask_pw pw "共享密码（可留空：仅服务 peers 名单中的客户端）" "$(cget "$TUN_CFG" password '')" 1
  else
    ask_pw pw "共享密码（-password）" "$(cget "$TUN_CFG" password '')"
  fi
  cfg_backup "$TUN_CFG"
  toml_set "$TUN_CFG" mode '"server"'
  toml_set "$TUN_CFG" listen "$(tq "$listen")"
  toml_set "$TUN_CFG" tun-addr "$(tq "$tunaddr")"
  set_bool "$TUN_CFG" gateway "$gw"
  set_bool "$TUN_CFG" streams "$streams"
  set_bool "$TUN_CFG" fec "$fec"
  set_bool "$TUN_CFG" multi "$multi"
  set_str "$TUN_CFG" transport "$transport"
  set_bool "$TUN_CFG" client-to-client "$c2c"
  set_str "$TUN_CFG" max-rate "$maxrate"
  if [ $usepeers = 1 ]; then
    [ -f "$PEERS_CFG" ] || {
      : >"$PEERS_CFG"
      chmod 600 "$PEERS_CFG"
    }
    toml_set "$TUN_CFG" peers "$(tq "$PEERS_CFG")"
  else
    toml_del "$TUN_CFG" peers
  fi
  set_str "$TUN_CFG" look-site "$looksite"
  set_bool "$TUN_CFG" firewall "$firewall"
  set_str "$TUN_CFG" password "$pw"
  chmod 600 "$TUN_CFG"
  if ! out=$(tun_check "$TUN_CFG"); then
    err "配置校验失败"
    printf '%s\n' "$out" | pipe_say
    cfg_restore "$TUN_CFG"
    return 1
  fi
  cfg_drop_bak "$TUN_CFG"
  apply_tun || return 1
  port_hint "$listen" "$transport"
  [ $streams = 1 ] || warn "未启用 streams：yamabiko 的 TCP 将以包模式传输，在丢包链路上会慢很多"
  [ $usepeers = 1 ] && inf "可在「客户端名单 peers」中添加客户端并生成链接"
  return 0
}

# ── 配置向导：tsubasa-tun 客户端 ──
conf_tun_client() {
  local server tunaddr routes tunname tunmtu fec obfs look lookname transport paths via viapw pw out
  screen "VPN 客户端配置"
  if [ -f "$TUN_CFG" ] && [ "$(tun_mode)" != client ]; then
    warn "当前 tun.toml 为服务端模式，切换为客户端会覆盖原配置"
    yn "继续切换为客户端模式？" n || return 1
    cp -p "$TUN_CFG" "$TUN_CFG.bak"
    rm -f "$TUN_CFG"
  fi
  [ -e /dev/net/tun ] || warn "未找到 /dev/net/tun（TUN/TAP），tsubasa-tun 可能无法启动"
  local conn=1
  [ -n "$(cget "$TUN_CFG" via '')" ] && conn=2
  choose conn "连接方式" "直连服务端（-server）" "经由中继链（-via，tsubasa-middle / -carry-listen）" || conn=1
  if [ "$conn" = 1 ]; then
    ask_hostport server "服务端地址（host:port，多个用逗号分隔做故障切换）" "$(cget "$TUN_CFG" server '')" 1
    via=""
    viapw=""
  else
    server=""
    ask_hostport via "中继链首跳地址（-via，host:port，多个逗号分隔）" "$(cget "$TUN_CFG" via '')" 1
    ask_pw viapw "中继链密码（-via-password）" "$(cget "$TUN_CFG" via-password '')"
  fi
  while :; do
    ask tunaddr "本机隧道地址（如 10.9.0.2/24）" "$(cget "$TUN_CFG" tun-addr '10.9.0.2/24')"
    valid_tun_addr "$tunaddr" && break
    bad "格式无效，例如 10.9.0.2/24"
  done
  while :; do
    ask routes "经隧道转发的网段（逗号分隔，0.0.0.0/0=全局）" "$(cget "$TUN_CFG" routes '0.0.0.0/0')"
    valid_routes "$routes" && break
    bad "格式无效，例如 0.0.0.0/0 或 10.0.0.0/8,192.168.0.0/16"
  done
  while :; do
    ask tunname "TUN 网卡名（-tun）" "$(cget "$TUN_CFG" tun 'tsub0')"
    [[ $tunname =~ ^[A-Za-z0-9_.-]{1,15}$ ]] && break
    bad "网卡名需为 1-15 位字母数字._-"
  done
  ask_int tunmtu "TUN MTU（-tun-mtu）" "$(cget "$TUN_CFG" tun-mtu 1380)" 576 65000
  [ "$(cbool "$TUN_CFG" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec，需服务端同样开启）？" "$fec" && fec=1 || fec=0
  [ "$(cbool "$TUN_CFG" obfs true)" = 1 ] && obfs=y || obfs=n
  yn "混淆（-obfs）？" "$obfs" && obfs=1 || obfs=0
  ask_look look "线路外观（-look）" "$(cget "$TUN_CFG" look '')"
  if [ "$look" = quic ] && [ "$obfs" = 1 ]; then
    obfs=0
    inf "look=quic 取代 obfs，已自动关闭 -obfs"
  fi
  lookname=$(cget "$TUN_CFG" look-name '')
  if [ "$look" = quic ]; then
    while :; do
      ask lookname "QUIC 外观请求的域名（-look-name，留空自动选择）" "$lookname"
      if [ -z "$lookname" ] || [[ $lookname =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then break; fi
      bad "域名格式无效"
    done
  else
    lookname=""
  fi
  ask_transport transport "传输方式（-transport）" "$(cget "$TUN_CFG" transport udp)"
  ask_int paths "路径数（-paths，多路由并发/择优）" "$(cget "$TUN_CFG" paths 1)" 1 16
  ask_pw pw "连接密码（与服务端一致）" "$(cget "$TUN_CFG" password '')"
  cfg_backup "$TUN_CFG"
  toml_set "$TUN_CFG" mode '"client"'
  set_str "$TUN_CFG" server "$server"
  toml_set "$TUN_CFG" tun-addr "$(tq "$tunaddr")"
  toml_set "$TUN_CFG" routes "$(tq "$routes")"
  toml_set "$TUN_CFG" tun "$(tq "$tunname")"
  toml_set "$TUN_CFG" tun-mtu "$tunmtu"
  set_bool "$TUN_CFG" fec "$fec"
  set_bool "$TUN_CFG" obfs "$obfs"
  set_str "$TUN_CFG" look "$look"
  set_str "$TUN_CFG" look-name "$lookname"
  toml_set "$TUN_CFG" transport "$(tq "$transport")"
  toml_set "$TUN_CFG" paths "$paths"
  set_str "$TUN_CFG" via "$via"
  set_str "$TUN_CFG" via-password "$viapw"
  toml_set "$TUN_CFG" password "$(tq "$pw")"
  chmod 600 "$TUN_CFG"
  if ! out=$(tun_check "$TUN_CFG"); then
    if [[ $out == *resolve* ]] && yn "服务端地址暂时无法解析，仍要保存配置？" y; then
      :
    else
      err "配置校验失败"
      printf '%s\n' "$out" | pipe_say
      cfg_restore "$TUN_CFG"
      return 1
    fi
  fi
  cfg_drop_bak "$TUN_CFG"
  apply_tun
}

# ── 配置向导：tsubasa-server（单应用 UDP 转发服务端）──
conf_server() {
  local listen upstream fec transport workers idle looksite firewall pw
  screen "UDP 转发服务端配置"
  ask_listen listen "监听地址:端口（:15300 或端口范围）" "$(cget "$SRV_CFG" listen ':15300')"
  ask_hostport upstream "上游 UDP 服务地址（如 WireGuard：127.0.0.1:51820）" "$(cget "$SRV_CFG" upstream '127.0.0.1:51820')"
  [ "$(cbool "$SRV_CFG" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec，需客户端同样开启）？" "$fec" && fec=1 || fec=0
  ask_transport transport "传输方式（-transport）" "$(cget "$SRV_CFG" transport udp)"
  ask_int workers "接收工作线程数（-workers）" "$(cget "$SRV_CFG" workers 1)" 1 64
  while :; do
    ask idle "会话空闲超时（-idle，如 2m）" "$(cget "$SRV_CFG" idle '2m')"
    [[ $idle =~ ^[0-9]+(ms|s|m|h)$ ]] && break
    bad "格式无效，例如 2m、90s"
  done
  while :; do
    ask looksite "伪装站点 host:port（-look-site，留空自动）" "$(cget "$SRV_CFG" look-site '')"
    if [ -z "$looksite" ] || valid_hostport_one "$looksite"; then break; fi
    bad "格式无效，例如 www.example.org:443"
  done
  [ "$(cbool "$SRV_CFG" firewall true)" = 1 ] && firewall=y || firewall=n
  yn "自动管理本机防火墙规则（-firewall）？" "$firewall" && firewall=1 || firewall=0
  ask_pw pw "共享密码（与客户端一致）" "$(cget "$SRV_CFG" password '')"
  cfg_backup "$SRV_CFG"
  toml_set "$SRV_CFG" listen "$(tq "$listen")"
  toml_set "$SRV_CFG" upstream "$(tq "$upstream")"
  set_bool "$SRV_CFG" fec "$fec"
  toml_set "$SRV_CFG" transport "$(tq "$transport")"
  toml_set "$SRV_CFG" workers "$workers"
  toml_set "$SRV_CFG" idle "$(tq "$idle")"
  set_str "$SRV_CFG" look-site "$looksite"
  set_bool "$SRV_CFG" firewall "$firewall"
  toml_set "$SRV_CFG" password "$(tq "$pw")"
  chmod 600 "$SRV_CFG"
  apply_role server || return 1
  port_hint "$listen" "$transport"
}

# ── 配置向导：tsubasa-client（单应用 UDP 转发客户端）──
conf_client() {
  local listen server fec obfs paths transport look lookname pw
  screen "UDP 转发客户端配置"
  ask_listen listen "本地监听地址（应用把流量发到这里）" "$(cget "$CLI_CFG" listen '127.0.0.1:15301')"
  ask_hostport server "服务端地址（host:port，多个用逗号分隔做故障切换）" "$(cget "$CLI_CFG" server '')" 1
  [ "$(cbool "$CLI_CFG" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec，需服务端同样开启）？" "$fec" && fec=1 || fec=0
  [ "$(cbool "$CLI_CFG" obfs true)" = 1 ] && obfs=y || obfs=n
  yn "混淆（-obfs）？" "$obfs" && obfs=1 || obfs=0
  ask_transport transport "传输方式（-transport）" "$(cget "$CLI_CFG" transport udp)"
  ask_int paths "路径数（-paths，多路由并发/择优）" "$(cget "$CLI_CFG" paths 1)" 1 16
  ask_look look "线路外观（-look）" "$(cget "$CLI_CFG" look '')"
  if [ "$look" = quic ] && [ "$obfs" = 1 ]; then
    obfs=0
    inf "look=quic 取代 obfs，已自动关闭 -obfs"
  fi
  lookname=$(cget "$CLI_CFG" look-name '')
  if [ "$look" = quic ]; then
    while :; do
      ask lookname "QUIC 外观请求的域名（-look-name，留空自动选择）" "$lookname"
      if [ -z "$lookname" ] || [[ $lookname =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then break; fi
      bad "域名格式无效"
    done
  else
    lookname=""
  fi
  ask_pw pw "共享密码（与服务端一致）" "$(cget "$CLI_CFG" password '')"
  cfg_backup "$CLI_CFG"
  toml_set "$CLI_CFG" listen "$(tq "$listen")"
  toml_set "$CLI_CFG" server "$(tq "$server")"
  set_bool "$CLI_CFG" fec "$fec"
  set_bool "$CLI_CFG" obfs "$obfs"
  toml_set "$CLI_CFG" transport "$(tq "$transport")"
  toml_set "$CLI_CFG" paths "$paths"
  set_str "$CLI_CFG" look "$look"
  set_str "$CLI_CFG" look-name "$lookname"
  toml_set "$CLI_CFG" password "$(tq "$pw")"
  chmod 600 "$CLI_CFG"
  gen_client_env
  apply_role client
}

# ── 配置向导：tsubasa-middle（中继节点）──
conf_middle() {
  local listen next password uppw fec obfs transport paths workers looksite firewall
  screen "中继节点配置"
  ask_listen listen "下游监听地址:端口（面向客户端）" "$(cget "$MID_CFG" listen ':15300')"
  ask_hostport next "下一跳地址（-next，host:port，多个逗号分隔）" "$(cget "$MID_CFG" next '')" 1
  ask_pw password "下游密码（客户端连到这里用）" "$(cget "$MID_CFG" password '')"
  ask_pw uppw "上游密码（-up-password，留空与下游相同）" "$(cget "$MID_CFG" up-password '')" 1
  [ "$(cbool "$MID_CFG" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec）？" "$fec" && fec=1 || fec=0
  [ "$(cbool "$MID_CFG" obfs true)" = 1 ] && obfs=y || obfs=n
  yn "到下一跳的混淆（-obfs）？" "$obfs" && obfs=1 || obfs=0
  ask_transport transport "下游传输方式（-transport）" "$(cget "$MID_CFG" transport udp)"
  ask_int paths "到下一跳的路径数（-paths）" "$(cget "$MID_CFG" paths 1)" 1 16
  ask_int workers "下游接收线程数（-workers）" "$(cget "$MID_CFG" workers 1)" 1 64
  while :; do
    ask looksite "伪装站点 host:port（-look-site，留空自动）" "$(cget "$MID_CFG" look-site '')"
    if [ -z "$looksite" ] || valid_hostport_one "$looksite"; then break; fi
    bad "格式无效，例如 www.example.org:443"
  done
  [ "$(cbool "$MID_CFG" firewall true)" = 1 ] && firewall=y || firewall=n
  yn "自动管理本机防火墙规则（-firewall）？" "$firewall" && firewall=1 || firewall=0
  cfg_backup "$MID_CFG"
  toml_set "$MID_CFG" listen "$(tq "$listen")"
  toml_set "$MID_CFG" next "$(tq "$next")"
  toml_set "$MID_CFG" password "$(tq "$password")"
  set_str "$MID_CFG" up-password "$uppw"
  set_bool "$MID_CFG" fec "$fec"
  set_bool "$MID_CFG" obfs "$obfs"
  toml_set "$MID_CFG" transport "$(tq "$transport")"
  toml_set "$MID_CFG" paths "$paths"
  toml_set "$MID_CFG" workers "$workers"
  set_str "$MID_CFG" look-site "$looksite"
  set_bool "$MID_CFG" firewall "$firewall"
  chmod 600 "$MID_CFG"
  apply_role middle || return 1
  port_hint "$listen" "$transport"
}

# ── tsubasa-client 不支持 -config：从 client.toml 生成 client.env ──
gen_client_env() {
  local f=$CLI_CFG flags='' pw v key
  pw=$(cget "$f" password '')
  for key in listen server transport look look-name paths mtu window policy obfs-prefix \
    fec fec-gen fec-min fec-target harq cc obfs autotune report hop keepalive \
    renew-flows reorder reorder-hold reorder-depth calibrate pmtu metrics v; do
    v=$(toml_get "$f" "$key" 2>/dev/null) || continue
    [ -n "$v" ] || continue
    case $key in
      fec | obfs | cc | v)
        [ "$v" = true ] && flags+=" -$key"
        ;;
      harq | calibrate | pmtu | reorder | renew-flows)
        if [ "$v" = true ]; then flags+=" -$key"; else flags+=" -$key=false"; fi
        ;;
      *)
        flags+=" -$key $v"
        ;;
    esac
  done
  {
    printf '# 由 tsubasa.sh 生成；请修改 %s 后重新保存\n' "$CLI_CFG"
    printf 'TSUBASA_PASSWORD=%s\n' "$(shq "$pw")"
    printf 'TSUBASA_FLAGS=%s\n' "$(shq "${flags# }")"
  } >"$CLI_ENV"
  chmod 600 "$CLI_ENV"
}

# ── 客户端名单 peers.toml ──
peers_names() {
  [ -f "$PEERS_CFG" ] || return 0
  awk '
    /^[ \t]*\[[^]]+\][ \t]*$/ { n=$0; sub(/^[ \t]*\[/, "", n); sub(/\].*$/, "", n); print n }
  ' "$PEERS_CFG"
}

peer_raw() { # name key
  [ -f "$PEERS_CFG" ] || return 1
  awk -v name="$1" -v key="$2" '
    /^[ \t]*\[[^]]+\][ \t]*$/ { cur=$0; sub(/^[ \t]*\[/, "", cur); sub(/\].*$/, "", cur); next }
    cur==name {
      l=$0; sub(/^[ \t]+/, "", l)
      if (index(l, key)==1) { r=substr(l, length(key)+1); if (r ~ /^[ \t]*=/) { sub(/^[ \t]*=[ \t]*/, "", r); print r; exit } }
    }
  ' "$PEERS_CFG"
}

peer_get() {
  local raw
  raw=$(peer_raw "$1" "$2") || return 1
  toml_unquote "$raw"
}

peer_exists() { peers_names | grep -qxF "$1"; }

peer_add() { # name password ips to
  local name=$1 pw=$2 ips=$3 to=$4 arr='' x parts
  {
    printf '\n[%s]\npassword = %s\n' "$name" "$(tq "$pw")"
    if [ "$ips" = none ]; then
      printf 'ips = "none"\n'
    else
      IFS=, read -ra parts <<<"$ips"
      for x in "${parts[@]}"; do arr+="${arr:+, }$(tq "$x")"; done
      printf 'ips = [%s]\n' "$arr"
    fi
    [ -n "$to" ] && printf 'to = %s\n' "$(tq "$to")"
  } >>"$PEERS_CFG"
  chmod 600 "$PEERS_CFG"
}

peer_del() { # name
  local tmp
  [ -f "$PEERS_CFG" ] || return 0
  tmp=$(mktemp "$PEERS_CFG.XXXXXX") || return 1
  awk -v name="$1" '
    /^[ \t]*\[[^]]+\][ \t]*$/ {
      cur=$0; sub(/^[ \t]*\[/, "", cur); sub(/\].*$/, "", cur)
      skip=(cur==name)
      if (!skip) print
      next
    }
    !skip { print }
  ' "$PEERS_CFG" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$PEERS_CFG"
}

valid_ip_item() {
  local x=$1 ip
  [[ $x == */* ]] && ip=${x%/*} || ip=$x
  if [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then return 0; fi
  valid_ipv6 "$ip"
}

valid_ip_list() { # ip[,ip...] 或 none
  local x parts
  [ "$1" = none ] && return 0
  IFS=, read -ra parts <<<"$1"
  [ ${#parts[@]} -ge 1 ] || return 1
  for x in "${parts[@]}"; do valid_ip_item "$x" || return 1; done
}

next_free_ip() {
  local base pre i
  base=$(cget "$TUN_CFG" tun-addr '10.9.0.1/24')
  base=${base%%,*}
  base=${base%%/*}
  pre=${base%.*}
  for i in $(seq 2 254); do
    if ! grep -q "\"$pre\.$i\"" "$PEERS_CFG" 2>/dev/null; then
      echo "$pre.$i"
      return 0
    fi
  done
  echo "$pre.2"
}

peers_reload() {
  if is_up tsubasa-tun && [ "$(tun_mode)" = server ]; then
    init_do reload tsubasa-tun
    sleep 0.5
    if is_up tsubasa-tun; then
      ok "已通知服务重新读取名单"
      return 0
    fi
    warn "服务重载后异常，请检查日志"
    return 1
  fi
  inf "服务未运行，名单将在启动时生效"
  return 0
}

show_peers() {
  local n pw ips to ref first=1
  if [ ! -f "$PEERS_CFG" ] || [ -z "$(peers_names)" ]; then
    dim "名单为空（$PEERS_CFG）"
    return 0
  fi
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    pw=$(peer_get "$n" password || true)
    ips=$(peer_get "$n" ips || true)
    case $ips in
      \[*\])
        ips=${ips#\[}
        ips=${ips%\]}
        ips=${ips//\"/}
        ips=${ips//, /,}
        ;;
    esac
    to=$(peer_get "$n" to || true)
    ref=$(peer_get "$n" refuse || true)
    if [ $first = 1 ]; then
      printf '%s%-16s %-22s %-14s %s%s\n' "$D" "名称" "内网地址" "转发到" "密码" "$N"
      first=0
    fi
    printf '%-16s %-22s %-14s %s%s\n' "$n" "${ips:-—}" "${to:-—}" "${pw:0:6}…" "${ref:+ ${Y}[拒:${ref}]${N}}"
    BUF+="$n ${ips:-$to}"$'\n'
  done < <(peers_names)
}

menu_peers() {
  local c n names arr pw ips to
  while :; do
    screen "客户端名单 peers"
    show_peers
    item 1 "添加客户端"
    item 2 "删除客户端"
    item 3 "生成客户端 yamabiko 链接"
    item 4 "热重载名单"
    sel c
    case $c in
      1)
        screen "添加客户端"
        while :; do
          ask n "客户端名称（字母数字._-）" ""
          if ! [[ $n =~ ^[A-Za-z0-9_.-]{1,32}$ ]]; then
            bad "名称格式无效"
            continue
          fi
          if peer_exists "$n"; then
            bad "名称 $n 已存在"
            continue
          fi
          break
        done
        ask_pw pw "该客户端密码" ""
        while :; do
          ask ips "隧道内地址（逗号分隔，如 $(next_free_ip)；none=仅流代理）" "$(next_free_ip)"
          valid_ip_list "$ips" && break
          bad "地址格式无效，例如 10.9.0.2 或 10.9.0.2,fd09::2"
        done
        while :; do
          ask to "转发到其他节点（to=节点名，留空普通客户端）" ""
          if [ -z "$to" ] || [[ $to =~ ^[A-Za-z0-9_.-]{1,32}$ ]]; then break; fi
          bad "节点名格式无效"
        done
        [ -f "$PEERS_CFG" ] || {
          : >"$PEERS_CFG"
          chmod 600 "$PEERS_CFG"
        }
        peer_add "$n" "$pw" "$ips" "$to"
        ok "已添加客户端 $n"
        if [ -z "$(cget "$TUN_CFG" peers '')" ] && [ -f "$TUN_CFG" ] && [ "$(tun_mode)" = server ]; then
          if yn "在 tun.toml 中启用 peers 名单？" y; then
            toml_set "$TUN_CFG" peers "$(tq "$PEERS_CFG")"
            peers_reload
          fi
        else
          peers_reload
        fi
        pause
        ;;
      2)
        screen "删除客户端"
        names=$(peers_names)
        [ -n "$names" ] || {
          inf "名单为空"
          pause
          continue
        }
        mapfile -t arr <<<"$names"
        choose c "选择要删除的客户端" "${arr[@]}" || continue
        n=${arr[$((c - 1))]}
        yn "确定删除客户端 $n？" n || continue
        peer_del "$n"
        ok "已删除 $n"
        if [ -z "$(peers_names)" ] && [ -n "$(cget "$TUN_CFG" peers '')" ]; then
          warn "peers 名单已空：tun.toml 仍引用 peers 文件，重载会失败"
          if yn "关闭 peers（改用共享密码）？" n; then
            toml_del "$TUN_CFG" peers
          fi
        fi
        peers_reload
        pause
        ;;
      3)
        show_tun_links 1
        pause
        ;;
      4)
        peers_reload
        pause
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 生成 yamabiko 链接 ──
show_tun_links() { # [$1=1 强制带 -peers]
  local host out extra=() srv
  [ -f "$TUN_CFG" ] || {
    err "尚未配置 tsubasa-tun"
    return 1
  }
  [ "$(tun_mode)" = server ] || {
    err "仅服务端模式可生成 yamabiko 链接"
    return 1
  }
  if [ "${1:-0}" = 1 ] && [ -f "$PEERS_CFG" ]; then
    extra=(-peers "$PEERS_CFG")
  fi
  get_ip
  srv=${IP4:-example.com}
  ask host "客户端访问服务端的地址（域名或 IP）" "$srv"
  [ -n "$host" ] || return 1
  out=$("$BIN_DIR/tsubasa-tun" -config "$TUN_CFG" "${extra[@]}" -link "$host" 2>&1) || {
    err "生成失败"
    printf '%s\n' "$out" | pipe_say
    return 1
  }
  rule
  printf '%s\n' "$out" | pipe_say
  rule
  inf "把链接粘贴到 yamabiko 面板；链接含密码，请勿公开"
  [ "$(cbool "$TUN_CFG" streams true)" = 1 ] || warn "服务端未启用 streams，yamabiko 的 TCP 将走包模式（较慢）"
  return 0
}

# ── 查看 / 编辑配置 ──
show_cfg() { # file
  [ -f "$1" ] || {
    err "尚未配置"
    return 1
  }
  rule
  sed -E 's/^([[:space:]]*(password|up-password|via-password|carry-password)[[:space:]]*=[[:space:]]*").*/\1••••••"/' "$1" | pipe_say
  rule
}

edit_role_cfg() { # role
  local role=$1 f ed out
  f=$(role_cfg "$role")
  [ -f "$f" ] || {
    err "尚未配置"
    return 1
  }
  ed=${EDITOR:-}
  if [ -z "$ed" ]; then
    for ed in nano vim vi; do
      command -v "$ed" >/dev/null 2>&1 && break
    done
  fi
  command -v "$ed" >/dev/null 2>&1 || {
    err "找不到编辑器（nano / vim / vi）"
    return 1
  }
  cp -p "$f" "$f.bak"
  "$ed" "$f"
  chmod 600 "$f"
  if [ "$role" = client ]; then gen_client_env; fi
  case $role in
    tun-server | tun-client)
      if ! out=$(tun_check "$f"); then
        err "配置校验失败，已恢复原配置"
        printf '%s\n' "$out" | pipe_say
        cfg_restore "$f"
        return 1
      fi
      cfg_drop_bak "$f"
      apply_tun
      ;;
    *)
      if ! apply_role "$role"; then
        if [ "$role" = client ]; then gen_client_env; fi
        return 1
      fi
      ;;
  esac
}

# ── 角色菜单 ──
role_menu() {
  local role=$1 svc c cfg
  svc=$(role_svc "$role")
  cfg=$(role_cfg "$role")
  while :; do
    screen "$(role_name "$role") · $svc"
    if role_configured "$role"; then
      if is_up "$svc"; then say "${G}● 运行中${N}"; else say "${Y}○ 已停止${N}"; fi
      say "${D}配置：$cfg${N}"
    else
      say "${D}尚未配置${N}"
    fi
    item 1 "配置向导"
    item 2 "查看配置"
    item 3 "手动编辑配置"
    if [ "$role" = tun-server ]; then
      item 4 "生成 yamabiko 链接"
      item 5 "客户端名单 peers"
      item 6 "服务管理（启动/停止/重启/日志）"
    else
      item 4 "服务管理（启动/停止/重启/日志）"
    fi
    sel c
    case $c in
      1)
        case $role in
          tun-server) conf_tun_server ;;
          tun-client) conf_tun_client ;;
          server) conf_server ;;
          client) conf_client ;;
          middle) conf_middle ;;
        esac
        pause
        ;;
      2)
        screen "查看配置 · $cfg"
        show_cfg "$cfg"
        pause
        ;;
      3)
        edit_role_cfg "$role"
        pause
        ;;
      4)
        if [ "$role" = tun-server ]; then
          screen "yamabiko 链接"
          show_tun_links 0
          pause
        else
          svc_menu "$svc"
        fi
        ;;
      5)
        if [ "$role" = tun-server ]; then menu_peers; fi
        ;;
      6) svc_menu "$svc" ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 服务管理菜单 ──
svc_menu() {
  local svc=$1 c a
  while :; do
    screen "服务 · $svc"
    if ! svc_configured "$svc"; then
      say "${D}尚未配置${N}"
    elif is_up "$svc"; then
      say "${G}● 运行中${N}"
    else
      say "${Y}○ 已停止${N}"
    fi
    item 1 "启动"
    item 2 "停止"
    item 3 "重启"
    item 4 "启用开机自启"
    item 5 "禁用开机自启"
    item 6 "实时日志"
    item 7 "状态详情"
    sel c
    case $c in
      1 | 2 | 3)
        if [ "$c" != 2 ] && ! svc_configured "$svc"; then
          err "尚未配置，请先运行配置向导"
          pause
          continue
        fi
        case $c in
          1) a=start ;;
          2) a=stop ;;
          3) a=restart ;;
        esac
        init_do "$a" "$svc"
        if [ "$a" = stop ]; then
          sleep 0.5
          if is_up "$svc"; then warn "停止命令已执行，但服务仍在运行"; else ok "已停止"; fi
        elif wait_up "$svc"; then
          ok "服务已启动"
        else
          err "启动失败"
          svc_log_tail "$svc" | pipe_say
        fi
        pause
        ;;
      4)
        if svc_enable "$svc"; then ok "已启用开机自启"; else err "启用失败"; fi
        pause
        ;;
      5)
        if svc_disable "$svc"; then ok "已禁用开机自启"; else err "禁用失败"; fi
        pause
        ;;
      6) svc_logs_live "$svc" ;;
      7)
        if [ "$INIT" = systemd ]; then
          systemctl status "$svc" --no-pager -l 2>&1 | head -n 25 | pipe_say
        else
          rc-service "$svc" status 2>&1 | pipe_say
        fi
        pause
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

menu_services() {
  local c svc st arr=(tsubasa-tun tsubasa-server tsubasa-client tsubasa-middle)
  while :; do
    screen "服务管理"
    for c in 1 2 3 4; do
      svc=${arr[$((c - 1))]}
      if ! svc_configured "$svc"; then
        st="${D}– 未配置${N}"
      elif is_up "$svc"; then
        st="${G}● 运行中${N}"
      else
        st="${Y}○ 已停止${N}"
      fi
      printf '%s%2s%s  ' "$C" "$c" "$N"
      padw "$svc" 18
      printf ' %s\n' "$st"
      BUF+="$svc"$'\n'
    done
    sel c
    case $c in
      1 | 2 | 3 | 4) svc_menu "${arr[$((c - 1))]}" ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 更新 / 回滚内核 ──
menu_update() {
  local latest c tmpd b
  screen "更新内核"
  refresh_ver
  say "当前版本：${XVER:-未安装}"
  latest=$(latest_tag) || latest=""
  if [ -n "$latest" ]; then say "最新版本：$latest"; fi
  hr
  item 1 "安装 / 更新到最新版"
  if [ -x "$PREV_DIR/tsubasa-tun" ]; then item 2 "回滚到上一版本"; fi
  sel c
  case $c in
    1)
      if [ -z "$latest" ]; then
        err "获取最新版本失败"
        pause
        return
      fi
      if [ "$latest" = "$XVER" ]; then
        ok "已是最新版本 v$XVER"
        pause
        return
      fi
      yn "更新到 v$latest？" y || return
      if core_install "$latest"; then apply_after_update; fi
      pause
      ;;
    2)
      [ -x "$PREV_DIR/tsubasa-tun" ] || return
      yn "回滚到上一版本（当前版本会被替换）？" n || return
      tmpd=$(mktemp -d)
      for b in "${BINS[@]}"; do
        [ -f "$BIN_DIR/$b" ] && cp -p "$BIN_DIR/$b" "$tmpd/$b"
      done
      if restore_prev; then
        for b in "${BINS[@]}"; do
          [ -f "$tmpd/$b" ] && cp -p "$tmpd/$b" "$PREV_DIR/$b"
        done
        rm -rf "$tmpd"
        write_units
        apply_after_update
        ok "已回滚到 v$XVER"
      else
        rm -rf "$tmpd"
        err "回滚失败"
      fi
      pause
      ;;
    0) return ;;
  esac
}

# ── 卸载 ──
remove_units() {
  local svc
  for svc in tsubasa-tun tsubasa-server tsubasa-client tsubasa-middle; do
    init_do stop "$svc" 2>/dev/null
    init_do disable "$svc" 2>/dev/null
    rm -f "$(unit_file "$svc")"
  done
  if [ "$INIT" = systemd ]; then systemctl daemon-reload >/dev/null 2>&1; fi
  return 0
}

remove_bins() {
  local b
  for b in "${BINS[@]}"; do rm -f "$BIN_DIR/$b" "$BIN_DIR/$b.new"; done
  rm -f "$RUNNER"
  rm -rf "$DOC_DIR"
}

menu_uninstall() {
  local c
  while :; do
    screen "卸载"
    item 1 "移除全部服务（停止并删除 unit / init 脚本）"
    item 2 "仅移除内核（保留 $DIR 配置）"
    item 3 "完全卸载（服务 + 内核 + 配置）" "$R"
    sel c
    case $c in
      1)
        yn "移除全部 tsubasa 服务？" n || continue
        remove_units
        ok "服务已移除"
        pause
        ;;
      2)
        yn "移除 tsubasa 内核（保留配置）？" n || continue
        remove_units
        remove_bins
        ok "内核已移除"
        pause
        ;;
      3)
        yn "确定完全卸载 tsubasa？配置与密码将被删除" n || continue
        remove_units
        remove_bins
        rm -rf "$DIR"
        ok "已完全卸载"
        pause
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 系统优化 ──
menu_tune() {
  local c rmem wmem conf=/etc/sysctl.d/99-tsubasa.conf
  while :; do
    screen "系统优化"
    rmem=$(cat /proc/sys/net/core/rmem_max 2>/dev/null || echo "?")
    wmem=$(cat /proc/sys/net/core/wmem_max 2>/dev/null || echo "?")
    kv "net.core.rmem_max" "$rmem"
    kv "net.core.wmem_max" "$wmem"
    inf "丢包链路上建议 UDP 缓冲 4-8 MB；tsubasa 启动时也会给出提示"
    item 1 "设置 UDP 缓冲为 8 MB（写入 $conf）"
    item 2 "删除 tsubasa 的 sysctl 配置"
    sel c
    case $c in
      1)
        mkdir -p /etc/sysctl.d
        printf 'net.core.rmem_max = 8388608\nnet.core.wmem_max = 8388608\n' >"$conf"
        if sysctl -p "$conf" >/dev/null 2>&1 || { sysctl -w net.core.rmem_max=8388608 >/dev/null 2>&1 && sysctl -w net.core.wmem_max=8388608 >/dev/null 2>&1; }; then
          ok "已设置为 8 MB"
        else
          err "sysctl 应用失败"
        fi
        pause
        ;;
      2)
        if [ -f "$conf" ]; then
          rm -f "$conf"
          ok "已删除 $conf（重启后恢复系统默认值）"
        else
          inf "未找到 $conf"
        fi
        pause
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 主菜单 ──
role_line() { # num role label
  local num=$1 role=$2 label=$3 st info='' f svc
  f=$(role_cfg "$role")
  svc=$(role_svc "$role")
  if role_configured "$role"; then
    if is_up "$svc"; then st="${G}● 运行中${N}"; else st="${Y}○ 已停止${N}"; fi
    if [ "$role" = tun-client ]; then
      info=$(cget "$f" server '')
    else
      info=$(cget "$f" listen '')
    fi
  else
    st="${D}– 未配置${N}"
    case $role in
      tun-server)
        if [ -f "$TUN_CFG" ] && [ "$(tun_mode)" = client ]; then st="${D}– 未配置（tun 当前为 client）${N}"; fi
        ;;
      tun-client)
        if [ -f "$TUN_CFG" ] && [ "$(tun_mode)" = server ]; then st="${D}– 未配置（tun 当前为 server）${N}"; fi
        ;;
    esac
  fi
  printf '%s%2s%s  ' "$C" "$num" "$N"
  padw "$label" 26
  printf ' %s%s\n' "$st" "${info:+ ${D}· $info${N}}"
}

menu_main() {
  local c
  while :; do
    screen
    role_line 1 tun-server "出口服务端 (tun server)"
    role_line 2 tun-client "VPN 客户端 (tun client)"
    role_line 3 server "UDP 转发服务端"
    role_line 4 client "UDP 转发客户端"
    role_line 5 middle "中继节点"
    hr
    item 6 "服务管理"
    item 7 "更新内核 / 版本"
    item 8 "系统优化（UDP 缓冲）"
    item 9 "卸载" "$R"
    sel c 退出
    case $c in
      1) role_menu tun-server ;;
      2) role_menu tun-client ;;
      3) role_menu server ;;
      4) role_menu client ;;
      5) role_menu middle ;;
      6) menu_services ;;
      7) menu_update ;;
      8) menu_tune ;;
      9) menu_uninstall ;;
      0) exit 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

main() {
  trap on_int INT
  [ -t 0 ] || {
    echo "请在终端中运行：bash $CORE_SCRIPT"
    exit 1
  }
  detect
  deps
  if [ ! -x "$BIN_DIR/tsubasa-tun" ]; then
    screen "安装 tsubasa"
    say "未安装 tsubasa"
    yn "是否下载安装最新版本？" y || exit 0
    core_install || exit 1
  fi
  mkdir -p "$DIR"
  chmod 700 "$DIR"
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$DIR/.lock"
    flock -n 9 || {
      err "另一个实例正在运行"
      exit 1
    }
  fi
  refresh_ver
  write_units
  menu_main
}

main "$@"
