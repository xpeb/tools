#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════
# xray-core.sh — xray-core 一键脚本（单文件，无外部依赖）
#   上半部分：通用（UI · 校验 · 服务 · 证书 · 监听/出口 · nft 转发 · 防护 · 送中 · 菜单）
#   下半部分：xray-core 适配（路径 · jq 访问器 JQ_IB · 安装 · 配置差异 · 钩子）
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
ACME_TAG=3.1.8
ACME_SHA256=b605e8d65db2002d4c54d1f065d67c3317b7758cf1fe2ebb61bbefc5635d2c7b

# ── 通用状态 ──
PM=
INIT=
ARCH=
IP4=
IP6=
IPDONE=
XVER=
PICKED=
HRS=
BUF=
CERT_DOMAIN=
RPRIV=
RPUB=
EDIT_OPTS=()
EDIT_ACTS=()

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

urlenc() { jq -rn --arg s "$1" '$s|@uri'; }

wlen() {
  local s=$1 b
  b=$(
    LC_ALL=C
    printf '%s' "${#s}"
  )
  echo $((${#s} + (b - ${#s}) / 2))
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

choose_map() { # $1=输出变量 $2=标题 其余="显示名|值"
  local __out=$1 __title=$2 __spec __c __labels=() __vals=()
  shift 2
  for __spec in "$@"; do
    __labels+=("${__spec%%|*}")
    __vals+=("${__spec#*|}")
  done
  choose __c "$__title" "${__labels[@]}" || return 1
  printf -v "$__out" '%s' "${__vals[$((__c - 1))]}"
}

sel() {
  local __v
  item 0 "${2:-返回}"
  ask "$1" "请选择" 0
  __v=${!1}
  [[ $__v =~ ^[0-9]{1,4}$ ]] && printf -v "$1" '%d' "$((10#$__v))"
  return 0
}

screen() {
  local name=$CORE_NAME ver=$XVER cnt=0 ports='' mode='' notice=$BUF hdr out
  BUF=
  cls
  if [ -f "$CFG" ]; then
    {
      IFS= read -r cnt
      IFS= read -r ports
    } < <(jq -r "$JQ_IB"'
      [(cfg_list|length),
       ([cfg_list[] | ib_port] as $ps
        | if ($ps|length) > 3 then ($ps[0:3] | map(tostring) | join(", ")) + " 等 " + (($ps|length)|tostring) + " 个"
          else $ps | map(tostring) | join(", ") end)] | .[]' "$CFG" 2>/dev/null)
    [[ $cnt =~ ^[0-9]+$ ]] || cnt=0
  fi
  mode=$(listen_label "$(cur_listen)")
  hdr="$name"
  out="${B}${name}${N}"
  if [ -n "$ver" ]; then
    hdr+=" v$ver"
    out+=" ${D}v$ver${N}"
  fi
  if is_up 2>/dev/null; then
    hdr+=" ● 运行中"
    out+=" ${G}●${N} 运行中"
  else
    hdr+=" ○ 已停止"
    out+=" ${R}○${N} 已停止"
  fi
  hdr+=" · 监听 $mode · 入站 $cnt"
  out+=" ${D}· 监听${N} $mode ${D}· 入站${N} $cnt"
  if [ -n "$ports" ]; then
    hdr+=" · 端口 $ports"
    out+=" ${D}· 端口${N} $ports"
  fi
  printf '%s\n' "$out"
  [ -n "${1:-}" ] && printf '%s› %s%s\n' "$D" "$1" "$N"
  mkhr "$(wlen "$hdr")"
  hr
  if [ -n "$notice" ]; then
    printf '%s' "$notice"
    hr
  fi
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
      err "不支持此系统"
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
    err "不支持的架构 $(uname -m)"
    exit 1
  }
}

pkg() {
  if [ "$PM" = apt ]; then
    apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=("${CORE_PKGS[@]}")
  for c in "${CORE_CMDS[@]}"; do command -v "$c" >/dev/null 2>&1 || need=1; done
  ip -V 2>&1 | grep -q iproute2 || need=1
  if [ "$INIT" = openrc ]; then
    pk+=(libcap-utils)
    command -v setcap >/dev/null 2>&1 || need=1
  fi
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

fetch_file() {
  local f=$1 t=$1.tmp u
  shift
  for u; do
    if curl -fsSL --retry 2 --retry-delay 1 -m300 "$u" -o "$t" 2>/dev/null && [ -s "$t" ] && mv -f "$t" "$f"; then return 0; fi
  done
  rm -f "$t"
  return 1
}

refresh_ver() { XVER=$(core_version 2>/dev/null); }

# ── 用户与权限 ──
ensure_user() {
  local made_user=0 made_group=0 parent=${DIR%/*}
  [ -d "$parent" ] || install -d -m 755 "$parent"
  mkdir -p "$DIR"
  id "$USR" >/dev/null 2>&1 && return 0
  if [ "$PM" = apt ]; then
    if ! grep -q "^$USR:" /etc/group; then groupadd -r "$USR" && made_group=1; fi
    useradd -r -g "$USR" -M -d /nonexistent -s /usr/sbin/nologin "$USR" && made_user=1
  else
    if ! grep -q "^$USR:" /etc/group; then addgroup -S "$USR" && made_group=1; fi
    adduser -S -D -H -h /nonexistent -G "$USR" -s /sbin/nologin "$USR" && made_user=1
  fi
  if [ $made_user = 0 ]; then
    err "创建用户失败"
    exit 1
  fi
  echo user >>"$MARK"
  [ $made_group = 1 ] && echo group >>"$MARK"
  return 0
}

fix_perms() {
  local f
  id "$USR" >/dev/null 2>&1 || return 0
  [ -d "$DIR" ] || return 0
  chown root:"$USR" "$DIR" "$CERTS" 2>/dev/null
  chmod 750 "$DIR" "$CERTS" 2>/dev/null
  if [ -f "$CFG" ]; then
    chown root:"$USR" "$CFG"
    chmod 640 "$CFG"
  fi
  if [ -f "$META" ]; then
    chown root:root "$META"
    chmod 600 "$META"
  fi
  # chown 会清除 capability，仅属主不符时执行
  if [ -f "$BIN" ]; then
    [ "$(stat -c %U:%G "$BIN")" = root:root ] || chown root:root "$BIN"
    chmod 755 "$BIN"
  fi
  for f in "$CERTS"/*.crt "$CERTS"/*.key; do
    [ -f "$f" ] || continue
    chown root:"$USR" "$f"
    case $f in *.key) chmod 640 "$f" ;; *) chmod 644 "$f" ;; esac
  done
  [ -d "$ACME_HOME" ] && chmod 700 "$ACME_HOME"
  set_cap
  fix_perms_extra
}

set_cap() {
  [ "$INIT" = openrc ] || return 0
  [ -f "$BIN" ] || return 0
  command -v setcap >/dev/null 2>&1 || return 0
  getcap "$BIN" 2>/dev/null | grep -q cap_net_bind_service && return 0
  setcap cap_net_bind_service=+ep "$BIN" 2>/dev/null \
    || warn "setcap 失败，无法监听 <1024 端口"
}

# ── 服务管理（systemd / OpenRC） ──
svc_write() {
  if [ "$INIT" = systemd ]; then
    cat >/etc/systemd/system/$SVC.service <<EOF
[Unit]
Description=$CORE_DESC Service
Documentation=$CORE_DOC
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=$USR
Group=$USR
ExecStart=$BIN $SVC_ARGS
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 /etc/systemd/system/$SVC.service
    systemctl daemon-reload
  else
    cat >/etc/init.d/$SVC <<EOF
#!/sbin/openrc-run
name="$SVC"
description="$CORE_DESC Service"
command="$BIN"
command_args="$SVC_ARGS"
command_user="$USR:$USR"
command_background=true
pidfile="/run/$SVC.pid"
rc_ulimit="-n 1048576"

depend() {
	need net
	after firewall
}
EOF
    chmod 755 /etc/init.d/$SVC
  fi
}

# systemd / OpenRC 统一分派：$1=start|stop|restart|enable|disable|up|logs|tail
# 第二个参数可指定服务名（默认 $SVC；转发规则用 $NFT_SVC）
init_do() {
  local a=$1 u=${2:-$SVC}
  case $INIT in
    systemd)
      case $a in
        start | stop | restart) systemctl "$a" "$u" >/dev/null 2>&1 ;;
        enable) systemctl enable "$u" >/dev/null 2>&1 ;;
        disable) systemctl disable "$u" >/dev/null 2>&1 ;;
        up) systemctl is-active --quiet "$u" 2>/dev/null ;;
        logs) journalctl -u "$u" -n 20 -f --no-pager ;;
        tail) journalctl -u "$u" -n 15 --no-pager 2>/dev/null ;;
      esac
      ;;
    openrc)
      case $a in
        start | stop | restart) rc-service "$u" "$a" >/dev/null 2>&1 ;;
        enable) rc-update add "$u" default >/dev/null 2>&1 ;;
        disable) rc-update del "$u" default >/dev/null 2>&1 ;;
        up) rc-service "$u" status 2>/dev/null | grep -q started ;;
        logs) dim "OpenRC 不记录日志" ;;
        tail) dim "OpenRC 不记录日志，可运行 $BIN $SVC_ARGS 查看输出" ;;
      esac
      ;;
  esac
}

svc() { init_do "$1"; }
svc_enable() { init_do enable; }
svc_disable() { init_do disable; }
is_up() { init_do up; }
svc_log_tail() { init_do tail; }

logs_live() {
  dim "正在查看实时日志，按 Ctrl-C 返回"
  trap ':' INT
  init_do logs
  trap on_int INT
}

svc_status() {
  local out en
  out=$(rc-service "$SVC" status 2>&1)
  printf '%s\n' "$out" | pipe_say
  en=$(rc-update show default 2>/dev/null | awk -v s="$SVC" '$1==s{f=1} END{print (f?"已启用":"未启用")}')
  rule
  kv 自启动 "$en"
}

reload() {
  local mode=${1:-restart} n i
  n=$(n_inb)
  [[ $n =~ ^[0-9]+$ ]] || {
    err "读取配置失败"
    return 1
  }
  if [ "$n" -eq 0 ]; then
    if [ "$mode" = start ]; then
      err "暂无入站，无法启动"
      return 1
    fi
    svc stop
    svc_disable
    inf "暂无入站"
    return 0
  fi
  if [ "$mode" = keep ]; then
    is_up || {
      inf "配置已保存（服务当前未启动）"
      return 0
    }
    mode=restart
  fi
  svc_enable
  svc "$mode" || warn "服务重启命令返回异常"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    sleep 0.3
    if is_up; then
      ok "运行中"
      return 0
    fi
  done
  err "启动失败"
  svc_log_tail | pipe_say
  return 1
}

latest_tag() {
  local t
  t=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' https://github.com/$CORE_REPO/releases/latest 2>/dev/null | sed 's#.*/##')
  [[ $t == v* ]] || return 1
  echo "$t"
}

# ── 配置提交与 META ──
n_inb() { jq "$JQ_IB"'cfg_list|length' "$CFG" 2>/dev/null; }

cfg_commit() {
  local t=$DIR/new.json out old
  printf '%s\n' "$1" | jq "$CFG_TIDY"' cfg_tidy' >"$t" 2>/dev/null || {
    err "JSON 无效"
    rm -f "$t"
    return 1
  }
  if ! out=$(cfg_check_tmp "$t" 2>&1); then
    err "配置校验失败"
    printf '%s\n' "$out" | tail -n 8 | pipe_say
    rm -f "$t"
    return 1
  fi
  old=$(cat "$CFG" 2>/dev/null || true)
  [ -f "$CFG" ] && cp -p "$CFG" "$CFG.bak"
  cfg_install "$t" || {
    err "保存失败"
    return 1
  }
  fix_perms
  if ! out=$(reload keep 2>&1); then
    if [ -n "$old" ]; then
      printf '%s\n' "$old" >"$CFG"
      cfg_resync >/dev/null 2>&1 || true
      fix_perms
      reload >/dev/null 2>&1 || warn "原配置恢复后服务仍无法启动，请检查"
      err "配置应用失败，已回滚"
    else
      err "配置应用失败"
    fi
    printf '%s\n' "$out" >&2
    return 1
  fi
}

jq_commit() {
  local n
  n=$(jq "$@" "$CFG") || {
    err "配置生成失败"
    return 1
  }
  cfg_commit "$n"
}

meta_edit() {
  if jq "$@" "$META" >"$META.tmp" && [ -s "$META.tmp" ]; then mv -f "$META.tmp" "$META"; else
    rm -f "$META.tmp"
    return 1
  fi
}

meta_set() { meta_edit --arg t "$1" --argjson m "$2" '.[$t]=$m'; }

meta_del() { meta_edit --arg t "$1" 'del(.[$t])'; }

meta_move() {
  [ "$1" != "$2" ] || return 0
  jq -e --arg t "$1" 'has($t)' "$META" >/dev/null 2>&1 || return 0
  meta_edit --arg o "$1" --arg n "$2" 'if has($o) then .[$n]=.[$o] | del(.[$o]) else . end'
}

# ── 端口与端口跳跃 ──
port_used() {
  local h st='' k=udp
  h=$(printf ':%04X' "$1")
  [ "$2" = tcp ] && {
    st=0A
    k=tcp
  }
  { cat "/proc/net/$k" "/proc/net/${k}6" 2>/dev/null; } \
    | awk -v h="$h" -v st="$st" 'substr($2,length($2)-4)==h && (st=="" || $4==st) {f=1} END{exit !f}'
}

port_busy() {
  local p=$1 k=$2 q=${3:-} e h
  while read -r e; do
    [ -z "$e" ] && continue
    if [ "$e" = both ] || [ "$k" = both ] || [ "$e" = "$k" ]; then
      [ -n "$q" ] || bad "端口 $p 已被入站使用"
      return 0
    fi
  done < <(jq -r --argjson p "$p" "$JQ_IB"'cfg_list[]|select(ib_port==$p)|ib_port_kind' "$CFG")
  while read -r h; do
    [ -n "$h" ] || continue
    if [ "$k" != tcp ] && hop_has_port "$h" "$p"; then
      [ -n "$q" ] || bad "端口 $p 在端口跳跃范围内"
      return 0
    fi
  done < <(jq -r 'to_entries[] | select(.value|type=="object") | .value.hop // empty' "$META" 2>/dev/null)
  if [ -f "$RELAY_CONF" ] && awk -v p="$p" -v k="$k" 'NF==4 && $2==p && ($1==k || $1=="both" || k=="both"){f=1} END{exit !f}' "$RELAY_CONF"; then
    [ -n "$q" ] || bad "端口 $p 已被转发规则使用"
    return 0
  fi
  if [ "$k" != udp ] && port_used "$p" tcp; then
    [ -n "$q" ] || bad "TCP $p 已占用"
    return 0
  fi
  if [ "$k" != tcp ] && port_used "$p" udp; then
    [ -n "$q" ] || bad "UDP $p 已占用"
    return 0
  fi
  return 1
}

port_switch_free() { # $1=tag $2=port $3=kind：切换端口占用类型前的冲突检查
  local tag=$1 port=$2 kind=$3 e h
  while read -r e; do
    [ -n "$e" ] || continue
    if [ "$e" = both ] || [ "$e" = "$kind" ]; then
      err "端口 $port 已被其他入站使用"
      return 1
    fi
  done < <(jq -r --arg t "$tag" --argjson p "$port" "$JQ_IB"'cfg_list[]|select(it!=$t and ib_port==$p)|ib_port_kind' "$CFG")
  if [ -f "$RELAY_CONF" ] && awk -v p="$port" -v k="$kind" 'NF==4 && $2+0==p && ($1==k || $1=="both"){f=1} END{exit !f}' "$RELAY_CONF"; then
    err "端口 $port 已被转发规则使用"
    return 1
  fi
  if [ "$kind" != tcp ] && port_used "$port" udp; then
    err "UDP $port 已占用"
    return 1
  fi
  if [ "$kind" != udp ] && port_used "$port" tcp; then
    err "TCP $port 已占用"
    return 1
  fi
  if [ "$kind" = udp ]; then
    while read -r h; do
      [ -n "$h" ] && hop_has_port "$h" "$port" && {
        err "端口 $port 在端口跳跃范围内"
        return 1
      }
    done < <(jq -r 'to_entries[] | select(.value|type=="object") | .value.hop // empty' "$META" 2>/dev/null)
  fi
  return 0
}

ask_port() {
  local p d=$3 cur=${4:-} kl hint
  case $2 in tcp) kl=TCP ;; udp) kl=UDP ;; *) kl=TCP+UDP ;; esac
  hint="端口${D}（${kl}，0=返回）${N}"
  [ -n "$cur" ] || while port_busy "$d" "$2" q; do d=$((RANDOM % 50000 + 10000)); done
  while :; do
    ask p "$hint" "$d"
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]] || [ "$((10#$p))" -lt 1 ] || [ "$((10#$p))" -gt 65535 ]; then
      bad "端口需为 1-65535"
      continue
    fi
    p=$((10#$p))
    if [ "$p" != "$cur" ] && port_busy "$p" "$2"; then continue; fi
    printf -v "$1" '%s' "$p"
    return 0
  done
}

ask_new_port() { ask_port "$1" "$2" "$3" "$3"; }

valid_hop() {
  local r=$1 a b
  [[ $r =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]] || return 1
  a=$((10#${BASH_REMATCH[1]}))
  b=$((10#${BASH_REMATCH[2]}))
  [ "$a" -ge 1 ] && [ "$b" -le 65535 ] && [ "$a" -lt "$b" ]
}

hop_has_port() {
  local a=${1%-*} b=${1#*-} p=$2
  [ "$p" -ge "$a" ] && [ "$p" -le "$b" ]
}

hop_rules() {
  jq -rs "$JQ_IB"'
    (.[1] // {}) as $m
    | (.[0]|cfg_list)[] | select(ib_hop_kind) as $i
    | ($m[$i|it].hop // "") as $h
    | select($h != "")
    | "\($h) \(ib_port) \($i|it) \(ib_listen)"' "$CFG" "$META" 2>/dev/null
}

hop_count() { hop_rules | grep -c . || true; }

hop_udp_used() { # 范围内是否有系统已占用的 UDP 端口（仅提示）
  local ha hb
  ha=$(printf '%04X' "$1")
  hb=$(printf '%04X' "$2")
  cat /proc/net/udp /proc/net/udp6 2>/dev/null \
    | awk -v a="$ha" -v b="$hb" 'FNR>1 { p=substr($2,length($2)-3); if (p>=a && p<=b) { print p; exit } }' | grep -q .
}

hop_conflict() {
  local tag=$1 port=$2 r=$3 a=${3%-*} b=${3#*-} t p h
  hop_has_port "$r" "$port" && {
    bad "范围不能包含当前监听端口 $port"
    return 0
  }
  while IFS=$'\t' read -r t p; do
    [ -n "$t" ] || continue
    [ "$t" = "$tag" ] && continue
    if [ "$p" -ge "$a" ] && [ "$p" -le "$b" ]; then
      bad "范围包含入站 $t 的端口 $p"
      return 0
    fi
  done < <(jq -r "$JQ_IB"'cfg_list[] | select(ib_port_kind != "tcp") | "\(it)\t\(ib_port)"' "$CFG" 2>/dev/null)
  while IFS=$'\t' read -r t h; do
    if [ -z "$t" ] || [ -z "$h" ]; then continue; fi
    [ "$t" = "$tag" ] && continue
    if [ "$a" -le "${h#*-}" ] && [ "${h%-*}" -le "$b" ]; then
      bad "范围与入站 $t 的端口跳跃重叠"
      return 0
    fi
  done < <(jq -r 'to_entries[] | select(.value|type=="object") | "\(.key)\t\(.value.hop // "")"' "$META" 2>/dev/null)
  if [ -f "$RELAY_CONF" ] && awk -v a="$a" -v b="$b" 'NF==4 && ($1=="udp"||$1=="both") && $2+0>=a && $2+0<=b {f=1} END{exit !f}' "$RELAY_CONF"; then
    bad "范围与转发规则冲突"
    return 0
  fi
  hop_udp_used "$a" "$b" && warn "范围 $r 内已有系统 UDP 监听，可能被重定向"
  return 1
}

# ── 域名与证书 ──
gen_reality() {
  local o
  o=$(core_gen_keypair 2>&1) || return 1
  RPRIV=$(awk -F': *' '/^PrivateKey/{print $2; exit}' <<<"$o" | tr -d '[:space:]')
  RPUB=$(awk -F': *' "$CORE_PUBKEY_RE"'{print $2; exit}' <<<"$o" | tr -d '[:space:]')
  [ -n "$RPRIV" ] && [ -n "$RPUB" ]
}

valid_name() { [[ $1 =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }

clean_domain() {
  local d=$1
  d=${d#*://}
  d=${d%%/*}
  d=${d%%:*}
  valid_name "$d" || return 1
  printf '%s' "$d"
}

ask_clean_domain() { # $1=变量名 $2=提示 $3=默认值
  local d
  ask d "$2" "${3:-}"
  [ "$d" = 0 ] && return 1
  d=$(clean_domain "$d") || {
    err "域名无效"
    return 1
  }
  printf -v "$1" '%s' "$d"
}

ask_reality_site() {
  local d
  ask_clean_domain d "伪装域名${D}（TLS 1.3，0=返回）${N}" "addons.mozilla.org" || return 1
  gen_reality || {
    err "REALITY 密钥失败"
    return 1
  }
  R_DOMAIN=$d
  R_SID=$(openssl rand -hex 8)
}

ask_net_params() { # $1=传输方式 $2=路径变量 $3=gRPC 变量
  case $1 in
    ws) ask_ws_path "$2" || return 1 ;;
    httpupgrade) ask_ws_path "$2" "HTTPUpgrade 路径" || return 1 ;;
    xhttp) ask_ws_path "$2" "XHTTP 路径" || return 1 ;;
    grpc) ask_grpc_name "$3" || return 1 ;;
  esac
}

ask_domain() {
  local __d
  ask __d "域名${D}（0=返回）${N}" ""
  [ -n "$__d" ] && [ "$__d" != 0 ] || return 1
  valid_name "$__d" || {
    err "域名无效"
    return 1
  }
  printf -v "$1" '%s' "$__d"
}

cert_self() {
  local d=$1
  valid_name "$d" || {
    err "域名无效"
    return 1
  }
  if [ -f "$CERTS/$d.crt" ] && ! yn "覆盖 certs/$d.crt？旧链接将失效" n; then return 1; fi
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -keyout "$CERTS/$d.key" -out "$CERTS/$d.crt" -subj "/CN=$d" \
    -addext "subjectAltName=DNS:$d" >/dev/null 2>&1 || {
    err "生成失败"
    return 1
  }
  fix_perms
  ok "已生成 certs/$d.crt"
}

cert_import() {
  local d c k
  ask_domain d || return 1
  ask c "证书（fullchain）${D}（0=返回）${N}" ""
  [ "$c" = 0 ] && return 1
  ask k "私钥${D}（0=返回）${N}" ""
  [ "$k" = 0 ] && return 1
  if [ ! -f "$c" ] || [ ! -f "$k" ]; then
    err "文件不存在"
    return 1
  fi
  openssl x509 -in "$c" -noout 2>/dev/null || {
    err "证书格式无效"
    return 1
  }
  openssl x509 -in "$c" -noout -checkhost "$d" >/dev/null 2>&1 || {
    err "证书与域名 $d 不匹配"
    return 1
  }
  [ "$(openssl x509 -in "$c" -noout -pubkey 2>/dev/null)" = "$(openssl pkey -in "$k" -pubout 2>/dev/null)" ] \
    || {
      err "证书与私钥不匹配"
      return 1
    }
  if [ "$(readlink -f "$c" 2>/dev/null)" != "$(readlink -f "$CERTS/$d.crt" 2>/dev/null)" ]; then
    install -m 644 "$c" "$CERTS/$d.crt" || return 1
  fi
  if [ "$(readlink -f "$k" 2>/dev/null)" != "$(readlink -f "$CERTS/$d.key" 2>/dev/null)" ]; then
    install -m 600 "$k" "$CERTS/$d.key" || return 1
  fi
  CERT_DOMAIN=$d
  fix_perms
  ok "已导入 certs/$d.crt"
}

cert_acme() {
  local d=$1 e=$2 a=$ACME_HOME/acme.sh t out rl
  warn "域名需解析到本机，且 TCP 80 端口空闲"
  port_used 80 tcp && {
    err "TCP 80 已占用"
    return 1
  }
  dim "安装依赖…"
  if [ "$PM" = apt ]; then
    pkg socat cron || warn "依赖安装失败"
    systemctl enable --now cron >/dev/null 2>&1
  else
    pkg socat || warn "依赖安装失败"
    rc-update add crond default >/dev/null 2>&1
    rc-service crond start >/dev/null 2>&1
  fi
  if [ ! -x "$a" ]; then
    t=$(mktemp -d)
    curl -fsSL --retry 2 --retry-delay 1 -m60 "https://raw.githubusercontent.com/acmesh-official/acme.sh/$ACME_TAG/acme.sh" -o "$t/acme.sh" \
      || {
        err "下载 acme.sh 失败"
        rm -rf "$t"
        return 1
      }
    printf '%s  %s\n' "$ACME_SHA256" "$t/acme.sh" | sha256sum -c - >/dev/null 2>&1 \
      || {
        err "acme.sh SHA256 校验失败"
        rm -rf "$t"
        return 1
      }
    mkdir -p "$ACME_HOME"
    (cd "$t" && sh ./acme.sh --install --home "$ACME_HOME" --accountemail "$e" --noprofile >/dev/null 2>&1) \
      || {
        err "安装 acme.sh 失败"
        rm -rf "$t"
        return 1
      }
    rm -rf "$t"
  fi
  "$a" --home "$ACME_HOME" --set-default-ca --server letsencrypt >/dev/null 2>&1
  dim "申请证书…"
  out=$("$a" --home "$ACME_HOME" --issue -d "$d" --standalone --keylength ec-256 2>&1)
  if [ ! -f "$ACME_HOME/${d}_ecc/$d.cer" ]; then
    err "证书申请失败："
    printf '%s\n' "$out" | tail -n 6 | pipe_say
    return 1
  fi
  # 续期回调：恢复证书/私钥权限；Xray 不自动重载证书，需重启服务（ACME_RESTART=1）
  rl="chgrp $USR '$CERTS/$d.key'; chmod 640 '$CERTS/$d.key'; chmod 644 '$CERTS/$d.crt'"
  if [ "${ACME_RESTART:-0}" = 1 ]; then
    if [ "$INIT" = systemd ]; then
      rl+="; systemctl try-restart $SVC >/dev/null 2>&1"
    else
      rl+="; rc-service $SVC status >/dev/null 2>&1 && rc-service $SVC restart >/dev/null 2>&1"
    fi
  fi
  "$a" --home "$ACME_HOME" --install-cert -d "$d" --ecc \
    --fullchain-file "$CERTS/$d.crt" --key-file "$CERTS/$d.key" \
    --reloadcmd "$rl" >/dev/null 2>&1 \
    || {
      err "证书安装失败"
      return 1
    }
  fix_perms
  ok "证书已签发，已启用自动续期"
}

pick_cert() {
  local f c d e list=() opts=()
  CERT_DOMAIN=
  if [ "${1:-}" != new ]; then
    for f in "$CERTS"/*.crt; do [ -f "$f" ] && {
      d=${f##*/}
      list+=("${d%.crt}")
    }; done
    opts=("${list[@]}")
  fi
  opts+=("自签证书" "导入证书" "申请证书")
  choose c "选择证书" "${opts[@]}" || return 1
  if [ "$c" -le "${#list[@]}" ]; then
    CERT_DOMAIN=${list[$((c - 1))]}
  else
    case $((c - ${#list[@]})) in
      1)
        ask d "自签域名${D}（仅 SNI，0=返回）${N}" "bing.com"
        [ "$d" = 0 ] && return 1
        cert_self "$d" || return 1
        CERT_DOMAIN=$d
        ;;
      2) cert_import || return 1 ;;
      3)
        ask_domain d || return 1
        ask e "邮箱${D}（到期提醒，0=返回）${N}" "admin@$d"
        [ "$e" = 0 ] && return 1
        [[ $e =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || {
          err "邮箱无效"
          return 1
        }
        cert_acme "$d" "$e" || return 1
        CERT_DOMAIN=$d
        ;;
    esac
  fi
  return 0
}

cert_pin() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//; s/://g' | tr 'A-F' 'a-f'; }

cert_end() {
  openssl x509 -in "$1" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' \
    | awk '{printf "%s-%02d-%02d", $4, (index("JanFebMarAprMayJunJulAugSepOctNovDec",$1)+2)/3, $2}'
}

is_self() {
  local o
  o=$(openssl x509 -in "$1" -noout -issuer -subject 2>/dev/null) || return 1
  local i=${o#issuer=}
  i=${i%%$'\n'*}
  local s=${o#*subject=}
  [ -n "$i" ] && [ "$i" = "$s" ]
}

# ── 监听模式与出口优先 ──
cur_listen() {
  local m
  m=$(jq -r "$LMODE_DEF""$JQ_IB"'cfg_list[0] | if . == null then empty else lmode end' "$CFG" 2>/dev/null)
  [ -n "$m" ] || { has_v6_global && m=dual || m=v4; }
  echo "$m"
}

listen_label() { case $1 in v4) echo "仅 IPv4" ;; v6) echo "仅 IPv6" ;; *) echo "双栈" ;; esac }

egress_label() {
  case $1 in
    prefer4) echo "优先 IPv4" ;; prefer6) echo "优先 IPv6" ;;
    only4) echo "仅 IPv4" ;; only6) echo "仅 IPv6" ;;
    *) echo "默认（系统解析）" ;;
  esac
}

set_egress() {
  case $1 in
    prefer6) has_v6_global || warn "系统未启用全局 IPv6，将回落 IPv4" ;;
    only6) has_v6_global || {
      err "系统未启用全局 IPv6"
      return 1
    } ;;
  esac
  egress_apply "$1" || return 1
  ok "出口优先：$(egress_label "$1")"
  return 0
}

set_listen() {
  if [ "$1" = v6 ] && ! has_v6_global; then
    err "系统未启用全局 IPv6"
    return 1
  fi
  prep_listen "$1" || return 1
  jq_commit "$JQ_IB""cfg_list |= map($(listen_jq "$1"))" || return 1
  [ "$(hop_count)" -gt 0 ] && { relay_apply_rules >/dev/null 2>&1 || warn "端口跳跃规则更新失败"; }
  ok "监听：$(listen_label "$1")"
  [ "$1" = v6 ] && listen_v6_note
  return 0
}

# ── 入站编辑 ──
# 修改入站：适配层提供 edit_options / edit_summary / edit_<字段>
edit_menu() { # $1=tag
  local tag=$1 f edited=0
  PICKED=$tag
  while :; do
    edit_options "$tag" || {
      err "入站不存在"
      return 1
    }
    screen "修改入站 · $tag"
    edit_summary "$tag"
    choose f "修改项目" "${EDIT_OPTS[@]}" || break
    "edit_${EDIT_ACTS[$((f - 1))]}" "$tag" || continue
    tag=$PICKED
    edited=1
  done
  PICKED=$tag
  if [ $edited = 1 ]; then
    show_link "$tag"
    pause
  fi
  return 0
}

# 入站字段：改端口（同步标签与跳跃规则）
edit_port() {
  local tag=$1 port portk newport newtag
  IFS='|' read -r port portk < <(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(it==$t)|"\(ib_port)|\(ib_port_kind)"' "$CFG")
  ask_new_port newport "$portk" "$port" || return 1
  [ "$newport" = "$port" ] && {
    inf "未更改"
    return 1
  }
  newtag=$tag
  case $tag in *-"$port") newtag="${tag%-"$port"}-$newport" ;; esac
  if [ "$newtag" != "$tag" ] && jq -e --arg t "$newtag" "$JQ_IB"'cfg_list|any(it==$t)' "$CFG" >/dev/null 2>&1; then
    err "标签 $newtag 已存在"
    return 1
  fi
  jq_commit --arg old "$tag" --arg new "$newtag" --argjson np "$newport" "$JQ_IB"'
    cfg_list |= map(if it==$old then it=$new | ib_set_port($np) else . end)' || return 1
  [ "$newtag" != "$tag" ] && meta_move "$tag" "$newtag"
  PICKED=$newtag
  if [ -n "$(jq -r --arg t "$newtag" '.[$t].hop // empty' "$META" 2>/dev/null)" ]; then
    relay_apply_rules >/dev/null 2>&1 || warn "端口跳跃规则更新失败"
  fi
  ok "端口已更新"
}

# 入站字段：更换证书
edit_cert() {
  local tag=$1
  pick_cert || return 1
  jq_commit --arg t "$tag" --arg c "$CERTS/$CERT_DOMAIN.crt" --arg k "$CERTS/$CERT_DOMAIN.key" "$JQ_IB"'
    cfg_list |= map(if it==$t then ib_set_cert($c;$k) else . end)' || return 1
  ok "证书已更换"
}

# 入站字段：重置 UUID
edit_uuid() {
  local tag=$1 id
  yn "确认重置 UUID？旧 UUID 将立即失效" n || return 1
  id=$(cat /proc/sys/kernel/random/uuid)
  jq_commit --arg t "$tag" --arg v "$id" "$JQ_IB"'cfg_list |= map(if it==$t then ib_set_uuid($v) else . end)' || return 1
  ok "UUID 已重置"
}

# 入站字段：重置密码 / PSK（Shadowsocks 按加密方式决定长度）
edit_pw() {
  local tag=$1 method kind n pw
  yn "确认重置密码？旧密码将立即失效" n || return 1
  kind=$(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(it==$t)|ib_pw_kind' "$CFG" 2>/dev/null)
  if [ "$kind" = uuid ]; then
    pw=$(cat /proc/sys/kernel/random/uuid)
  else
    method=$(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(it==$t)|ib_method' "$CFG")
    if [ -n "$method" ] && [ "$method" != null ]; then
      case $method in *aes-128*) n=16 ;; *) n=32 ;; esac
      pw=$(openssl rand -base64 "$n")
    else
      pw=$(openssl rand -hex 16)
    fi
  fi
  jq_commit --arg t "$tag" --arg p "$pw" "$JQ_IB"'cfg_list |= map(if it==$t then ib_set_pw($p) else . end)' || return 1
  ok "认证信息已重置"
}

# 入站字段：修改 Shadowsocks 加密方式（密码按新密钥长度重置）
ss_key_len() {
  case $1 in
    2022-blake3-aes-128-gcm) echo 16 ;;
    *) echo 32 ;;
  esac
}

edit_method() {
  local tag=$1 cur m pw
  cur=$(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(it==$t)|ib_method // ""' "$CFG" 2>/dev/null)
  choose_map m "加密方式" "2022-blake3-aes-128-gcm|2022-blake3-aes-128-gcm" "2022-blake3-aes-256-gcm|2022-blake3-aes-256-gcm" "2022-blake3-chacha20-poly1305|2022-blake3-chacha20-poly1305" || return 1
  [ "$m" = "$cur" ] && {
    inf "未更改"
    return 1
  }
  pw=$(openssl rand -base64 "$(ss_key_len "$m")")
  jq_commit --arg t "$tag" --arg m "$m" --arg p "$pw" "$JQ_IB"'cfg_list |= map(if it==$t then ib_set_method($m) | ib_set_pw($p) else . end)' || return 1
  ok "加密方式已更新，密码已重置"
}

# 入站字段：端口跳跃（Hysteria2）
edit_hop() {
  local tag=$1 cur h prev port
  cur=$(jq -r --arg t "$tag" '.[$t].hop // ""' "$META" 2>/dev/null)
  port=$(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(it==$t)|ib_port' "$CFG")
  while :; do
    ask h "端口跳跃范围${D}（如 20000-50000，- 关闭，0=返回）${N}" "${cur:--}"
    [ "$h" = 0 ] && return 1
    [ "$h" = "-" ] && h=""
    if [ -z "$h" ] && [ -z "$cur" ]; then
      inf "未更改"
      return 1
    fi
    if [ -n "$h" ]; then
      if ! valid_hop "$h"; then
        bad "范围格式：起始-结束，如 20000-50000"
        continue
      fi
      hop_conflict "$tag" "$port" "$h" && continue
      nft_install || return 1
    fi
    prev=$(jq -c --arg t "$tag" '.[$t] // null' "$META") || return 1
    meta_edit --arg t "$tag" --arg h "$h" 'if $h == "" then (del(.[$t].hop) | (if .[$t] == {} then del(.[$t]) else . end)) else (.[$t] = ((.[$t] // {}) + {hop:$h})) end' || return 1
    if ! relay_apply_rules; then
      meta_edit --arg t "$tag" --argjson prev "$prev" 'if $prev == null then del(.[$t]) else .[$t]=$prev end' || true
      relay_apply_rules >/dev/null 2>&1 || true
      return 1
    fi
    ok "端口跳跃：${h:-已关闭}"
    return 0
  done
}

# ── 网络与防护菜单 ──
menu_net() {
  local c t lm=(dual v4 v6) eg=(default prefer4 prefer6 only4 only6)
  while :; do
    screen "网络与防护"
    row 监听模式 "$(listen_label "$(cur_listen)")"
    row 出口优先 "$(egress_label "$(egress_get)")"
    row 禁止大陆直连 "$(switch_label cn_enabled)"
    row "禁止 BT/PT" "$(switch_label bt_enabled)"
    row nftables "$(nft_state) · 端口跳跃 $(hop_count) · 转发规则 $(relay_count)"
    dim "出口优先仅作用于域名解析，直连 IP 不受影响"
    item 1 "监听模式"
    item 2 "出口优先"
    item 3 "禁止大陆直连"
    item 4 "禁止 BT/PT"
    item 5 "nftables 转发"
    sel c
    case $c in
      1) choose t "监听模式" "双栈" "仅 IPv4" "仅 IPv6" && set_listen "${lm[t - 1]}" ;;
      2) choose t "出口优先" "默认（系统解析）" "优先 IPv4" "优先 IPv6" "仅 IPv4" "仅 IPv6" && set_egress "${eg[t - 1]}" ;;
      3) if cn_enabled; then cn_set 0; else cn_set 1; fi ;;
      4) if bt_enabled; then bt_set 0; else bt_set 1; fi ;;
      5) menu_relay ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 入站管理菜单 ──
commit_inbound() {
  local new mode
  mode=$(cur_listen)
  prep_listen "$mode" || return 1
  new=$(jq --argjson i "$2" "$JQ_IB"'cfg_list += [$i | '"$(listen_jq "$mode")"']' "$CFG") || {
    err "配置生成失败"
    return 1
  }
  new=$(inb_after_add "$new") || return 1
  cfg_commit "$new" || return 1
  is_up || reload start
  [ "$3" = '{}' ] || meta_set "$1" "$3"
  show_link "$1" new
}

menu_add() {
  local c opts=() p
  screen "新增入站"
  for p in "${PROTOS[@]}"; do opts+=("${p%%:*}"); done
  choose c "协议类型" "${opts[@]}" || return
  "${PROTOS[$((c - 1))]#*:}"
}

inb_rows() { # 打印带序号的入站列表（不含返回项）
  jq -r "$JQ_IB"'cfg_list|to_entries[]|(.key+1) as $i|.value as $v|[ $i, ($v|it), ($v|ib_desc), ($v|"\(ib_port)/\(ib_port_disp)") ]|@tsv' "$CFG" \
    | while IFS=$'\t' read -r i t desc prt; do
      printf '%s%2s%s %-30s %s%s%s %s\n' "$C" "$i" "$N" "$t" "$D" "$desc" "$N" "$prt"
    done
}

menu_inbounds() { # 入站管理：列表 + 新增 + 单入站操作
  local c n tag
  while :; do
    n=$(n_inb)
    [[ $n =~ ^[0-9]+$ ]] || n=0
    screen "入站管理"
    if [ "$n" -eq 0 ]; then dim "暂无入站"; else inb_rows; fi
    item $((n + 1)) "新增入站"
    sel c
    if [ "$c" = 0 ]; then
      return 0
    elif [[ $c =~ ^[0-9]+$ ]] && [ "$c" -eq $((n + 1)) ]; then
      menu_add
      pause
    elif [[ $c =~ ^[0-9]+$ ]] && [ "$c" -ge 1 ] && [ "$c" -le "$n" ]; then
      tag=$(jq -r --argjson i "$((c - 1))" "$JQ_IB"'(cfg_list[$i]|it) // empty' "$CFG" 2>/dev/null)
      [ -n "$tag" ] && menu_inbound "$tag"
    else
      err "无效选择"
    fi
  done
}

menu_inbound() { # $1=tag：单入站操作
  local tag=$1 c
  while :; do
    screen "入站操作"
    row 名称 "$tag"
    edit_summary "$tag" || return 0
    item 1 "查看链接"
    item 2 "修改配置"
    item 3 "删除入站"
    sel c
    case $c in
      1)
        show_link "$tag"
        pause
        ;;
      2)
        edit_menu "$tag"
        tag=$PICKED
        ;;
      3)
        yn "确认删除 $tag？" n || continue
        jq_commit --arg t "$tag" "$JQ_IB"'del(cfg_list[]|select(it==$t))' || continue
        meta_del "$tag"
        relay_apply_rules >/dev/null 2>&1 || true
        ok "已删除"
        pause
        return 0
        ;;
      0) return 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 证书管理菜单 ──
