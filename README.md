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
