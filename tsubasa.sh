#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════
# tsubasa.sh — tsubasa 抗丢包隧道交互式管理脚本（root 运行）
#
#   角色：出口服务端 / VPN 客户端（tsubasa-tun）
#         单应用 UDP 转发（tsubasa-server / tsubasa-client）
#         中继节点（tsubasa-middle）
#   系统：Debian / Ubuntu（systemd）· Alpine（OpenRC）
#   依赖：curl tar openssl iproute2 nftables（缺失时自动安装）
#   文件：配置 /etc/tsubasa/*.toml · 内核 /usr/local/bin/tsubasa-*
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

# ── 常量 ──────────────────────────────────────────────────────────────────
CORE_SCRIPT=tsubasa.sh
CORE_REPO=AFK-in-RL/tsubasa
# 发布签名公钥（Ed25519，与 tsubasa 源码 internal/update/update.go 中 author 一致）
CORE_PUBKEY='MCowBQYDK2VwAyEA7tXwC482GPdghpxmsA3+QikhSb1YNlTJG3cONZZF/pc='
CORE_DOC=https://github.com/AFK-in-RL/tsubasa
DIR=/etc/tsubasa
BIN_DIR=/usr/local/bin
DOC_DIR=/usr/local/share/doc/tsubasa
RUNNER=/usr/local/libexec/tsubasa-client-run
TUN_CFG=$DIR/tun.toml
SRV_CFG=$DIR/server.toml
CLIENT_CFG=$DIR/client.toml
CLIENT_ENV=$DIR/client.env
MID_CFG=$DIR/middle.toml
PEERS_CFG=$DIR/peers.toml
PREV_DIR=$DIR/.prev
NONROOT_FILE=$DIR/nonroot
NONROOT_USER=tsubasa
BINS=(tsubasa-tun tsubasa-server tsubasa-client tsubasa-middle)

# ── 通用状态 ──────────────────────────────────────────────────────────────
# 以下全局变量由 detect / get_ip / core_version / screen 等函数在运行时填充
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

# ── UI 工具 ───────────────────────────────────────────────────────────────
cls() { printf '\033[H\033[2J'; } # 清屏