cert_in_use() { # $1=证书路径：被任何入站引用则返回 0
  [ -n "$(jq -r --arg c "$1" "$CERT_REFS_JQ"'|index($c)//empty' "$CFG" 2>/dev/null)" ]
}

cert_refs() { # $1=证书路径：返回引用该证书的入站数
  jq -r --arg c "$1" "$CERT_REFS_JQ"'|map(select(.==$c))|length' "$CFG" 2>/dev/null || echo 0
}

menu_cert() {
  local c f d t any r
  while :; do
    screen "证书管理"
    any=0
    for f in "$CERTS"/*.crt; do
      [ -f "$f" ] || continue
      any=1
      d=${f##*/}
      d=${d%.crt}
      if is_self "$f"; then t=自签; else t=正式; fi
      r=$(cert_refs "$f")
      [[ $r =~ ^[0-9]+$ ]] && [ "$r" -gt 0 ] && t="$t · 使用中 ×$r"
      printf '%-26s %s到期 %s · %s%s\n' "$d" "$D" "$(cert_end "$f")" "$t" "$N"
    done
    [ $any = 1 ] || dim "暂无证书"
    item 1 "添加证书"
    item 2 "删除证书"
    sel c
    case $c in
      1) pick_cert new ;;
      2)
        local -a clist=() copts=() ci
        for f in "$CERTS"/*.crt; do
          [ -f "$f" ] || continue
          d=${f##*/}
          d=${d%.crt}
          clist+=("$d")
          if cert_in_use "$f"; then copts+=("$d（使用中）"); else copts+=("$d"); fi
        done
        [ ${#clist[@]} -gt 0 ] || {
          inf "暂无证书"
          continue
        }
        choose ci "选择要删除的证书" "${copts[@]}" || continue
        d=${clist[$((ci - 1))]}
        if cert_in_use "$CERTS/$d.crt"; then
          err "证书 $d 正被使用，请先更换引用它的入站"
          continue
        fi
        if yn "确认删除证书 $d？" n; then
          [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --home "$ACME_HOME" --remove -d "$d" --ecc >/dev/null 2>&1
          rm -rf "$ACME_HOME/${d}_ecc"
          rm -f "$CERTS/$d.crt" "$CERTS/$d.key"
          ok "已删除"
        fi
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 服务管理菜单 ──
menu_svc() {
  local c
  while :; do
    screen "服务管理"
    item 1 "启动服务"
    item 2 "停止服务"
    item 3 "重启服务"
    if [ "$INIT" = systemd ]; then item 4 "实时日志"; else item 4 "服务状态"; fi
    item 5 "更新内核"
    sel c
    case $c in
      1) reload start ;;
      2) if svc stop; then ok "已停止"; else err "停止失败"; fi ;;
      3) reload ;;
      4) if [ "$INIT" = systemd ]; then logs_live; else svc_status; fi ;;
      5)
        menu_update
        pause
        ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

