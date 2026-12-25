#!/usr/bin/env bash

# 缺少 bash 时自动安装并重执行
if [ -z "${BASH_VERSION:-}" ]; then
  command -v apk >/dev/null 2>&1 && apk add --no-cache bash >/dev/null 2>&1
  command -v bash >/dev/null 2>&1 && exec bash "$0" "$@"
  echo "需要 bash" >&2; exit 1
fi

umask 077
shopt -s lastpipe
export DEBIAN_FRONTEND=noninteractive
USR=sing-box
SVC=sing-box
DIR=/usr/local/etc/sing-box
BIN=$DIR/sing-box
CFG=$DIR/config.json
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
ACME_TAG=3.1.8
ACME_SHA256=b605e8d65db2002d4c54d1f065d67c3317b7758cf1fe2ebb61bbefc5635d2c7b
LOG_FILE=/run/$SVC.log

PM=; INIT=; ARCH=; IP4=; IP6=; IPDONE=; XVER=; PICKED=; HRS=; BUF=
CERT_DOMAIN=; RPRIV=; RPUB=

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
pipe_say() { local l; while IFS= read -r l; do say "$l"; done; }
on_int() { echo; exit 0; }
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
  [ "$d" = y ] && h='Y/n' || h='y/N'
  read -r -p "${C}›${N} $1 ${D}[$h]${N}: " r || exit 0
  r=${r:-$d}; [[ $r == [Yy]* ]]
}

choose() {
  local __v=$1 __t=$2 __i=1 __c __o; shift 2
  dim "$__t"
  for __o in "$@"; do item "$__i" "$__o"; __i=$((__i+1)); done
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
  [[ $__v =~ ^[0-9]{1,4}$ ]] && printf -v "$1" '%d' "$((10#$__v))"
  return 0
}

screen() {
  local name=sing-box ver=$XVER cnt=0 ports='' notice=$BUF hdr out
  BUF=
  cls
  if [ -f "$CFG" ]; then
    { IFS= read -r cnt; IFS= read -r ports; } < <(jq -r '[
      (.inbounds|length),
      ([.inbounds[] | (if .type=="hysteria2" then (.listen_port|tostring)+"/udp" elif .type=="shadowsocks" then (.listen_port|tostring)+"/tcp+udp" else (.listen_port|tostring)+"/tcp" end)] | if length > 3 then (.[0:3]|join(",")) + ",+" + ((length - 3)|tostring) else join(",") end)
    ] | .[]' "$CFG" 2>/dev/null)
    [[ $cnt =~ ^[0-9]+$ ]] || cnt=0
  fi
  hdr="$name"; out="${B}${name}${N}"
  if [ -n "$ver" ]; then hdr+=" v$ver"; out+=" ${D}v$ver${N}"; fi
  if is_up 2>/dev/null; then hdr+=" ● 运行中"; out+=" ${G}●${N} 运行中"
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
    command -v rc-service >/dev/null 2>&1 || { err "缺少 OpenRC"; exit 1; }
    INIT=openrc
  else
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then INIT=systemd
    else err "缺少 systemd"; exit 1; fi
  fi
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) err "不支持的架构 $(uname -m)"; exit 1 ;;
  esac
}

pkg() {
  if [ "$PM" = apt ]; then apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=(curl jq tar openssl ca-certificates iproute2)
  for c in curl jq tar openssl; do command -v "$c" >/dev/null 2>&1 || need=1; done
  ip -V 2>&1 | grep -q iproute2 || need=1
  if [ "$INIT" = openrc ]; then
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

pub_ip() {
  local f=$1 re=$2 u ip; shift 2
  for u; do
    ip=$(curl -"$f"fsS -m4 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ $re ]] && { echo "$ip"; return 0; }
  done
  return 1
}
get_ip() {
  [ -n "$IPDONE" ] && return 0
  IP4=$(pub_ip 4 '^[0-9]+(\.[0-9]+){3}$' https://api.ipify.org https://ifconfig.me https://icanhazip.com)
  has_v6_global && IP6=$(pub_ip 6 '^[0-9a-fA-F:]*:[0-9a-fA-F:]*$' https://api6.ipify.org https://ifconfig.me https://icanhazip.com)
  IPDONE=1
}

refresh_ver() { XVER=$("$BIN" version 2>/dev/null | awk 'NR==1{print $3}'); }

# ── 用户/权限 ──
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
  if [ $made_user = 0 ]; then err "创建用户失败"; exit 1; fi
  echo user >>"$MARK"
  [ $made_group = 1 ] && echo group >>"$MARK"
  return 0
}

fix_perms() {
  local f
  id "$USR" >/dev/null 2>&1 || return 0
  [ -d "$DIR" ] || return 0
  chown root:"$USR" "$DIR" "$CERTS" 2>/dev/null; chmod 750 "$DIR" "$CERTS" 2>/dev/null
  if [ -f "$CFG" ]; then chown root:"$USR" "$CFG"; chmod 640 "$CFG"; fi
  if [ -f "$META" ]; then chown root:root "$META"; chmod 600 "$META"; fi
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
}

# OpenRC 用 setcap 绑定 <1024 端口
# 幂等，防 chown/替换后丢失
set_cap() {
  [ "$INIT" = openrc ] || return 0
  [ -f "$BIN" ] || return 0
  command -v setcap >/dev/null 2>&1 || return 0
  getcap "$BIN" 2>/dev/null | grep -q cap_net_bind_service && return 0
  setcap cap_net_bind_service=+ep "$BIN" 2>/dev/null \
    || warn "setcap 失败，无法监听 <1024 端口"
}

# ── 服务 ──
svc_write() {
  if [ "$INIT" = systemd ]; then
    cat >/etc/systemd/system/$SVC.service <<EOF
[Unit]
Description=sing-box Service
Documentation=https://sing-box.sagernet.org
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=$USR
Group=$USR
ExecStart=$BIN run -c $CFG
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
description="sing-box Service"
command="$BIN"
command_args="run -c $CFG"
command_user="$USR:$USR"
command_background=true
pidfile="/run/$SVC.pid"
start_stop_daemon_args="--stdout $LOG_FILE --stderr $LOG_FILE"
rc_ulimit="-n 1048576"

start_pre() {
	: > "$LOG_FILE"
	chown "$USR:$USR" "$LOG_FILE" 2>/dev/null
	chmod 600 "$LOG_FILE"
}

depend() {
	need net
	after firewall
}
EOF
    chmod 755 /etc/init.d/$SVC
  fi
}

svc() {
  if [ "$INIT" = systemd ]; then systemctl "$1" $SVC; else rc-service $SVC "$1"; fi >/dev/null 2>&1
}

svc_enable() {
  if [ "$INIT" = systemd ]; then systemctl enable $SVC >/dev/null 2>&1
  else rc-update add $SVC default >/dev/null 2>&1; fi
}

svc_disable() {
  if [ "$INIT" = systemd ]; then systemctl disable $SVC >/dev/null 2>&1
  else rc-update del $SVC default >/dev/null 2>&1; fi
}

is_up() {
  if [ "$INIT" = systemd ]; then systemctl is-active --quiet $SVC 2>/dev/null
  else rc-service $SVC status 2>/dev/null | grep -q started; fi
}

logs_live() {
  dim "正在查看实时日志，按 Ctrl-C 返回"
  trap ':' INT
  if [ "$INIT" = systemd ]; then
    journalctl -u "$SVC" -n 20 -f --no-pager
  else
    touch "$LOG_FILE"
    tail -n 20 -f "$LOG_FILE"
  fi
  trap on_int INT
}

reload() {
  local mode=${1:-restart} n i
  n=$(n_inb)
  [[ $n =~ ^[0-9]+$ ]] || { err "读取配置失败"; return 1; }
  if [ "$n" -eq 0 ]; then
    if [ "$mode" = start ]; then err "尚未新增入站，无法启动"; return 1; fi
    svc stop
    svc_disable
    inf "尚未新增入站"
    return 0
  fi
  if [ "$mode" = keep ]; then
    is_up || { inf "配置已保存（服务当前未启动）"; return 0; }
    mode=restart
  fi
  svc_enable
  svc "$mode" || warn "服务重启命令返回异常"
  for i in 1 2 3 4 5; do
    sleep 1
    if is_up; then ok "运行中"; return 0; fi
  done
  err "启动失败"; svc_log_tail | pipe_say; return 1
}

svc_log_tail() {
  if [ "$INIT" = systemd ]; then journalctl -u "$SVC" -n 15 --no-pager 2>/dev/null
  else tail -n 15 "$LOG_FILE" 2>/dev/null; fi
}

# ── 安装 / 配置 ──
latest_tag() {
  local t i
  for i in 1 2 3; do
    t=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null | sed 's#.*/##')
    [[ $t == v* ]] && { echo "$t"; return 0; }
    sleep 2
  done
  return 1
}

# 读取 Release 元数据（含资产 digest）：可选 GITHUB_TOKEN 提高限额，失败重试
gh_release_json() {
  local i hdr=()
  [ -n "${GITHUB_TOKEN:-}" ] && hdr=(-H "Authorization: Bearer $GITHUB_TOKEN")
  for i in 1 2 3; do
    curl -fsSL -m15 "${hdr[@]}" "https://api.github.com/repos/SagerNet/sing-box/releases/tags/$1" 2>/dev/null && return 0
    sleep 2
  done
  return 1
}