mkhr() { # 生成一条横线（按显示宽度）
  printf -v HRS '%*s' "$1" ''
  HRS=${HRS// /─}
}

hr() { printf '%s%s%s\n' "$D" "$HRS" "$N"; } # 输出横线

say() { # 输出一行
  printf '%s\n' "$*"
  BUF+="$*"$'\n'
}

rule() { say "$D$HRS$N"; } # 输出分隔线

ok() { say "$G✓$N $*"; } # 成功提示

err() { say "$R✗$N $*"; } # 错误提示

warn() { say "$Y!$N $*"; } # 警告提示

dim() { printf '%s%s%s\n' "$D" "$*" "$N"; } # 弱化提示

inf() { say "$(dim "$@")"; } # 说明提示

row() { printf '%s%s%s: %s\n' "$D" "$1" "$N" "$2"; } # 两栏对齐输出

kv() { say "$(row "$@")"; } # 键值行

bad() { printf '%s✗%s %s\n' "$R" "$N" "$*" >&2; } # 输入无效提示

pipe_say() { # 把标准输入逐行输出（用于日志/校验信息）
  local l
  while IFS= read -r l; do say "$l"; done
}

cleanup_tmp() { rm -f "$TUN_CFG.new" 2>/dev/null || true; } # 删除模式切换临时配置

on_int() { # Ctrl-C 处理
  cleanup_tmp
  printf '\n%s已取消%s\n' "$D" "$N"
  exit 130
}

wlen() { # 字符串显示宽度（中文按 2 计）
  local s=$1 c b
  c=${#s}
  b=$(
    LC_ALL=C
    echo "${#s}"
  )
  echo $((c + (b - c) / 2))
}

padw() { # 按显示宽度补空格
  local s=$1 w=$2 n
  n=$(wlen "$s")
  printf '%s' "$s"
  while [ "$n" -lt "$w" ]; do
    printf ' '
    n=$((n + 1))
  done
}

item() { # 菜单项
  if [ -n "${3:-}" ]; then
    printf '%s%2s %s%s\n' "$3" "$1" "$2" "$N"
  else printf '%s%2s%s %s\n' "$C" "$1" "$N" "$2"; fi
}

ask() { # 读取一行输入（EOF/Ctrl-C 退出）
  local _d=${3:-} _r
  read -r -p "${C}›${N} $2${_d:+ ${D}[$_d]${N}}: " _r || {
    cleanup_tmp
    printf '\n%s已退出%s\n' "$D" "$N"
    exit 130
  }
  _r=${_r#"${_r%%[![:space:]]*}"}
  _r=${_r%"${_r##*[![:space:]]}"}
  printf -v "$1" '%s' "${_r:-$_d}"
}

yn() { # 是/否确认（默认 y 或 n）
  local d=${2:-y} r h
  [ "$d" = y ] && h='Y/n' || h='y/N'
  read -r -p "${C}›${N} $1 ${D}[$h]${N}: " r || {
    printf '\n%s已退出%s\n' "$D" "$N"
    exit 130
  }
  r=${r:-$d}
  [[ $r == [Yy]* ]]
}

choose() { # 单选菜单（0 取消）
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

sel() { # 选择菜单项（0 返回）
  local __v
  item 0 "${2:-返回}"
  ask "$1" "请选择" 0
  __v=${!1}
  [[ $__v =~ ^[0-9]{1,4}$ ]] && printf -v "$1" '%d' "$((10#$__v))"
  return 0
}

pause() { # 等待回车
  [ -n "$BUF" ] || return 0
  local _
  read -r -p "${D}按回车返回${N}" _ || {
    printf '\n%s已退出%s\n' "$D" "$N"
    exit 130
  }
  BUF=
}

screen() { # 清屏并输出标题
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

# ── 环境检测与依赖 ────────────────────────────────────────────────────────
detect() { # 识别系统 / init / 包管理器 / 架构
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

core_arch() { # 发布包架构名
  case $(uname -m) in
    x86_64 | amd64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    *) return 1 ;;
  esac
}

pkg() { # 安装系统包
  if [ "$PM" = apt ]; then
    apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

ensure_tun_dev() { # 尝试修复 /dev/net/tun 缺失（容器 / 精简系统）
  [ -e /dev/net/tun ] && return 0
  command -v modprobe >/dev/null 2>&1 && modprobe tun >/dev/null 2>&1
  [ -e /dev/net/tun ] && return 0
  if [ -d /dev/net ] || mkdir -p /dev/net 2>/dev/null; then
    if grep -qw tun /proc/misc 2>/dev/null; then
      if mknod /dev/net/tun c 10 200 2>/dev/null; then
        chmod 666 /dev/net/tun
        return 0
      fi
    fi
  fi
  return 1
}

deps() { # 检查并安装依赖
  local c need=0 pk=(curl tar ca-certificates iproute2 nftables openssl)
  for c in curl tar ip sha256sum nft sysctl openssl; do command -v "$c" >/dev/null 2>&1 || need=1; done
  if [ $need = 0 ]; then
    ensure_tun_dev || true
    return 0
  fi
  if ! command -v sysctl >/dev/null 2>&1 && [ "$PM" = apt ]; then pk+=(procps); fi
  dim "安装依赖…"
  if ! pkg "${pk[@]}"; then
    pkg curl tar ca-certificates iproute2 openssl || {
      err "依赖安装失败"
      exit 1
    }
    warn "nftables / procps 安装失败：-firewall / -gateway 可能不可用"
  fi
  ensure_tun_dev || true
}

has_v6_global() { # 是否存在全局 IPv6 地址
  ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1 && return 0
  awk '$4=="00" && $1 !~ /^f[cd]/ {f=1} END{exit !f}' /proc/net/if_inet6 2>/dev/null
}

pub_ip() { # 多源获取公网 IP（带格式校验）
  local f=$1 re=$2 u ip
  shift 2
  for u; do
    ip=$(curl -"$f"fsS -m3 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ $re ]] && {
      echo "$ip"
      return 0
    }
  done
  return 1
}

get_ip() { # 公网 IPv4/IPv6（结果缓存 IP_CACHE_TTL 秒，默认 600）
  [ -n "$IPDONE" ] && return 0
  local u ip now f ts c4 c6
  now=$(date +%s)
  f="$DIR/ip.cache"
  if [ -f "$f" ]; then
    IFS='|' read -r ts c4 c6 <"$f" || true
    if [[ $ts =~ ^[0-9]+$ ]] && [ "$now" -ge "$ts" ] && [ $((now - ts)) -lt "${IP_CACHE_TTL:-600}" ]; then
      [ -z "$IP4" ] && IP4=$c4
      [ -z "$IP6" ] && IP6=$c6
      IPDONE=1
      return 0
    fi
  fi
  IP4=$(pub_ip 4 '^[0-9]+(\.[0-9]+){3}$' https://api.ipify.org https://ifconfig.me https://icanhazip.com)
  if [ -z "$IP6" ] && has_v6_global; then
    for u in https://api6.ipify.org https://ifconfig.me https://icanhazip.com; do
      ip=$(curl -6fsS -m3 "$u" 2>/dev/null | tr -d '[:space:]')
      valid_ipv6 "$ip" && {
        IP6=$ip
        break
      }
    done
  fi
  IPDONE=1
  if [ -n "$IP4" ] || [ -n "$IP6" ]; then
    printf '%s|%s|%s\n' "$now" "$IP4" "$IP6" >"$f" 2>/dev/null || true
  fi
  return 0
}

valid_ipv4() { # 校验 IPv4
  local ip=$1 x o
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -ra o <<<"$ip"
  for x in "${o[@]}"; do
    [ "$((10#$x))" -le 255 ] || return 1
  done
  return 0
}

valid_ipv6() { # 校验 IPv6
  local ip=$1 head tail g n=0
  local -a lg=() rg=()
  [[ $ip == *:* ]] || return 1
  if [[ $ip == *.* ]]; then
    [[ $ip =~ ^(.*:)([0-9.]+)$ ]] || return 1
    head=${BASH_REMATCH[1]}
    tail=${BASH_REMATCH[2]}
    valid_ipv4 "$tail" || return 1
    ip="${head}0:0"
  fi
  [[ $ip =~ ^[0-9A-Fa-f:]+$ ]] || return 1
  [[ $ip == *::*::* ]] && return 1
  if [[ $ip == *::* ]]; then
    head=${ip%%::*}
    tail=${ip#*::}
    [ -n "$head" ] && IFS=: read -ra lg <<<"$head"
    [ -n "$tail" ] && IFS=: read -ra rg <<<"$tail"
    n=$((${#lg[@]} + ${#rg[@]}))
    [ "$n" -le 7 ] || return 1
    for g in "${lg[@]}" "${rg[@]}"; do
      [[ $g =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    done
  else
    IFS=: read -ra lg <<<"$ip"
    [ "${#lg[@]}" -eq 8 ] || return 1
    for g in "${lg[@]}"; do
      [[ $g =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    done
  fi
  return 0
}

fetch_file() { # 下载文件到指定路径
  local f=$1 t=$1.tmp u
  shift
  for u; do
    if curl -fsSL --retry 2 --retry-delay 1 -m300 "$u" -o "$t" 2>/dev/null && [ -s "$t" ] && mv -f "$t" "$f"; then return 0; fi
  done
  rm -f "$t"
  return 1
}

latest_tag() { # 最新 release 版本号
  local t
  t=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' https://github.com/$CORE_REPO/releases/latest 2>/dev/null | sed 's#.*/##')
  [[ $t == v* ]] || return 1
  echo "${t#v}"
}

core_version() { "$BIN_DIR/tsubasa-tun" -version 2>/dev/null | awk '{print $2}'; } # 已安装内核版本

refresh_ver() { XVER=$(core_version 2>/dev/null); } # 刷新 XVER

# ── 随机密码 ──────────────────────────────────────────────────────────────
gen_secret() { # 生成随机密码
  local s
  s=$(openssl rand -hex 16 2>/dev/null) || true
  [ -n "$s" ] || s=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 32)
  printf '%s' "$s"
}

# ── TOML 简单读写（本脚本写出的均为 key = value 扁平格式） ────────────────
toml_unquote() { # 解析 TOML 字符串值（去引号/转义/行尾注释）
  local v=$1 out='' c
  case $v in
    \"*)
      v=${v:1}
      while [ -n "$v" ]; do
        c=${v:0:1}
        if [ "$c" = "\\" ]; then
          v=${v:1}
          c=${v:0:1}
          v=${v:1}
          case $c in
            n) out+=$'\n' ;;
            t) out+=$'\t' ;;
            r) out+=$'\r' ;;
            *) out+=$c ;;
          esac
        elif [ "$c" = '"' ]; then
          break
        else
          out+=$c
          v=${v:1}
        fi
      done
      printf '%s' "$out"
      ;;
    \[*)
      v=${v%%]*}
      printf '%s]' "$v"
      ;;
    *)
      v=${v%%#*}
      v=${v%"${v##*[![:space:]]}"}
      printf '%s' "$v"
      ;;
  esac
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

toml_get() { # 读取 TOML 键的原始值
  local raw
  raw=$(toml_raw "$1" "$2") || return 1
  toml_unquote "$raw"
}

cget() { toml_get "$1" "$2" 2>/dev/null || printf '%s' "${3:-}"; } # 读取 TOML 值（去引号，带默认）

cbool() { # 读布尔键 → 1/0（参数：文件 键 默认值）
  local v
  v=$(toml_get "$1" "$2" 2>/dev/null) || v=${3:-false}
  [ "$v" = true ] && echo 1 || echo 0
}

toml_set() { # 写键值（参数：文件 键 原始值）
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

toml_del() { # 删键（参数：文件 键）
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

set_str() { # 写字符串键：非空写入，空则删除（参数：文件 键 值）
  if [ -n "$3" ]; then toml_set "$1" "$2" "$(tq "$3")"; else toml_del "$1" "$2"; fi
}

set_bool() { # 写布尔键（参数：文件 键 1/0）
  if [ "$3" = 1 ]; then toml_set "$1" "$2" true; else toml_set "$1" "$2" false; fi
}

# ── 输入校验 ──────────────────────────────────────────────────────────────
valid_listen() { # 校验监听地址（:15300 / HOST:15300 / 范围 :15300-15307 / 列表 :443,8443，最多 64 个端口）
  local s=$1 host ports item a b p n=0 seen=' '
  local IFS=,
  [[ $s == *:* ]] || return 1
  host=${s%:*}
  ports=${s##*:}
  [ -n "$ports" ] || return 1
  if [ -n "$host" ]; then
    if [[ $host == \[*\] ]]; then
      host=${host#\[}
      host=${host%\]}
      valid_ipv6 "$host" || return 1
    else
      valid_host "$host" || return 1
    fi
  fi
  for item in $ports; do
    if [[ $item =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]]; then
      a=$((10#${BASH_REMATCH[1]}))
      b=$((10#${BASH_REMATCH[2]}))
      [ "$a" -ge 1 ] && [ "$b" -le 65535 ] && [ "$a" -le "$b" ] || return 1
    elif [[ $item =~ ^[0-9]{1,5}$ ]]; then
      a=$((10#$item))
      b=$a
      [ "$a" -ge 1 ] && [ "$b" -le 65535 ] || return 1
    else
      return 1
    fi
    for ((p = a; p <= b; p++)); do
      n=$((n + 1))
      [ "$n" -le 64 ] || return 1
      case $seen in *" $p "*) return 1 ;; esac
      seen+="$p "
    done
  done
  return 0
}

valid_hostport_one() { # 校验单个 host:port
  local s=$1 host port
  [[ $s == *:* ]] || return 1
  if [[ $s == \[* ]]; then
    [[ $s =~ ^\[([0-9A-Fa-f:.]+)\]:([0-9]{1,5})$ ]] || return 1
    host=${BASH_REMATCH[1]}
    port=${BASH_REMATCH[2]}
    valid_ipv6 "$host" || return 1
  else
    host=${s%:*}
    port=${s##*:}
    [[ $host != *:* ]] || return 1
    valid_host "$host" || return 1
    [[ $port =~ ^[0-9]{1,5}$ ]] || return 1
  fi
  [ "$((10#$port))" -ge 1 ] && [ "$((10#$port))" -le 65535 ]
}

valid_hostport_list() { # 校验逗号分隔的 host:port 列表
  local x parts
  IFS=, read -ra parts <<<"$1"
  [ ${#parts[@]} -ge 1 ] || return 1
  for x in "${parts[@]}"; do valid_hostport_one "$x" || return 1; done
}

valid_cidr_any() { # 校验 IPv4/IPv6 CIDR
  local cidr=$1 ip p
  [[ $cidr == */* ]] || return 1
  ip=${cidr%/*}
  p=${cidr#*/}
  [[ $p =~ ^[0-9]{1,3}$ ]] || return 1
  if [[ $ip == *:* ]]; then
    [ "$((10#$p))" -le 128 ] || return 1
    valid_ipv6 "$ip"
  else
    [ "$((10#$p))" -le 32 ] || return 1
    valid_ipv4 "$ip"
  fi
}

valid_ipv4_cidr() { # 校验 IPv4 CIDR
  local p
  [[ $1 == */* ]] || return 1
  p=${1#*/}
  [[ $p =~ ^[0-9]{1,2}$ ]] || return 1
  [ "$((10#$p))" -le 32 ] || return 1
  valid_ipv4 "${1%/*}"
}

valid_control() { # 校验控制接口：unix:/绝对路径 或 回环 host:port，空=不用
  local s=$1
  [ -z "$s" ] && return 0
  case $s in
    unix:/*) [[ $s =~ ^unix:/[A-Za-z0-9_./-]+$ ]] ;;
    *)
      valid_hostport_one "$s" || return 1
      case $s in 127.0.0.1:* | localhost:* | \[::1\]:*) return 0 ;; esac
      return 1
      ;;
  esac
}

valid_duration() { [[ $1 =~ ^(0|[0-9]+(\.[0-9]+)?(ns|us|µs|ms|s|m|h))$ ]]; } # 校验时长（0 或 30s/2m/1h）
valid_domain() { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; }    # 校验域名
valid_domain_list() {                                                        # 校验逗号分隔的域名列表（-look-name 可多个）
  local x parts
  IFS=, read -ra parts <<<"$1"
  [ ${#parts[@]} -ge 1 ] || return 1
  for x in "${parts[@]}"; do valid_domain "$x" || return 1; done
}
valid_port_list() { # 校验逗号分隔的端口列表（如 443,8443）
  local x parts
  IFS=, read -ra parts <<<"$1"
  [ ${#parts[@]} -ge 1 ] || return 1
  for x in "${parts[@]}"; do [[ $x =~ ^[0-9]{1,5}$ ]] && [ "$x" -ge 1 ] && [ "$x" -le 65535 ] || return 1; done
}
valid_ifname() { [[ $1 =~ ^[A-Za-z0-9_.-]{1,15}$ ]]; }      # 校验网卡名
valid_rate() { [[ $1 =~ ^[0-9]+[kKmMgG]?$ ]]; }             # 校验速率（如 100M）
valid_window() { [[ $1 =~ ^(auto|none|[0-9]+-[0-9]+)$ ]]; } # 校验丢包窗口（auto/none/LO-HI）
valid_nospace() { [[ $1 != *[[:space:]]* ]]; }              # 校验不含空白

valid_host() { # 校验主机名或 IP
  local h=$1
  [ -n "$h" ] || return 1
  if [[ $h == *:* ]]; then
    valid_ipv6 "$h"
    return
  fi
  [[ $h =~ ^[A-Za-z0-9._-]+$ ]]
}

valid_tun_addr() { # 校验隧道地址（IPv4/xx[,IPv6/xx]）
  local x p
  IFS=, read -ra p <<<"$1"
  valid_ipv4_cidr "${p[0]}" || return 1
  for x in "${p[@]:1}"; do
    [[ $x == *:* ]] && valid_cidr_any "$x" || return 1
  done
}

valid_routes() { # 校验路由列表（CIDR 逗号分隔）
  local x p
  IFS=, read -ra p <<<"$1"
  [ ${#p[@]} -ge 1 ] || return 1
  for x in "${p[@]}"; do valid_cidr_any "$x" || return 1; done
}

# ── 角色与配置文件 ────────────────────────────────────────────────────────
role_cfg() { # 角色的配置文件路径
  case $1 in
    tun-server | tun-client) echo "$TUN_CFG" ;;
    server) echo "$SRV_CFG" ;;
    client) echo "$CLIENT_CFG" ;;
    middle) echo "$MID_CFG" ;;
  esac
}

role_svc() { # 角色对应的服务名
  case $1 in
    tun-server | tun-client) echo tsubasa-tun ;;
    server) echo tsubasa-server ;;
    client) echo tsubasa-client ;;
    middle) echo tsubasa-middle ;;
  esac
}

tun_mode() { # tun.toml 的模式（server / client）
  if [ -f "$TUN_CFG" ]; then toml_get "$TUN_CFG" mode 2>/dev/null || true; fi
}

role_configured() { # 角色是否已配置
  case $1 in
    tun-server) [ -f "$TUN_CFG" ] && [ "$(tun_mode)" = server ] ;;
    tun-client) [ -f "$TUN_CFG" ] && [ "$(tun_mode)" = client ] ;;
    server | client | middle) svc_configured "$(role_svc "$1")" ;;
    *) return 1 ;;
  esac
}

svc_configured() { # 服务是否已配置
  case $1 in
    tsubasa-tun) [ -f "$TUN_CFG" ] ;;
    tsubasa-server) [ -f "$SRV_CFG" ] ;;
    tsubasa-client) [ -f "$CLIENT_CFG" ] ;;
    tsubasa-middle) [ -f "$MID_CFG" ] ;;
    *) return 1 ;;
  esac
}

role_name() { # 角色的中文名
  case $1 in
    tun-server) echo "出口服务端" ;;
    tun-client) echo "VPN 客户端" ;;
    server) echo "UDP 转发服务端" ;;
    client) echo "UDP 转发客户端" ;;
    middle) echo "中继节点" ;;
  esac
}

# ── 服务管理（systemd / OpenRC） ──────────────────────────────────────────
openrc_up() { # OpenRC：状态 started 且进程确实在运行（supervise-daemon 下检查子进程）
  local u=$1 p c
  rc-service "$u" status 2>&1 | grep -q started || return 1
  p=$(cat "/run/$u.pid" 2>/dev/null) || return 1
  if grep -q '^supervisor=' "/etc/init.d/$u" 2>/dev/null; then
    c=$(cat "/proc/$p/task/$p/children" 2>/dev/null)
    c=${c%% *}
    [ -n "$c" ] || return 1
    grep -q '^State:[[:space:]]*Z' "/proc/$c/status" 2>/dev/null && return 1
  else
    [ -d "/proc/$p" ] || return 1
  fi
  return 0
}

openrc_zap() { # OpenRC 崩溃后会残留 pidfile，需先 zap 才能再次启动
  rc-service "$1" status 2>&1 | grep -q crashed && rc-service "$1" zap >/dev/null 2>&1
  return 0
}

init_do() { # systemd / OpenRC 统一操作（start/stop/restart/reload/enable…）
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
        start | restart)
          openrc_zap "$u"
          rc-service "$u" "$a" >/dev/null 2>&1
          ;;
        stop)
          rc-service "$u" stop >/dev/null 2>&1
          openrc_zap "$u"
          ;;
        reload) rc-service "$u" reload >/dev/null 2>&1 ;;
        enable) rc-update add "$u" default >/dev/null 2>&1 ;;
        disable) rc-update del "$u" default >/dev/null 2>&1 ;;
        up) openrc_up "$u" ;;
        enabled) rc-update show default 2>/dev/null | awk -v s="$u" '$1==s{f=1} END{exit !f}' ;;
      esac
      ;;
  esac
}

is_up() { init_do up "$1"; }            # 服务是否在运行
svc_enable() { init_do enable "$1"; }   # 开启开机自启
svc_disable() { init_do disable "$1"; } # 关闭开机自启

wait_up() { # 等待服务启动并稳定 1 秒（避免进程刚起就崩溃被误判为成功）
  local u=$1 i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    sleep 0.3
    if is_up "$u"; then
      sleep 1
      is_up "$u" && return 0
    fi
  done
  return 1
}

svc_log_tail() { # 打印服务最近日志
  local u=$1
  if [ "$INIT" = systemd ]; then
    journalctl -u "$u" -n 15 --no-pager 2>/dev/null
  else
    [ -f "/var/log/$u.log" ] && tail -n 15 "/var/log/$u.log"
  fi
}

svc_logs_live() { # 跟踪服务日志（Ctrl-C 退出）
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

unit_file() { # 服务单元 / init 脚本路径
  if [ "$INIT" = systemd ]; then echo "/etc/systemd/system/$1.service"; else echo "/etc/init.d/$1"; fi
}

svc_log_cursor() { # 日志游标：systemd 用 journal cursor，OpenRC 用行数
  case $INIT in
    systemd) journalctl -u "$1" -n 1 --show-cursor -o cat 2>/dev/null | sed -n 's/^-- cursor: //p' ;;
    openrc) [ -f "/var/log/$1.log" ] && wc -l <"/var/log/$1.log" | tr -d ' ' ;;
  esac
}

svc_log_since() { # svc cursor → 游标之后的新日志
  local u=$1 cur=${2:-}
  case $INIT in
    systemd) [ -n "$cur" ] && journalctl -u "$u" --after-cursor "$cur" -o cat --no-pager 2>/dev/null ;;
    openrc) [ -f "/var/log/$u.log" ] && tail -n "+$((${cur:-0} + 1))" "/var/log/$u.log" 2>/dev/null ;;
  esac
}

tun_reload() { # SIGHUP 热重载：0=新配置已生效 1=新配置未启动（旧配置仍在跑） 2=进程退出
  local cur out
  cur=$(svc_log_cursor tsubasa-tun)
  init_do reload tsubasa-tun
  sleep 0.8
  is_up tsubasa-tun || return 2
  if [ -n "$cur" ]; then
    out=$(svc_log_since tsubasa-tun "$cur")
    if printf '%s' "$out" | grep -qE 'would not start|was not taken'; then return 1; fi
  fi
  return 0
}

svc_exec() { # 服务名 → ExecStart
  case $1 in
    tsubasa-tun) echo "$BIN_DIR/tsubasa-tun -config $TUN_CFG" ;;
    tsubasa-server) echo "$BIN_DIR/tsubasa-server -config $SRV_CFG" ;;
    tsubasa-client) echo "$RUNNER" ;;
    tsubasa-middle) echo "$BIN_DIR/tsubasa-middle -config $MID_CFG" ;;
  esac
}

svc_desc() { # 服务一句话说明
  case $1 in
    tsubasa-tun) echo "tsubasa-tun TUN VPN (tsubasa)" ;;
    tsubasa-server) echo "tsubasa-server UDP relay (tsubasa)" ;;
    tsubasa-client) echo "tsubasa-client UDP relay (tsubasa)" ;;
    tsubasa-middle) echo "tsubasa-middle relay hop (tsubasa)" ;;
  esac
}

svc_nonroot() { # 该服务是否配置为非 root 运行
  [ -f "$NONROOT_FILE" ] && grep -qx "$1" "$NONROOT_FILE" 2>/dev/null
}

svc_nonroot_set() { # 设置非 root 开关（参数：服务 1|0）
  local tmp
  mkdir -p "$DIR"
  [ -f "$NONROOT_FILE" ] || : >"$NONROOT_FILE"
  chmod 600 "$NONROOT_FILE"
  tmp=$(mktemp "$NONROOT_FILE.XXXXXX") || return 1
  if [ "$2" = 1 ]; then
    {
      grep -vx "$1" "$NONROOT_FILE" 2>/dev/null
      echo "$1"
    } >"$tmp"
  else
    grep -vx "$1" "$NONROOT_FILE" 2>/dev/null >"$tmp" || true
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" "$NONROOT_FILE"
}

nonroot_user_ensure() { # OpenRC 需要真实系统用户
  if ! id "$NONROOT_USER" >/dev/null 2>&1; then
    if [ -f /etc/alpine-release ] && command -v adduser >/dev/null 2>&1; then
      addgroup -S "$NONROOT_USER" >/dev/null 2>&1 || true
      adduser -S -D -G "$NONROOT_USER" -s /sbin/nologin "$NONROOT_USER" >/dev/null 2>&1 || true
      rmdir "/home/$NONROOT_USER" 2>/dev/null || true
    elif command -v useradd >/dev/null 2>&1; then
      useradd --system --no-create-home --shell /usr/sbin/nologin --user-group "$NONROOT_USER" >/dev/null 2>&1 || true
    fi
  fi
  id "$NONROOT_USER" >/dev/null 2>&1
}

openrc_nonroot_perms() { # OpenRC：非 root 服务需要的文件权限（配置/日志可读）
  local svc f g any=0
  for svc in tsubasa-server tsubasa-client tsubasa-middle; do
    if svc_nonroot "$svc"; then any=1; fi
  done
  if [ $any = 0 ]; then
    chmod 700 "$DIR" 2>/dev/null || true
    chgrp root "$DIR" 2>/dev/null || true
    return 0
  fi
  nonroot_user_ensure || {
    err "无法创建非 root 用户 $NONROOT_USER"
    return 1
  }
  chgrp "$NONROOT_USER" "$DIR" 2>/dev/null || true
  chmod 750 "$DIR"
  for svc in tsubasa-server tsubasa-client tsubasa-middle; do
    case $svc in
      tsubasa-server) f=$SRV_CFG ;;
      tsubasa-middle) f=$MID_CFG ;;
      tsubasa-client) f=$CLIENT_CFG ;;
    esac
    for g in "$f" "$CLIENT_ENV"; do
      [ "$svc" = tsubasa-client ] || [ "$g" = "$f" ] || continue
      [ -f "$g" ] || continue
      if svc_nonroot "$svc"; then
        chgrp "$NONROOT_USER" "$g" 2>/dev/null || true
        chmod 640 "$g"
      else
        chown root:root "$g" 2>/dev/null || true
        chmod 600 "$g"
      fi
    done
    if svc_nonroot "$svc"; then
      touch "/var/log/$svc.log" 2>/dev/null || true
      chown "$NONROOT_USER:$NONROOT_USER" "/var/log/$svc.log" 2>/dev/null || true
      chmod 640 "/var/log/$svc.log" 2>/dev/null || true
    fi
  done
  return 0
}

write_units() { # 生成 systemd unit 或 OpenRC init 脚本
  local svc exec desc u
  if [ "$INIT" = systemd ]; then
    for svc in "${BINS[@]}"; do
      exec=$(svc_exec "$svc")
      desc=$(svc_desc "$svc")
      u=/etc/systemd/system/$svc.service
      {
        printf '[Unit]\nDescription=%s\nDocumentation=%s\nAfter=network-online.target\nWants=network-online.target\n\n' "$desc" "$CORE_DOC"
        printf '[Service]\nType=exec\n'
        if [ "$svc" != tsubasa-tun ] && svc_nonroot "$svc"; then
          case $svc in
            tsubasa-server)
              # shellcheck disable=SC2016 # ${CREDENTIALS_DIRECTORY} 由 systemd 在运行时展开
              printf 'ExecStart=%s -config ${CREDENTIALS_DIRECTORY}/server.toml\n' "$BIN_DIR/$svc"
              printf 'LoadCredential=server.toml:%s\n' "$SRV_CFG"
              ;;
            tsubasa-middle)
              # shellcheck disable=SC2016 # ${CREDENTIALS_DIRECTORY} 由 systemd 在运行时展开
              printf 'ExecStart=%s -config ${CREDENTIALS_DIRECTORY}/middle.toml\n' "$BIN_DIR/$svc"
              printf 'LoadCredential=middle.toml:%s\n' "$MID_CFG"
              ;;
            tsubasa-client)
              printf 'ExecStart=%s\n' "$RUNNER"
              printf 'LoadCredential=client.env:%s\n' "$CLIENT_ENV"
              ;;
          esac
        else
          printf 'ExecStart=%s\n' "$exec"
        fi
        if [ "$svc" = tsubasa-tun ]; then
          printf "ExecReload=/bin/kill -HUP \$MAINPID\n"
          printf 'Restart=on-failure\nRestartSec=5s\nKillSignal=SIGTERM\nTimeoutStopSec=20s\nLimitNOFILE=1048576\nNice=-10\n'
          printf 'AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE\n'
          printf 'CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_CHOWN\n'
          printf 'DeviceAllow=/dev/net/tun rw\nNoNewPrivileges=yes\nProtectHome=yes\nProtectControlGroups=yes\n'
          printf 'RestrictNamespaces=yes\nLockPersonality=yes\n'
        else
          printf 'Restart=on-failure\nRestartSec=5s\nKillSignal=SIGTERM\nTimeoutStopSec=15s\nLimitNOFILE=1048576\nNice=-10\n'
          printf 'NoNewPrivileges=yes\nProtectSystem=strict\nProtectHome=yes\nPrivateTmp=yes\nPrivateDevices=yes\n'
          printf 'ProtectControlGroups=yes\nRestrictAddressFamilies=AF_INET AF_INET6 AF_NETLINK AF_PACKET\n'
          printf 'RestrictNamespaces=yes\nRestrictSUIDSGID=yes\nLockPersonality=yes\nMemoryDenyWriteExecute=yes\n'
          printf 'SystemCallFilter=@system-service\nSystemCallErrorNumber=EPERM\n'
          if svc_nonroot "$svc"; then
            printf 'DynamicUser=yes\n'
            printf 'AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE\n'
            printf 'CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE\n'
          fi
        fi
        printf '\n[Install]\nWantedBy=multi-user.target\n'
      } >"$u"
      chmod 644 "$u"
    done
    systemctl daemon-reload >/dev/null 2>&1 || true
  elif [ "$INIT" = openrc ]; then
    for svc in "${BINS[@]}"; do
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
        if [ "$svc" != tsubasa-tun ] && svc_nonroot "$svc"; then
          printf 'command_user="%s"\ncapabilities="^cap_net_admin,^cap_net_raw,^cap_net_bind_service"\n' "$NONROOT_USER"
        fi
        printf 'supervisor=supervise-daemon\nrespawn_delay=5\nrespawn_max=0\npidfile="/run/%s.pid"\n' "$svc"
        printf 'output_log="/var/log/%s.log"\nerror_log="/var/log/%s.log"\n' "$svc" "$svc"
        printf 'rc_ulimit="-n 1048576"\n\ndepend() {\n\tneed net\n\tafter firewall\n}\n'
        if [ "$svc" = tsubasa-tun ]; then
          cat <<'EOF'

reload() { # 重载服务
	local s c
	s=$(cat "$pidfile" 2>/dev/null)
	[ -n "$s" ] || return 1
	c=$(cat "/proc/$s/task/$s/children" 2>/dev/null)
	c=${c%% *}
	[ -n "$c" ] && kill -HUP "$c"
}
EOF
        fi
      } >"$u"
      chmod 755 "$u"
    done
    openrc_nonroot_perms || true
  else
    err "未知 init 系统（INIT=$INIT）"
    return 1
  fi
}

write_runner() { # 生成 tsubasa-client 启动包装脚本
  install -d -m 755 "${RUNNER%/*}"
  cat >"$RUNNER" <<'EOF'
#!/bin/sh
set -a
envf=/etc/tsubasa/client.env
if [ -n "${CREDENTIALS_DIRECTORY:-}" ] && [ -f "$CREDENTIALS_DIRECTORY/client.env" ]; then
  envf="$CREDENTIALS_DIRECTORY/client.env"
fi
. "$envf"
set +a
exec /usr/local/bin/tsubasa-client $TSUBASA_FLAGS
EOF
  chmod 755 "$RUNNER"
}

# ── 安装 / 更新内核 ───────────────────────────────────────────────────────
verify_sums_sig() { # 校验 Ed25519 签名（参数：清单文件 签名文件）→ 0 有效
  local sums=$1 sig=$2 tmp out rc
  if ! command -v openssl >/dev/null 2>&1; then
    printf '缺少 openssl，无法校验发布签名\n'
    return 1
  fi
  tmp=$(mktemp -d) || return 1
  printf -- '-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----\n' "$CORE_PUBKEY" >"$tmp/key.pem"
  if ! base64 -d "$sig" >"$tmp/sig.bin" 2>/dev/null || [ ! -s "$tmp/sig.bin" ]; then
    printf '签名文件无法解码\n'
    rm -rf "$tmp"
    return 1
  fi
  out=$(openssl pkeyutl -verify -pubin -inkey "$tmp/key.pem" -rawin -in "$sums" -sigfile "$tmp/sig.bin" 2>&1)
  rc=$?
  rm -rf "$tmp"
  [ $rc = 0 ] && return 0
  printf '%s\n' "$out" | tail -n 2
  return 1
}

core_fail() { # 报错并清理临时目录（参数：消息 临时目录）
  err "$1"
  rm -rf "$2"
  return 1
}

core_install() { # 下载并安装内核（签名校验 + 版本核对）
  local ver=${1:-} name tmp d b fail=0
  [ -n "$ver" ] || ver=$(latest_tag) || {
    err "获取最新版本失败"
    return 1
  }
  name=tsubasa-$ver-linux-$ARCH.tar.gz
  dim "下载 tsubasa $ver（linux-$ARCH）…"
  tmp=$(mktemp -d)
  if ! fetch_file "$tmp/$name" "https://github.com/$CORE_REPO/releases/download/v$ver/$name"; then
    core_fail "下载失败：$name" "$tmp" || return 1
  fi
  local want got sigout
  if ! fetch_file "$tmp/sums" "https://github.com/$CORE_REPO/releases/download/v$ver/SHA256SUMS-$ver"; then
    core_fail "未能下载 SHA256SUMS-$ver" "$tmp" || return 1
  fi
  if ! fetch_file "$tmp/sums.sig" "https://github.com/$CORE_REPO/releases/download/v$ver/SHA256SUMS-$ver.sig"; then
    core_fail "未能下载 SHA256SUMS-$ver.sig（无法验证发布签名）" "$tmp" || return 1
  fi
  if ! sigout=$(verify_sums_sig "$tmp/sums" "$tmp/sums.sig"); then
    err "SHA256SUMS 签名校验失败：发布清单不是 tsubasa 作者签发的，已中止"
    printf '%s\n' "$sigout" | pipe_say
    rm -rf "$tmp"
    return 1
  fi
  want=$(awk -v n="$name" '{ f=$2; sub(/^\*/, "", f); if (f==n) { print $1; exit } }' "$tmp/sums")
  if [ -z "$want" ]; then
    core_fail "已签名的 SHA256SUMS 中没有 $name" "$tmp" || return 1
  fi
  got=$(sha256sum "$tmp/$name" | awk '{print $1}')
  if [ "$got" != "$want" ]; then
    core_fail "SHA256 校验失败：$name" "$tmp" || return 1
  fi
  if ! tar -xzf "$tmp/$name" -C "$tmp" 2>/dev/null; then
    core_fail "解压失败" "$tmp" || return 1
  fi
  d=$tmp/tsubasa-$ver-linux-$ARCH
  local bv
  for b in "${BINS[@]}"; do
    if [ ! -x "$d/$b" ] || ! "$d/$b" -version >/dev/null 2>&1; then
      core_fail "安装包异常：$b 缺失或无法运行" "$tmp" || return 1
    fi
    bv=$("$d/$b" -version 2>/dev/null | awk '{print $2}')
    if [ "$bv" != "$ver" ]; then
      core_fail "安装包版本不符：$b 为 ${bv:-未知}，期望 $ver" "$tmp" || return 1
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
      [ -f "$PREV_DIR/$b" ] || continue
      { install -m 755 "$PREV_DIR/$b" "$BIN_DIR/$b.new" && mv -f "$BIN_DIR/$b.new" "$BIN_DIR/$b"; } || true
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

prev_ready() { # 上一版本是否完整
  local b
  for b in "${BINS[@]}"; do
    [ -x "$PREV_DIR/$b" ] || return 1
  done
  return 0
}

restore_prev() { # 回滚到上一版本
  local b
  if ! prev_ready; then
    err "上一版本不完整（四个二进制需齐全）"
    return 1
  fi
  for b in "${BINS[@]}"; do
    install -m 755 "$PREV_DIR/$b" "$BIN_DIR/$b.new" && mv -f "$BIN_DIR/$b.new" "$BIN_DIR/$b" || return 1
  done
  refresh_ver
  return 0
}

apply_after_update() { # 更新/回滚后按需热重载或重启服务
  local svc rc
  for svc in "${BINS[@]}"; do
    is_up "$svc" || continue
    if [ "$svc" = tsubasa-tun ] && [ "$(tun_mode)" = server ]; then
      tun_reload
      rc=$?
      if [ $rc = 0 ]; then
        ok "$svc 已运行新版本（热重载）"
        continue
      fi
      if [ $rc = 1 ]; then
        warn "$svc 新版本未能通过热重载接管，改为重启"
      fi
      init_do restart "$svc"
    else
      init_do restart "$svc"
    fi
    if wait_up "$svc"; then
      ok "$svc 已运行新版本"
    else
      warn "$svc 重启失败，可在「更新内核」中回滚"
    fi
  done
}

# ── 配置备份 / 恢复 ───────────────────────────────────────────────────────
cfg_backup() { [ -f "$1" ] && cp -p "$1" "$1.bak"; } # 备份配置文件
cfg_restore() {                                      # 恢复备份（无备份则删除）
  if [ -f "$1.bak" ]; then mv -f "$1.bak" "$1"; else rm -f "$1"; fi
}
cfg_drop_bak() { rm -f "$1.bak"; } # 删除备份

port_hint() { # 端口放行提示（参数：监听地址 传输方式）
  local r=${1##*:} proto=UDP
  [ "${2:-udp}" = udp ] || proto="UDP + TCP"
  inf "请在云安全组 / 本机防火墙放行 $proto 端口 $r"
}

listen_port_specs() { # 监听地址 → 端口项（每行一个：443、8443、15300-15307）
  local ports=${1##*:} item
  local IFS=,
  for item in $ports; do
    [ -n "$item" ] && printf '%s\n' "$item"
  done
}

listen_ports() { # 监听地址 → 所有端口（每行一个，范围展开）
  local item a b p
  while IFS= read -r item; do
    case $item in
      *-*)
        a=${item%-*}
        b=${item#*-}
        [[ $a =~ ^[0-9]+$ && $b =~ ^[0-9]+$ ]] || continue
        for ((p = 10#$a; p <= 10#$b; p++)); do printf '%s\n' "$p"; done
        ;;
      *)
        [[ $item =~ ^[0-9]+$ ]] && printf '%s\n' "$((10#$item))"
        ;;
    esac
  done < <(listen_port_specs "$1")
}

# ── 配置校验 / 应用 ───────────────────────────────────────────────────────
tun_check() { # tsubasa-tun -check 离线校验（参数：配置文件）
  local out
  if ! out=$("$BIN_DIR/tsubasa-tun" -config "$1" -check 2>&1); then
    printf '%s\n' "$out"
    return 1
  fi
  if printf '%s' "$out" | grep -q 'unknown config key'; then
    printf '%s\n' "$out"
    return 1
  fi
}

smoke_check() { # 冒烟校验非 tun 角色：限时 1 秒试启动，超时仍存活即通过（参数：角色）
  local role=$1 rc out
  command -v timeout >/dev/null 2>&1 || return 0
  case $role in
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
  case $rc in
    0 | 124 | 137 | 143)
      if printf '%s' "$out" | grep -q 'unknown config key'; then
        printf '%s\n' "$out" | tail -n 5
        return 1
      fi
      return 0
      ;;
  esac
  printf '%s\n' "$out" | tail -n 5
  return 1
}

# ── 交互输入辅助 ──────────────────────────────────────────────────────────
ask_valid() { # 带校验的输入（参数：变量 提示 默认值 校验函数 错误提示）
  local _v
  while :; do
    ask _v "$2" "$3"
    if "$4" "$_v"; then
      printf -v "$1" '%s' "$_v"
      return 0
    fi
    bad "$5"
  done
}

ask_opt() { # 可清除字段的输入：留空或 - 清除（参数：变量 提示 当前值 校验函数 错误提示 示例）
  local _v
  while :; do
    ask _v "$2${D}（$6）${N}" "$3"
    [ "$_v" = "-" ] && _v=""
    if [ -z "$_v" ] || "$4" "$_v"; then
      printf -v "$1" '%s' "$_v"
      return 0
    fi
    bad "$5"
  done
}

ask_listen() { # 监听地址输入（参数：变量 提示 默认值）
  ask_valid "$1" "$2" "$3" valid_listen "格式无效：:端口 或 HOST:端口，可范围 :15300-15307 或列表 :443,8443"
}

ask_hostport() { # 主机:端口输入（参数：变量 提示 默认值 [是否允许列表]）
  if [ "${4:-0}" = 1 ]; then
    ask_valid "$1" "$2" "$3" valid_hostport_list "格式无效：host:port，多个逗号分隔"
  else
    ask_valid "$1" "$2" "$3" valid_hostport_one "格式无效，例如 example.com:15300"
  fi
}

ask_float() { # 小数输入（参数：变量 提示 默认值 最小 最大）
  local _v
  while :; do
    ask _v "$2" "$3"
    if [[ $_v =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v v="$_v" -v a="$4" -v b="$5" 'BEGIN{exit !(v+0>=a+0 && v+0<=b+0)}'; then
      printf -v "$1" '%s' "$_v"
      return 0
    fi
    bad "请输入 $4 ~ $5 之间的数字"
  done
}

ask_int() { # 整数输入（参数：变量 提示 默认值 最小 最大）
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

ask_pw() { # 密码输入（参数：变量 提示 当前值 [允许为空]）
  local _cur=${3:-} _r _allow=${4:-0} hint
  if [ -n "$_cur" ]; then
    if [ "$_allow" = 1 ]; then hint="当前 ${_cur:0:6}…，留空保持，- 清除"; else hint="当前 ${_cur:0:6}…，留空保持"; fi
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
    if [ "$_r" = "-" ] && [ "$_allow" = 1 ]; then
      _r=""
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

ask_transport() { # 传输方式选择（参数：变量 提示 当前值）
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

warn_blocked_look_site() { # 伪装站点 SNI 提示（参数：host:port）
  local host=${1%:*}
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
  case $host in
    www.google.com | google.com | www.youtube.com | youtube.com | www.facebook.com | facebook.com)
      warn "伪装站点 $1 的 SNI 在部分审查网络会被直接丢弃并短时封锁端口，建议改用 www.fastly.com:443、developer.mozilla.org:443 或 www.bing.com:443"
      ;;
  esac
}

ask_look() { # 线路外观选择（参数：变量 提示 当前值）
  local _cur=${3:-} _c=1
  [ "$_cur" = quic ] && _c=2
  [ "$_cur" = tls ] && _c=3
  if choose _c "$2" "无（仅 -obfs 混淆）" "quic（模拟浏览器 HTTP/3，UDP）" "tls（模拟 TLS 握手，需 Fake-TCP）"; then
    case $_c in
      2) printf -v "$1" '%s' quic ;;
      3) printf -v "$1" '%s' tls ;;
      *) printf -v "$1" '%s' "" ;;
    esac
  else
    printf -v "$1" '%s' "$_cur"
  fi
}

ask_firewall() { # 询问是否自动管理防火墙，1/0 写入变量（参数：变量 配置文件）
  local _d=n
  [ "$(cbool "$2" firewall true)" = 1 ] && _d=y
  if yn "自动管理本机防火墙规则（-firewall）？" "$_d"; then printf -v "$1" 1; else printf -v "$1" 0; fi
}

ask_knock() { # 询问服务端代发连接（-knock），1/0 写入变量（参数：变量 配置文件 提示）
  local _d=n
  [ "$(cbool "$2" knock true)" = 1 ] && _d=y
  if yn "$3" "$_d"; then printf -v "$1" 1; else printf -v "$1" 0; fi
}

onoff() { # 1/0 转 开/关
  [ "$1" = 1 ] && echo 开 || echo 关
}

tun_cfg_temp_init() { # 模式切换：初始化临时配置（预填旧密码），结果写入 cfg
  cfg="$TUN_CFG.new"
  rm -f "$cfg"
  : >"$cfg"
  chmod 600 "$cfg"
  local oldpw
  oldpw=$(toml_get "$TUN_CFG" password 2>/dev/null || true)
  [ -n "$oldpw" ] && toml_set "$cfg" password "$(tq "$oldpw")"
}

cfg_backup_for() { # cfg：常规配置备份自身；模式切换（临时文件）备份原 tun.toml
  if [ "$1" = "$TUN_CFG" ]; then cfg_backup "$TUN_CFG"; else cp -p "$TUN_CFG" "$TUN_CFG.bak"; fi
}

ask_look_block() { # cfg look_var obfs_var lookname_var：look/obfs 互斥并询问 look-name
  local _cfg=$1 _look _obfs _ln
  _obfs=${!3}
  ask_look _look "线路外观（-look）" "$(cget "$_cfg" look '')"
  if [ -n "$_look" ] && [ "$_obfs" = 1 ]; then
    _obfs=0
    inf "look=$_look 取代 obfs，已自动关闭 -obfs"
  fi
  _ln=$(cget "$_cfg" look-name '')
  if [ "$_look" = quic ]; then
    while :; do
      ask _ln "QUIC 外观请求的域名（-look-name，逗号分隔可多个，留空自动选择）" "$_ln"
      if [ -z "$_ln" ] || valid_domain_list "$_ln"; then break; fi
      bad "域名格式无效"
    done
  else
    _ln=""
  fi
  printf -v "$2" '%s' "$_look"
  printf -v "$3" '%s' "$_obfs"
  printf -v "$4" '%s' "$_ln"
}

fw_allow_role() { # ufw / firewalld 自动放行监听端口，幂等（参数：角色）
  local role=$1 cfg listen item protos p spec out msg='' fw_reload=0
  case $role in
    tun-server) cfg=$TUN_CFG ;;
    server) cfg=$SRV_CFG ;;
    middle) cfg=$MID_CFG ;;
    *) return 0 ;;
  esac
  [ -f "$cfg" ] || return 0
  listen=$(cget "$cfg" listen '')
  [ -n "$listen" ] || return 0
  protos=udp
  case $(cget "$cfg" transport udp) in
    auto | faketcp) protos="udp tcp" ;;
  esac
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    while IFS= read -r item; do
      spec=${item/-/:}
      for p in $protos; do
        out=$(ufw allow "$spec/$p" 2>&1) || continue
        if ! printf '%s' "$out" | grep -qi 'skipping'; then msg+="ufw $spec/$p；"; fi
      done
    done < <(listen_port_specs "$listen")
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    while IFS= read -r item; do
      for p in $protos; do
        firewall-cmd --quiet --query-port="$item/$p" >/dev/null 2>&1 && continue
        firewall-cmd --quiet --add-port="$item/$p" >/dev/null 2>&1 && fw_reload=1
        firewall-cmd --quiet --permanent --add-port="$item/$p" >/dev/null 2>&1
        msg+="firewalld $item/$p；"
      done
    done < <(listen_port_specs "$listen")
    if [ $fw_reload = 1 ]; then firewall-cmd --quiet --reload >/dev/null 2>&1 || true; fi
  fi
  if [ -n "$msg" ]; then ok "防火墙已自动放行：$msg"; fi
  return 0
}

fw_remove_role() { # 撤销 fw_allow_role 添加的放行规则（参数：角色）
  local role=$1 cfg listen item protos p spec msg='' fw_reload=0
  case $role in
    tun-server) cfg=$TUN_CFG ;;
    server) cfg=$SRV_CFG ;;
    middle) cfg=$MID_CFG ;;
    *) return 0 ;;
  esac
  [ -f "$cfg" ] || return 0
  listen=$(cget "$cfg" listen '')
  [ -n "$listen" ] || return 0
  protos=udp
  case $(cget "$cfg" transport udp) in
    auto | faketcp) protos="udp tcp" ;;
  esac
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    while IFS= read -r item; do
      spec=${item/-/:}
      for p in $protos; do
        ufw status 2>/dev/null | grep -qF "$spec/$p" || continue
        ufw --force delete allow "$spec/$p" >/dev/null 2>&1 && msg+="ufw $spec/$p；"
      done
    done < <(listen_port_specs "$listen")
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    while IFS= read -r item; do
      for p in $protos; do
        if firewall-cmd --quiet --permanent --query-port="$item/$p" >/dev/null 2>&1; then
          firewall-cmd --quiet --permanent --remove-port="$item/$p" >/dev/null 2>&1 && fw_reload=1
          msg+="firewalld $item/$p；"
        fi
      done
    done < <(listen_port_specs "$listen")
    if [ $fw_reload = 1 ]; then firewall-cmd --quiet --reload >/dev/null 2>&1 || true; fi
  fi
  if [ -n "$msg" ]; then ok "已移除防火墙放行：$msg"; fi
  return 0
}

nft_cleanup_tsubasa() { # 清理 tsubasa 残留的 nft 表（异常退出后可能残留）
  command -v nft >/dev/null 2>&1 || return 0
  local fam name n=0
  while read -r fam name; do
    [ -n "$name" ] || continue
    nft delete table "$fam" "$name" >/dev/null 2>&1 && n=$((n + 1))
  done <<EOF
$(nft list tables 2>/dev/null | awk '$1 == "table" {print $2, $3}' | grep -E '^[a-z0-9]+ tsubasa_' || true)
EOF
  [ "$n" -gt 0 ] && ok "已清理 $n 张残留 nft 表"
  return 0
}

apply_invalid() { # 校验失败：打印校验输出并恢复旧配置（参数：角色 配置 输出）
  local role=$1 cfg=$2 out=$3
  err "配置校验失败，已回滚"
  printf '%s\n' "$out" | pipe_say
  cfg_restore "$cfg"
  [ "$role" = client ] && gen_client_env
  return 1
}

apply_rollback() { # 恢复修改前配置并重启旧服务（参数：角色 服务）
  local role=$1 svc=$2
  cfg_restore "$(role_cfg "$role")"
  [ "$role" = client ] && gen_client_env
  init_do restart "$svc"
  if wait_up "$svc"; then warn "已回滚到修改前配置"; else err "回滚后服务仍无法启动"; fi
}

apply_cfg() { # 校验 → 应用，失败回滚 .bak（参数：角色 [提示已启动=0] [原 tun 模式]）
  local role=$1 prompt=${2:-0} oldmode=${3:-} svc cfg out was=0
  svc=$(role_svc "$role")
  cfg=$(role_cfg "$role")
  if [ "$role" = client ]; then gen_client_env; fi
  case $role in
    tun-server | tun-client)
      if ! out=$(tun_check "$cfg"); then
        if [ "$role" = tun-client ] && printf '%s' "$out" | grep -qE 'resolve |no such host'; then
          warn "服务端/中继地址暂时无法解析（DNS）"
          if ! yn "跳过校验，仍保存此配置？" y; then
            cfg_restore "$cfg"
            return 1
          fi
        else
          apply_invalid "$role" "$cfg" "$out"
          return 1
        fi
      fi
      is_up tsubasa-tun && was=1
      ;;
    *)
      is_up "$svc" && was=1
      if [ $was = 0 ]; then
        if ! out=$(smoke_check "$role"); then
          apply_invalid "$role" "$cfg" "$out"
          return 1
        fi
      fi
      ;;
  esac
  case $role in
    tun-server) port_conflict_warn "$(cget "$cfg" listen '')" "$(cget "$cfg" transport udp)" ;;
    server | client | middle) port_conflict_warn "$(cget "$cfg" listen '')" udp ;;
  esac
  write_units
  case $role in tun-server | server | middle) fw_allow_role "$role" ;; esac
  if [ $was = 1 ]; then
    if [ "$role" = tun-server ] && [ "$oldmode" = server ] && [ "$(tun_mode)" = server ]; then
      if tun_reload; then
        cfg_drop_bak "$cfg"
        ok "已生效（服务运行中，热重载）"
        verify_listen "$role"
        return 0
      fi
      # 热重载失败（常见于 listen 等套接字参数变化）：改为重启新配置，仍失败才回滚
      warn "热重载未生效，改为重启服务"
      init_do restart tsubasa-tun
      if wait_up tsubasa-tun; then
        cfg_drop_bak "$cfg"
        ok "已生效（已重启服务）"
        verify_listen "$role"
        return 0
      fi
      err "服务启动失败"
      svc_log_tail tsubasa-tun | pipe_say
      apply_rollback "$role" tsubasa-tun
      return 1
    fi
    init_do restart "$svc"
    if wait_up "$svc"; then
      cfg_drop_bak "$cfg"
      ok "已生效（服务运行中）"
      verify_listen "$role"
      return 0
    fi
    err "服务启动失败"
    svc_log_tail "$svc" | pipe_say
    apply_rollback "$role" "$svc"
    return 1
  fi
  if [ "$prompt" = 1 ]; then
    if yn "立即启动服务？" y; then
      if ! svc_enable "$svc"; then warn "开机自启设置失败（服务仍会启动）"; fi
      init_do start "$svc"
      if wait_up "$svc"; then
        cfg_drop_bak "$cfg"
        ok "配置已保存，服务已启动"
        verify_listen "$role"
        return 0
      fi
      err "服务启动失败"
      svc_log_tail "$svc" | pipe_say
      if [ -f "$cfg.bak" ]; then
        cfg_restore "$cfg"
        if [ "$role" = client ]; then gen_client_env; fi
        warn "已恢复修改前配置"
      fi
      return 1
    fi
  fi
  cfg_drop_bak "$cfg"
  ok "配置已保存（服务未启动）"
  return 0
}

# ── 配置向导：tsubasa-tun 服务端 ──────────────────────────────────────────
conf_tun_server() { # 配置向导：tsubasa-tun 服务端
  local listen tunaddr gw streams fec multi transport c2c maxrate usepeers looksite firewall pw control knock
  local oldmode cfg
  oldmode=$(tun_mode)
  cfg=$TUN_CFG
  screen "出口服务端"
  if [ -f "$TUN_CFG" ] && [ "$oldmode" != server ]; then
    warn "tun.toml 当前为客户端模式，切换为服务端将替换原配置（失败自动恢复）"
    yn "继续切换为服务端模式？" n || return 1
    tun_cfg_temp_init
  fi
  [ -e /dev/net/tun ] || warn "未找到 /dev/net/tun（TUN/TAP），tsubasa-tun 可能无法启动"
  ask_listen listen "监听地址（:15300、:15300-15307 或 :443,8443）" "$(cget "$cfg" listen ':15300')"
  ask_valid tunaddr "隧道网段（10.9.0.1/24[,fd09::1/64]）" "$(cget "$cfg" tun-addr '10.9.0.1/24')" valid_tun_addr "格式无效，例如 10.9.0.1/24"
  [ "$(cbool "$cfg" gateway true)" = 1 ] && gw=y || gw=n
  yn "网关模式（-gateway，NAT 转发）？" "$gw" && gw=1 || gw=0
  if [ "$gw" = 1 ] && ! command -v nft >/dev/null 2>&1 && ! command -v iptables >/dev/null 2>&1; then
    warn "未找到 nft / iptables，-gateway 的 NAT 规则可能无法配置"
  fi
  [ "$(cbool "$cfg" streams true)" = 1 ] && streams=y || streams=n
  yn "流模式（-streams，yamabiko 加速）？" "$streams" && streams=1 || streams=0
  [ "$(cbool "$cfg" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec）？" "$fec" && fec=1 || fec=0
  [ "$(cbool "$cfg" multi true)" = 1 ] && multi=y || multi=n
  yn "多客户端（-multi）？" "$multi" && multi=1 || multi=0
  ask_transport transport "传输方式（-transport）" "$(cget "$cfg" transport udp)"
  [ "$(cbool "$cfg" client-to-client false)" = 1 ] && c2c=y || c2c=n
  yn "客户端互通（-client-to-client）？" "$c2c" && c2c=1 || c2c=0
  ask_opt maxrate "端口限速（-max-rate，如 100M）" "$(cget "$cfg" max-rate '')" valid_rate "格式无效，例如 100M" "留空不限，输入 - 清除"
  [ -n "$(cget "$cfg" peers '')" ] && usepeers=y || usepeers=n
  yn "使用客户端名单（每客户端独立密码/地址）？" "$usepeers" && usepeers=1 || usepeers=0
  if [ $usepeers = 1 ] && [ -z "$(peers_names)" ]; then
    warn "名单为空，暂不启用（先添加客户端）"
    usepeers=0
  fi
  ask_opt looksite "伪装站点（-look-site，look=quic 用）" "$(cget "$cfg" look-site '')" valid_hostport_one "格式无效，例如 www.example.org:443" "留空=自动，输入 - 清除"
  warn_blocked_look_site "$looksite"
  ask_opt control "控制接口（-control，unix:/路径 或 127.0.0.1:端口）" "$(cget "$cfg" control 'unix:/run/tsubasa-control.sock')" valid_control "格式无效：unix:/路径 或 127.0.0.1:端口" "留空=默认，输入 - 清除"
  ask_knock knock "$cfg" "服务端代发连接（-knock，look 时有效，需两端新）？"
  ask_firewall firewall "$cfg"
  if [ $usepeers = 1 ]; then
    ask_pw pw "共享密码（可留空，仅服务名单内客户端）" "$(cget "$cfg" password '')" 1
  else
    ask_pw pw "共享密码（yamabiko 用）" "$(cget "$cfg" password '')"
  fi
  cfg_backup_for "$cfg"
  toml_set "$cfg" mode '"server"'
  toml_set "$cfg" listen "$(tq "$listen")"
  toml_set "$cfg" tun-addr "$(tq "$tunaddr")"
  set_bool "$cfg" gateway "$gw"
  set_bool "$cfg" streams "$streams"
  set_bool "$cfg" fec "$fec"
  set_bool "$cfg" multi "$multi"
  toml_set "$cfg" transport "$(tq "$transport")"
  set_bool "$cfg" client-to-client "$c2c"
  set_str "$cfg" max-rate "$maxrate"
  set_str "$cfg" look-site "$looksite"
  set_str "$cfg" control "$control"
  set_bool "$cfg" knock "$knock"
  set_bool "$cfg" firewall "$firewall"
  if [ $usepeers = 1 ]; then
    toml_set "$cfg" peers "$(tq "$PEERS_CFG")"
  else
    toml_del "$cfg" peers
  fi
  set_str "$cfg" password "$pw"
  chmod 600 "$cfg"
  if [ "$cfg" != "$TUN_CFG" ]; then mv -f "$cfg" "$TUN_CFG"; fi
  apply_cfg tun-server 1 "$oldmode" || return 1
  port_hint "$listen" "$transport"
  [ $streams = 1 ] || warn "未启用 streams：yamabiko 的 TCP 按包模式传输，丢包链路上会慢很多"
  inf "更多参数可在「逐项修改」中调整"
}

# ── 配置向导：tsubasa-tun 客户端 ──────────────────────────────────────────
conf_tun_client() { # 配置向导：tsubasa-tun 客户端
  local server tunaddr routes tunname tunmtu fec obfs look lookname transport paths via viapw pw knock
  local oldmode cfg
  oldmode=$(tun_mode)
  cfg=$TUN_CFG
  screen "VPN 客户端"
  if [ -f "$TUN_CFG" ] && [ "$oldmode" != client ]; then
    warn "tun.toml 当前为服务端模式，切换为客户端将替换原配置（失败自动恢复）"
    yn "继续切换为客户端模式？" n || return 1
    tun_cfg_temp_init
  fi
  [ -e /dev/net/tun ] || warn "未找到 /dev/net/tun（TUN/TAP），tsubasa-tun 可能无法启动"
  local conn=1
  [ -n "$(cget "$cfg" via '')" ] && conn=2
  choose conn "连接方式" "直连（-server）" "经中继（-via）" || {
    cleanup_tmp
    return 1
  }
  if [ "$conn" = 1 ]; then
    ask_hostport server "服务端地址（host:port，多个逗号分隔）" "$(cget "$cfg" server '')" 1
    via=""
    viapw=""
  else
    server=""
    ask_hostport via "中继首跳（-via，host:port，多个逗号分隔）" "$(cget "$cfg" via '')" 1
    ask_pw viapw "中继密码（-via-password）" "$(cget "$cfg" via-password '')"
  fi
  ask_valid tunaddr "本机隧道地址（10.9.0.2/24）" "$(cget "$cfg" tun-addr '10.9.0.2/24')" valid_tun_addr "格式无效，例如 10.9.0.2/24"
  ask_valid routes "隧道网段（0.0.0.0/0=全局）" "$(cget "$cfg" routes '0.0.0.0/0')" valid_routes "格式无效，例如 0.0.0.0/0 或 10.0.0.0/8"
  ask_valid tunname "TUN 网卡名（-tun）" "$(cget "$cfg" tun 'tsub0')" valid_ifname "需为 1-15 位字母数字._-"
  ask_int tunmtu "TUN MTU（-tun-mtu）" "$(cget "$cfg" tun-mtu 1380)" 576 65000
  [ "$(cbool "$cfg" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec，需服务端同样开启）？" "$fec" && fec=1 || fec=0
  [ "$(cbool "$cfg" obfs true)" = 1 ] && obfs=y || obfs=n
  yn "混淆（-obfs）？" "$obfs" && obfs=1 || obfs=0
  ask_look_block "$cfg" look obfs lookname
  ask_knock knock "$cfg" "服务端代发连接（-knock，需 look 与 renew-flows）？"
  ask_transport transport "传输方式（-transport）" "$(cget "$cfg" transport udp)"
  if [ "$look" = tls ] && [ "$transport" != faketcp ]; then
    transport=faketcp
    inf "look=tls 仅用于 Fake-TCP，已自动设置 transport=faketcp"
  fi
  ask_int paths "路径数（-paths）" "$(cget "$cfg" paths 1)" 1 16
  ask_pw pw "连接密码（同服务端）" "$(cget "$cfg" password '')"
  cfg_backup_for "$cfg"
  toml_set "$cfg" mode '"client"'
  set_str "$cfg" server "$server"
  toml_set "$cfg" tun-addr "$(tq "$tunaddr")"
  toml_set "$cfg" routes "$(tq "$routes")"
  toml_set "$cfg" tun "$(tq "$tunname")"
  toml_set "$cfg" tun-mtu "$tunmtu"
  set_bool "$cfg" fec "$fec"
  set_bool "$cfg" obfs "$obfs"
  set_str "$cfg" look "$look"
  set_str "$cfg" look-name "$lookname"
  set_bool "$cfg" knock "$knock"
  toml_set "$cfg" transport "$(tq "$transport")"
  toml_set "$cfg" paths "$paths"
  set_str "$cfg" via "$via"
  set_str "$cfg" via-password "$viapw"
  toml_set "$cfg" password "$(tq "$pw")"
  chmod 600 "$cfg"
  if [ "$cfg" != "$TUN_CFG" ]; then mv -f "$cfg" "$TUN_CFG"; fi
  apply_cfg tun-client 1 "$oldmode" || return 1
  inf "更多参数可在「逐项修改」中调整"
}

# ── 配置向导：tsubasa-server（单应用 UDP 转发服务端） ─────────────────────
conf_server() { # 配置向导：tsubasa-server
  local listen upstream fec transport workers idle looksite firewall pw knock
  screen "UDP 转发服务端"
  ask_listen listen "监听地址:端口（:15300 或端口范围）" "$(cget "$SRV_CFG" listen ':15300')"
  ask_hostport upstream "上游 UDP 地址（如 127.0.0.1:51820）" "$(cget "$SRV_CFG" upstream '127.0.0.1:51820')"
  [ "$(cbool "$SRV_CFG" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec，需客户端同样开启）？" "$fec" && fec=1 || fec=0
  ask_transport transport "传输方式（-transport）" "$(cget "$SRV_CFG" transport udp)"
  ask_int workers "工作线程数（-workers）" "$(cget "$SRV_CFG" workers 1)" 1 64
  ask_valid idle "空闲超时（-idle，如 2m，0=不限）" "$(cget "$SRV_CFG" idle '2m')" valid_duration "格式无效，例如 2m、90s、0"
  ask_opt looksite "伪装站点 host:port（-look-site）" "$(cget "$SRV_CFG" look-site '')" valid_hostport_one "格式无效，例如 www.example.org:443" "留空=自动，输入 - 清除"
  ask_knock knock "$SRV_CFG" "服务端代发连接（-knock，look 时有效，需两端新）？"
  ask_firewall firewall "$SRV_CFG"
  if [ "$firewall" = 1 ] && ! command -v nft >/dev/null 2>&1; then
    warn "未找到 nft（nftables），-firewall 规则将无法生效"
  fi
  ask_pw pw "共享密码（同客户端）" "$(cget "$SRV_CFG" password '')"
  cfg_backup "$SRV_CFG"
  toml_set "$SRV_CFG" listen "$(tq "$listen")"
  toml_set "$SRV_CFG" upstream "$(tq "$upstream")"
  set_bool "$SRV_CFG" fec "$fec"
  toml_set "$SRV_CFG" transport "$(tq "$transport")"
  toml_set "$SRV_CFG" workers "$workers"
  toml_set "$SRV_CFG" idle "$(tq "$idle")"
  set_str "$SRV_CFG" look-site "$looksite"
  set_bool "$SRV_CFG" knock "$knock"
  set_bool "$SRV_CFG" firewall "$firewall"
  toml_set "$SRV_CFG" password "$(tq "$pw")"
  chmod 600 "$SRV_CFG"
  apply_cfg server 1 || return 1
  port_hint "$listen" "$transport"
  inf "更多参数可在「逐项修改」中调整"
}

# ── 配置向导：tsubasa-client（单应用 UDP 转发客户端） ─────────────────────
conf_client() { # 配置向导：tsubasa-client
  local listen server fec obfs paths transport look lookname pw knock
  screen "UDP 转发客户端"
  ask_listen listen "本地监听地址（应用发到这里）" "$(cget "$CLIENT_CFG" listen '127.0.0.1:15301')"
  ask_hostport server "服务端地址（host:port，多个逗号分隔）" "$(cget "$CLIENT_CFG" server '')" 1
  [ "$(cbool "$CLIENT_CFG" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec，需服务端同样开启）？" "$fec" && fec=1 || fec=0
  [ "$(cbool "$CLIENT_CFG" obfs true)" = 1 ] && obfs=y || obfs=n
  yn "混淆（-obfs）？" "$obfs" && obfs=1 || obfs=0
  ask_transport transport "传输方式（-transport）" "$(cget "$CLIENT_CFG" transport udp)"
  ask_int paths "路径数（-paths）" "$(cget "$CLIENT_CFG" paths 1)" 1 16
  ask_look_block "$CLIENT_CFG" look obfs lookname
  ask_knock knock "$CLIENT_CFG" "服务端代发连接（-knock，需 look 与 renew-flows）？"
  ask_pw pw "共享密码（同服务端）" "$(cget "$CLIENT_CFG" password '')"
  cfg_backup "$CLIENT_CFG"
  toml_set "$CLIENT_CFG" listen "$(tq "$listen")"
  toml_set "$CLIENT_CFG" server "$(tq "$server")"
  set_bool "$CLIENT_CFG" fec "$fec"
  set_bool "$CLIENT_CFG" obfs "$obfs"
  set_bool "$CLIENT_CFG" knock "$knock"
  toml_set "$CLIENT_CFG" transport "$(tq "$transport")"
  toml_set "$CLIENT_CFG" paths "$paths"
  set_str "$CLIENT_CFG" look "$look"
  set_str "$CLIENT_CFG" look-name "$lookname"
  toml_set "$CLIENT_CFG" password "$(tq "$pw")"
  chmod 600 "$CLIENT_CFG"
  gen_client_env
  apply_cfg client 1 || return 1
  inf "更多参数可在「逐项修改」中调整"
}

# ── 配置向导：tsubasa-middle（中继节点） ──────────────────────────────────
conf_middle() { # 配置向导：tsubasa-middle
  local listen next password uppw fec obfs transport paths workers looksite firewall knock
  screen "中继节点"
  ask_listen listen "下游监听地址（面向客户端）" "$(cget "$MID_CFG" listen ':15300')"
  ask_hostport next "下一跳（-next，host:port，多个逗号分隔）" "$(cget "$MID_CFG" next '')" 1
  ask_pw password "下游密码（客户端用）" "$(cget "$MID_CFG" password '')"
  ask_pw uppw "上游密码（-up-password，留空同下游）" "$(cget "$MID_CFG" up-password '')" 1
  [ "$(cbool "$MID_CFG" fec true)" = 1 ] && fec=y || fec=n
  yn "前向纠错（-fec）？" "$fec" && fec=1 || fec=0
  [ "$(cbool "$MID_CFG" obfs true)" = 1 ] && obfs=y || obfs=n
  yn "到下一跳的混淆（-obfs）？" "$obfs" && obfs=1 || obfs=0
  ask_transport transport "下游传输（-transport）" "$(cget "$MID_CFG" transport udp)"
  ask_int paths "下一跳路径数（-paths）" "$(cget "$MID_CFG" paths 1)" 1 16
  ask_int workers "下游线程数（-workers）" "$(cget "$MID_CFG" workers 1)" 1 64
  ask_opt looksite "伪装站点 host:port（-look-site）" "$(cget "$MID_CFG" look-site '')" valid_hostport_one "格式无效，例如 www.example.org:443" "留空=自动，输入 - 清除"
  ask_knock knock "$MID_CFG" "服务端代发连接（-knock，look 时有效，需两端新）？"
  ask_firewall firewall "$MID_CFG"
  if [ "$firewall" = 1 ] && ! command -v nft >/dev/null 2>&1; then
    warn "未找到 nft（nftables），-firewall 规则将无法生效"
  fi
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
  set_bool "$MID_CFG" knock "$knock"
  set_bool "$MID_CFG" firewall "$firewall"
  chmod 600 "$MID_CFG"
  apply_cfg middle 1 || return 1
  port_hint "$listen" "$transport"
  inf "更多参数可在「逐项修改」中调整"
}

# ── 一键最佳配置（借鉴 yamabiko-slugger / tsubasa_wiki 的一键最佳状态） ────

best_need_core() { # 一键配置前确认内核已安装
  local b
  for b in tsubasa-tun tsubasa-server tsubasa-client tsubasa-middle; do
    [ -x "$BIN_DIR/$b" ] && continue
    warn "尚未安装内核"
    yn "立即安装最新版内核？" y || return 1
    core_install || return 1
    break
  done
}

best_tune_ask() { # 询问并应用系统调优（BBR/fq + 大缓冲 + 网卡加速）
  yn "同时应用系统调优（BBR/fq、UDP 大缓冲、网卡加速）？" y || return 0
  tune_apply "$(tune_buf_mb)"
  tune_nic
  tune_overrides
}

best_start() { # 启动角色服务（参数：角色）
  local svc
  svc=$(role_svc "$1")
  is_up "$svc" && return 0
  svc_enable "$svc" || warn "开机自启设置失败（服务仍会启动）"
  init_do start "$svc"
  if wait_up "$svc"; then
    ok "服务已启动"
    verify_listen "$1"
    return 0
  fi
  err "服务启动失败"
  svc_log_tail "$svc" | pipe_say
  return 1
}

urldecode() { # URL 解码（%XX 与 +）
  local s=${1//+/ }
  printf '%b' "${s//%/\\x}"
}

link_ip_to_addr() { # 由链接 ip= 推导本机隧道地址（网段地址取 +2，主机地址保留；支持双栈逗号列表）
  local x out='' IFS=,
  for x in $1; do
    case $x in
      *.*.*.0/*) x="${x%.0/*}.2/${x#*/}" ;;
      *::/*) x="${x%::/*}::2/${x#*/}" ;;
    esac
    out+="${out:+,}$x"
  done
  printf '%s' "$out"
}

link_parse() { # 解析 tsubasa:// 链接 → LK_SERVER LK_PW LK_TRANSPORT LK_OBFS LK_PREFIX LK_LOOK LK_SNI LK_IP LK_VIA
  local u=$1 q='' kv k v
  LK_SERVER='' LK_PW='' LK_TRANSPORT=udp LK_OBFS=0 LK_PREFIX='' LK_LOOK='' LK_SNI='' LK_IP='' LK_VIA=''
  case $u in tsubasa://*) u=${u#tsubasa://} ;; *) return 1 ;; esac
  u=${u%%#*}
  case $u in *\?*)
    q=${u#*\?}
    u=${u%%\?*}
    ;;
  esac
  case $u in *@*)
    LK_PW=$(urldecode "${u%@*}")
    u=${u#*@}
    ;;
  esac
  valid_hostport_list "$u" || return 1
  LK_SERVER=$u
  local IFS='&'
  for kv in $q; do
    k=${kv%%=*}
    v=${kv#*=}
    case $k in
      transport) LK_TRANSPORT=$v ;;
      obfs)
        if [ "$v" != none ] && [ -n "$v" ]; then
          LK_OBFS=1
          LK_PREFIX=$v
        fi
        ;;
      look) LK_LOOK=$v ;;
      sni) LK_SNI=$(urldecode "$v") ;;
      ip) LK_IP=$(urldecode "$v") ;;
      via) LK_VIA=$(urldecode "$v") ;;
    esac
  done
  unset IFS
  case $LK_TRANSPORT in faketcp-auto | tcp) LK_TRANSPORT=auto ;; esac
  case $LK_TRANSPORT in udp | auto | faketcp) ;; *) LK_TRANSPORT=udp ;; esac
  [ "$LK_LOOK" = quic ] || LK_LOOK=''
  [ -n "$LK_LOOK" ] && LK_OBFS=0
  return 0
}

best_tun_server() { # 一键最佳配置：tsubasa-tun 出口服务端（QUIC 伪装 / 多端口跳跃 / 标准）
  local cfg=$TUN_CFG listen tunaddr pw look='' looksite control transport=auto host out
  local oldmode preset port443=0
  screen "一键最佳配置 · 出口服务端"
  best_need_core || return 1
  [ -e /dev/net/tun ] || warn "未找到 /dev/net/tun（TUN/TAP），tsubasa-tun 可能无法启动"
  oldmode=$(tun_mode)
  if [ -f "$TUN_CFG" ] && [ "$oldmode" != server ]; then
    warn "tun.toml 当前为客户端模式，将切换为服务端（失败自动恢复）"
    yn "继续？" n || return 1
    tun_cfg_temp_init
  fi
  port_busy_by_other 443 udp && port443=1
  [ "$port443" = 1 ] && warn "443 端口已被占用，推荐「多端口跳跃」"
  choose preset "部署预设（均开启 流模式 + FEC + 多客户端 + 防火墙）" \
    "QUIC 伪装（推荐：:443，look=quic，陌生探测回落真实站点）" \
    "多端口跳跃（:15300-15307 端口段，抗单端口限速）" \
    "标准（:15300，UDP + Fake-TCP 自动）" \
    "Fake-TCP（:443 走 TCP 头，UDP 被封锁的网络用）" || {
    cleanup_tmp
    return 1
  }
  case $preset in
    1)
      look=quic
      if [ "$port443" = 1 ]; then
        ask_listen listen "443 被占用，监听地址（推荐 :8443）" ":8443"
      else
        listen=":443"
      fi
      ;;
    2) listen=":15300-15307" ;;
    3) listen=":15300" ;;
    4)
      transport=faketcp
      if port_busy_by_other 443 tcp; then
        ask_listen listen "TCP 443 被占用，监听地址（推荐 :8443）" ":8443"
      else
        listen=":443"
      fi
      ;;
  esac
  get_ip
  if [ -n "$IP6" ]; then
    tunaddr="10.9.0.1/24,fd09::1/64"
  else
    tunaddr="10.9.0.1/24"
  fi
  pw=$(cget "$cfg" password '')
  [ -n "$pw" ] || pw=$(gen_secret)
  looksite=$(cget "$cfg" look-site '')
  warn_blocked_look_site "$looksite"
  control=$(cget "$cfg" control 'unix:/run/tsubasa-control.sock')
  [ -n "$control" ] || control="unix:/run/tsubasa-control.sock"
  cfg_backup_for "$cfg"
  toml_set "$cfg" mode '"server"'
  toml_set "$cfg" listen "$(tq "$listen")"
  toml_set "$cfg" tun-addr "$(tq "$tunaddr")"
  set_bool "$cfg" gateway 1
  set_bool "$cfg" streams 1
  set_bool "$cfg" fec 1
  set_bool "$cfg" multi 1
  toml_set "$cfg" transport "$(tq "$transport")"
  set_bool "$cfg" firewall 1
  set_str "$cfg" control "$control"
  set_str "$cfg" look "$look"
  set_str "$cfg" look-site "$looksite"
  set_str "$cfg" password "$pw"
  chmod 600 "$cfg"
  if [ "$cfg" != "$TUN_CFG" ]; then mv -f "$cfg" "$TUN_CFG"; fi
  best_tune_ask
  apply_cfg tun-server 0 "$oldmode" || return 1
  best_start tun-server
  kv "监听" "$listen"
  kv "隧道网段" "$tunaddr"
  case $transport in
    auto) kv "传输" "auto（UDP + Fake-TCP 自动）" ;;
    faketcp) kv "传输" "faketcp（TCP 头伪装）" ;;
    *) kv "传输" "$transport" ;;
  esac
  kv "密码" "$pw"
  [ -n "$look" ] && kv "伪装" "look=$look${looksite:+（回落 $looksite）}"
  get_ip
  host=${IP4:-${IP6:-example.com}}
  if out=$("$BIN_DIR/tsubasa-tun" -config "$TUN_CFG" -link "$host" 2>&1); then
    say ""
    say "${D}── 客户端链接（tsubasa://，粘贴到「VPN 客户端 · 一键最佳配置」即可）──${N}"
    printf '%s\n' "$out" | pipe_say
  fi
  tun_show_yamabiko "$host"
  port_hint "$listen" "$transport"
  inf "以上参数均可在「逐项修改」中调整"
}

