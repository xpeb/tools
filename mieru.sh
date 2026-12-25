#!/usr/bin/env bash

if [ -z "${BASH_VERSION:-}" ]; then
  command -v apk >/dev/null 2>&1 && apk add --no-cache bash >/dev/null 2>&1
  command -v bash >/dev/null 2>&1 && exec bash "$0" "$@"
  echo "需要 bash" >&2; exit 1
fi

umask 077
shopt -s lastpipe
export DEBIAN_FRONTEND=noninteractive

USR=mita
SVC=mita
DIR=/usr/local/etc/mita
BIN=$DIR/mita
CFG=$DIR/server_config.json
META=$DIR/meta.json
MARK=$DIR/.created
UDS_DIR=/run/mita
UDS_SOCK=$UDS_DIR/mita.sock
LIB_DIR=/var/lib/mita
LOG_FILE=/run/$SVC.log
PID_FILE=/run/$SVC.pid
SVC_UNIT=/etc/systemd/system/$SVC.service
SVC_INIT=/etc/init.d/$SVC

PM=; INIT=; ARCH=; VER=; IP4=; IP6=; IPDONE=; HRS=; BUF=; PICKED=; PORT_BUSY=
DNS_OPTS=(USE_FIRST_IP PREFER_IPv4 PREFER_IPv6 ONLY_IPv4 ONLY_IPv6)
LOG_LEVELS=(DEFAULT FATAL ERROR WARN INFO DEBUG TRACE)

# ── UI ──
if [ -t 1 ]; then
  R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; D=$'\e[2m'; B=$'\e[1m'; N=$'\e[0m'
else
  R=; G=; Y=; C=; D=; B=; N=
fi