restore_bin() { [ -s "$1" ] && { mv -f "$1" "$BIN"; fix_perms || true; }; }

menu_update() {
  local tag oldbin was_up=0
  screen "更新内核"
  tag=$(latest_tag) || {
    err "获取版本失败"
    return
  }
  refresh_ver
  if [ "$XVER" = "${tag#v}" ]; then
    ok "已是最新版本 v$XVER"
    return
  fi
  dim "v${XVER:-?} → $tag"
  oldbin=$DIR/.prev
  rm -f "$oldbin"
  if [ -f "$BIN" ]; then cp -p "$BIN" "$oldbin" || {
    err "备份旧内核失败"
    return
  }; fi
  is_up && was_up=1
  if ! $CORE_INSTALL "$tag"; then
    rm -f "$oldbin"
    return
  fi
  if ! cfg_check_tmp "$CFG" >/dev/null 2>&1; then
    restore_bin "$oldbin"
    err "新内核无法加载现有配置，已恢复原内核"
    return
  fi
  if svc_write && reload keep; then
    rm -f "$oldbin"
  else
    restore_bin "$oldbin"
    if [ $was_up = 1 ]; then reload >/dev/null 2>&1 || warn "回退后旧内核恢复失败"; fi
    err "更新后应用失败，已恢复原内核"
  fi
}

# ── 卸载 ──
acme_cron() { crontab -l 2>/dev/null | grep -qF "$ACME_HOME"; }

acme_cron_clean() {
  local rest
  acme_cron || return 0
  rest=$(crontab -l 2>/dev/null | grep -vF "$ACME_HOME")
  if [ -n "$rest" ]; then printf '%s\n' "$rest" | crontab -; else crontab -r >/dev/null 2>&1; fi
}

svc_unit_remove() { # 停用并移除本服务 unit
  init_do disable
  rm -f /etc/systemd/system/$SVC.service /etc/init.d/$SVC /run/$SVC.pid
  if [ "$INIT" = systemd ]; then
    systemctl daemon-reload
    systemctl reset-failed $SVC $NFT_SVC >/dev/null 2>&1
  fi
}

uninstall_full() { # 完全卸载：服务、内核、配置、证书、用户
  local rmuser=0 rmgroup=0 rmnft=0 left=0 p
  [ -f "$MARK" ] && grep -qx user "$MARK" && rmuser=1
  [ -f "$MARK" ] && grep -qx group "$MARK" && rmgroup=1
  [ -f "$NFT_MARK" ] && rmnft=1
  yn "确认完全卸载？将删除 $DIR（含配置、证书）" n || return
  svc stop
  relay_remove
  svc_unit_remove
  if [ $rmnft = 1 ]; then nft_pkg_remove || warn "卸载 nftables 失败"; fi
  [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --home "$ACME_HOME" --uninstall >/dev/null 2>&1
  acme_cron_clean
  rm -rf "$DIR"
  if [ $rmuser = 1 ]; then
    pkill -u "$USR" >/dev/null 2>&1
    sleep 1
    pkill -9 -u "$USR" >/dev/null 2>&1
    sleep 1
    if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi
    if id "$USR" >/dev/null 2>&1; then
      sleep 1
      if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi
    fi
  fi
  if [ $rmgroup = 1 ]; then
    if [ "$PM" = apt ]; then groupdel "$USR" >/dev/null 2>&1; else delgroup "$USR" >/dev/null 2>&1; fi
  fi
  for p in "$DIR" "$ACME_HOME" /etc/systemd/system/$SVC.service /etc/init.d/$SVC \
    /etc/systemd/system/$NFT_SVC.service /etc/init.d/$NFT_SVC \
    /run/$SVC.pid /run/$NFT_SVC.pid /etc/sysctl.d/99-$SVC-relay.conf; do
    [ -e "$p" ] && {
      warn "残留：$p"
      left=1
    }
  done
  if [ $rmuser = 1 ] && id "$USR" >/dev/null 2>&1; then
    warn "残留用户 $USR"
    left=1
  fi
  if [ $rmgroup = 1 ] && grep -q "^$USR:" /etc/group; then
    warn "残留用户组 $USR"
    left=1
  fi
  if [ $rmnft = 1 ] && nft_present && ! nft_used_elsewhere; then
    warn "残留 nftables"
    left=1
  fi
  if acme_cron; then
    warn "残留定时任务"
    left=1
  fi
  if [ $left = 0 ]; then ok "已完全卸载"; else err "有残留，请检查"; fi
  exit 0
}

uninstall_keep() { # 仅移除内核与服务，保留配置与证书
  yn "确认移除内核与服务？配置与证书保留在 $DIR" n || return
  svc stop
  relay_remove
  svc_unit_remove
  rm -f "$BIN" "$BIN.new" "$DIR/.prev"
  ok "已移除内核与服务，配置保留在 $DIR"
  inf "重新运行脚本可重新安装内核（沿用现有配置）"
  exit 0
}

menu_uninstall() {
  local c
  while :; do
    screen "卸载"
    row 内核 "$CORE_NAME${XVER:+ v$XVER}"
    row 配置 "$DIR"
    row 服务 "$SVC"
    [ -f "$MARK" ] && grep -qx user "$MARK" && row 用户 "$USR"
    [ -f "$NFT_MARK" ] && row nftables "由本脚本安装"
    acme_cron && row acme.sh "已设置自动续期"
    rule
    item 1 "完全卸载（含配置与证书）" "$R"
    item 2 "仅移除内核（保留配置）"
    sel c
    case $c in
      1) uninstall_full ;;
      2) uninstall_keep ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── nftables 管理 ──
nft_present() {
  hash -r 2>/dev/null
  command -v nft >/dev/null 2>&1
}

nft_install() {
  nft_present && return 0
  dim "安装 nftables…"
  pkg nftables || {
    err "安装 nftables 失败"
    return 1
  }
  nft_present || {
    err "未找到 nft"
    return 1
  }
  touch "$NFT_MARK"
}