best_tun_client() { # 一键最佳配置：tsubasa-tun 客户端（可粘贴服务端链接自动填充）
  local cfg=$TUN_CFG oldmode link server pw tunaddr routes=0.0.0.0/0 look='' lookname='' obfs=0 prefix='' transport=udp paths=4 via='' mode
  screen "一键最佳配置 · VPN 客户端"
  best_need_core || return 1
  [ -e /dev/net/tun ] || warn "未找到 /dev/net/tun（TUN/TAP），tsubasa-tun 可能无法启动"
  oldmode=$(tun_mode)
  if [ -f "$TUN_CFG" ] && [ "$oldmode" != client ]; then
    warn "tun.toml 当前为服务端模式，将切换为客户端（失败自动恢复）"
    yn "继续？" n || return 1
    tun_cfg_temp_init
  fi
  link=''
  ask link "服务端链接（tsubasa://…，留空手动填写）" ""
  if [ -n "$link" ]; then
    if ! link_parse "$link"; then
      err "链接格式无效（应为 tsubasa://密码@主机:端口?…）"
      cleanup_tmp
      return 1
    fi
    server=$LK_SERVER
    pw=$LK_PW
    transport=$LK_TRANSPORT
    obfs=$LK_OBFS
    prefix=$LK_PREFIX
    look=$LK_LOOK
    lookname=$LK_SNI
    via=$LK_VIA
    if [ -n "$LK_IP" ]; then
      tunaddr=$(link_ip_to_addr "$LK_IP")
    else
      tunaddr="10.9.0.2/24"
    fi
    [ -n "$pw" ] || ask_pw pw "连接密码（链接中未包含）" ""
  else
    ask_hostport server "服务端地址（host:port，多个逗号分隔）" "$(cget "$cfg" server '')" 1
    ask_pw pw "连接密码（同服务端）" "$(cget "$cfg" password '')"
    choose mode "伪装方式" "QUIC 伪装（推荐，需服务端为 QUIC 预设）" "标准混淆（-obfs）" "Fake-TCP + TLS 外观（UDP 被封锁时）" || {
      cleanup_tmp
      return 1
    }
    case $mode in
      1)
        look=quic
        obfs=0
        transport=auto
        ;;
      2)
        look=''
        obfs=1
        prefix=tls
        transport=auto
        ;;
      *)
        look=tls
        obfs=0
        transport=faketcp
        ;;
    esac
    lookname=''

    tunaddr=$(cget "$cfg" tun-addr '10.9.0.2/24')
    [ -n "$tunaddr" ] || tunaddr="10.9.0.2/24"
  fi
  cfg_backup_for "$cfg"
  toml_set "$cfg" mode '"client"'
  if [ -n "$via" ]; then
    set_str "$cfg" server ''
    set_str "$cfg" via "$server"
    set_str "$cfg" via-password "$via"
  else
    set_str "$cfg" server "$server"
    set_str "$cfg" via ''
    set_str "$cfg" via-password ''
  fi
  toml_set "$cfg" tun-addr "$(tq "$tunaddr")"
  toml_set "$cfg" routes "$(tq "$routes")"
  toml_set "$cfg" tun "$(tq "$(cget "$cfg" tun 'tsub0')")"
  toml_set "$cfg" tun-mtu "$(cget "$cfg" tun-mtu 1380)"
  set_bool "$cfg" fec 1
  set_bool "$cfg" obfs "$obfs"
  if [ "$obfs" = 1 ] && [ -n "$prefix" ]; then
    set_str "$cfg" obfs-prefix "$prefix"
  else
    set_str "$cfg" obfs-prefix ''
  fi
  set_str "$cfg" look "$look"
  set_str "$cfg" look-name "$lookname"
  toml_set "$cfg" transport "$(tq "$transport")"
  toml_set "$cfg" paths "$paths"
  set_str "$cfg" password "$pw"
  chmod 600 "$cfg"
  if [ "$cfg" != "$TUN_CFG" ]; then mv -f "$cfg" "$TUN_CFG"; fi
  apply_cfg tun-client 0 "$oldmode" || return 1
  best_start tun-client
  kv "服务端" "$server"
  kv "隧道地址" "$tunaddr"
  kv "传输" "$transport"
  if [ -n "$look" ]; then
    kv "外观" "look=$look${lookname:+（$lookname）}"
  else
    kv "混淆" "$(onoff "$obfs")"
  fi
  kv "路径数" "$paths"
  inf "更多参数可在「逐项修改」中调整"
}

