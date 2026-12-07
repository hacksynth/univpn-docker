# UniVPN Docker (CLI 轻量版 + SOCKS5/HTTP 代理)

基于联软 UniVPN 官方 Linux 客户端（默认版本 `10781.21.0.0831`，构建时自动下载）打造的轻量级 Docker 容器方案：
- **纯 CLI 运行**：多阶段构建只提取核心二进制 `UniVPNCS` 与国密库，剔除 Qt5/GUI/字体/PDF 等冗余组件，无需 X11/VNC。
- **零侵入宿主机**：内置 `microsocks`（SOCKS5）与 `tinyproxy`（HTTP/HTTPS CONNECT），宿主机按需走代理访问内网，不污染宿主机全局路由与 DNS。
- **最小权限**：仅需 `NET_ADMIN` 权限与 `/dev/net/tun` 设备，无需 `--privileged`。
- **自动重连与健康检查**：断线自动重连，Docker `HEALTHCHECK` 实时检测 `UniVPNCS`、VPN 虚拟网卡与代理进程状态。

> **适用范围说明**：纯 CLI 模式支持 SSL VPN 的常规账密认证、证书认证、国密 GmSSL 以及交互式 L2TP/IPSec。若企业网关强制要求**图形验证码、短信/动态口令弹窗、扫码 SSO 或终端 ID 校验**，则需要改用 GUI (noVNC) 方案。

---

## 目录结构

```text
.
├── Dockerfile
├── docker-compose.yml
├── .env.example
├── .gitignore
├── .dockerignore
├── scripts/
│   ├── entrypoint.sh                     # 容器入口：启动代理 + 守护 UniVPNCS
│   ├── connect.exp                       # Expect 自动登录脚本
│   └── healthcheck.sh                    # 健康检查脚本
├── certs/                                # （可选）挂载到容器内证书目录
└── data/                                 # 持久化配置与运行日志
```

> 构建时若项目根目录已放置本地 `univpn-linux-*.zip`，`Dockerfile` 会优先复用本地文件；否则自动从 `UNIVPN_URL` 下载。

---

## 快速开始

### 1. 准备配置文件

```bash
cp .env.example .env
# 编辑 .env，填写 VPN_SERVER、VPN_PORT、VPN_USER、VPN_PASS
```

### 2. 拉取镜像并启动（或本地构建）

```bash
# 直接使用 GitHub Actions 构建好的镜像
docker compose pull
docker compose up -d

# 或在本地自行构建
# docker compose up -d --build
```

### 3. 查看连接日志与健康状态

```bash
docker compose logs -f univpn
docker compose ps
```

当日志出现 `[univpn] VPN connected successfully.` 且容器状态变为 `healthy` 时即连接成功。

---

## 使用代理访问内网

默认代理仅绑定在宿主机 `127.0.0.1`：
- **SOCKS5**：`socks5h://127.0.0.1:1080`（推荐用 `socks5h://` 让 DNS 也在容器内通过 VPN 解析）
- **HTTP/HTTPS**：`http://127.0.0.1:8888`

### 常见用法示例

```bash
# curl 测试内网地址（注意使用 socks5h 让内网域名在容器内解析）
curl -x socks5h://127.0.0.1:1080 http://intranet.company.local
curl -x http://127.0.0.1:8888 http://intranet.company.local

# 临时在当前终端走代理
export http_proxy=http://127.0.0.1:8888
export https_proxy=http://127.0.0.1:8888
export all_proxy=socks5h://127.0.0.1:1080

# SSH 跳板通过 SOCKS5 访问内网服务器
ssh -o ProxyCommand="nc -X 5 -x 127.0.0.1:1080 %h %p" user@10.x.x.x

# Git 仅针对内网域名走代理
git config --global http.http://git.company.local.proxy http://127.0.0.1:8888
```

如需开启代理账号密码或允许局域网其他机器访问，在 `.env` 中配置 `PROXY_USER`、`PROXY_PASS`，并将 `SOCKS5_BIND`/`HTTP_BIND` 改为 `0.0.0.0:1080` / `0.0.0.0:8888`。

---

## 进阶用法

### 1. 交互式模式（手动调试 / 配置 L2TP+IPSec）

若想手动操作 `UniVPNCS` 菜单（例如配置 L2TP/IPSec 或排查认证提示）：

```bash
docker compose run --rm -it -e VPN_INTERACTIVE=1 --service-ports univpn
```

通过交互菜单保存的配置会持久化到 `./data/config`。之后清空 `.env` 中的 `VPN_SERVER`，仅保留 `VPN_USER`/`VPN_PASS`（若需要）即可直接复用已保存的第一个配置（可通过 `VPN_PROFILE_INDEX` 指定序号，默认 `3`）。

### 2. 客户端证书 / 国密 GmSSL

将 `.p12`/`.pfx` 或 SM2 证书放入 `./certs/` 目录（挂载到容器内 `/usr/local/UniVPN/certificate`），然后在 `.env` 中启用：

```dotenv
# 常规证书认证
VPN_CERT_ENABLE=1
VPN_CERT_INDEX=1
VPN_CERT_PASS=your_cert_password

# 国密 GmSSL（如需要）
VPN_GMSSL_ENABLE=1
VPN_GMSSL_SIGN_CERT=/usr/local/UniVPN/certificate/sign.cer
VPN_GMSSL_ENC_CERT=/usr/local/UniVPN/certificate/enc.cer
```

---

## GitHub Actions 自动构建

仓库已配置 [.github/workflows/docker.yml](.github/workflows/docker.yml)：
- 推送到 `main` 分支或打 `v*` 标签时，自动在 `ubuntu-latest` 上构建 `linux/amd64` 镜像、执行二进制与脚本冒烟测试，并发布到 GitHub Container Registry：`ghcr.io/hacksynth/univpn-docker:latest`。
- 支持在 GitHub Actions 页面通过 `workflow_dispatch` 手动触发，并可自定义 `univpn_url` 参数以构建其他版本的官方安装包。

---

## 常见问题排查

1. **连接后代理连不上 / 断连**
   - 检查 `.env` 中的 `DOCKER_SUBNET`（默认 `172.30.250.0/24`）是否与公司内网路由网段冲突，如有冲突更换为其他私网网段并重建容器。
2. **UDP 隧道建立失败（`Failed to establish the UDP tunnel`）**
   - 在 `.env` 中将 `VPN_TUNNEL_MODE=1`（强制使用 TCP 可靠传输）。
3. **启动提示 `Terminal ID authentication requires the UI` 或 `The dynamic token code is required`**
   - 说明企业网关启用了纯 CLI 不支持的二次校验或终端 ID 绑定，需要切换到 GUI (noVNC) 方案。
4. **查看 UniVPN 底层详细日志**
   - 宿主机直接查看 `./data/log/` 目录下的日志文件。