nft_used_elsewhere() {
  local d
  for d in /usr/local/etc/*; do
    [ "$d" = "$DIR" ] && continue
    [ -f "$d/.nft-installed" ] && return 0
  done
  return 1
}

nft_pkg_remove() {
  nft_present || return 0
  if nft_used_elsewhere; then
    dim "其他脚本仍在使用 nftables，跳过卸载"
    return 0
  fi
  dim "卸载 nftables…"
  if [ "$PM" = apt ]; then
    apt-get purge -y nftables >/dev/null 2>&1 || apt-get remove --purge -y nftables >/dev/null 2>&1
  else
    apk del nftables >/dev/null 2>&1
  fi
  ! nft_present
}

nft_state() {
  if ! nft_present; then
    echo "未安装"
  elif nft list table ip "$NFT_TABLE" >/dev/null 2>&1 || nft list table ip6 "$NFT_TABLE" >/dev/null 2>&1; then
    printf '%s规则已加载%s' "$G" "$N"
  else echo "已安装 · 无规则"; fi
}

# ── 防护开关（大陆直连 / BT） ──
cn_enabled() { jq -e "$JQ_CN_ON" "$CFG" >/dev/null 2>&1; }

bt_enabled() { jq -e "$JQ_BT_ON" "$CFG" >/dev/null 2>&1; }

switch_label() { if "$1"; then printf '%s已开启%s' "$G" "$N"; else echo "已关闭"; fi; }

# ── nftables 转发 ──
# 内核 IP 转发：ipfwd <4|6> [on|off]，不传动作时输出当前值
ipfwd() {
  local f key
  if [ "$1" = 6 ]; then
    f=/proc/sys/net/ipv6/conf/all/forwarding
    key=net.ipv6.conf.all.forwarding
  else
    f=/proc/sys/net/ipv4/ip_forward
    key=net.ipv4.ip_forward
  fi
  case ${2:-get} in
    get) cat "$f" 2>/dev/null ;;
    off) echo 0 >"$f" 2>/dev/null ;;
    on)
      [ "$(cat "$f" 2>/dev/null)" = 1 ] && return 0
      command -v sysctl >/dev/null 2>&1 && sysctl -w "$key=1" >/dev/null 2>&1
      [ "$(cat "$f" 2>/dev/null)" = 1 ] || echo 1 >"$f" 2>/dev/null
      [ "$(cat "$f" 2>/dev/null)" = 1 ]
      ;;
  esac
}

relay_lines() { [ -f "$RELAY_CONF" ] && awk 'NF==4' "$RELAY_CONF"; }

relay_count() { relay_lines | wc -l | tr -d ' '; }

proto_label() { case $1 in both) echo TCP+UDP ;; tcp) echo TCP ;; udp) echo UDP ;; *) echo "$1" ;; esac }

fwd_label() { [ "$(ipfwd "$1")" = 1 ] && printf '%s已开启%s' "$G" "$N" || echo 未开启; }

relay_has_v4() { relay_lines | awk 'NF==4 && $3 !~ /:/ {f=1} END{exit !f}'; }

relay_has_v6() { relay_lines | awk 'NF==4 && $3 ~ /:/ {f=1} END{exit !f}'; }

valid_ipv4() {
  local IFS=. o
  [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for o in $1; do [ "$((10#$o))" -le 255 ] || return 1; done
}

_ipv6_groups() {
  local s=$1 g n=0
  _V6N=0
  [ -n "$s" ] || return 0
  [[ $s != :* && $s != *: ]] || return 1
  local IFS=:
  for g in $s; do
    [[ $g =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    n=$((n + 1))
  done
  _V6N=$n
}

valid_ipv6() {
  local ip=${1-} left right n=0
  [[ $ip == *:* && $ip =~ ^[0-9A-Fa-f:]+$ ]] || return 1
  [[ $ip != *:::* ]] || return 1
  if [[ $ip == *::* ]]; then
    [[ ${ip#*::} != *::* ]] || return 1
    left=${ip%%::*}
    right=${ip#*::}
    _ipv6_groups "$left" || return 1
    n=$_V6N
    _ipv6_groups "$right" || return 1
    n=$((n + _V6N))
    [ "$n" -lt 8 ]
  else
    _ipv6_groups "$ip" || return 1
    [ "$_V6N" -eq 8 ]
  fi
}

relay_svc_write() {
  local nb fwd='' ostart='' unit new p
  local -a fwd_paths=()
  nb=$(command -v nft)
  relay_has_v4 && fwd_paths+=(/proc/sys/net/ipv4/ip_forward)
  relay_has_v6 && fwd_paths+=(/proc/sys/net/ipv6/conf/all/forwarding)
  if [ ${#fwd_paths[@]} -gt 0 ]; then
    # shellcheck disable=SC2089,SC2090  # 有意保留单引号，写进 unit 文件
    fwd="ExecStartPre=/bin/sh -c '$(for p in "${fwd_paths[@]}"; do printf 'echo 1 > %s; ' "$p"; done | sed 's/; $//')'"
    ostart="$(for p in "${fwd_paths[@]}"; do printf 'echo 1 > %s 2>/dev/null; ' "$p"; done | sed 's/; $//')"
  fi
  if [ "$INIT" = systemd ]; then
    unit=/etc/systemd/system/$NFT_SVC.service
    new=$(printf '%s\n' '[Unit]' "Description=$SVC nftables rules" 'After=network-online.target' 'Wants=network-online.target' '' \
      '[Service]' 'Type=oneshot' 'RemainAfterExit=yes' ${fwd:+"$fwd"} \
      "ExecStartPre=-$nb delete table ip $NFT_TABLE" "ExecStartPre=-$nb delete table ip6 $NFT_TABLE" \
      "ExecStart=$nb -f $RELAY_NFT" \
      "ExecStop=-$nb delete table ip $NFT_TABLE" "ExecStop=-$nb delete table ip6 $NFT_TABLE" '' \
      '[Install]' 'WantedBy=multi-user.target')
  else
    unit=/etc/init.d/$NFT_SVC
    new=$(printf '%s\n' '#!/sbin/openrc-run' "description=\"$SVC nftables rules\"" \
      'start() {' "  ebegin \"Loading $SVC nft rules\"" "  ${ostart:-:}" \
      "  $nb delete table ip $NFT_TABLE 2>/dev/null" "  $nb delete table ip6 $NFT_TABLE 2>/dev/null" \
      "  $nb -f $RELAY_NFT" '  eend $?' '}' \
      'stop() {' "  $nb delete table ip $NFT_TABLE 2>/dev/null" "  $nb delete table ip6 $NFT_TABLE 2>/dev/null" '  eend 0' '}')
  fi
  if [ "$new" = "$(cat "$unit" 2>/dev/null)" ]; then
    init_do enable "$NFT_SVC"
    init_do up "$NFT_SVC" || init_do start "$NFT_SVC"
    return 0
  fi
  printf '%s\n' "$new" >"$unit"
  chmod "$([ "$INIT" = systemd ] && echo 644 || echo 755)" "$unit"
  [ "$INIT" = systemd ] && systemctl daemon-reload
  init_do enable "$NFT_SVC"
  init_do restart "$NFT_SVC"
}
relay_remove() {
  init_do stop "$NFT_SVC"
  init_do disable "$NFT_SVC"
  rm -f /etc/systemd/system/$NFT_SVC.service /etc/init.d/$NFT_SVC /run/$NFT_SVC.pid
  [ "$INIT" = systemd ] && systemctl daemon-reload
  if nft_present; then
    nft delete table ip "$NFT_TABLE" 2>/dev/null
    nft delete table ip6 "$NFT_TABLE" 2>/dev/null
  fi
  rm -f "$RELAY_NFT" /etc/sysctl.d/99-$SVC-relay.conf
  local fam mk
  for fam in 4 6; do
    if [ "$fam" = 6 ]; then mk=$RELAY_IPFWD6; else mk=$RELAY_IPFWD; fi
    [ -f "$mk" ] || continue
    [ "$(cat "$mk" 2>/dev/null)" = 0 ] && ipfwd "$fam" off
    rm -f "$mk"
  done
  return 0
}

relay_apply_rules() {
  local tmp=$RELAY_NFT.tmp line p lp dip dp prev conf=/etc/sysctl.d/99-$SVC-relay.conf
  local -a arr hops v4 v6
  rm -f "$RELAY_NFT.prev"
  mapfile -t arr < <(relay_lines)
  mapfile -t hops < <(hop_rules)
  if [ ${#arr[@]} -eq 0 ] && [ ${#hops[@]} -eq 0 ]; then
    relay_remove
    return 0
  fi
  nft_present || {
    err "未安装 nftables"
    return 1
  }
  for line in "${arr[@]}"; do
    read -r p lp dip dp <<<"$line"
    if [[ $dip == *:* ]]; then v6+=("$line"); else v4+=("$line"); fi
  done
  local fam mk cnt
  for fam in 4 6; do
    if [ "$fam" = 6 ]; then
      mk=$RELAY_IPFWD6
      cnt=${#v6[@]}
    else
      mk=$RELAY_IPFWD
      cnt=${#v4[@]}
    fi
    if [ "$cnt" -gt 0 ]; then
      [ -f "$mk" ] || printf '%s\n' "$(ipfwd "$fam")" >"$mk"
      ipfwd "$fam" on || warn "无法开启 IPv${fam} 转发"
    elif [ -f "$mk" ]; then
      [ "$(cat "$mk" 2>/dev/null)" = 0 ] && ipfwd "$fam" off
      rm -f "$mk"
    fi
  done
  if [ ${#v4[@]} -gt 0 ] || [ ${#v6[@]} -gt 0 ]; then
    mkdir -p /etc/sysctl.d
    {
      [ ${#v4[@]} -gt 0 ] && printf 'net.ipv4.ip_forward = 1\n'
      [ ${#v6[@]} -gt 0 ] && printf 'net.ipv6.conf.all.forwarding = 1\n'
    } >"$conf" 2>/dev/null
  else
    rm -f "$conf"
  fi
  # 生成 ip / ip6 两张表（结构相同，仅地址写法不同）
  _tbl() {
    local fam=$1 tbl line p lp dip dp br1='' br2='' lo
    local -a cur
    if [ "$fam" = ip ]; then
      cur=("${v4[@]}")
      tbl=ip
      lo=127.0.0.1
    else
      cur=("${v6[@]}")
      tbl=ip6
      br1='['
      br2=']'
      lo='[::1]'
    fi
    [ ${#cur[@]} -gt 0 ] || [ ${#hops[@]} -gt 0 ] || return 0
    printf 'table %s %s {\n  chain prerouting {\n    type nat hook prerouting priority -100; policy accept;\n' "$tbl" "$NFT_TABLE"
    for line in "${cur[@]}"; do
      read -r p lp dip dp <<<"$line"
      [ "$p" = udp ] || printf '    tcp dport %s counter dnat to %s%s%s:%s\n' "$lp" "$br1" "$dip" "$br2" "$dp"
      [ "$p" = tcp ] || printf '    udp dport %s counter dnat to %s%s%s:%s\n' "$lp" "$br1" "$dip" "$br2" "$dp"
    done
    for line in "${hops[@]}"; do
      read -r lp dp p <<<"$line"
      printf '    udp dport %s counter redirect to :%s\n' "$lp" "$dp"
    done
    printf '  }\n'
    if [ ${#hops[@]} -gt 0 ]; then
      printf '  chain output {\n    type nat hook output priority -100; policy accept;\n'
      for line in "${hops[@]}"; do
        read -r lp dp p la <<<"$line"
        if [ -z "$la" ] || [ "$la" = 0.0.0.0 ] || [ "$la" = :: ]; then
          printf '    fib daddr type local udp dport %s counter dnat to %s:%s\n' "$lp" "$lo" "$dp"
        elif [[ $la == *:* ]]; then
          [ "$fam" = ip6 ] && printf '    fib daddr type local udp dport %s counter dnat to [%s]:%s\n' "$lp" "$la" "$dp"
        else
          [ "$fam" = ip ] && printf '    fib daddr type local udp dport %s counter dnat to %s:%s\n' "$lp" "$la" "$dp"
        fi
      done
      printf '  }\n'
    fi
    [ ${#cur[@]} -gt 0 ] && printf '  chain postrouting {\n    type nat hook postrouting priority 100; policy accept;\n    ct status dnat counter masquerade\n  }\n'
    printf '}\n'
  }
  {
    _tbl ip
    _tbl ip6
  } >"$tmp"
  nft -c -f "$tmp" >/dev/null 2>&1 || {
    err "nft 规则无效"
    rm -f "$tmp"
    return 1
  }
  prev=$RELAY_NFT.prev
  [ -f "$RELAY_NFT" ] && cp -p "$RELAY_NFT" "$prev"
  nft delete table ip "$NFT_TABLE" 2>/dev/null
  nft delete table ip6 "$NFT_TABLE" 2>/dev/null
  if ! nft -f "$tmp" 2>/dev/null; then
    err "nft 规则加载失败"
    [ -f "$prev" ] && nft -f "$prev" 2>/dev/null
    rm -f "$tmp" "$prev"
    return 1
  fi
  rm -f "$prev"
  mv -f "$tmp" "$RELAY_NFT"
  relay_svc_write
}

relay_write() { if [ -n "$1" ]; then printf '%s\n' "$1" >"$RELAY_CONF"; else : >"$RELAY_CONF"; fi; }

relay_set_content() {
  local old new=$1
  old=$(cat "$RELAY_CONF" 2>/dev/null || true)
  relay_write "$new"
  if relay_apply_rules; then return 0; fi
  relay_write "$old"
  relay_apply_rules >/dev/null 2>&1 || true
  return 1
}

relay_add() {
  local t kind lp dip dp new tgt
  nft_install || return 1
  choose t "协议" "TCP+UDP" "TCP" "UDP" || return
  case $t in 1) kind=both ;; 2) kind=tcp ;; 3) kind=udp ;; esac
  ask_port lp "$kind" 10000 || return
  while :; do
    ask dip "目标 IP${D}（IPv4 / IPv6，0=返回）${N}" ""
    [ "$dip" = 0 ] && return
    if [ "$dip" = "::" ] || [ "$dip" = "0.0.0.0" ]; then
      bad "IP 地址无效"
      continue
    fi
    if valid_ipv4 "$dip" || valid_ipv6 "$dip"; then break; fi
    bad "IP 地址无效"
  done
  if [[ $dip == 127.* ]] || [[ $dip == 10.* ]] || [[ $dip == 192.168.* ]] || [[ $dip =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]] \
    || [[ $dip == 169.254.* ]] || [[ $dip =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]] \
    || [[ $dip == ::1 ]] || [[ $dip == fe80:* ]] || [[ $dip == f[cd]* ]]; then
    yn "目标是本机/内网地址 $dip，确认转发到公网？" n || return
  fi
  while :; do
    ask dp "目标端口${D}（0=返回）${N}" ""
    [ "$dp" = 0 ] && return
    if [[ $dp =~ ^[0-9]{1,5}$ ]] && [ "$((10#$dp))" -ge 1 ] && [ "$((10#$dp))" -le 65535 ]; then break; fi
    bad "端口需为 1-65535"
  done
  dp=$((10#$dp))
  tgt=$dip
  [[ $dip == *:* ]] && tgt="[$dip]"
  new=$(
    cat "$RELAY_CONF" 2>/dev/null || true
    printf '%s %s %s %s\n' "$kind" "$lp" "$dip" "$dp"
  )
  relay_set_content "$new" && ok "已添加：$(proto_label "$kind") $lp → $tgt:$dp"
}

relay_del() {
  local c new
  local -a arr
  mapfile -t arr < <(relay_lines)
  [ ${#arr[@]} -gt 0 ] || {
    inf "暂无规则"
    return 1
  }
  ask c "删除序号${D}（0=返回）${N}" 0
  [[ $c =~ ^[0-9]+$ ]] || {
    err "序号无效"
    return 1
  }
  c=$((10#$c))
  [ "$c" -eq 0 ] && return
  if [ "$c" -lt 1 ] || [ "$c" -gt "${#arr[@]}" ]; then
    err "序号无效"
    return 1
  fi
  arr=("${arr[@]:0:c-1}" "${arr[@]:c}")
  new=
  [ ${#arr[@]} -gt 0 ] && new=$(printf '%s\n' "${arr[@]}")
  relay_set_content "$new" && ok "已删除"
}

relay_clear() {
  yn "确认清除全部转发规则？" n || return
  relay_set_content "" && ok "已清除"
}

nft_uninstall() {
  local had=0
  if [ "$(hop_count)" -gt 0 ]; then
    err "端口跳跃依赖 nftables，请先关闭端口跳跃"
    return 1
  fi
  nft_present && had=1
  yn "确认卸载 nftables？将清除规则与服务" n || return
  relay_remove
  : >"$RELAY_CONF"
  if [ $had = 1 ]; then
    nft_pkg_remove || {
      err "卸载 nftables 失败"
      return 1
    }
  fi
  rm -f "$NFT_MARK"
  if [ $had = 0 ]; then ok "nftables 未安装，已清理配置"; else ok "已卸载 nftables"; fi
}

menu_relay() {
  local c i l p lp dip dp
  while :; do
    screen "nftables 转发"
    row "nftables" "$(nft_state)"
    row "IP 转发" "IPv4 $(fwd_label 4) · IPv6 $(fwd_label 6)"
    i=0
    while IFS= read -r l; do
      i=$((i + 1))
      read -r p lp dip dp <<<"$l"
      if [[ $dip == *:* ]]; then row "$i" "$(proto_label "$p") $lp → [$dip]:$dp"; else row "$i" "$(proto_label "$p") $lp → $dip:$dp"; fi
    done < <(relay_lines)
    [ $i -gt 0 ] || dim "暂无规则"
    item 1 "添加规则"
    item 2 "删除规则"
    item 3 "重载规则"
    item 4 "清除规则"
    item 5 "卸载 nftables"
    sel c
    case $c in
      1) relay_add ;;
      2) relay_del ;;
      3) relay_apply_rules && ok "已重载" ;;
      4) relay_clear ;;
      5) nft_uninstall ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 送中检测 ──
curl_err_text() {
  case $1 in
    5) echo 代理错误 ;; 6) echo DNS 解析失败 ;; 7) echo 无法连接 ;; 28) echo 连接超时 ;;
    35) echo TLS 握手失败 ;; 52) echo 空响应 ;; 56) echo 连接被重置 ;; 60) echo 证书校验失败 ;;
    *) echo "curl 错误 $1" ;;
  esac
}

cn_fetch() {
  local fam=$1 kind=$2 url resp rc http re ua
  if [ "$kind" = google ]; then
    ua=$CN_UA_CHROME
    re='"GL":"[A-Z]{2}"'
    set -- https://www.youtube.com/premium https://www.youtube.com/
  else
    ua=$CN_UA_IPHONE
    re='"country_code":"[A-Z]{2}"'
    set -- https://www.instagram.com/accounts/signup/phone/ https://www.instagram.com/
  fi
  CN_CODE=
  CN_REASON=
  for url; do
    resp=$(curl -sL --compressed "$fam" --connect-timeout 6 -m 12 -A "$ua" \
      -w '\n__HTTP__%{http_code}' "$url" 2>/dev/null)
    rc=$?
    if [ "$rc" != 0 ]; then
      CN_REASON=$(curl_err_text "$rc")
      continue
    fi
    http=${resp##*__HTTP__}
    CN_CODE=$(printf '%s' "$resp" | grep -oE "$re" | head -n 1 | cut -d'"' -f4)
    if [ -n "$CN_CODE" ]; then
      CN_REASON=
      return 0
    fi
    CN_REASON="无判定字段（HTTP $http）"
  done
  CN_CODE=
  return 1
}

cn_row() {
  if [ -z "$2" ]; then
    warn "$1：获取失败${3:+ · $3}"
  elif [ "$2" = CN ]; then
    err "$1：送中 · CN"
  else ok "$1：正常 · $2"; fi
}

menu_check() {
  local t fam g gr m mr
  screen "送中检测"
  choose t "检测出口" "IPv4" "IPv6" || return
  [ "$t" = 1 ] && fam=-4 || fam=-6
  if [ "$fam" = -6 ] && ! has_v6_global; then
    err "系统未启用全局 IPv6"
    return
  fi
  dim "检测中…"
  cn_fetch "$fam" google
  g=$CN_CODE
  gr=$CN_REASON
  cn_fetch "$fam" meta
  m=$CN_CODE
  mr=$CN_REASON
  cn_row "Google / YouTube" "$g" "$gr"
  cn_row "Meta / Instagram" "$m" "$mr"
  rule
  if [ "$g" = CN ] || [ "$m" = CN ]; then
    local s=
    [ "$g" = CN ] && s="Google 送中"
    [ "$m" = CN ] && s="${s:+$s · }Meta 送中"
    if [ -z "$g" ] || [ -z "$m" ]; then s+=" · 另一项获取失败"; fi
    err "$s"
  elif [ -z "$g" ] || [ -z "$m" ]; then
    warn "部分检测失败"
  else
    ok "均未送中"
  fi
}

# ── 主菜单与入口 ──
pause() {
  [ -n "$BUF" ] || return 0
  local _
  read -r -p "${D}按回车返回${N}" _ || {
    printf '\n%s已退出%s\n' "$D" "$N"
    exit 130
  }
  BUF=
}

menu_main() {
  local c
  while :; do
    BUF=
    screen
    item 1 "入站管理"
    item 2 "网络与防护"
    item 3 "证书管理"
    item 4 "服务管理"
    item 5 "送中检测"
    item 6 "卸载" "$R"
    sel c 退出
    case $c in
      1) menu_inbounds ;;
      2) menu_net ;;
      3) menu_cert ;;
      4) menu_svc ;;
      5)
        menu_check
        pause
        ;;
      6) menu_uninstall ;;
      0) exit 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

main() {
  local fresh=0
  trap on_int INT
  [ -t 0 ] || {
    echo "请在终端中运行：bash $CORE_SCRIPT"
    exit 1
  }
  detect
  if [ ! -x "$BIN" ]; then
    fresh=1
    screen "安装内核"
    yn "未安装 $CORE_NAME，是否安装？" y || exit 0
  fi
  deps
  ensure_user
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$DIR/.lock"
    flock -n 9 || {
      err "另一个实例正在运行"
      exit 1
    }
  fi
  if [ $fresh = 1 ]; then $CORE_INSTALL || exit 1; else refresh_ver; fi
  cfg_init || exit 1
  if [ "$(hop_count)" -gt 0 ] || [ "$(relay_count)" -gt 0 ]; then
    relay_apply_rules >/dev/null 2>&1 || warn "转发/端口跳跃规则恢复失败（请检查 nftables）"
  fi
  svc_write
  [ $fresh = 1 ] && ok "安装完成"
  [ "$(n_inb 2>/dev/null || echo 0)" -gt 0 ] || svc_disable
  menu_main
}

# ══════════════════════════════════════════════════════════════════
# 内核适配层（以下为 xray-core 专属：路径 / jq 访问器 / 安装 / 配置差异 / 钩子）
# ══════════════════════════════════════════════════════════════════

USR=xray
SVC=xray
DIR=/usr/local/etc/xray
BIN=$DIR/xray
CFG=$DIR/config.json
SVC_ARGS="run -c $CFG"
META=$DIR/meta.json
CERTS=$DIR/certs
ACME_HOME=$DIR/.acme
MARK=$DIR/.created
RELAY_CONF=$DIR/relay.conf
RELAY_NFT=$DIR/relay.nft
RELAY_IPFWD=$DIR/relay.ipfwd
RELAY_IPFWD6=$DIR/relay.ipfwd6
NFT_MARK=$DIR/.nft-installed
NFT_TABLE=xray_relay
NFT_SVC=$SVC-relay
GEOIP_FILE=$DIR/geoip.dat
CN6_FILE=$DIR/cn6.txt

CORE_NAME=Xray-core
CORE_SCRIPT=xray-core.sh
CORE_REPO=XTLS/Xray-core
CORE_DESC="Xray-core"
CORE_DOC="https://xtls.github.io"
CORE_INSTALL=xray_install
CORE_PKGS=(curl jq unzip openssl ca-certificates iproute2)
CORE_CMDS=(curl jq unzip openssl)
CORE_PUBKEY_RE='/^Password/'
# Xray 不自动重载证书文件，ACME 续期后需要重启服务
ACME_RESTART=1
PROTOS=(VLESS:add_vless VMess:add_vmess Trojan:add_trojan Shadowsocks:add_ss Hysteria2:add_hy2 SOCKS:add_socks 'WireGuard（需内核服务端支持）:add_wireguard' 'MASQUE（CONNECT-IP 服务端）:add_masque')

# ── jq 访问器：把 xray 配置结构收敛到 ib_*，通用部分只认 ib_* ──
JQ_IB='
  def cfg_list: .inbounds;
  def it: .tag;
  def ib_type: .protocol;
  def ib_kind: (if .protocol=="hysteria" then "hysteria2" else .protocol end);
  def ib_port: .port;
  def ib_set_port($p): .port = $p;
  def ib_listen: (.listen // "");
  def ib_net: (.streamSettings.method // "raw");
  def ib_sec: (.streamSettings.security // "none");
  def ib_desc: (if .protocol=="vless" then "VLESS·\((.streamSettings.method // "raw")|ascii_upcase)·" + (if .streamSettings.security=="reality" then "REALITY" elif .streamSettings.security=="tls" then "TLS" else "NONE" end) + (if ((.settings.decryption // "none") != "none") then "·ENC" else "" end)
    elif .protocol=="vmess" then "VMess·\((.streamSettings.method // "raw")|ascii_upcase)·" + (if .streamSettings.security=="reality" then "REALITY" elif .streamSettings.security=="tls" then "TLS" else "NONE" end)
    elif .protocol=="trojan" then "Trojan·\((.streamSettings.method // "raw")|ascii_upcase)·" + (if .streamSettings.security=="reality" then "REALITY" else "TLS" end)
    elif .protocol=="shadowsocks" then "Shadowsocks"
    elif .protocol=="socks" then "SOCKS5·" + (if .settings.auth=="password" then "认证" else "无认证" end)
    elif .protocol=="wireguard" then "WireGuard"
    elif .protocol=="masque" then "MASQUE·CONNECT-IP·" + ((.streamSettings.tlsSettings.alpn // ["h3"]) | join("+"))
    elif .protocol=="hysteria" then "Hysteria2" else .protocol end);
  def ib_port_kind: (if .protocol=="hysteria" or .protocol=="wireguard" then "udp"
    elif .protocol=="shadowsocks" or (.protocol=="socks" and .settings.udp==true) then "both"
    elif .protocol=="masque" then ((.streamSettings.tlsSettings.alpn // []) as $a
      | if ($a|index("h2")) != null then (if ($a|index("h3")) != null then "both" else "tcp" end) else "udp" end)
    else "tcp" end);
  def ib_port_disp: (if ib_port_kind == "both" then "tcp+udp" else ib_port_kind end);
  def ib_cert: (.streamSettings.tlsSettings.certificates[0].certificateFile // "");
  def ib_set_cert($c;$k): .streamSettings.tlsSettings.certificates = [{certificateFile:$c,keyFile:$k}];
  def ib_set_uuid($v): .settings.clients[0].id = $v;
  def ib_set_pw($v): (if .protocol=="shadowsocks" then .settings.password=$v
    elif .protocol=="socks" then (if .settings.accounts != null then .settings.accounts[0].pass=$v else .settings.users[0].pass=$v end)
    elif .protocol=="masque" then (if .settings.clients != null then .settings.clients[0].pass=$v else .settings.users[0].pass=$v end)
    elif .protocol=="trojan" then .settings.clients[0].password=$v else .settings.clients[0].auth=$v end);
  def ib_method: .settings.method;
  def ib_set_method($m): .settings.method=$m;
  def ib_pw_kind: "";
  def ib_hop_kind: (.protocol=="hysteria");
'
JQ_CN_ON='(.routing.rules // []) | any((.sourceIP // []) | index("geoip:cn"))'
JQ_BT_ON='(.routing.rules // []) | any((.protocol // []) | index("bittorrent"))'
CERT_REFS_JQ='[.inbounds[].streamSettings.tlsSettings.certificates[]?.certificateFile]'
# ── 配置字段顺序：cfg_commit 时统一整理（顶层 / 路由规则 / 入站 / streamSettings / 出站）──
CFG_TIDY='
  def pick($ks): . as $o
    | reduce $ks[] as $k ({}; if ($o|has($k)) then . + {($k): $o[$k]} else . end);
  def inb_order: ["listen","port","protocol","settings","streamSettings","tag","sniffing"];
  def stream_order: ["method","xhttpSettings","wsSettings","grpcSettings","httpupgradeSettings","hysteriaSettings","masqueSettings","security","realitySettings","tlsSettings","sockopt"];
  def tls_order: ["alpn","minVersion","certificates"];
  def sock_order: ["domainStrategy","v6only"];
  def out_order: ["protocol","settings","tag","streamSettings"];
  def rule_rank: if ((.protocol // []) | index("bittorrent")) then 0
    elif ((.sourceIP // []) | index("geoip:cn")) then 1 else 2 end;
  def stream_tidy:
    .streamSettings |= pick(stream_order)
    | (if .streamSettings.tlsSettings then .streamSettings.tlsSettings |= pick(tls_order) else . end)
    | (if .streamSettings.sockopt then .streamSettings.sockopt |= pick(sock_order) else . end)
    | (if (.streamSettings.sockopt // {}) == {} then del(.streamSettings.sockopt) else . end)
    | (if (.streamSettings|length) == 0 then del(.streamSettings) else . end);
  def cfg_tidy:
    (if .routing.rules then .routing.rules |= (to_entries | sort_by([(.value|rule_rank), .key]) | map(.value)) else . end)
    | (if .inbounds then .inbounds |= map(
          (if .streamSettings then stream_tidy else . end)
          | (if (.protocol == "shadowsocks") and .settings then .settings |= pick(["network","method","password"]) else . end)
          | pick(inb_order)) else . end)
    | (if .outbounds then .outbounds |= map((if .streamSettings then stream_tidy else . end) | pick(out_order)) else . end)
    | pick(["log","routing","inbounds","outbounds"]);
'

LMODE_DEF='def lmode: if .streamSettings.sockopt.v6only == true then "v6"
  elif .listen == "::" then "dual" else "v4" end; '
LISTEN_TIDY='(if (.streamSettings.sockopt // null) == {} then del(.streamSettings.sockopt) else . end)
  | (if (.streamSettings // null) == {} then del(.streamSettings) else . end)'
BLOCK_DEF='def block_ensure: .outbounds |= (if any(.[]; .tag=="block") then . else . + [{tag:"block",protocol:"freedom",settings:{firewall:[{action:"block"}]}}] end);
  def block_prune: if ((.routing.rules // []) | any(.outboundTag == "block")) then . else .outbounds |= map(select(.tag != "block")) end;
  def routing_tidy: (if ((.routing.rules // []) | length) == 0 then del(.routing.rules) else . end)
    | (if ((.routing // {}) | length) == 0 then del(.routing) else . end);'
CN_UA_CHROME='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36'
CN_UA_IPHONE='Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1'

# ── 内核安装与初始化 ──
xray_fetch() {
  local url=https://github.com/XTLS/Xray-core/releases/download/$1/Xray-linux-$ARCH.zip want got
  curl -fsSL --retry 2 --retry-delay 1 -m300 -o "$2/x.zip" "$url" || {
    err "下载失败"
    return 1
  }
  want=$(curl -fsSL -m15 "$url.dgst" 2>/dev/null | awk -F= '$1=="SHA2-256"{gsub(/[ \r]/,"",$2); print $2; exit}')
  [ -n "$want" ] || {
    err "缺少 SHA256，已中止"
    return 1
  }
  got=$(sha256sum "$2/x.zip" | awk '{print $1}')
  [ "$want" = "$got" ] || {
    err "SHA256 校验失败"
    return 1
  }
  unzip -q -o "$2/x.zip" -d "$2/x" || {
    err "解压失败"
    return 1
  }
  chmod +x "$2/x/xray"
  "$2/x/xray" version >/dev/null 2>&1 || {
    err "二进制无法运行"
    return 1
  }
}

xray_install() {
  local tag=${1:-} tmp rc=1
  [ -n "$tag" ] || tag=$(latest_tag) || {
    err "获取版本失败"
    return 1
  }
  dim "下载 Xray-core $tag …"
  tmp=$(mktemp -d)
  if xray_fetch "$tag" "$tmp"; then
    if install -m 755 "$tmp/x/xray" "$BIN.new" && mv -f "$BIN.new" "$BIN"; then rc=0; else err "安装失败"; fi
  fi
  rm -rf "$tmp" "$BIN.new"
  [ $rc = 0 ] || return 1
  fix_perms
  refresh_ver
  ok "已安装 v$XVER"
}

cfg_init() {
  mkdir -p "$DIR" "$CERTS"
  rm -f "$DIR/new.json" "$META.tmp" "$RELAY_NFT.tmp" 2>/dev/null
  [ -f "$CFG" ] || jq -n '
    {log:{logLevel:"warning",access:"none"},
     inbounds:[],
     outbounds:[{protocol:"freedom"}]}' >"$CFG"
  [ -f "$META" ] || echo '{}' >"$META"
  fix_perms
}

gen_enc() {
  local o d e
  o=$("$BIN" vlessenc 2>&1) || return 1
  d=$(grep -o '"decryption": *"[^"]*"' <<<"$o" | sed 's/^[^:]*: *"//; s/"$//')
  e=$(grep -o '"encryption": *"[^"]*"' <<<"$o" | sed 's/^[^:]*: *"//; s/"$//')
  DEC=$(sed -n "${1}p" <<<"$d")
  ENC=$(sed -n "${1}p" <<<"$e")
  [ -n "$DEC" ] && [ -n "$ENC" ]
}

tls_json() { # $1=alpn  $2=最低 TLS 版本（留空/1.2、默认 alpn 均不写入）
  jq -nc --arg c "$CERTS/$CERT_DOMAIN.crt" --arg k "$CERTS/$CERT_DOMAIN.key" \
    --argjson a "$1" --arg v "${2:-}" '
    (if ($a|length) > 0 and $a != ["h2","http/1.1"] then {alpn:$a} else {} end)
    + (if $v != "" and $v != "1.2" then {minVersion:$v} else {} end)
    + {certificates:[{certificateFile:$c,keyFile:$k}]}'
}

listen_jq() {
  local l='::' v='del(.streamSettings.sockopt.v6only)'
  case $1 in
    v4) l='0.0.0.0' ;;
    v6) v='.streamSettings.sockopt.v6only=true' ;;
  esac
  # SOCKS 默认仅回环；全局监听模式切换绝不能把本地匿名代理暴露到公网。
  echo "if .protocol==\"socks\" and (.listen==\"127.0.0.1\" or .listen==\"::1\") then . else (.listen=\"$l\" | $v | $LISTEN_TIDY) end"
}

# ── 入站创建 ──
xr_transport() { # $1=JSON $2=net $3=path $4=serviceName
  case $2 in
    ws) jq -c --arg p "$3" '.streamSettings={method:"ws", wsSettings:{path:$p}}' <<<"$1" ;;
    httpupgrade) jq -c --arg p "$3" '.streamSettings={method:"httpupgrade", httpupgradeSettings:{path:$p}}' <<<"$1" ;;
    xhttp) jq -c --arg p "$3" '.streamSettings={method:"xhttp", xhttpSettings:{path:$p}}' <<<"$1" ;;
    grpc) jq -c --arg s "$4" '.streamSettings={method:"grpc", grpcSettings:{serviceName:$s}}' <<<"$1" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

xr_reality() {
  jq -c --arg t "$R_DOMAIN:443" --arg s "$R_DOMAIN" --arg k "$RPRIV" --arg i "$R_SID" '
    .streamSettings.security="reality"
    | .streamSettings.realitySettings={target:$t,serverNames:[$s],privateKey:$k,shortIds:[$i]}' <<<"$1"
}

xr_tls() { # $1=JSON $2=alpn $3=最低版本
  jq -c --argjson t "$(tls_json "$2" "$3")" \
    '.streamSettings.security="tls" | .streamSettings.tlsSettings=$t' <<<"$1"
}

xr_ask_transport() { # $1=net 变量 $2=alpn 变量 $3=是否允许 HTTPUpgrade
  local specs=("RAW|raw" "WebSocket|ws" "gRPC|grpc" "XHTTP|xhttp") net
  [ "$3" = 1 ] && specs+=("HTTPUpgrade|httpupgrade")
  choose_map net "传输方式" "${specs[@]}" || return 1
  printf -v "$1" '%s' "$net"
  case $net in
    ws | httpupgrade) printf -v "$2" '%s' '["http/1.1"]' ;;
    grpc) printf -v "$2" '%s' '["h2"]' ;;
    *) printf -v "$2" '%s' '["h2","http/1.1"]' ;;
  esac
}

add_stream_proxy() { # $1=vless|vmess|trojan
  local proto=$1 net sec port id pw flow="" dec=none path="" gsvc="" ib m='{}' tag tlsmin=1.2 alpn t
  local allow_upgrade=1
  [ "$proto" = trojan ] && allow_upgrade=0
  xr_ask_transport net alpn "$allow_upgrade" || return
  if [[ $net == ws || $net == httpupgrade ]]; then
    case $proto in
      vless) choose_map sec "安全类型" "TLS|tls" "Encryption|enc" "TLS + Encryption|tlsenc" || return ;;
      *) sec=tls ;;
    esac
  else
    case $proto in
      vless) choose_map sec "安全类型" "REALITY|reality" "TLS|tls" "Encryption|enc" "TLS + Encryption|tlsenc" || return ;;
      vmess)
        choose_map sec "安全类型" "TLS|tls" "REALITY|reality" "无加密|none" || return
        if [ "$sec" = none ] && [ "$net" != raw ]; then
          err "gRPC / XHTTP 需要 TLS"
          return
        fi
        ;;
      trojan) choose_map sec "安全类型" "TLS|tls" "REALITY|reality" || return ;;
    esac
  fi

  case $sec in
    reality)
      ask_port port tcp 443 || return
      [ "$port" = 443 ] || warn "建议使用 443 端口"
      ask_reality_site || return
      ;;
    tls)
      pick_cert || return
      ask_port port tcp 443 || return
      ;;
    enc | tlsenc)
      [ "$sec" = tlsenc ] && { pick_cert || return; }
      choose_map t "认证方式" "X25519|1" "ML-KEM-768|2" || return
      gen_enc "$t" || {
        err "vlessenc 失败"
        return
      }
      dec=$DEC
      ask_port port tcp 443 || return
      ;;
    none)
      warn "明文传输，建议仅内网使用"
      ask_port port tcp 443 || return
      ;;
  esac

  ask_net_params "$net" path gsvc || return
  if [ "$proto" = vless ] && { [ "$net" = raw ] || { [ "$net" = xhttp ] && { [ "$sec" = enc ] || [ "$sec" = tlsenc ]; }; }; }; then
    flow=xtls-rprx-vision
  fi

  case $proto in
    vless)
      id=$(cat /proc/sys/kernel/random/uuid)
      tag="vless-$net-$sec-$port"
      ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg id "$id" --arg flow "$flow" \
        --arg dec "$dec" '
        {tag:$tag, port:$port, protocol:"vless",
         settings:{clients:[({id:$id} + (if $flow!="" then {flow:$flow} else {} end))], decryption:$dec}}')
      ;;
    vmess)
      id=$(cat /proc/sys/kernel/random/uuid)
      tag="vmess-$net-$sec-$port"
      ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg id "$id" \
        '{tag:$tag, port:$port, protocol:"vmess", settings:{clients:[{id:$id}]}}')
      ;;
    trojan)
      pw=$(openssl rand -hex 16)
      tag="trojan-$net-$sec-$port"
      ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg pw "$pw" \
        '{tag:$tag, port:$port, protocol:"trojan", settings:{clients:[{password:$pw}]}}')
      ;;
  esac
  ib=$(xr_transport "$ib" "$net" "$path" "$gsvc")

  case $sec in
    reality)
      ib=$(xr_reality "$ib")
      m=$(jq -nc --arg p "$RPUB" '{pbk:$p}')
      ;;
    tls | tlsenc)
      { [ "$proto" = vless ] && { [ "$net" = raw ] || [ "$sec" = tlsenc ]; }; } && tlsmin=1.3
      ib=$(xr_tls "$ib" "$alpn" "$tlsmin")
      if [ "$sec" = tlsenc ]; then
        m=$(jq -nc --arg e "$ENC" '{enc:$e}')
      fi
      ;;
    enc)
      m=$(jq -nc --arg e "$ENC" '{enc:$e}')
      ;;
  esac
  commit_inbound "$tag" "$ib" "$m"
}

add_vless() { add_stream_proxy vless; }

valid_ws_path() { [[ $1 =~ ^/[A-Za-z0-9._~/-]*$ ]]; }

ask_ws_path() { # $1=变量名  [$2=提示标签]
  local v lb=${2:-WebSocket 路径}
  ask v "$lb${D}（0=返回）${N}" "/$(openssl rand -hex 4)"
  [ "$v" = 0 ] && return 1
  [[ $v == /* ]] || v="/$v"
  valid_ws_path "$v" || {
    err "路径含非法字符"
    return 1
  }
  printf -v "$1" '%s' "$v"
}

valid_grpc_name() { [[ $1 =~ ^[A-Za-z0-9_-]+$ ]]; }

ask_grpc_name() {
  local v
  ask v "gRPC 服务名${D}（0=返回）${N}" "$(openssl rand -hex 4)"
  [ "$v" = 0 ] && return 1
  valid_grpc_name "$v" || {
    err "服务名含非法字符"
    return 1
  }
  printf -v "$1" '%s' "$v"
}

add_vmess() { add_stream_proxy vmess; }

add_trojan() { add_stream_proxy trojan; }

add_ss() {
  local method port pw tag ib
  warn "Shadowsocks 入站已被 Xray 标记为弃用，建议改用 VLESS Encryption"
  choose_map method "加密方式" "2022-blake3-aes-128-gcm|2022-blake3-aes-128-gcm" "2022-blake3-aes-256-gcm|2022-blake3-aes-256-gcm" "2022-blake3-chacha20-poly1305|2022-blake3-chacha20-poly1305" || return
  ask_port port both 8388 || return
  pw=$(openssl rand -base64 "$(ss_key_len "$method")")
  tag="ss-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg m "$method" --arg p "$pw" '
    {tag:$tag, port:$port, protocol:"shadowsocks",
     settings:{method:$m,password:$p,network:"tcp,udp"}}')
  commit_inbound "$tag" "$ib" '{}'
}

add_hy2() {
  local port auth tag ib
  pick_cert || return
  ask_port port udp 443 || return
  auth=$(openssl rand -hex 16)
  tag="hy2-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg a "$auth" \
    --argjson tls "$(tls_json '[]')" '
    {tag:$tag, port:$port, protocol:"hysteria",
     settings:{version:2,clients:[{auth:$a}]},
     streamSettings:{method:"hysteria",security:"tls",tlsSettings:$tls,
                     hysteriaSettings:{version:2}}}')
  commit_inbound "$tag" "$ib" '{}'
}

# ── SOCKS / 用户态隧道入站（无外部守护进程） ──
ask_proxy_user() {
  local _u
  while :; do
    ask _u "用户名${D}（字母、数字、._@-，0=返回）${N}" "${2:-proxy}"
    [ "$_u" = 0 ] && return 1
    [[ $_u =~ ^[A-Za-z0-9._@-]{1,64}$ ]] || { bad "用户名格式无效"; continue; }
    printf -v "$1" '%s' "$_u"
    return 0
  done
}

ask_tunnel_cidr() { # 输出变量、提示、默认值、地址族、最大前缀
  local _s _ip _bits
  while :; do
    ask _s "$2${D}（CIDR，0=返回）${N}" "$3"
    [ "$_s" = 0 ] && return 1
    _ip=${_s%/*}; _bits=${_s##*/}
    if [[ $_s == */* && $_bits =~ ^[0-9]{1,3}$ ]] && [ "$((10#$_bits))" -le "$5" ]; then
      if { [ "$4" = 4 ] && valid_ipv4 "$_ip"; } || { [ "$4" = 6 ] && valid_ipv6 "$_ip"; }; then
        printf -v "$1" '%s/%s' "$_ip" "$((10#$_bits))"
        return 0
      fi
    fi
    bad "无效的 IPv$4 CIDR（前缀 0-$5）"
  done
}

ask_masque_path() {
  local _p _test _def='/.well-known/masque/ip/{target}/{ipproto}/'
  while :; do
    ask _p "CONNECT-IP 路径${D}（0=返回）${N}" "${2:-$_def}"
    [ "$_p" = 0 ] && return 1
    _test=${_p//\{target\}/*}; _test=${_test//\{ipproto\}/*}
    [[ $_test =~ ^/[A-Za-z0-9._~/*-]*$ ]] || { bad "路径须以 / 开头，仅支持 {target} 与 {ipproto} 变量"; continue; }
    printf -v "$1" '%s' "$_p"
    return 0
  done
}

gen_wg_pair() { # 由官方内核生成密钥，仅捕获输出，不写终端
  local out key value
  WG_PRIV='' WG_PUB=''
  out=$("$BIN" wg 2>/dev/null) || { err "内核不支持 xray wg，请先更新 Xray-core"; return 1; }
  while IFS=: read -r key value; do
    value=${value# }
    case $key in PrivateKey) WG_PRIV=$value ;; 'Password (PublicKey)' | PublicKey) WG_PUB=$value ;; esac
  done <<<"$out"
  [ -n "$WG_PRIV" ] && [ -n "$WG_PUB" ]
}

add_socks() {
  local port user pw tag ib auth=password udp=false scope t
  warn "SOCKS 不加密传输；默认只监听 127.0.0.1，远程请使用可信网络或加密隧道"
  choose scope "监听范围" "仅本机（推荐）" "公网 / 局域网（须密码认证）" || return
  if [ "$scope" = 2 ]; then
    yn "确认将明文 SOCKS 认证暴露至网络？请先限制防火墙来源" n || return
  else
    choose t "认证方式" "用户名 + 随机密码（推荐）" "无认证（仅本机）" || return
    [ "$t" = 2 ] && auth=noauth
  fi
  user='' pw=''
  if [ "$auth" = password ]; then
    ask_proxy_user user || return
    pw=$(openssl rand -hex 16) || return 1
  fi
  yn "启用 SOCKS5 UDP 转发？" n && udp=true
  t=tcp; [ "$udp" = true ] && t=both
  ask_port port "$t" 1080 || return
  tag="socks-$port"
  ib=$(jq -nc --arg t "$tag" --argjson p "$port" --arg a "$auth" --arg u "$user" --arg pw "$pw" --argjson udp "$udp" '
    {tag:$t,listen:"127.0.0.1",port:$p,protocol:"socks",settings:({auth:$a,udp:$udp}
      + if $a=="password" then {users:[{user:$u,pass:$pw}]} else {} end)}') || return 1
  [ "$scope" = 2 ] && ib=$(jq -c 'del(.listen)' <<<"$ib")
  commit_inbound "$tag" "$ib" '{}'
}

add_wireguard() {
  local port tag ib m server_private server_public client_private client_public psk a4 a6
  inf "WireGuard 使用 Xray 原生用户态服务端；旧内核若不支持将拒绝提交，请先更新"
  warn "WireGuard 不伪装流量；本脚本为每个入站管理一个客户端，配置含客户端私钥，请妥善保存"
  ask_port port udp 51820 || return
  ask_tunnel_cidr a4 "客户端 IPv4" 10.66.66.2/32 4 32 || return
  ask_tunnel_cidr a6 "客户端 IPv6" fd66:66:66::2/128 6 128 || return
  [[ $a4 == */32 && $a6 == */128 ]] || { err "单客户端地址必须为 IPv4 /32 和 IPv6 /128"; return 1; }
  gen_wg_pair || return 1
  server_private=$WG_PRIV; server_public=$WG_PUB
  gen_wg_pair || return 1
  client_private=$WG_PRIV; client_public=$WG_PUB
  psk=$(openssl rand -base64 32) || return 1
  tag="wg-$port"
  ib=$(jq -nc --arg t "$tag" --argjson p "$port" --arg k "$server_private" --arg c "$client_public" --arg psk "$psk" --arg a4 "$a4" --arg a6 "$a6" '
    {tag:$t,port:$p,protocol:"wireguard",settings:{secretKey:$k,mtu:1420,
      peers:[{publicKey:$c,preSharedKey:$psk,allowedIPs:[$a4,$a6]}]}}') || return 1
  m=$(jq -nc --arg k "$client_private" --arg p "$server_public" '{wg_client_private:$k,wg_server_public:$p}') || return 1
  commit_inbound "$tag" "$ib" "$m"
}

