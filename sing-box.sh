#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════
# sing-box.sh — sing-box 一键脚本（单文件，无外部依赖）
#   上半部分：通用（UI · 校验 · 服务 · 证书 · 监听/出口 · nft 转发 · 防护 · 送中 · 菜单）
#   下半部分：sing-box 适配（路径 · jq 访问器 JQ_IB · 安装 · 配置差异 · 钩子）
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
  jq_commit "$JQ_IB""cfg_map($(listen_jq "$1"))" || return 1
  jq -e 'any(.endpoints[]?; .type=="wireguard")' "$CFG" >/dev/null 2>&1 && warn "WireGuard endpoint 由内核独立监听 UDP 双栈，不受此选项约束；请用防火墙限制地址族"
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
    cfg_map(if it==$old then it=$new | ib_set_port($np) else . end)
    | if .route.rules then .route.rules |= map(if (.inbound|type)=="array" then .inbound |= map(if .==$old then $new else . end) elif .inbound==$old then .inbound=$new else . end) else . end' || return 1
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
    cfg_map(if it==$t then ib_set_cert($c;$k) else . end)' || return 1
  ok "证书已更换"
}

# 入站字段：重置 UUID
edit_uuid() {
  local tag=$1 id
  yn "确认重置 UUID？旧 UUID 将立即失效" n || return 1
  id=$(cat /proc/sys/kernel/random/uuid)
  jq_commit --arg t "$tag" --arg v "$id" "$JQ_IB"'cfg_map(if it==$t then ib_set_uuid($v) else . end)' || return 1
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
  jq_commit --arg t "$tag" --arg p "$pw" "$JQ_IB"'cfg_map(if it==$t then ib_set_pw($p) else . end)' || return 1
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
  choose_map m "加密方式" \
    "2022-blake3-aes-128-gcm|2022-blake3-aes-128-gcm" \
    "2022-blake3-aes-256-gcm|2022-blake3-aes-256-gcm" \
    "2022-blake3-chacha20-poly1305|2022-blake3-chacha20-poly1305" || return 1
  [ "$m" = "$cur" ] && {
    inf "未更改"
    return 1
  }
  pw=$(openssl rand -base64 "$(ss_key_len "$m")")
  jq_commit --arg t "$tag" --arg m "$m" --arg p "$pw" "$JQ_IB"'cfg_map(if it==$t then ib_set_method($m) | ib_set_pw($p) else . end)' || return 1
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
  local new mode oldmeta
  mode=$(cur_listen)
  prep_listen "$mode" || return 1
  new=$(jq --argjson i "$2" "$JQ_IB"'cfg_add($i | '"$(listen_jq "$mode")"')' "$CFG") || {
    err "配置生成失败"
    return 1
  }
  new=$(inb_after_add "$new" "$1") || return 1
  # WireGuard 客户端私钥只能保存于 root-only META；与配置提交一起回滚。
  if [ "$3" != '{}' ]; then
    oldmeta=$(cat "$META") || return 1
    meta_set "$1" "$3" || { err "保存客户端元数据失败，未应用配置"; return 1; }
    chmod 600 "$META"
  fi
  if ! cfg_commit "$new"; then
    [ "$3" = '{}' ] || meta_edit --argjson m "$oldmeta" '$m'
    return 1
  fi
  is_up || reload start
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
        jq_commit --arg t "$tag" "$JQ_IB"'cfg_map(select(it!=$t))
          | if .route.rules then .route.rules |= map(if (.inbound|type)=="array" and (.inbound|index($t))!=null then .inbound -= [$t] | select(.inbound|length>0) elif .inbound==$t then empty else . end) else . end' || continue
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
# 内核适配层（以下为 sing-box 专属：路径 / jq 访问器 / 安装 / 配置差异 / 钩子）
# ══════════════════════════════════════════════════════════════════

USR=sing-box
SVC=sing-box
DIR=/usr/local/etc/sing-box
BIN=$DIR/sing-box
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
NFT_TABLE=singbox_relay
NFT_SVC=$SVC-relay
GEO_SRS=$DIR/geoip-cn.srs

CORE_NAME=sing-box
CORE_SCRIPT=sing-box.sh
CORE_REPO=SagerNet/sing-box
CORE_DESC="sing-box"
CORE_DOC="https://sing-box.sagernet.org"
CORE_INSTALL=core_install
CORE_PKGS=(curl jq tar openssl ca-certificates iproute2)
CORE_CMDS=(curl jq tar openssl)
CORE_PUBKEY_RE='/^PublicKey/'
PROTOS=(VLESS:add_vless VMess:add_vmess Trojan:add_trojan Shadowsocks:add_ss Hysteria2:add_hy2 TUIC:add_tuic AnyTLS:add_anytls Naive:add_naive Snell:add_snell Socks:add_socks WireGuard:add_wireguard)

# ── jq 访问器：把 sing-box 配置结构收敛到 ib_*，通用部分只认 ib_* ──
JQ_IB='
  # cfg_list 只读；跨 inbounds/endpoints 的写入必须使用 cfg_map / cfg_add。
  def cfg_list: ((.inbounds // []) + [(.endpoints // [])[] | select(.type=="wireguard")]);
  def cfg_map(f): .inbounds = ((.inbounds // []) | map(f))
    | if has("endpoints") then .endpoints |= map(if .type=="wireguard" then f else . end) else . end;
  def cfg_add($i): if $i.type=="wireguard" then .endpoints = ((.endpoints // []) + [$i])
    else .inbounds = ((.inbounds // []) + [$i]) end;
  def it: .tag;
  def ib_type: .type;
  def ib_kind: .type;
  def ib_port: .listen_port;
  def ib_set_port($p): .listen_port = $p;
  def ib_listen: (.listen // "");
  def ib_net: (if (.type=="vless" or .type=="vmess" or .type=="trojan") then (.transport.type // "tcp")
    elif .type=="naive" then (.network // "tcp") else "" end);
  def ib_sec: (if .tls.reality.enabled==true then "reality" elif .tls.enabled==true then "tls" else "none" end);
  def ib_desc: (if .type=="vless" then "VLESS·\((.transport.type // "tcp")|ascii_upcase)·" + (if .tls.reality.enabled==true then "REALITY" elif .tls.enabled==true then "TLS" else "NONE" end)
    elif .type=="vmess" then "VMess·\((.transport.type // "tcp")|ascii_upcase)·" + (if .tls.reality.enabled==true then "REALITY" elif .tls.enabled==true then "TLS" else "NONE" end)
    elif .type=="trojan" then "Trojan·\((.transport.type // "tcp")|ascii_upcase)·" + (if .tls.reality.enabled==true then "REALITY" else "TLS" end)
    elif .type=="shadowsocks" then "Shadowsocks"
    elif .type=="hysteria2" then "Hysteria2" + (if .obfs.type then "·" + (.obfs.type|ascii_upcase) else "" end)
    elif .type=="tuic" then "TUIC v5"
    elif .type=="anytls" then "AnyTLS"
    elif .type=="naive" then "Naive·" + (if (.network // "tcp") == "udp" then "QUIC" else "HTTPS" end)
    elif .type=="socks" then "Socks5·" + (if (.users // [] | length)>0 then "认证" else "无认证" end)
    elif .type=="wireguard" then "WireGuard·endpoint"
    else "Snell" + (if ((.mode // "default") != "default") then "·" + (.mode|ascii_upcase) else "" end) end);
  def ib_port_kind: (if (.type=="hysteria2" or .type=="tuic" or .type=="wireguard") then "udp" elif (.type=="shadowsocks" or .type=="socks") then "both" elif .type=="naive" then ((.network // "tcp")|ascii_downcase) else "tcp" end);
  def ib_port_disp: (if ib_port_kind == "both" then "tcp+udp" else ib_port_kind end);
  def ib_cert: (.tls.certificate_path // "");
  def ib_set_cert($c;$k): .tls.certificate_path = $c | .tls.key_path = $k;
  def ib_set_uuid($v): .users[0].uuid = $v;
  def ib_set_pw($v): (if .type=="shadowsocks" then .password=$v elif .type=="snell" then .psk=$v else .users[0].password=$v end);
  def ib_method: .method;
  def ib_set_method($m): .method=$m;
  def ib_pw_kind: "";
  def ib_hop_kind: (.type=="hysteria2");
'
JQ_CN_ON='(.route.rules // []) | any((.rule_set // "") == "geoip-cn" and .action == "reject")'
JQ_BT_ON='(.route.rules // []) | any(.protocol == "bittorrent" and .action == "reject")'
ROUTE_DEF='def route_clean: (if (.rules // []) == [] then del(.rules) else . end)
    | (if (.rule_set // []) == [] then del(.rule_set) else . end);
  def route_set(f): .route = ((.route // {}) | f | route_clean)
    | (if (.route | length) == 0 then del(.route) else . end);'
# ── 配置字段顺序：cfg_commit 时统一整理（顶层 / dns / route / 入站 / tls）──
CFG_TIDY='
  def pick($ks): . as $o
    | (reduce $ks[] as $k ({}; if ($o|has($k)) then . + {($k): $o[$k]} else . end))
      + ($o | with_entries(select(.key as $k | $ks | index($k) | not)));
  def ib_order: ["type","tag","listen","listen_port","users","network","version","psk","mode","method","password","obfs","up_mbps","down_mbps","tls","transport"];
  def tls_order: ["enabled","server_name","alpn","min_version","certificate_path","key_path","reality"];
  def rule_rank: if (.action // "") == "sniff" then 0
    elif (.protocol // "") == "bittorrent" then 1
    elif (.rule_set // "") == "geoip-cn" then 2 else 3 end;
  def cfg_tidy:
    (if .route.rules then .route.rules |= (to_entries | sort_by([(.value|rule_rank), .key]) | map(.value)) else . end)
    | (if .route then .route |= pick(["rules","rule_set"]) else . end)
    | (if .dns then .dns |= pick(["strategy"]) else . end)
    | (if .inbounds then .inbounds |= map((if .tls then .tls |= pick(tls_order) else . end) | pick(ib_order)) else . end)
    | (if .endpoints then .endpoints |= map(pick(["type","tag","system","name","mtu","address","private_key","listen_port","peers"])) else . end)
    | pick(["log","dns","inbounds","endpoints","outbounds","route"]);
'
CERT_REFS_JQ='[.inbounds[].tls.certificate_path?]'

L6=
LMODE_DEF='def lmode: if .type=="wireguard" then "dual" else .listen as $l | if $l == "::" then "dual" elif (($l // "")|test(":")) then "v6" else "v4" end end; '
CN_UA_CHROME='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36'
CN_UA_IPHONE='Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1'

# ── 内核安装与初始化 ──
core_install() {
  local tag=${1:-} tmp f="" sfx rel want name cands=("")
  [ -n "$tag" ] || tag=$(latest_tag) || {
    err "获取版本失败"
    return 1
  }
  if [ "$PM" = apk ]; then cands=("-musl" ""); else cands=("-glibc" ""); fi
  dim "下载 sing-box $tag …"
  tmp=$(mktemp -d)
  rel=$(curl -fsSL -m15 "https://api.github.com/repos/SagerNet/sing-box/releases/tags/$tag" 2>/dev/null)
  [ -n "$rel" ] || {
    sleep 2
    rel=$(curl -fsSL -m15 "https://api.github.com/repos/SagerNet/sing-box/releases/tags/$tag" 2>/dev/null)
  }
  [ -n "$rel" ] || yn "无法获取官方 SHA256（GitHub API 可能被限流），跳过校验继续安装？" n || {
    rm -rf "$tmp"
    return 1
  }
  for sfx in "${cands[@]}"; do
    want=
    name=sing-box-${tag#v}-linux-$ARCH$sfx.tar.gz
    rm -rf "$tmp/x"
    mkdir "$tmp/x"
    curl -fsSL --retry 2 --retry-delay 1 -m300 -o "$tmp/s.tgz" "https://github.com/SagerNet/sing-box/releases/download/$tag/$name" 2>/dev/null || continue
    want=$(jq -r --arg n "$name" '.assets[]?|select(.name==$n)|.digest//empty' <<<"$rel" 2>/dev/null)
    want=${want#sha256:}
    if [ -n "$want" ] && [ "$want" != "$(sha256sum "$tmp/s.tgz" | awk '{print $1}')" ]; then
      err "SHA256 校验失败：$name"
      rm -rf "$tmp"
      return 1
    fi
    tar -xzf "$tmp/s.tgz" -C "$tmp/x" 2>/dev/null || continue
    f=$(find "$tmp/x" -type f -name sing-box | head -n 1)
    [ -n "$f" ] || continue
    chmod +x "$f"
    "$f" version >/dev/null 2>&1 && break
    f=""
  done
  [ -n "$f" ] || {
    err "下载失败或无法运行"
    rm -rf "$tmp"
    return 1
  }
  [ -n "$want" ] || warn "未获取到官方 SHA256，已跳过校验"
  mkdir -p "$DIR" "$CERTS"
  if ! { install -m 755 "$f" "$BIN.new" && mv -f "$BIN.new" "$BIN"; }; then
    err "安装失败"
    rm -rf "$tmp" "$BIN.new"
    return 1
  fi
  rm -rf "$tmp"
  fix_perms
  refresh_ver
  ok "已安装 v$XVER"
}

cfg_init() {
  mkdir -p "$DIR" "$CERTS"
  rm -f "$DIR/new.json" "$META.tmp" "$RELAY_NFT.tmp" 2>/dev/null
  if [ ! -f "$CFG" ]; then
    cat >"$CFG" <<'EOF'
{
  "log": { "level": "warn" },
  "inbounds": []
}
EOF
  fi
  [ -f "$META" ] || echo '{}' >"$META"
  fix_perms
}

tls_json() { # $1=alpn  $2=最低 TLS 版本（留空/1.2 为默认，不写入）
  jq -nc --arg c "$CERTS/$CERT_DOMAIN.crt" --arg k "$CERTS/$CERT_DOMAIN.key" \
    --argjson a "$1" --arg v "${2:-}" \
    '{enabled:true}
     + (if ($a|length) > 0 then {alpn:$a} else {} end)
     + (if $v != "" and $v != "1.2" then {min_version:$v} else {} end)
     + {certificate_path:$c,key_path:$k}'
}

local_ip6() {
  local a
  a=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')
  [ -n "$a" ] || a=$(ip -6 addr show scope global 2>/dev/null | awk '$1=="inet6"{sub(/\/.*/,"",$2); print $2; exit}')
  echo "$a"
}

prep_listen() {
  [ "$1" = v6 ] || return 0
  L6=$(local_ip6)
  [ -n "$L6" ] || {
    err "无法获取本机 IPv6"
    return 1
  }
}

listen_jq() {
  case $1 in
    v4) echo 'if .type=="wireguard" then . else .listen="0.0.0.0" end' ;;
    v6) echo "if .type==\"wireguard\" then . else .listen=\"$L6\" end" ;;
    *) echo 'if .type=="wireguard" then . else .listen="::" end' ;;
  esac
}

# ── 入站创建 ──
# ── Socks / WireGuard（原生 endpoint） ──
# SOCKS 用户名/密码认证没有加密；不提供公网无认证代理开关。
ask_socks_user() { # $1=变量名 $2=提示
  local u
  ask u "$2" user
  [ "$u" = 0 ] && return 1
  [[ $u =~ ^[A-Za-z0-9._~-]{1,64}$ ]] || { err "用户名格式无效"; return 1; }
  printf -v "$1" '%s' "$u"
}

ask_socks_password() { # $1=变量名 $2=提示
  local p
  read -r -s -p "$2" p || return 1
  printf '\n'
  [ "$p" = 0 ] && return 1
  [ -n "$p" ] || p=$(openssl rand -hex 16) || return 1
  [ "$(LC_ALL=C; printf '%s' "$p" | wc -c)" -le 255 ] || { err "SOCKS5 密码最多 255 字节"; return 1; }
  printf -v "$1" '%s' "$p"
}

add_socks() {
  local port tag username password ib
  warn "SOCKS 认证及流量不加密；仅用于可信网络或加密隧道，并用防火墙限制来源"
  ask_port port tcp 1080 || return 1
  ask_socks_user username "用户名（1-64 位字母/数字/._~-，0=返回）" || return 1
  ask_socks_password password "密码（回车随机生成，0=返回）: " || return 1
  tag="socks-$port"
  ib=$(jq -nc --arg t "$tag" --argjson p "$port" --arg u "$username" --arg w "$password" \
    '{type:"socks",tag:$t,listen_port:$p,users:[{username:$u,password:$w}]}') || return 1
  commit_inbound "$tag" "$ib" '{}'
}

edit_socks_auth() {
  local tag=$1 username password
  warn "将替换此入站的全部 SOCKS 用户；不允许关闭认证"
  ask_socks_user username "新用户名（0=返回）" || return 1
  ask_socks_password password "新密码（回车随机生成，0=返回）: " || return 1
  jq_commit --arg t "$tag" --arg u "$username" --arg p "$password" "$JQ_IB"'
    cfg_map(if it==$t then .users=[{username:$u,password:$p}] else . end)' || return 1
  ok "SOCKS 认证已更新"
}

wg_keypair() {
  local out key value
  WG_PRIVATE='' WG_PUBLIC=''
  out=$("$BIN" generate wg-keypair 2>/dev/null) || { err "内核不支持生成 WireGuard 密钥，请升级官方完整版"; return 1; }
  while read -r key value; do
    case $key in PrivateKey:) WG_PRIVATE=$value ;; PublicKey:) WG_PUBLIC=$value ;; esac
  done <<<"$out"
  [[ $WG_PRIVATE =~ ^[A-Za-z0-9+/]{43}=$ && $WG_PUBLIC =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

wg_ready() {
  local v major minor
  v=$(core_version)
  IFS=. read -r major minor _ <<<"$v"
  [[ $major =~ ^[0-9]+$ && $minor =~ ^[0-9]+$ ]] || { err "无法识别内核版本"; return 1; }
  if [ "$major" -ne 1 ] || [ "$minor" -lt 11 ] || [ "$minor" -ge 17 ]; then
    err "此 endpoint 配置适用于 sing-box 1.11-1.16；请升级内核或按官方迁移指南调整"
    return 1
  fi
  case $("$BIN" version 2>/dev/null) in *with_wireguard*) ;; *) err "此内核未编译 with_wireguard，不能提供 WireGuard 服务"; return 1 ;; esac
}

wg_ask_addresses() { # $1=输出 JSON 数组变量 $2=提示 $3=默认 $4=host 时仅 /32 /128
  local value entry ip prefix max out='[]'
  ask value "$2（逗号分隔 CIDR，0=返回）" "$3"
  [ "$value" = 0 ] && return 1
  local -a entries=()
  IFS=, read -r -a entries <<<"$value"
  [ ${#entries[@]} -gt 0 ] && [[ $value != *, ]] || { err "地址不能为空"; return 1; }
  for entry in "${entries[@]}"; do
    ip=${entry%/*}; prefix=${entry##*/}
    [[ $entry == */* && $prefix =~ ^[0-9]{1,3}$ ]] || { err "地址必须带 CIDR 前缀"; return 1; }
    if valid_ipv4 "$ip"; then
      max=32
      # 禁止非标准前导零，避免同一地址重复分配。
      [[ $ip =~ (^|\.)0[0-9] ]] && { err "IPv4 不允许前导零"; return 1; }
    elif valid_ipv6 "$ip"; then max=128
    else err "无效 IP 地址"; return 1; fi
    prefix=$((10#$prefix))
    [ "$prefix" -gt 0 ] && [ "$prefix" -le "$max" ] || { err "CIDR 前缀无效"; return 1; }
    [ "${4:-}" != host ] || [ "$prefix" -eq "$max" ] || { err "客户端仅允许 /32 或 /128，防止越权使用其他隧道地址"; return 1; }
    entry="${ip,,}/$prefix"
    out=$(jq -c --arg a "$entry" '. + [$a] | unique' <<<"$out") || return 1
  done
  printf -v "$1" '%s' "$out"
}

wg_peer_input() { # 输出 WG_PEER / WG_CLIENT；客户端私钥只进入 META
  local addresses=$1 choice public private='' psk
  choose choice "客户端密钥" "生成新客户端密钥（私钥保存于 root-only meta.json）" "使用已有客户端公钥（私钥留在客户端）" || return 1
  if [ "$choice" = 1 ]; then
    wg_keypair || return 1
    public=$WG_PUBLIC; private=$WG_PRIVATE
  else
    ask public "客户端公钥（base64，0=返回）"
    [ "$public" = 0 ] && return 1
    [[ $public =~ ^[A-Za-z0-9+/]{43}=$ ]] || { err "公钥需为 32 字节 base64"; return 1; }
  fi
  psk=$(openssl rand -base64 32) || return 1
  WG_PEER=$(jq -nc --arg k "$public" --arg s "$psk" --argjson a "$addresses" \
    '{public_key:$k,pre_shared_key:$s,allowed_ips:$a}') || return 1
  WG_CLIENT=$(jq -nc --arg k "$public" --arg p "$private" \
    '{wg_clients:{($k):{private_key:$p}}}')
  WG_PRIVATE='' WG_PUBLIC=''
}

add_wireguard() {
  local port tag addresses client_addresses server_private ib metadata subnet
  wg_ready || return 1
  warn "WireGuard 使用用户态 endpoint（system=false），不创建系统网卡、不修改 IP 转发或防火墙"
  warn "内核独立监听 UDP 双栈；全局监听模式不限制 WireGuard，请用防火墙限制公网来源/地址族"
  ask_port port udp 51820 || return 1
  tag="wireguard-$port"
  subnet="10.77.$((port % 253 + 1))"
  wg_ask_addresses addresses "服务端隧道地址" "$subnet.1/24" || return 1
  wg_ask_addresses client_addresses "首个客户端隧道地址（每客户端唯一）" "$subnet.2/32" host || return 1
  wg_keypair || return 1
  server_private=$WG_PRIVATE
  wg_peer_input "$client_addresses" || return 1
  ib=$(jq -nc --arg t "$tag" --argjson p "$port" --arg k "$server_private" \
    --argjson a "$addresses" --argjson peer "$WG_PEER" \
    '{type:"wireguard",tag:$t,system:false,mtu:1408,address:$a,private_key:$k,listen_port:$p,peers:[$peer]}') || return 1
  metadata=$WG_CLIENT
  WG_PRIVATE='' WG_PUBLIC='' WG_PEER='' WG_CLIENT=''
  commit_inbound "$tag" "$ib" "$metadata"
}

wg_commit() { # $1=tag $2=完整配置 $3=该 tag 的新 META；失败同时恢复密钥元数据
  local oldmeta
  oldmeta=$(cat "$META") || return 1
  meta_set "$1" "$3" || return 1
  chmod 600 "$META"
  if ! cfg_commit "$2"; then
    meta_edit --argjson m "$oldmeta" '$m' || err "元数据恢复失败，请检查 meta.json"
    return 1
  fi
}

edit_wg_peer() {
  local tag=$1 choice idx key addresses n m peer clients
  choose choice "WireGuard 客户端" "添加客户端" "删除客户端" "更换客户端密钥 / PSK" || return 1
  if [ "$choice" != 1 ]; then
    local -a opts=() keys=()
    while IFS=$'\t' read -r key addresses; do
      [ -n "$key" ] || continue
      keys+=("$key"); opts+=("$addresses（${key:0:8}…）")
    done < <(jq -r --arg t "$tag" '.endpoints[]|select(.tag==$t)|.peers[]|[.public_key,(.allowed_ips|if type=="array" then join(", ") else . end)]|@tsv' "$CFG")
    [ ${#keys[@]} -gt 0 ] || { err "没有客户端"; return 1; }
    choose idx "选择客户端" "${opts[@]}" || return 1
    key=${keys[$((idx-1))]}
    if [ "$choice" = 2 ]; then
      yn "确认移除此客户端？旧客户端将立即失效" n || return 1
      n=$(jq --arg t "$tag" --arg k "$key" '.endpoints |= map(if .tag==$t then .peers |= map(select(.public_key!=$k)) else . end)' "$CFG") || return 1
      m=$(jq -c --arg t "$tag" --arg k "$key" '.[$t] // {} | del(.wg_clients[$k])' "$META") || return 1
      wg_commit "$tag" "$n" "$m" || return 1
      ok "客户端已删除"
      return 0
    fi
    yn "确认更换客户端密钥？旧密钥及 PSK 将立即失效" n || return 1
    addresses=$(jq -c --arg t "$tag" --arg k "$key" '.endpoints[]|select(.tag==$t)|.peers[]|select(.public_key==$k)|.allowed_ips|if type=="array" then . else [.] end' "$CFG")
  else
    wg_ask_addresses addresses "新客户端隧道地址（每客户端唯一，如 10.77.1.3/32）" '' host || return 1
  fi
  wg_peer_input "$addresses" || return 1
  peer=$WG_PEER; clients=$WG_CLIENT
  # 不允许新客户端窃取已有客户端地址；密钥轮换仅替换所选 peer。
  if jq -e --arg t "$tag" --arg k "${key:-}" --argjson p "$peer" '
    .endpoints[]|select(.tag==$t)|any(.peers[]; .public_key!=$k and
      (.public_key==$p.public_key or ((.allowed_ips|if type=="array" then . else [.] end) as $a | any($p.allowed_ips[]; . as $ip | $a|index($ip)))))' "$CFG" >/dev/null; then
    err "公钥或隧道地址已被其他客户端使用"; return 1
  fi
  n=$(jq --arg t "$tag" --arg k "${key:-}" --argjson p "$peer" '.endpoints |= map(if .tag==$t then .peers = ((.peers // [] | map(select(.public_key!=$k))) + [$p]) else . end)' "$CFG") || return 1
  m=$(jq -c --arg t "$tag" --arg k "${key:-}" --argjson c "$clients" '(.[$t] // {}) | del(.wg_clients[$k]) | .wg_clients = ((.wg_clients // {}) + $c.wg_clients)' "$META") || return 1
  WG_PEER='' WG_CLIENT=''
  wg_commit "$tag" "$n" "$m" || return 1
  ok "客户端已保存；请重新导出对应的 WireGuard 配置"
}

edit_wg_key() {
  local tag=$1 n
  yn "确认轮换服务端私钥？所有客户端都必须更新服务端公钥" n || return 1
  wg_keypair || return 1
  n=$(jq --arg t "$tag" --arg k "$WG_PRIVATE" '.endpoints |= map(if .tag==$t then .private_key=$k else . end)' "$CFG") || return 1
  WG_PRIVATE='' WG_PUBLIC=''
  cfg_commit "$n" || return 1
  ok "服务端密钥已轮换；请重新导出全部客户端配置"
}

edit_wg_address() {
  local tag=$1 addresses cur
  cur=$(jq -r --arg t "$tag" '.endpoints[]|select(.tag==$t)|.address|if type=="array" then join(",") else . end' "$CFG") || return 1
  wg_ask_addresses addresses "服务端隧道地址（请同步规划客户端地址）" "$cur" || return 1
  jq_commit --arg t "$tag" --argjson a "$addresses" '.endpoints |= map(if .tag==$t then .address=$a else . end)' || return 1
  ok "服务端隧道地址已更新"
}

add_ss() {
  local method port pw tag ib
  choose_map method "加密方式" \
    "2022-blake3-aes-128-gcm|2022-blake3-aes-128-gcm" \
    "2022-blake3-aes-256-gcm|2022-blake3-aes-256-gcm" \
    "2022-blake3-chacha20-poly1305|2022-blake3-chacha20-poly1305" || return
  ask_port port both 8388 || return
  pw=$(openssl rand -base64 "$(ss_key_len "$method")")
  tag="ss-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg m "$method" --arg p "$pw" \
    '{type:"shadowsocks",tag:$tag,listen_port:$port,method:$m,password:$p}')
  commit_inbound "$tag" "$ib" '{}'
}

sb_transport() { # $1=JSON $2=net $3=path $4=service_name
  case $2 in
    ws) jq -c --arg p "$3" '.transport={type:"ws",path:$p}' <<<"$1" ;;
    httpupgrade) jq -c --arg p "$3" '.transport={type:"httpupgrade",path:$p}' <<<"$1" ;;
    grpc) jq -c --arg s "$4" '.transport={type:"grpc",service_name:$s}' <<<"$1" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

sb_reality_tls() {
  jq -c --arg s "$R_DOMAIN" --arg k "$RPRIV" --arg i "$R_SID" '
    .tls={enabled:true,server_name:$s,
          reality:{enabled:true,handshake:{server:$s,server_port:443},private_key:$k,short_id:[$i]}}' <<<"$1"
}

sb_tls() { # $1=JSON $2=alpn $3=最低版本
  jq -c --argjson t "$(tls_json "$2" "$3")" '.tls=$t' <<<"$1"
}

sb_ask_transport() { # $1=net 变量 $2=alpn 变量 $3=是否允许 HTTPUpgrade
  local specs=("TCP|tcp" "WebSocket|ws" "gRPC|grpc") net
  [ "$3" = 1 ] && specs+=("HTTPUpgrade|httpupgrade")
  choose_map net "传输方式" "${specs[@]}" || return 1
  printf -v "$1" '%s' "$net"
  case $net in
    ws | httpupgrade) printf -v "$2" '%s' '["http/1.1"]' ;;
    grpc) printf -v "$2" '%s' '["h2"]' ;;
    *) printf -v "$2" '%s' '[]' ;;
  esac
}

add_stream_proxy() { # $1=vless|vmess|trojan
  local proto=$1 net sec port id pw flow="" path="" gsvc="" ib m='{}' tag alpn='[]' tlsmin=""
  local allow_upgrade=1
  [ "$proto" = trojan ] && allow_upgrade=0
  sb_ask_transport net alpn "$allow_upgrade" || return
  if [[ $net == ws || $net == httpupgrade ]]; then
    sec=tls
  else
    case $proto in
      vless) choose_map sec "安全类型" "REALITY|reality" "TLS|tls" || return ;;
      vmess)
        choose_map sec "安全类型" "TLS|tls" "REALITY|reality" "无加密|none" || return
        if [ "$sec" = none ] && [ "$net" != tcp ]; then
          err "gRPC 需要 TLS"
          return
        fi
        ;;
      trojan) choose_map sec "安全类型" "TLS|tls" "REALITY|reality" || return ;;
    esac
  fi
  case $sec in
    tls)
      pick_cert || return
      ask_port port tcp 443 || return
      ;;
    reality)
      ask_port port tcp 443 || return
      [ "$port" = 443 ] || warn "建议使用 443 端口"
      ask_reality_site || return
      ;;
    none)
      warn "明文传输，建议仅内网使用"
      ask_port port tcp 443 || return
      ;;
  esac
  ask_net_params "$net" path gsvc || return
  case $proto in
    vless)
      [ "$net" = tcp ] && flow=xtls-rprx-vision
      [ "$net" = tcp ] && tlsmin=1.3 || tlsmin=1.2
      id=$(cat /proc/sys/kernel/random/uuid)
      tag="vless-$net-$sec-$port"
      ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg id "$id" --arg flow "$flow" '
        {type:"vless",tag:$tag,listen_port:$port,
         users:[({uuid:$id} + (if $flow!="" then {flow:$flow} else {} end))]}')
      ;;
    vmess)
      id=$(cat /proc/sys/kernel/random/uuid)
      tag="vmess-$net-$sec-$port"
      ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg id "$id" \
        '{type:"vmess",tag:$tag,listen_port:$port,users:[{uuid:$id}]}')
      ;;
    trojan)
      pw=$(openssl rand -hex 16)
      tag="trojan-$net-$sec-$port"
      ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg pw "$pw" \
        '{type:"trojan",tag:$tag,listen_port:$port,users:[{password:$pw}]}')
      ;;
  esac
  ib=$(sb_transport "$ib" "$net" "$path" "$gsvc")
  case $sec in
    reality)
      ib=$(sb_reality_tls "$ib")
      m=$(jq -nc --arg p "$RPUB" '{pbk:$p}')
      ;;
    tls) ib=$(sb_tls "$ib" "$alpn" "$tlsmin") ;;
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

add_tuic() {
  local port id pw tag ib
  pick_cert || return
  ask_port port udp 443 || return
  id=$(cat /proc/sys/kernel/random/uuid)
  pw=$(openssl rand -hex 16)
  tag="tuic-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg id "$id" --arg pw "$pw" --argjson tls "$(tls_json '["h3"]' "")" \
    '{type:"tuic",tag:$tag,listen_port:$port,users:[{uuid:$id,password:$pw}],tls:$tls}')
  commit_inbound "$tag" "$ib" '{}'
}

add_naive() {
  local net port pw tag ib alpn
  choose_map net "传输方式" "HTTPS（TCP）|tcp" "QUIC（UDP）|udp" || return
  [ "$net" = tcp ] && alpn='["h2"]' || alpn='["h3"]'
  pick_cert || return
  ask_port port "$net" 443 || return
  pw=$(openssl rand -hex 16)
  tag="naive-$net-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg net "$net" --arg pw "$pw" --argjson tls "$(tls_json "$alpn" "")" \
    '{type:"naive",tag:$tag,listen_port:$port,network:$net,users:[{username:"user1",password:$pw}],tls:$tls}')
  commit_inbound "$tag" "$ib" '{}'
}

add_tls_pw() {
  local port pw tag ib
  pick_cert || return
  ask_port port "$3" 443 || return
  pw=$(openssl rand -hex 16)
  tag="$2-$port"
  ib=$(jq -nc --arg ty "$1" --arg tag "$tag" --argjson port "$port" --arg p "$pw" \
    --argjson tls "$(tls_json '[]')" '
    {type:$ty,tag:$tag,listen_port:$port,users:[{password:$p}],tls:$tls}')
  commit_inbound "$tag" "$ib" '{}'
}

add_hy2() {
  local port pw tag ib otype opw="" up down
  pick_cert || return
  ask_port port udp 443 || return
  choose_map otype "混淆方式" "关闭|" "Salamander|salamander" "Gecko|gecko" || return
  if [ -n "$otype" ]; then
    opw=$(openssl rand -hex 16)
    ask opw "混淆密码${D}（回车随机，0=返回）${N}" "$opw"
    [ "$opw" = 0 ] && return
    [ -n "$opw" ] || {
      err "混淆密码不能为空"
      return
    }
  fi
  ask up "上行 Mbps${D}（留空=BBR，0=返回）${N}" ""
  [ "$up" = 0 ] && return
  ask down "下行 Mbps${D}（留空=BBR，0=返回）${N}" ""
  [ "$down" = 0 ] && return
  if [ -n "$up" ] || [ -n "$down" ]; then
    [[ $up =~ ^[0-9]{1,5}$ && $down =~ ^[0-9]{1,5}$ ]] && [ "$((10#$up))" -gt 0 ] && [ "$((10#$down))" -gt 0 ] \
      || {
        err "上下行带宽需同时填写正整数（Mbps）"
        return
      }
  fi
  pw=$(openssl rand -hex 16)
  tag="hy2-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg p "$pw" --argjson tls "$(tls_json '[]')" '
    {type:"hysteria2",tag:$tag,listen_port:$port,users:[{password:$p}],tls:$tls}')
  if [ -n "$otype" ]; then
    ib=$(jq -c --arg t "$otype" --arg p "$opw" '.obfs={type:$t,password:$p}' <<<"$ib")
  fi
  if [ -n "$up" ]; then
    ib=$(jq -c --argjson u "$((10#$up))" --argjson d "$((10#$down))" '.up_mbps=$u | .down_mbps=$d' <<<"$ib")
  fi
  commit_inbound "$tag" "$ib" '{}'
}

add_anytls() { add_tls_pw anytls anytls tcp; }

add_snell() {
  local port psk tag ib mode=""
  choose_map mode "加密模式" "default（混淆 + AES）|" "unshaped（仅 AES）|unshaped" "unsafe-raw（明文）|unsafe-raw" || return
  ask_port port tcp 6160 || return
  psk=$(openssl rand -hex 16)
  tag="snell-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg k "$psk" --arg m "$mode" \
    '{type:"snell",tag:$tag,listen_port:$port,version:6,psk:$k}
     + (if $m != "" then {mode:$m} else {} end)')
  commit_inbound "$tag" "$ib" '{}'
}

# ── 分享链接 ──
wg_public_key() { # 从 X25519 私钥导出公钥，不把服务端私钥写入客户端配置
  local private=$1 public
  public=$({ printf '\060\056\002\001\000\060\005\006\003\053\145\156\004\042\004\040';
    printf '%s' "$private" | openssl base64 -d -A; } \
    | openssl pkey -inform DER -pubout -outform DER 2>/dev/null | tail -c 32 | openssl base64 -A) || return 1
  [[ $public =~ ^[A-Za-z0-9+/]{43}=$ ]] || return 1
  printf '%s' "$public"
}

wg_client_config() {
  local tag=$1 host=$2 port private public peer key client psk addresses routes dns idx=0
  port=$(jq -r --arg t "$tag" '.endpoints[]|select(.tag==$t)|.listen_port' "$CFG") || return 1
  private=$(jq -r --arg t "$tag" '.endpoints[]|select(.tag==$t)|.private_key' "$CFG") || return 1
  public=$(wg_public_key "$private") || { err "无法导出服务端公钥"; return 1; }
  private=
  [[ $host != *:* ]] || host="[$host]"
  while IFS= read -r peer; do
    idx=$((idx+1))
    key=$(jq -r '.public_key' <<<"$peer")
    client=$(jq -r --arg t "$tag" --arg k "$key" '.[$t].wg_clients[$k].private_key // ""' "$META") || return 1
    [ -n "$client" ] || client='<CLIENT_PRIVATE_KEY>'
    psk=$(jq -r '.pre_shared_key // ""' <<<"$peer")
    addresses=$(jq -r '.allowed_ips | if type=="array" then . else [.] end | join(", ")' <<<"$peer")
    routes='' dns=''
    [[ $addresses != *.* ]] || { routes='0.0.0.0/0'; dns=1.1.1.1; }
    if [[ $addresses == *:* ]]; then routes+="${routes:+, }::/0"; [ -n "$dns" ] || dns='2606:4700:4700::1111'; fi
    printf '# %s — client %s (%s…)\n[Interface]\nPrivateKey = %s\nAddress = %s\nMTU = 1408\n' "$tag" "$idx" "${key:0:8}" "$client" "$addresses"
    [ -z "$dns" ] || printf 'DNS = %s\n' "$dns"
    printf '\n[Peer]\nPublicKey = %s\n' "$public"
    [ -z "$psk" ] || printf 'PresharedKey = %s\n' "$psk"
    printf 'Endpoint = %s:%s\nAllowedIPs = %s\nPersistentKeepalive = 25\n\n' "$host" "$port" "$routes"
  done < <(jq -c --arg t "$tag" '.endpoints[]|select(.tag==$t)|.peers[]?' "$CFG")
  [ "$idx" -gt 0 ] || inf "暂无客户端；请在修改配置中添加客户端"
}

sb_yaml_stream() { # $1=net $2=path $3=service_name
  case $1 in
    grpc) printf '    network: grpc\n    grpc-opts:\n      grpc-service-name: %s\n' "$3" ;;
    ws) printf '    network: ws\n    ws-opts:\n      path: %s\n' "$2" ;;
    httpupgrade) printf '    network: ws\n    ws-opts:\n      path: %s\n      v2ray-http-upgrade: true\n' "$2" ;;
  esac
}

link_of() {
  if jq -e --arg t "$1" 'any(.endpoints[]?; .type=="wireguard" and .tag==$t)' "$CFG" >/dev/null 2>&1; then
    wg_client_config "$1" "$2"
    return $?
  fi
  local tag=$1 host=$2 sfx=${3:-} proto port cred flow net path gsvc sec sni sid pbk ssm ssp psk q pin name uh vj obfs_type obfs_pw hop uname upass netw sn su
  {
    read -r proto
    read -r port
    read -r cred
    read -r flow
    read -r net
    read -r path
    read -r gsvc
    read -r sec
    read -r sni
    read -r sid
    read -r pbk
    read -r ssm
    read -r ssp
    read -r psk
    read -r obfs_type
    read -r obfs_pw
    read -r hop
    read -r uname
    read -r upass
    read -r netw
  } < <(jq -rs --arg t "$tag" "$JQ_IB"'
    ((.[0]|cfg_list)[]|select(.tag==$t)) as $i | (.[1][$t] // {}) as $x
    | $i.users[0] as $u | $i.tls as $s | $i.transport as $r
    | [ $i.type, ($i.listen_port|tostring),
        ($u.uuid // $u.password // ""), ($u.flow // ""),
        ($r.type // "tcp"), ($r.path // ""), ($r.service_name // ""),
        (if ($s.enabled // false) != true then "none" elif $s.reality.enabled == true then "reality" else "tls" end),
        (if $s.reality.enabled == true then ($s.reality.handshake.server // "")
          else (($s.certificate_path // "") | split("/") | last // "" | sub("\\.crt$"; "")) end),
        ($s.reality.short_id[0] // ""), ($x.pbk // ""),
        ($i.method // ""), ($i.password // ""), ($i.psk // ""),
        ($i.obfs.type // ""), ($i.obfs.password // ""), ($x.hop // ""),
        ($u.username // ""), ($u.password // ""), ($i.network // "") ] | .[]' "$CFG" "$META")
  [ -n "$proto" ] || return 1
  name=$(urlenc "$tag$sfx")
  uh=$host
  [[ $host == *:* ]] && uh="[$host]"
  case $proto in
    socks)
      if [ -n "$uname" ]; then
        echo "socks5://$(urlenc "$uname"):$(urlenc "$upass")@$uh:$port#$name"
      else echo "socks5://$uh:$port#$name"; fi
      ;;
    vless)
      q="encryption=none&security=$sec&sni=$(urlenc "$sni")&fp=chrome"
      if [ "$sec" = reality ]; then
        q+="&pbk=$(urlenc "$pbk")&sid=$(urlenc "$sid")&spx=%2F"
      elif is_self "$CERTS/$sni.crt"; then
        pin=$(cert_pin "$CERTS/$sni.crt")
        [ -n "$pin" ] && q+="&pcs=$pin"
      fi
      [ -n "$flow" ] && q+="&flow=$(urlenc "$flow")"
      case $net in
        ws) q+="&type=ws&path=$(urlenc "$path")&host=$(urlenc "$sni")" ;;
        httpupgrade) q+="&type=httpupgrade&path=$(urlenc "$path")&host=$(urlenc "$sni")" ;;
        grpc) q+="&type=grpc&serviceName=$(urlenc "$gsvc")&mode=gun" ;;
        *) q+="&type=tcp" ;;
      esac
      echo "vless://$cred@$uh:$port?$q#$name"
      ;;
    vmess)
      if [ "$sec" = reality ]; then
        sn=$(sb_yaml_stream "$net" "$path" "$gsvc")
        printf '  - name: %s\n    type: vmess\n    server: %s\n    port: %s\n    uuid: %s\n    cipher: auto\n    tls: true\n    servername: %s\n    client-fingerprint: chrome\n    reality-opts:\n      public-key: %s\n      short-id: %s\n%s' \
          "$tag$sfx" "$host" "$port" "$cred" "$sni" "$pbk" "$sid" "$sn"
      else
        vj=$(jq -nc --arg ps "$tag$sfx" --arg add "$host" --argjson port "$port" --arg id "$cred" \
          --arg net "$net" --arg sec "$sec" --arg sni "$sni" --arg pth "$path" --arg svc "$gsvc" '
          {v:"2", ps:$ps, add:$add, port:$port, id:$id, aid:"0", scy:"aes-128-gcm", net:$net,
           type:(if $net=="grpc" then "gun" else "none" end),
           host:(if $net=="ws" or $net=="httpupgrade" then $sni else "" end),
           path:(if $net=="ws" or $net=="httpupgrade" then $pth elif $net=="grpc" then $svc else "" end),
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
        sn=$(sb_yaml_stream "$net" "$path" "$gsvc")
        printf '  - name: %s\n    type: trojan\n    server: %s\n    port: %s\n    password: %s\n    sni: %s\n    client-fingerprint: chrome\n    reality-opts:\n      public-key: %s\n      short-id: %s\n%s' \
          "$tag$sfx" "$host" "$port" "$cred" "$sni" "$pbk" "$sid" "$sn"
      else
        q="sni=$(urlenc "$sni")"
        [ -n "$sni" ] && is_self "$CERTS/$sni.crt" && q+="&allowInsecure=1"
        case $net in
          ws) q+="&type=ws&path=$(urlenc "$path")&host=$(urlenc "$sni")" ;;
          httpupgrade) q+="&type=httpupgrade&path=$(urlenc "$path")&host=$(urlenc "$sni")" ;;
          grpc) q+="&type=grpc&serviceName=$(urlenc "$gsvc")" ;;
          *) q+="&type=tcp" ;;
        esac
        echo "trojan://$(urlenc "$cred")@$uh:$port?$q#$name"
      fi
      ;;
    tuic)
      q="congestion_control=bbr&udp_relay_mode=native&alpn=h3&sni=$(urlenc "$sni")"
      [ -n "$sni" ] && is_self "$CERTS/$sni.crt" && q+="&allow_insecure=1"
      echo "tuic://$(urlenc "$cred"):$(urlenc "$upass")@$uh:$port?$q#$name"
      ;;
    naive)
      q="sni=$(urlenc "$sni")"
      [ -n "$sni" ] && is_self "$CERTS/$sni.crt" && q+="&insecure=1"
      if [ "$netw" = udp ]; then
        echo "naive+quic://$(urlenc "$uname"):$(urlenc "$upass")@$uh:$port?$q#$name"
      else echo "naive+https://$(urlenc "$uname"):$(urlenc "$upass")@$uh:$port?$q#$name"; fi
      ;;
    shadowsocks)
      su=$(printf '%s:%s' "$ssm" "$ssp" | base64 | tr -d '\n=' | tr '+/' '-_')
      echo "ss://$su@$uh:$port#$name"
      ;;
    hysteria2 | anytls)
      q="sni=$(urlenc "$sni")"
      if is_self "$CERTS/$sni.crt"; then
        q+="&insecure=1"
        if [ "$proto" = hysteria2 ]; then
          pin=$(cert_pin "$CERTS/$sni.crt")
          [ -n "$pin" ] && q+="&pinSHA256=$pin"
        fi
      fi
      if [ "$proto" = hysteria2 ] && [ -n "$obfs_type" ]; then
        q+="&obfs=$obfs_type&obfs-password=$(urlenc "$obfs_pw")"
      fi
      [ "$proto" = hysteria2 ] && [ -n "$hop" ] && port="$port,$hop"
      echo "$proto://$(urlenc "$cred")@$uh:$port/?$q#$name"
      ;;
    snell)
      # Surge 的 host 字段以逗号分隔，IPv6 直接写地址（不加方括号）；mode 为服务端字段，不写入 Surge 行
      echo "$tag$sfx = snell, $host, $port, psk=$psk, version=6"
      ;;
  esac
}

show_link() {
  local tag=$1 mode ty desc port mh hop sec h hs=() sfx
  IFS=$'\x1f' read -r mode ty desc port mh hop sec < <(jq -rs --arg t "$tag" "$JQ_IB$LMODE_DEF"'
    (.[1] // {}) as $m | (.[0]|cfg_list)[]|select(.tag==$t) |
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
  if [ "$ty" = hysteria2 ] && [ -n "$hop" ]; then kv 端口跳跃 "$hop/udp"; fi
  rule
  if [ -n "$mh" ] && ! is_self "$CERTS/$mh.crt"; then
    hs=("$mh")
  else
    get_ip
    # shellcheck disable=SC2206  # 借分词去掉空值
    case $mode in v4) hs=($IP4) ;; v6) hs=($IP6) ;; *) hs=($IP4 $IP6) ;; esac
    [ ${#hs[@]} -gt 0 ] || hs=(YOUR_IP)
  fi
  [ "$ty" = snell ] && inf "Surge 节点配置"
  case $ty in
    vmess | trojan) [ "$sec" = reality ] && inf "mihomo 客户端配置" ;;
  esac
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
  if [ -n "$mh" ] && is_self "$CERTS/$mh.crt"; then
    case $ty in
      anytls) warn "自签证书（$mh）：仅 insecure=1" ;;
      hysteria2) warn "自签证书（$mh）：已附指纹（pinSHA256）与 insecure=1，旧客户端不支持时请手动信任证书" ;;
      vless) warn "自签证书（$mh）：已附证书指纹（pcs），旧客户端不支持时开启不安全连接" ;;
      *) warn "自签证书（$mh）：链接已附不安全选项，旧客户端不支持时请手动信任证书" ;;
    esac
  fi
  inf "请确保防火墙已放行对应端口"
}

# ── 大陆直连 / BT 拦截 ──
cn_srs_v6() {
  local t rc=1
  t=$(mktemp) || return 1
  if "$BIN" rule-set decompile "$GEO_SRS" -o "$t" >/dev/null 2>&1 && jq -r '.rules[]?.ip_cidr[]?' "$t" 2>/dev/null | grep -q ':'; then rc=0; fi
  rm -f "$t"
  return $rc
}

cn_srs_ok() { [ -s "$GEO_SRS" ] && [ -z "$(find "$GEO_SRS" -mtime +7 2>/dev/null)" ] && cn_srs_v6; }

cn_set() {
  local on=$1
  if [ "$on" = 1 ]; then
    if ! cn_srs_ok; then
      dim "下载 geoip-cn…"
      if fetch_file "$GEO_SRS" \
        https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs \
        https://cdn.jsdelivr.net/gh/SagerNet/sing-geoip@rule-set/geoip-cn.srs; then
        chmod 644 "$GEO_SRS"
      elif [ -s "$GEO_SRS" ]; then
        warn "规则集更新失败，使用本地缓存"
      else
        err "下载规则集失败"
        return 1
      fi
      cn_srs_v6 || {
        err "geoip-cn 规则集不含 IPv6 CIDR，IPv6 不会受约束"
        return 1
      }
    fi
    jq_commit --arg p "$GEO_SRS" "$ROUTE_DEF"'
      route_set(
        .rule_set = ([{"tag":"geoip-cn","type":"local","path":$p}]
          + ((.rule_set // []) | map(select(.tag != "geoip-cn"))))
        | .rules = ([{"rule_set":"geoip-cn","rule_set_ip_cidr_match_source":true,"action":"reject"}]
          + ((.rules // []) | map(select((.rule_set // "") != "geoip-cn"))))
      )' || return 1
  else
    jq_commit "$ROUTE_DEF"'
      if .route then route_set(
        .rule_set = ((.rule_set // []) | map(select(.tag != "geoip-cn")))
        | .rules = ((.rules // []) | map(select((.rule_set // "") != "geoip-cn")))
      ) else . end' || return 1
  fi
  if [ "$on" = 1 ]; then ok "已开启"; else ok "已关闭"; fi
}

bt_set() {
  local on=$1
  jq_commit --argjson on "$on" "$ROUTE_DEF"'
    def bt_rule: ((.action // "") == "sniff" and (has("protocol")|not))
      or ((.protocol // "") == "bittorrent" and (.action // "") == "reject");
    if $on == 1 then
      route_set(.rules = ([{"action":"sniff"},{"protocol":"bittorrent","action":"reject"}]
        + ((.rules // []) | map(select(bt_rule | not)))))
    elif .route then
      route_set(.rules = ((.rules // []) | map(select(bt_rule | not))))
    else . end' || return 1
  if [ "$on" = 1 ]; then ok "已开启"; else ok "已关闭"; fi
}

# ── 钩子：内核差异与修改入站的字段处理器 ──

core_arch() {
  case $(uname -m) in
    x86_64 | amd64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    *) return 1 ;;
  esac
}

core_check() { "$BIN" check -c "$1"; }
fix_perms_extra() { :; }
cfg_check_tmp() { core_check "$1"; }
cfg_install() { mv -f "$1" "$CFG"; }
cfg_resync() { :; }

core_version() { "$BIN" version 2>/dev/null | head -1 | awk '{print $3}'; }

core_gen_keypair() { "$BIN" generate reality-keypair; }

inb_after_add() {
  # endpoint 也属于出口；显式创建 direct，避免仅有 WG 时将流量路由回隧道。
  jq --arg t "${2:-}" '
    if any(.endpoints[]?; .type=="wireguard" and .tag==$t) then
      if any(.outbounds[]?; .tag=="sb-wg-direct" and .type!="direct") then error("sb-wg-direct 标签被其他出口使用")
      else .outbounds = ((.outbounds // []) | if any(.tag=="sb-wg-direct") then . else . + [{type:"direct",tag:"sb-wg-direct"}] end)
        | .route.rules = ((.route.rules // []) + [{inbound:[$t],action:"route",outbound:"sb-wg-direct"}]) end
    else . end' <<<"$1"
}

listen_v6_note() { inf "已绑定 $L6（变更需重设）"; }

# ── 出口优先 ──
# dns.strategy（未配置 dns 服务器时内核使用内置本地解析器）
egress_get() {
  case $(jq -r '.dns.strategy // empty' "$CFG" 2>/dev/null) in
    prefer_ipv4) echo prefer4 ;;
    prefer_ipv6) echo prefer6 ;;
    ipv4_only) echo only4 ;;
    ipv6_only) echo only6 ;;
    *) echo default ;;
  esac
}

egress_apply() {
  local s
  case $1 in
    default) s= ;;
    prefer4) s=prefer_ipv4 ;;
    prefer6) s=prefer_ipv6 ;;
    only4) s=ipv4_only ;;
    only6) s=ipv6_only ;;
    *)
      err "无效的出口优先模式"
      return 1
      ;;
  esac
  if [ -z "$s" ]; then
    jq_commit '
      if .dns then
        (if (.dns | keys) == ["strategy"] then del(.dns) else .dns |= del(.strategy) end)
      else . end' || return 1
    return 0
  fi
  jq_commit --arg s "$s" '.dns = ((.dns // {}) + {strategy:$s})' || return 1
}

# ── 修改入站字段 ──
edit_summary() { # $1=tag：打印当前摘要（screen 之后调用）
  local tag=$1 ty desc port portk l v
  IFS='|' read -r ty desc port portk < <(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(.tag==$t)|"\(ib_kind)|\(ib_desc)|\(ib_port)|\(ib_port_disp)"' "$CFG")
  [ -n "$ty" ] || return 1
  row 类型 "$desc"
  row 端口 "$port/$portk"
  while IFS=$'\t' read -r l v; do
    [ -n "$l" ] && row "$l" "$v"
  done < <(jq -rs --arg t "$tag" "$JQ_IB"'
    (.[1][$t] // {}) as $m
    | (.[0]|cfg_list)[] | select(.tag==$t)
    | (if (.transport.path // "") != "" then ["路径", .transport.path] else empty end),
      (if (.transport.service_name // "") != "" then ["gRPC 服务名", .transport.service_name] else empty end),
      (if .tls.reality.enabled == true then ["伪装域名", (.tls.reality.handshake.server // "")]
       elif (.tls.certificate_path // "") != "" then ["证书", ((.tls.certificate_path | split("/") | last) | sub("\\.crt$"; ""))] else empty end),
      (if .type=="shadowsocks" then ["加密方式", .method] else empty end),
      (if .type=="socks" then ["用户名", (.users[0].username // "无")] else empty end),
      (if .type=="wireguard" then ["服务端地址", (.address | if type=="array" then join(", ") else . end)],
         ["客户端数", ((.peers // []) | length | tostring)], ["MTU", (.mtu // 1408 | tostring)] else empty end),
      (if .type=="naive" then ["传输方式", (if (.network // "tcp")=="udp" then "QUIC（UDP）" else "HTTPS（TCP）" end)] else empty end),
      (if .type=="snell" then ["加密模式", (.mode // "default")] else empty end),
      (if .type=="hysteria2" then
         (if .obfs.type then ["混淆", .obfs.type] else ["混淆", "关闭"] end),
         (if .up_mbps then ["带宽", "\(.up_mbps)/\(.down_mbps) Mbps"] else ["带宽", "BBR"] end),
         ["端口跳跃", ($m.hop // "" | if . == "" then "关闭" else . end)]
       else empty end),
      (if ((.users[0].flow // "") != "") then ["流控", .users[0].flow] else empty end)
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
    tls) edit_opt "更换证书" cert ;;
  esac
}

edit_options() { # $1=tag：填充 EDIT_OPTS / EDIT_ACTS
  local tag=$1 proto sec net
  IFS='|' read -r proto sec net < <(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(.tag==$t)|"\(ib_type)|\(ib_sec)|\(ib_net)"' "$CFG")
  [ -n "$proto" ] || return 1
  edit_opt "修改端口" port
  case $proto in
    socks)
      edit_opt "修改认证" socks_auth
      edit_opt "重置密码" pw
      ;;
    wireguard)
      edit_opt "管理客户端" wg_peer
      edit_opt "轮换服务端密钥" wg_key
      edit_opt "修改服务端隧道地址" wg_address
      ;;
    vless | vmess)
      add_net_edit_opts "$net"
      add_sec_edit_opts "$sec"
      edit_opt "重置 UUID" uuid
      ;;
    shadowsocks)
      edit_opt "修改加密方式" method
      edit_opt "重置密码" pw
      ;;
    trojan)
      add_net_edit_opts "$net"
      if [ "$sec" = reality ]; then
        edit_opt "修改伪装域名" sni
      else
        edit_opt "更换证书" cert
      fi
      edit_opt "重置密码" pw
      ;;
    tuic)
      edit_opt "更换证书" cert
      edit_opt "重置 UUID" uuid
      edit_opt "重置密码" pw
      ;;
    naive)
      edit_opt "更换证书" cert
      edit_opt "修改传输方式" net
      edit_opt "重置密码" pw
      ;;
    hysteria2)
      edit_opt "更换证书" cert
      edit_opt "重置密码" pw
      edit_opt "修改混淆" obfs
      edit_opt "带宽设置" bw
      edit_opt "端口跳跃" hop
      ;;
    anytls)
      edit_opt "更换证书" cert
      edit_opt "重置密码" pw
      ;;
    snell)
      edit_opt "重置 PSK" pw
      edit_opt "修改加密模式" mode
      ;;
  esac
  return 0
}

edit_sni() {
  local tag=$1 cur d
  cur=$(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(.tag==$t)|.tls.reality.handshake.server // ""' "$CFG")
  ask_clean_domain d "伪装域名${D}（0=返回）${N}" "$cur" || return 1
  jq_commit --arg t "$tag" --arg d "$d" '.inbounds |= map(if .tag==$t then .tls.server_name=$d | .tls.reality.handshake.server=$d else . end)' || return 1
  ok "伪装域名已更新"
}

edit_mode() {
  local tag=$1 cur m
  cur=$(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(.tag==$t)|.mode // "default"' "$CFG")
  choose_map m "Snell 加密模式" "default（混淆 + AES）|default" "unshaped（仅 AES）|unshaped" "unsafe-raw（明文）|unsafe-raw" || return 1
  [ "$m" = "$cur" ] && {
    inf "未更改"
    return 1
  }
  if [ "$m" = default ]; then
    jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then del(.mode) else . end)' || return 1
  else
    jq_commit --arg t "$tag" --arg m "$m" '.inbounds |= map(if .tag==$t then .mode=$m else . end)' || return 1
  fi
  ok "加密模式已更新"
}

edit_path() {
  local tag=$1 cur p lb
  IFS='|' read -r cur lb < <(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(.tag==$t)|"\(.transport.path // "")|\(if .transport.type=="httpupgrade" then "HTTPUpgrade 路径" else "WebSocket 路径" end)"' "$CFG")
  ask p "${lb}${D}（0=返回）${N}" "$cur"
  [ "$p" = 0 ] && return 1
  [[ $p == /* ]] || p="/$p"
  valid_ws_path "$p" || {
    err "路径含非法字符"
    return 1
  }
  jq_commit --arg t "$tag" --arg p "$p" '.inbounds |= map(if .tag==$t then .transport.path=$p else . end)' || return 1
  ok "${lb}已更新"
}

edit_gsvc() {
  local tag=$1 cur g
  cur=$(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(.tag==$t)|.transport.service_name // ""' "$CFG")
  ask g "gRPC 服务名${D}（0=返回）${N}" "$cur"
  [ "$g" = 0 ] && return 1
  valid_grpc_name "$g" || {
    err "服务名含非法字符"
    return 1
  }
  jq_commit --arg t "$tag" --arg g "$g" '.inbounds |= map(if .tag==$t then .transport.service_name=$g else . end)' || return 1
  ok "gRPC 服务名已更新"
}

edit_net() { # Naive：切换 HTTPS（TCP）/ QUIC（UDP）
  local tag=$1 cur port net alpn newtag
  cur=$(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(.tag==$t)|.network // "tcp"' "$CFG")
  choose_map net "传输方式" "HTTPS（TCP）|tcp" "QUIC（UDP）|udp" || return 1
  [ "$net" = tcp ] && alpn='["h2"]' || alpn='["h3"]'
  [ "$net" = "$cur" ] && {
    inf "未更改"
    return 1
  }
  port=$(jq -r --arg t "$tag" "$JQ_IB"'cfg_list[]|select(.tag==$t)|ib_port' "$CFG")
  port_switch_free "$tag" "$port" "$net" || return 1
  newtag=$tag
  case $tag in naive-*) newtag="naive-$net-$port" ;; esac
  if [ "$newtag" != "$tag" ] && jq -e --arg n "$newtag" "$JQ_IB"'cfg_list|any(it==$n)' "$CFG" >/dev/null 2>&1; then
    err "标签 $newtag 已存在"
    return 1
  fi
  jq_commit --arg old "$tag" --arg new "$newtag" --arg n "$net" --argjson a "$alpn" "$JQ_IB"'
    cfg_map(if it==$old then it=$new | .network=$n | .tls.alpn=$a else . end)' || return 1
  [ "$newtag" != "$tag" ] && meta_move "$tag" "$newtag"
  PICKED=$newtag
  ok "传输方式已更新"
}

edit_obfs() {
  local tag=$1 oc otype opw
  choose_map oc "混淆方式" "关闭|1" "Salamander|2" "Gecko|3" || return 1
  if [ "$oc" = 1 ]; then
    jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then del(.obfs) else . end)' || return 1
  else
    [ "$oc" = 2 ] && otype=salamander || otype=gecko
    opw=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.obfs.password // empty' "$CFG")
    [ -n "$opw" ] || opw=$(openssl rand -hex 16)
    ask opw "混淆密码${D}（回车随机，0=返回）${N}" "$opw"
    [ "$opw" = 0 ] && return 1
    [ -n "$opw" ] || {
      err "混淆密码不能为空"
      return 1
    }
    jq_commit --arg t "$tag" --arg ty "$otype" --arg p "$opw" '.inbounds |= map(if .tag==$t then .obfs={type:$ty,password:$p} else . end)' || return 1
  fi
  ok "混淆已更新"
}

edit_bw() {
  local tag=$1 cur h
  cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|if .up_mbps then "\(.up_mbps)/\(.down_mbps) Mbps" else "BBR" end' "$CFG")
  ask h "带宽${D}（上行/下行 Mbps，如 100/100，留空=BBR，当前 $cur，0=返回）${N}" ""
  [ "$h" = 0 ] && return 1
  if [ -z "$h" ]; then
    jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then del(.up_mbps,.down_mbps) else . end)' || return 1
  else
    [[ $h =~ ^([0-9]{1,5})/([0-9]{1,5})$ ]] || {
      err "格式：上行/下行，如 100/100"
      return 1
    }
    jq_commit --arg t "$tag" --argjson u "$((10#${BASH_REMATCH[1]}))" --argjson d "$((10#${BASH_REMATCH[2]}))" \
      '.inbounds |= map(if .tag==$t then .up_mbps=$u | .down_mbps=$d else . end)' || return 1
  fi
  ok "带宽已更新"
}

main "$@"