core_install() {
  local tag=${1:-} tmp f="" sfx rel want name cands=("")
  [ -n "$tag" ] || tag=$(latest_tag) || { err "获取版本失败"; return 1; }
  if [ "$PM" = apk ]; then cands=("-musl" ""); else cands=("-glibc" ""); fi
  dim "下载 sing-box $tag …"
  tmp=$(mktemp -d)
  rel=$(gh_release_json "$tag")
  for sfx in "${cands[@]}"; do
    want=; name=sing-box-${tag#v}-linux-$ARCH$sfx.tar.gz
    rm -rf "$tmp/x"; mkdir "$tmp/x"
    curl -fsSL -m300 -o "$tmp/s.tgz" "https://github.com/SagerNet/sing-box/releases/download/$tag/$name" 2>/dev/null || continue
    want=$(jq -r --arg n "$name" '.assets[]?|select(.name==$n)|.digest//empty' <<<"$rel" 2>/dev/null)
    want=${want#sha256:}
    if [ -n "$want" ] && [ "$want" != "$(sha256sum "$tmp/s.tgz" | awk '{print $1}')" ]; then
      err "SHA256 校验失败：$name"; rm -rf "$tmp"; return 1
    fi
    tar -xzf "$tmp/s.tgz" -C "$tmp/x" 2>/dev/null || continue
    f=$(find "$tmp/x" -type f -name sing-box | head -n 1)
    [ -n "$f" ] || continue
    chmod +x "$f"
    "$f" version >/dev/null 2>&1 && break
    f=""
  done
  [ -n "$f" ] || { err "下载失败或无法运行"; rm -rf "$tmp"; return 1; }
  [ -n "$want" ] || { err "无法获取官方 SHA256（GitHub API 可能被限流），已中止，请稍后重试"; rm -rf "$tmp"; return 1; }
  mkdir -p "$DIR" "$CERTS"
  if ! { install -m 755 "$f" "$BIN.new" && mv -f "$BIN.new" "$BIN"; }; then err "安装失败"; rm -rf "$tmp" "$BIN.new"; return 1; fi
  rm -rf "$tmp"
  fix_perms; refresh_ver
  ok "已安装 v$XVER"
}

cfg_init() {
  mkdir -p "$DIR" "$CERTS"
  rm -f "$DIR/new.json" "$META.tmp" "$RELAY_NFT.tmp" 2>/dev/null
  if [ ! -f "$CFG" ]; then
    cat >"$CFG" <<'EOF'
{
  "log": { "level": "warn" },
  "dns": {
    "servers": [{ "type": "local", "tag": "local" }],
    "final": "local"
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [{ "ip_is_private": true, "action": "reject" }],
    "default_domain_resolver": { "server": "local", "strategy": "prefer_ipv4" },
    "final": "direct"
  }
}
EOF
  fi
  [ -f "$META" ] || echo '{}' >"$META"
  fix_perms
}

n_inb() { jq '.inbounds|length' "$CFG" 2>/dev/null; }

cfg_commit() {
  local t=$DIR/new.json out old
  printf '%s\n' "$1" | jq . >"$t" 2>/dev/null || { err "JSON 无效"; rm -f "$t"; return 1; }
  if ! out=$("$BIN" check -c "$t" 2>&1); then
    err "配置校验失败"; printf '%s\n' "$out" | tail -n 8 | pipe_say; rm -f "$t"; return 1
  fi
  old=$(cat "$CFG" 2>/dev/null || true)
  mv -f "$t" "$CFG" || { err "保存失败"; return 1; }
  fix_perms
  if ! out=$(reload keep 2>&1); then
    if [ -n "$old" ]; then
      printf '%s\n' "$old" > "$CFG"; fix_perms
      reload >/dev/null 2>&1 || warn "原配置恢复后服务仍无法启动，请检查"
      err "配置应用失败，已回滚"
    else
      err "配置应用失败"
    fi
    printf '%s\n' "$out" >&2
    return 1
  fi
}

jq_commit() { local n; n=$(jq "$@" "$CFG") || { err "配置生成失败"; return 1; }; cfg_commit "$n"; }

meta_edit() {
  if jq "$@" "$META" >"$META.tmp" && [ -s "$META.tmp" ]; then mv -f "$META.tmp" "$META"; else rm -f "$META.tmp"; return 1; fi
}
meta_set()  { meta_edit --arg t "$1" --argjson m "$2" '.[$t]=$m'; }
meta_del()  { meta_edit --arg t "$1" 'del(.[$t])'; }
meta_move() {
  [ "$1" != "$2" ] || return 0
  jq -e --arg t "$1" 'has($t)' "$META" >/dev/null 2>&1 || return 0
  meta_edit --arg o "$1" --arg n "$2" 'if has($o) then .[$n]=.[$o] | del(.[$o]) else . end'
}

# ── 端口 ──
port_used() {
  local h; h=$(printf ':%04X' "$1")
  if [ "$2" = tcp ]; then
    cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v h="$h" '$4=="0A" && substr($2,length($2)-4)==h {f=1} END{exit !f}'
  else
    cat /proc/net/udp /proc/net/udp6 2>/dev/null | awk -v h="$h" 'substr($2,length($2)-4)==h {f=1} END{exit !f}'
  fi
}

port_busy() {
  local p=$1 k=$2 q=${3:-} e h
  while read -r e; do
    [ -z "$e" ] && continue
    if [ "$e" = both ] || [ "$k" = both ] || [ "$e" = "$k" ]; then
      [ -n "$q" ] || bad "端口 $p 已被入站使用"; return 0
    fi
  done < <(jq -r --argjson p "$p" '.inbounds[]|select(.listen_port==$p)|
           if .type=="hysteria2" then "udp" elif .type=="shadowsocks" then "both" else "tcp" end' "$CFG")
  while read -r h; do
    [ -n "$h" ] || continue
    if [ "$k" != tcp ] && hop_has_port "$h" "$p"; then [ -n "$q" ] || bad "端口 $p 在端口跳跃范围内"; return 0; fi
  done < <(jq -r 'to_entries[] | select(.value|type=="object") | .value.hop // empty' "$META" 2>/dev/null)
  if [ -f "$RELAY_CONF" ] && awk -v p="$p" -v k="$k" 'NF==4 && $2==p && ($1==k || $1=="both" || k=="both"){f=1} END{exit !f}' "$RELAY_CONF"; then
    [ -n "$q" ] || bad "端口 $p 已被中转使用"; return 0
  fi
  if [ "$k" != udp ] && port_used "$p" tcp; then [ -n "$q" ] || bad "TCP $p 已占用"; return 0; fi
  if [ "$k" != tcp ] && port_used "$p" udp; then [ -n "$q" ] || bad "UDP $p 已占用"; return 0; fi
  return 1
}

ask_port() {
  local p d=$3 cur=${4:-} kl
  case $2 in tcp) kl=TCP ;; udp) kl=UDP ;; *) kl=TCP+UDP ;; esac
  [ -n "$cur" ] || while port_busy "$d" "$2" q; do d=$(( RANDOM % 50000 + 10000 )); done
  while :; do
    if [ -n "$cur" ]; then ask p "端口${D}（${kl}，当前 $cur，0=返回）${N}" "$d"
    else ask p "端口${D}（${kl}，0=返回）${N}" "$d"; fi
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]] || [ "$((10#$p))" -lt 1 ] || [ "$((10#$p))" -gt 65535 ]; then
      bad "端口需为 1-65535"; continue
    fi
    p=$((10#$p))
    if [ "$p" != "$cur" ] && port_busy "$p" "$2"; then continue; fi
    printf -v "$1" '%s' "$p"; return 0
  done
}
ask_new_port() { ask_port "$1" "$2" "$3" "$3"; }

# ── 端口跳跃 ──
valid_hop() {
  local r=$1 a b
  [[ $r =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]] || return 1
  a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
  [ "$a" -ge 1 ] && [ "$b" -le 65535 ] && [ "$a" -lt "$b" ]
}
hop_has_port() {
  local a=${1%-*} b=${1#*-} p=$2
  [ "$p" -ge "$a" ] && [ "$p" -le "$b" ]
}
hop_rules() {
  jq -rs '
    (.[1] // {}) as $m
    | .[0].inbounds[] | select(.type=="hysteria2") as $i
    | ($m[$i.tag].hop // "") as $h
    | select($h != "")
    | "\($h) \($i.listen_port) \($i.tag) \($i.listen // "")"' "$CFG" "$META" 2>/dev/null
}
hop_count() { hop_rules | grep -c . || true; }
hop_udp_used() {  # 范围内是否有系统已占用的 UDP 端口（仅提示）
  local ha hb
  ha=$(printf '%04X' "$1"); hb=$(printf '%04X' "$2")
  cat /proc/net/udp /proc/net/udp6 2>/dev/null |
    awk -v a="$ha" -v b="$hb" 'FNR>1 { p=substr($2,length($2)-3); if (p>=a && p<=b) { print p; exit } }' | grep -q .
}
hop_conflict() {
  local tag=$1 port=$2 r=$3 a=${3%-*} b=${3#*-} t p h
  hop_has_port "$r" "$port" && { bad "范围不能包含当前监听端口 $port"; return 0; }
  while IFS=$'\t' read -r t p; do
    [ -n "$t" ] || continue
    [ "$t" = "$tag" ] && continue
    if [ "$p" -ge "$a" ] && [ "$p" -le "$b" ]; then bad "范围包含入站 $t 的端口 $p"; return 0; fi
  done < <(jq -r '.inbounds[] | select(.type=="hysteria2" or .type=="shadowsocks") | "\(.tag)\t\(.listen_port)"' "$CFG" 2>/dev/null)
  while IFS=$'\t' read -r t h; do
    if [ -z "$t" ] || [ -z "$h" ]; then continue; fi
    [ "$t" = "$tag" ] && continue
    if [ "$a" -le "${h#*-}" ] && [ "${h%-*}" -le "$b" ]; then bad "范围与入站 $t 的端口跳跃重叠"; return 0; fi
  done < <(jq -r 'to_entries[] | select(.value|type=="object") | "\(.key)\t\(.value.hop // "")"' "$META" 2>/dev/null)
  if [ -f "$RELAY_CONF" ] && awk -v a="$a" -v b="$b" 'NF==4 && ($1=="udp"||$1=="both") && $2+0>=a && $2+0<=b {f=1} END{exit !f}' "$RELAY_CONF"; then
    bad "范围与中转规则冲突"; return 0
  fi
  hop_udp_used "$a" "$b" && warn "范围 $r 内已有系统 UDP 监听，可能被重定向"
  return 1
}

# ── 密钥 ──
gen_reality() {
  local o
  o=$("$BIN" generate reality-keypair 2>&1) || return 1
  RPRIV=$(awk -F': *' '/^PrivateKey/{print $2; exit}' <<<"$o" | tr -d '[:space:]')
  RPUB=$(awk -F': *' '/^PublicKey/{print $2; exit}' <<<"$o" | tr -d '[:space:]')
  [ -n "$RPRIV" ] && [ -n "$RPUB" ]
}

# ── 证书 ──
valid_name() { [[ $1 =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }
ask_domain() {
  local __d
  ask __d "域名${D}（空返回）${N}" ""
  [ -n "$__d" ] || return 1
  valid_name "$__d" || { err "域名无效"; return 1; }
  printf -v "$1" '%s' "$__d"
}

cert_self() {
  local d=$1
  valid_name "$d" || { err "域名无效"; return 1; }
  if [ -f "$CERTS/$d.crt" ] && ! yn "覆盖 certs/$d.crt？旧链接将失效" n; then return 1; fi
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -keyout "$CERTS/$d.key" -out "$CERTS/$d.crt" -subj "/CN=$d" \
    -addext "subjectAltName=DNS:$d" >/dev/null 2>&1 || { err "生成失败"; return 1; }
  fix_perms
  ok "已生成 certs/$d.crt"
}

cert_import() {
  local d c k
  ask_domain d || return 1
  ask c "证书（fullchain）" ""; ask k "私钥" ""
  if [ ! -f "$c" ] || [ ! -f "$k" ]; then err "文件不存在"; return 1; fi
  openssl x509 -in "$c" -noout 2>/dev/null || { err "证书格式无效"; return 1; }
  openssl x509 -in "$c" -noout -checkhost "$d" >/dev/null 2>&1 || { err "证书与域名 $d 不匹配"; return 1; }
  [ "$(openssl x509 -in "$c" -noout -pubkey 2>/dev/null)" = "$(openssl pkey -in "$k" -pubout 2>/dev/null)" ] \
    || { err "证书与私钥不匹配"; return 1; }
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
  local d=$1 e=$2 a=$ACME_HOME/acme.sh t out
  warn "域名需解析到本机，且 TCP 80 端口空闲"
  port_used 80 tcp && { err "TCP 80 已占用"; return 1; }
  dim "安装依赖…"
  if [ "$PM" = apt ]; then
    pkg socat cron || warn "依赖安装失败"
    systemctl enable --now cron >/dev/null 2>&1
  else
    pkg socat || warn "依赖安装失败"
    rc-update add crond default >/dev/null 2>&1; rc-service crond start >/dev/null 2>&1
  fi
  if [ ! -x "$a" ]; then
    t=$(mktemp -d)
    curl -fsSL -m60 "https://raw.githubusercontent.com/acmesh-official/acme.sh/$ACME_TAG/acme.sh" -o "$t/acme.sh" \
      || { err "下载 acme.sh 失败"; rm -rf "$t"; return 1; }
    printf '%s  %s\n' "$ACME_SHA256" "$t/acme.sh" | sha256sum -c - >/dev/null 2>&1 \
      || { err "acme.sh SHA256 校验失败"; rm -rf "$t"; return 1; }
    mkdir -p "$ACME_HOME"
    (cd "$t" && sh ./acme.sh --install --home "$ACME_HOME" --accountemail "$e" --noprofile >/dev/null 2>&1) \
      || { err "安装 acme.sh 失败"; rm -rf "$t"; return 1; }
    rm -rf "$t"
  fi
  "$a" --home "$ACME_HOME" --set-default-ca --server letsencrypt >/dev/null 2>&1
  dim "申请证书…"
  out=$("$a" --home "$ACME_HOME" --issue -d "$d" --standalone --keylength ec-256 2>&1)
  if [ ! -f "$ACME_HOME/${d}_ecc/$d.cer" ]; then
    err "证书申请失败："; printf '%s\n' "$out" | tail -n 6 | pipe_say; return 1
  fi
  # 续期回调恢复权限；sing-box 自动重载证书
  "$a" --home "$ACME_HOME" --install-cert -d "$d" --ecc \
    --fullchain-file "$CERTS/$d.crt" --key-file "$CERTS/$d.key" \
    --reloadcmd "chgrp $USR '$CERTS/$d.key'; chmod 640 '$CERTS/$d.key'; chmod 644 '$CERTS/$d.crt'" >/dev/null 2>&1 \
    || { err "证书安装失败"; return 1; }
  fix_perms
  ok "证书已签发，已启用自动续期"
}

pick_cert() {
  local f c d e list=() opts=()
  CERT_DOMAIN=
  if [ "${1:-}" != new ]; then
    for f in "$CERTS"/*.crt; do [ -f "$f" ] && { d=${f##*/}; list+=("${d%.crt}"); }; done
    opts=("${list[@]}")
  fi
  opts+=("自签证书" "导入证书" "申请证书")
  choose c "选择证书" "${opts[@]}" || return 1
  if [ "$c" -le "${#list[@]}" ]; then
    CERT_DOMAIN=${list[$((c-1))]}
  else
    case $((c - ${#list[@]})) in
      1) ask d "自签域名${D}（仅 SNI）${N}" "bing.com"
         cert_self "$d" || return 1; CERT_DOMAIN=$d ;;
      2) cert_import || return 1 ;;
      3) ask_domain d || return 1
         ask e "邮箱${D}（到期提醒）${N}" "admin@$d"
         cert_acme "$d" "$e" || return 1; CERT_DOMAIN=$d ;;
    esac
  fi
  return 0
}

cert_pin() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//; s/://g' | tr 'A-F' 'a-f'; }

cert_end() {
  openssl x509 -in "$1" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' |
    awk '{printf "%s-%02d-%02d", $4, (index("JanFebMarAprMayJunJulAugSepOctNovDec",$1)+2)/3, $2}'
}
is_self() {
  local o
  o=$(openssl x509 -in "$1" -noout -issuer -subject 2>/dev/null) || return 1
  local i=${o#issuer=}; i=${i%%$'\n'*}
  local s=${o#*subject=}
  [ -n "$i" ] && [ "$i" = "$s" ]
}

tls_json() {
  jq -nc --arg d "$CERT_DOMAIN" --arg c "$CERTS/$CERT_DOMAIN.crt" --arg k "$CERTS/$CERT_DOMAIN.key" \
    --argjson a "$1" --arg v "$2" \
    '{enabled:true,server_name:$d,min_version:$v,certificate_path:$c,key_path:$k}
     + (if ($a|length) > 0 then {alpn:$a} else {} end)'
}

# ── 网络: 监听/出口 ──
L6=
local_ip6() { ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}'; }
prep_listen() {
  [ "$1" = v6 ] || return 0
  L6=$(local_ip6)
  [ -n "$L6" ] || { err "无法获取本机 IPv6"; return 1; }
}
LMODE_DEF='def lmode: .listen as $l | if $l == "::" then "dual" elif ($l|test(":")) then "v6" else "v4" end; '
meta_get() { jq -r --arg k "$1" '.[$k] // false' "$META" 2>/dev/null; }
listen_jq() {
  local base
  case $1 in v4) base='.listen="0.0.0.0"' ;; v6) base=".listen=\"$L6\"" ;; *) base='.listen="::"' ;; esac
  if [ "$(meta_get _tfo)" = true ]; then base+=' | .tcp_fast_open=true'; else base+=' | del(.tcp_fast_open)'; fi
  if [ "$(meta_get _mptcp)" = true ]; then base+=' | .tcp_multi_path=true'; else base+=' | del(.tcp_multi_path)'; fi
  echo "$base"
}

cur_listen() {
  local m
  m=$(jq -r "$LMODE_DEF"'.inbounds[0] | if . == null then empty else lmode end' "$CFG" 2>/dev/null)
  [ -n "$m" ] || m=$(jq -r '._listen // empty' "$META" 2>/dev/null)
  [ -n "$m" ] || { has_v6_global && m=dual || m=v4; }
  echo "$m"
}
listen_label() { case $1 in v4) echo "仅 IPv4" ;; v6) echo "仅 IPv6" ;; *) echo "双栈" ;; esac; }

# ── TCP 优化 ──
tfo_enabled()   { jq -e '[.inbounds[]? | select(.tcp_fast_open == true)] | length > 0' "$CFG" >/dev/null 2>&1; }
mptcp_enabled() { jq -e '[.inbounds[]? | select(.tcp_multi_path == true)] | length > 0' "$CFG" >/dev/null 2>&1; }
sysctl_set() {  # key value：立即生效并持久化
  local k=$1 v=$2 f=/etc/sysctl.d/99-$SVC-net.conf p=/proc/sys/${1//.//}
  [ -w "$p" ] && echo "$v" > "$p" 2>/dev/null
  [ "$(cat "$p" 2>/dev/null)" = "$v" ] || return 1
  mkdir -p /etc/sysctl.d
  if [ -f "$f" ] && grep -q "^$k *=" "$f"; then sed -i "s/^$k *=.*/$k = $v/" "$f"
  else printf '%s = %s\n' "$k" "$v" >> "$f"; fi
}
net_opt_toggle() {  # $1=_tfo|_mptcp  $2=显示名
  local on
  if [ "$(meta_get "$1")" = true ]; then on=false; else on=true; fi
  meta_set "$1" "$on"
  if ! set_listen "$(cur_listen)" >/dev/null; then
    if [ "$on" = true ]; then meta_set "$1" false; else meta_set "$1" true; fi
    err "$2：设置失败"; return 1
  fi
  if [ "$1" = _tfo ] && [ "$on" = true ]; then
    sysctl_set net.ipv4.tcp_fastopen 3 || warn "无法写入 net.ipv4.tcp_fastopen=3，服务端 TFO 可能不生效"
  fi
  ok "$2：$([ "$on" = true ] && echo 已开启 || echo 已关闭)"
}

set_listen() {
  local new
  if [ "$1" = v6 ] && ! has_v6_global; then err "系统未启用全局 IPv6"; return 1; fi
  prep_listen "$1" || return 1
  new=$(jq ".inbounds |= map($(listen_jq "$1"))" "$CFG") || { err "配置生成失败"; return 1; }
  cfg_commit "$new" || return 1
  meta_set _listen "\"$1\""
  [ "$(hop_count)" -gt 0 ] && { relay_apply_rules >/dev/null 2>&1 || warn "端口跳跃规则更新失败"; }
  ok "监听：$(listen_label "$1")"
  [ "$1" = v6 ] && inf "已绑定 $L6（变更需重设）"
  return 0
}

cur_egress() {
  jq -r '.route.default_domain_resolver.strategy
    | if . == "prefer_ipv6" then "v6first"
      elif . == "ipv4_only" then "v4only" elif . == "ipv6_only" then "v6only" else "v4first" end' "$CFG" 2>/dev/null
}
egress_label() {
  case $1 in
    v4first) echo "IPv4 优先" ;; v6first) echo "IPv6 优先" ;;
    v4only) echo "仅 IPv4" ;; v6only) echo "仅 IPv6" ;;
  esac
}