add_masque() {
  local port tag ib user pw t alpn kind path a4 a6
  inf "MASQUE 为 RFC 9484 CONNECT-IP 原生服务端，不是 WARP 出站；旧内核请先更新"
  choose_map t "HTTP 传输" "HTTP/3（UDP）|udp|[\"h3\"]" "HTTP/2（TCP）|tcp|[\"h2\"]" "HTTP/3 + HTTP/2（TCP+UDP）|both|[\"h3\",\"h2\"]" || return
  kind=${t%%|*}
  alpn=${t#*|}
  pick_cert || return
  ask_port port "$kind" 443 || return
  ask_proxy_user user || return
  ask_masque_path path || return
  ask_tunnel_cidr a4 "服务端 IPv4 地址池（不要与现有网络重叠）" 10.77.0.1/24 4 30 || return
  ask_tunnel_cidr a6 "服务端 IPv6 地址池（不要与现有网络重叠）" fd77:77:77::1/64 6 126 || return
  pw=$(openssl rand -hex 16) || return 1
  tag="masque-$port"
  ib=$(jq -nc --arg t "$tag" --argjson p "$port" --arg u "$user" --arg pw "$pw" --arg path "$path" --arg a4 "$a4" --arg a6 "$a6" \
    --argjson tls "$(tls_json "$alpn" 1.3)" '
    {tag:$t,port:$p,protocol:"masque",settings:{users:[{email:$u,pass:$pw}],address:[$a4,$a6],mtu:1280},
      streamSettings:{method:"masque",masqueSettings:{path:$path},security:"tls",tlsSettings:$tls}}') || return 1
  commit_inbound "$tag" "$ib" '{}'
}

# ── 分享链接 ──
link_native() { # SOCKS 分享 URI；WireGuard 标准配置；MASQUE 官方 Xray 出站 JSON
  local tag=$1 host=$2 sfx=${3:-} proto port endpoint user pass a key pub psk mtu sni cert pin path alpn
  proto=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.protocol' "$CFG")
  port=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.port' "$CFG")
  endpoint=$host; [[ $endpoint == *:* ]] && endpoint="[$endpoint]"
  case $proto in
    socks)
      IFS=$'\t' read -r user pass < <(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)
        | if .settings.auth=="password" then ((.settings.accounts // .settings.users)[0]|[.user,.pass]|@tsv) else "" end' "$CFG")
      a=; [ -n "$user" ] && a="$(urlenc "$user"):$(urlenc "$pass")@"
      printf 'socks5://%s%s:%s#%s\n' "$a" "$endpoint" "$port" "$(urlenc "$tag$sfx")"
      ;;
    wireguard)
      key=$(jq -r --arg t "$tag" '.[$t].wg_client_private // empty' "$META")
      pub=$(jq -r --arg t "$tag" '.[$t].wg_server_public // empty' "$META")
      [ -n "$key" ] && [ -n "$pub" ] || { printf '%s\n' '客户端私钥元数据缺失，无法重建；请重置 WireGuard 密钥后重新导出。'; return 1; }
      a=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.settings.peers[0].allowedIPs|join(", ")' "$CFG")
      psk=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.settings.peers[0].preSharedKey // ""' "$CFG")
      mtu=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.settings.mtu // 1420' "$CFG")
      printf '[Interface]\nPrivateKey = %s\nAddress = %s\nMTU = %s\nDNS = 1.1.1.1, 2606:4700:4700::1111\n\n[Peer]\nPublicKey = %s\n' "$key" "$a" "$mtu" "$pub"
      [ -n "$psk" ] && printf 'PresharedKey = %s\n' "$psk"
      printf 'Endpoint = %s:%s\nAllowedIPs = 0.0.0.0/0, ::/0\nPersistentKeepalive = 25\n' "$endpoint" "$port"
      ;;
    masque)
      cert=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.streamSettings.tlsSettings.certificates[0].certificateFile' "$CFG")
      sni=${cert##*/}; sni=${sni%.crt}; pin=
      if is_self "$cert"; then
        pin=$(cert_pin "$cert")
        [ -n "$pin" ] || { bad "证书指纹生成失败，拒绝导出不安全客户端"; return 1; }
      fi
      jq --arg t "$tag" --arg host "$host" --arg name "$tag$sfx" --arg sni "$sni" --arg pin "$pin" '
        .inbounds[]|select(.tag==$t)|. as $i|((.settings.clients // .settings.users)[0]) as $u
        | {outbounds:[{tag:$name,protocol:"masque",settings:{address:$host,port:$i.port},
            streamSettings:{method:"masque",masqueSettings:{path:($i.streamSettings.masqueSettings.path // "/.well-known/masque/ip/{target}/{ipproto}/"),user:$u.email,pass:$u.pass},
              security:"tls",tlsSettings:({serverName:$sni,alpn:$i.streamSettings.tlsSettings.alpn,minVersion:"1.3"}
                + if $pin!="" then {pinnedPeerCertSha256:$pin} else {} end)}}]}' "$CFG"
      ;;
  esac
}

xr_yaml_stream() { # $1=net $2=ws path $3=httpupgrade path $4=xhttp path $5=service_name
  case $1 in
    grpc) printf '    network: grpc\n    grpc-opts:\n      grpc-service-name: %s\n' "$5" ;;
    ws) printf '    network: ws\n    ws-opts:\n      path: %s\n' "$2" ;;
    httpupgrade) printf '    network: ws\n    ws-opts:\n      path: %s\n      v2ray-http-upgrade: true\n' "$3" ;;
    xhttp) printf '    network: xhttp\n    xhttp-opts:\n      path: %s\n' "$4" ;;
  esac
}

link_of() {
  local tag=$1 host=$2 sfx=${3:-} proto port cred flow sec net path sni sid pbk enc ssm ssp q pin name hop wspath gsvc upass vj hupath alpn sn su
  proto=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.protocol' "$CFG")
  case $proto in socks | wireguard | masque) link_native "$tag" "$host" "$sfx"; return $? ;; esac
  {
    read -r proto
    read -r port
    read -r cred
    read -r flow
    read -r sec
    read -r net
    read -r path
    read -r sni
    read -r sid
    read -r pbk
    read -r enc
    read -r ssm
    read -r ssp
    read -r hop
    read -r wspath
    read -r gsvc
    read -r upass
    read -r hupath
  } < <(jq -rs --arg t "$tag" '
    (.[0].inbounds[]|select(.tag==$t)) as $i | (.[1][$t] // {}) as $x
    | $i.streamSettings as $s | $i.settings.clients[0] as $u
    | [ $i.protocol, ($i.port|tostring),
        ($u.id // $u.auth // ""), ($u.flow // ""),
        ($s.security // "none"), ($s.method // ""), ($s.xhttpSettings.path // ""),
        (if ($s.security // "") == "reality" then ($s.realitySettings.serverNames[0] // "")
          else (($s.tlsSettings.certificates[0].certificateFile // "") | split("/") | last // "" | sub("\\.crt$"; "")) end),
        ($s.realitySettings.shortIds[0] // ""),
        ($x.pbk // ""), ($x.enc // "none"),
        ($i.settings.method // ""), ($i.settings.password // ""), ($x.hop // ""),
        ($s.wsSettings.path // ""), ($s.grpcSettings.serviceName // ""), ($u.password // ""),
        ($s.httpupgradeSettings.path // "") ] | .[]' "$CFG" "$META")
  [ -n "$proto" ] || return 1
  [[ $host == *:* ]] && host="[$host]"
  name=$(urlenc "$tag$sfx")
  case $proto in
    vless)
      q="encryption=$(urlenc "$enc")&security=$sec"
      [ -n "$flow" ] && q+="&flow=$(urlenc "$flow")"
      case $net in
        xhttp)
          q+="&type=xhttp&mode=auto&path=$(urlenc "$path")"
          [ -n "$sni" ] && q+="&host=$(urlenc "$sni")"
          ;;
        ws)
          q+="&type=ws&path=$(urlenc "$wspath")"
          [ -n "$sni" ] && q+="&host=$(urlenc "$sni")"
          ;;
        httpupgrade)
          q+="&type=httpupgrade&path=$(urlenc "$hupath")"
          [ -n "$sni" ] && q+="&host=$(urlenc "$sni")"
          ;;
        grpc) q+="&type=grpc&serviceName=$(urlenc "$gsvc")&mode=gun" ;;
        *) q+="&type=tcp" ;;
      esac
      case $sec in
        reality) q+="&sni=$(urlenc "$sni")&fp=chrome&pbk=$(urlenc "$pbk")&sid=$(urlenc "$sid")&spx=%2F" ;;
        tls)
          alpn="h2,http/1.1"
          case $net in ws | httpupgrade) alpn="http/1.1" ;; grpc) alpn="h2" ;; esac
          q+="&sni=$(urlenc "$sni")&fp=chrome&alpn=$(urlenc "$alpn")"
          if is_self "$CERTS/$sni.crt"; then
            pin=$(cert_pin "$CERTS/$sni.crt")
            [ -n "$pin" ] && q+="&pcs=$pin"
          fi
          ;;
      esac
      echo "vless://$cred@$host:$port?$q#$name"
      ;;
    vmess)
      if [ "$sec" = reality ]; then
        sn=$(xr_yaml_stream "$net" "$wspath" "$hupath" "$path" "$gsvc")
        printf '  - name: %s\n    type: vmess\n    server: %s\n    port: %s\n    uuid: %s\n    cipher: auto\n    tls: true\n    servername: %s\n    client-fingerprint: chrome\n    reality-opts:\n      public-key: %s\n      short-id: %s\n%s' \
          "$tag$sfx" "$host" "$port" "$cred" "$sni" "$pbk" "$sid" "$sn"
      else
        vj=$(jq -nc --arg ps "$tag$sfx" --arg add "$host" --argjson port "$port" --arg id "$cred" \
          --arg net "${net:-raw}" --arg sec "$sec" --arg sni "$sni" --arg pth "$wspath" --arg svc "$gsvc" \
          --arg xp "$path" --arg hp "$hupath" '
          {v:"2", ps:$ps, add:$add, port:$port, id:$id, aid:"0", scy:"aes-128-gcm",
           net:(if $net=="raw" or $net=="" then "tcp" else $net end),
           type:(if $net=="grpc" then "gun" elif $net=="xhttp" then "auto" else "none" end),
           host:(if $net=="ws" or $net=="httpupgrade" or $net=="xhttp" then $sni else "" end),
           path:(if $net=="ws" then $pth elif $net=="grpc" then $svc elif $net=="xhttp" then $xp elif $net=="httpupgrade" then $hp else "" end),
           tls:(if $sec=="tls" then "tls" else "" end),
           sni:(if $sec=="tls" then $sni else "" end)}
          + (if $net=="ws" or $net=="httpupgrade" then {alpn:"http/1.1"} elif $net=="grpc" then {alpn:"h2"} else {} end)')
        if [ "$sec" = tls ] && [ -n "$sni" ] && is_self "$CERTS/$sni.crt"; then
          vj=$(jq -c '. + {allowInsecure:"true"}' <<<"$vj")
        fi
        echo "vmess://$(printf '%s' "$vj" | base64 | tr -d '\n')"
      fi
      ;;
    trojan)
      if [ "$sec" = reality ]; then
        sn=$(xr_yaml_stream "$net" "$wspath" "$hupath" "$path" "$gsvc")
        printf '  - name: %s\n    type: trojan\n    server: %s\n    port: %s\n    password: %s\n    sni: %s\n    client-fingerprint: chrome\n    reality-opts:\n      public-key: %s\n      short-id: %s\n%s' \
          "$tag$sfx" "$host" "$port" "$upass" "$sni" "$pbk" "$sid" "$sn"
      else
        q="sni=$(urlenc "$sni")"
        [ -n "$sni" ] && is_self "$CERTS/$sni.crt" && q+="&allowInsecure=1"
        case $net in
          ws) q+="&type=ws&path=$(urlenc "$wspath")&host=$(urlenc "$sni")" ;;
          httpupgrade) q+="&type=httpupgrade&path=$(urlenc "$hupath")&host=$(urlenc "$sni")" ;;
          xhttp) q+="&type=xhttp&path=$(urlenc "$path")" ;;
          grpc) q+="&type=grpc&serviceName=$(urlenc "$gsvc")" ;;
          *) q+="&type=tcp" ;;
        esac
        echo "trojan://$(urlenc "$upass")@$host:$port?$q#$name"
      fi
      ;;
    shadowsocks)
      su=$(printf '%s:%s' "$ssm" "$ssp" | base64 | tr -d '\n=' | tr '+/' '-_')
      echo "ss://$su@$host:$port#$name"
      ;;
    hysteria)
      q="sni=$(urlenc "$sni")"
      if is_self "$CERTS/$sni.crt"; then
        pin=$(cert_pin "$CERTS/$sni.crt")
        q+="&insecure=1"
        [ -n "$pin" ] && q+="&pinSHA256=$pin"
      fi
      [ -n "$hop" ] && port="$port,$hop"
      echo "hysteria2://$(urlenc "$cred")@$host:$port/?$q#$name"
      ;;
  esac
}

