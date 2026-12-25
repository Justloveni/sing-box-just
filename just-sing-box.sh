#!/usr/bin/env bash
# just-sing-box.sh — sing-box 精简加固安装脚本（自用）
# 参考 yonggekkk/sing-box-yg 的思路重写，针对其审计问题做加固：
#   - 固定 sing-box 版本并校验官方 SHA256，不拉远程脚本套娃
#   - 不拆防火墙，只放行需要的端口
#   - 不开订阅 HTTP 服务（复合链接只生成本地文件 mihomo.yaml/subscription.txt）、
#     不推 Telegram/GitLab、不下载闭源二进制
#   - 只装 VLESS-Reality + Hysteria2 两个协议
#   - 配置目录 700、配置文件 600；服务以 root 运行（沙箱/非 root 会让
#     进程无法外拨，DNS/Reality/WARP 全挂，2026-12-25 实装踩过，不要改回去）
#   - 安装后脚本落到本机固定位置，任意目录输入 st 打开菜单
set -euo pipefail

SCRIPT_VERSION="26.12.25"
SB_VERSION="1.14.10"
# 官方 release 资产 SHA256（github.com/SagerNet/sing-box v1.14.10）
declare -A SB_SHA256=(
  [amd64]="735c69efe07748af75f29ab5cb6c75b233980cc8591cb8439b037e2d1d1d00ef"
  [arm64]="93eb704158172adbc85b44670a3dc547db43efd4613a99400e84fdc079de7578"
)
ACME_VERSION="3.1.8"
ACME_SHA256="86aaff8ad8b4fd1c93a3fd376d2f7a90640d904fd84ccb28fdb60bdd72a1a3a7"
SB_DIR="${SB_JUST_DIR:-/etc/s-box}"
SB_BIN="${SB_JUST_SB_BIN:-/usr/local/bin/sing-box}"
SB_USER="sing-box"
# 脚本本机固定位置 + 快捷命令 st（冲突时退到 sbj，绝不覆盖已有命令）
SELF_INSTALL="${SB_JUST_SELF:-/usr/local/lib/just-sing-box/just-sing-box.sh}"
ST_LINK_DIR="${SB_JUST_LINK_DIR:-/usr/local/bin}"
SCRIPT_URL="https://raw.githubusercontent.com/Justloveni/sing-box-just/main/just-sing-box.sh"
UPDATE_CACHE="${SB_JUST_UPDATE_CACHE:-$SB_DIR/.update-check}"
INFO_CACHE="${SB_JUST_INFO_CACHE:-$SB_DIR/.menu-info}"

# 配色仿原版 sing-box-yg：红/绿/黄/青蓝/蓝/白 + 加粗；非 tty 不输出颜色码
if [[ -t 1 ]]; then
  C_RED=$'\033[31m\033[01m'; C_GREEN=$'\033[32m\033[01m'; C_YELLOW=$'\033[33m\033[01m'
  C_BLUE=$'\033[36m\033[01m'; C_BBLUE=$'\033[34m\033[01m'; C_WHITE=$'\033[37m\033[01m'
  # 标题醒目色：亮品红加粗，与绿色选项明显区分；快捷方式行亮青加粗
  C_TITLE=$'\033[95m\033[01m'; C_SUBTITLE=$'\033[96m\033[01m'
  C_PLAIN=$'\033[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_BBLUE=""; C_WHITE=""; C_TITLE=""; C_SUBTITLE=""; C_PLAIN=""
fi
red()   { printf '%s%s%s\n' "$C_RED" "$*" "$C_PLAIN"; }
green() { printf '%s%s%s\n' "$C_GREEN" "$*" "$C_PLAIN"; }
yellow(){ printf '%s%s%s\n' "$C_YELLOW" "$*" "$C_PLAIN"; }
blue()  { printf '%s%s%s\n' "$C_BLUE" "$*" "$C_PLAIN"; }
white() { printf '%s%s%s\n' "$C_WHITE" "$*" "$C_PLAIN"; }
title() { printf '%s%s%s\n' "$C_TITLE" "$*" "$C_PLAIN"; }
subtitle() { printf '%s%s%s\n' "$C_SUBTITLE" "$*" "$C_PLAIN"; }

[[ $EUID -eq 0 ]] || { red "请用 root 运行"; exit 1; }
command -v apt-get >/dev/null || { red "只支持 Debian/Ubuntu"; exit 1; }

case "$(uname -m)" in
  x86_64)  ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) red "不支持的架构 $(uname -m)"; exit 1 ;;
esac

ask() { # ask 提示 默认值 变量名
  local prompt="$1" def="$2" var="$3" input
  read -r -p "$prompt [$def]: " input || true
  printf -v "$var" '%s' "${input:-$def}"
}

# 菜单操作完成后暂停看结果，按回车才回主菜单。
# 只在交互终端暂停：子命令 install/status 等不走菜单不会到这里，
# 管道/重定向（非 tty）直接跳过，不卡脚本。
pause_return() {
  [[ -t 0 && -t 1 ]] || return 0
  read -r -p "按回车返回菜单" _ || true
}

# mktemp 生成的文件是 root:600，直接 mv 覆盖 config.json 会让 sing-box
# 服务用户读不了配置。每次替换配置后必须恢复属主和权限。
fix_config_perms() {
  chown "$SB_USER:$SB_USER" "$SB_DIR/config.json"
  chmod 600 "$SB_DIR/config.json"
}

# 先校验候选配置，通过了才替换正式配置；校验失败保留旧配置不动
commit_config() { # commit_config 候选配置文件
  local candidate="$1"
  if ! "$SB_BIN" check -c "$candidate"; then
    red "新配置校验失败，已保留旧配置，未做任何改动"
    rm -f "$candidate"
    return 1
  fi
  mv "$candidate" "$SB_DIR/config.json"
  fix_config_perms
}

valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }

# SNI 必须是带点的域名（localhost/无点域名 Reality 握手必失败，
# 带空格/引号还会写坏 JSON 和 state.env）
valid_sni() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}

# 改配置/端口/重装前备份，重启失败时恢复，避免把能用的改死
backup_state() {
  rm -rf "$SB_DIR/.backup"; mkdir -p "$SB_DIR/.backup"
  local f
  for f in config.json state.env ports.txt links.txt mihomo.yaml subscription.txt hy2.crt hy2.key acme.crt acme.key; do
    if [[ -f "$SB_DIR/$f" ]]; then cp -a "$SB_DIR/$f" "$SB_DIR/.backup/$f"; fi
  done
  return 0
}
restore_state() {
  [[ -d "$SB_DIR/.backup" ]] || return 1
  local f
  for f in config.json state.env ports.txt links.txt mihomo.yaml subscription.txt hy2.crt hy2.key acme.crt acme.key; do
    if [[ -f "$SB_DIR/.backup/$f" ]]; then cp -a "$SB_DIR/.backup/$f" "$SB_DIR/$f"
    else rm -f "$SB_DIR/$f"; fi
  done
  chown -R "$SB_USER:$SB_USER" "$SB_DIR" 2>/dev/null || true
  chmod 600 "$SB_DIR/config.json" "$SB_DIR/state.env" 2>/dev/null || true
}