best_server() { # 一键最佳配置：tsubasa-server（单应用 UDP 转发服务端）
  local listen upstream pw
  screen "一键最佳配置 · UDP 转发服务端"
  best_need_core || return 1
  ask_listen listen "监听地址:端口（:15300 或端口范围）" "$(cget "$SRV_CFG" listen ':15300')"
  ask_hostport upstream "上游 UDP 地址（如 127.0.0.1:51820）" "$(cget "$SRV_CFG" upstream '127.0.0.1:51820')"
  pw=$(cget "$SRV_CFG" password '')
  [ -n "$pw" ] || pw=$(gen_secret)
  cfg_backup "$SRV_CFG"
  toml_set "$SRV_CFG" listen "$(tq "$listen")"
  toml_set "$SRV_CFG" upstream "$(tq "$upstream")"
  set_bool "$SRV_CFG" fec 1
  toml_set "$SRV_CFG" transport udp
  toml_set "$SRV_CFG" workers 1
  toml_set "$SRV_CFG" idle "$(tq "$(cget "$SRV_CFG" idle '2m')")"
  set_bool "$SRV_CFG" firewall 1
  toml_set "$SRV_CFG" password "$(tq "$pw")"
  chmod 600 "$SRV_CFG"
  apply_cfg server 0 || return 1
  best_start server
  kv "共享密码" "$pw"
  port_hint "$listen" udp
  inf "更多参数可在「逐项修改」中调整"
}

best_client() { # 一键最佳配置：tsubasa-client（单应用 UDP 转发客户端）
  local listen server pw
  screen "一键最佳配置 · UDP 转发客户端"
  best_need_core || return 1
  ask_listen listen "本地监听地址（应用发到这里）" "$(cget "$CLIENT_CFG" listen '127.0.0.1:15301')"
  ask_hostport server "服务端地址（host:port，多个逗号分隔）" "$(cget "$CLIENT_CFG" server '')" 1
  pw=$(cget "$CLIENT_CFG" password '')
  [ -n "$pw" ] || pw=$(gen_secret)
  cfg_backup "$CLIENT_CFG"
  toml_set "$CLIENT_CFG" listen "$(tq "$listen")"
  toml_set "$CLIENT_CFG" server "$(tq "$server")"
  set_bool "$CLIENT_CFG" fec 1
  set_bool "$CLIENT_CFG" obfs 1
  toml_set "$CLIENT_CFG" transport udp
  toml_set "$CLIENT_CFG" paths 1
  set_str "$CLIENT_CFG" look ''
  set_str "$CLIENT_CFG" look-name ''
  toml_set "$CLIENT_CFG" password "$(tq "$pw")"
  chmod 600 "$CLIENT_CFG"
  apply_cfg client 0 || return 1
  best_start client
  kv "共享密码" "$pw"
  inf "更多参数可在「逐项修改」中调整"
}

best_middle() { # 一键最佳配置：tsubasa-middle（中继节点）
  local listen next pw
  screen "一键最佳配置 · 中继节点"
  best_need_core || return 1
  ask_listen listen "下游监听地址（面向客户端）" "$(cget "$MID_CFG" listen ':15300')"
  ask_hostport next "下一跳（-next，host:port，多个逗号分隔）" "$(cget "$MID_CFG" next '')" 1
  pw=$(cget "$MID_CFG" password '')
  [ -n "$pw" ] || pw=$(gen_secret)
  cfg_backup "$MID_CFG"
  toml_set "$MID_CFG" listen "$(tq "$listen")"
  toml_set "$MID_CFG" next "$(tq "$next")"
  toml_set "$MID_CFG" password "$(tq "$pw")"
  set_bool "$MID_CFG" fec 1
  set_bool "$MID_CFG" obfs 1
  toml_set "$MID_CFG" transport udp
  toml_set "$MID_CFG" paths 1
  toml_set "$MID_CFG" workers 1
  set_bool "$MID_CFG" firewall 1
  chmod 600 "$MID_CFG"
  apply_cfg middle 0 || return 1
  best_start middle
  kv "下游密码" "$pw"
  port_hint "$listen" udp
  inf "更多参数可在「逐项修改」中调整"
}

best_cfg_role() { # 一键最佳配置入口（参数：角色）
  case $1 in
    tun-server) best_tun_server ;;
    tun-client) best_tun_client ;;
    server) best_server ;;
    client) best_client ;;
    middle) best_middle ;;
    *)
      err "未知角色：$1"
      return 1
      ;;
  esac
}

# ── tsubasa-client 不支持 -config：从 client.toml 生成 client.env ─────────
gen_client_env() { # 由 client.toml 生成 client.env
  local f=$CLIENT_CFG flags='' pw v key
  pw=$(cget "$f" password '')
  for key in listen server transport look look-name paths mtu window policy obfs-prefix \
    fec fec-gen fec-min fec-target harq cc obfs knock autotune report hop keepalive \
    renew-flows reorder reorder-hold reorder-depth calibrate pmtu metrics v; do
    v=$(toml_get "$f" "$key" 2>/dev/null) || continue
    [ -n "$v" ] || continue
    case $key in
      fec | obfs | cc | v)
        [ "$v" = true ] && flags+=" -$key"
        ;;
      harq | calibrate | pmtu | reorder | renew-flows | knock)
        if [ "$v" = true ]; then flags+=" -$key"; else flags+=" -$key=false"; fi
        ;;
      *)
        flags+=" -$key $v"
        ;;
    esac
  done
  {
    printf '# 由 tsubasa.sh 生成；请修改 %s 后重新保存\n' "$CLIENT_CFG"
    printf 'TSUBASA_PASSWORD=%s\n' "$(shq "$pw")"
    printf 'TSUBASA_FLAGS=%s\n' "$(shq "${flags# }")"
  } >"$CLIENT_ENV"
  chmod 600 "$CLIENT_ENV"
}

# ── 客户端名单 ────────────────────────────────────────────────────────────
peers_names() { # 列出客户端名
  [ -f "$PEERS_CFG" ] || return 0
  awk '
    /^[ \t]*\[[^]]+\][ \t]*$/ { n=$0; sub(/^[ \t]*\[/, "", n); sub(/\].*$/, "", n); print n }
  ' "$PEERS_CFG"
}

peer_raw() { # 读取客户端字段原始值（参数：名称 键）
  [ -f "$PEERS_CFG" ] || return 1
  awk -v name="$1" -v key="$2" '
    /^[ \t]*\[[^]]+\][ \t]*$/ { cur=$0; sub(/^[ \t]*\[/, "", cur); sub(/\].*$/, "", cur); next }
    cur==name {
      l=$0; sub(/^[ \t]+/, "", l)
      if (index(l, key)==1) { r=substr(l, length(key)+1); if (r ~ /^[ \t]*=/) { sub(/^[ \t]*=[ \t]*/, "", r); print r; exit } }
    }
  ' "$PEERS_CFG"
}

peer_get() { # 读取客户端某字段
  local raw
  raw=$(peer_raw "$1" "$2") || return 1
  toml_unquote "$raw"
}

peer_exists() { peers_names | grep -qxF "$1"; } # 客户端是否存在

ip_array_val() { # 地址串 → TOML 值（"none" 或 [...]）
  local ips=$1 x parts arr=''
  if [ "$ips" = none ]; then
    printf '"none"'
    return 0
  fi
  IFS=, read -ra parts <<<"$ips"
  for x in "${parts[@]}"; do arr+="${arr:+, }$(tq "$x")"; done
  printf '[%s]' "$arr"
}

peer_add() { # 添加客户端（参数：名称 密码 地址 转发目标）
  local name=$1 pw=$2 ips=$3 to=$4
  {
    printf '\n[%s]\npassword = %s\n' "$name" "$(tq "$pw")"
    printf 'ips = %s\n' "$(ip_array_val "$ips")"
    [ -n "$to" ] && printf 'to = %s\n' "$(tq "$to")"
  } >>"$PEERS_CFG"
  chmod 600 "$PEERS_CFG"
}

peer_rewrite() { # awk 参数（-v ... 'script'）：原子重写 peers.toml
  local tmp
  tmp=$(mktemp "$PEERS_CFG.XXXXXX") || return 1
  if awk "$@" "$PEERS_CFG" >"$tmp"; then
    chmod 600 "$tmp"
    mv -f "$tmp" "$PEERS_CFG"
  else
    rm -f "$tmp"
    return 1
  fi
}

peers_restore() { # 有备份则恢复修改前的名单
  if [ -f "$PEERS_CFG.bak" ]; then
    mv -f "$PEERS_CFG.bak" "$PEERS_CFG"
    warn "已恢复修改前的名单"
  fi
}

peer_ips_text() { # name → 去掉 [ ] 和引号后的地址串（显示用）
  local ips
  ips=$(peer_get "$1" ips || true)
  case $ips in
    \[*\])
      ips=${ips#\[}
      ips=${ips%\]}
      ips=${ips//\"/}
      ips=${ips//, /,}
      ;;
  esac
  printf '%s' "$ips"
}

ask_peer_name() { # 客户端名：格式合法且不重名（参数：变量 提示 默认值 [保留原名]）
  local _v
  while :; do
    ask _v "$2" "$3"
    if [ -n "${4:-}" ] && [ "$_v" = "$4" ]; then break; fi
    if ! [[ $_v =~ ^[A-Za-z0-9_.-]{1,32}$ ]]; then
      bad "名称格式无效"
      continue
    fi
    if peer_exists "$_v"; then
      bad "名称 $_v 已存在"
      continue
    fi
    break
  done
  printf -v "$1" '%s' "$_v"
}

ask_peer_ips() { # 客户端内网地址输入（参数：变量 提示 默认值）
  ask_valid "$1" "$2" "$3" valid_ip_list "地址格式无效，例如 10.9.0.2 或 10.9.0.2,fd09::2"
}

ask_peer_to() { # 节点名：留空或 - 表示不用（参数：变量 提示 默认值）
  local _v
  while :; do
    ask _v "$2" "$3"
    [ "$_v" = "-" ] && _v=""
    if [ -z "$_v" ] || [[ $_v =~ ^[A-Za-z0-9_.-]{1,32}$ ]]; then break; fi
    bad "节点名格式无效"
  done
  printf -v "$1" '%s' "$_v"
}

peer_set() { # 修改客户端字段，没有则在该段末尾插入（参数：名称 键 原始值）
  [ -f "$PEERS_CFG" ] || return 1
  # shellcheck disable=SC2016
  peer_rewrite -v name="$1" -v key="$2" -v val="$3" '
    function flush() { if (in_sec && !done) { print key " = " val; done=1 } }
    /^[ \t]*\[[^]]+\][ \t]*$/ {
      flush()
      cur=$0; sub(/^[ \t]*\[/, "", cur); sub(/\].*$/, "", cur)
      in_sec=(cur==name)
      print
      next
    }
    in_sec {
      l=$0; sub(/^[ \t]+/, "", l)
      if (!done && index(l, key)==1 && substr(l, length(key)+1) ~ /^[ \t]*=/) { print key " = " val; done=1; next }
    }
    { print }
    END { flush() }
  '
}

peer_del_key() { # 删除客户端字段（参数：名称 键）
  [ -f "$PEERS_CFG" ] || return 0
  # shellcheck disable=SC2016
  peer_rewrite -v name="$1" -v key="$2" '
    /^[ \t]*\[[^]]+\][ \t]*$/ {
      cur=$0; sub(/^[ \t]*\[/, "", cur); sub(/\].*$/, "", cur)
      print
      next
    }
    cur==name {
      l=$0; sub(/^[ \t]+/, "", l)
      if (index(l, key)==1 && substr(l, length(key)+1) ~ /^[ \t]*=/) next
    }
    { print }
  '
}

peer_del() { # 删除客户端（参数：名称）
  [ -f "$PEERS_CFG" ] || return 0
  # shellcheck disable=SC2016
  peer_rewrite -v name="$1" '
    /^[ \t]*\[[^]]+\][ \t]*$/ {
      cur=$0; sub(/^[ \t]*\[/, "", cur); sub(/\].*$/, "", cur)
      skip=(cur==name)
      if (!skip) print
      next
    }
    !skip { print }
  '
}

peer_rename() { # 客户端改名（参数：旧名 新名）
  [ -f "$PEERS_CFG" ] || return 1
  # shellcheck disable=SC2016
  peer_rewrite -v old="$1" -v new="$2" '
    /^[ \t]*\[[^]]+\][ \t]*$/ {
      cur=$0; sub(/^[ \t]*\[/, "", cur); sub(/\].*$/, "", cur)
      if (cur==old) { print "[" new "]"; next }
      print; next
    }
    { print }
  '
}

