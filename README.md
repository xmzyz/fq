# fq — 一键安装脚本

服务器上以 root 执行一行命令即可。`bash <(...)` 形式保证交互式提问能读到终端输入。

## Hysteria2（支持 Alpine/OpenRC、systemd、无 init 环境）

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/hy2-install.sh)
```

常用参数：

```sh
# 跳过询问指定端口
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/hy2-install.sh) --port 8443
# 查看当前配置和 hy2:// 链接
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/hy2-install.sh) --show
# 卸载
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/hy2-install.sh) --uninstall
```

## VLESS + Reality（Xray，无需域名/证书）

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/reality-oneclick.sh)
```

## VLESS + WebSocket + TLS（套 Cloudflare CDN）

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/vless-install.sh)
```

向导会问域名 / 端口 / 面板映射的外部端口 / WS 路径。装完按提示在 Cloudflare 里：
DNS 的 A 记录指向服务器 IP 并开小黄云，SSL/TLS 加密模式设为「完全(Full)」；
回源端口必须是 CF 支持的 443/2053/2083/2087/2096/8443。

想让 CF 回源到 VPS 不走 TLS（客户端连 CF 用 CF 自己的证书，VPS 只跑明文 WS）就加 `--no-tls`:
本机监听 80（或 8080/8880/2052/2082/2086/2095），CF 加密模式设为「灵活(Flexible)」，客户端链接不变。

```sh
# 非交互 / 明文回源
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/vless-install.sh) --domain v.example.com --no-tls
# 查看链接
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/vless-install.sh) --show
# 卸载
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/vless-install.sh) --uninstall
```

## AnyTLS（sing-box 二进制，零包管理依赖）

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/anytls-install.sh)
```

```sh
# 管理子命令
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/anytls-install.sh) info
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/anytls-install.sh) status
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/anytls-install.sh) restart
bash <(curl -fsSL https://raw.githubusercontent.com/xmzyz/fq/main/anytls-install.sh) uninstall
```

## 服务器连不上 GitHub 时

把 `raw.githubusercontent.com/xmzyz/fq/main` 换成 `cdn.jsdelivr.net/gh/xmzyz/fq@main`：

```sh
bash <(curl -fsSL https://cdn.jsdelivr.net/gh/xmzyz/fq@main/hy2-install.sh)
```

## 说明

- 证书/私钥（`*.crt` `*.key`）不入库，需要复用自己的证书时手动上传到 `/root` 或脚本运行目录，脚本会自动识别。
- 三个脚本都是自包含的，运行时不依赖本仓库其它文件。