install_deps() {
  local missing=()
  local cmd
  for cmd in curl tar openssl jq iptables xxd; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  [[ -f /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)
  if [[ ${#missing[@]} -eq 0 ]]; then
    green "依赖已齐全，跳过 apt 安装"
    return 0
  fi
  green "安装缺少的依赖: ${missing[*]}"
  # 第三方源（如 Steam）签名失效会让 apt-get update 报错，但不影响官方源；
  # 容忍 update 失败，继续尝试安装，装不上再明确报错。
  apt-get update -qq || yellow "apt-get update 有源报错（多为第三方源签名失效），继续尝试安装依赖"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" >/dev/null \
    || { red "依赖安装失败: ${missing[*]}，请检查 apt 源后重试"; return 1; }
}

download_singbox() {
  local name="sing-box-${SB_VERSION}-linux-${ARCH}"
  local url="https://github.com/SagerNet/sing-box/releases/download/v${SB_VERSION}/${name}.tar.gz"
  local tmp; tmp="$(mktemp -d)"
  green "下载 sing-box v${SB_VERSION} (${ARCH})..."
  curl -fsSL --retry 3 -o "$tmp/sb.tar.gz" "$url"
  echo "${SB_SHA256[$ARCH]}  $tmp/sb.tar.gz" | sha256sum -c - >/dev/null \
    || { red "SHA256 校验失败，文件可能被篡改，已中止"; rm -rf "$tmp"; exit 1; }
  green "SHA256 校验通过"
  tar xzf "$tmp/sb.tar.gz" -C "$tmp"
  install -m 0755 "$tmp/$name/sing-box" "$SB_BIN"
  rm -rf "$tmp"
  "$SB_BIN" version | head -1
}

setup_user() {
  id "$SB_USER" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$SB_USER"
  mkdir -p "$SB_DIR"
  chown "$SB_USER:$SB_USER" "$SB_DIR"
  chmod 700 "$SB_DIR"
}

# 注册 WARP WireGuard 账号并把流媒体分流合并进 config.json
# 思路同 sing-box-yg，但注册失败直接报错，不套用写死的共用密钥
add_warp_unlock() {
  green "注册 WARP 账号..."
  local keypair priv pub resp
  keypair="$(openssl genpkey -algorithm X25519 2>/dev/null | openssl pkey -text -noout)"
  priv="$(awk '/priv:/{f=1;next} /pub:/{f=0} f' <<<"$keypair" | tr -d '[:space:]:' | xxd -r -p | base64 -w0)"
  pub="$(awk '/pub:/{f=1;next} f' <<<"$keypair" | tr -d '[:space:]:' | xxd -r -p | base64 -w0)"
  resp="$(curl -fsSL --tlsv1.3 --connect-timeout 5 --max-time 10 \
    -X POST 'https://api.cloudflareclient.com/v0a2158/reg' \
    -H 'CF-Client-Version: a-7.21-0721' -H 'Content-Type: application/json' \
    -d "{\"key\":\"$pub\",\"tos\":\"$(date -u +'%Y-%m-%dT%H:%M:%S.000Z')\"}")" \
    || { red "WARP 注册失败，未开启解锁（其余配置不受影响）"; return 1; }

  local v4 v6 peer_pub endpoint reserved
  v4="$(jq -r '.config.interface.addresses.v4' <<<"$resp")"
  v6="$(jq -r '.config.interface.addresses.v6' <<<"$resp")"
  peer_pub="$(jq -r '.config.peers[0].public_key' <<<"$resp")"
  endpoint="$(jq -r '.config.peers[0].endpoint.host' <<<"$resp")"
  # client_id 是 3 个原始字节，不能用 jq explode（按 Unicode 码点拆会乱码）
  reserved="$(jq -r '.config.client_id' <<<"$resp" | base64 -d 2>/dev/null | od -An -tu1 | awk 'NF>=3{printf "[%d,%d,%d]",$1,$2,$3}')"
  [[ "$reserved" =~ ^\[[0-9]+,[0-9]+,[0-9]+\]$ ]] || reserved='[0,0,0]'
  # endpoint.host 带端口后缀（engage.cloudflareclient.com:2408），
  # 原样填进 address 会 DNS 解析失败，必须去掉
  endpoint="${endpoint%:*}"
  [[ "$v4" != "null" && "$v6" != "null" && "$peer_pub" != "null" && -n "$endpoint" && "$endpoint" != "null" ]] \
    || { red "WARP 注册返回异常，未开启解锁"; return 1; }

  local tmp; tmp="$(mktemp)"
  jq --arg priv "$priv" --arg v4 "$v4/32" --arg v6 "$v6/128" \
     --arg peer "$peer_pub" --arg ep "$endpoint" --argjson res "$reserved" '
    .endpoints = [{
      "type": "wireguard", "tag": "warp-out", "mtu": 1280,
      "address": [$v4, $v6], "private_key": $priv,
      "peers": [{
        "address": $ep, "port": 2408, "public_key": $peer,
        "allowed_ips": ["0.0.0.0/0", "::/0"], "reserved": $res
      }]
    }]
    | .route.rules = [{
        "domain_suffix": [
          "netflix.com","nflxvideo.net","nflximg.net","nflxext.com",
          "disneyplus.com","disney-plus.net","dssott.com","bamgrid.com",
          "hulu.com","hbomax.com","max.com","primevideo.com","amazonvideo.com",
          "spotify.com","openai.com","chatgpt.com",
          "gemini.google.com","generativelanguage.googleapis.com","aistudio.google.com"
        ],
        "outbound": "warp-out"
      }]' "$SB_DIR/config.json" > "$tmp"
  commit_config "$tmp"
  green "WARP 解锁分流已开启（Netflix/Disney+/Hulu/Max/Prime/Spotify/OpenAI 走 WARP，其余直连）"
}

gen_config() {
  local reality_port hy2_port sni uuid hy2_pass warp_unlock
  ask "Reality 端口" "443" reality_port
  ask "Hysteria2 端口(UDP)" "$((RANDOM % 20000 + 20000))" hy2_port
  ask "Reality 借用 SNI(选延迟低的大站)" "www.microsoft.com" sni
  ask "开启 WARP 流媒体解锁分流? (y/n)" "n" warp_unlock
  # 输入先校验再动任何文件：输错端口/SNI 不能把已有可用安装覆盖坏
  if ! valid_port "$reality_port" || ! valid_port "$hy2_port"; then
    red "端口必须是 1-65535 的数字，未做任何改动"; return 1
  fi
  reality_port=$((10#$reality_port)); hy2_port=$((10#$hy2_port))
  valid_sni "$sni" || { red "SNI 必须是带点的域名（如 www.microsoft.com），未做任何改动"; return 1; }
  backup_state

  uuid="$("$SB_BIN" generate uuid)"
  hy2_pass="$(openssl rand -base64 18 | tr -d '/+=' | head -c 20)"
  local keypair priv pub short_id
  keypair="$("$SB_BIN" generate reality-keypair)"
  priv="$(awk '/PrivateKey/{print $2}' <<<"$keypair")"
  pub="$(awk '/PublicKey/{print $2}' <<<"$keypair")"
  short_id="$(openssl rand -hex 4)"

  # Hy2 自签证书（客户端 insecure=1 + pinSHA256 固定证书指纹）
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout "$SB_DIR/hy2.key" -out "$SB_DIR/hy2.crt" -days 3650 -nodes \
    -subj "/CN=$sni" >/dev/null
  local pin
  # pinSHA256 是整张证书的 SHA256 指纹（hex），不是公钥的 base64 pin
  pin="$(openssl x509 -in "$SB_DIR/hy2.crt" -noout -fingerprint -sha256 \
        | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f')"

  local cfg_tmp; cfg_tmp="$(mktemp "$SB_DIR/.config.XXXXXX")"
  cat > "$cfg_tmp" <<EOF
{
  "log": { "level": "error", "timestamp": true },
  "dns": {
    "servers": [
      { "type": "https", "tag": "remote", "server": "8.8.8.8" },
      { "type": "local", "tag": "local" }
    ],
    "final": "remote"
  },
  "inbounds": [
    {
      "type": "vless", "tag": "reality-in",
      "listen": "::", "listen_port": $reality_port,
      "users": [{ "uuid": "$uuid", "flow": "xtls-rprx-vision" }],
      "tls": {
        "enabled": true, "server_name": "$sni",
        "reality": {
          "enabled": true,
          "handshake": { "server": "$sni", "server_port": 443 },
          "private_key": "$priv",
          "short_id": ["$short_id"]
        }
      }
    },
    {
      "type": "hysteria2", "tag": "hy2-in",
      "listen": "::", "listen_port": $hy2_port,
      "users": [{ "password": "$hy2_pass" }],
      "tls": {
        "enabled": true, "alpn": ["h3"],
        "certificate_path": "$SB_DIR/hy2.crt",
        "key_path": "$SB_DIR/hy2.key"
      }
    }
  ],
  "outbounds": [{ "type": "direct", "tag": "direct" }],
  "route": { "final": "direct", "auto_detect_interface": true, "default_domain_resolver": "remote" }
}
EOF
  chown "$SB_USER:$SB_USER" "$cfg_tmp" "$SB_DIR/hy2.crt" "$SB_DIR/hy2.key"
  chmod 600 "$cfg_tmp" "$SB_DIR/hy2.key"
  if ! "$SB_BIN" check -c "$cfg_tmp"; then
    red "配置校验失败，已恢复旧配置（服务未动）"
    rm -f "$cfg_tmp"; restore_state; return 1
  fi
  mv "$cfg_tmp" "$SB_DIR/config.json"
  fix_config_perms
  green "配置校验通过"
  if [[ "$warp_unlock" == [yY] || "$warp_unlock" == [yY][eE][sS] ]]; then
    add_warp_unlock || yellow "WARP 未开启，节点本身可正常使用；之后可在菜单 3-3 重试"
  fi

  cat > "$SB_DIR/state.env" <<EOF
REALITY_PORT=$reality_port
HY2_PORT=$hy2_port
SNI=$sni
UUID=$uuid
HY2_PASS=$hy2_pass
REALITY_PUB=$pub
SHORT_ID=$short_id
HY2_PIN=$pin
EOF
  chmod 600 "$SB_DIR/state.env"
  echo "$reality_port $hy2_port" > "$SB_DIR/ports.txt"
  write_links
  green "节点链接与复合链接（保存在 $SB_DIR，不要外发）："
  show_links
}

# 按 state.env 重新生成节点链接与复合链接文件（改端口/UUID/SNI 后调用）
# 复合链接只生成本地文件，不开 HTTP 订阅服务（保持原安全设计）：
#   links.txt        两条单链接（vless:// / hysteria2://）
#   mihomo.yaml      Mihomo/Clash 完整配置（Clash Mi 直接导入此文件）
#   subscription.txt 通用订阅内容（两条链接 base64，Surge/SFA 等按订阅导入）
# 需要订阅 URL 的话自己把 subscription.txt 放到可信的 HTTPS 托管处，
# 不要用明文 HTTP，也不要喂给第三方订阅转换服务。
write_links() {
  # shellcheck disable=SC1091
  source "$SB_DIR/state.env"
  local ip; ip="$(curl -fsSL -4 --max-time 10 https://api.ipify.org || true)"
  if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    ip="$(hostname -I | awk '{print $1}')"
    yellow "警告：没拿到公网 IP，链接里填的是本机地址 $ip，导入前请手动改成服务器公网 IP"
  fi
  local host reality_name hy2_name reality_link hy2_link
  host="$(hostname)"
  reality_name="reality-$host"
  hy2_name="hy2-$host"
  reality_link="vless://$UUID@$ip:$REALITY_PORT?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$SNI&fp=chrome&pbk=$REALITY_PUB&sid=$SHORT_ID&type=tcp#$reality_name"
  # Hy2 用 Acme 域名证书时：SNI=域名、正式校验（续期换证书也不用改链接）；
  # 自签证书时：insecure=1 + pinSHA256 固定指纹
  local hy2_sni hy2_insecure hy2_pin_param hy2_skip_verify hy2_fp_line
  if [[ -n "${CERT_DOMAIN:-}" ]]; then
    hy2_sni="$CERT_DOMAIN"; hy2_insecure=0; hy2_pin_param=""
    hy2_skip_verify=false; hy2_fp_line=""
  else
    hy2_sni="$SNI"; hy2_insecure=1; hy2_pin_param="&pinSHA256=$HY2_PIN"
    hy2_skip_verify=true; hy2_fp_line="    fingerprint: \"$HY2_PIN\""
  fi
  hy2_link="hysteria2://$HY2_PASS@$ip:$HY2_PORT?insecure=$hy2_insecure&alpn=h3&sni=$hy2_sni$hy2_pin_param#$hy2_name"
  cat > "$SB_DIR/links.txt" <<EOF
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
🚀【 Vless-reality 】$reality_link
🚀【  Hysteria-2   】$hy2_link
Mihomo/Clash 配置文件: $SB_DIR/mihomo.yaml
通用订阅文件: $SB_DIR/subscription.txt
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
EOF
  # Mihomo/Clash 配置：两个节点 + 自动/手动选择组 + 国内直连、其余代理
  cat > "$SB_DIR/mihomo.yaml" <<EOF
# just-sing-box 生成的 Mihomo/Clash 配置，含节点凭据，不要外发
mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
ipv6: false
unified-delay: true
tcp-concurrent: true
dns:
  enable: true
  listen: 127.0.0.1:1053
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  nameserver:
    - https://dns.alidns.com/dns-query
  fallback:
    - https://dns.google/dns-query
proxies:
  - name: "$reality_name"
    type: vless
    server: $ip
    port: $REALITY_PORT
    uuid: $UUID
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: $SNI
    client-fingerprint: chrome
    reality-opts:
      public-key: $REALITY_PUB
      short-id: "$SHORT_ID"
  - name: "$hy2_name"
    type: hysteria2
    server: $ip
    port: $HY2_PORT
    password: "$HY2_PASS"
    sni: $hy2_sni
    skip-cert-verify: $hy2_skip_verify
$hy2_fp_line
    alpn:
      - h3
proxy-groups:
  - name: "自动选择"
    type: url-test
    proxies:
      - "$reality_name"
      - "$hy2_name"
    url: "https://www.gstatic.com/generate_204"
    interval: 300
    tolerance: 50
  - name: "手动选择"
    type: select
    proxies:
      - "$reality_name"
      - "$hy2_name"
      - "自动选择"
  - name: "PROXY"
    type: select
    proxies:
      - "自动选择"
      - "手动选择"
      - "$reality_name"
      - "$hy2_name"
rules:
  - GEOIP,LAN,DIRECT,no-resolve
  - GEOIP,CN,DIRECT
  - MATCH,PROXY
EOF
  # 通用订阅：两条链接各一行，整体 base64（Surge/SFA/v2ray 系通用格式）
  printf '%s\n%s\n' "$reality_link" "$hy2_link" | base64 -w0 > "$SB_DIR/subscription.txt"
  echo >> "$SB_DIR/subscription.txt"
  chmod 600 "$SB_DIR/links.txt" "$SB_DIR/mihomo.yaml" "$SB_DIR/subscription.txt"
}

# 显示节点链接与复合链接文件路径（菜单 9 / 安装完成 / 改配置后）
show_links() {
  if [[ ! -f "$SB_DIR/links.txt" ]]; then red "未安装"; return 1; fi
  local l
  while IFS= read -r l; do
    case "$l" in
      ~*) red "$l" ;;
      🚀*) printf '🚀%s%s%s\n' "$C_YELLOW" "${l#🚀}" "$C_PLAIN" ;;
      *) blue "$l" ;;
    esac
  done < "$SB_DIR/links.txt"
  yellow "查看通用订阅内容: cat $SB_DIR/subscription.txt"
}

restart_and_show() {
  if ! "$SB_BIN" check -c "$SB_DIR/config.json"; then
    red "配置校验失败，未重启（旧进程继续运行）"; return 1
  fi
  systemctl restart sing-box || { red "重启失败，看日志: journalctl -u sing-box -n 50"; return 1; }
  sleep 2
  if systemctl is-active --quiet sing-box; then
    green "sing-box 已重启"
  else
    red "启动失败，看日志: journalctl -u sing-box -n 50"; return 1
  fi
}

setup_service() {
  cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box
After=network-online.target
Wants=network-online.target

[Service]
User=root
ExecStart=$SB_BIN run -c $SB_DIR/config.json
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable sing-box >/dev/null
  # 用 restart 而不是 enable --now：重复安装时服务已在运行，
  # --now 不会重启，旧进程会继续用旧配置/旧凭据
  systemctl restart sing-box
  sleep 2
  systemctl is-active --quiet sing-box && green "sing-box 已启动" || { red "启动失败，看日志: journalctl -u sing-box -n 50"; exit 1; }
}

setup_firewall() {
  # 只放行需要的端口，绝不清空已有规则
  local reality_port hy2_port
  read -r reality_port hy2_port < "$SB_DIR/ports.txt"
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    ufw allow "$reality_port/tcp" >/dev/null
    ufw allow "$hy2_port/udp" >/dev/null
    green "ufw 已放行 $reality_port/tcp、$hy2_port/udp"
  else
    iptables -C INPUT -p tcp --dport "$reality_port" -j ACCEPT 2>/dev/null \
      || iptables -I INPUT -p tcp --dport "$reality_port" -j ACCEPT
    iptables -C INPUT -p udp --dport "$hy2_port" -j ACCEPT 2>/dev/null \
      || iptables -I INPUT -p udp --dport "$hy2_port" -j ACCEPT
    if command -v ip6tables >/dev/null; then
      ip6tables -C INPUT -p tcp --dport "$reality_port" -j ACCEPT 2>/dev/null \
        || ip6tables -I INPUT -p tcp --dport "$reality_port" -j ACCEPT 2>/dev/null || true
      ip6tables -C INPUT -p udp --dport "$hy2_port" -j ACCEPT 2>/dev/null \
        || ip6tables -I INPUT -p udp --dport "$hy2_port" -j ACCEPT 2>/dev/null || true
    fi
    # 甲骨文镜像开机从 rules.v4 恢复规则，不保存的话重启后端口被 REJECT
    if command -v netfilter-persistent >/dev/null; then
      netfilter-persistent save >/dev/null 2>&1 || true
      green "iptables 已放行 $reality_port/tcp、$hy2_port/udp 并已持久化（重启不丢）"
    elif [[ -f /etc/iptables/rules.v4 ]]; then
      cp -a /etc/iptables/rules.v4 /etc/iptables/rules.v4.bak-sbjust
      iptables-save > /etc/iptables/rules.v4
      command -v ip6tables-save >/dev/null && ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
      green "iptables 已放行 $reality_port/tcp、$hy2_port/udp 并已写入 rules.v4（重启不丢）"
    else
      green "iptables 已放行 $reality_port/tcp、$hy2_port/udp（未找到持久化机制，重启后可能需重新放行）"
    fi
  fi
  yellow "提醒：甲骨文云还要在控制台安全组/NSG 里放行同样端口，SSH 只留你自己的 IP 更好。"
}

setup_bbr() {
  # 全新系统 bbr 模块未加载时可用列表里没有它，不代表内核不支持，先 modprobe
  modprobe tcp_bbr 2>/dev/null || true
  if sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
    cat > /etc/sysctl.d/99-just-sing-box.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    echo tcp_bbr > /etc/modules-load.d/tcp_bbr.conf 2>/dev/null || true
    sysctl --system >/dev/null 2>&1 || true
    if [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" == "bbr" ]]; then
      green "BBR+fq 已开启"
    else
      yellow "BBR 配置已写入但未生效，重启后会自动开启"
    fi
  else
    yellow "当前内核不支持 BBR，跳过"
  fi
}

# ---- 快捷命令 st + 内核更新提示 ----

# 判断某个命令路径是不是我们装的（软链指向 SELF_INSTALL，或文件带标记）
is_our_shortcut() { # is_our_shortcut 路径
  local p="$1"
  [[ -L "$p" && "$(readlink "$p")" == "$SELF_INSTALL" ]] && return 0
  [[ -f "$p" ]] && grep -q 'sing-box 精简加固版' "$p" 2>/dev/null && return 0
  return 1
}

# 把脚本装到本机固定位置并建 st 快捷命令。
# bash <(curl...) 运行时 $0 是 /dev/fd/63，没有本地文件可拷，
# 就从仓库重新下载一份装好；本地文件运行则直接拷自己。
install_shortcut() { # install_shortcut [keep]  keep=已装好最新版，只补软链不拷自己
  mkdir -p "$(dirname "$SELF_INSTALL")" "$ST_LINK_DIR"
  local self="${BASH_SOURCE[0]}"
  if [[ "${1:-}" != "keep" && "$self" != "$SELF_INSTALL" ]]; then
    local tmp; tmp="$(mktemp)"
    if [[ -f "$self" && "$self" != /dev/fd/* ]]; then
      cp "$self" "$tmp"
    else
      curl -fsSL --connect-timeout 5 --max-time 30 -o "$tmp" "${SCRIPT_URL}?t=$(date +%s)" \
        || { rm -f "$tmp"; yellow "快捷命令安装失败：下载脚本失败，不影响节点，之后重跑安装可补"; return 0; }
    fi
    if bash -n "$tmp" && grep -q 'sing-box 精简加固版' "$tmp"; then
      install -m 0755 "$tmp" "$SELF_INSTALL"
    else
      rm -f "$tmp"; yellow "快捷命令安装失败：脚本校验不过，不影响节点"; return 0
    fi
    rm -f "$tmp"
  fi
  local name
  for name in st sbj; do
    local link="$ST_LINK_DIR/$name"
    if [[ ! -e "$link" && ! -L "$link" ]] || is_our_shortcut "$link"; then
      ln -sfn "$SELF_INSTALL" "$link"
      green "快捷命令已就绪：任意目录输入 $name 回车打开菜单"
      return 0
    fi
    yellow "命令 $name 已被其他程序占用，不覆盖，试备选名"
  done
  yellow "st 和 sbj 都被占用，未创建快捷命令；手动运行：bash $SELF_INSTALL"
  return 0
}

remove_shortcut() {
  local name
  for name in st sbj; do
    if is_our_shortcut "$ST_LINK_DIR/$name"; then rm -f "$ST_LINK_DIR/$name"; fi
  done
  rm -rf "$(dirname "$SELF_INSTALL")"
}

# 打开菜单时查一次内核新版：2 秒超时、失败静默、结果缓存 6 小时，
# 菜单反复重绘不重复查。结果放 UPDATE_HINT，状态行显示。
UPDATE_HINT=""
CORE_CURRENT=""
CORE_LATEST=""
check_core_update() {
  UPDATE_HINT=""
  CORE_CURRENT=""; CORE_LATEST=""
  [[ -x "$SB_BIN" ]] || return 0
  local current latest now cached_at cached_latest
  current="$("$SB_BIN" version 2>/dev/null | head -1 | awk '{print $3}')"
  [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
  CORE_CURRENT="$current"
  now="$(date +%s)"
  if [[ -f "$UPDATE_CACHE" ]]; then
    read -r cached_at cached_latest < "$UPDATE_CACHE" || true
    if [[ "${cached_at:-0}" =~ ^[0-9]+$ ]] && (( now - cached_at < 21600 )); then
      latest="${cached_latest:-}"
    fi
  fi
  if [[ -z "${latest:-}" ]]; then
    latest="$(curl -fsSL --connect-timeout 2 --max-time 2 \
      https://api.github.com/repos/SagerNet/sing-box/releases/latest 2>/dev/null \
      | jq -r '.tag_name // empty' 2>/dev/null | sed 's/^v//')" || latest=""
    if [[ "$latest" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      mkdir -p "$(dirname "$UPDATE_CACHE")" 2>/dev/null || true
      echo "$now $latest" > "$UPDATE_CACHE" 2>/dev/null || true
    else
      return 0
    fi
  fi
  CORE_LATEST="$latest"
  if [[ "$latest" != "$current" ]] \
     && [[ "$(printf '%s\n%s\n' "$current" "$latest" | sort -V | tail -1)" == "$latest" ]]; then
    UPDATE_HINT="内核有新版 v$latest（当前 v$current），菜单 8 更新"
  fi
  return 0
}

# ---- 菜单下方信息区（仿原版：版本/VPS状态/节点/WARP分流）----
# 网络查询全部 2 秒超时、并行跑、失败静默显示未知，结果缓存 6 小时，
# 打开菜单不卡。只读 state.env 的端口/SNI/证书域名，绝不显示凭据。
SCRIPT_LATEST=""; PUB_IPV4=""; PUB_IPV6=""; SERVER_REGION=""
refresh_menu_info() {
  SCRIPT_LATEST=""; PUB_IPV4=""; PUB_IPV6=""; SERVER_REGION=""
  local now cached_at
  now="$(date +%s 2>/dev/null || echo 0)"
  if [[ -f "$INFO_CACHE" ]]; then
    IFS='|' read -r cached_at SCRIPT_LATEST PUB_IPV4 PUB_IPV6 SERVER_REGION < "$INFO_CACHE" || true
    if [[ "${cached_at:-0}" =~ ^[0-9]+$ ]] && (( now - cached_at < 21600 )); then
      return 0
    fi
    SCRIPT_LATEST=""; PUB_IPV4=""; PUB_IPV6=""; SERVER_REGION=""
  fi
  command -v curl >/dev/null 2>&1 || return 0
  local d; d="$(mktemp -d 2>/dev/null)" || return 0
  ( curl -fsSL --connect-timeout 2 --max-time 2 "${SCRIPT_URL}?t=$(date +%s)" 2>/dev/null \
      | sed -n 's/^SCRIPT_VERSION="\([^"]*\)".*/\1/p' | head -1 > "$d/script" ) &
  ( curl -fsSL -4 --connect-timeout 2 --max-time 2 https://api.ipify.org 2>/dev/null > "$d/v4" ) &
  ( curl -fsSL -6 --connect-timeout 2 --max-time 2 https://api6.ipify.org 2>/dev/null > "$d/v6" ) &
  ( curl -fsSL --connect-timeout 2 --max-time 2 \
      'http://ip-api.com/json/?fields=status,country,regionName,city' 2>/dev/null > "$d/region" ) &
  wait 2>/dev/null || true
  SCRIPT_LATEST="$(cat "$d/script" 2>/dev/null || true)"
  PUB_IPV4="$(cat "$d/v4" 2>/dev/null || true)"
  PUB_IPV6="$(cat "$d/v6" 2>/dev/null || true)"
  if command -v jq >/dev/null 2>&1 && [[ -s "$d/region" ]]; then
    SERVER_REGION="$(jq -r 'select(.status=="success") | [.country,.regionName,.city] | map(select(. != "" and . != null)) | join(", ")' "$d/region" 2>/dev/null || true)"
  fi
  rm -rf "$d"
  [[ "$SCRIPT_LATEST" =~ ^[0-9][0-9A-Za-z.-]*$ ]] || SCRIPT_LATEST=""
  [[ "$PUB_IPV4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || PUB_IPV4=""
  [[ "$PUB_IPV6" == *:* ]] || PUB_IPV6=""
  # 至少查到一项才写缓存，无网时不把「未知」缓存 6 小时
  if [[ -n "$SCRIPT_LATEST$PUB_IPV4$SERVER_REGION" && -d "$SB_DIR" ]]; then
    echo "$now|$SCRIPT_LATEST|$PUB_IPV4|$PUB_IPV6|$SERVER_REGION" > "$INFO_CACHE" 2>/dev/null || true
  fi
  return 0
}

state_value() { # state_value KEY：只取单个字段，不 source 整个文件
  [[ -f "$SB_DIR/state.env" ]] || return 0
  awk -F= -v k="$1" '$1==k{sub(/^[^=]*=/,""); print; exit}' "$SB_DIR/state.env" 2>/dev/null || true
}

show_menu_info() {
  local line="~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"
  red "$line"
  if [[ -z "$SCRIPT_LATEST" ]]; then
    echo "当前脚本版本：${C_BBLUE}v$SCRIPT_VERSION${C_PLAIN}（最新版检查失败，菜单 7 可更新）"
  elif [[ "$SCRIPT_LATEST" == "$SCRIPT_VERSION" ]]; then
    echo "当前脚本版本：${C_BBLUE}v$SCRIPT_VERSION${C_PLAIN} (已是最新版)"
  else
    echo "当前脚本版本：${C_BBLUE}v$SCRIPT_VERSION${C_PLAIN}，检测到最新版：${C_YELLOW}v$SCRIPT_LATEST${C_PLAIN} (可选择7进行更新)"
  fi
  if [[ -n "$CORE_CURRENT" && -n "$CORE_LATEST" ]]; then
    if [[ "$CORE_LATEST" == "$CORE_CURRENT" ]]; then
      echo "当前 Sing-box 已安装正式版内核：${C_BBLUE}$CORE_CURRENT${C_PLAIN} (已是最新版)"
    else
      echo "当前 Sing-box 已安装正式版内核：${C_BBLUE}$CORE_CURRENT${C_PLAIN}"
      echo "检测到最新 Sing-box 正式版内核：${C_YELLOW}$CORE_LATEST${C_PLAIN} (可选择8进行更新)"
    fi
  elif [[ -n "$CORE_CURRENT" ]]; then
    echo "当前 Sing-box 已安装正式版内核：${C_BBLUE}$CORE_CURRENT${C_PLAIN}（最新版检查失败）"
  else
    echo "当前 Sing-box 内核：${C_RED}未安装${C_PLAIN}"
  fi
  red "$line"
  local os_name virt bbr
  os_name="$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' /etc/os-release 2>/dev/null | head -1)"
  virt="$(systemd-detect-virt 2>/dev/null || true)"; [[ -n "$virt" ]] || virt="未知"
  bbr="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"; [[ -n "$bbr" ]] || bbr="未知"
  echo "VPS状态如下："
  echo "系统:${C_BLUE}${os_name:-未知}${C_PLAIN}  内核:${C_BLUE}$(uname -r 2>/dev/null || echo 未知)${C_PLAIN}  处理器:${C_BLUE}$(uname -m 2>/dev/null || echo 未知)${C_PLAIN}  虚拟化:${C_BLUE}$virt${C_PLAIN}  BBR算法:${C_BLUE}$bbr${C_PLAIN}"
  echo "本地IPV4地址：${C_BLUE}${PUB_IPV4:-未知}${C_PLAIN}   本地IPV6地址：${C_BLUE}${PUB_IPV6:-无IPV6}${C_PLAIN}"
  echo "服务器地区：${C_BLUE}${SERVER_REGION:-未知}${C_PLAIN}"
  if [[ -f "$SB_DIR/config.json" ]]; then
    if systemctl is-active --quiet sing-box 2>/dev/null; then
      echo "Sing-box状态：${C_BLUE}运行中${C_PLAIN}"
    else
      echo "Sing-box状态：${C_YELLOW}未运行${C_PLAIN}"
    fi
  else
    echo "Sing-box状态：${C_RED}未安装${C_PLAIN}"
  fi
  red "$line"
  if [[ -f "$SB_DIR/config.json" && -f "$SB_DIR/state.env" ]]; then
    local rp hp sni cert_domain cert_form
    rp="$(state_value REALITY_PORT)"; hp="$(state_value HY2_PORT)"
    sni="$(state_value SNI)"; cert_domain="$(state_value CERT_DOMAIN)"
    if [[ -n "$cert_domain" ]]; then cert_form="Acme域名证书 ($cert_domain)"; else cert_form="自签证书"; fi
    echo "Sing-box节点关键信息、已分流域名情况如下："
    echo "🚀【 Vless-reality 】${C_YELLOW}端口:${rp:-未知}  Reality域名证书伪装地址：${sni:-未知}${C_PLAIN}"
    echo "🚀【  Hysteria-2   】${C_YELLOW}端口:${hp:-未知}  证书形式:$cert_form${C_PLAIN}"
    local warp_domains warp_count
    warp_domains=""
    if command -v jq >/dev/null 2>&1 && jq -e '.endpoints[]? | select(.tag=="warp-out")' "$SB_DIR/config.json" >/dev/null 2>&1; then
      warp_domains="$(jq -r '[.route.rules[]? | select(.outbound=="warp-out") | .domain_suffix[]?] | join(" ")' "$SB_DIR/config.json" 2>/dev/null || true)"
      warp_count="$(jq -r '[.route.rules[]? | select(.outbound=="warp-out") | .domain_suffix[]?] | length' "$SB_DIR/config.json" 2>/dev/null || echo 0)"
      echo "WARP分流状态：${C_BLUE}已开启${C_PLAIN}（流媒体/AI 域名走 WARP，其余直连）"
      echo "已分流域名 $warp_count 个：${warp_domains:-无}"
    else
      echo "WARP分流状态：${C_YELLOW}未开启${C_PLAIN}"
      echo "未设置域名分流"
    fi
  else
    echo "Sing-box节点关键信息：未安装，选择 1 一键安装"
    echo "未设置域名分流"
  fi
  red "$line"
  return 0
}

# ---- 原版式菜单功能（只保留安全子集）----

require_installed() {
  [[ -f "$SB_DIR/config.json" && -f "$SB_DIR/state.env" ]] \
    || { red "未安装，请先选择 1 安装"; return 1; }
}

# 3. 变更配置
do_change_config() {
  require_installed || return
  # shellcheck disable=SC1091
  source "$SB_DIR/state.env"
  echo "1：更换 Reality 伪装域名(SNI)"
  echo "2：更换 UUID 和 Hy2 密码"
  echo "3：开关 WARP 流媒体解锁分流（开=重新注册 WARP 账号）"
  echo "0：返回"
  local choice; read -r -p "请选择【0-3】：" choice
  local tmp; tmp="$(mktemp)"
  backup_state
  case "$choice" in
    1)
      local new_sni; ask "新 SNI" "$SNI" new_sni
      valid_sni "$new_sni" || { red "SNI 必须是带点的域名，未做改动"; rm -f "$tmp"; return 1; }
      jq --arg sni "$new_sni" '
        (.inbounds[] | select(.tag=="reality-in") | .tls.server_name) = $sni
        | (.inbounds[] | select(.tag=="reality-in") | .tls.reality.handshake.server) = $sni
      ' "$SB_DIR/config.json" > "$tmp"
      commit_config "$tmp"
      sed -i "s/^SNI=.*/SNI=$new_sni/" "$SB_DIR/state.env"
      ;;
    2)
      local new_uuid new_pass
      new_uuid="$("$SB_BIN" generate uuid)"
      new_pass="$(openssl rand -base64 18 | tr -d '/+=' | head -c 20)"
      jq --arg u "$new_uuid" --arg p "$new_pass" '
        (.inbounds[] | select(.tag=="reality-in") | .users[0].uuid) = $u
        | (.inbounds[] | select(.tag=="hy2-in") | .users[0].password) = $p
      ' "$SB_DIR/config.json" > "$tmp"
      commit_config "$tmp"
      sed -i "s/^UUID=.*/UUID=$new_uuid/; s/^HY2_PASS=.*/HY2_PASS=$new_pass/" "$SB_DIR/state.env"
      ;;
    3)
      if jq -e '.endpoints[]? | select(.tag=="warp-out")' "$SB_DIR/config.json" >/dev/null; then
        jq 'del(.endpoints) | del(.route.rules)' "$SB_DIR/config.json" > "$tmp"
        commit_config "$tmp"
        green "WARP 解锁分流已关闭"
      else
        rm -f "$tmp"
        add_warp_unlock
      fi
      ;;
    *) rm -f "$tmp"; return ;;
  esac
  chmod 600 "$SB_DIR/state.env"
  write_links
  if ! restart_and_show; then
    red "新配置启动失败，正在恢复旧配置..."
    restore_state; restart_and_show || true
    return 1
  fi
  green "新节点链接与复合链接："; show_links
}

# 4. 更改端口
do_change_ports() {
  require_installed || return
  # shellcheck disable=SC1091
  source "$SB_DIR/state.env"
  local rp hp
  ask "Reality 端口" "$REALITY_PORT" rp
  ask "Hysteria2 端口(UDP)" "$HY2_PORT" hp
  if ! valid_port "$rp" || ! valid_port "$hp"; then
    red "端口必须是 1-65535 的数字，未做改动"; return 1
  fi
  rp=$((10#$rp)); hp=$((10#$hp))
  # check 不测端口占用：改到被占端口（如 22）会把服务改死，先查
  if command -v ss >/dev/null; then
    if [[ "$rp" != "$REALITY_PORT" ]] && ss -tln 2>/dev/null | grep -qE "[:.]$rp[[:space:]]"; then
      red "TCP 端口 $rp 已被占用，未做改动"; return 1
    fi
    if [[ "$hp" != "$HY2_PORT" ]] && ss -uln 2>/dev/null | grep -qE "[:.]$hp[[:space:]]"; then
      red "UDP 端口 $hp 已被占用，未做改动"; return 1
    fi
  fi
  backup_state
  local tmp; tmp="$(mktemp)"
  jq --argjson rp "$rp" --argjson hp "$hp" '
    (.inbounds[] | select(.tag=="reality-in") | .listen_port) = $rp
    | (.inbounds[] | select(.tag=="hy2-in") | .listen_port) = $hp
  ' "$SB_DIR/config.json" > "$tmp"
  commit_config "$tmp"
  sed -i "s/^REALITY_PORT=.*/REALITY_PORT=$rp/; s/^HY2_PORT=.*/HY2_PORT=$hp/" "$SB_DIR/state.env"
  echo "$rp $hp" > "$SB_DIR/ports.txt"
  chmod 600 "$SB_DIR/state.env"
  setup_firewall
  write_links
  if ! restart_and_show; then
    red "新端口启动失败，正在恢复旧配置..."
    restore_state; restart_and_show || true
    return 1
  fi
  green "新节点链接与复合链接："; show_links
}

# 5. 查看解锁情况（本机出口 + WARP 是否开启）
do_unlock_check() {
  require_installed || return
  echo "本机出口 IP: $(curl -fsSL -4 --max-time 10 https://api.ipify.org || echo 未知)"
  if jq -e '.endpoints[]? | select(.tag=="warp-out")' "$SB_DIR/config.json" >/dev/null; then
    green "WARP 解锁分流：已开启（流媒体域名走 WARP）"
  else
    yellow "WARP 解锁分流：未开启（菜单 3-3 可开启）"
  fi
  echo "Netflix 检测（本机直连）: $(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://www.netflix.com/title/70143836 || echo 超时)（200=可看完整库 404=仅自制/不可用）"
}

# 7. 更新脚本（从自己的仓库拉最新版，覆盖本机固定位置那份；
# 管道运行和 st 运行都能更新，st 软链指向不变）
do_update_script() {
  mkdir -p "$(dirname "$SELF_INSTALL")"
  local tmp; tmp="$(mktemp)"
  if curl -fsSL --connect-timeout 5 --max-time 30 -o "$tmp" "${SCRIPT_URL}?t=$(date +%s)" \
     && bash -n "$tmp" && grep -q 'sing-box 精简加固版' "$tmp"; then
    install -m 0755 "$tmp" "$SELF_INSTALL"
    rm -f "$tmp"
    install_shortcut keep
    green "脚本已更新，退出后输入 st 重新打开就是新版"
  else
    rm -f "$tmp"; red "更新失败，未改动原脚本"; return 1
  fi
}

# 8. 更新内核到最新正式版（校验官方 digest）
do_update_core() {
  local meta tag digest url tmp
  meta="$(curl -fsSL --connect-timeout 5 --max-time 30 https://api.github.com/repos/SagerNet/sing-box/releases/latest)"
  tag="$(jq -r .tag_name <<<"$meta")"
  digest="$(jq -r --arg n "sing-box-${tag#v}-linux-${ARCH}.tar.gz" \
    '.assets[] | select(.name==$n) | .digest' <<<"$meta")"
  url="https://github.com/SagerNet/sing-box/releases/download/${tag}/sing-box-${tag#v}-linux-${ARCH}.tar.gz"
  green "最新正式版 $tag，下载中..."
  tmp="$(mktemp -d)"
  curl -fsSL --retry 3 -o "$tmp/sb.tar.gz" "$url"
  echo "${digest#sha256:}  $tmp/sb.tar.gz" | sha256sum -c - >/dev/null \
    || { red "SHA256 校验失败，已中止"; rm -rf "$tmp"; return 1; }
  tar xzf "$tmp/sb.tar.gz" -C "$tmp"
  # 先备份旧内核：新内核若和现有配置不兼容，校验不过就恢复，
  # 否则磁盘上留着起不来的新内核，下次重启服务直接挂
  [[ -f "$SB_BIN" ]] && cp -a "$SB_BIN" "$SB_BIN.bak"
  install -m 0755 "$tmp/sing-box-${tag#v}-linux-${ARCH}/sing-box" "$SB_BIN"
  rm -rf "$tmp"
  "$SB_BIN" version | head -1
  if [[ -f "$SB_DIR/config.json" ]] && ! "$SB_BIN" check -c "$SB_DIR/config.json"; then
    red "新内核校验现有配置失败，已恢复旧内核，未重启"
    [[ -f "$SB_BIN.bak" ]] && mv "$SB_BIN.bak" "$SB_BIN"
    return 1
  fi
  if [[ -f "$SB_DIR/config.json" ]]; then
    if ! restart_and_show; then
      red "新内核启动失败，已恢复旧内核"
      [[ -f "$SB_BIN.bak" ]] && mv "$SB_BIN.bak" "$SB_BIN"
      restart_and_show || true
      return 1
    fi
  fi
  rm -f "$SB_BIN.bak" "$UPDATE_CACHE"
  green "内核已更新到 $tag"
}

# 12. Acme 域名证书（Let's Encrypt，给 Hy2 用正式证书替代自签）
# 选 acme.sh 而不是 sing-box 自带 ACME：自带 ACME 的 TLS-ALPN 验证要占
# 443，会和 Reality 冲突，证书还存在内部数据目录不便管理；acme.sh 用
# HTTP-01 standalone（临时占 80），证书落成独立文件，cron 自动续期，
# 续期后自动重启 sing-box。acme.sh 固定版本 + SHA256 校验后才运行。
install_acmesh() {
  [[ -x /root/.acme.sh/acme.sh ]] && return 0
  green "安装 acme.sh v${ACME_VERSION}（校验 SHA256）..."
  command -v socat >/dev/null 2>&1 || {
    apt-get update -qq || yellow "apt-get update 有源报错，继续尝试安装 socat"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat >/dev/null \
      || { red "socat 安装失败，请检查 apt 源后重试"; return 1; }
  }
  local tmp; tmp="$(mktemp -d)"
  curl -fsSL --retry 3 -o "$tmp/acme.tar.gz" \
    "https://github.com/acmesh-official/acme.sh/archive/refs/tags/${ACME_VERSION}.tar.gz"
  echo "${ACME_SHA256}  $tmp/acme.tar.gz" | sha256sum -c - >/dev/null \
    || { red "acme.sh SHA256 校验失败，已中止"; rm -rf "$tmp"; return 1; }
  tar xzf "$tmp/acme.tar.gz" -C "$tmp"
  (cd "$tmp/acme.sh-${ACME_VERSION}" && ./acme.sh --install --home /root/.acme.sh >/dev/null)
  rm -rf "$tmp"
  [[ -x /root/.acme.sh/acme.sh ]] || { red "acme.sh 安装失败"; return 1; }
}

do_acme() {
  require_installed || return
  # shellcheck disable=SC1091
  source "$SB_DIR/state.env"
  if [[ -n "${CERT_DOMAIN:-}" ]]; then echo "当前 Hy2 证书：Acme 域名证书 ($CERT_DOMAIN)"; else echo "当前 Hy2 证书：自签证书"; fi
  echo "1：申请 Let's Encrypt 证书并切换 Hy2 使用（需域名已解析到本机、80 端口空闲）"
  echo "2：查看证书状态"
  echo "3：切回自签证书"
  echo "0：返回"
  local choice; read -r -p "请选择【0-3】：" choice
  case "$choice" in
    1)
      local domain email
      ask "域名（须已解析到本机公网 IP）" "${CERT_DOMAIN:-}" domain
      ask "邮箱（Let's Encrypt 通知用，可留空）" "" email
      valid_sni "$domain" || { red "域名格式不对，未做任何改动"; return 1; }
      # 先校验解析再申请：解析不对就明确报错退出，不动现有配置
      local pub_ip resolved
      pub_ip="$(curl -fsSL -4 --max-time 10 https://api.ipify.org || true)"
      resolved="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')"
      if [[ -z "$resolved" ]]; then
        red "域名 $domain 没有解析到任何 IPv4 地址。先在 DNS 里加 A 记录指向本机公网 IP ${pub_ip:-未知}，等生效后再来。未做任何改动"
        return 1
      fi
      if [[ -n "$pub_ip" && " $resolved " != *" $pub_ip "* ]]; then
        red "域名 $domain 解析到：$resolved，但本机公网 IP 是 $pub_ip，不一致，申请必失败。先改 DNS A 记录，未做任何改动"
        return 1
      fi
      green "解析校验通过：$domain -> $resolved"
      if command -v ss >/dev/null && ss -tln 2>/dev/null | grep -qE '[:.]80[[:space:]]'; then
        red "TCP 80 端口已被占用，HTTP-01 验证需要临时用 80。先停掉占用 80 的服务再申请，未做任何改动"
        return 1
      fi
      yellow "提醒：甲骨文安全组还要放行 TCP 80（申请和自动续期都要用）。"
      install_acmesh || return 1
      local acme=/root/.acme.sh/acme.sh
      [[ -n "$email" ]] && "$acme" --register-account -m "$email" --server letsencrypt >/dev/null 2>&1 || true
      green "申请证书中（standalone HTTP-01）..."
      if ! "$acme" --issue --standalone -d "$domain" --keylength ec-256 --server letsencrypt; then
        red "证书申请失败，现有节点配置未改动。常见原因：80 未在安全组放行、解析刚改还没生效"
        return 1
      fi
      # 证书装到 SB_DIR，续期时 acme.sh 自动重装并重启 sing-box
      if ! "$acme" --install-cert --ecc -d "$domain" \
          --key-file "$SB_DIR/acme.key" --fullchain-file "$SB_DIR/acme.crt" \
          --reloadcmd "systemctl restart sing-box"; then
        red "证书安装失败，现有节点配置未改动"; return 1
      fi
      chown "$SB_USER:$SB_USER" "$SB_DIR/acme.crt" "$SB_DIR/acme.key"
      chmod 600 "$SB_DIR/acme.crt" "$SB_DIR/acme.key"
      backup_state
      local tmp; tmp="$(mktemp)"
      jq --arg d "$domain" --arg crt "$SB_DIR/acme.crt" --arg key "$SB_DIR/acme.key" '
        (.inbounds[] | select(.tag=="hy2-in") | .tls.server_name) = $d
        | (.inbounds[] | select(.tag=="hy2-in") | .tls.certificate_path) = $crt
        | (.inbounds[] | select(.tag=="hy2-in") | .tls.key_path) = $key
      ' "$SB_DIR/config.json" > "$tmp"
      if ! commit_config "$tmp"; then
        red "切换证书后配置校验失败，已保留原配置"; return 1
      fi
      if grep -q '^CERT_DOMAIN=' "$SB_DIR/state.env"; then
        sed -i "s/^CERT_DOMAIN=.*/CERT_DOMAIN=$domain/" "$SB_DIR/state.env"
      else
        echo "CERT_DOMAIN=$domain" >> "$SB_DIR/state.env"
      fi
      chmod 600 "$SB_DIR/state.env"
      write_links
      if ! restart_and_show; then
        red "新证书启动失败，正在恢复旧配置..."
        restore_state; restart_and_show || true
        return 1
      fi
      green "已切换为 Acme 域名证书，自动续期已开启（acme.sh cron，续期后自动重启）"
      green "新节点链接与复合链接（Hy2 已改域名 SNI，重新导入客户端）："; show_links
      ;;
    2)
      if [[ -n "${CERT_DOMAIN:-}" && -f "$SB_DIR/acme.crt" ]]; then
        openssl x509 -in "$SB_DIR/acme.crt" -noout -subject -issuer -enddate
        [[ -x /root/.acme.sh/acme.sh ]] && /root/.acme.sh/acme.sh --list || true
      else
        yellow "当前是自签证书，没有 Acme 证书"
      fi
      ;;
    3)
      [[ -n "${CERT_DOMAIN:-}" ]] || { yellow "当前已经是自签证书"; return 0; }
      backup_state
      local tmp; tmp="$(mktemp)"
      jq --arg crt "$SB_DIR/hy2.crt" --arg key "$SB_DIR/hy2.key" '
        (.inbounds[] | select(.tag=="hy2-in") | .tls.certificate_path) = $crt
        | (.inbounds[] | select(.tag=="hy2-in") | .tls.key_path) = $key
        | (.inbounds[] | select(.tag=="hy2-in") | .tls) |= del(.server_name)
      ' "$SB_DIR/config.json" > "$tmp"
      commit_config "$tmp" || return 1
      sed -i '/^CERT_DOMAIN=/d' "$SB_DIR/state.env"
      chmod 600 "$SB_DIR/state.env"
      CERT_DOMAIN=""
      write_links
      if ! restart_and_show; then
        red "切回自签启动失败，正在恢复..."
        restore_state; restart_and_show || true
        return 1
      fi
      green "已切回自签证书，重新导入链接："; show_links
      ;;
    *) return 0 ;;
  esac
}

do_install() {
  install_deps
  download_singbox
  setup_user
  gen_config
  setup_service
  setup_firewall
  setup_bbr
  install_shortcut
  green "安装完成。查看链接: 菜单 9；复合链接: $SB_DIR/mihomo.yaml、$SB_DIR/subscription.txt"
}

do_uninstall() {
  systemctl disable --now sing-box 2>/dev/null || true
  rm -f /etc/systemd/system/sing-box.service "$SB_BIN"
  systemctl daemon-reload
  remove_shortcut
  local ans=""; read -r -p "删除配置目录 $SB_DIR（含节点凭据）? [y/N] " ans || true
  [[ "$ans" == [yY] ]] && rm -rf "$SB_DIR"
  green "已卸载（防火墙放行规则未动，需要的话手动删）"
}

do_status() {
  systemctl status sing-box --no-pager -l | head -15 || true
  [[ -f "$SB_DIR/ports.txt" ]] && echo "端口(Reality/Hy2): $(cat "$SB_DIR/ports.txt")"
}

# 菜单动作放子 shell 里跑：动作内部 set -e 该中止就中止，
# 但失败只回到菜单，不会把整个脚本带退出（比如未安装时选了 3）
run_menu_action() {
  # 注意不能写成 ( "$@" ) || ...：那样 bash 会在子 shell 里也关掉 set -e，
  # 动作中途失败还会继续往下跑。先关父 shell 的 set -e 拿到退出码，
  # 子 shell 里再显式打开，动作内部该中止就中止。
  local rc=0
  set +e
  ( set -e; trap 'red "出错位置: 第 $LINENO 行: $BASH_COMMAND"' ERR; "$@" )
  rc=$?
  set -e
  [[ $rc -ne 0 ]] && yellow "操作未完成"
  pause_return
  return 0
}

main_menu() {
  # 已装过但还没有 st 的老用户：打开菜单顺手补上快捷命令，不用重装节点
  if [[ -f "$SB_DIR/config.json" && ! -e "$ST_LINK_DIR/st" && ! -e "$ST_LINK_DIR/sbj" ]]; then
    install_shortcut
  fi
  while true; do
    check_core_update
    refresh_menu_info
    echo
    title "sing-box 精简加固版（Reality + Hysteria2）"
    subtitle "脚本快捷方式：st"
    red "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"
    if [[ -f "$SB_DIR/config.json" ]]; then
      systemctl is-active --quiet sing-box \
        && green "状态：运行中  端口(Reality/Hy2): $(cat "$SB_DIR/ports.txt" 2>/dev/null)" \
        || yellow "状态：未运行"
    else
      yellow "状态：未安装"
    fi
    green " 1. 一键安装 Sing-box"
    green " 2. 删除卸载 Sing-box"
    white "----------------------------------------------------------------------------------"
    green " 3. 变更配置 【SNI/UUID密码/WARP解锁开关】"
    green " 4. 更改端口"
    green " 5. 查看解锁情况"
    green " 6. 关闭/重启 Sing-box"
    green " 7. 更新脚本"
    green " 8. 更新 Sing-box 内核（最新正式版，校验哈希）"
    white "----------------------------------------------------------------------------------"
    green " 9. 查看节点链接与复合链接"
    green "10. 查看 Sing-box 运行日志"
    green "11. 开启 BBR+FQ 加速"
    green "12. Acme 域名证书 【Let's Encrypt 申请/续期/切回自签】"
    white "----------------------------------------------------------------------------------"
    green " 0. 退出脚本"
    show_menu_info
    local choice
    read -r -p "请输入数字【0-12】：" choice
    case "$choice" in
      1) run_menu_action do_install ;;
      2) run_menu_action do_uninstall ;;
      3) run_menu_action do_change_config ;;
      4) run_menu_action do_change_ports ;;
      5) run_menu_action do_unlock_check ;;
      6)
        echo "1：重启  2：关闭"
        local sub; read -r -p "请选择【1-2】：" sub
        if [[ "$sub" == "1" ]]; then run_menu_action restart_and_show
        elif [[ "$sub" == "2" ]]; then run_menu_action systemctl stop sing-box; fi
        ;;
      7) run_menu_action do_update_script ;;
      8) run_menu_action do_update_core ;;
      9) show_links || true; pause_return ;;
      10) journalctl -u sing-box -n 50 --no-pager || true; pause_return ;;
      11) run_menu_action setup_bbr ;;
      12) run_menu_action do_acme ;;
      0) exit 0 ;;
      *) red "无效选择" ;;
    esac
  done
}

case "${1:-menu}" in
  install)   do_install ;;
  uninstall) do_uninstall ;;
  status)    do_status ;;
  links)     show_links ;;
  restart)   restart_and_show ;;
  menu)      main_menu ;;
  *) echo "用法: $0 [install|uninstall|status|links|restart|menu]"; exit 1 ;;
esac