set_egress() {
  local s new
  case $1 in v4first) s=prefer_ipv4 ;; v6first) s=prefer_ipv6 ;; v4only) s=ipv4_only ;; v6only) s=ipv6_only ;; esac
  new=$(jq --arg s "$s" '.route.default_domain_resolver = {server:"local",strategy:$s}' "$CFG") || { err "配置生成失败"; return 1; }
  cfg_commit "$new" || return 1
  ok "出口：$(egress_label "$1")"
}

menu_edit() {
  local tag proto port net sec ver cur d path gsvc newtag newport id pw f edited=0 portk method n oc otype opw m h prev
  local -a opts acts
  screen "修改入站"
  pick_tag || return
  tag=$PICKED
  while :; do
    IFS='|' read -r proto port net sec ver < <(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|[
      .type, .listen_port, (.transport.type // (if .type=="vless" then "tcp" else "" end)),
      (if .tls.reality.enabled==true then "reality" elif .tls.enabled==true then "tls" else "" end),
      (.version // "")] | join("|")' "$CFG")
    if [ -z "$proto" ] || [ -z "$port" ]; then err "入站不存在"; return 1; fi

    opts=("修改端口"); acts=(port)
    case $proto in
      vless)
        [ "$net" = ws ] && { opts+=("修改 WebSocket 路径"); acts+=(path); }
        [ "$net" = grpc ] && { opts+=("修改 gRPC 服务名"); acts+=(gsvc); }
        [ "$sec" = reality ] && { opts+=("修改伪装域名"); acts+=(sni); }
        [ "$sec" = tls ] && { opts+=("更换证书"); acts+=(cert); }
        opts+=("重置 UUID"); acts+=(uuid)
        ;;
      shadowsocks) opts+=("重置密码"); acts+=(pw) ;;
      hysteria2)
        opts+=("更换证书"); acts+=(cert)
        opts+=("重置密码"); acts+=(pw)
        opts+=("修改混淆"); acts+=(obfs)
        opts+=("带宽设置"); acts+=(bw)
        opts+=("端口跳跃"); acts+=(hop)
        ;;
      anytls)
        opts+=("更换证书"); acts+=(cert)
        opts+=("重置密码"); acts+=(pw)
        ;;
      snell)
        opts+=("重置 PSK"); acts+=(pw)
        if [ "$ver" = 5 ]; then opts+=("修改混淆"); acts+=(obfs); else opts+=("修改加密模式"); acts+=(mode); fi
        ;;
    esac

    screen "修改入站"
    row 标签 "$tag"
    row 端口 "$port"
    case $proto in
      vless) row 类型 "VLESS / $net${sec:+ / $sec}" ;;
      shadowsocks) row 类型 "Shadowsocks" ;;
      hysteria2) row 类型 "Hysteria2 / TLS$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|if .obfs.type then " / " + (.obfs.type|ascii_upcase) else "" end' "$CFG")" ;;
      anytls) row 类型 "AnyTLS / TLS" ;;
      snell) row 类型 "Snell$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|" · v\(.version)" + (if .obfs_mode=="http" then " · HTTP" elif ((.mode // "default") != "default") then " · " + (.mode|ascii_upcase) else "" end)' "$CFG")" ;;
    esac
    [ "$proto" = hysteria2 ] && row 端口跳跃 "$(jq -r --arg t "$tag" '.[$t].hop // "" | if . == "" then "关闭" else . end' "$META" 2>/dev/null)"
    choose f "修改项目" "${opts[@]}" || break
    case ${acts[$((f-1))]} in
      port)
        case $proto in hysteria2) portk=udp ;; shadowsocks) portk=both ;; *) portk=tcp ;; esac
        ask_new_port newport "$portk" "$port" || continue
        [ "$newport" = "$port" ] && { inf "端口未变化"; continue; }
        newtag=$tag
        [[ $tag == *-"$port" ]] && newtag="${tag%-"$port"}-$newport"
        if [ "$newtag" != "$tag" ] && jq -e --arg t "$newtag" '.inbounds|any(.tag==$t)' "$CFG" >/dev/null 2>&1; then
          err "标签 $newtag 已存在"; continue
        fi
        jq_commit --arg old "$tag" --arg new "$newtag" --argjson np "$newport" '
          .inbounds |= map(if .tag==$old then
            .tag=$new | .listen_port=$np
            | (if ((.users? // null) != null) then .users |= map(if ((.name? // "") == $old) then .name=$new else . end) else . end)
          else . end)' || continue
        [ "$newtag" != "$tag" ] && meta_move "$tag" "$newtag"
        tag=$newtag
        if [ -n "$(jq -r --arg t "$tag" '.[$t].hop // empty' "$META" 2>/dev/null)" ]; then
          relay_apply_rules >/dev/null 2>&1 || warn "端口跳跃规则更新失败"
        fi
        ok "端口已更新"
        ;;
      path)
        cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.transport.path // ""' "$CFG")
        ask path "WebSocket 路径${D}（当前 $cur，0=返回）${N}" "$cur"
        [ "$path" = 0 ] && continue
        [[ $path == /* ]] || path=/$path
        [[ $path =~ ^/[A-Za-z0-9._~/-]*$ ]] || { err "路径含非法字符"; continue; }
        jq_commit --arg t "$tag" --arg p "$path" '.inbounds |= map(if .tag==$t then .transport.path=$p else . end)' || continue
        ok "路径已更新"
        ;;
      gsvc)
        cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.transport.service_name // ""' "$CFG")
        ask gsvc "gRPC 服务名${D}（当前 $cur，0=返回）${N}" "$cur"
        [ "$gsvc" = 0 ] && continue
        [[ $gsvc =~ ^[A-Za-z0-9_-]+$ ]] || { err "服务名含非法字符"; continue; }
        jq_commit --arg t "$tag" --arg s "$gsvc" '.inbounds |= map(if .tag==$t then .transport.service_name=$s else . end)' || continue
        ok "服务名已更新"
        ;;
      sni)
        cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.tls.server_name // ""' "$CFG")
        ask d "伪装域名${D}（当前 $cur，0=返回）${N}" "$cur"
        [ "$d" = 0 ] && continue
        d=${d#*://}; d=${d%%/*}; d=${d%%:*}
        valid_name "$d" || { err "域名无效"; continue; }
        jq_commit --arg t "$tag" --arg d "$d" '.inbounds |= map(if .tag==$t then .tls.server_name=$d | .tls.reality.handshake.server=$d else . end)' || continue
        ok "伪装域名已更新"
        ;;
      mode)
        cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.mode // "default"' "$CFG")
        choose m "Snell 加密模式" "default（混淆 + AES）" "unshaped（仅 AES）" "unsafe-raw（明文）" || continue
        case $m in 1) m=default ;; 2) m=unshaped ;; 3) m=unsafe-raw ;; esac
        [ "$m" = "$cur" ] && { inf "未更改"; continue; }
        jq_commit --arg t "$tag" --arg m "$m" '.inbounds |= map(if .tag==$t then .mode=$m else . end)' || continue
        ok "加密模式已更新"
        ;;
      obfs)
        if [ "$proto" = snell ]; then
          choose oc "Snell 混淆" "关闭" "HTTP 混淆" || continue
          if [ "$oc" = 1 ]; then
            jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then del(.obfs_mode) else . end)' || continue
          else
            jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then .obfs_mode="http" else . end)' || continue
          fi
          ok "混淆已更新"
          continue
        fi
        choose oc "混淆方式" "关闭" "Salamander" "Gecko" || continue
        if [ "$oc" = 1 ]; then
          jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then del(.obfs) else . end)' || continue
        else
          [ "$oc" = 2 ] && otype=salamander || otype=gecko
          opw=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.obfs.password // empty' "$CFG")
          [ -n "$opw" ] || opw=$(openssl rand -hex 16)
          ask opw "混淆密码${D}（回车随机，0=返回）${N}" "$opw"
          [ "$opw" = 0 ] && continue
          [ -n "$opw" ] || { err "混淆密码不能为空"; continue; }
          jq_commit --arg t "$tag" --arg ty "$otype" --arg p "$opw" '.inbounds |= map(if .tag==$t then .obfs={type:$ty,password:$p} else . end)' || continue
        fi
        ok "混淆已更新"
        ;;
      bw)
        cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|if .up_mbps then "\(.up_mbps)/\(.down_mbps) Mbps" else "BBR" end' "$CFG")
        ask h "带宽${D}（上行/下行 Mbps，如 100/100，留空=BBR，当前 $cur，0=返回）${N}" ""
        [ "$h" = 0 ] && continue
        if [ -z "$h" ]; then
          jq_commit --arg t "$tag" '.inbounds |= map(if .tag==$t then del(.up_mbps,.down_mbps) else . end)' || continue
        else
          [[ $h =~ ^([0-9]{1,5})/([0-9]{1,5})$ ]] || { err "格式：上行/下行，如 100/100"; continue; }
          jq_commit --arg t "$tag" --argjson u "$((10#${BASH_REMATCH[1]}))" --argjson d "$((10#${BASH_REMATCH[2]}))" \
            '.inbounds |= map(if .tag==$t then .up_mbps=$u | .down_mbps=$d else . end)' || continue
        fi
        ok "带宽已更新"
        ;;
      cert)
        pick_cert || continue
        jq_commit --arg t "$tag" --arg d "$CERT_DOMAIN" --arg c "$CERTS/$CERT_DOMAIN.crt" --arg k "$CERTS/$CERT_DOMAIN.key" '
          .inbounds |= map(if .tag==$t then .tls.server_name=$d | .tls.certificate_path=$c | .tls.key_path=$k else . end)' || continue
        ok "证书已更换"
        ;;
      uuid)
        id=$(cat /proc/sys/kernel/random/uuid)
        jq_commit --arg t "$tag" --arg v "$id" '.inbounds |= map(if .tag==$t then .users[0].uuid=$v else . end)' || continue
        ok "UUID 已重置"
        ;;
      pw)
        case $proto in
          shadowsocks)
            method=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.method' "$CFG")
            case $method in *aes-128*) n=16 ;; *) n=32 ;; esac
            pw=$(openssl rand -base64 "$n")
            jq_commit --arg t "$tag" --arg p "$pw" '.inbounds |= map(if .tag==$t then .password=$p else . end)' || continue
            ;;
          snell)
            pw=$(openssl rand -hex 16)
            jq_commit --arg t "$tag" --arg k "$pw" '.inbounds |= map(if .tag==$t then .psk=$k else . end)' || continue
            ;;
          *)
            pw=$(openssl rand -hex 16)
            jq_commit --arg t "$tag" --arg p "$pw" '.inbounds |= map(if .tag==$t then .users[0].password=$p else . end)' || continue
            ;;
        esac
        ok "认证信息已重置"
        ;;
      hop)
        cur=$(jq -r --arg t "$tag" '.[$t].hop // ""' "$META" 2>/dev/null)
        while :; do
          ask h "端口跳跃范围${D}（如 20000-50000，- 关闭，0=返回）${N}" "${cur:-20000-50000}"
          [ "$h" = 0 ] && break
          [ "$h" = "-" ] && h=""
          if [ -n "$h" ]; then
            if ! valid_hop "$h"; then bad "范围格式：起始-结束，如 20000-50000"; continue; fi
            hop_conflict "$tag" "$port" "$h" && continue
            nft_install || break
          fi
          prev=$(jq -c --arg t "$tag" '.[$t] // null' "$META") || break
          meta_edit --arg t "$tag" --arg h "$h" 'if $h == "" then (del(.[$t].hop) | (if .[$t] == {} then del(.[$t]) else . end)) else (.[$t] = ((.[$t] // {}) + {hop:$h})) end' || break
          if ! relay_apply_rules; then
            meta_edit --arg t "$tag" --argjson prev "$prev" 'if $prev == null then del(.[$t]) else .[$t]=$prev end' || true
            relay_apply_rules >/dev/null 2>&1 || true
            break
          fi
          ok "端口跳跃：${h:-已关闭}"
          break
        done
        ;;
    esac
    edited=1
  done
  [ $edited = 1 ] && show_link "$tag"
}

menu_net() {
  local c t lm=(dual v4 v6) eg=(v4first v6first v4only v6only)
  while :; do
    screen "网络设置"
    row 监听模式 "$(listen_label "$(cur_listen)")"
    row 出口策略 "$(egress_label "$(cur_egress)")"
    row "TCP Fast Open" "$(tfo_enabled && printf '%s已开启%s' "$G" "$N" || echo 已关闭)"
    row MPTCP "$(mptcp_enabled && printf '%s已开启%s' "$G" "$N" || echo 已关闭)"
    item 1 "监听模式"
    item 2 "出口策略"
    item 3 "TCP Fast Open"
    item 4 "MPTCP"
    sel c
    case $c in
      1) choose t "监听模式" "双栈监听" "仅 IPv4" "仅 IPv6" && set_listen "${lm[t-1]}" ;;
      2) choose t "出口策略" "IPv4 优先" "IPv6 优先" "仅 IPv4" "仅 IPv6" && set_egress "${eg[t-1]}" ;;
      3) net_opt_toggle _tfo "TCP Fast Open" ;;
      4) net_opt_toggle _mptcp "MPTCP" ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

# ── 新增入站 ──
commit_inbound() {
  local new mode
  mode=$(cur_listen); prep_listen "$mode" || return 1
  new=$(jq --argjson i "$2" ".inbounds += [\$i | $(listen_jq "$mode")]" "$CFG") || { err "配置生成失败"; return 1; }
  cfg_commit "$new" || return 1
  is_up || reload start >/dev/null 2>&1
  [ "$3" = '{}' ] || meta_set "$1" "$3"
  show_link "$1" new
}

add_ss() {
  local t method n port pw tag ib
  choose t "加密方式" "2022-blake3-aes-128-gcm" "2022-blake3-aes-256-gcm" "2022-blake3-chacha20-poly1305" || return
  case $t in
    1) method=2022-blake3-aes-128-gcm; n=16 ;;
    2) method=2022-blake3-aes-256-gcm; n=32 ;;
    3) method=2022-blake3-chacha20-poly1305; n=32 ;;
  esac
  ask_port port both 8388 || return
  pw=$(openssl rand -base64 "$n")
  tag="ss-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg m "$method" --arg p "$pw" \
    '{type:"shadowsocks",tag:$tag,listen_port:$port,method:$m,password:$p}')
  commit_inbound "$tag" "$ib" '{}'
}

add_vless() {
  local t net sec port id flow="" d path="" gsvc="" ib m tag sid="" alpn='[]'
  choose t "传输方式" "TCP" "WebSocket" "gRPC" || return
  case $t in 1) net=tcp ;; 2) net=ws ;; 3) net=grpc ;; esac
  [ "$net" = ws ] && alpn='["http/1.1"]'
  [ "$net" = grpc ] && alpn='["h2"]'
  if [ "$net" = ws ]; then
    sec=tls
  else
    choose t "安全类型" "REALITY" "TLS" || return
    case $t in 1) sec=reality ;; 2) sec=tls ;; esac
  fi

  case $sec in
    reality)
      ask_port port tcp 443 || return
      [ "$port" != 443 ] && warn "建议使用 443 端口"
      ask d "伪装域名${D}（TLS 1.3，0=返回）${N}" "addons.mozilla.org"
      [ "$d" = 0 ] && return
      d=${d#*://}; d=${d%%/*}; d=${d%%:*}
      valid_name "$d" || { err "域名无效"; return; }
      gen_reality || { err "REALITY 密钥失败"; return; }
      sid=$(openssl rand -hex 8)
      ;;
    tls)
      pick_cert || return
      ask_port port tcp 443 || return
      ;;
  esac

  case $net in
    ws)
      ask path "WebSocket 路径${D}（0=返回）${N}" "/$(openssl rand -hex 4)"
      [ "$path" = 0 ] && return
      [[ $path == /* ]] || path=/$path
      [[ $path =~ ^/[A-Za-z0-9._~/-]*$ ]] || { err "路径含非法字符"; return; }
      ;;
    grpc)
      ask gsvc "gRPC 服务名${D}（0=返回）${N}" "$(openssl rand -hex 4)"
      [ "$gsvc" = 0 ] && return
      [[ $gsvc =~ ^[A-Za-z0-9_-]+$ ]] || { err "服务名含非法字符"; return; }
      ;;
  esac
  [ "$net" = tcp ] && flow=xtls-rprx-vision

  id=$(cat /proc/sys/kernel/random/uuid)
  tag="vless-$net-$sec-$port"

  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg id "$id" --arg flow "$flow" '
    {type:"vless",tag:$tag,listen_port:$port,
     users:[({name:$tag,uuid:$id} + (if $flow!="" then {flow:$flow} else {} end))]}')
  case $net in
    ws)   ib=$(jq -c --arg p "$path" '.transport={type:"ws",path:$p}' <<<"$ib") ;;
    grpc) ib=$(jq -c --arg s "$gsvc" '.transport={type:"grpc",service_name:$s}' <<<"$ib") ;;
  esac

  case $sec in
    reality)
      ib=$(jq -c --arg s "$d" --arg k "$RPRIV" --arg i "$sid" '
        .tls={enabled:true,server_name:$s,
              reality:{enabled:true,handshake:{server:$s,server_port:443},private_key:$k,short_id:[$i]}}' <<<"$ib")
      m=$(jq -nc --arg p "$RPUB" '{pbk:$p}') ;;
    tls)
      ib=$(jq -c --argjson t "$(tls_json "$alpn" "$([ "$net" = tcp ] && echo 1.3 || echo 1.2)")" '.tls=$t' <<<"$ib")
      m='{}' ;;
  esac
  commit_inbound "$tag" "$ib" "$m"
}

add_tls_pw() {
  local port pw tag ib
  pick_cert || return
  ask_port port "$3" 443 || return
  pw=$(openssl rand -hex 16)
  tag="$2-$port"
  ib=$(jq -nc --arg ty "$1" --arg tag "$tag" --argjson port "$port" --arg p "$pw" \
        --argjson tls "$(tls_json "$4" "$5")" '
    {type:$ty,tag:$tag,listen_port:$port,users:[{name:$tag,password:$p}],tls:$tls}')
  commit_inbound "$tag" "$ib" '{}'
}
add_hy2() {
  local port pw tag ib oc otype="" opw="" up down
  pick_cert || return
  ask_port port udp 443 || return
  choose oc "混淆方式" "关闭" "Salamander" "Gecko" || return
  case $oc in
    2) otype=salamander ;;
    3) otype=gecko ;;
    *) otype="" ;;
  esac
  if [ -n "$otype" ]; then
    opw=$(openssl rand -hex 16)
    ask opw "混淆密码${D}（回车随机，0=返回）${N}" "$opw"
    [ "$opw" = 0 ] && return
    [ -n "$opw" ] || { err "混淆密码不能为空"; return; }
  fi
  ask up "上行 Mbps${D}（留空=BBR，0=返回）${N}" ""
  [ "$up" = 0 ] && return
  ask down "下行 Mbps${D}（留空=BBR，0=返回）${N}" ""
  [ "$down" = 0 ] && return
  if [ -n "$up" ] || [ -n "$down" ]; then
    [[ $up =~ ^[0-9]{1,5}$ && $down =~ ^[0-9]{1,5}$ ]] && [ "$((10#$up))" -gt 0 ] && [ "$((10#$down))" -gt 0 ] \
      || { err "上下行带宽需同时填写正整数（Mbps）"; return; }
  fi
  pw=$(openssl rand -hex 16)
  tag="hy2-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg p "$pw" --argjson tls "$(tls_json '["h3"]' 1.3)" '
    {type:"hysteria2",tag:$tag,listen_port:$port,users:[{name:$tag,password:$p}],tls:$tls}')
  if [ -n "$otype" ]; then
    ib=$(jq -c --arg t "$otype" --arg p "$opw" '.obfs={type:$t,password:$p}' <<<"$ib")
  fi
  if [ -n "$up" ]; then
    ib=$(jq -c --argjson u "$((10#$up))" --argjson d "$((10#$down))" '.up_mbps=$u | .down_mbps=$d' <<<"$ib")
  fi
  commit_inbound "$tag" "$ib" '{}'
}
add_anytls() { add_tls_pw anytls anytls tcp '[]' 1.2; }

add_snell() {
  local t o v port psk tag ib obfs="" mode=""
  choose t "协议版本" "版本 5" "版本 6" || return
  case $t in 1) v=5 ;; 2) v=6 ;; esac
  if [ "$v" = 5 ]; then
    choose o "Snell 混淆" "关闭" "HTTP 混淆" || return
    [ "$o" = 2 ] && obfs=http
  else
    choose o "加密模式" "default（混淆 + AES）" "unshaped（仅 AES）" "unsafe-raw（明文）" || return
    case $o in 1) mode=default ;; 2) mode=unshaped ;; 3) mode=unsafe-raw ;; esac
  fi
  ask_port port tcp 6160 || return
  psk=$(openssl rand -hex 16)
  tag="snell-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --argjson v "$v" --arg k "$psk" --arg ob "$obfs" --arg m "$mode" \
    '{type:"snell",tag:$tag,listen_port:$port,version:$v,psk:$k}
     + (if $ob != "" then {obfs_mode:$ob} else {} end)
     + (if $m != "" then {mode:$m} else {} end)')
  commit_inbound "$tag" "$ib" '{}'
}

menu_add() {
  local c
  screen "新增入站"
  choose c "协议类型" "VLESS" "Shadowsocks" "Hysteria2" "AnyTLS" "Snell" || return
  case $c in 1) add_vless ;; 2) add_ss ;; 3) add_hy2 ;; 4) add_anytls ;; 5) add_snell ;; esac
}

# ── 分享链接 ──
link_of() {
  local tag=$1 host=$2 sfx=${3:-} proto port cred flow net path gsvc sec sni sid pbk ssm ssp psk ver q pin name uh obfs_type obfs_pw snell_obfs snell_mode hop
  {
    read -r proto; read -r port; read -r cred; read -r flow; read -r net; read -r path; read -r gsvc
    read -r sec; read -r sni; read -r sid; read -r pbk; read -r ssm; read -r ssp; read -r psk; read -r ver
    read -r obfs_type; read -r obfs_pw; read -r snell_obfs; read -r snell_mode; read -r hop
  } < <(jq -rs --arg t "$tag" '
    (.[0].inbounds[]|select(.tag==$t)) as $i | (.[1][$t] // {}) as $x
    | $i.users[0] as $u | $i.tls as $s | $i.transport as $r
    | [ $i.type, ($i.listen_port|tostring),
        ($u.uuid // $u.password // ""), ($u.flow // ""),
        ($r.type // "tcp"), ($r.path // ""), ($r.service_name // ""),
        (if $s.reality.enabled == true then "reality" else "tls" end),
        ($s.server_name // ""),
        ($s.reality.short_id[0] // ""), ($x.pbk // ""),
        ($i.method // ""), ($i.password // ""), ($i.psk // ""), (($i.version // "")|tostring),
        ($i.obfs.type // ""), ($i.obfs.password // ""), ($i.obfs_mode // ""), ($i.mode // ""), ($x.hop // "") ] | .[]' "$CFG" "$META")
  [ -n "$proto" ] || return 1
  name=$(urlenc "$tag$sfx")
  uh=$host; [[ $host == *:* ]] && uh="[$host]"
  case $proto in
    vless)
      q="encryption=none&security=$sec&sni=$(urlenc "$sni")&fp=chrome"
      if [ "$sec" = reality ]; then
        q+="&pbk=$(urlenc "$pbk")&sid=$(urlenc "$sid")&spx=%2F"
      elif is_self "$CERTS/$sni.crt"; then
        pin=$(cert_pin "$CERTS/$sni.crt"); [ -n "$pin" ] && q+="&pcs=$pin"
      fi
      [ -n "$flow" ] && q+="&flow=$(urlenc "$flow")"
      case $net in
        ws)   q+="&type=ws&path=$(urlenc "$path")&host=$(urlenc "$sni")" ;;
        grpc) q+="&type=grpc&serviceName=$(urlenc "$gsvc")&mode=gun" ;;
        *)    q+="&type=tcp" ;;
      esac
      echo "vless://$cred@$uh:$port?$q#$name" ;;
    shadowsocks)
      echo "ss://$(urlenc "$ssm"):$(urlenc "$ssp")@$uh:$port#$name" ;;
    hysteria2|anytls)
      q="sni=$(urlenc "$sni")"
      if is_self "$CERTS/$sni.crt"; then
        q+="&insecure=1"
        if [ "$proto" = hysteria2 ]; then pin=$(cert_pin "$CERTS/$sni.crt"); [ -n "$pin" ] && q+="&pinSHA256=$pin"; fi
      fi
      if [ "$proto" = hysteria2 ] && [ -n "$obfs_type" ]; then
        q+="&obfs=$obfs_type&obfs-password=$(urlenc "$obfs_pw")"
      fi
      [ "$proto" = hysteria2 ] && [ -n "$hop" ] && port="$port,$hop"
      echo "$proto://$(urlenc "$cred")@$uh:$port/?$q#$name" ;;
    snell)
      # Surge 的 host 字段以逗号分隔，IPv6 直接写地址（不加方括号，已用 Surge 配置校验服务验证）
      if [ "$snell_obfs" = http ]; then
        echo "$tag$sfx = snell, $host, $port, psk=$psk, version=$ver, obfs=http"
      elif [ -n "$snell_mode" ] && [ "$snell_mode" != default ]; then
        echo "$tag$sfx = snell, $host, $port, psk=$psk, version=$ver, mode=$snell_mode"
      else
        echo "$tag$sfx = snell, $host, $port, psk=$psk, version=$ver"
      fi ;;
  esac
}

show_link() {
  local tag=$1 mode ty desc port mh hop h hs=() sfx
  IFS=$'\t' read -r mode ty desc port mh hop < <(jq -rs --arg t "$tag" "$LMODE_DEF"'(.[1] // {}) as $m | .[0].inbounds[]|select(.tag==$t)|
    (if .tls.reality.enabled == true then "" else (.tls.server_name // "") end) as $h |
    [ lmode, .type,
      (if .type=="vless" then
         "VLESS · \((.transport.type // "tcp")|ascii_upcase) · " + (if .tls.reality.enabled == true then "REALITY" else "TLS" end)
       elif .type=="shadowsocks" then "Shadowsocks · " + .method
       elif .type=="hysteria2" then "Hysteria2" + (if .obfs.type then " · " + (.obfs.type|ascii_upcase) else "" end)
       elif .type=="anytls" then "AnyTLS"
       else "Snell · v\(.version)" + (if .obfs_mode=="http" then " · HTTP" elif ((.mode // "default") != "default") then " · " + (.mode|ascii_upcase) else "" end) end),
      "\(.listen_port)/" + (if .type=="hysteria2" then "udp" elif .type=="shadowsocks" then "tcp+udp" else "tcp" end),
      $h, ($m[$t].hop // "")
    ] | join("\t")' "$CFG" "$META")
  [ -n "$mode" ] || { err "未找到入站"; return 1; }
  [ "${2:-}" = new ] && { ok "已创建"; rule; }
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
  for h in "${hs[@]}"; do
    sfx=
    if [ ${#hs[@]} -gt 1 ]; then
      if [[ $h == *:* ]]; then say "${D}IPv6${N}"; sfx=-v6; else say "${D}IPv4${N}"; fi
    fi
    say "$(link_of "$tag" "$h" "$sfx")"
  done
  [ "$ty" = snell ] && inf "Surge 节点配置"
  if [ -n "$mh" ] && is_self "$CERTS/$mh.crt"; then
    if [ "$ty" = anytls ]; then
      warn "自签证书（$mh）：仅 insecure=1"
    else
      warn "自签证书（$mh）：已附证书指纹，旧客户端不支持时开启不安全连接"
    fi
  fi
  inf "请确保防火墙已放行对应端口"
}

# ── 入站列表/删除 ──
list_inbounds() {
  local n
  n=$(n_inb)
  if [ "${n:-0}" -eq 0 ]; then inf "尚未新增入站"; return 1; fi
  jq -r '.inbounds|to_entries[]|"\(.key+1)\t\(.value.tag)"' "$CFG" \
    | while IFS=$'\t' read -r i t; do item "$i" "$t"; done
  item 0 "返回"
}

pick_tag() {
  local c
  PICKED=
  list_inbounds || return 1
  ask c "序号" ""
  [[ $c =~ ^[0-9]{1,6}$ ]] || return 1
  c=$((10#$c)); [ "$c" -ge 1 ] || return 1
  PICKED=$(jq -r --argjson i "$((c-1))" '.inbounds[$i].tag//empty' "$CFG")
  [ -n "$PICKED" ]
}

menu_list() {
  screen "入站列表"
  pick_tag && show_link "$PICKED"
}

menu_del() {
  screen "删除入站"
  pick_tag || return
  yn "确认删除 $PICKED？" n || return
  jq_commit --arg t "$PICKED" 'del(.inbounds[]|select(.tag==$t))' || return
  meta_del "$PICKED"
  relay_apply_rules >/dev/null 2>&1 || true
  ok "已删除"
}

# ── 证书/服务/更新/卸载 ──
menu_cert() {
  local c f d t any used
  while :; do
    screen "证书管理"
    any=0
    for f in "$CERTS"/*.crt; do
      [ -f "$f" ] || continue
      any=1; d=${f##*/}; d=${d%.crt}
      if is_self "$f"; then t=自签; else t=正式; fi
      printf '%-26s %s到期 %s · %s%s\n' "$d" "$D" "$(cert_end "$f")" "$t" "$N"
    done
    [ $any = 1 ] || dim "暂无证书"
    item 1 "新增证书"
    item 2 "删除证书"
    sel c
    case $c in
      1) pick_cert new ;;
      2) ask_domain d || continue
         if [ ! -f "$CERTS/$d.crt" ]; then err "证书不存在"; continue; fi
         used=$(jq -r --arg c "$CERTS/$d.crt" '[.inbounds[].tls.certificate_path?]|index($c)//empty' "$CFG")
         if [ -n "$used" ]; then err "证书正被使用"; continue; fi
         if yn "确认删除证书 $d？" n; then
           [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --home "$ACME_HOME" --remove -d "$d" --ecc >/dev/null 2>&1
           rm -rf "$ACME_HOME/${d}_ecc"
           rm -f "$CERTS/$d.crt" "$CERTS/$d.key"; ok "已删除"
         fi ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

menu_svc() {
  local c
  while :; do
    screen "服务管理"
    item 1 "启动服务"
    item 2 "停止服务"
    item 3 "重启服务"
    item 4 "查看实时日志"
    sel c
    case $c in
      1) reload start ;;
      2) if svc stop; then ok "已停止"; else err "停止失败"; fi ;;
      3) reload ;;
      4) logs_live ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
}

