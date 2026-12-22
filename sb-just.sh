#!/usr/bin/env bash
# sb-just.sh — sing-box 精简加固安装脚本（自用）
# 参考 yonggekkk/sing-box-yg 的思路重写，针对其审计问题做加固：
#   - 固定 sing-box 版本并校验官方 SHA256，不拉远程脚本套娃
#   - 不拆防火墙，只放行需要的端口
#   - 不开订阅 HTTP 服务、不推 Telegram/GitLab、不下载闭源二进制
#   - 只装 VLESS-Reality + Hysteria2 两个协议
#   - 配置目录 700、配置文件 600，服务以非 root 用户运行
set -euo pipefail

SB_VERSION="1.14.10"
# 官方 release 资产 SHA256（github.com/SagerNet/sing-box v1.14.10）
declare -A SB_SHA256=(
  [amd64]="735c69efe07748af75f29ab5cb6c75b233980cc8591cb8439b037e2d1d1d00ef"
  [arm64]="93eb704158172adbc85b44670a3dc547db43efd4613a99400e84fdc079de7578"
)
SB_DIR="/etc/s-box"
SB_BIN="/usr/local/bin/sing-box"
SB_USER="sing-box"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }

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

install_deps() {
  apt-get update -qq
  apt-get install -y -qq curl tar openssl jq iptables xxd >/dev/null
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
  pub="$(awk '/pub:/{f=1} f' <<<"$keypair" | tr -d '[:space:]:' | xxd -r -p | base64 -w0)"
  resp="$(curl -fsSL --tlsv1.3 --connect-timeout 5 --max-time 10 \
    -X POST 'https://api.cloudflareclient.com/v0a2158/reg' \
    -H 'CF-Client-Version: a-7.21-0721' -H 'Content-Type: application/json' \
    -d "{\"key\":\"$pub\",\"tos\":\"$(date -u +'%Y-%m-%dT%H:%M:%S.000Z')\"}")" \
    || { red "WARP 注册失败，已中止（可重跑并选不开解锁）"; exit 1; }

  local v4 v6 peer_pub endpoint reserved
  v4="$(jq -r '.config.interface.addresses.v4' <<<"$resp")"
  v6="$(jq -r '.config.interface.addresses.v6' <<<"$resp")"
  peer_pub="$(jq -r '.config.peers[0].public_key' <<<"$resp")"
  endpoint="$(jq -r '.config.peers[0].endpoint.host' <<<"$resp")"
  reserved="$(jq -c '[.config.client_id | @base64d | explode[]]' <<<"$resp" 2>/dev/null || echo '[0,0,0]')"
  [[ "$v4" != "null" && "$peer_pub" != "null" ]] \
    || { red "WARP 注册返回异常，已中止"; exit 1; }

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
          "spotify.com","openai.com","chatgpt.com"
        ],
        "outbound": "warp-out"
      }]' "$SB_DIR/config.json" > "$tmp"
  mv "$tmp" "$SB_DIR/config.json"
  green "WARP 解锁分流已开启（Netflix/Disney+/Hulu/Max/Prime/Spotify/OpenAI 走 WARP，其余直连）"
}

gen_config() {
  local reality_port hy2_port sni uuid hy2_pass warp_unlock
  ask "Reality 端口" "443" reality_port
  ask "Hysteria2 端口(UDP)" "$((RANDOM % 20000 + 20000))" hy2_port
  ask "Reality 借用 SNI(选延迟低的大站)" "www.microsoft.com" sni
  ask "开启 WARP 流媒体解锁分流? (y/n)" "n" warp_unlock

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
    -subj "/CN=$sni" >/dev/null 2>&1
  local pin
  # pinSHA256 是整张证书的 SHA256 指纹（hex），不是公钥的 base64 pin
  pin="$(openssl x509 -in "$SB_DIR/hy2.crt" -noout -fingerprint -sha256 \
        | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f')"

  cat > "$SB_DIR/config.json" <<EOF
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
  [[ "$warp_unlock" == [yY] ]] && add_warp_unlock
  chown -R "$SB_USER:$SB_USER" "$SB_DIR"
  chmod 600 "$SB_DIR/config.json" "$SB_DIR/hy2.key"
  if ! "$SB_BIN" check -c "$SB_DIR/config.json"; then
    red "配置校验失败，已中止（服务未启动）"; exit 1
  fi
  green "配置校验通过"

  local ip; ip="$(curl -fsSL -4 --max-time 10 https://api.ipify.org || hostname -I | awk '{print $1}')"
  cat > "$SB_DIR/links.txt" <<EOF
VLESS-Reality:
vless://$uuid@$ip:$reality_port?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$sni&fp=chrome&pbk=$pub&sid=$short_id&type=tcp#reality-$(hostname)

Hysteria2:
hysteria2://$hy2_pass@$ip:$hy2_port?insecure=1&alpn=h3&sni=$sni&pinSHA256=$pin#hy2-$(hostname)
EOF
  chmod 600 "$SB_DIR/links.txt"
  echo "$reality_port $hy2_port" > "$SB_DIR/ports.txt"

  green "节点链接（保存在 $SB_DIR/links.txt，不要外发）："
  cat "$SB_DIR/links.txt"
}

setup_service() {
  cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box
After=network-online.target
Wants=network-online.target

[Service]
User=$SB_USER
ExecStart=$SB_BIN run -c $SB_DIR/config.json
Restart=on-failure
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=$SB_DIR

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now sing-box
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
    green "iptables 已放行 $reality_port/tcp、$hy2_port/udp（重启后需自行持久化，如装 iptables-persistent）"
  fi
  yellow "提醒：甲骨文云还要在控制台安全组/NSG 里放行同样端口，SSH 只留你自己的 IP 更好。"
}

setup_bbr() {
  if sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
    cat > /etc/sysctl.d/99-sb-just.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    sysctl --system >/dev/null 2>&1 || true
    green "BBR+fq 已开启"
  else
    yellow "当前内核不支持 BBR，跳过"
  fi
}

do_install() {
  install_deps
  download_singbox
  setup_user
  gen_config
  setup_service
  setup_firewall
  setup_bbr
  green "安装完成。查看链接: cat $SB_DIR/links.txt"
}

do_uninstall() {
  systemctl disable --now sing-box 2>/dev/null || true
  rm -f /etc/systemd/system/sing-box.service "$SB_BIN"
  systemctl daemon-reload
  read -r -p "删除配置目录 $SB_DIR（含节点凭据）? [y/N] " ans
  [[ "$ans" == [yY] ]] && rm -rf "$SB_DIR"
  green "已卸载（防火墙放行规则未动，需要的话手动删）"
}

do_status() {
  systemctl status sing-box --no-pager -l | head -15
  [[ -f "$SB_DIR/ports.txt" ]] && echo "端口(Reality/Hy2): $(cat "$SB_DIR/ports.txt")"
}

case "${1:-menu}" in
  install)   do_install ;;
  uninstall) do_uninstall ;;
  status)    do_status ;;
  links)     cat "$SB_DIR/links.txt" ;;
  restart)   systemctl restart sing-box && green "已重启" ;;
  *)
    echo "sb-just — sing-box 精简加固版"
    echo "用法: $0 [install|uninstall|status|links|restart]"
    read -r -p "选择: 1)安装 2)卸载 3)状态 4)看链接 5)重启: " choice
    case "$choice" in
      1) do_install ;; 2) do_uninstall ;; 3) do_status ;;
      4) cat "$SB_DIR/links.txt" ;; 5) systemctl restart sing-box ;;
      *) red "无效选择" ;;
    esac
    ;;
esac