show_link() {
  local tag=$1 mode ty desc port mh hop sec h hs=() sfx
  IFS=$'\x1f' read -r mode ty desc port mh hop sec < <(jq -rs --arg t "$tag" "$JQ_IB$LMODE_DEF"'
    (.[1] // {}) as $m | .[0].inbounds[]|select(.tag==$t) |
    [ lmode, ib_kind, ib_desc, "\(ib_port)/\(ib_port_disp)",
      (if ib_sec == "reality" then "" else (ib_cert | split("/") | last // "" | sub("\\.crt$"; "")) end),
      ($m[$t].hop // ""), ib_sec ] | join("\u001f")' "$CFG" "$META")
  [ -n "$mode" ] || {
    err "未找到入站"
    return 1
  }
  [ "${2:-}" = new ] && {
    ok "已创建"
    rule
  }
  kv 名称 "$tag"
  kv 协议 "$desc"
  kv 端口 "$port"
  if [ -n "$hop" ]; then kv 端口跳跃 "$hop/udp"; fi
  rule
  if [ "$ty" = socks ] && jq -e --arg t "$tag" '.inbounds[]|select(.tag==$t)|.listen=="127.0.0.1" or .listen=="::1"' "$CFG" >/dev/null; then
    hs=("$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.listen' "$CFG")")
  elif [ -n "$mh" ] && ! is_self "$CERTS/$mh.crt"; then
    hs=("$mh")
  else
    get_ip
    # shellcheck disable=SC2206  # 借分词去掉空值
    case $mode in v4) hs=($IP4) ;; v6) hs=($IP6) ;; *) hs=($IP4 $IP6) ;; esac
    [ ${#hs[@]} -gt 0 ] || hs=(YOUR_IP)
  fi
  case $ty in
    socks)
      warn "SOCKS 不加密；socks5:// 为通用 URI，部分客户端需手动填入账号和密码"
      inf "UDP 需 SOCKS5 UDP ASSOCIATE；NAT 环境可在编辑菜单设置 UDP 公布 IP"
      ;;
    wireguard) inf "WireGuard 客户端 .conf（包含私钥；请勿公开；不是 wireguard:// 链接）" ;;
    masque)
      inf "Xray MASQUE CONNECT-IP 客户端 JSON（并非通用 masque:// 链接）"
      inf "双协议监听时客户端默认选择 HTTP/3；仅需 HTTP/2 时将客户端 alpn 改为 [\"h2\"]"
      ;;
    vmess | trojan) [ "$sec" = reality ] && inf "mihomo 客户端配置" ;;
  esac
  if [ "$sec" = reality ]; then
    dim "提示：部分 mihomo 客户端连接 Xray REALITY 可能握手失败，建议使用 v2rayN / sing-box / Xray 客户端"
  fi
  for h in "${hs[@]}"; do
    sfx=
    if [ ${#hs[@]} -gt 1 ]; then
      if [[ $h == *:* ]]; then
        say "${D}IPv6${N}"
        sfx=-v6
      else say "${D}IPv4${N}"; fi
    fi
    say "$(link_of "$tag" "$h" "$sfx")"
  done
  [ -n "$mh" ] && is_self "$CERTS/$mh.crt" && {
    if [ "$ty" = masque ]; then
      warn "自签证书（$mh）：已固定 pinnedPeerCertSha256；更换证书后须重新导出客户端"
    elif [ "$ty" = hysteria2 ]; then
      warn "自签证书（$mh）：已附指纹（pinSHA256）与 insecure=1，旧客户端不支持时请手动信任证书"
    elif [ "$ty" = vless ]; then
      warn "自签证书（$mh）：已附证书指纹（pcs），旧客户端不支持时开启不安全连接"
    else
      warn "自签证书（$mh）：链接已附不安全选项（allowInsecure），旧客户端不支持时请手动信任证书"
    fi
  }
  inf "请确保防火墙已放行对应端口"
}

# ── 大陆直连 / BT 拦截 ──
cn6_fetch() {
  local raw=$DIR/.cn6.raw tmp=$CN6_FILE.tmp
  if [ -s "$CN6_FILE" ] && [ -z "$(find "$CN6_FILE" -mtime +7 2>/dev/null)" ]; then return 0; fi
  dim "下载大陆 IPv6 列表…"
  if fetch_file "$raw" \
    https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china6.txt \
    https://cdn.jsdelivr.net/gh/gaoyifan/china-operator-ip@ip-lists/china6.txt; then
    awk 'function ok(s, a, n) {
           n = split(s, a, "/"); if (n != 2) return 0
           if (a[2] !~ /^[0-9]+$/ || length(a[2]) > 3 || a[2]+0 > 128) return 0
           if (a[1] !~ /^[0-9A-Fa-f:]+$/ || a[1] !~ /:/) return 0
           return 1
         }
         NF == 1 && ok($1) && !seen[$1]++ { print $1 }' "$raw" >"$tmp"
    rm -f "$raw"
    if [ -s "$tmp" ]; then mv -f "$tmp" "$CN6_FILE" && chmod 644 "$CN6_FILE" && return 0; fi
    rm -f "$tmp"
  else
    rm -f "$raw"
  fi
  [ -s "$CN6_FILE" ] || {
    err "下载大陆 IPv6 列表失败"
    return 1
  }
  warn "IPv6 列表更新失败，使用本地缓存"
}

cn_set() {
  local on=$1
  if [ "$on" = 1 ]; then
    if [ ! -s "$GEOIP_FILE" ] || [ -n "$(find "$GEOIP_FILE" -mtime +30 2>/dev/null)" ]; then
      dim "更新 geoip.dat…"
      if fetch_file "$GEOIP_FILE" \
        https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat \
        https://github.com/v2fly/geoip/releases/latest/download/geoip.dat; then
        chmod 644 "$GEOIP_FILE"
      elif [ -s "$GEOIP_FILE" ]; then
        warn "geoip.dat 更新失败，使用本地缓存"
      else
        err "下载 geoip.dat 失败"
        return 1
      fi
    fi
    cn6_fetch || return 1
    jq_commit --rawfile cn6 "$CN6_FILE" "$BLOCK_DEF"'
      block_ensure
      | (($cn6 | split("\n") | map(select(length > 0)))) as $v6
      | .routing.rules = ([{"sourceIP": (["geoip:cn"] + $v6), "outboundTag": "block"}]
          + ((.routing.rules // []) | map(select(((.sourceIP // []) | index("geoip:cn")) | not))))' || return 1
  else
    jq_commit "$BLOCK_DEF"'
      if .routing then
        .routing.rules = ((.routing.rules // []) | map(select(((.sourceIP // []) | index("geoip:cn")) | not)))
        | routing_tidy
      else . end
      | block_prune' || return 1
  fi
  if [ "$on" = 1 ]; then ok "已开启"; else ok "已关闭"; fi
}

bt_set() {
  local on=$1
  if [ "$on" = 1 ]; then
    jq_commit "$BLOCK_DEF"'
      block_ensure
      | .routing.rules = ([{"protocol":["bittorrent"],"outboundTag":"block"}]
          + ((.routing.rules // []) | map(select((((.protocol // []) | index("bittorrent")) and .outboundTag=="block") | not))))
      | .inbounds |= map(.sniffing = {enabled:true,destOverride:["http","tls","quic"],routeOnly:true})' || return 1
  else
    jq_commit "$BLOCK_DEF"'
      if .routing then
        .routing.rules = ((.routing.rules // []) | map(select((((.protocol // []) | index("bittorrent")) and .outboundTag=="block") | not)))
        | routing_tidy
      else . end
      | block_prune
      | .inbounds |= map(del(.sniffing))' || return 1
  fi
  if [ "$on" = 1 ]; then ok "已开启"; else ok "已关闭"; fi
}

# ── 钩子：内核差异与修改入站的字段处理器 ──

core_arch() {
  case $(uname -m) in
    x86_64 | amd64) echo 64 ;;
    aarch64 | arm64) echo arm64-v8a ;;
    *) return 1 ;;
  esac
}

core_check() { "$BIN" run -test -c "$1"; }
fix_perms_extra() { :; }
cfg_check_tmp() { core_check "$1"; }
cfg_install() { mv -f "$1" "$CFG"; }
cfg_resync() { :; }

core_version() { "$BIN" version 2>/dev/null | head -1 | awk '{print $2}'; }

core_gen_keypair() { "$BIN" x25519; }

inb_after_add() { # 开启 BT 拦截时新入站也补 sniffing
  if bt_enabled; then jq '.inbounds |= map(.sniffing = {enabled:true,destOverride:["http","tls","quic"],routeOnly:true})' <<<"$1"; else printf '%s\n' "$1"; fi
}

listen_v6_note() { :; }

prep_listen() { return 0; }

# ── 出口优先 ──
# direct 出站（freedom，排除 block）的 sockopt.domainStrategy
JQ_OB='def ob_direct: .protocol=="freedom" and ((.tag // "") != "block");'
egress_get() {
  case $(jq -r "$JQ_OB"'.outbounds[]? | select(ob_direct) | .streamSettings.sockopt.domainStrategy // empty' "$CFG" 2>/dev/null | head -n 1) in
    useipv4v6) echo prefer4 ;;
    useipv6v4) echo prefer6 ;;
    forceipv4) echo only4 ;;
    forceipv6) echo only6 ;;
    *) echo default ;;
  esac
}

egress_apply() {
  local s
  case $1 in
    default) s= ;;
    prefer4) s=useipv4v6 ;;
    prefer6) s=useipv6v4 ;;
    only4) s=forceipv4 ;;
    only6) s=forceipv6 ;;
    *)
      err "无效的出口优先模式"
      return 1
      ;;
  esac
  if [ -z "$s" ]; then
    jq_commit "$JQ_OB"'
      .outbounds |= map(if ob_direct then del(.streamSettings.sockopt.domainStrategy) else . end)' || return 1
    return 0
  fi
  jq_commit --arg s "$s" "$JQ_OB"'
    .outbounds |= map(if ob_direct then .streamSettings.sockopt.domainStrategy = $s else . end)' || return 1
}

