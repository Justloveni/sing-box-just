# sing-box-just

自用 sing-box 精简加固安装脚本。参考 [yonggekkk/sing-box-yg](https://github.com/yonggekkk/sing-box-yg) 的思路重写，针对其审计发现的问题做加固。

## 和原版的区别

| 项目 | sing-box-yg 原版 | 本脚本 |
|---|---|---|
| 远程脚本 | 菜单调用 acme/CFwarp/BBR 三个第三方脚本直接运行 | 无，只下载 sing-box 官方二进制 |
| 完整性校验 | 不验哈希，WARP 优选下载闭源二进制且 `--insecure` | 固定版本 v1.14.10 + 官方 SHA256 校验 |
| 防火墙 | 停 firewalld/ufw、清空 iptables 全部放行 | 只放行节点端口，不动已有规则 |
| 订阅服务 | busybox httpd 明文 HTTP，路径密码=节点 UUID | 无订阅服务，链接存本地 600 权限文件 |
| 凭据外发 | 可推 Telegram、GitLab 链接含 private_token | 无 |
| 协议 | Reality/VMess/Hy2/TUIC/AnyTLS/Argo/WARP 全家桶 | 只装 VLESS-Reality + Hysteria2 |
| 运行用户 | root | root（试过非 root+沙箱，进程无法外拨导致节点全挂，已改回） |
| 配置权限 | 默认权限 | 目录 700、配置/私钥/链接 600 |
| Hy2 证书 | 自签 + insecure 或 pin | 自签 + pinSHA256 固定 |

## 用法（Debian/Ubuntu，root）

```bash
bash just-sing-box.sh            # 原版式数字菜单（1安装 2卸载 3变更配置 4改端口 5解锁情况
                           #  6关闭/重启 7更新脚本 8更新内核 9节点/复合链接 10日志 11 BBR 12 Acme证书）
bash just-sing-box.sh install    # 直接安装
bash just-sing-box.sh status     # 状态
bash just-sing-box.sh links      # 查看节点链接
bash just-sing-box.sh restart    # 重启
bash just-sing-box.sh uninstall  # 卸载
st                         # 安装后任意目录输入 st 打开菜单（st 被占用时自动用 sbj）
```

安装时脚本会落到本机 `/usr/local/lib/just-sing-box/just-sing-box.sh` 并建 `st` 快捷命令（`st` 已被其他程序占用则用 `sbj`，不覆盖已有命令）；已装过的机器打开新版菜单会自动补上，不用重装节点。菜单 7 更新脚本更新的就是这份，管道运行也能更新。卸载会一并清掉 `st` 和这份脚本。

打开菜单时会自动查 sing-box 最新正式版（2 秒超时、失败静默、结果缓存 6 小时），有新版会在状态行提示，选菜单 8 更新（校验官方 digest，失败自动恢复旧内核）。

菜单下方有仿原版的信息区：脚本版本/是否最新（菜单 7 更新）、内核当前版/最新正式版、VPS 状态（系统/内核/处理器/虚拟化/BBR/公网 IPv4/IPv6/地区）、sing-box 运行状态、节点关键信息（Reality 端口+SNI、Hy2 端口+证书形式，不显示凭据）、WARP 分流状态与已分流域名。地区/IP/脚本版本查询并行跑、2 秒超时、失败显示未知、结果缓存 6 小时，打开菜单不卡。

菜单只保留安全子集：原版的 Telegram 推送、GitLab/本地 HTTP 订阅、Argo、CDN 优选、WARP-plus 等不做（Acme 已以加固方式加入，见下）。菜单里改配置/改端口/开关 WARP 时，新配置先校验通过才替换旧配置（校验失败保留旧配置），并恢复配置文件属主；更新内核时先备份旧内核，新内核校验现有配置失败会自动恢复；菜单里某个操作失败只返回菜单，不会退出脚本。

安装时可改 Reality 端口（默认 443）、Hy2 端口（默认随机）、Reality 借用 SNI（默认 www.microsoft.com，建议实测选延迟低的大站），并可选开启 WARP 流媒体解锁分流（默认关；开启后 Netflix/Disney+/Hulu/Max/Prime Video/Spotify/OpenAI 域名走 WARP 出口，其余直连；WARP 账号由脚本调 Cloudflare 接口现场注册，注册失败直接报错，不套用共用密钥）。

## 注意

- 甲骨文云等云厂商还要在控制台安全组/NSG 放行对应端口（Reality TCP、Hy2 UDP）；SSH 建议只放行自己的 IP 并用密钥登录。
- 节点链接与复合链接在 `/etc/s-box/`（links.txt / mihomo.yaml / subscription.txt），不要外发、不要喂给订阅转换服务。
- 升级 sing-box：改脚本里 `SB_VERSION` 和 `SB_SHA256`（从官方 release 的资产 digest 取），重新运行 install 会覆盖二进制并重新生成配置（节点凭据会变）；只想换二进制就手动替换 `/usr/local/bin/sing-box` 后 restart。
- BBR 用系统 sysctl 开启，内核不支持会自动跳过。

## 复合链接（菜单 9 查看）

安装/改配置/改端口后自动生成到 `/etc/s-box/`（权限 600，含凭据不要外发）：

| 文件 | 用途 |
|---|---|
| `links.txt` | 两条单链接 vless:// / hysteria2:// |
| `mihomo.yaml` | Mihomo/Clash 完整配置（两节点+自动选择/手动选择组+国内直连其余代理） |
| `subscription.txt` | 通用订阅内容（两条链接 base64 编码） |

不开 HTTP 订阅服务。需要订阅 URL 自己把 `subscription.txt` 放到可信 HTTPS 托管处，不要明文 HTTP、不要喂第三方订阅转换。

导入方法：
- **Clash Mi**：把 `mihomo.yaml` 传到手机，Clash Mi 里从文件导入配置，选「自动选择」或「手动选择」。
- **Surge**：用 `subscription.txt` 的 base64 内容按外部订阅/节点导入（或逐条粘贴 links.txt 的链接）；Surge 对 Reality/Hy2 支持以其版本为准。
- **SFA（sing-box 客户端）**：逐条导入 links.txt 链接，或把 subscription.txt 内容作为订阅导入。

## Acme 域名证书（菜单 12）

给 Hysteria2 用 Let's Encrypt 正式证书替代自签。选 acme.sh（固定版本+SHA256 校验）而不是 sing-box 自带 ACME：自带 ACME 的 TLS-ALPN 验证要占 443，会和 Reality 冲突；acme.sh 用 HTTP-01 standalone 临时占 80，证书落成独立文件 `/etc/s-box/acme.crt`、`/etc/s-box/acme.key`（600），cron 自动续期、续期后自动重启 sing-box。

前提：域名 A 记录已解析到本机公网 IP（脚本申请前先校验解析，不对直接报错退出、不动配置），TCP 80 空闲且云安全组放行 80。申请成功后 Hy2 链接自动改域名 SNI、正式校验，重新导入客户端即可；菜单 12-3 可切回自签。

## BBR 加速（菜单 11，安装时自动开）

写 `/etc/sysctl.d/99-just-sing-box.conf` 开 `fq + bbr` 并设开机加载 tcp_bbr 模块；内核不支持时自动跳过不报错。

## 与原版功能对照

已有：安装/卸载、变更配置（SNI/UUID密码/WARP开关）、改端口、解锁情况、重启、更新脚本、更新内核（打开菜单自动提示新版）、节点链接+复合链接、日志、BBR+FQ、Acme 域名证书、WARP 流媒体分流、`st` 快捷命令。
没做：Argo 隧道、Telegram 推送、GitLab/本地 HTTP 订阅、CDN 优选、WARP-plus、多协议全家桶——都是审计里确认的高风险或与精简定位冲突的功能，需要时单独评估再加。