valid_ip_item() { # 校验单个地址（IP 或 CIDR）
  local x=$1 ip
  if [[ $x == */* ]]; then
    valid_cidr_any "$x"
    return
  fi
  ip=$x
  if [[ $ip == *:* ]]; then valid_ipv6 "$ip"; else valid_ipv4 "$ip"; fi
}

valid_ip_list() { # ip[,ip...] 或 none
  local x parts
  [ "$1" = none ] && return 0
  IFS=, read -ra parts <<<"$1"
  [ ${#parts[@]} -ge 1 ] || return 1
  for x in "${parts[@]}"; do valid_ip_item "$x" || return 1; done
}

next_free_ip() { # 下一个可分配的隧道地址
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

peers_snapshot() { # 修改名单前备份
  [ -f "$PEERS_CFG" ] && cp -p "$PEERS_CFG" "$PEERS_CFG.bak"
  return 0
}

peers_reload() { # 校验并热重载 peers（失败时恢复修改前名单）
  local out rc
  if [ ! -f "$TUN_CFG" ]; then
    inf "尚未配置 tun.toml，名单将在配置后生效"
    cfg_drop_bak "$PEERS_CFG"
    return 0
  fi
  if [ "$(tun_mode)" != server ]; then
    err "当前 tun.toml 不是服务端模式，peers 仅服务端使用"
    return 1
  fi
  if [ -z "$(cget "$TUN_CFG" peers '')" ]; then
    inf "tun.toml 未启用 peers，名单暂不生效"
    cfg_drop_bak "$PEERS_CFG"
    return 0
  fi
  if ! out=$(tun_check "$TUN_CFG"); then
    err "名单校验失败"
    printf '%s\n' "$out" | pipe_say
    peers_restore
    return 1
  fi
  if ! is_up tsubasa-tun; then
    inf "服务未运行，名单将在启动时生效"
    cfg_drop_bak "$PEERS_CFG"
    return 0
  fi
  tun_reload
  rc=$?
  case $rc in
    0)
      cfg_drop_bak "$PEERS_CFG"
      ok "服务已重新读取名单"
      return 0
      ;;
    1)
      err "新名单未生效（详见日志）"
      svc_log_tail tsubasa-tun | pipe_say
      peers_restore
      return 1
      ;;
    *)
      warn "服务在重载时退出，尝试重启"
      init_do restart tsubasa-tun
      if wait_up tsubasa-tun; then
        cfg_drop_bak "$PEERS_CFG"
        ok "服务已重启并读取名单"
        return 0
      fi
      err "服务启动失败"
      if [ -f "$PEERS_CFG.bak" ]; then
        mv -f "$PEERS_CFG.bak" "$PEERS_CFG"
        init_do restart tsubasa-tun
        wait_up tsubasa-tun || true
        warn "已恢复修改前的名单并重启"
      fi
      return 1
      ;;
  esac
}

show_peers() { # 打印客户端名单
  local n pw ips to ref first=1
  if [ ! -f "$PEERS_CFG" ] || [ -z "$(peers_names)" ]; then
    dim "名单为空（$PEERS_CFG）"
    return 0
  fi
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    pw=$(peer_get "$n" password || true)
    ips=$(peer_ips_text "$n")
    to=$(peer_get "$n" to || true)
    ref=$(peer_get "$n" refuse || true)
    if [ $first = 1 ]; then
      printf '%s' "$D"
      padw "名称" 16
      printf ' '
      padw "内网地址" 22
      printf ' '
      padw "转发到" 14
      printf ' %s%s\n' "密码" "$N"
      first=0
    fi
    padw "$n" 16
    printf ' '
    padw "${ips:-—}" 22
    printf ' '
    padw "${to:-—}" 14
    printf ' %s%s%s\n' "${pw:0:6}…" "${ref:+ ${Y}[拒:${ref}]${N}}" ""
    BUF+="$n ${ips:-$to}"$'\n'
  done < <(peers_names)
}

peer_edit_menu() { # 编辑客户端菜单（参数：名称）
  local name=$1 c pw ips to ref new
  while :; do
    screen "编辑客户端 · $name"
    pw=$(peer_get "$name" password || true)
    ips=$(peer_ips_text "$name")
    to=$(peer_get "$name" to || true)
    ref=$(peer_get "$name" refuse || true)
    kv "内网地址" "${ips:-—}"
    kv "转发目标" "${to:-—}"
    kv "拒用原因" "${ref:-—}"
    kv "密码" "${pw:0:6}…"
    item 1 "改密码"
    item 2 "改内网地址"
    item 3 "改转发目标"
    item 4 "改拒用原因"
    item 5 "改名"
    sel c
    case $c in
      1)
        ask_pw pw "新密码" "$pw"
        peers_snapshot
        peer_set "$name" password "$(tq "$pw")"
        peers_reload || pause
        ;;
      2)
        ask_peer_ips ips "内网地址（none=仅流代理）" "${ips:-none}"
        peers_snapshot
        peer_set "$name" ips "$(ip_array_val "$ips")"
        peers_reload || pause
        ;;
      3)
        ask_peer_to to "转发目标（节点名，留空保持，- 清除）" "$to"
        peers_snapshot
        if [ -n "$to" ]; then peer_set "$name" to "$(tq "$to")"; else peer_del_key "$name" to; fi
        peers_reload || pause
        ;;
      4)
        ask ref "拒用原因（留空保持，- 清除）" "$ref"
        [ "$ref" = "-" ] && ref=""
        peers_snapshot
        if [ -n "$ref" ]; then peer_set "$name" refuse "$(tq "$ref")"; else peer_del_key "$name" refuse; fi
        peers_reload || pause
        ;;
      5)
        ask_peer_name new "新名称（字母数字._-，留空保持）" "$name" "$name"
        if [ "$new" != "$name" ]; then
          peers_snapshot
          peer_rename "$name" "$new"
          if peers_reload; then
            ok "已重命名为 $new"
            name=$new
          fi
        fi
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

menu_peers() { # 客户端名单菜单
  local c n names arr pw ips to
  while :; do
    screen "客户端名单"
    show_peers
    item 1 "添加客户端"
    item 2 "编辑客户端"
    item 3 "删除客户端"
    item 4 "yamabiko 链接"
    item 5 "热重载"
    item 6 "经自组网节点的链接（-via-password）"
    sel c
    case $c in
      1)
        screen "添加客户端"
        ask_peer_name n "客户端名称（字母数字._-）" ""
        ask_pw pw "客户端密码" ""
        ask_peer_ips ips "内网地址（如 $(next_free_ip)；none=仅流代理）" "$(next_free_ip)"
        ask_peer_to to "转发目标（节点名，留空不用）" ""
        peers_snapshot
        [ -f "$PEERS_CFG" ] || {
          : >"$PEERS_CFG"
          chmod 600 "$PEERS_CFG"
        }
        peer_add "$n" "$pw" "$ips" "$to"
        ok "已添加客户端 $n"
        if [ -z "$(cget "$TUN_CFG" peers '')" ] && [ -f "$TUN_CFG" ] && [ "$(tun_mode)" = server ]; then
          if yn "在 tun.toml 中启用 peers 名单？" y; then
            cfg_backup_for "$TUN_CFG"
            toml_set "$TUN_CFG" peers "$(tq "$PEERS_CFG")"
            if ! peers_reload; then mv -f "$TUN_CFG.bak" "$TUN_CFG"; fi
            cfg_drop_bak "$TUN_CFG"
          else
            cfg_drop_bak "$PEERS_CFG"
          fi
        else
          peers_reload || pause
        fi
        ;;
      2)
        screen "编辑客户端"
        names=$(peers_names)
        [ -n "$names" ] || {
          inf "名单为空"
          continue
        }
        mapfile -t arr <<<"$names"
        choose c "选择客户端" "${arr[@]}" || continue
        peer_edit_menu "${arr[$((c - 1))]}"
        ;;
      3)
        screen "删除客户端"
        names=$(peers_names)
        [ -n "$names" ] || {
          inf "名单为空"
          continue
        }
        mapfile -t arr <<<"$names"
        choose c "选择客户端" "${arr[@]}" || continue
        n=${arr[$((c - 1))]}
        yn "确定删除客户端 $n？" n || continue
        peers_snapshot
        peer_del "$n"
        ok "已删除 $n"
        if [ -z "$(peers_names)" ] && [ -n "$(cget "$TUN_CFG" peers '')" ]; then
          warn "peers 名单已空：服务端要求至少一个客户端"
          if yn "关闭 peers（改用共享密码）？" n; then
            cfg_backup_for "$TUN_CFG"
            toml_del "$TUN_CFG" peers
            if apply_cfg tun-server 0 server; then
              cfg_drop_bak "$PEERS_CFG"
            elif [ -f "$PEERS_CFG.bak" ]; then
              mv -f "$PEERS_CFG.bak" "$PEERS_CFG"
            fi
          else
            cfg_restore "$PEERS_CFG"
            warn "已取消（名单不能为空；可先添加客户端或改用共享密码）"
          fi
        else
          peers_reload || pause
        fi
        ;;
      4)
        show_tun_links 1
        pause
        ;;
      5) peers_reload || pause ;;
      6)
        show_tun_links_via
        pause
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 自组网（mesh） ────────────────────────────────────────────────────────
valid_mesh_name() { [[ $1 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; } # 校验节点名

valid_mesh_rights() { # 校验 mesh 权限：own / server 或逗号分隔的 relay,exit,...
  case $1 in own | server) return 0 ;; esac
  [[ $1 =~ ^(relay|exit|open|leave|manage|admit)(,(relay|exit|open|leave|manage|admit))*$ ]]
}

mesh_host_name() { # 默认节点名：主机名小写，非字母数字转 -
  local h
  h=$(hostname 2>/dev/null | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g; s/^-*//; s/-*$//')
  h=${h:0:63}
  [ -n "$h" ] || h=server
  printf '%s' "$h"
}

mesh_dir() { # 当前自组网目录（tun.toml 的 mesh，默认 /etc/tsubasa/mesh）
  local d
  d=$(cget "$TUN_CFG" mesh '')
  printf '%s' "${d:-$DIR/mesh}"
}

mesh_run() { # 运行 tsubasa-tun mesh 子命令（参数：子命令 目录 [参数...]）
  local sub=$1 dir=$2 out rc
  shift 2
  if [ ! -x "$BIN_DIR/tsubasa-tun" ]; then
    err "未安装 tsubasa-tun（请先安装/更新内核）"
    return 1
  fi
  if out=$("$BIN_DIR/tsubasa-tun" mesh "$sub" "$dir" "$@" 2>&1); then
    [ -n "$out" ] && printf '%s\n' "$out" | pipe_say
    return 0
  fi
  rc=$?
  if [ -n "$out" ]; then printf '%s\n' "$out" | pipe_say; else err "tsubasa-tun mesh $sub 失败（退出码 $rc）"; fi
  return "$rc"
}

mesh_cfg_apply() { # 启用/停用 tun.toml 的自组网配置（参数：目录，空=停用）
  local dir=$1
  cfg_backup "$TUN_CFG"
  if [ -n "$dir" ]; then
    toml_set "$TUN_CFG" mesh "$(tq "$dir")"
  else
    toml_del "$TUN_CFG" mesh
    toml_del "$TUN_CFG" out
  fi
  chmod 600 "$TUN_CFG"
  apply_cfg tun-server 0 ""
}

menu_mesh() { # tun-server：自组网（mesh）管理
  local cfg dir c name can at key line machine newname newcan newat newkey newonly newbehind stay outval things args
  if [ ! -f "$TUN_CFG" ] || [ "$(tun_mode)" != server ]; then
    err "请先配置出口服务端"
    return 1
  fi
  cfg=$TUN_CFG
  while :; do
    dir=$(mesh_dir)
    screen "自组网（mesh）"
    kv "目录" "$dir"
    if [ -f "$dir/network" ]; then
      kv "网络状态" "已有网络"
    elif [ -d "$dir" ]; then
      kv "网络状态" "目录存在（尚未创建/加入）"
    else
      kv "网络状态" "未创建"
    fi
    kv "配置 mesh" "$(cget "$cfg" mesh '—')"
    kv "出口节点" "$(cget "$cfg" out '本机')"
    item 1 "查看网络（show）"
    item 2 "创建网络（new）"
    item 3 "生成邀请（invite）"
    item 4 "加入网络（join）"
    item 5 "共享资源（share）"
    item 6 "修改节点（change）"
    item 7 "移除节点（out）"
    item 8 "启用 / 停用配置"
    item 9 "设置出口节点（out）"
    sel c
    case $c in
      1)
        screen "自组网 · 查看网络"
        if [ -d "$dir" ]; then
          mesh_run show "$dir" || true
        else
          warn "目录不存在：$dir（先创建或加入网络）"
        fi
        pause
        ;;
      2)
        screen "自组网 · 创建网络"
        if [ -f "$dir/network" ]; then
          warn "该目录已有网络：$dir"
          inf "可用「生成邀请」添加机器，或换一个 mesh 目录"
          pause
          continue
        fi
        ask_valid name "本机节点名（小写字母/数字/-）" "$(mesh_host_name)" valid_mesh_name "格式无效：小写字母、数字和 -，1-63 位，首尾不能为 -"
        ask_valid can "本机权限（own / server / 逗号分隔的 relay,exit,...）" "server" valid_mesh_rights "权限无效：own、server 或 relay,exit,open,leave,manage,admit 组合"
        ask_opt at "本机可达地址（-at，host:port，多个逗号分隔）" "" valid_hostport_list "格式无效：host:port，多个逗号分隔" "留空=稍后在「修改节点」设置"
        if mesh_run new "$dir" "$name" -can "$can"; then
          if [ -n "$at" ] && mesh_run change "$dir" "$name" -at "$at"; then
            inf "已设置本机可达地址：$at"
          fi
          say ""
          warn "上面的网络密钥只显示这一次，请立即保存；谁持有它，谁就拥有这个网络"
          if [ -z "$(cget "$cfg" mesh '')" ] && yn "在 tun.toml 中启用自组网（mesh = \"$dir\"）并应用？" y; then
            mesh_cfg_apply "$dir" || true
          fi
        fi
        pause
        ;;
      3)
        screen "自组网 · 生成邀请"
        if [ ! -d "$dir" ]; then
          warn "目录不存在：$dir（先创建或加入网络）"
          pause
          continue
        fi
        ask_valid can "邀请权限（server / own / 逗号分隔的 relay,exit,...）" "server" valid_mesh_rights "权限无效：own、server 或 relay,exit,open,leave,manage,admit 组合"
        ask_opt at "新机器可达地址（-at，host:port；本机主动呼叫时填）" "" valid_hostport_list "格式无效：host:port，多个逗号分隔" "留空不填（与 -key 互斥）"
        ask_opt key "网络密钥（-key，完整 tsubasa-owner: 行）" "" valid_nospace "不能包含空白" "留空不用（与 -at 互斥）"
        if [ -n "$key" ] && [ -n "$at" ]; then
          err "-key 与 -at 不能同时使用：网络密钥签发的邀请由新机器主动呼叫"
          pause
          continue
        fi
        args=(invite "$dir" -can "$can")
        [ -n "$at" ] && args+=(-at "$at")
        [ -n "$key" ] && args+=(-key "$key")
        if mesh_run "${args[@]}"; then
          say ""
          inf "把上面的 tsubasa-join: 行粘贴到 yamabiko 的 Machines → Join，或在本菜单「加入网络」中使用"
        fi
        pause
        ;;
      4)
        screen "自组网 · 加入网络"
        if [ -f "$dir/network" ]; then
          warn "目录已有网络：$dir"
          yn "仍要覆盖加入？" n || {
            pause
            continue
          }
        fi
        while :; do
          ask line "邀请行（tsubasa-join:…）" ""
          if [ -n "$line" ] && valid_nospace "$line"; then break; fi
          bad "邀请行不能为空且不能包含空白"
        done
        ask_opt name "本机节点名（-name）" "" valid_mesh_name "格式无效：小写字母、数字和 -，1-63 位" "留空=主机名 $(mesh_host_name)"
        args=(join "$dir" "$line")
        [ -n "$name" ] && args+=(-name "$name")
        if mesh_run "${args[@]}"; then
          ok "已加入自组网"
          if [ -z "$(cget "$cfg" mesh '')" ] && yn "在 tun.toml 中启用自组网（mesh = \"$dir\"）并应用？" y; then
            mesh_cfg_apply "$dir" || true
          fi
        fi
        pause
        ;;
      5)
        screen "自组网 · 共享资源"
        if [ ! -d "$dir" ]; then
          warn "目录不存在：$dir"
          pause
          continue
        fi
        ask_valid things "共享内容（MACHINE:PORT / MACHINE:udp:PORT / MACHINE:ADDRESS:PORT / MACHINE:*）" "" valid_nospace "不能包含空白"
        ask_opt key "网络密钥（-key，留空不用）" "" valid_nospace "不能包含空白" "留空不用"
        args=(share "$dir" "$things")
        [ -n "$key" ] && args+=(-key "$key")
        if mesh_run "${args[@]}"; then
          inf "把上面的行发给对方，在 yamabiko 的 Receive 中粘贴"
        fi
        pause
        ;;
      6)
        screen "自组网 · 修改节点"
        if [ ! -d "$dir" ]; then
          warn "目录不存在：$dir"
          pause
          continue
        fi
        ask_valid machine "节点名或 ID" "" valid_nospace "不能包含空白"
        ask_opt newname "新名称（-name）" "" valid_mesh_name "格式无效：小写字母、数字和 -，1-63 位" "留空不变"
        ask_opt newcan "权限（-can）" "" valid_mesh_rights "权限无效：own、server 或 relay,exit,open,leave,manage,admit 组合" "留空不变"
        ask_opt newonly "可共享内容（-only，MACHINE:PORT,…）" "" valid_nospace "不能包含空白" "留空不变"
        ask_opt newbehind "身后网段（-behind，CIDR,…）" "" valid_routes "格式无效：CIDR，逗号分隔" "留空不变"
        ask_opt newat "可达地址（-at，host:port，多个逗号分隔）" "" valid_hostport_list "格式无效：host:port，多个逗号分隔" "留空不变"
        ask_opt newkey "网络密钥（-key，留空不用）" "" valid_nospace "不能包含空白" "留空不用"
        args=(change "$dir" "$machine")
        [ -n "$newname" ] && args+=(-name "$newname")
        [ -n "$newcan" ] && args+=(-can "$newcan")
        [ -n "$newonly" ] && args+=(-only "$newonly")
        [ -n "$newbehind" ] && args+=(-behind "$newbehind")
        [ -n "$newat" ] && args+=(-at "$newat")
        [ -n "$newkey" ] && args+=(-key "$newkey")
        if [ ${#args[@]} -le 3 ]; then
          inf "未填写要修改的字段"
        else
          mesh_run "${args[@]}" || true
        fi
        pause
        ;;
      7)
        screen "自组网 · 移除节点"
        if [ ! -d "$dir" ]; then
          warn "目录不存在：$dir"
          pause
          continue
        fi
        ask_valid machine "要移除的节点名或 ID" "" valid_nospace "不能包含空白"
        ask_opt stay "保留的随行节点（-stay，节点名/ID，逗号分隔）" "" valid_nospace "不能包含空白" "留空不保留"
        ask_opt key "网络密钥（-key，留空不用）" "" valid_nospace "不能包含空白" "留空不用"
        yn "确定移除节点 $machine？" n || {
          pause
          continue
        }
        args=(out "$dir" "$machine")
        [ -n "$stay" ] && args+=(-stay "$stay")
        [ -n "$key" ] && args+=(-key "$key")
        mesh_run "${args[@]}" || true
        pause
        ;;
      8)
        screen "自组网 · 启用 / 停用配置"
        if [ -n "$(cget "$cfg" mesh '')" ]; then
          kv "当前 mesh" "$(cget "$cfg" mesh '')"
          if yn "停用 tun.toml 中的 mesh（保留 $dir 数据）？" n; then
            mesh_cfg_apply "" || true
          fi
        else
          if [ ! -d "$dir" ]; then
            warn "目录不存在：$dir（先创建或加入网络）"
          elif yn "启用 mesh = \"$dir\" 并应用？" y; then
            mesh_cfg_apply "$dir" || true
          fi
        fi
        pause
        ;;
      9)
        screen "自组网 · 设置出口节点"
        if [ -z "$(cget "$cfg" mesh '')" ]; then
          warn "尚未在 tun.toml 中启用 mesh"
          pause
          continue
        fi
        ask_opt outval "出口节点（-out，NAME 或 BY>NAME）" "$(cget "$cfg" out '')" valid_nospace "不能包含空白" "留空=本机，输入 - 清除"
        if [ "$outval" = "$(cget "$cfg" out '')" ]; then
          inf "未修改"
        else
          cfg_backup "$cfg"
          if [ -n "$outval" ]; then toml_set "$cfg" out "$(tq "$outval")"; else toml_del "$cfg" out; fi
          chmod 600 "$cfg"
          apply_cfg tun-server 0 "" || true
        fi
        pause
        ;;
      0) return 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── yamabiko 链接 ─────────────────────────────────────────────────────────
ensure_host_port() { # host port：补上端口（已有端口保留，IPv6 自动加括号）
  local h=$1 p=$2
  case $h in
    \[*\]:[0-9]*) printf '%s' "$h" ;;
    \[*\]) printf '%s:%s' "$h" "$p" ;;
    *:*:*) printf '[%s]:%s' "$h" "$p" ;;
    *:[0-9]*) printf '%s' "$h" ;;
    *) printf '%s:%s' "$h" "$p" ;;
  esac
}