menu_update() {
  local tag oldbin was_up=0
  screen "更新内核"
  tag=$(latest_tag) || { err "获取版本失败"; return; }
  refresh_ver
  if [ "$XVER" = "${tag#v}" ]; then
    ok "已是最新版本 v$XVER"; return
  fi
  dim "v${XVER:-?} → $tag"
  oldbin=$DIR/.sb.prev
  rm -f "$oldbin"
  if [ -f "$BIN" ]; then cp -p "$BIN" "$oldbin" || { err "备份旧内核失败"; return; }; fi
  is_up && was_up=1
  if ! core_install "$tag"; then rm -f "$oldbin"; return; fi
  if svc_write && reload keep; then
    rm -f "$oldbin"
  else
    [ -s "$oldbin" ] && { mv -f "$oldbin" "$BIN"; fix_perms || true; }
    if [ $was_up = 1 ]; then reload >/dev/null 2>&1 || warn "回退后旧内核恢复失败"; fi
    err "更新后应用失败，已恢复原内核"
  fi
}

acme_cron() { crontab -l 2>/dev/null | grep -qF "$ACME_HOME"; }

menu_uninstall() {
  local rmuser=0 rmgroup=0 rmnft=0 left=0 p rest
  screen "卸载脚本"
  yn "确认卸载全部数据？" n || return
  if [ -f "$MARK" ]; then
    grep -qx user "$MARK" && rmuser=1
    grep -qx group "$MARK" && rmgroup=1
  fi
  [ -f "$NFT_MARK" ] && rmnft=1
  svc stop
  relay_remove
  rm -f /run/$SVC.pid "$LOG_FILE"
  if [ $rmnft = 1 ]; then
    nft_pkg_remove || warn "卸载 nftables 失败"
  fi
  [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --home "$ACME_HOME" --uninstall >/dev/null 2>&1
  if acme_cron; then
    rest=$(crontab -l 2>/dev/null | grep -vF "$ACME_HOME")
    if [ -n "$rest" ]; then printf '%s\n' "$rest" | crontab -; else crontab -r >/dev/null 2>&1; fi
  fi
  if [ "$INIT" = systemd ]; then
    systemctl disable $SVC >/dev/null 2>&1
  else
    rc-update del $SVC default >/dev/null 2>&1
  fi
  rm -f /etc/systemd/system/$SVC.service /etc/init.d/$SVC
  if [ "$INIT" = systemd ]; then
    systemctl daemon-reload
    systemctl reset-failed $SVC $NFT_SVC >/dev/null 2>&1
  fi
  rm -rf "$DIR"
  rm -f /etc/sysctl.d/99-$SVC-net.conf
  if [ $rmuser = 1 ]; then
    pkill -u "$USR" >/dev/null 2>&1
    sleep 1
    pkill -9 -u "$USR" >/dev/null 2>&1
    sleep 1
    if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi
    if id "$USR" >/dev/null 2>&1; then sleep 1; if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi; fi
  fi
  if [ $rmgroup = 1 ]; then
    if [ "$PM" = apt ]; then groupdel "$USR" >/dev/null 2>&1; else delgroup "$USR" >/dev/null 2>&1; fi
  fi
  for p in "$DIR" "$ACME_HOME" /etc/systemd/system/$SVC.service /etc/init.d/$SVC \
    /etc/systemd/system/$NFT_SVC.service /etc/init.d/$NFT_SVC \
    /run/$SVC.pid /run/$NFT_SVC.pid "$LOG_FILE" /etc/sysctl.d/99-$SVC-relay.conf \
    /etc/sysctl.d/99-$SVC-net.conf; do
    [ -e "$p" ] && { warn "残留：$p"; left=1; }
  done
  if [ $rmuser = 1 ] && id "$USR" >/dev/null 2>&1; then warn "残留用户 $USR"; left=1; fi
  if [ $rmgroup = 1 ] && grep -q "^$USR:" /etc/group; then warn "残留用户组 $USR"; left=1; fi
  if [ $rmnft = 1 ] && nft_present && ! nft_used_elsewhere; then warn "残留 nftables"; left=1; fi
  if acme_cron; then warn "残留定时任务"; left=1; fi
  if [ $left = 0 ]; then ok "已卸载"; else err "有残留，请检查"; fi
  exit 0
}

# ── 防护与中转 ──
nft_present() { hash -r 2>/dev/null; command -v nft >/dev/null 2>&1; }
nft_install() {
  nft_present && return 0
  dim "安装 nftables…"
  pkg nftables || { err "安装 nftables 失败"; return 1; }
  nft_present || { err "未找到 nft"; return 1; }
  touch "$NFT_MARK"
}

nft_used_elsewhere() {
  local d
  for d in /usr/local/etc/xray /usr/local/etc/sing-box /usr/local/etc/mita; do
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
  if ! nft_present; then echo "未安装"
  elif nft list table ip "$NFT_TABLE" >/dev/null 2>&1 || nft list table ip6 "$NFT_TABLE" >/dev/null 2>&1; then printf '%s规则已加载%s' "$G" "$N"
  else echo "已安装 · 无规则"; fi
}

fetch_file() {
  local f=$1 t=$1.tmp u
  shift
  for u; do
    if curl -fsSL -m300 "$u" -o "$t" 2>/dev/null && [ -s "$t" ] && mv -f "$t" "$f"; then return 0; fi
  done
  rm -f "$t"; return 1
}

cn_enabled() {
  jq -e '.route.rules | any((.rule_set // "") == "geoip-cn" and .action == "reject")' "$CFG" >/dev/null 2>&1
}
cn_label() { if cn_enabled; then printf '%s已开启%s' "$G" "$N"; else echo "已关闭"; fi; }
# geoip-cn 规则集是否含 IPv6 CIDR（IPv4+IPv6 都由同一规则集的 source 匹配处理）
cn_srs_v6() {
  local t rc=1
  t=$(mktemp) || return 1
  if "$BIN" rule-set decompile "$GEO_SRS" -o "$t" >/dev/null 2>&1 && jq -r '.rules[]?.ip_cidr[]?' "$t" 2>/dev/null | grep -q ':'; then rc=0; fi
  rm -f "$t"
  return $rc
}
cn_srs_ok() { [ -s "$GEO_SRS" ] && [ -z "$(find "$GEO_SRS" -mtime +7 2>/dev/null)" ] && cn_srs_v6; }
cn_set() {
  local on=$1 new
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
        err "下载规则集失败"; return 1
      fi
      cn_srs_v6 || { err "geoip-cn 规则集不含 IPv6 CIDR，IPv6 不会受约束"; return 1; }
    fi
    new=$(jq --arg p "$GEO_SRS" '
      .route |= (
        .rule_set = ([{"tag":"geoip-cn","type":"local","format":"binary","path":$p}]
          + ((.rule_set // []) | map(select(.tag != "geoip-cn"))))
        | .rules = ([{"rule_set":"geoip-cn","rule_set_ip_cidr_match_source":true,"action":"reject"}]
          + (.rules | map(select((.rule_set // "") != "geoip-cn"))))
      )' "$CFG") || { err "配置生成失败"; return 1; }
  else
    new=$(jq '
      .route |= (
        .rule_set = ((.rule_set // []) | map(select(.tag != "geoip-cn")))
        | (if (.rule_set | length) == 0 then del(.rule_set) else . end)
        | .rules = (.rules | map(select((.rule_set // "") != "geoip-cn")))
      )' "$CFG") || { err "配置生成失败"; return 1; }
  fi
  cfg_commit "$new" || return
  if [ "$on" = 1 ]; then ok "已开启"; else ok "已关闭"; fi
}

bt_enabled() {
  jq -e '.route.rules | any(.protocol == "bittorrent" and .action == "reject")' "$CFG" >/dev/null 2>&1
}
bt_label() { if bt_enabled; then printf '%s已开启%s' "$G" "$N"; else echo "已关闭"; fi; }
bt_set() {
  local on=$1 new
  if [ "$on" = 1 ]; then
    new=$(jq '
      def bt_rule: ((.action // "") == "sniff" and (has("protocol")|not))
        or ((.protocol // "") == "bittorrent" and (.action // "") == "reject");
      .route.rules = ([{"action":"sniff"},{"protocol":"bittorrent","action":"reject"}]
        + (.route.rules | map(select(bt_rule | not))))' "$CFG") \
      || { err "配置生成失败"; return 1; }
  else
    new=$(jq '
      def bt_rule: ((.action // "") == "sniff" and (has("protocol")|not))
        or ((.protocol // "") == "bittorrent" and (.action // "") == "reject");
      .route.rules = (.route.rules | map(select(bt_rule | not)))' "$CFG") \
      || { err "配置生成失败"; return 1; }
  fi
  cfg_commit "$new" || return
  if [ "$on" = 1 ]; then ok "已开启"; else ok "已关闭"; fi
}

# ── nftables 中转 ──
ip_forward_get() { cat /proc/sys/net/ipv4/ip_forward 2>/dev/null; }
ip_forward_on() {
  [ "$(ip_forward_get)" = 1 ] && return 0
  command -v sysctl >/dev/null 2>&1 && sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
  [ "$(ip_forward_get)" = 1 ] || echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
  [ "$(ip_forward_get)" = 1 ]
}
ipv6_forward_get() { cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null; }
ipv6_forward_on() {
  [ "$(ipv6_forward_get)" = 1 ] && return 0
  command -v sysctl >/dev/null 2>&1 && sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1
  [ "$(ipv6_forward_get)" = 1 ] || echo 1 > /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null
  [ "$(ipv6_forward_get)" = 1 ]
}

relay_lines() { [ -f "$RELAY_CONF" ] && awk 'NF==4' "$RELAY_CONF"; }
relay_count() { relay_lines | wc -l | tr -d ' '; }
relay_has_v4() { relay_lines | awk 'NF==4 && $3 !~ /:/ {f=1} END{exit !f}'; }
relay_has_v6() { relay_lines | awk 'NF==4 && $3 ~ /:/ {f=1} END{exit !f}'; }
valid_ipv4() {
  local IFS=. o
  [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for o in $1; do [ "$((10#$o))" -le 255 ] || return 1; done
}

# 校验纯十六进制 IPv6 地址（不含内嵌 IPv4 形式），供 nft 中转目标使用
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
    left=${ip%%::*}; right=${ip#*::}
    _ipv6_groups "$left" || return 1; n=$_V6N
    _ipv6_groups "$right" || return 1; n=$((n + _V6N))
    [ "$n" -lt 8 ]
  else
    _ipv6_groups "$ip" || return 1
    [ "$_V6N" -eq 8 ]
  fi
}

relay_svc_write() {
  local nb fwd='' ostart='' unit new
  nb=$(command -v nft)
  if relay_has_v4; then
    fwd="ExecStartPre=/bin/sh -c 'echo 1 > /proc/sys/net/ipv4/ip_forward'"
    ostart="echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null"
  fi
  if relay_has_v6; then
    if [ -n "$fwd" ]; then
      fwd="ExecStartPre=/bin/sh -c 'echo 1 > /proc/sys/net/ipv4/ip_forward; echo 1 > /proc/sys/net/ipv6/conf/all/forwarding'"
      ostart="$ostart; echo 1 > /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null"
    else
      fwd="ExecStartPre=/bin/sh -c 'echo 1 > /proc/sys/net/ipv6/conf/all/forwarding'"
      ostart="echo 1 > /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null"
    fi
  fi
  if [ "$INIT" = systemd ]; then
    unit=/etc/systemd/system/$NFT_SVC.service
    new=$(cat <<EOF
[Unit]
Description=$SVC nftables rules
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
$fwd
ExecStartPre=-$nb delete table ip $NFT_TABLE
ExecStartPre=-$nb delete table ip6 $NFT_TABLE
ExecStart=$nb -f $RELAY_NFT
ExecStop=-$nb delete table ip $NFT_TABLE
ExecStop=-$nb delete table ip6 $NFT_TABLE

[Install]
WantedBy=multi-user.target
EOF
)
    if [ "$new" != "$(cat "$unit" 2>/dev/null)" ]; then
      printf '%s\n' "$new" > "$unit"
      chmod 644 "$unit"
      systemctl daemon-reload
      systemctl enable $NFT_SVC >/dev/null 2>&1
      systemctl restart $NFT_SVC >/dev/null 2>&1
    elif ! systemctl is-active --quiet $NFT_SVC 2>/dev/null; then
      systemctl enable $NFT_SVC >/dev/null 2>&1
      systemctl start $NFT_SVC >/dev/null 2>&1
    fi
  else
    unit=/etc/init.d/$NFT_SVC
    new=$(cat <<EOF
#!/sbin/openrc-run
description="$SVC nftables rules"
start() {
  ebegin "Loading $SVC nft rules"
  ${ostart:-:}
  $nb delete table ip $NFT_TABLE 2>/dev/null
  $nb delete table ip6 $NFT_TABLE 2>/dev/null
  $nb -f $RELAY_NFT
  eend \$?
}
stop() {
  $nb delete table ip $NFT_TABLE 2>/dev/null
  $nb delete table ip6 $NFT_TABLE 2>/dev/null
  eend 0
}
EOF
)
    if [ "$new" != "$(cat "$unit" 2>/dev/null)" ]; then
      printf '%s\n' "$new" > "$unit"
      chmod 755 "$unit"
      rc-update add $NFT_SVC default >/dev/null 2>&1
      rc-service $NFT_SVC restart >/dev/null 2>&1
    elif ! rc-service $NFT_SVC status 2>/dev/null | grep -q started; then
      rc-update add $NFT_SVC default >/dev/null 2>&1
      rc-service $NFT_SVC start >/dev/null 2>&1
    fi
  fi
}

relay_remove() {
  if [ "$INIT" = systemd ]; then
    systemctl disable --now $NFT_SVC >/dev/null 2>&1
  else
    rc-service $NFT_SVC stop >/dev/null 2>&1
    rc-update del $NFT_SVC default >/dev/null 2>&1
  fi
  rm -f /etc/systemd/system/$NFT_SVC.service /etc/init.d/$NFT_SVC /run/$NFT_SVC.pid
  [ "$INIT" = systemd ] && systemctl daemon-reload
  if nft_present; then
    nft delete table ip "$NFT_TABLE" 2>/dev/null
    nft delete table ip6 "$NFT_TABLE" 2>/dev/null
  fi
  rm -f "$RELAY_NFT" /etc/sysctl.d/99-$SVC-relay.conf
  if [ -f "$RELAY_IPFWD" ]; then
    [ "$(cat "$RELAY_IPFWD" 2>/dev/null)" = 0 ] && echo 0 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
    rm -f "$RELAY_IPFWD"
  fi
  if [ -f "$RELAY_IPFWD6" ]; then
    [ "$(cat "$RELAY_IPFWD6" 2>/dev/null)" = 0 ] && echo 0 > /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null
    rm -f "$RELAY_IPFWD6"
  fi
  return 0
}

relay_apply_rules() {
  local tmp=$RELAY_NFT.tmp line p lp dip dp prev conf=/etc/sysctl.d/99-$SVC-relay.conf
  local -a arr hops v4 v6
  rm -f "$RELAY_NFT.prev"
  mapfile -t arr < <(relay_lines)
  mapfile -t hops < <(hop_rules)
  if [ ${#arr[@]} -eq 0 ] && [ ${#hops[@]} -eq 0 ]; then relay_remove; return 0; fi
  nft_present || { err "未安装 nftables"; return 1; }
  for line in "${arr[@]}"; do
    read -r p lp dip dp <<<"$line"
    if [[ $dip == *:* ]]; then v6+=("$line"); else v4+=("$line"); fi
  done
  if [ ${#v4[@]} -gt 0 ]; then
    [ -f "$RELAY_IPFWD" ] || printf '%s\n' "$(ip_forward_get)" > "$RELAY_IPFWD"
    ip_forward_on || warn "无法开启 IPv4 转发"
  elif [ -f "$RELAY_IPFWD" ]; then
    [ "$(cat "$RELAY_IPFWD" 2>/dev/null)" = 0 ] && echo 0 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
    rm -f "$RELAY_IPFWD"
  fi
  if [ ${#v6[@]} -gt 0 ]; then
    [ -f "$RELAY_IPFWD6" ] || printf '%s\n' "$(ipv6_forward_get)" > "$RELAY_IPFWD6"
    ipv6_forward_on || warn "无法开启 IPv6 转发"
  elif [ -f "$RELAY_IPFWD6" ]; then
    [ "$(cat "$RELAY_IPFWD6" 2>/dev/null)" = 0 ] && echo 0 > /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null
    rm -f "$RELAY_IPFWD6"
  fi
  if [ ${#v4[@]} -gt 0 ] || [ ${#v6[@]} -gt 0 ]; then
    mkdir -p /etc/sysctl.d
    {
      [ ${#v4[@]} -gt 0 ] && printf 'net.ipv4.ip_forward = 1\n'
      [ ${#v6[@]} -gt 0 ] && printf 'net.ipv6.conf.all.forwarding = 1\n'
    } > "$conf" 2>/dev/null
  else
    rm -f "$conf"
  fi
  {
    if [ ${#v4[@]} -gt 0 ] || [ ${#hops[@]} -gt 0 ]; then
      printf 'table ip %s {\n  chain prerouting {\n    type nat hook prerouting priority -100; policy accept;\n' "$NFT_TABLE"
      for line in "${v4[@]}"; do
        read -r p lp dip dp <<<"$line"
        [ "$p" = udp ] || printf '    tcp dport %s dnat to %s:%s\n' "$lp" "$dip" "$dp"
        [ "$p" = tcp ] || printf '    udp dport %s dnat to %s:%s\n' "$lp" "$dip" "$dp"
      done
      for line in "${hops[@]}"; do
        read -r lp dp p <<<"$line"
        printf '    udp dport %s redirect to :%s\n' "$lp" "$dp"
      done
      printf '  }\n'
      if [ ${#hops[@]} -gt 0 ]; then
        printf '  chain output {\n    type nat hook output priority -100; policy accept;\n'
        for line in "${hops[@]}"; do
          read -r lp dp p la <<<"$line"
          case $la in
            ""|0.0.0.0|::) printf '    fib daddr type local udp dport %s dnat to 127.0.0.1:%s\n' "$lp" "$dp" ;;
            *:*) ;;
            *) printf '    fib daddr type local udp dport %s dnat to %s:%s\n' "$lp" "$la" "$dp" ;;
          esac
        done
        printf '  }\n'
      fi
      [ ${#v4[@]} -gt 0 ] && printf '  chain postrouting {\n    type nat hook postrouting priority 100; policy accept;\n    ct status dnat masquerade\n  }\n'
      printf '}\n'
    fi
    if [ ${#v6[@]} -gt 0 ] || [ ${#hops[@]} -gt 0 ]; then
      printf 'table ip6 %s {\n  chain prerouting {\n    type nat hook prerouting priority -100; policy accept;\n' "$NFT_TABLE"
      for line in "${v6[@]}"; do
        read -r p lp dip dp <<<"$line"
        [ "$p" = udp ] || printf '    tcp dport %s dnat to [%s]:%s\n' "$lp" "$dip" "$dp"
        [ "$p" = tcp ] || printf '    udp dport %s dnat to [%s]:%s\n' "$lp" "$dip" "$dp"
      done
      for line in "${hops[@]}"; do
        read -r lp dp p <<<"$line"
        printf '    udp dport %s redirect to :%s\n' "$lp" "$dp"
      done
      printf '  }\n'
      if [ ${#hops[@]} -gt 0 ]; then
        printf '  chain output {\n    type nat hook output priority -100; policy accept;\n'
        for line in "${hops[@]}"; do
          read -r lp dp p la <<<"$line"
          case $la in
            ""|::|0.0.0.0) printf '    fib daddr type local udp dport %s dnat to [::1]:%s\n' "$lp" "$dp" ;;
            *:*) printf '    fib daddr type local udp dport %s dnat to [%s]:%s\n' "$lp" "$la" "$dp" ;;
          esac
        done
        printf '  }\n'
      fi
      [ ${#v6[@]} -gt 0 ] && printf '  chain postrouting {\n    type nat hook postrouting priority 100; policy accept;\n    ct status dnat masquerade\n  }\n'
      printf '}\n'
    fi
  } > "$tmp"
  nft -c -f "$tmp" >/dev/null 2>&1 || { err "nft 规则无效"; rm -f "$tmp"; return 1; }
  prev=$RELAY_NFT.prev
  [ -f "$RELAY_NFT" ] && cp -p "$RELAY_NFT" "$prev"
  nft delete table ip "$NFT_TABLE" 2>/dev/null
  nft delete table ip6 "$NFT_TABLE" 2>/dev/null
  if ! nft -f "$tmp" 2>/dev/null; then
    err "nft 规则加载失败"
    [ -f "$prev" ] && nft -f "$prev" 2>/dev/null
    rm -f "$tmp" "$prev"; return 1
  fi
  rm -f "$prev"; mv -f "$tmp" "$RELAY_NFT"
  relay_svc_write
}

relay_set_content() {
  local old new=$1
  old=$(cat "$RELAY_CONF" 2>/dev/null || true)
  if [ -n "$new" ]; then printf '%s\n' "$new" > "$RELAY_CONF"; else : > "$RELAY_CONF"; fi
  if relay_apply_rules; then return 0; fi
  if [ -n "$old" ]; then printf '%s\n' "$old" > "$RELAY_CONF"; else : > "$RELAY_CONF"; fi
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
    if valid_ipv4 "$dip" || valid_ipv6 "$dip"; then break; fi
    bad "IP 地址无效"
  done
  if [[ $dip == 127.* ]] || [[ $dip == 10.* ]] || [[ $dip == 192.168.* ]] || [[ $dip =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]] \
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
  new=$(cat "$RELAY_CONF" 2>/dev/null || true; printf '%s %s %s %s\n' "$kind" "$lp" "$dip" "$dp")
  relay_set_content "$new" && ok "已添加：$lp/$kind → $tgt:$dp"
}

relay_del() {
  local c idx new
  local -a arr out
  mapfile -t arr < <(relay_lines)
  [ ${#arr[@]} -gt 0 ] || { inf "暂无规则"; return 1; }
  ask c "删除序号${D}（0=返回）${N}" 0
  [[ $c =~ ^[0-9]+$ ]] || { err "序号无效"; return 1; }
  c=$((10#$c))
  [ "$c" -eq 0 ] && return
  if [ "$c" -lt 1 ] || [ "$c" -gt "${#arr[@]}" ]; then
    err "序号无效"; return 1
  fi
  out=()
  for idx in "${!arr[@]}"; do
    [ "$idx" -eq "$((c - 1))" ] || out+=("${arr[$idx]}")
  done
  new=
  if [ ${#out[@]} -gt 0 ]; then new=$(printf '%s\n' "${out[@]}"); fi
  relay_set_content "$new" && ok "已删除"
}

relay_clear() {
  yn "确认清除全部中转规则？" n || return
  relay_set_content "" && ok "已清除"
}

nft_uninstall() {
  local had=0
  if [ "$(hop_count)" -gt 0 ]; then err "端口跳跃依赖 nftables，请先关闭端口跳跃"; return 1; fi
  nft_present && had=1
  yn "确认卸载 nftables？将清除规则与服务" n || return
  relay_remove
  : > "$RELAY_CONF"
  if [ $had = 1 ]; then
    nft_pkg_remove || { err "卸载 nftables 失败"; return 1; }
  fi
  rm -f "$NFT_MARK"
  if [ $had = 0 ]; then ok "nftables 未安装，已清理配置"; else ok "已卸载 nftables"; fi
}

menu_relay() {
  local c i l p lp dip dp
  while :; do
    screen "端口中转"
    row "nftables" "$(nft_state)"
    row "转发" "IPv4 $([ "$(ip_forward_get)" = 1 ] && printf '%s已开启%s' "$G" "$N" || echo 未开启) · IPv6 $([ "$(ipv6_forward_get)" = 1 ] && printf '%s已开启%s' "$G" "$N" || echo 未开启)"
    i=0
    while IFS= read -r l; do
      i=$((i+1))
      read -r p lp dip dp <<<"$l"
      if [[ $dip == *:* ]]; then row "$i" "$lp/$p → [$dip]:$dp"; else row "$i" "$lp/$p → $dip:$dp"; fi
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

menu_guard() {
  local c
  while :; do
    screen "防护与中转"
    row "禁止大陆访问" "$(cn_label)"
    row "禁止 BT/PT" "$(bt_label)"
    row "端口跳跃" "$(hop_count) 条"
    row "中转规则" "$(relay_count) 条"
    row "nftables" "$(nft_state)"
    item 1 "禁止大陆访问"
    item 2 "禁止 BT/PT"
    item 3 "端口中转"
    sel c
    case $c in
      1) if cn_enabled; then cn_set 0; else cn_set 1; fi ;;
      2) if bt_enabled; then bt_set 0; else bt_set 1; fi ;;
      3) menu_relay ;;
      0) return ;;
      *) err "无效选择" ;;
    esac
  done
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
  local t fam g gr m mr
  screen "送中检测"
  choose t "检测出口" "IPv4" "IPv6" || return
  [ "$t" = 1 ] && fam=-4 || fam=-6
  if [ "$fam" = -6 ] && ! has_v6_global; then err "系统未启用全局 IPv6"; return; fi
  dim "检测中…"
  cn_fetch "$fam" google; g=$CN_CODE; gr=$CN_REASON
  cn_fetch "$fam" meta;   m=$CN_CODE; mr=$CN_REASON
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

# ── 主菜单 ──
pause() {
  [ -n "$BUF" ] || return 0
  local _
  read -r -p "${D}按回车返回${N}" _ || exit 0
  BUF=
}
menu_main() {
  local c
  while :; do
    BUF=
    screen
    item 1 "新增入站"
    item 2 "查看入站"
    item 3 "修改入站"
    item 4 "删除入站"
    item 5 "网络设置"
    item 6 "证书管理"
    item 7 "服务管理"
    item 8 "更新内核"
    item 9 "送中检测"
    item 10 "防护与中转"
    item 11 "卸载脚本" "$R"
    sel c 退出脚本
    case $c in
      1) menu_add; pause ;;
      2) menu_list; pause ;;
      3) menu_edit; pause ;;
      4) menu_del; pause ;;
      5) menu_net ;;
      6) menu_cert ;;
      7) menu_svc ;;
      8) menu_update; pause ;;
      9) menu_check; pause ;;
      10) menu_guard ;;
      11) menu_uninstall ;;
      0) exit 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

main() {
  local fresh=0
  trap on_int INT
  [ -t 0 ] || { echo "请在终端中运行：bash sing-box.sh"; exit 1; }
  detect
  if [ ! -x "$BIN" ]; then
    fresh=1
    screen "安装内核"
    yn "未安装 sing-box，是否安装？" y || exit 0
  fi
  deps
  ensure_user
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$DIR/.lock"
    flock -n 9 || { err "另一个实例正在运行"; exit 1; }
  fi
  if [ $fresh = 1 ]; then core_install || exit 1; else refresh_ver; fi
  cfg_init
  svc_write
  [ $fresh = 1 ] && ok "安装完成"
  [ "$(n_inb 2>/dev/null || echo 0)" -gt 0 ] || svc_disable
  menu_main
}

main "$@"