# ── 修改入站字段 ──
edit_summary() { # $1=tag：打印当前摘要（screen 之后调用）
  local tag=$1 ty desc port portk l v
  IFS='|' read -r ty desc port portk < <(jq -r --arg t "$tag" "$JQ_IB"'.inbounds[]|select(.tag==$t)|"\(ib_kind)|\(ib_desc)|\(ib_port)|\(ib_port_disp)"' "$CFG")
  [ -n "$ty" ] || return 1
  row 类型 "$desc"
  row 端口 "$port/$portk"
  while IFS=$'\t' read -r l v; do
    [ -n "$l" ] && row "$l" "$v"
  done < <(jq -rs --arg t "$tag" '
    (.[1][$t] // {}) as $m
    | .[0].inbounds[] | select(.tag==$t)
    | (if .protocol=="socks" then (["监听",.listen], ["认证",(.settings.auth // "noauth")], ["UDP",(.settings.udp // false|tostring)],
         ["用户名",((.settings.accounts // .settings.users)[0].user // "无")], ["UDP 公布 IP",(.settings.ip // "自动")])
       elif .protocol=="wireguard" then (["客户端地址",(.settings.peers[0].allowedIPs|join(", "))], ["MTU",(.settings.mtu // 1420|tostring)])
       elif .protocol=="masque" then (["用户名",((.settings.clients // .settings.users)[0].email)],
         ["CONNECT-IP 路径",(.streamSettings.masqueSettings.path // "默认")], ["地址池",(.settings.address|join(", "))], ["MTU",(.settings.mtu // 1280|tostring)])
       else empty end),
      (if ((.streamSettings.wsSettings.path // .streamSettings.httpupgradeSettings.path // .streamSettings.xhttpSettings.path // "") != "") then
         ["路径", (.streamSettings.wsSettings.path // .streamSettings.httpupgradeSettings.path // .streamSettings.xhttpSettings.path)]
       else empty end),
      (if ((.streamSettings.grpcSettings.serviceName // "") != "") then ["gRPC 服务名", .streamSettings.grpcSettings.serviceName] else empty end),
      (if ((.streamSettings.realitySettings.serverNames[0] // "") != "") then ["伪装域名", .streamSettings.realitySettings.serverNames[0]]
       elif ((.streamSettings.tlsSettings.certificates[0].certificateFile // "") != "") then
         ["证书", ((.streamSettings.tlsSettings.certificates[0].certificateFile | split("/") | last) | sub("\\.crt$"; ""))]
       else empty end),
      (if .protocol=="shadowsocks" then ["加密方式", .settings.method] else empty end),
      (if ((.settings.decryption // "none") != "none") then ["加密", "已启用"] else empty end),
      (if .protocol=="hysteria" then ["端口跳跃", ($m.hop // "" | if . == "" then "关闭" else . end)] else empty end),
      (if ((.settings.clients[0].flow // "") != "") then ["流控", .settings.clients[0].flow] else empty end)
    | @tsv' "$CFG" "$META")
  return 0
}

edit_opt() {
  EDIT_OPTS+=("$1")
  EDIT_ACTS+=("$2")
}

add_net_edit_opts() {
  case $1 in
    ws) edit_opt "修改 WebSocket 路径" path ;;
    httpupgrade) edit_opt "修改 HTTPUpgrade 路径" path ;;
    xhttp) edit_opt "修改 XHTTP 路径" path ;;
    grpc) edit_opt "修改 gRPC 服务名" gsvc ;;
  esac
}

add_sec_edit_opts() {
  case $1 in
    reality) edit_opt "修改伪装域名" sni ;;
    tls | tlsenc) edit_opt "更换证书" cert ;;
  esac
}

edit_options() { # $1=tag：填充 EDIT_OPTS / EDIT_ACTS
  local tag=$1 proto sec net dec
  IFS='|' read -r proto sec net dec < <(jq -r --arg t "$tag" "$JQ_IB"'.inbounds[]|select(.tag==$t)|"\(ib_type)|\(ib_sec)|\(ib_net)|\(.settings.decryption // "none")"' "$CFG")
  [ -n "$proto" ] || return 1
  edit_opt "修改端口" port
  case $proto in
    vless)
      add_net_edit_opts "$net"
      add_sec_edit_opts "$sec"
      [ "$dec" != none ] && edit_opt "重置加密密钥" enc
      edit_opt "重置 UUID" uuid
      ;;
    socks)
      EDIT_OPTS+=("修改认证方式" "修改监听范围" "开关 UDP" "设置 UDP 公布 IP")
      EDIT_ACTS+=(socks_auth socks_scope socks_udp socks_ip)
      if jq -e --arg t "$tag" '.inbounds[]|select(.tag==$t)|.settings.auth=="password"' "$CFG" >/dev/null; then
        EDIT_OPTS+=("修改用户名" "重置密码")
        EDIT_ACTS+=(proxy_user pw)
      fi
      ;;
    wireguard)
      EDIT_OPTS+=("重置 WireGuard 密钥" "修改客户端地址" "修改 MTU")
      EDIT_ACTS+=(wg_keys tunnel_address tunnel_mtu)
      ;;
    masque)
      EDIT_OPTS+=("修改用户名" "重置密码" "更换证书" "修改 CONNECT-IP 路径" "修改 HTTP 传输" "修改地址池" "修改 MTU")
      EDIT_ACTS+=(proxy_user pw cert masque_path masque_transport tunnel_address tunnel_mtu)
      ;;
    shadowsocks)
      edit_opt "修改加密方式" method
      edit_opt "重置密码" pw
      ;;
    vmess)
      add_net_edit_opts "$net"
      add_sec_edit_opts "$sec"
      edit_opt "重置 UUID" uuid
      ;;
    trojan)
      add_net_edit_opts "$net"
      add_sec_edit_opts "$sec"
      edit_opt "重置密码" pw
      ;;
    hysteria)
      edit_opt "更换证书" cert
      edit_opt "重置认证" pw
      edit_opt "端口跳跃" hop
      ;;
  esac
  return 0
}

edit_proxy_user() {
  local tag=$1 user cur
  cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|if .protocol=="socks" then (.settings.accounts // .settings.users)[0].user else (.settings.clients // .settings.users)[0].email end' "$CFG")
  ask_proxy_user user "$cur" || return 1
  jq_commit --arg t "$tag" --arg u "$user" '.inbounds |= map(if .tag==$t then
    if .protocol=="socks" then (if .settings.accounts!=null then .settings.accounts[0].user=$u else .settings.users[0].user=$u end)
    else (if .settings.clients!=null then .settings.clients[0].email=$u else .settings.users[0].email=$u end) end else . end)' || return 1
  ok "用户名已更新"
}

edit_socks_auth() {
  local tag=$1 t user pw
  choose t "认证方式" "用户名 + 新随机密码" "无认证（仅回环监听）" || return 1
  if [ "$t" = 2 ]; then
    jq -e --arg t "$tag" '.inbounds[]|select(.tag==$t)|.listen=="127.0.0.1" or .listen=="::1"' "$CFG" >/dev/null || {
      err "非回环 SOCKS 禁止关闭认证，请先改为仅本机监听"; return 1;
    }
    yn "确认移除认证？原账号将失效" n || return 1
    jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then .settings.auth="noauth"|del(.settings.users,.settings.accounts) else . end)' || return 1
  else
    ask_proxy_user user || return 1
    pw=$(openssl rand -hex 16) || return 1
    jq_commit --arg t "$tag" --arg u "$user" --arg p "$pw" '.inbounds |= map(if .tag==$t then
      .settings.auth="password"|.settings.users=[{user:$u,pass:$p}]|del(.settings.accounts) else . end)' || return 1
  fi
  ok "认证方式已更新"
}

edit_socks_scope() {
  local tag=$1 t mode
  choose t "监听范围" "仅本机 127.0.0.1" "公网 / 局域网（保持全局监听模式）" || return 1
  if [ "$t" = 1 ]; then
    jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then .listen="127.0.0.1"|del(.streamSettings.sockopt.v6only)|del(.settings.ip) else . end)' || return 1
  else
    jq -e --arg t "$tag" '.inbounds[]|select(.tag==$t)|.settings.auth=="password" and ((.settings.accounts // .settings.users)|length)>0' "$CFG" >/dev/null || {
      err "请先启用用户名密码认证，禁止创建公网开放代理"; return 1;
    }
    yn "确认公开明文 SOCKS？请先限制防火墙来源" n || return 1
    mode=$(cur_listen)
    jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then del(.listen) | '"$(listen_jq "$mode")"' else . end)' || return 1
  fi
  ok "监听范围已更新"
}

edit_socks_udp() {
  local tag=$1 cur port on=true
  IFS='|' read -r cur port < <(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|"\(.settings.udp // false)|\(.port)"' "$CFG")
  if [ "$cur" = true ]; then on=false; else port_switch_free "$tag" "$port" udp || return 1; fi
  jq_commit --arg t "$tag" --argjson on "$on" '.inbounds |= map(if .tag==$t then .settings.udp=$on | if $on then . else del(.settings.ip) end else . end)' || return 1
  ok "UDP：$on"
}

edit_socks_ip() {
  local tag=$1 ip cur
  jq -e --arg t "$tag" '.inbounds[]|select(.tag==$t)|.settings.udp==true' "$CFG" >/dev/null || { err "请先启用 UDP"; return 1; }
  cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.settings.ip // "-"' "$CFG")
  ask ip "UDP 公布 IP（客户端应能访问；- 自动，0=返回）" "$cur"
  [ "$ip" = 0 ] && return 1
  if [ "$ip" != - ]; then valid_ipv4 "$ip" || valid_ipv6 "$ip" || { err "请输入有效 IPv4 或 IPv6 地址"; return 1; }; fi
  jq_commit --arg t "$tag" --arg ip "$ip" '.inbounds |= map(if .tag==$t then if $ip=="-" then del(.settings.ip) else .settings.ip=$ip end else . end)' || return 1
  ok "UDP 公布 IP 已更新"
}

edit_tunnel_mtu() {
  local tag=$1 mtu cur
  cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.settings.mtu // 1280' "$CFG")
  ask mtu "MTU（1280-65535，0=返回）" "$cur"
  [ "$mtu" = 0 ] && return 1
  [[ $mtu =~ ^[0-9]{4,5}$ ]] && [ "$((10#$mtu))" -ge 1280 ] && [ "$((10#$mtu))" -le 65535 ] || { err "MTU 需为 1280-65535"; return 1; }
  jq_commit --arg t "$tag" --argjson mtu "$((10#$mtu))" '.inbounds |= map(if .tag==$t then .settings.mtu=$mtu else . end)' || return 1
  ok "MTU 已更新"
}

edit_tunnel_address() {
  local tag=$1 proto a4 a6 cur4 cur6 max4=30 max6=126
  proto=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.protocol' "$CFG")
  [ "$proto" = wireguard ] && { max4=32; max6=128; }
  cur4=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|(.settings.address // .settings.peers[0].allowedIPs)[]|select(contains(":")|not)' "$CFG")
  cur6=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|(.settings.address // .settings.peers[0].allowedIPs)[]|select(contains(":"))' "$CFG")
  ask_tunnel_cidr a4 "IPv4 CIDR" "$cur4" 4 "$max4" || return 1
  ask_tunnel_cidr a6 "IPv6 CIDR" "$cur6" 6 "$max6" || return 1
  if [ "$proto" = wireguard ] && ! [[ $a4 == */32 && $a6 == */128 ]]; then err "客户端地址必须为 /32 和 /128"; return 1; fi
  jq_commit --arg t "$tag" --arg a4 "$a4" --arg a6 "$a6" '.inbounds |= map(if .tag==$t then
    if .protocol=="wireguard" then .settings.peers[0].allowedIPs=[$a4,$a6] else .settings.address=[$a4,$a6] end else . end)' || return 1
  ok "隧道地址已更新"
}

edit_wg_keys() {
  local tag=$1 sk sp ck cp psk oldmeta newmeta new
  yn "确认重置服务端和客户端全部密钥？旧客户端将失效" n || return 1
  gen_wg_pair || return 1; sk=$WG_PRIV; sp=$WG_PUB
  gen_wg_pair || return 1; ck=$WG_PRIV; cp=$WG_PUB
  psk=$(openssl rand -base64 32) || return 1
  new=$(jq --arg t "$tag" --arg sk "$sk" --arg cp "$cp" --arg psk "$psk" '.inbounds |= map(if .tag==$t then
    .settings.secretKey=$sk | .settings.peers[0].publicKey=$cp | .settings.peers[0].preSharedKey=$psk else . end)' "$CFG") || return 1
  oldmeta=$(cat "$META") || return 1
  newmeta=$(jq -c --arg t "$tag" --arg k "$ck" --arg p "$sp" '.[$t]=((.[$t] // {}) + {wg_client_private:$k,wg_server_public:$p})' "$META") || return 1
  meta_edit --argjson m "$newmeta" '$m' || { err "保存客户端元数据失败，未应用配置"; return 1; }
  chmod 600 "$META"
  if ! cfg_commit "$new"; then
    meta_edit --argjson m "$oldmeta" '$m' || err "元数据恢复失败，请检查 meta.json"
    chmod 600 "$META" 2>/dev/null || true
    return 1
  fi
  ok "WireGuard 密钥已重置"
}

edit_masque_path() {
  local tag=$1 path cur
  cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.streamSettings.masqueSettings.path // empty' "$CFG")
  ask_masque_path path "$cur" || return 1
  jq_commit --arg t "$tag" --arg p "$path" '.inbounds |= map(if .tag==$t then .streamSettings.masqueSettings.path=$p else . end)' || return 1
  ok "CONNECT-IP 路径已更新"
}

edit_masque_transport() {
  local tag=$1 t kind alpn old port k
  IFS='|' read -r old port < <(jq -r --arg t "$tag" "$JQ_IB"'.inbounds[]|select(.tag==$t)|"\(ib_port_kind)|\(.port)"' "$CFG")
  choose_map t "HTTP 传输" "HTTP/3（UDP）|udp|[\"h3\"]" "HTTP/2（TCP）|tcp|[\"h2\"]" "HTTP/3 + HTTP/2（TCP+UDP）|both|[\"h3\",\"h2\"]" || return 1
  kind=${t%%|*}
  alpn=${t#*|}
  for k in tcp udp; do
    if [ "$old" != both ] && [ "$old" != "$k" ] && { [ "$kind" = both ] || [ "$kind" = "$k" ]; }; then
      port_switch_free "$tag" "$port" "$k" || return 1
    fi
  done
  jq_commit --arg t "$tag" --argjson a "$alpn" '.inbounds |= map(if .tag==$t then .streamSettings.tlsSettings.alpn=$a else . end)' || return 1
  ok "HTTP 传输已更新"
}

edit_path() {
  local tag=$1 cur path field label
  IFS='|' read -r cur field label < <(jq -r --arg t "$tag" "$JQ_IB"'.inbounds[]|select(.tag==$t)|.streamSettings.method as $m
    | if $m=="ws" then "\(.streamSettings.wsSettings.path // "")|wsSettings|WebSocket 路径"
      elif $m=="httpupgrade" then "\(.streamSettings.httpupgradeSettings.path // "")|httpupgradeSettings|HTTPUpgrade 路径"
      else "\(.streamSettings.xhttpSettings.path // "")|xhttpSettings|XHTTP 路径" end' "$CFG")
  ask path "${label}${D}（0=返回）${N}" "$cur"
  [ "$path" = 0 ] && return 1
  [[ $path == /* ]] || path=/$path
  valid_ws_path "$path" || {
    err "路径含非法字符"
    return 1
  }
  jq_commit --arg t "$tag" --arg f "$field" --arg p "$path" '.inbounds |= map(if .tag==$t then .streamSettings[$f].path=$p else . end)' || return 1
  ok "${label}已更新"
}

edit_gsvc() {
  local tag=$1 cur g
  cur=$(jq -r --arg t "$tag" "$JQ_IB"'.inbounds[]|select(.tag==$t)|.streamSettings.grpcSettings.serviceName // ""' "$CFG")
  ask g "gRPC 服务名${D}（0=返回）${N}" "$cur"
  [ "$g" = 0 ] && return 1
  valid_grpc_name "$g" || {
    err "服务名含非法字符"
    return 1
  }
  jq_commit --arg t "$tag" --arg g "$g" '.inbounds |= map(if .tag==$t then .streamSettings.grpcSettings.serviceName=$g else . end)' || return 1
  ok "gRPC 服务名已更新"
}

edit_sni() {
  local tag=$1 cur d
  cur=$(jq -r --arg t "$tag" "$JQ_IB"'.inbounds[]|select(.tag==$t)|.streamSettings.realitySettings.serverNames[0] // ""' "$CFG")
  ask_clean_domain d "伪装域名${D}（0=返回）${N}" "$cur" || return 1
  jq_commit --arg t "$tag" --arg d "$d" '
    .inbounds |= map(if .tag==$t then
      (.streamSettings.realitySettings.target // "") as $tg
      | .streamSettings.realitySettings.target = ($d + ":" + (if ($tg | test(":[0-9]+$")) then ($tg | split(":") | last) else "443" end))
      | .streamSettings.realitySettings.serverNames = [$d]
    else . end)' || return 1
  ok "伪装域名已更新"
}

edit_enc() {
  local tag=$1 t
  yn "确认重置加密密钥？旧密钥将立即失效" n || return 1
  choose_map t "认证方式" "X25519|1" "ML-KEM-768|2" || return 1
  gen_enc "$t" || {
    err "vlessenc 失败"
    return 1
  }
  jq_commit --arg t "$tag" --arg d "$DEC" '.inbounds |= map(if .tag==$t then .settings.decryption=$d else . end)' || return 1
  meta_edit --arg t "$tag" --arg e "$ENC" '.[$t] = ((.[$t] // {}) + {enc:$e})' || return 1
  ok "加密密钥已重置"
}

main "$@"