show_tun_links() { # 显示 yamabiko 链接（参数：1=用 -peers 逐客户端生成）
  local host out out6 srv extra=() listen ports firstport ip4host=0 pf=''
  [ -f "$TUN_CFG" ] || {
    err "尚未配置 tun.toml"
    return 1
  }
  if [ "$(tun_mode)" != server ]; then
    err "当前 tun.toml 不是服务端模式"
    return 1
  fi
  listen=$(cget "$TUN_CFG" listen ':15300')
  ports=${listen##*:}
  firstport=${ports%%,*}
  firstport=${firstport%%-*}
  get_ip
  if [ -n "$IP4" ]; then srv=$IP4; elif [ -n "$IP6" ]; then srv="[$IP6]"; else srv=example.com; fi
  if [[ $ports == *,* ]]; then
    srv="${srv}:${firstport}"
    ask host "服务端地址（域名或 IP:端口）" "$srv"
  else
    ask host "服务端地址（域名或 IP）" "$srv"
  fi
  [ -n "$host" ] || return 1
  if [ -n "$IP4" ]; then
    if [ "$host" = "$IP4" ] || { [[ $ports == *,* ]] && [ "$host" = "$IP4:$firstport" ]; }; then ip4host=1; fi
  fi
  if [[ $ports == *,* ]]; then host=$(ensure_host_port "$host" "$firstport"); fi
  if [ "${1:-0}" = 1 ]; then
    pf=$(cget "$TUN_CFG" peers "$PEERS_CFG")
    [ -f "$pf" ] && extra=(-peers "$pf")
  fi
  if ! out=$("$BIN_DIR/tsubasa-tun" -config "$TUN_CFG" "${extra[@]}" -link "$host" 2>&1); then
    err "生成链接失败"
    printf '%s\n' "$out" | pipe_say
    return 1
  fi
  rule
  printf '%s\n' "$out" | pipe_say
  if [ "${1:-0}" = 0 ] && [ $ip4host = 1 ] && [ -n "$IP6" ]; then
    local h6=$IP6
    [[ $ports == *,* ]] && h6=$(ensure_host_port "$IP6" "$firstport")
    if out6=$("$BIN_DIR/tsubasa-tun" -config "$TUN_CFG" -link "$h6" 2>&1); then
      say "${D}IPv6 备用链接：${N}"
      printf '%s\n' "$out6" | pipe_say
    fi
  fi
  rule
  if [ "${1:-0}" = 1 ]; then
    if [ -n "$pf" ] && [ -f "$pf" ] && grep -q '^[[:space:]]*to[[:space:]]*=' "$pf"; then
      say "${D}名单中有 to = 节点 的客户端：请在该节点用「客户端名单 → 经自组网节点的链接」生成${N}"
    fi
    return 0
  fi
  if [ -n "$(cget "$TUN_CFG" peers '')" ]; then
    say "${D}已启用 peers 名单：每个客户端用自己的密码（上面逐条对应），无共享密码${N}"
    return 0
  fi
  tun_show_yamabiko "$host"
}

show_tun_links_via() { # 在出口节点（far）生成经另一台节点（near）的客户端链接
  local host pw out pf
  [ -f "$TUN_CFG" ] || {
    err "尚未配置 tun.toml"
    return 1
  }
  if [ "$(tun_mode)" != server ]; then
    err "当前 tun.toml 不是服务端模式"
    return 1
  fi
  pf=$(cget "$TUN_CFG" peers "$PEERS_CFG")
  [ -f "$pf" ] || {
    err "尚无客户端名单（$pf）"
    return 1
  }
  get_ip
  say "${D}用于：客户端先连另一台节点 near，再由 near 中继到本机；请在 far 上运行${N}"
  ask host "客户端可达的 near 地址（host:port）" "${IP4:-${IP6:-example.com}}"
  [ -n "$host" ] || return 1
  while :; do
    ask pw "near 上该客户端的密码（-via-password）" ""
    [ -n "$pw" ] && break
    bad "密码不能为空"
  done
  if ! out=$("$BIN_DIR/tsubasa-tun" -config "$TUN_CFG" -peers "$pf" -link "$host" -via-password "$pw" 2>&1); then
    err "生成链接失败"
    printf '%s\n' "$out" | pipe_say
    return 1
  fi
  rule
  printf '%s\n' "$out" | pipe_say
  rule
  say "${D}把链接发给对应客户端；客户端会先连 near，再由 near 中继到本机${N}"
}

client_addr_of() { # 由服务端 tun-addr 推导客户端地址（IPv4 末位 +1，IPv6 末组 +1）
  local a=$1 out='' item ip pre last
  local IFS=,
  for item in $a; do
    case $item in
      *.*)
        ip=${item%/*}
        pre=${item#*/}
        last=${ip##*.}
        if [[ $last =~ ^[0-9]+$ ]] && [ "$last" -lt 254 ]; then
          out+="${out:+,}${ip%.*}.$((last + 1))/$pre"
        fi
        ;;
      *:*)
        ip=${item%/*}
        pre=${item#*/}
        last=${ip##*:}
        if [[ $last =~ ^[0-9a-fA-F]+$ ]] && [ $((16#$last)) -lt 65535 ]; then
          out+="${out:+,}${ip%:*}:$(printf '%x' $((16#$last + 1)))/$pre"
        fi
        ;;
    esac
  done
  printf '%s' "$out"
}

tun_show_yamabiko() { # host：输出 yamabiko.toml 参考配置
  local host=$1 pw transport paths look lookname obfs fec v6=0 listen ports firstport ctun exits portlist nports
  pw=$(cget "$TUN_CFG" password '')
  [ -n "$pw" ] || return 0
  listen=$(cget "$TUN_CFG" listen ':15300')
  ports=${listen##*:}
  firstport=${ports%%,*}
  firstport=${firstport%%-*}
  exits=$(ensure_host_port "$host" "$firstport")
  transport=$(cget "$TUN_CFG" transport udp)
  [ "$transport" = auto ] && transport=faketcp-auto
  paths=4 # 服务端 tun.toml 无该键，这里给 yamabiko 客户端的建议值
  look=$(cget "$TUN_CFG" look '')
  lookname=$(cget "$TUN_CFG" look-name '')
  obfs=$(cbool "$TUN_CFG" obfs false)
  fec=$(cbool "$TUN_CFG" fec false)
  case $(cget "$TUN_CFG" tun-addr '') in *:*) v6=1 ;; esac
  ctun=$(client_addr_of "$(cget "$TUN_CFG" tun-addr '10.9.0.1/24')")
  [ -n "$ctun" ] || ctun="10.9.0.2/24"
  say ""
  say "${D}── yamabiko.toml 参考（手动配置 yamabiko 客户端时用）──${N}"
  printf 'password = "%s"\n' "$pw" | pipe_say
  printf 'exits = ["vps=%s"]\n' "$exits" | pipe_say
  nports=$(listen_ports "$listen" | wc -l | tr -d ' ')
  if [ "${nports:-0}" -gt 1 ]; then
    portlist=$(listen_ports "$listen" | awk 'NR>1{printf ", "} {printf "%s", $0}')
    [ -n "$portlist" ] && printf 'server-ports = [%s]\n' "$portlist" | pipe_say
  fi
  printf 'tun-addr = "%s"\n' "$ctun" | pipe_say
  printf 'transport = "%s"\n' "$transport" | pipe_say
  printf 'paths = %s\n' "$paths" | pipe_say
  if [ -n "$look" ]; then
    printf 'look = "%s"\n' "$look" | pipe_say
    [ -n "$lookname" ] && printf 'look-name = "%s"\n' "$lookname" | pipe_say
  elif [ "$obfs" = 1 ]; then
    printf '[obfs]\nenabled = true\n' | pipe_say
  fi
  [ "$fec" = 1 ] && printf '[fec]\nenabled = true\n' | pipe_say
  [ "$v6" = 1 ] && printf '[route]\nipv6 = "tunnel"\n' | pipe_say
  say "${D}提示：tun-addr 已按服务端网段推导为客户端地址（$ctun）${N}"
}

# ── 查看 / 编辑配置 ───────────────────────────────────────────────────────
show_cfg() { # 显示配置（参数：文件）
  [ -f "$1" ] || {
    err "尚未配置"
    return 1
  }
  rule
  sed -E 's/^([[:space:]]*(password|up-password|via-password|carry-password)[[:space:]]*=[[:space:]]*").*/\1••••••"/' "$1" | pipe_say
  rule
}

edit_role_cfg() { # 用编辑器修改配置（参数：角色）
  local role=$1 f ed oldmode
  f=$(role_cfg "$role")
  [ -f "$f" ] || {
    err "尚未配置"
    return 1
  }
  ed=${EDITOR:-}
  if [ -z "$ed" ] || ! command -v "$ed" >/dev/null 2>&1; then
    for ed in nano vim vi; do
      command -v "$ed" >/dev/null 2>&1 && break
    done
  fi
  command -v "$ed" >/dev/null 2>&1 || {
    err "找不到编辑器（nano / vim / vi）"
    return 1
  }
  oldmode=$(tun_mode)
  cp -p "$f" "$f.bak"
  if ! "$ed" "$f"; then
    warn "已取消编辑，未应用修改"
    mv -f "$f.bak" "$f"
    chmod 600 "$f"
    return 1
  fi
  chmod 600 "$f"
  if cmp -s "$f" "$f.bak"; then
    cfg_drop_bak "$f"
    inf "未修改配置"
    return 0
  fi
  apply_cfg "$role" 0 "$oldmode"
}

# ── 逐项配置编辑 ──────────────────────────────────────────────────────────
ask_choice() { # 选择或输入（参数：变量 提示 当前值 选项…）
  local _v=$1 _p=$2 _cur=$3 _i _c=0 _opts=()
  shift 3
  _opts=("$@")
  for _i in "${!_opts[@]}"; do
    if [ "${_opts[$_i]}" = "$_cur" ]; then
      _c=$((_i + 1))
      break
    fi
  done
  if choose _c "$_p" "${_opts[@]}"; then
    printf -v "$_v" '%s' "${_opts[$((_c - 1))]}"
  else
    printf -v "$_v" '%s' "$_cur"
  fi
}

ask_obfs_prefix() { # obfs 前缀输入（参数：变量 提示 当前值）
  local _cur=${3:-} _c=1
  [ "$_cur" = none ] && _c=2
  [ "$_cur" = tls ] && _c=3
  if choose _c "$2" "自动（按传输方式决定）" "none" "tls"; then
    case $_c in
      1) printf -v "$1" '%s' "" ;;
      2) printf -v "$1" '%s' none ;;
      3) printf -v "$1" '%s' tls ;;
    esac
  else
    printf -v "$1" '%s' "$_cur"
  fi
}

ask_up_transport() { # 上游传输方式选择（参数：变量 提示 当前值）
  local _cur=${3:-} _c=1
  case $_cur in
    udp) _c=2 ;;
    faketcp) _c=3 ;;
    auto) _c=4 ;;
  esac
  if choose _c "$2" "跟随 -transport（默认）" "udp" "faketcp" "auto"; then
    case $_c in
      1) printf -v "$1" '%s' "" ;;
      2) printf -v "$1" '%s' udp ;;
      3) printf -v "$1" '%s' faketcp ;;
      4) printf -v "$1" '%s' auto ;;
    esac
  else
    printf -v "$1" '%s' "$_cur"
  fi
}

field_display() { # role key kind default → 当前值（格式化）
  local role=$1 key=$2 kind=$3 def=$4 v raw
  raw=$(toml_get "$(role_cfg "$role")" "$key" 2>/dev/null) || raw=""
  v=$raw
  if [ -z "$v" ]; then
    case $kind in
      bool) [ "$def" = true ] && v=true || v=false ;;
      peers | routes) v="" ;;
      *) v=$def ;;
    esac
  fi
  case $kind in
    bool) [ "$v" = true ] && printf '开启' || printf '关闭' ;;
    pw | opt_pw)
      if [ -n "$v" ]; then printf '%s…' "${v:0:6}"; else printf '—'; fi
      ;;
    peers)
      if [ -n "$(cget "$(role_cfg "$role")" peers '')" ]; then printf '已启用'; else printf '未启用'; fi
      ;;
    routes)
      if [ -n "$raw" ]; then printf '%s' "$raw"; else printf '—'; fi
      ;;
    *)
      if [ -n "$v" ]; then printf '%s' "$v"; else printf '—'; fi
      ;;
  esac
}

role_cats() { # role → 配置分类
  case $1 in
    tun-server) printf '%s\n' "基础设置" "传输与伪装" "纠错与性能" "服务端选项" "传输调优" ;;
    *) printf '%s\n' "基础设置" "传输与伪装" "纠错与性能" "传输调优" ;;
  esac
}

# ── 参数表公共块（role_specs 拼接用） ─────────────────────────────────────
sp_fec() { # 参数块：FEC / 速率控制
  cat <<'EOF'
fec|前向纠错（-fec）|bool|false
fec-gen|FEC 每组源包数（-fec-gen）|int:2:256|16
fec-min|FEC 每组最少修复包（-fec-min）|int:0:64|0
fec-target|FEC 残余丢包目标（-fec-target）|float:0:1|0.001
harq|FEC HARQ 重传（-harq）|bool|true
cc|速率控制（-cc，实验性）|bool|false
EOF
}

sp_mwp() { # mtu / window / policy
  cat <<'EOF'
mtu|线上 UDP 负载上限（-mtu）|int:576:65535|1452
window|丢包尺寸窗口（-window）|window|auto
policy|窗口规避策略（-policy）|policy|auto
EOF
}

sp_reorder() { # reorder / reorder-hold / reorder-depth
  cat <<'EOF'
reorder|接收重排（-reorder）|bool|true
reorder-hold|重排等待（-reorder-hold）|duration|0
reorder-depth|重排深度（-reorder-depth）|int:0:4096|0
EOF
}

sp_hop() { # hop / keepalive / renew-flows
  cat <<'EOF'
hop|会话轮换间隔（-hop）|duration|0
keepalive|保活间隔（-keepalive）|duration|15s
renew-flows|连接被切断后自动续用（-renew-flows）|bool|true
EOF
}

sp_cal() { # calibrate / pmtu
  cat <<'EOF'
calibrate|自校准（-calibrate）|bool|true
pmtu|路径 MTU 发现（-pmtu）|bool|true
EOF
}

sp_transport() { echo 'transport|传输方式（-transport）|transport|udp'; } # 参数块：传输方式

sp_obfs() { # 客户端：obfs / look / look-name / obfs-prefix / knock
  cat <<'EOF'
obfs|混淆（-obfs）|bool|false
look|线路外观（-look）|look|
look-name|外观域名（-look-name，逗号分隔可多个）|domain_opt|
obfs-prefix|混淆前缀（-obfs-prefix）|obfs-prefix|
knock|服务端代发连接（-knock，look 时有效）|bool|true
EOF
}

sp_knock() { echo 'knock|服务端代发连接（-knock，look 时有效）|bool|true'; } # 参数块：服务端代发连接

sp_v() { echo 'v|详细日志（-v）|bool|false'; } # 参数块：详细日志

role_specs() { # 参数表：角色 分类 → key|label|kind|default
  case "$1/$2" in
    "tun-server/基础设置")
      cat <<'EOF'
listen|监听地址:端口（可范围或逗号列表）|listen|:15300
tun-addr|隧道网段|tunaddr|10.9.0.1/24
gateway|网关模式（-gateway）|bool|false
streams|流模式（-streams）|bool|false
multi|多客户端（-multi）|bool|false
password|共享密码（-password）|pw|
EOF
      ;;
    "tun-server/传输与伪装")
      sp_transport
      cat <<'EOF'
look|线路外观（-look，-link 展示给客户端）|look|
look-site|伪装站点 host:port（-look-site）|opt_hostport|
obfs-prefix|混淆前缀（-obfs-prefix）|obfs-prefix|
firewall|自动管理本机防火墙（-firewall）|bool|true
EOF
      sp_knock
      ;;
    "tun-server/纠错与性能")
      sp_fec
      cat <<'EOF'
autotune|混淆前缀自动调优（-autotune）|duration|0
report|路径评分报告间隔（-report）|duration|0
max-rate|端口限速（-max-rate，如 100M）|rate|
conn-window|流窗口（-conn-window，如 64M）|opt|
idle|会话空闲超时（-idle）|duration|2m
EOF
      ;;
    "tun-server/服务端选项")
      cat <<'EOF'
client-to-client|客户端互通（-client-to-client）|bool|false
peers|客户端名单 peers.toml|peers|
tail-repair|流尾修复（-tail-repair）|bool|true
control|控制接口（-control，unix:路径 / 127.0.0.1:端口）|opt|
carry-listen|中继链接收监听（-carry-listen）|opt_listen|
carry-password|中继链密码（-carry-password，不能与共享密码相同）|opt_pw|
mesh|自组网目录（-mesh，可在「自组网」菜单管理）|opt|
out|自组网出口节点（-out，NAME 或 BY>NAME，需配合 -mesh）|opt|
EOF
      ;;
    "tun-server/传输调优")
      sp_mwp
      sp_reorder
      sp_v
      ;;
    "tun-client/基础设置")
      cat <<'EOF'
server|服务端地址（-server，逗号分隔可故障切换）|opt_hostportlist|
server-ports|服务器端口列表（-server-ports，如 443,8443）|ports_opt|
via|中继链首跳（-via，逗号分隔；与 -server 互斥）|opt_hostportlist|
via-password|中继链密码（-via-password）|opt_pw|
tun-addr|本机隧道地址（-tun-addr）|tunaddr|10.9.0.2/24
routes|经隧道转发的网段（-routes）|routes|0.0.0.0/0
tun|TUN 网卡名（-tun）|ifname|tsub0
tun-mtu|TUN MTU（-tun-mtu）|int:576:65000|1380
password|连接密码（-password）|pw|
EOF
      ;;
    "tun-client/传输与伪装")
      sp_transport
      sp_obfs
      ;;
    "tun-client/纠错与性能")
      sp_fec
      cat <<'EOF'
autotune|混淆前缀自动调优（-autotune）|duration|0
report|路径评分报告间隔（-report）|duration|0
paths|路径数（-paths）|int:1:64|1
EOF
      ;;
    "tun-client/传输调优")
      sp_mwp
      sp_reorder
      sp_hop
      sp_cal
      cat <<'EOF'
metrics|指标监听地址（-metrics，如 127.0.0.1:9300）|opt_hostport|
EOF
      sp_v
      ;;
    "server/基础设置")
      cat <<'EOF'
listen|监听地址:端口|listen|:15300
upstream|上游 UDP 地址（-upstream）|hostport|127.0.0.1:51820
password|共享密码（-password）|pw|
EOF
      ;;
    "server/传输与伪装")
      sp_transport
      cat <<'EOF'
look-site|伪装站点 host:port（-look-site）|opt_hostport|
obfs|混淆（-obfs）|bool|false
obfs-prefix|混淆前缀（-obfs-prefix）|obfs-prefix|
firewall|自动管理本机防火墙（-firewall）|bool|true
EOF
      sp_knock
      ;;
    "server/纠错与性能")
      sp_fec
      sp_mwp
      cat <<'EOF'
workers|接收线程数（-workers）|int:1:64|1
idle|会话空闲超时（-idle）|duration|2m
EOF
      ;;
    "server/传输调优")
      sp_reorder
      sp_v
      ;;
    "client/基础设置")
      cat <<'EOF'
listen|本地监听地址|listen|127.0.0.1:15301
server|服务端地址（-server，逗号分隔）|hostportlist|
password|共享密码（-password）|pw|
EOF
      ;;
    "client/传输与伪装")
      sp_transport
      sp_obfs
      ;;
    "client/纠错与性能")
      sp_fec
      cat <<'EOF'
paths|路径数（-paths）|int:1:64|1
EOF
      ;;
    "client/传输调优")
      sp_mwp
      cat <<'EOF'
autotune|混淆前缀自动调优（-autotune）|duration|0
report|路径评分报告间隔（-report）|duration|0
EOF
      sp_hop
      sp_reorder
      sp_cal
      cat <<'EOF'
metrics|指标监听地址（-metrics，如 127.0.0.1:9300）|opt_hostport|
EOF
      sp_v
      ;;
    "middle/基础设置")
      cat <<'EOF'
listen|下游监听地址:端口|listen|:15300
next|下一跳地址（-next，逗号分隔）|hostportlist|
password|下游密码（-password）|pw|
up-password|上游密码（-up-password，留空同下游）|opt_pw|
EOF
      ;;
    "middle/传输与伪装")
      cat <<'EOF'
transport|下游传输方式（-transport）|transport|udp
up-transport|上游传输方式（-up-transport）|up-transport|
obfs|到下一跳的混淆（-obfs）|bool|false
look|到下一跳的线路外观（-look）|look|
look-name|外观域名（-look-name，逗号分隔可多个）|domain_opt|
look-site|伪装站点 host:port（-look-site）|opt_hostport|
obfs-prefix|混淆前缀（-obfs-prefix）|obfs-prefix|
firewall|自动管理本机防火墙（-firewall）|bool|true
EOF
      sp_knock
      ;;
    "middle/纠错与性能")
      sp_fec
      cat <<'EOF'
paths|到下一跳的路径数（-paths）|int:1:64|1
workers|下游接收线程数（-workers）|int:1:64|1
idle|会话空闲超时（-idle）|duration|2m
EOF
      ;;
    "middle/传输调优")
      sp_mwp
      sp_hop
      sp_reorder
      sp_cal
      sp_v
      ;;
    *)
      return 1
      ;;
  esac
}

feat_text() { # cfg key name：开关项显示为「name」或「无 name」
  if [ "$(cbool "$1" "$2" false)" = 1 ]; then printf '%s' "$3"; else printf '无 %s' "$3"; fi
}

role_summary() { # role：一行配置摘要
  local role=$1 cfg from to
  cfg=$(role_cfg "$role")
  case $role in
    tun-server)
      local mode="共享密码" mesh=''
      [ -n "$(cget "$cfg" peers '')" ] && mode="peers 名单"
      [ -n "$(cget "$cfg" mesh '')" ] && mesh=" ${D}· mesh${N} $(cget "$cfg" mesh '')"
      [ -n "$(cget "$cfg" out '')" ] && mesh+=" ${D}· out${N} $(cget "$cfg" out '')"
      say "${D}监听${N} $(cget "$cfg" listen ':15300') ${D}· 网段${N} $(cget "$cfg" tun-addr '10.9.0.1/24') ${D}· 传输${N} $(cget "$cfg" transport udp) ${D}·${N} $(feat_text "$cfg" streams streams) ${D}·${N} $mode$mesh"
      ;;
    tun-client)
      to="server $(cget "$cfg" server '')"
      [ -n "$(cget "$cfg" via '')" ] && to="via $(cget "$cfg" via '')"
      say "${D}${to}${N} ${D}· 网段${N} $(cget "$cfg" tun-addr '') ${D}· 路由${N} $(cget "$cfg" routes '—') ${D}· 传输${N} $(cget "$cfg" transport udp)"
      ;;
    server | client | middle)
      case $role in
        server) from="监听 $(cget "$cfg" listen ':15300')" to="上游 $(cget "$cfg" upstream '')" ;;
        client) from="监听 $(cget "$cfg" listen '')" to="服务端 $(cget "$cfg" server '')" ;;
        middle) from="监听 $(cget "$cfg" listen '')" to="下一跳 $(cget "$cfg" next '')" ;;
      esac
      say "${D}${from} → ${to}${N} ${D}· 传输${N} $(cget "$cfg" transport udp) ${D}·${N} $(feat_text "$cfg" fec fec)"
      ;;
  esac
}

role_normalize() { # role：修正互斥字段
  local role=$1 cfg
  cfg=$(role_cfg "$role")
  case $role in
    tun-server)
      if [ -n "$(cget "$cfg" peers '')" ] && [ -z "$(peers_names)" ]; then
        warn "peers 名单为空，已停用 peers"
        toml_del "$cfg" peers
      fi
      if [ -z "$(cget "$cfg" mesh '')" ] && [ -n "$(cget "$cfg" out '')" ]; then
        warn "未配置 mesh，已清除 out"
        toml_del "$cfg" out
      fi
      ;;
    tun-client)
      [ -n "$(cget "$cfg" via '')" ] && toml_del "$cfg" server
      ;;
  esac
  case $role in
    tun-client | client | middle)
      if [ "$(cget "$cfg" look '')" = quic ]; then
        if [ "$(cbool "$cfg" obfs false)" = 1 ]; then toml_set "$cfg" obfs false; fi
      else
        if [ -n "$(cget "$cfg" look-name '')" ]; then
          warn "未启用 look=quic，已清除 look-name"
          toml_del "$cfg" look-name
        fi
      fi
      ;;
  esac
  return 0
}

apply_edit() { # role：逐项修改后校验并应用
  apply_cfg "$1" 0 "$(tun_mode)"
}

field_edit() { # 修改单个参数（参数：角色 键 名称 类型 默认值）
  local role=$1 key=$2 label=$3 kind=$4 def=$5 cfg cur new mn mx
  cfg=$(role_cfg "$role")
  cur=$(toml_get "$cfg" "$key" 2>/dev/null || true)
  [ -n "$cur" ] || cur=$def
  if [ "$kind" = peers ]; then
    if [ -n "$(cget "$cfg" peers '')" ]; then
      yn "停用客户端名单（改用共享密码）？" n || return 0
      cfg_backup "$cfg"
      toml_del "$cfg" peers
    else
      if [ -z "$(peers_names)" ]; then
        err "名单为空，请先在「客户端名单」中添加客户端"
        return 0
      fi
      yn "启用客户端名单？" y || return 0
      cfg_backup "$cfg"
      toml_set "$cfg" peers "$(tq "$PEERS_CFG")"
    fi
  else
    cfg_backup "$cfg"
    case $kind in
      bool)
        local d=n
        [ "$cur" = true ] && d=y
        if yn "启用「$label」？" "$d"; then toml_set "$cfg" "$key" true; else toml_set "$cfg" "$key" false; fi
        ;;
      int:*)
        IFS=: read -r _ mn mx <<<"$kind"
        ask_int new "$label" "${cur:-$def}" "$mn" "$mx"
        toml_set "$cfg" "$key" "$new"
        ;;
      float:*)
        IFS=: read -r _ mn mx <<<"$kind"
        ask_float new "$label${D}（$mn ~ $mx）${N}" "${cur:-$def}" "$mn" "$mx"
        toml_set "$cfg" "$key" "$new"
        ;;
      transport)
        ask_transport new "$label" "${cur:-udp}"
        set_str "$cfg" "$key" "$new"
        ;;
      look)
        ask_look new "$label" "$cur"
        set_str "$cfg" "$key" "$new"
        ;;
      pw)
        ask_pw new "$label" "$cur"
        set_str "$cfg" "$key" "$new"
        ;;
      opt_pw)
        ask_pw new "$label" "$cur" 1
        set_str "$cfg" "$key" "$new"
        ;;
      listen)
        ask_listen new "$label" "${cur:-$def}"
        set_str "$cfg" "$key" "$new"
        ;;
      opt_listen)
        ask_opt new "$label" "$cur" valid_listen "格式无效，例如 :15300、:15300-15307 或 :443,8443" "留空=不启用，输入 - 清除"
        set_str "$cfg" "$key" "$new"
        ;;
      hostport)
        ask_hostport new "$label" "${cur:-$def}"
        set_str "$cfg" "$key" "$new"
        ;;
      hostportlist)
        ask_hostport new "$label" "${cur:-$def}" 1
        set_str "$cfg" "$key" "$new"
        ;;
      opt_hostportlist)
        ask_opt new "$label" "$cur" valid_hostport_list "格式无效：host:port，多个逗号分隔" "留空=不启用，输入 - 清除"
        set_str "$cfg" "$key" "$new"
        ;;
      opt_hostport)
        ask_opt new "$label" "$cur" valid_hostport_one "格式无效，例如 www.example.org:443" "留空=不启用，输入 - 清除"
        set_str "$cfg" "$key" "$new"
        ;;
      tunaddr)
        ask_valid new "$label" "${cur:-$def}" valid_tun_addr "格式无效，例如 10.9.0.1/24"
        set_str "$cfg" "$key" "$new"
        ;;
      routes)
        ask_valid new "$label" "${cur:-$def}" valid_routes "格式无效，例如 0.0.0.0/0 或 10.0.0.0/8"
        set_str "$cfg" "$key" "$new"
        ;;
      ifname)
        ask_valid new "$label" "${cur:-$def}" valid_ifname "需为 1-15 位字母数字._-"
        set_str "$cfg" "$key" "$new"
        ;;
      rate)
        ask_opt new "$label" "$cur" valid_rate "格式无效，例如 100M" "留空不限，输入 - 清除"
        set_str "$cfg" "$key" "$new"
        ;;
      duration)
        ask_valid new "$label${D}（如 30s / 2m / 1h，0=关闭）${N}" "${cur:-$def}" valid_duration "格式无效，例如 30s、2m、1h、0"
        set_str "$cfg" "$key" "$new"
        ;;
      window)
        ask_valid new "$label${D}（auto / none / 如 576-1500）${N}" "${cur:-$def}" valid_window "格式无效：auto / none / 576-1500"
        set_str "$cfg" "$key" "$new"
        ;;
      policy)
        ask_choice new "$label（-policy）" "${cur:-auto}" auto padup split
        set_str "$cfg" "$key" "$new"
        ;;
      obfs-prefix)
        ask_obfs_prefix new "$label（-obfs-prefix）" "$cur"
        set_str "$cfg" "$key" "$new"
        ;;
      up-transport)
        ask_up_transport new "$label（-up-transport）" "$cur"
        set_str "$cfg" "$key" "$new"
        ;;
      opt)
        ask_opt new "$label" "$cur" valid_nospace "不能包含空白" "留空=默认，输入 - 清除"
        set_str "$cfg" "$key" "$new"
        ;;
      domain_opt)
        ask_opt new "$label" "$cur" valid_domain_list "域名格式无效（可逗号分隔多个）" "留空=自动，输入 - 清除"
        set_str "$cfg" "$key" "$new"
        ;;
      ports_opt)
        ask_opt new "$label" "$cur" valid_port_list "格式无效，例如 443,8443" "留空=不使用，输入 - 清除"
        set_str "$cfg" "$key" "$new"
        ;;
      *)
        err "未知字段类型：$kind"
        cfg_drop_bak "$cfg"
        return 1
        ;;
    esac
  fi
  if [ "$role" = tun-client ]; then
    if [ "$key" = via ]; then
      if [ -n "$(cget "$cfg" via '')" ]; then
        toml_del "$cfg" server
        if [ -z "$(cget "$cfg" via-password '')" ]; then
          ask_pw new "中继密码（-via-password）" ""
          toml_set "$cfg" via-password "$(tq "$new")"
        fi
      else
        toml_del "$cfg" via-password
      fi
    elif [ "$key" = server ] && [ -n "$(cget "$cfg" server '')" ]; then
      toml_del "$cfg" via
      toml_del "$cfg" via-password
    elif [ "$key" = via-password ] && [ -z "$(cget "$cfg" via '')" ]; then
      inf "已保存 via-password；设置 -via 后生效"
    fi
  fi
  if [ "$key" = look-name ] && [ -n "$(cget "$cfg" look-name '')" ] && [ "$(cget "$cfg" look '')" != quic ]; then
    toml_set "$cfg" look quic
    toml_set "$cfg" obfs false
    inf "设置 look-name 需要 look=quic，已自动启用并关闭 -obfs"
  fi
  if [ "$key" = look ] && [ -n "$(cget "$cfg" look '')" ] && [ "$(cbool "$cfg" obfs false)" = 1 ]; then
    toml_set "$cfg" obfs false
    inf "look 取代 obfs，已关闭 -obfs"
  fi
  if [ "$key" = obfs ] && [ "$(cbool "$cfg" obfs false)" = 1 ] && [ -n "$(cget "$cfg" look '')" ]; then
    toml_del "$cfg" look
    toml_del "$cfg" look-name
    inf "已开启 -obfs，清除了 look"
  fi
  if [ "$(cget "$cfg" look '')" = tls ] && [ "$(cget "$cfg" transport udp)" != faketcp ]; then
    toml_set "$cfg" transport '"faketcp"'
    inf "look=tls 仅用于 Fake-TCP，已自动设置 transport=faketcp"
  fi
  if [ "$key" = look-site ] && [ -n "$(cget "$cfg" look-site '')" ]; then
    warn_blocked_look_site "$(cget "$cfg" look-site '')"
  fi
  role_normalize "$role"
  apply_edit "$role"
}

