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
| 运行用户 | root | 非 root 系统用户 + systemd 沙箱 |
| 配置权限 | 默认权限 | 目录 700、配置/私钥/链接 600 |
| Hy2 证书 | 自签 + insecure 或 pin | 自签 + pinSHA256 固定 |

## 用法（Debian/Ubuntu，root）

```bash
bash sb-just.sh            # 原版式数字菜单（1安装 2卸载 3变更配置 4改端口 5解锁情况
                           #  6关闭/重启 7更新脚本 8更新内核 9节点链接 10日志 11 BBR）
bash sb-just.sh install    # 直接安装
bash sb-just.sh status     # 状态
bash sb-just.sh links      # 查看节点链接
bash sb-just.sh restart    # 重启
bash sb-just.sh uninstall  # 卸载
```

菜单只保留安全子集：原版的 Telegram 推送、GitLab/本地订阅、Argo、CDN 优选、Acme、WARP-plus 等不做。

安装时可改 Reality 端口（默认 443）、Hy2 端口（默认随机）、Reality 借用 SNI（默认 www.microsoft.com，建议实测选延迟低的大站），并可选开启 WARP 流媒体解锁分流（默认关；开启后 Netflix/Disney+/Hulu/Max/Prime Video/Spotify/OpenAI 域名走 WARP 出口，其余直连；WARP 账号由脚本调 Cloudflare 接口现场注册，注册失败直接报错，不套用共用密钥）。

## 注意

- 甲骨文云等云厂商还要在控制台安全组/NSG 放行对应端口（Reality TCP、Hy2 UDP）；SSH 建议只放行自己的 IP 并用密钥登录。
- 节点链接在 `/etc/s-box/links.txt`，不要外发、不要喂给订阅转换服务。
- 升级 sing-box：改脚本里 `SB_VERSION` 和 `SB_SHA256`（从官方 release 的资产 digest 取），重新运行 install 会覆盖二进制并重新生成配置（节点凭据会变）；只想换二进制就手动替换 `/usr/local/bin/sing-box` 后 restart。
- BBR 用系统 sysctl 开启，内核不支持会自动跳过。