cls()  { printf '\033[H\033[2J'; }
mkhr() { printf -v HRS '%*s' "$1" ''; HRS=${HRS// /─}; }
hr()   { printf '%s%s%s\n' "$D" "$HRS" "$N"; }
say()  { printf '%s\n' "$*"; BUF+="$*"$'\n'; }
rule() { say "$D$HRS$N"; }
ok()   { say "$G✓$N $*"; }
err()  { say "$R✗$N $*"; }
warn() { say "$Y!$N $*"; }
dim()  { printf '%s%s%s\n' "$D" "$*" "$N"; }
inf()  { say "$(dim "$@")"; }
row()  { printf '%s%s%s: %s\n' "$D" "$1" "$N" "$2"; }
kv()   { say "$(row "$@")"; }
bad()  { printf '%s✗%s %s\n' "$R" "$N" "$*" >&2; }
on_int() { echo; exit 0; }

# 百分号编码按 UTF-8 原始字节处理（不能直接用 printf "'$c" 转换非 ASCII 字节）
urlenc() { jq -rn --arg s "$1" '$s|@uri'; }
wlen() { local s=$1 b; b=$(LC_ALL=C; printf '%s' "${#s}"); echo $(( ${#s} + (b - ${#s}) / 2 )); }

item() {
  if [ -n "${3:-}" ]; then printf '%s%s %s%s\n' "$3" "$1" "$2" "$N"
  else printf '%s%s%s %s\n' "$C" "$1" "$N" "$2"; fi
}

ask() {
  local _d=${3:-} _r
  read -r -p "${C}›${N} $2${_d:+ ${D}[$_d]${N}}: " _r || { echo; exit 0; }
  _r=${_r#"${_r%%[![:space:]]*}"}
  _r=${_r%"${_r##*[![:space:]]}"}
  printf -v "$1" '%s' "${_r:-$_d}"
}

yn() {
  local d=${2:-y} r h
  if [ "$d" = y ]; then h='Y/n'; else h='y/N'; fi
  read -r -p "${C}›${N} $1 ${D}[$h]${N}: " r || exit 0
  r=${r:-$d}; [[ $r == [Yy]* ]]
}

choose() {
  local __v=$1 __t=$2 __i=1 __c __o; shift 2
  dim "$__t"
  for __o in "$@"; do item "$__i" "$__o"; __i=$((__i + 1)); done
  item 0 "返回"
  while :; do
    ask __c "请选择" 0
    if ! [[ $__c =~ ^[0-9]{1,4}$ ]]; then bad "无效选择"; continue; fi
    __c=$((10#$__c))
    if [ "$__c" -gt "$#" ]; then bad "无效选择"; continue; fi
    [ "$__c" -eq 0 ] && return 1
    printf -v "$__v" '%s' "$__c"; return 0
  done
}

sel() {
  local __v
  item 0 "${2:-返回}"
  ask "$1" "请选择" 0
  __v=${!1}
  if [[ $__v =~ ^[0-9]{1,4}$ ]]; then printf -v "$1" '%s' "$((10#$__v))"
  else printf -v "$1" '%s' "$__v"; fi
  return 0
}

# 序号输入统一约定：0=返回，合法序号写入 $1；取消或空列表返回 1
ask_index() {
  local v n=$2 label=$3
  if ! [[ $n =~ ^[0-9]+$ ]] || [ "$n" -eq 0 ]; then inf "暂无项目"; return 1; fi
  while :; do
    ask v "$label${D}（0=返回）${N}" 0
    [[ $v =~ ^[0-9]{1,6}$ ]] || { bad "序号无效"; continue; }
    v=$((10#$v))
    [ "$v" -eq 0 ] && return 1
    if [ "$v" -le "$n" ]; then
      printf -v "$1" '%s' "$v"; return 0
    fi
    bad "序号无效"
  done
}

pause() {
  [ -n "$BUF" ] || return 0
  local _
  read -r -p "${D}按回车返回${N}" _ || exit 0
  BUF=
}

screen() {
  local name=Mieru ver=$VER cnt=0 ports='' notice=$BUF hdr out
  BUF=
  cls
  if [ -f "$CFG" ]; then
    { IFS= read -r cnt; IFS= read -r ports; } < <(jq -r '[
      (.portBindings|length),
      ([.portBindings[]?|((if .port then (.port|tostring) else .portRange end)+"/"+(.protocol|ascii_downcase))]|if length>3 then (.[0:3]|join(","))+",+"+((length-3)|tostring) else join(",") end)
    ]|.[]' "$CFG" 2>/dev/null)
    [[ $cnt =~ ^[0-9]+$ ]] || cnt=0
  fi
  hdr="$name"; out="${B}${name}${N}"
  if [ -n "$ver" ]; then hdr+=" v$ver"; out+=" ${D}v$ver${N}"; fi
  if proxy_running 2>/dev/null; then hdr+=" ● 运行中"; out+=" ${G}●${N} 运行中"
  elif is_up 2>/dev/null; then hdr+=" ◐ 代理未运行"; out+=" ${Y}◐${N} 代理未运行"
  else hdr+=" ○ 已停止"; out+=" ${R}○${N} 已停止"; fi
  hdr+=" · 入站 $cnt"; out+=" ${D}· 入站 $cnt${N}"
  if [ -n "$ports" ]; then hdr+=" · 端口 $ports"; out+=" ${D}· 端口 $ports${N}"; fi
  printf '%s\n' "$out"
  [ -n "${1:-}" ] && printf '%s› %s%s\n' "$D" "$1" "$N"
  mkhr "$(wlen "$hdr")"; hr
  if [ -n "$notice" ]; then printf '%s' "$notice"; hr; fi
}

# ── 环境 ──
detect() {
  [ "$(id -u)" = 0 ] || { err "请以 root 身份运行"; exit 1; }
  # shellcheck disable=SC1091
  . /etc/os-release 2>/dev/null
  case " ${ID:-} ${ID_LIKE:-} " in
    *" alpine "*) PM=apk ;;
    *" debian "*|*" ubuntu "*) PM=apt ;;
    *) err "不支持此系统"; exit 1 ;;
  esac
  if [ "$PM" = apk ]; then
    if ! command -v rc-service >/dev/null 2>&1 || [ ! -d /run/openrc ]; then err "缺少 OpenRC"; exit 1; fi
    INIT=openrc
  else
    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then err "缺少 systemd"; exit 1; fi
    INIT=systemd
  fi
  # mita 官方 tar 包仅提供 amd64 / arm64
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) err "不支持的架构 $(uname -m)（mita 仅支持 amd64/arm64）"; exit 1 ;;
  esac
}

pkg() {
  if [ "$PM" = apt ]; then apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=(curl jq tar ca-certificates)
  for c in curl jq tar sha256sum od; do command -v "$c" >/dev/null 2>&1 || need=1; done
  [ -s /etc/ssl/certs/ca-certificates.crt ] || need=1
  if [ "$PM" = apk ]; then
    pk+=(libcap-utils)
    command -v setcap >/dev/null 2>&1 || need=1
  fi
  [ $need = 0 ] && return 0
  dim "安装依赖…"
  pkg "${pk[@]}" || { err "依赖安装失败：${pk[*]}"; exit 1; }
}

has_v6_global() {
  ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1 && return 0
  awk '$4=="00" && $1 !~ /^f[cd]/ {f=1} END{exit !f}' /proc/net/if_inet6 2>/dev/null
}

# ── 用户/权限 ──
mark_add() { grep -qx "$1" "$MARK" 2>/dev/null || printf '%s\n' "$1" >> "$MARK"; }

ensure_user() {
  local made_group=0 parent=${DIR%/*}
  [ -d "$parent" ] || install -d -m 755 "$parent" || return 1
  mkdir -p "$DIR" || return 1
  if ! grep -q "^$USR:" /etc/group; then
    if [ "$PM" = apt ]; then groupadd -r "$USR" || return 1
    else addgroup -S "$USR" || return 1; fi
    made_group=1
    mark_add group
  fi
  if id "$USR" >/dev/null 2>&1; then return 0; fi
  if [ "$PM" = apt ]; then
    useradd -r -g "$USR" -M -d /nonexistent -s /usr/sbin/nologin "$USR"
  else
    adduser -S -D -H -h /nonexistent -G "$USR" -s /sbin/nologin "$USR"
  fi
  if ! id "$USR" >/dev/null 2>&1; then
    err "创建用户失败"
    if [ $made_group = 1 ]; then
      if [ "$PM" = apt ]; then groupdel "$USR" >/dev/null 2>&1 || true; else delgroup "$USR" >/dev/null 2>&1 || true; fi
      sed -i '/^group$/d' "$MARK" 2>/dev/null || true
    fi
    return 1
  fi
  mark_add user
  return 0
}

set_cap() {
  command -v setcap >/dev/null 2>&1 || return 0
  getcap "$BIN" 2>/dev/null | grep -q cap_net_bind_service && return 0
  setcap cap_net_bind_service=+ep "$BIN" 2>/dev/null || warn "setcap 失败，无法监听 <1024 端口"
}

fix_perms() {
  id "$USR" >/dev/null 2>&1 || return 0
  [ -d "$DIR" ] || return 0
  if ! chown root:"$USR" "$DIR" 2>/dev/null || ! chmod 750 "$DIR" 2>/dev/null; then return 1; fi
  if [ -f "$CFG" ] && { ! chown root:"$USR" "$CFG" || ! chmod 640 "$CFG"; }; then return 1; fi
  if [ -f "$META" ] && { ! chown root:root "$META" || ! chmod 600 "$META"; }; then return 1; fi
  if [ -f "$BIN" ]; then
    chown root:root "$BIN" 2>/dev/null || true
    chmod 755 "$BIN" || return 1
    if [ "$INIT" = openrc ]; then set_cap; fi
  fi
  return 0
}

# ── 服务 ──
is_up() {
  if [ "$INIT" = systemd ]; then systemctl is-active --quiet "$SVC" >/dev/null 2>&1
  elif [ "$INIT" = openrc ]; then rc-service "$SVC" status >/dev/null 2>&1
  else return 1; fi
}

is_enabled() {
  if [ "$INIT" = systemd ]; then systemctl is-enabled --quiet "$SVC" >/dev/null 2>&1
  elif [ "$INIT" = openrc ]; then rc-update show default 2>/dev/null | awk -v s="$SVC" '$1==s{f=1} END{exit !f}'
  else return 1; fi
}

# mita 在代理启动失败时仍可能保留 RPC 守护进程，必须检查 status 中的 RUNNING
proxy_running() {
  is_up || return 1
  [ -x "$BIN" ] || return 1
  local t=()
  command -v timeout >/dev/null 2>&1 && t=(timeout 3)
  MITA_UDS_PATH="$UDS_SOCK" "${t[@]}" "$BIN" status 2>/dev/null | grep -Fq 'mita server status is "RUNNING"'
}

svc() {
  local a=$1
  if [ "$INIT" = systemd ]; then
    case $a in start|restart) systemctl reset-failed "$SVC" >/dev/null 2>&1 || true ;; esac
    systemctl "$a" "$SVC" >/dev/null 2>&1
  elif [ "$INIT" = openrc ]; then
    case $a in
      start) rc-service "$SVC" start >/dev/null 2>&1 ;;
      stop) rc-service "$SVC" stop >/dev/null 2>&1 ;;
      restart) rc-service "$SVC" stop >/dev/null 2>&1 || true; rc-service "$SVC" start >/dev/null 2>&1 ;;
      enable) rc-update add "$SVC" default >/dev/null 2>&1 ;;
      disable) rc-update del "$SVC" default >/dev/null 2>&1 ;;
    esac
  else return 1; fi
}

svc_write() {
  if [ "$INIT" = systemd ]; then
    cat >"$SVC_UNIT" <<EOF
[Unit]
Description=Mieru mita proxy server
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
User=$USR
Group=$USR
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
Environment="MITA_CONFIG_JSON_FILE=$CFG"
Environment="MITA_LOG_NO_TIMESTAMP=true"
Environment="MITA_UDS_PATH=$UDS_SOCK"
ExecStartPre=+/bin/sh -c 'mkdir -p $UDS_DIR $LIB_DIR && chown $USR:$USR $UDS_DIR $LIB_DIR && chmod 775 $UDS_DIR $LIB_DIR'
ExecStart=$BIN run
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
Nice=-10

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$SVC_UNIT" && systemctl daemon-reload >/dev/null 2>&1
  elif [ "$INIT" = openrc ]; then
    cat >"$SVC_INIT" <<EOF
#!/sbin/openrc-run
description="Mieru mita proxy server"

depend() {
  need net
  after firewall
}

command="$BIN"
command_args="run"
command_user="$USR:$USR"
command_background=true
pidfile="$PID_FILE"
rc_ulimit="-n 1048576"
start_stop_daemon_args="--stdout $LOG_FILE --stderr $LOG_FILE"
export MITA_CONFIG_JSON_FILE="$CFG"
export MITA_LOG_NO_TIMESTAMP=true
export MITA_UDS_PATH="$UDS_SOCK"

start_pre() {
  mkdir -p "$UDS_DIR" "$LIB_DIR" || return 1
  chown "$USR:$USR" "$UDS_DIR" "$LIB_DIR" || return 1
  chmod 775 "$UDS_DIR" "$LIB_DIR"
  touch "$LOG_FILE" || return 1
  chown "$USR:$USR" "$LOG_FILE"
  chmod 640 "$LOG_FILE"
  ulimit -n 1048576 2>/dev/null || true
}
EOF
    chmod 755 "$SVC_INIT"
  else return 1; fi
}

logs_live() {
  local _
  screen "实时日志"
  dim "按 Ctrl-C 返回"
  trap ':' INT
  if [ "$INIT" = systemd ]; then journalctl -u "$SVC" -n 20 -f --no-pager
  else touch "$LOG_FILE" 2>/dev/null || true; tail -n 20 -f "$LOG_FILE"; fi
  trap on_int INT
  return 0
}

# 输出 /proc/net 中落在 [s,e] 内的监听端口（TCP 仅 LISTEN，UDP 为全部绑定）；/proc 不可读时回退 ss / netstat
proc_listen_ports() {
  local s=$1 e=$2 proto=${3,,} f istcp=0
  local -a files=()
  if [ "$proto" = tcp ]; then istcp=1; fi
  for f in /proc/net/$proto /proc/net/${proto}6; do
    [ -r "$f" ] && files+=("$f")
  done
  if [ ${#files[@]} -gt 0 ]; then
    awk -v s="$s" -v e="$e" -v tcp="$istcp" '
      function hx(h, i,n,c) {
        n=0
        for(i=1;i<=length(h);i++){c=index("0123456789ABCDEF",toupper(substr(h,i,1)))-1; if(c<0)return -1; n=n*16+c}
        return n
      }
      (tcp != 1 || $4 == "0A") {
        p=hx(substr($2,length($2)-3))
        if(p>=s && p<=e && !seen[p]++) print p
      }' "${files[@]}" 2>/dev/null
    return 0
  fi
  if command -v ss >/dev/null 2>&1; then
    if [ "$proto" = tcp ]; then ss -ltnH 2>/dev/null; else ss -lunH 2>/dev/null; fi
  elif command -v netstat >/dev/null 2>&1; then
    if [ "$proto" = tcp ]; then netstat -ltn 2>/dev/null; else netstat -lun 2>/dev/null; fi
  fi | awk -v s="$s" -v e="$e" '
    $1 != "Proto" {
      for (i = 1; i <= NF; i++) if ($i ~ /:/) {
        n = $i; sub(/^.*:/, "", n)
        if (n + 0 >= s && n + 0 <= e && !seen[n + 0]++) { print n + 0; break }
      }
    }'
}

# 端口/范围内是否有占用；占用端口写入 PORT_BUSY
port_range_used() {
  PORT_BUSY=$(proc_listen_ports "$1" "$2" "$3" | head -n 1)
  [ -n "$PORT_BUSY" ]
}

port_used() { port_range_used "$1" "$1" "$2"; }

# [s,e] 内所有端口都在监听
port_range_all_listening() {
  local n
  n=$(proc_listen_ports "$1" "$2" "$3" | wc -l | tr -d ' ')
  [ "$n" -eq $(( $2 - $1 + 1 )) ]
}

refresh_ver() { VER=$("$BIN" version 2>/dev/null | awk 'NR==1{print $1}' | sed 's/^v//'); }

bindings_listening() {
  local pr proto s e lp
  local -a rows=()
  mapfile -t rows < <(jq -r '.portBindings[]? | [.protocol, (if .port then (.port|tostring) else (.portRange|split("-")[0]) end), (if .port then (.port|tostring) else (.portRange|split("-")[1]) end)] | @tsv' "$CFG" 2>/dev/null)
  [ ${#rows[@]} -gt 0 ] || return 1
  for pr in "${rows[@]}"; do
    IFS=$'\t' read -r proto s e <<<"$pr"
    lp=${proto,,}
    port_range_all_listening "$s" "$e" "$lp" || return 1
  done
  return 0
}

reload() {
  local mode=${1:-restart} nport nuser i
  nport=$(jq -r '.portBindings|length' "$CFG" 2>/dev/null)
  nuser=$(jq -r '.users|length' "$CFG" 2>/dev/null)
  [[ $nport =~ ^[0-9]+$ ]] || { err "读取配置失败"; return 1; }
  [[ $nuser =~ ^[0-9]+$ ]] || { err "读取配置失败"; return 1; }
  if [ "$nport" -eq 0 ] || [ "$nuser" -eq 0 ]; then
    if [ "$mode" = start ]; then
      if [ "$nport" -eq 0 ]; then err "尚未新增端口，无法启动"; else err "尚未添加用户，无法启动"; fi
      return 1
    fi
    svc stop >/dev/null 2>&1 || true
    svc disable >/dev/null 2>&1 || true
    if is_up; then err "停止服务失败"; return 1; fi
    if [ "$nport" -eq 0 ]; then inf "尚未新增端口，服务已停止"; else inf "尚无用户，服务已停止"; fi
    return 0
  fi
  if [ "$mode" = keep ]; then
    if ! is_up; then
      inf "配置已保存（服务当前未启动）"
      return 0
    fi
    mode=restart
  fi
  if ! svc enable; then err "启用服务失败"; return 1; fi
  svc restart || true
  for ((i=0; i<12; i++)); do
    if proxy_running && bindings_listening; then return 0; fi
    sleep 0.5
  done
  err "服务启动失败或未监听全部端口，请查看日志"
  svc stop || true
  return 1
}

pub_ip() {
  local f=$1 re=$2 u ip; shift 2
  for u; do
    ip=$(curl -"$f"fsS -m4 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ $re ]] && { printf '%s\n' "$ip"; return 0; }
  done
  return 1
}

get_ip() {
  [ -n "$IPDONE" ] && return 0
  IP4=$(pub_ip 4 '^[0-9]+(\.[0-9]+){3}$' https://api.ipify.org https://ifconfig.me https://icanhazip.com)
  if has_v6_global; then
    IP6=$(pub_ip 6 '^[0-9a-fA-F:]*:[0-9a-fA-F:]*$' https://api6.ipify.org https://ifconfig.me https://icanhazip.com)
  fi
  IPDONE=1
}

# ── 元数据与配置 ──
meta_get() { [ -f "$META" ] && jq -r --arg k "$1" 'if has($k) then (.[$k] | tostring) else "" end' "$META" 2>/dev/null; }
meta_update() {
  if jq "$@" "$META" >"$META.tmp" 2>/dev/null && [ -s "$META.tmp" ]; then
    mv -f "$META.tmp" "$META" && chmod 600 "$META" && return 0
  fi
  rm -f "$META.tmp"; err "保存设置失败"; return 1
}

gen_pass() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }
# 可正常提供代理入站：至少一个用户和一个端口绑定
has_inbound() { [ -f "$CFG" ] && jq -e '((.users|length)>0) and ((.portBindings|length)>0)' "$CFG" >/dev/null 2>&1; }

valid_user_name() {
  local LC_ALL=C s=${1-}
  [ ${#s} -ge 1 ] && [ ${#s} -le 64 ] && [[ $s != *[[:cntrl:]]* ]]
}

ask_user_pass() {
  local _v=$1 _def _p
  local LC_ALL=C
  _def=$(gen_pass)
  while :; do
    ask _p "密码${D}（回车随机，0=返回）${N}" "$_def"
    [ "$_p" = 0 ] && return 1
    if [ ${#_p} -gt 64 ] || [[ $_p == *[[:cntrl:]]* ]]; then bad "密码需为 1-64 字节且不含控制字符"; continue; fi
    printf -v "$_v" '%s' "$_p"; return 0
  done
}

spec_bounds() {
  local s=$1 a b
  [[ $s =~ ^[0-9]{1,5}(-[0-9]{1,5})?$ ]] || return 1
  a=${s%-*}; b=${s#*-}
  a=$((10#$a)); b=$((10#$b))
  [ "$a" -ge 1025 ] && [ "$b" -le 65535 ] && [ "$a" -le "$b" ] || return 1
  printf '%s %s\n' "$a" "$b"
}

binding_conflict() {
  local proto=$1 s=$2 e=$3 idx pr ps pe rows
  rows=$(jq -r '.portBindings|to_entries[]?|[
      (.key|tostring), .value.protocol,
      (if .value.port then (.value.port|tostring) else (.value.portRange|split("-")[0]) end),
      (if .value.port then (.value.port|tostring) else (.value.portRange|split("-")[1]) end)
    ]|@tsv' "$CFG" 2>/dev/null)
  while IFS=$'\t' read -r idx pr ps pe; do
    [ -n "$idx" ] || continue
    [ "$pr" = "$proto" ] || continue
    if [ "$s" -le "$pe" ] && [ "$ps" -le "$e" ]; then return 0; fi
  done <<<"$rows"
  return 1
}

cfg_shape_ok() {
  jq -e 'type=="object" and (.portBindings|type)=="array" and (.users|type)=="array"' "$1" >/dev/null 2>&1
}

cfg_valid() {
  jq -e '
    type=="object" and (.portBindings|type)=="array" and (.users|type)=="array" and
    all(.portBindings[]; (.protocol=="TCP" or .protocol=="UDP") and
      ((has("port") and (.port|type)=="number" and (.port%1)==0 and .port>=1025 and .port<=65535 and (has("portRange")|not)) or
       (has("portRange") and (.portRange|type)=="string" and (.portRange|test("^[0-9]{1,5}-[0-9]{1,5}$")) and ((.portRange|split("-")|map(tonumber)) as [$a,$b] | $a>=1025 and $b<=65535 and $a<=$b) and (has("port")|not)))) and
    all(.users[]; (.name?|type)=="string" and (.name|utf8bytelength>=1) and (.name|utf8bytelength<=64) and
      (((.password? // "")|type)=="string") and (((.password? // "")|utf8bytelength)<=64) and
      ((.password? // "")!="" or (.hashedPassword? // "")!="")) and
    ((.users|map(.name)|length) == (.users|map(.name)|unique|length)) and
    ((.mtu? // null)==null or ((.mtu|type)=="number" and (.mtu%1)==0 and .mtu>=1280 and .mtu<=1500)) and
    ((.loggingLevel? // "INFO") as $l | ["DEFAULT","FATAL","ERROR","WARN","INFO","DEBUG","TRACE"] | index($l) != null) and
    (((.dns? // {})|type)=="object") and
    ((.dns.dualStack? // "USE_FIRST_IP") as $d | ["USE_FIRST_IP","PREFER_IPv4","PREFER_IPv6","ONLY_IPv4","ONLY_IPv6"] | index($d) != null)
  ' "$1" >/dev/null 2>&1
}

cfg_init() {
  mkdir -p "$DIR" || return 1
  rm -f "$DIR/.new.json" "$DIR/.old.json" "$META.tmp" 2>/dev/null
  if [ ! -f "$META" ] || ! jq -e 'type=="object"' "$META" >/dev/null 2>&1; then echo '{}' >"$META"; fi
  if [ ! -f "$CFG" ] || ! cfg_shape_ok "$CFG"; then
    jq -n '{portBindings:[],users:[],loggingLevel:"INFO",mtu:1400,dns:{dualStack:"PREFER_IPv4"}}' >"$CFG" || return 1
  fi
  fix_perms
}

cfg_commit() {
  local new=$1 tmp=$DIR/.new.json old=$DIR/.old.json was_proxy=0 was_enabled=0
  rm -f "$tmp" "$old"
  printf '%s\n' "$new" | jq . >"$tmp" 2>/dev/null || { err "配置 JSON 无效"; rm -f "$tmp"; return 1; }
  if ! cfg_valid "$tmp"; then err "配置字段校验失败"; rm -f "$tmp"; return 1; fi
  if [ -f "$CFG" ]; then cp -p "$CFG" "$old" || { err "备份配置失败"; rm -f "$tmp"; return 1; }; fi
  if proxy_running; then was_proxy=1; fi
  if is_enabled; then was_enabled=1; fi
  if ! mv -f "$tmp" "$CFG"; then err "写入配置失败"; rm -f "$tmp" "$old"; return 1; fi
  if ! fix_perms; then err "设置配置权限失败"; fi
  if reload keep; then rm -f "$old"; return 0; fi
  err "配置应用失败，已回滚"
  if [ -s "$old" ]; then
    mv -f "$old" "$CFG" || { err "恢复原配置失败，备份在 $old"; return 1; }
  else
    rm -f "$CFG"
  fi
  fix_perms || true
  # reload 失败时已停止服务；按变更前的代理运行与开机启用状态恢复旧配置
  if [ "$was_proxy" = 1 ]; then
    reload >/dev/null 2>&1 || warn "旧配置服务恢复失败"
  else
    svc stop >/dev/null 2>&1 || true
    if [ "$was_enabled" = 1 ]; then svc enable >/dev/null 2>&1 || true; else svc disable >/dev/null 2>&1 || true; fi
  fi
  return 1
}

jq_commit() { local n; n=$(jq "$@" "$CFG") || { err "生成配置失败"; return 1; }; cfg_commit "$n"; }

# ── 内核安装/更新 ──
latest_ver() {
  local tag i
  for i in 1 2 3; do
    tag=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' \
      https://github.com/enfein/mieru/releases/latest 2>/dev/null | sed 's#.*/##')
    if [[ $tag =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then printf '%s\n' "${BASH_REMATCH[1]}"; return 0; fi
    sleep 2
  done
  return 1
}

core_install() {
  local ver=${1:-} tmp asset url want got f
  [ -n "$ver" ] || ver=$(latest_ver) || { err "获取版本失败"; return 1; }
  asset="mita_${ver}_linux_${ARCH}.tar.gz"
  url="https://github.com/enfein/mieru/releases/download/v$ver/$asset"
  tmp=$(mktemp -d) || { err "创建临时目录失败"; return 1; }
  dim "下载 mita v$ver（$ARCH）…"
  if ! curl -fsSL -m180 -o "$tmp/$asset" "$url" 2>/dev/null; then
    rm -rf "$tmp"; err "下载失败"; return 1
  fi
  want=$(curl -fsSL -m30 "$url.sha256.txt" 2>/dev/null | awk '{print $1; exit}' | tr -d '\r')
  want=${want,,}
  if ! [[ $want =~ ^[0-9a-f]{64}$ ]]; then rm -rf "$tmp"; err "未找到官方 SHA256"; return 1; fi
  got=$(sha256sum "$tmp/$asset" 2>/dev/null | awk '{print $1}')
  if [ "$got" != "$want" ]; then rm -rf "$tmp"; err "SHA256 校验失败"; return 1; fi
  mkdir -p "$tmp/x"
  if ! tar -xzf "$tmp/$asset" -C "$tmp/x" 2>/dev/null; then rm -rf "$tmp"; err "解压失败"; return 1; fi
  f=$(find "$tmp/x" -type f -name mita | head -n 1)
  if [ -z "$f" ]; then rm -rf "$tmp"; err "未找到 mita 二进制"; return 1; fi
  chmod +x "$f"
  if ! "$f" version >/dev/null 2>&1; then rm -rf "$tmp"; err "二进制无法运行"; return 1; fi
  mkdir -p "$DIR"
  if ! install -m 755 "$f" "$BIN.new" || ! mv -f "$BIN.new" "$BIN"; then
    rm -rf "$tmp" "$BIN.new"; err "安装失败"; return 1
  fi
  rm -rf "$tmp"
  fix_perms; refresh_ver
  return 0
}

# ── IP/主机校验与分享链接 ──
valid_ipv4() {
  local ip=${1-} o a b c d
  [[ $ip =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  IFS=. read -r a b c d <<<"$ip"
  for o in "$a" "$b" "$c" "$d"; do
    [[ $o == 0 || $o != 0* ]] || return 1
    [ "$((10#$o))" -le 255 ] || return 1
  done
  return 0
}

# 将无压缩冒号的冒号分隔段计数到 _V6N，并校验每段 1-4 位十六进制
_ipv6_side_count() {
  local s=$1 g
  _V6N=0
  [ -n "$s" ] || return 0
  [[ $s != :* && $s != *: ]] || return 1
  local IFS=:
  for g in $s; do
    [[ $g =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    _V6N=$((_V6N + 1))
  done
}

valid_ipv6() {
  local ip=${1-} last left right n compress=0
  [[ -n $ip && $ip == *:* && $ip =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
  [[ $ip != *:::* ]] || return 1
  if [[ $ip == *::* ]]; then
    [[ ${ip#*::} != *::* ]] || return 1
    compress=1
  fi
  if [[ $ip == *.* ]]; then
    last=${ip##*:}
    valid_ipv4 "$last" || return 1
    ip=${ip%"$last"}0:0
  fi
  left=${ip%%::*}; right=${ip#*::}
  if [ "$compress" = 1 ]; then
    _ipv6_side_count "$left" || return 1; n=$_V6N
    _ipv6_side_count "$right" || return 1; n=$((n + _V6N))
    [ "$n" -lt 8 ]
  else
    [[ $ip != :* && $ip != *: ]] || return 1
    _ipv6_side_count "$ip" || return 1
    [ "$_V6N" -eq 8 ]
  fi
}

valid_ip() { valid_ipv4 "${1-}" || valid_ipv6 "${1-}"; }

valid_host() {
  local h=${1-} label
  local -a parts=()
  valid_ip "$h" && return 0
  [ -n "$h" ] && [ "${#h}" -le 253 ] || return 1
  [[ $h =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  [[ $h != .* && $h != *. && $h != *..* ]] || return 1
  IFS=. read -ra parts <<<"$h"
  for label in "${parts[@]}"; do
    [[ $label =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || return 1
  done
  return 0
}

pick_user() {
  local n
  PICKED=
  n=$(jq '.users|length' "$CFG" 2>/dev/null || echo 0)
  if [ "$n" -eq 1 ]; then
    PICKED=$(jq -r '.users[0].name' "$CFG")
    return 0
  fi
  if [ "$n" -eq 0 ]; then err "暂无用户，请先添加用户"; return 1; fi
  jq -r '.users|to_entries[]|"\(.key+1)\t\(.value.name)"' "$CFG" | while IFS=$'\t' read -r i name; do item "$i" "$name"; done
  item 0 "返回"
  ask_index PICKED "$n" "用户序号"
}

show_link() {
  local uname pw mtu ch mode h q uh proto v rows
  local -a hosts=()
  screen "分享链接"
  if ! jq -e '(.portBindings|length) > 0' "$CFG" >/dev/null 2>&1; then err "暂无端口绑定，请先添加端口"; return 1; fi
  pick_user || return 1
  uname=$PICKED
  pw=$(jq -r --arg n "$uname" '.users[]|select(.name==$n)|(.password // "")' "$CFG" 2>/dev/null)
  if [ -z "$pw" ]; then err "用户 $uname 没有可用明文密码"; return 1; fi
  mtu=$(jq -r '.mtu // 1400' "$CFG")
  kv 用户 "$uname"
  kv MTU "$mtu"
  kv 端口 "$(jq -r '[.portBindings[]|((if .port then (.port|tostring) else .portRange end) + "/" + .protocol)]|join(", ")' "$CFG")"
  rule
  # 官方默认多路复用为 LOW；避免 HIGH 过度激进
  q="profile=default&mtu=$mtu&multiplexing=MULTIPLEXING_LOW&handshake-mode=HANDSHAKE_STANDARD"
  rows=$(jq -r '.portBindings[]|[.protocol, (if .port then (.port|tostring) else .portRange end)]|@tsv' "$CFG" 2>/dev/null)
  while IFS=$'\t' read -r proto v; do
    [ -n "$proto" ] || continue
    q+="&port=$(urlenc "$v")&protocol=$(urlenc "$proto")"
  done <<<"$rows"

  ch=$(meta_get share_host)
  if [ -n "$ch" ]; then
    hosts=("$ch")
  else
    mode=$(jq -r '.listenIPAddress // empty' "$CFG")
    if [ -n "$mode" ] && [ "$mode" != "0.0.0.0" ] && [ "$mode" != "::" ]; then
      hosts=("$mode")
    else
      get_ip
      [ -n "$IP4" ] && hosts+=("$IP4")
      [ -n "$IP6" ] && hosts+=("$IP6")
      if [ ${#hosts[@]} -eq 0 ]; then hosts=("YOUR_IP"); warn "未获取到公网 IP，请手动替换链接中的 YOUR_IP"; fi
    fi
  fi
  for h in "${hosts[@]}"; do
    uh=$h
    if [[ $h == *:* ]]; then uh="[$h]"; fi
    say "mierus://$(urlenc "$uname"):$(urlenc "$pw")@$uh?$q"
  done
  inf "请确保防火墙已放行上述端口（TCP/UDP 按端口列表）"
  return 0
}

# ── 用户管理 ──
next_user_name() {
  local i=1
  while jq -e --arg n "user$i" '.users|any(.name==$n)' "$CFG" >/dev/null 2>&1; do i=$((i + 1)); done
  printf 'user%s\n' "$i"
}

menu_users() {
  local c n uidx name np defname
  while :; do
    screen "用户管理"
    n=$(jq '.users|length' "$CFG" 2>/dev/null || echo 0)
    [[ $n =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -eq 0 ]; then dim "暂无用户"; else
      jq -r '.users|to_entries[]|"\(.key+1)\t\(.value.name)"' "$CFG" | while IFS=$'\t' read -r i name; do printf '%-3s %s\n' "$i" "$name"; done
    fi
    item 1 "新增用户"
    item 2 "删除用户"
    item 3 "重置密码"
    sel c
    case $c in
      1)
        defname=$(next_user_name)
        ask name "用户名${D}（1-64 字节，0=返回）${N}" "$defname"
        [ "$name" = 0 ] && continue
        valid_user_name "$name" || { err "用户名无效（1-64 字节且不含控制字符）"; continue; }
        if jq -e --arg n "$name" '.users|any(.name==$n)' "$CFG" >/dev/null 2>&1; then
          err "用户已存在"; continue
        fi
        ask_user_pass np || continue
        jq_commit --arg n "$name" --arg p "$np" '.users += [{name:$n,password:$p}]' && ok "已添加用户 $name"
        ;;
      2)
        ask_index uidx "$n" "删除用户序号" || continue
        name=$(jq -r --argjson i "$((uidx - 1))" '.users[$i].name' "$CFG")
        yn "确认删除用户 $name？" n || continue
        if jq_commit --argjson i "$((uidx - 1))" 'del(.users[$i])'; then ok "已删除用户 $name"; else err "删除用户失败"; fi
        ;;
      3)
        ask_index uidx "$n" "重置密码用户序号" || continue
        name=$(jq -r --argjson i "$((uidx - 1))" '.users[$i].name' "$CFG")
        ask_user_pass np || continue
        jq_commit --argjson i "$((uidx - 1))" --arg p "$np" '.users[$i].password=$p | del(.users[$i].hashedPassword)' && ok "已重置 $name 的密码"
        ;;
      0) return 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 入站与端口管理 ──
default_port() {
  local proto=$1 p=2027 tries=0 lp
  lp=${proto,,}
  while [ $tries -lt 200 ] && [ $p -le 65535 ]; do
    if ! binding_conflict "$proto" "$p" "$p" && ! port_used "$p" "$lp"; then
      printf '%s\n' "$p"; return 0
    fi
    p=$((p + 1)); tries=$((tries + 1))
  done
  printf '2027\n'
}

# 提示并校验端口或范围，规范字符串写入 $1；0=返回
ask_binding() {
  local out=$1 proto=$2 p b s e def
  def=$(default_port "$proto")
  while :; do
    ask p "端口${D}（$proto，1025-65535 或范围，0=返回）${N}" "$def"
    [ "$p" = 0 ] && return 1
    b=$(spec_bounds "$p") || { bad "端口格式无效（1025-65535）"; continue; }
    read -r s e <<<"$b"
    if binding_conflict "$proto" "$s" "$e"; then bad "与现有端口冲突"; continue; fi
    if port_range_used "$s" "$e" "$proto"; then bad "端口 $PORT_BUSY 已被系统占用"; continue; fi
    if [ "$s" = "$e" ]; then printf -v "$out" '%s' "$s"
    else printf -v "$out" '%s-%s' "$s" "$e"; fi
    return 0
  done
}

append_binding_json() {
  local proto=$1 spec=$2 json=$3
  if [[ $spec == *-* ]]; then
    jq --arg p "$proto" --arg r "$spec" '.portBindings += [{portRange:$r,protocol:$p}]' <<<"$json"
  else
    jq --arg p "$proto" --argjson n "$spec" '.portBindings += [{port:$n,protocol:$p}]' <<<"$json"
  fi
}

menu_add() {
  local c proto spec new name pw n defname=mieru
  screen "新增入站"
  choose c "端口协议" "TCP" "UDP" || return 1
  case $c in 1) proto=TCP ;; 2) proto=UDP ;; esac
  ask_binding spec "$proto" || return 1
  new=$(cat "$CFG")
  n=$(jq '.users|length' "$CFG" 2>/dev/null || echo 0)
  if [ "$n" -eq 0 ]; then
    while :; do
      ask name "用户名${D}（0=返回）${N}" "$defname"
      [ "$name" = 0 ] && return 1
      valid_user_name "$name" || { bad "用户名无效（1-64 字节）"; continue; }
      break
    done
    ask_user_pass pw || return 1
    new=$(jq --arg n "$name" --arg p "$pw" '.users += [{name:$n,password:$p}]' <<<"$new") || { err "生成配置失败"; return 1; }
  fi
  new=$(append_binding_json "$proto" "$spec" "$new") || { err "生成配置失败"; return 1; }
  cfg_commit "$new" || return 1
  is_up || reload start >/dev/null 2>&1
  ok "入站已添加：$proto $spec"
  show_link
}

menu_ports() {
  local c proto spec new idx n pc lines
  while :; do
    screen "端口管理"
    lines=$(jq -r '(.portBindings|length), (.portBindings|to_entries[]|[
        (.key+1|tostring), .value.protocol,
        (if .value.port then (.value.port|tostring) else .value.portRange end)
      ]|@tsv)' "$CFG" 2>/dev/null || true)
    n=${lines%%$'\n'*}; [[ $n =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -eq 0 ]; then dim "暂无端口绑定"; else
      while IFS=$'\t' read -r i proto spec; do [ -n "$i" ] && printf '%-3s %-4s %s\n' "$i" "$proto" "$spec"; done < <(printf '%s\n' "$lines" | tail -n +2)
    fi
    item 1 "新增端口"
    item 2 "删除端口"
    sel c
    case $c in
      1)
        choose pc "协议" "TCP" "UDP" || continue
        if [ "$pc" = 1 ]; then proto=TCP; else proto=UDP; fi
        ask_binding spec "$proto" || continue
        new=$(append_binding_json "$proto" "$spec" "$(cat "$CFG")") || { err "生成配置失败"; continue; }
        if cfg_commit "$new"; then
          ok "已添加端口 $proto $spec"
        else
          err "添加端口失败"
        fi
        ;;
      2)
        ask_index idx "$n" "端口序号" || continue
        IFS=$'\t' read -r proto spec < <(jq -r --argjson i "$((idx - 1))" '.portBindings[$i]|[.protocol, (if .port then (.port|tostring) else .portRange end)]|@tsv' "$CFG")
        [ -n "$spec" ] || { err "端口不存在"; continue; }
        yn "确认删除端口 $proto $spec？" n || continue
        jq_commit --argjson i "$((idx - 1))" 'del(.portBindings[$i])' && ok "已删除端口 $proto $spec"
        ;;
      0) return 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 设置 ──
menu_settings() {
  local c v old h idx
  while :; do
    screen "设置"
    row "MTU" "$(jq -r '.mtu // 1400' "$CFG")"
    row "DNS 策略" "$(jq -r '.dns.dualStack // "USE_FIRST_IP"' "$CFG")"
    old=$(jq -r '.listenIPAddress // empty' "$CFG")
    row "监听 IP" "${old:-全部}"
    h=$(meta_get share_host)
    row "分享主机" "${h:-自动}"
    row "日志级别" "$(jq -r '.loggingLevel // "INFO"' "$CFG")"
    item 1 "修改 MTU"
    item 2 "DNS 策略"
    item 3 "监听 IP"
    item 4 "分享主机"
    item 5 "日志级别"
    sel c
    case $c in
      1)
        v=$(jq -r '.mtu // 1400' "$CFG")
        ask v "MTU${D}（1280-1500，当前 $v，0=返回）${N}" "$v"
        [ "$v" = 0 ] && continue
        if ! [[ $v =~ ^[0-9]{4}$ ]] || [ "$((10#$v))" -lt 1280 ] || [ "$((10#$v))" -gt 1500 ]; then
          err "MTU 需在 1280-1500 之间"; continue
        fi
        jq_commit --argjson m "$((10#$v))" '.mtu=$m' && ok "MTU: $((10#$v))"
        ;;
      2)
        choose idx "DNS 策略" "${DNS_OPTS[@]}" || continue
        v=${DNS_OPTS[$((idx - 1))]}
        jq_commit --arg v "$v" '.dns = ((.dns // {}) + {dualStack:$v})' && ok "DNS 策略：$v"
        ;;
      3)
        old=$(jq -r '.listenIPAddress // empty' "$CFG")
        ask h "监听 IP${D}（0=返回，- 全部）${N}" "$old"
        [ "$h" = 0 ] && continue
        if [[ $h == \[*\] ]]; then h=${h:1:${#h}-2}; fi
        if [ -z "$h" ] || [ "$h" = "-" ]; then
          jq_commit 'del(.listenIPAddress)' && ok "监听 IP: 全部"
        elif valid_ip "$h"; then
          jq_commit --arg ip "$h" '.listenIPAddress=$ip' && ok "监听 IP: $h"
        else
          err "IP 地址无效"
        fi
        ;;
      4)
        ask h "分享主机${D}（域名或 IP，0=返回，- 自动）${N}" "$(meta_get share_host)"
        [ "$h" = 0 ] && continue
        if [[ $h == \[*\] ]]; then h=${h:1:${#h}-2}; fi
        if [ -z "$h" ] || [ "$h" = "-" ]; then
          meta_update 'del(.share_host)' && ok "分享主机：自动"
        elif valid_host "$h"; then
          meta_update --arg h "$h" '.share_host = $h' && ok "分享主机：$h"
        else
          err "主机名无效"
        fi
        ;;
      5)
        choose idx "日志级别" "${LOG_LEVELS[@]}" || continue
        v=${LOG_LEVELS[$((idx - 1))]}
        jq_commit --arg v "$v" '.loggingLevel=$v' && ok "日志级别：$v"
        ;;
      0) return 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 服务/更新/卸载 ──
menu_svc() {
  local c
  while :; do
    screen "服务管理"
    if proxy_running; then row "服务状态" 运行中
    elif is_up; then row "服务状态" "已启动（代理未运行）"
    else row "服务状态" 已停止; fi
    item 1 "启动服务"
    item 2 "停止服务"
    item 3 "重启服务"
    item 4 "查看实时日志"
    sel c
    case $c in
      1) reload start && ok "服务已启动" ;;
      2) if svc stop; then ok "已停止"; else err "停止失败"; fi ;;
      3) reload && ok "服务已重启" ;;
      4) logs_live ;;
      0) return 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

menu_update() {
  local ver oldbin was_proxy=0 ok_upd=1
  screen "更新内核"
  ver=$(latest_ver) || { err "获取版本失败"; return 1; }
  refresh_ver
  if [ -n "$VER" ] && [ "$VER" = "$ver" ]; then ok "已是最新版本 v$VER"; return 0; fi
  dim "v${VER:-?} → v$ver"
  oldbin=$DIR/.mita.prev
  rm -f "$oldbin"
  if [ -f "$BIN" ]; then cp -p "$BIN" "$oldbin" || { err "备份旧内核失败"; return 1; }; fi
  if proxy_running; then was_proxy=1; fi
  if ! core_install "$ver"; then rm -f "$oldbin"; return 1; fi
  svc_write || ok_upd=0
  if [ $ok_upd = 1 ] && has_inbound; then reload keep || ok_upd=0; fi
  if [ $ok_upd = 0 ]; then
    if [ -s "$oldbin" ]; then mv -f "$oldbin" "$BIN"; fix_perms || true; fi
    if [ "$was_proxy" = 1 ]; then reload >/dev/null 2>&1 || warn "回退后旧服务恢复失败"
    else svc stop >/dev/null 2>&1 || true; fi
    err "更新后应用失败，已恢复原内核"
    return 1
  fi
  rm -f "$oldbin"
  ok "已更新至 v$VER"
}

menu_uninstall() {
  local rmuser=0 rmgroup=0 left=0 p
  screen "卸载脚本"
  yn "确认卸载全部数据？" n || return 1
  if [ -f "$MARK" ]; then
    grep -qx user "$MARK" && rmuser=1
    grep -qx group "$MARK" && rmgroup=1
  fi
  svc stop >/dev/null 2>&1 || true
  if [ "$INIT" = systemd ]; then
    systemctl disable "$SVC" >/dev/null 2>&1 || true
    systemctl reset-failed "$SVC" >/dev/null 2>&1 || true
  elif [ "$INIT" = openrc ]; then
    rc-update del "$SVC" default >/dev/null 2>&1 || true
  fi
  rm -f "$SVC_UNIT" "$SVC_INIT" "$PID_FILE" "$LOG_FILE"
  if [ "$INIT" = systemd ]; then systemctl daemon-reload >/dev/null 2>&1 || true; fi
  if command -v pkill >/dev/null 2>&1; then
    pkill -u "$USR" >/dev/null 2>&1 || true
    sleep 1
    pkill -9 -u "$USR" >/dev/null 2>&1 || true
  fi
  rm -rf "$DIR" "$UDS_DIR" "$LIB_DIR"
  if [ $rmuser = 1 ]; then
    if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1 || true; else deluser "$USR" >/dev/null 2>&1 || true; fi
    if id "$USR" >/dev/null 2>&1; then
      sleep 1
      if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1 || true; else deluser "$USR" >/dev/null 2>&1 || true; fi
    fi
  fi
  if [ $rmgroup = 1 ]; then
    if [ "$PM" = apt ]; then groupdel "$USR" >/dev/null 2>&1 || true; else delgroup "$USR" >/dev/null 2>&1 || true; fi
  fi
  for p in "$SVC_UNIT" "$SVC_INIT" "$DIR" "$UDS_DIR" "$LIB_DIR" "$PID_FILE" "$LOG_FILE"; do
    if [ -e "$p" ]; then warn "残留：$p"; left=1; fi
  done
  if [ $rmuser = 1 ] && id "$USR" >/dev/null 2>&1; then warn "残留用户：$USR"; left=1; fi
  if [ $rmgroup = 1 ] && grep -q "^$USR:" /etc/group; then warn "残留用户组：$USR"; left=1; fi
  if [ $left = 0 ]; then ok "已卸载"; return 0; else err "有残留，请检查"; return 1; fi
}

# ── 送中检测 ──
CN_UA_CHROME='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36'
CN_UA_IPHONE='Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1'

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
    ua=$CN_UA_CHROME; re='"GL":"[A-Z]{2}"'
    set -- https://www.youtube.com/premium https://www.youtube.com/
  else
    ua=$CN_UA_IPHONE; re='"country_code":"[A-Z]{2}"'
    set -- https://www.instagram.com/accounts/signup/phone/ https://www.instagram.com/
  fi
  CN_CODE=; CN_REASON=
  for url; do
    resp=$(curl -sL --compressed "$fam" --connect-timeout 6 -m 12 -A "$ua" \
      -w '\n__HTTP__%{http_code}' "$url" 2>/dev/null)
    rc=$?
    if [ "$rc" != 0 ]; then CN_REASON=$(curl_err_text "$rc"); continue; fi
    http=${resp##*__HTTP__}
    CN_CODE=$(printf '%s' "$resp" | grep -oE "$re" | head -n 1 | cut -d'"' -f4)
    if [ -n "$CN_CODE" ]; then CN_REASON=; return 0; fi
    CN_REASON="无判定字段（HTTP $http）"
  done
  CN_CODE=
  return 1
}

cn_row() {
  if [ -z "$2" ]; then warn "$1：获取失败${3:+ · $3}"
  elif [ "$2" = CN ]; then err "$1：送中 · CN"
  else ok "$1：正常 · $2"; fi
}

menu_check() {
  local t fam g gr m mr s
  screen "送中检测"
  choose t "检测出口" "IPv4" "IPv6" || return 1
  if [ "$t" = 1 ]; then fam=-4; else fam=-6; fi
  if [ "$fam" = -6 ] && ! has_v6_global; then err "系统未启用全局 IPv6"; return 1; fi
  dim "检测中…"
  cn_fetch "$fam" google; g=$CN_CODE; gr=$CN_REASON
  cn_fetch "$fam" meta;   m=$CN_CODE; mr=$CN_REASON
  cn_row "Google / YouTube" "$g" "$gr"
  cn_row "Meta / Instagram" "$m" "$mr"
  rule
  if [ "$g" = CN ] || [ "$m" = CN ]; then
    s=
    if [ "$g" = CN ]; then s="Google 送中"; fi
    if [ "$m" = CN ]; then s="${s:+$s · }Meta 送中"; fi
    if [ -z "$g" ] || [ -z "$m" ]; then s+=" · 另一项获取失败"; fi
    err "$s"
    return 1
  elif [ -z "$g" ] || [ -z "$m" ]; then
    warn "部分检测失败"
    return 1
  fi
  ok "均未送中"
  return 0
}

# ── 主菜单 ──
menu_main() {
  local c
  while :; do
    screen
    item 1 "新增入站"
    item 2 "用户管理"
    item 3 "端口管理"
    item 4 "系统设置"
    item 5 "分享链接"
    item 6 "服务管理"
    item 7 "更新内核"
    item 8 "送中检测"
    item 9 "卸载脚本" "$R"
    sel c 退出脚本
    case $c in
      1) menu_add; pause ;;
      2) menu_users ;;
      3) menu_ports ;;
      4) menu_settings ;;
      5) show_link; pause ;;
      6) menu_svc ;;
      7) menu_update; pause ;;
      8) menu_check; pause ;;
      9) menu_uninstall && return 0 ;;
      0) return 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

main() {
  local fresh=0
  trap on_int INT
  [ -t 0 ] || { echo "请在终端中运行：bash mieru.sh"; exit 1; }
  detect
  if [ ! -x "$BIN" ]; then
    fresh=1
    screen "安装内核"
    yn "未安装 Mieru（mita），是否安装？" y || exit 0
  fi
  deps
  ensure_user || { err "初始化用户失败"; exit 1; }
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$DIR/.lock"
    flock -n 9 || { err "另一个实例正在运行"; exit 1; }
  fi
  if [ $fresh = 1 ]; then core_install || exit 1; else refresh_ver; fi
  cfg_init || exit 1
  svc_write || { err "写入服务配置失败"; exit 1; }
  if [ $fresh = 1 ]; then
    ok "安装完成（mita v$VER）"
    inf "尚未新增入站，请从菜单选择「新增入站」"
  fi
  menu_main
}

main "$@"