edit_cat_menu() { # 分类内参数菜单（参数：角色 分类）
  local role=$1 cat=$2 c line key label kind def val cur mark specs=() labels=()
  while :; do
    screen "逐项修改 · $(role_name "$role") · $cat"
    role_summary "$role"
    mapfile -t specs < <(role_specs "$role" "$cat")
    labels=()
    for line in "${specs[@]}"; do
      [ -n "$line" ] || continue
      IFS='|' read -r key label kind def <<<"$line"
      val=$(field_display "$role" "$key" "$kind" "$def")
      cur=$(toml_get "$(role_cfg "$role")" "$key" 2>/dev/null || true)
      if [ -n "$cur" ] && [ "$cur" != "$def" ]; then mark=' *'; else mark=''; fi
      labels+=("$label：$val$mark")
    done
    say "${D}* 表示已改为非默认值${N}"
    choose c "选择要修改的项目" "${labels[@]}" || return 0
    line=${specs[$((c - 1))]}
    IFS='|' read -r key label kind def <<<"$line"
    BUF=
    field_edit "$role" "$key" "$label" "$kind" "$def" || pause
  done
}

edit_cfg_menu() { # role：逐项修改配置
  local role=$1 c cats=()
  if ! role_configured "$role"; then
    err "尚未配置，请先运行配置向导"
    return 1
  fi
  mapfile -t cats < <(role_cats "$role")
  while :; do
    screen "逐项修改 · $(role_name "$role")"
    role_summary "$role"
    choose c "选择配置分类" "${cats[@]}" || return 0
    edit_cat_menu "$role" "${cats[$((c - 1))]}"
  done
}

# ── 角色菜单 ──────────────────────────────────────────────────────────────
online_users() { # 通过 -control 的 /v1/users 取在线客户端数（失败输出空）
  local ctl out
  ctl=$(cget "$TUN_CFG" control '')
  [ -n "$ctl" ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  case $ctl in
    unix:*) out=$(curl -s -m 2 --unix-socket "${ctl#unix:}" http://localhost/v1/users 2>/dev/null) ;;
    *) out=$(curl -s -m 2 "http://$ctl/v1/users" 2>/dev/null) ;;
  esac
  [ -n "$out" ] || return 0
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$out" | jq -r 'if type=="array" then length else empty end' 2>/dev/null
  else
    printf '%s' "$out" | grep -o '"name"' | wc -l | tr -d ' '
  fi
}
ctl_request() { # 调用 -control 接口（参数：方法 路径 [JSON]）
  local method=$1 path=$2 data=${3:-} ctl out
  ctl=$(cget "$TUN_CFG" control '')
  if [ -n "$data" ]; then
    case $ctl in
      unix:*) out=$(curl -sS -m 5 -X "$method" -H 'Content-Type: application/json' --data "$data" --unix-socket "${ctl#unix:}" "http://localhost$path" 2>&1) ;;
      *) out=$(curl -sS -m 5 -X "$method" -H 'Content-Type: application/json' --data "$data" "http://$ctl$path" 2>&1) ;;
    esac
  else
    case $ctl in
      unix:*) out=$(curl -sS -m 5 -X "$method" --unix-socket "${ctl#unix:}" "http://localhost$path" 2>&1) ;;
      *) out=$(curl -sS -m 5 -X "$method" "http://$ctl$path" 2>&1) ;;
    esac
  fi
  printf '%s' "$out"
}

menu_online() { # tun-server：通过 -control 查看在线客户端与控制接口
  local c ctl out label i labels acts
  if [ ! -f "$TUN_CFG" ] || [ "$(tun_mode)" != server ]; then
    err "当前不是服务端模式"
    return 1
  fi
  ctl=$(cget "$TUN_CFG" control '')
  if [ -z "$ctl" ]; then
    err "未配置 -control，无法查询在线客户端"
    inf "可在「逐项修改 → 服务端选项 → 控制接口」中设置，如 unix:/run/tsubasa-control.sock"
    return 1
  fi
  if ! command -v curl >/dev/null 2>&1; then
    err "未找到 curl"
    return 1
  fi
  if ! is_up tsubasa-tun; then
    err "服务未运行"
    return 1
  fi
  while :; do
    screen "在线与控制"
    kv "接口" "$ctl"
    labels=("在线客户端（GET /v1/users）" "连接详情（GET /v1/flows）" "服务器信息（GET /v1/about）" "重新读取 peers（POST /v1/reload）" "检查更新（GET /v1/update）")
    acts=(users flows about reload update)
    if [ -n "$(cget "$TUN_CFG" mesh '')" ]; then
      labels+=("自组网状态（GET /v1/map）")
      acts+=(map)
    fi
    for i in "${!labels[@]}"; do item $((i + 1)) "${labels[$i]}"; done
    sel c
    [[ $c =~ ^[0-9]+$ ]] || {
      err "无效选择"
      continue
    }
    [ "$c" = 0 ] && return 0
    [ "$c" -le ${#acts[@]} ] || {
      err "无效选择"
      continue
    }
    case ${acts[$((c - 1))]:-} in
      users) out=$(ctl_request GET /v1/users) ;;
      flows) out=$(ctl_request GET /v1/flows) ;;
      about) out=$(ctl_request GET /v1/about) ;;
      reload) out=$(ctl_request POST /v1/reload) ;;
      update) out=$(ctl_request GET /v1/update) ;;
      map) out=$(ctl_request GET /v1/map) ;;
      *)
        err "无效选择"
        continue
        ;;
    esac
    label=${labels[$((c - 1))]}
    screen "在线与控制 · $label"
    if [ -n "$out" ]; then
      if command -v jq >/dev/null 2>&1 && printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
        printf '%s\n' "$out" | jq . | pipe_say
      else
        printf '%s\n' "$out" | pipe_say
      fi
    else
      err "查询失败（接口无响应，检查服务日志）"
    fi
    pause
  done
}

ipmode_parse() { # 解析 tun-server 的 listen / tun-addr → IMP_LISTEN IMP_ADDR IMP_PORT IMP_V4 IMP_V6
  local x
  IMP_LISTEN=$(cget "$TUN_CFG" listen ':15300')
  IMP_ADDR=$(cget "$TUN_CFG" tun-addr '10.9.0.1/24')
  IMP_PORT=${IMP_LISTEN##*:}
  IMP_V4=''
  IMP_V6=''
  local IFS=,
  for x in $IMP_ADDR; do
    case $x in *:*) IMP_V6+="${IMP_V6:+,}$x" ;; *) IMP_V4+="${IMP_V4:+,}$x" ;; esac
  done
  unset IFS
}
ipmode_apply() { # ipv4|dual：修改 tun-server 的 listen / tun-addr 并应用
  local want=$1 l a newl newa
  ipmode_parse
  l=$IMP_LISTEN a=$IMP_ADDR
  case $want in
    ipv4)
      newl="0.0.0.0:$IMP_PORT"
      newa=${IMP_V4:-10.9.0.1/24}
      ;;
    dual)
      newl=":$IMP_PORT"
      newa=${IMP_V4:-10.9.0.1/24}
      [ -n "$IMP_V6" ] && newa="$newa,$IMP_V6" || newa="$newa,fd09::1/64"
      ;;
    *)
      err "未知模式：$want（可用 ipv4 | dual）"
      return 1
      ;;
  esac
  if [ "$newl" = "$l" ] && [ "$newa" = "$a" ]; then
    inf "已是该模式，无需修改"
    return 0
  fi
  kv "新监听" "$newl"
  kv "新网段" "$newa"
  cfg_backup "$TUN_CFG"
  toml_set "$TUN_CFG" listen "$(tq "$newl")"
  toml_set "$TUN_CFG" tun-addr "$(tq "$newa")"
  apply_cfg tun-server 0 server || return 1
  inf "客户端链接/peers 里的地址请按新网段核对"
}

menu_ipmode() { # tun-server：切换 IPv4 / 双栈
  local c
  if [ ! -f "$TUN_CFG" ] || [ "$(tun_mode)" != server ]; then
    err "请先配置出口服务端"
    return 1
  fi
  ipmode_parse
  screen "IP 协议模式"
  kv "当前监听" "$IMP_LISTEN"
  kv "当前网段" "$IMP_ADDR"
  kv "当前模式" "$(ip_mode_text)"
  item 1 "仅 IPv4（0.0.0.0:${IMP_PORT}，${IMP_V4:-10.9.0.1/24}）"
  item 2 "双栈（:${IMP_PORT}，${IMP_V4:-10.9.0.1/24}${IMP_V6:+,$IMP_V6}）"
  sel c
  case $c in
    1) ipmode_apply ipv4 ;;
    2) ipmode_apply dual ;;
    *) return 0 ;;
  esac
}

role_menu() { # 角色菜单
  local role=$1 svc cfg c i labels acts
  svc=$(role_svc "$role")
  cfg=$(role_cfg "$role")
  labels=("一键最佳配置" "配置向导" "逐项修改" "查看配置" "手动编辑")
  acts=(best wizard edit_cfg view edit_file)
  if [ "$role" = tun-server ]; then
    labels+=("yamabiko 链接" "客户端名单" "自组网（mesh）" "在线与控制" "IP 协议模式" "服务管理")
    acts+=(links peers mesh online ipmode svc)
  else
    labels+=("服务管理")
    acts+=(svc)
  fi
  while :; do
    screen "$(role_name "$role") · $svc"
    if role_configured "$role"; then
      say "$(svc_state_text "$svc")"
      role_summary "$role"
      say "${D}配置：$cfg${N}"
    else
      say "${D}尚未配置${N}"
    fi
    for i in "${!labels[@]}"; do item $((i + 1)) "${labels[$i]}"; done
    sel c
    [ "$c" = 0 ] && return
    case ${acts[$((c - 1))]:-} in
      best)
        best_cfg_role "$role"
        pause
        ;;
      wizard)
        case $role in
          tun-server) conf_tun_server ;;
          tun-client) conf_tun_client ;;
          server) conf_server ;;
          client) conf_client ;;
          middle) conf_middle ;;
        esac || pause
        ;;
      edit_cfg) edit_cfg_menu "$role" ;;
      view)
        screen "查看配置"
        role_summary "$role"
        show_cfg "$cfg"
        pause
        ;;
      edit_file) edit_role_cfg "$role" || pause ;;
      links)
        screen "yamabiko 链接"
        show_tun_links 0
        pause
        ;;
      peers) menu_peers ;;
      mesh) menu_mesh ;;
      online) menu_online ;;
      ipmode) menu_ipmode ;;
      svc) svc_menu "$svc" ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 服务管理菜单 ──────────────────────────────────────────────────────────
svc_state_text() { # svc → 带颜色的状态文字
  if ! svc_configured "$1"; then
    printf '%s' "${D}– 未配置${N}"
  elif is_up "$1"; then
    printf '%s' "${G}● 运行中${N}"
  else
    printf '%s' "${Y}○ 已停止${N}"
  fi
}

svc_autostart_text() { # svc → 开机自启状态文字
  if init_do enabled "$1"; then
    printf '%s' "${G}已开启${N}"
  else
    printf '%s' "${D}未开启${N}"
  fi
}

svc_menu() { # 服务管理菜单
  local svc=$1 c a out was
  while :; do
    screen "服务 · $svc"
    say "$(svc_state_text "$svc") · 开机自启 $(svc_autostart_text "$svc")"
    item 1 "启动"
    item 2 "停止"
    item 3 "重启"
    item 4 "开机自启"
    item 5 "取消自启"
    item 6 "日志"
    item 7 "状态"
    if [ "$svc" = tsubasa-tun ]; then
      say "${D}运行身份：root（TUN / 网关需要）${N}"
    elif svc_nonroot "$svc"; then
      say "${D}运行身份：非 root（$([ "$INIT" = systemd ] && echo DynamicUser || echo "$NONROOT_USER")）${N}"
      item 8 "切换回 root 运行"
    else
      say "${D}运行身份：root${N}"
      item 8 "切换为非 root 运行"
    fi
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
        if [ "$a" != stop ]; then
          if [ "$svc" = tsubasa-client ] && [ ! -f "$CLIENT_ENV" ]; then gen_client_env; fi
          if [ "$svc" = tsubasa-tun ] && ! out=$(tun_check "$TUN_CFG"); then
            err "配置校验失败"
            printf '%s\n' "$out" | pipe_say
            pause
            continue
          fi
          [ -f "$(unit_file "$svc")" ] || write_units
        fi
        init_do "$a" "$svc"
        if [ "$a" = stop ]; then
          sleep 0.5
          if is_up "$svc"; then
            warn "停止命令已执行，但服务仍在运行"
            pause
          else
            ok "已停止"
          fi
        elif wait_up "$svc"; then
          ok "服务已启动"
        else
          err "启动失败"
          svc_log_tail "$svc" | pipe_say
          pause
        fi
        ;;
      4)
        if svc_enable "$svc"; then ok "已启用开机自启"; else
          err "启用失败"
          pause
        fi
        ;;
      5)
        if svc_disable "$svc"; then ok "已禁用开机自启"; else
          err "禁用失败"
          pause
        fi
        ;;
      8)
        if [ "$svc" = tsubasa-tun ]; then
          err "tsubasa-tun 需要 TUN 设备与网关权限，不能以非 root 运行"
          pause
          continue
        fi
        was=$(svc_nonroot "$svc" && echo 1 || echo 0)
        if [ "$was" = 1 ]; then svc_nonroot_set "$svc" 0; else svc_nonroot_set "$svc" 1; fi
        if [ "$svc" = tsubasa-client ] && [ ! -f "$CLIENT_ENV" ]; then gen_client_env; fi
        if ! write_units; then
          svc_nonroot_set "$svc" "$was"
          write_units || true
          pause
          continue
        fi
        if [ "$was" = 1 ]; then ok "已切换回 root 运行"; else ok "已切换为非 root 运行"; fi
        if is_up "$svc"; then
          init_do restart "$svc"
          if wait_up "$svc"; then
            ok "服务已重启并生效"
          else
            err "切换后服务无法启动，已恢复原运行身份"
            svc_log_tail "$svc" | pipe_say
            svc_nonroot_set "$svc" "$was"
            write_units || true
            init_do restart "$svc"
            if wait_up "$svc"; then warn "已恢复原运行身份"; else err "恢复后服务仍无法启动"; fi
            pause
          fi
        fi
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

menu_services() { # 服务列表
  local c svc arr=("${BINS[@]}")
  while :; do
    screen "服务管理"
    for c in 1 2 3 4; do
      svc=${arr[$((c - 1))]}
      printf '%s%2s%s  ' "$C" "$c" "$N"
      padw "$svc" 18
      printf ' %s\n' "$(svc_state_text "$svc")"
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

# ── 更新 / 回滚内核 ───────────────────────────────────────────────────────
menu_update() { # 更新 / 回滚内核菜单
  local latest c tmpd b
  screen "更新内核"
  refresh_ver
  say "当前版本：${XVER:-未安装}"
  latest=$(latest_tag) || latest=""
  if [ -n "$latest" ]; then say "最新版本：$latest"; fi
  hr
  item 1 "安装 / 更新到最新版"
  if prev_ready; then item 2 "回滚到上一版本"; fi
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
      prev_ready || return
      yn "回滚到上一版本？" n || return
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

# ── 卸载 ──────────────────────────────────────────────────────────────────
remove_units() { # 删除全部服务单元（停止 + 取消自启 + 删除 unit/init 脚本）
  local svc
  for svc in "${BINS[@]}"; do
    init_do stop "$svc" 2>/dev/null
    init_do disable "$svc" 2>/dev/null
    rm -f "$(unit_file "$svc")"
    if [ "$INIT" = systemd ]; then
      systemctl reset-failed "$svc" >/dev/null 2>&1 || true
    else
      rm -f "/run/openrc/started/$svc" "/run/openrc/stopping/$svc" 2>/dev/null || true
    fi
  done
  if [ "$INIT" = systemd ]; then systemctl daemon-reload >/dev/null 2>&1; fi
  return 0
}

remove_bins() { # 删除内核二进制
  local b
  for b in "${BINS[@]}"; do rm -f "$BIN_DIR/$b" "$BIN_DIR/$b.new"; done
  rm -f "$RUNNER"
  rm -rf "$DOC_DIR"
}

menu_uninstall() { # 卸载菜单
  local c ver nrun
  while :; do
    screen "卸载"
    ver=$(core_version)
    nrun=0
    for svc in "${BINS[@]}"; do is_up "$svc" && nrun=$((nrun + 1)); done
    kv "内核" "${ver:-未安装}"
    kv "服务" "运行中 $nrun 个 · 已配置 $([ -d "$DIR" ] && echo 是 || echo 否)"
    kv "系统优化" "$([ -f "$TUNE_CONF" ] && echo "已写入 $TUNE_CONF" || echo 未写入) · swap $(awk 'NR>1{n++} END{if(n) print "已启用"; else print "无"}' /proc/swaps 2>/dev/null)"
    item 1 "移除服务（停止并删除服务单元，保留内核与配置）"
    item 2 "移除内核（保留配置与调优）"
    item 3 "完全卸载（删除服务、内核、配置、调优、swap、防火墙放行）" "$R"
    sel c
    case $c in
      1)
        yn "移除全部服务？" n || continue
        remove_units
        ok "服务已移除"
        pause
        ;;
      2)
        yn "移除内核（保留配置）？" n || continue
        remove_units
        remove_bins
        ok "内核已移除"
        pause
        ;;
      3)
        yn "确定完全卸载？配置、密码、调优与 swap 将被删除" n || continue
        uninstall_all
        ok "已完全卸载"
        pause
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 系统优化 ──────────────────────────────────────────────────────────────
TUNE_CONF=/etc/sysctl.d/99-tsubasa.conf

human_bytes() { awk -v b="${1:-0}" 'BEGIN{ if (b>=1048576) printf "%d MB", b/1048576; else if (b>=1024) printf "%d KB", b/1024; else print b+0 }'; } # 字节数转可读大小

tune_val() { # 读取 sysctl 当前值（参数：键），不存在输出 N/A
  local p=/proc/sys/${1//.//}
  if [ -r "$p" ]; then
    tr -s '[:space:]' ' ' <"$p" 2>/dev/null | sed 's/ *$//'
  else
    printf 'N/A'
  fi
}

tune_bbr_ok() { # 内核是否支持 BBR
  modprobe tcp_bbr >/dev/null 2>&1 || true
  grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null
}

tune_ra_iface() { # 通过 RA 获取 IPv6 默认路由的网卡（开启转发后需 accept_ra=2 才不丢路由）
  ip -6 route show default 2>/dev/null | awk '/proto ra/ {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

detect_wan_iface() { # 探测默认出口网卡
  local dev
  dev=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [ -n "$dev" ] || dev=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [ -n "$dev" ] && [ "$dev" != lo ] && [ -d "/sys/class/net/$dev" ] && printf '%s' "$dev"
}

tune_buf_mb() { # 按内存推荐 UDP 缓冲档位（MB）
  local m
  m=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
  m=${m:-2048}
  if [ "$m" -lt 1024 ]; then
    printf '8'
  elif [ "$m" -lt 4096 ]; then
    printf '16'
  elif [ "$m" -lt 16384 ]; then
    printf '32'
  else printf '64'; fi
}

tune_write() { # 生成 sysctl 配置（参数：缓冲 MB）
  local mb=$1 bytes tmp k ra
  bytes=$((mb * 1024 * 1024))
  tmp=$(mktemp) || return 1
  {
    printf '# tsubasa 网络调优（由 tsubasa.sh 生成；删除本文件并重启即可恢复系统默认）\n'
    printf '# profile: %sMB\n' "$mb"
    printf 'fs.file-max = 6815744\n'
    printf 'net.ipv4.ip_local_port_range = 32768 65535\n'
    printf 'net.core.rmem_max = %s\nnet.core.wmem_max = %s\n' "$bytes" "$bytes"
    printf 'net.core.rmem_default = 1048576\nnet.core.wmem_default = 1048576\n'
    printf 'net.core.netdev_max_backlog = 16384\n'
    printf 'net.ipv4.tcp_slow_start_after_idle = 0\n'
    if [ "$mb" -gt 8 ]; then
      printf 'net.core.netdev_budget = 600\nnet.core.netdev_budget_usecs = 8000\n'
      printf 'net.core.somaxconn = 32768\nnet.ipv4.tcp_max_syn_backlog = 16384\n'
      printf 'net.ipv4.tcp_rmem = 8192 174760 %s\nnet.ipv4.tcp_wmem = 8192 174760 %s\n' "$bytes" "$bytes"
      printf 'net.ipv4.udp_rmem_min = 8192\nnet.ipv4.udp_wmem_min = 8192\n'
      printf 'net.ipv4.tcp_mtu_probing = 1\nnet.ipv4.tcp_fastopen = 3\n'
      printf 'net.ipv4.tcp_notsent_lowat = 131072\nnet.ipv4.tcp_no_metrics_save = 1\n'
      printf 'net.ipv4.tcp_sack = 1\nnet.ipv4.tcp_window_scaling = 1\n'
      printf 'net.ipv4.tcp_adv_win_scale = 1\nnet.ipv4.tcp_moderate_rcvbuf = 1\n'
      printf 'net.ipv4.tcp_ecn = 2\nnet.ipv4.tcp_fin_timeout = 15\n'
    fi
    printf 'net.ipv4.tcp_syncookies = 1\nnet.ipv4.tcp_rfc1337 = 1\n'
    printf 'net.ipv4.conf.all.accept_redirects = 0\nnet.ipv4.conf.default.accept_redirects = 0\n'
    printf 'net.ipv4.conf.all.send_redirects = 0\nnet.ipv4.conf.default.send_redirects = 0\n'
    printf 'net.ipv4.conf.all.accept_source_route = 0\nnet.ipv4.conf.default.accept_source_route = 0\n'
    printf 'net.ipv4.ip_forward = 1\nnet.ipv4.conf.all.forwarding = 1\nnet.ipv4.conf.default.forwarding = 1\n'
    if tune_bbr_ok; then
      printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n'
    fi
    if [ -e /proc/sys/net/ipv6/conf/all/forwarding ]; then
      printf 'net.ipv6.conf.all.accept_redirects = 0\nnet.ipv6.conf.default.accept_redirects = 0\n'
      printf 'net.ipv6.conf.all.accept_source_route = 0\nnet.ipv6.conf.default.accept_source_route = 0\n'
      printf 'net.ipv6.conf.all.accept_ra = 2\nnet.ipv6.conf.default.accept_ra = 2\n'
      ra=$(tune_ra_iface)
      [ -n "$ra" ] && printf 'net.ipv6.conf.%s.accept_ra = 2\n' "$ra"
      printf 'net.ipv6.conf.all.forwarding = 1\nnet.ipv6.conf.default.forwarding = 1\n'
    fi
    if [ -e /proc/sys/net/netfilter/nf_conntrack_max ]; then
      if [ "$mb" -le 8 ]; then
        printf 'net.netfilter.nf_conntrack_max = 131072\n'
      else
        printf 'net.netfilter.nf_conntrack_max = 262144\n'
      fi
      printf 'net.netfilter.nf_conntrack_udp_timeout = 30\nnet.netfilter.nf_conntrack_udp_timeout_stream = 120\n'
      printf 'net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30\nnet.netfilter.nf_conntrack_tcp_timeout_fin_wait = 30\n'
      printf 'net.netfilter.nf_conntrack_tcp_timeout_close_wait = 30\n'
    fi
  } >"$tmp"
  # 过滤本内核不存在的参数（如精简内核缺某些 sysctl），避免 sysctl -p 报错
  {
    while IFS= read -r line; do
      case $line in
        '#'*) printf '%s\n' "$line" ;;
        *' = '*)
          k=${line%% = *}
          [ -e "/proc/sys/${k//.//}" ] && printf '%s\n' "$line"
          ;;
      esac
    done <"$tmp"
  } >"$tmp.f"
  mv -f "$tmp.f" "$tmp"
  mkdir -p /etc/sysctl.d
  install -m 644 "$tmp" "$TUNE_CONF" && rm -f "$tmp"
}

tune_apply() { # 应用调优（参数：缓冲 MB）
  local out line k p
  tune_write "$1" || {
    err "写入 $TUNE_CONF 失败"
    return 1
  }
  # 首次调优前记录原值，移除调优 / 卸载时原样恢复
  if [ -d "$DIR" ] && [ ! -f "$DIR/tune.base" ]; then
    : >"$DIR/tune.base"
    chmod 600 "$DIR/tune.base"
    while IFS= read -r line; do
      case $line in '#'* | '') continue ;; esac
      k=${line%% = *}
      p=/proc/sys/${k//.//}
      [ -r "$p" ] && printf '%s=%s\n' "$k" "$(tr -s '[:space:]' ' ' <"$p")" >>"$DIR/tune.base"
    done <"$TUNE_CONF"
  fi
  if command -v sysctl >/dev/null 2>&1; then
    out=$(sysctl -p "$TUNE_CONF" 2>&1)
    if printf '%s' "$out" | grep -qiE 'cannot stat|invalid|error|permitted'; then
      warn "部分参数未能立即生效（容器或权限受限时可忽略）："
      printf '%s\n' "$out" | grep -iE 'cannot stat|invalid|error|permitted' | head -n 5 | pipe_say
    fi
  else
    warn "未找到 sysctl，配置已写入但未立即生效"
  fi
  if tune_bbr_ok; then
    ok "已应用网络调优（UDP 缓冲上限 ${1} MB，BBR + fq、转发、安全加固）"
  else
    warn "当前内核不支持 BBR，已跳过拥塞控制配置（其余项已应用）"
  fi
  kv "已生效" "rmem_max $(tune_val net.core.rmem_max) · $(tune_val net.ipv4.tcp_congestion_control)/$(tune_val net.core.default_qdisc) · ip_forward $(tune_val net.ipv4.ip_forward)"
}

tune_nic() { # 网卡加速：fq 队列 + GSO/GRO/UDP offload（不改 ring 大小，避免网卡闪断）
  local iface feats='' f
  iface=$(detect_wan_iface)
  if [ -z "$iface" ]; then
    warn "未找到默认路由网卡，跳过网卡调优"
    return 1
  fi
  kv "默认路由网卡" "$iface"
  if command -v tc >/dev/null 2>&1; then
    if tc qdisc replace dev "$iface" root fq >/dev/null 2>&1; then
      ok "已设置 $iface 队列为 fq"
    else
      warn "tc 设置 fq 失败（内核可能未启用 sch_fq）"
    fi
  else
    inf "未安装 tc（iproute2），跳过 fq 队列"
  fi
  if command -v ethtool >/dev/null 2>&1; then
    for f in tx-udp-segmentation rx-udp-gro-forwarding tso gso gro tx-checksumming; do
      ethtool -K "$iface" "$f" on >/dev/null 2>&1 && feats+="${feats:+ }$f"
    done
    if [ -n "$feats" ]; then
      ok "已开启 $iface offload：$feats"
    else
      warn "网卡 offload 未生效（驱动或容器环境不支持）"
    fi
  else
    inf "未安装 ethtool，跳过网卡 offload（可安装 ethtool 后重试）"
  fi
}

tune_summary() { # 调优状态摘要
  local prof='' mem swap
  mem=$(awk '/MemTotal/{printf "%d MB", int($2/1024)}' /proc/meminfo 2>/dev/null)
  swap=$(awk '/SwapTotal/{printf "%d MB", int($2/1024)}' /proc/meminfo 2>/dev/null)
  if [ -f "$TUNE_CONF" ]; then
    prof=$(sed -n 's/^# profile:[[:space:]]*//p' "$TUNE_CONF" | head -n 1)
    kv "配置文件" "$TUNE_CONF${prof:+（$prof）}"
  else
    kv "配置文件" "未写入（当前为系统默认）"
  fi
  kv "系统内存" "${mem:-?} · swap ${swap:-?}"
  kv "UDP 缓冲上限" "$(human_bytes "$(cat /proc/sys/net/core/rmem_max 2>/dev/null || echo 0)") / $(human_bytes "$(cat /proc/sys/net/core/wmem_max 2>/dev/null || echo 0)")"
  kv "拥塞控制 / 默认队列" "$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo '?') / $(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo '?')"
  kv "转发" "IPv4 $(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo '?') · IPv6 $(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || echo '?')"
}

tune_show() { # 显示当前调优值
  local iface qdisc rd gso gro
  kv "rmem_max / wmem_max" "$(tune_val net.core.rmem_max) / $(tune_val net.core.wmem_max)"
  kv "rmem_default / wmem_default" "$(tune_val net.core.rmem_default) / $(tune_val net.core.wmem_default)"
  kv "tcp_rmem" "$(tune_val net.ipv4.tcp_rmem)"
  kv "tcp_wmem" "$(tune_val net.ipv4.tcp_wmem)"
  kv "udp_rmem_min / wmem_min" "$(tune_val net.ipv4.udp_rmem_min) / $(tune_val net.ipv4.udp_wmem_min)"
  kv "netdev_max_backlog / somaxconn" "$(tune_val net.core.netdev_max_backlog) / $(tune_val net.core.somaxconn)"
  kv "拥塞控制 / 默认队列" "$(tune_val net.ipv4.tcp_congestion_control) / $(tune_val net.core.default_qdisc)"
  kv "TCP 性能" "slow_start_after_idle $(tune_val net.ipv4.tcp_slow_start_after_idle) · fastopen $(tune_val net.ipv4.tcp_fastopen) · mtu_probing $(tune_val net.ipv4.tcp_mtu_probing) · ecn $(tune_val net.ipv4.tcp_ecn)"
  kv "安全加固" "syncookies $(tune_val net.ipv4.tcp_syncookies) · rfc1337 $(tune_val net.ipv4.tcp_rfc1337) · accept_redirects $(tune_val net.ipv4.conf.all.accept_redirects) · source_route $(tune_val net.ipv4.conf.all.accept_source_route)"
  kv "转发" "IPv4 $(tune_val net.ipv4.ip_forward) · IPv6 $(tune_val net.ipv6.conf.all.forwarding) · IPv6 accept_ra $(tune_val net.ipv6.conf.all.accept_ra)"
  kv "文件句柄 / 端口段" "$(tune_val fs.file-max) / $(tune_val net.ipv4.ip_local_port_range)"
  if [ -r /proc/sys/net/netfilter/nf_conntrack_max ]; then
    kv "连接追踪" "count $(tune_val net.netfilter.nf_conntrack_count) / max $(tune_val net.netfilter.nf_conntrack_max) · udp_timeout $(tune_val net.netfilter.nf_conntrack_udp_timeout)s"
  fi
  iface=$(detect_wan_iface)
  if [ -n "$iface" ]; then
    qdisc=$(tc qdisc show dev "$iface" 2>/dev/null | awk 'NR==1{print $2}')
    rd=$(cat "/sys/class/net/$iface/statistics/rx_dropped" 2>/dev/null || echo 0)
    kv "网卡（$iface）" "队列 ${qdisc:-?} · rx_dropped $rd"
    if command -v ethtool >/dev/null 2>&1; then
      gso=$(ethtool -k "$iface" 2>/dev/null | awk '/tx-udp-segmentation:/{print $2; exit}')
      gro=$(ethtool -k "$iface" 2>/dev/null | awk '/rx-udp-gro-forwarding:/{print $2; exit}')
      kv "网卡 UDP 加速" "tx-udp-segmentation ${gso:-?} · rx-udp-gro-forwarding ${gro:-?}"
    fi
  fi
}

tune_overrides() { # 检查加载顺序晚于本配置的 sysctl 文件（可能覆盖网络参数）
  local f base me out=''
  me=$(basename "$TUNE_CONF")
  for f in /etc/sysctl.d/*.conf; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    [ "$base" = "$me" ] && continue
    [[ $base > $me ]] || continue
    if grep -qE '^[[:space:]]*(net\.core\.(rmem_max|wmem_max|default_qdisc)|net\.ipv4\.(tcp_congestion_control|tcp_rmem|tcp_wmem)|net\.ipv4\.udp_(r|w)mem_min)[[:space:]]*=' "$f" 2>/dev/null; then
      out+="$f "
    fi
  done
  if [ -n "$out" ]; then
    warn "以下 sysctl 文件加载顺序晚于本配置，可能覆盖网络参数：$out"
  fi
  return 0
}

tune_restore_defaults() { # 重新载入系统 sysctl，并按调优前记录恢复运行时取值
  local line n=0
  if command -v sysctl >/dev/null 2>&1; then
    sysctl --system >/dev/null 2>&1 || true
  fi
  if [ -f "$DIR/tune.base" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      sysctl -q -w "$line" >/dev/null 2>&1 && n=$((n + 1))
    done <"$DIR/tune.base"
    rm -f "$DIR/tune.base"
    if [ "$n" -gt 0 ]; then
      ok "已恢复调优前的系统参数（$n 项）"
      return 0
    fi
  fi
  inf "已重新载入系统 sysctl（若仍有动态项未还原，重启后生效）"
}
menu_swap() { # 低内存优化：创建/移除 /swapfile（参考 yamabiko-slugger）
  local mem swap_mb avail_mb
  mem=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  swap_mb=$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  screen "低内存优化"
  kv "物理内存" "${mem} MB"
  kv "当前 swap" "${swap_mb} MB"
  kv "根分区可用" "$(df -Pm / 2>/dev/null | awk 'NR==2{print $4 " MB"}')"
  if grep -q '^/swapfile .*# tsubasa' /etc/fstab 2>/dev/null; then
    kv "swapfile" "/swapfile（本脚本创建）"
    if yn "移除 /swapfile 并恢复默认？" n; then
      swapoff /swapfile 2>/dev/null || true
      rm -f /swapfile /etc/sysctl.d/99-tsubasa-swap.conf
      sed -i '\|^/swapfile .*# tsubasa|d' /etc/fstab
      sysctl -q -w vm.swappiness=60 vm.page-cluster=3 >/dev/null 2>&1 || true
      ok "已移除 /swapfile"
    fi
    return 0
  fi
  if [ "$swap_mb" -ge 512 ]; then
    inf "已有 ${swap_mb} MB swap，无需额外创建"
    return 0
  fi
  [ "$mem" -lt 1536 ] || inf "内存充足（≥1536 MB），一般不需要 swap"
  yn "创建 1 GB /swapfile 作为低内存兜底（vm.swappiness=10）？" y || return 0
  avail_mb=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')
  if [ "${avail_mb:-0}" -lt 2048 ]; then
    err "磁盘可用空间不足 2 GB，已取消"
    return 1
  fi
  if (umask 077 && (fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none)) && chmod 600 /swapfile && mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile 2>/dev/null; then
    echo '/swapfile none swap sw 0 0 # tsubasa' >>/etc/fstab
    printf 'vm.swappiness = 10\nvm.page-cluster = 0\n' >/etc/sysctl.d/99-tsubasa-swap.conf
    sysctl -p /etc/sysctl.d/99-tsubasa-swap.conf >/dev/null 2>&1 || true
    ok "已创建并启用 /swapfile（1 GB），已写入 /etc/fstab"
  else
    rm -f /swapfile
    err "创建 swap 失败"
    return 1
  fi
}

menu_tune() { # 系统调优菜单
  local c mb
  while :; do
    screen "系统优化"
    tune_summary
    item 1 "应用推荐调优（$(tune_buf_mb) MB）"
    item 2 "自定义 UDP 缓冲"
    item 3 "网卡加速（fq + offload）"
    item 4 "查看生效值"
    item 5 "移除调优"
    item 6 "低内存优化（创建 swap）"
    sel c
    case $c in
      1)
        tune_apply "$(tune_buf_mb)"
        tune_nic
        tune_overrides
        pause
        ;;
      2)
        choose mb "UDP 缓冲上限" "8 MB（低配）" "16 MB（默认）" "32 MB（较高带宽）" "64 MB（高带宽）" || continue
        case $mb in
          1) mb=8 ;;
          2) mb=16 ;;
          3) mb=32 ;;
          4) mb=64 ;;
        esac
        tune_apply "$mb"
        tune_nic
        tune_overrides
        pause
        ;;
      3)
        tune_nic
        pause
        ;;
      4)
        screen "当前生效值"
        tune_show
        pause
        ;;
      5)
        if [ -f "$TUNE_CONF" ]; then
          rm -f "$TUNE_CONF"
          ok "已删除 $TUNE_CONF"
          tune_restore_defaults
        else
          inf "未找到 $TUNE_CONF"
        fi
        ;;
      6)
        menu_swap
        pause
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 状态与启动辅助 ────────────────────────────────────────────────────────
cpu_accel_text() { # 依据 CPU 指令集判断硬件加速能力
  local f
  f=$(grep -m1 -E '^(flags|Features)' /proc/cpuinfo 2>/dev/null || true)
  if printf '%s' "$f" | grep -qw avx512bw && printf '%s' "$f" | grep -qw gfni && printf '%s' "$f" | grep -qw vaes; then
    printf 'AVX-512 + GFNI + VAES（顶级硬件加速）'
  elif printf '%s' "$f" | grep -qw avx2; then
    printf 'AVX2 硬件加速'
  elif printf '%s' "$f" | grep -qw asimd; then
    printf 'ARM64 NEON 硬件加速'
  else
    printf '通用指令集'
  fi
}

port_busy_by_other() { # 端口是否被其他进程占用（参数：端口 协议）→ 0 占用
  local p=$1 proto=${2:-udp}
  command -v ss >/dev/null 2>&1 || return 1
  ss -H -l"${proto}"np 2>/dev/null | grep -E "(:|\])${p}[[:space:]]" | grep -vq 'tsubasa' || return 1
  return 0
}

port_conflict_warn() { # 启动前提示端口占用，仅提示（参数：监听地址 传输方式）
  local l=$1 tr=${2:-udp} p
  while IFS= read -r p; do
    if port_busy_by_other "$p" udp; then
      warn "UDP 端口 $p 已被其他进程监听，启动后可能冲突"
    fi
    if [ "$tr" != udp ] && port_busy_by_other "$p" tcp; then
      warn "TCP 端口 $p 已被其他进程监听（transport=$tr 会用到 TCP），启动后可能冲突"
    fi
  done < <(listen_ports "$l")
  return 0
}

verify_listen() { # 启动后确认监听端口已在监听，仅提示（参数：角色）
  local role=$1 cfg l p proto
  command -v ss >/dev/null 2>&1 || return 0
  cfg=$(role_cfg "$role")
  l=$(cget "$cfg" listen '')
  proto=udp
  if [ "$role" = tun-server ]; then
    [ "$(cget "$cfg" transport udp)" = udp ] || proto="udp|tcp"
  fi
  while IFS= read -r p; do
    if ! ss -H -lunp 2>/dev/null | grep -E "(:|\])${p}[[:space:]]" | grep -q tsubasa; then
      if [ "$proto" = udp ] || ! ss -H -ltnp 2>/dev/null | grep -E "(:|\])${p}[[:space:]]" | grep -q tsubasa; then
        warn "未检测到端口 $p 在监听（可能仍在启动）"
      fi
    fi
  done < <(listen_ports "$l")
  return 0
}

uninstall_all() { # 完全卸载（服务 + 内核 + 配置 + 调优 + swap + 防火墙规则 + 日志）
  local role
  for role in tun-server server middle; do fw_remove_role "$role"; done
  remove_units
  remove_bins
  rm -f "$TUNE_CONF"
  tune_restore_defaults
  rm -rf "$DIR"
  rm -f /etc/sysctl.d/99-tsubasa-swap.conf /var/log/tsubasa-*.log /run/tsubasa-*.pid /run/tsubasa-control.sock 2>/dev/null || true
  rm -f /usr/local/bin/tsubasa.sh 2>/dev/null || true
  nft_cleanup_tsubasa
  if [ "$INIT" = openrc ] && id tsubasa >/dev/null 2>&1; then
    deluser tsubasa >/dev/null 2>&1 || true
    delgroup tsubasa >/dev/null 2>&1 || true
  fi
  if grep -q '^/swapfile .*# tsubasa' /etc/fstab 2>/dev/null; then
    swapoff /swapfile 2>/dev/null || true
    rm -f /swapfile
    sed -i '\|^/swapfile .*# tsubasa|d' /etc/fstab
    sysctl -q -w vm.swappiness=60 vm.page-cluster=3 >/dev/null 2>&1 || true
    ok "已移除 /swapfile（swap）"
  fi
}

# ── 主菜单 ────────────────────────────────────────────────────────────────
role_line() { # 主菜单角色行（参数：序号 角色 显示名）
  local num=$1 role=$2 label=$3 st info='' f svc
  f=$(role_cfg "$role")
  svc=$(role_svc "$role")
  if role_configured "$role"; then
    st=$(svc_state_text "$svc")
    if [ "$role" = tun-client ]; then
      info=$(cget "$f" server '')
      [ -n "$info" ] || info=$(cget "$f" via '')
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
  printf '%s%2s%s ' "$C" "$num" "$N"
  padw "$label" 16
  printf ' %s%s\n' "$st" "${info:+ ${D}· $info${N}}"
}

ip_mode_text() { # 当前 IP 协议模式（tun-server / tun-client）
  local addr listen host v6=0
  [ -f "$TUN_CFG" ] || {
    printf '未配置'
    return 0
  }
  addr=$(cget "$TUN_CFG" tun-addr '')
  listen=$(cget "$TUN_CFG" listen '')
  host=${listen%:*}
  [[ $addr == *:* ]] && v6=1
  if [ "$(tun_mode)" = server ]; then
    if [ "$host" = "[::]" ]; then
      if [ $v6 = 1 ]; then printf '双栈（监听 [::]）'; else printf '仅 IPv6 监听'; fi
    elif [ "$host" = "0.0.0.0" ]; then
      printf '仅 IPv4（监听 0.0.0.0）'
    else
      if [ $v6 = 1 ]; then printf '双栈'; else printf '仅 IPv4'; fi
    fi
  else
    if [ $v6 = 1 ]; then printf '双栈（含 IPv6 地址）'; else printf '仅 IPv4'; fi
  fi
}

fw_status_text() { # 防火墙状态文字
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    printf 'ufw 已启用'
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    printf 'firewalld 运行中'
  elif command -v nft >/dev/null 2>&1; then
    printf 'nftables（无 ufw/firewalld）'
  else
    printf '未检测到'
  fi
}

menu_status() { # 状态总览
  local role svc st line r
  screen "状态总览"
  get_ip
  kv "内核版本" "tsubasa $(core_version 2>/dev/null | sed 's/^$/未知/')"
  kv "公网地址" "IPv4 ${IP4:-—} · IPv6 ${IP6:-—}"
  kv "IP 协议模式" "$(ip_mode_text)"
  kv "CPU 加速" "$(cpu_accel_text)"
  hr
  for role in tun-server tun-client server client middle; do
    svc=$(role_svc "$role")
    if role_configured "$role"; then
      st=$(svc_state_text "$svc")
      case $role in
        tun-server)
          line="$(cget "$TUN_CFG" listen '') · $(cget "$TUN_CFG" transport udp)"
          if [ -n "$(cget "$TUN_CFG" control '')" ] && is_up tsubasa-tun; then
            line="$line · 在线 $(online_users | sed 's/^$/—/')"
          fi
          ;;
        tun-client) line="$(cget "$TUN_CFG" server '')$(cget "$TUN_CFG" via '')" ;;
        server) line="$(cget "$SRV_CFG" listen '') → $(cget "$SRV_CFG" upstream '')" ;;
        client) line="$(cget "$CLIENT_CFG" listen '') → $(cget "$CLIENT_CFG" server '')" ;;
        middle) line="$(cget "$MID_CFG" listen '') → $(cget "$MID_CFG" next '')" ;;
      esac
      kv "$(role_name "$role")" "$st ${D}· $line${N}"
    else
      kv "$(role_name "$role")" "${D}未配置${N}"
    fi
  done
  hr
  kv "UDP 缓冲上限" "$(human_bytes "$(cat /proc/sys/net/core/rmem_max 2>/dev/null || echo 0)")"
  kv "拥塞控制 / 队列" "$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo '?') / $(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo '?')"
  kv "防火墙" "$(fw_status_text)"
  r=0
  if command -v nft >/dev/null 2>&1; then r=$(nft list tables 2>/dev/null | grep -c tsubasa || true); fi
  kv "nft 表（tsubasa）" "$r 个"
  if [ -f "$TUNE_CONF" ]; then kv "调优配置" "$TUNE_CONF"; fi
  pause
}

menu_selfupdate() { # 脚本自更新
  local url=https://raw.githubusercontent.com/xpeb/tools/main/tsubasa.sh tmp
  screen "更新脚本"
  tmp=$(mktemp) || return 1
  if ! curl -fsSL -m 30 "$url" -o "$tmp"; then
    err "下载失败：$url"
    rm -f "$tmp"
    pause
    return 1
  fi
  if ! bash -n "$tmp"; then
    err "下载的脚本语法检查失败，已放弃"
    rm -f "$tmp"
    pause
    return 1
  fi
  if cmp -s "$tmp" "${BASH_SOURCE[0]}" 2>/dev/null; then
    ok "当前脚本已是最新版本"
    rm -f "$tmp"
    pause
    return 0
  fi
  install -m 755 "$tmp" /usr/local/bin/tsubasa.sh 2>/dev/null || cp -f "$tmp" /usr/local/bin/tsubasa.sh
  chmod 755 /usr/local/bin/tsubasa.sh 2>/dev/null || true
  if [ -f "$0" ] && [ -w "$0" ] && [ "$0" != /usr/local/bin/tsubasa.sh ]; then
    cp -f "$tmp" "$0" 2>/dev/null || true
  fi
  rm -f "$tmp"
  ok "已更新脚本：/usr/local/bin/tsubasa.sh（$(wc -l </usr/local/bin/tsubasa.sh | tr -d ' ') 行）"
  if yn "立即用新版本重新进入菜单？" y; then exec bash /usr/local/bin/tsubasa.sh; fi
  pause
}

menu_main() { # 主菜单
  local c
  while :; do
    screen
    role_line 1 tun-server "出口服务端"
    role_line 2 tun-client "VPN 客户端"
    role_line 3 server "UDP 转发服务端"
    role_line 4 client "UDP 转发客户端"
    role_line 5 middle "中继节点"
    hr
    item 6 "服务管理"
    item 7 "状态总览"
    item 8 "更新内核"
    item 9 "系统优化"
    item 10 "更新脚本"
    item 11 "卸载" "$R"
    sel c 退出
    case $c in
      1) role_menu tun-server ;;
      2) role_menu tun-client ;;
      3) role_menu server ;;
      4) role_menu client ;;
      5) role_menu middle ;;
      6) menu_services ;;
      7) menu_status ;;
      8) menu_update ;;
      9) menu_tune ;;
      10) menu_selfupdate ;;
      11) menu_uninstall ;;
      0) exit 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

main() { # 入口
  trap on_int INT
  [ -t 0 ] || {
    echo "请在终端中运行：bash $CORE_SCRIPT"
    exit 1
  }
  detect
  deps
  if [ ! -x "$BIN_DIR/tsubasa-tun" ]; then
    screen "安装"
    say "未安装 tsubasa"
    yn "下载安装最新版本？" y || exit 0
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
  menu_main
}

main "$@"
