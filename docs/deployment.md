# RepFlow 服务端部署文档

本文档面向 RepFlow v1.0 服务端系统，说明系统部署架构、环境要求、本地构建与检查、服务器首次部署、配置项说明、HTTPS 证书续期、自动部署与回退、数据库迁移与备份恢复以及常见故障排查。架构选型及维护权衡另见 [ADR 0002](adr/0002-backend-deployment.md)。

---

## 1. 系统组成

RepFlow 服务端运行在单台 Linux 主机的 Rootless Docker Compose 环境中，对外仅暴露由 `nginx` 承载的两个端口：HTTP `80`（仅用于 ACME HTTP-01 证书验证）与 HTTPS `8080`（承载客户端 API、Web 看板静态文件、只读在线 API 文档及脱敏健康与状态端点）。应用容器 `api` 与数据库容器 `db` 均不向宿主机映射端口。

```mermaid
flowchart TB
    subgraph External["外部访问与运维"]
        Client["iOS 客户端 / 本地 MCP"]
        Browser["浏览器（Web 训练看板 / 在线 API 文档）"]
        ACME["Let's Encrypt ACME HTTP-01"]
        GHA["GitHub Actions（CI 发布 / 外部 HTTPS 监测）"]
    end

    subgraph Host["生产主机（Rootless Docker + systemd --user）"]
        subgraph FrontendNet["Docker 网络：frontend"]
            Nginx["nginx（1.30.6）\n宿主 80 -> 容器 80（ACME）\n宿主 8080 -> 容器 443（HTTPS）"]
            Certbot["certbot（5.9.0，tls-tools profile）\n按需运行，不挂载 Docker Socket"]
        end

        subgraph BackendNet["Docker 内部网络：backend（internal: true）"]
            API["api（FastAPI / Python 3.14.9）\n监听 8000，非 root 运行（UID 10001）"]
            DB["db（PostgreSQL 18.6）\n持久卷：postgres_data"]
        end

        subgraph HostState["宿主机仓库外持久化目录"]
            WebDir["WEB_DIST_DIR\n（Web 看板静态产物，只读挂载至 /var/www/web）"]
            TLSState["TLS_STATE_DIR\n（证书、webroot、状态文件，权限 700）"]
            AutoState["$HOME/.local/state/repflow/auto-deploy/\n（版本状态、数据库备份、运行指标，权限 700）"]
        end

        Timers["systemd 用户级定时器\nrepflow-cert-renew.timer（每日两次）\nrepflow-auto-deploy.timer（每 30 秒唤醒）"]
    end

    Client -->|"HTTPS :8080"| Nginx
    Browser -->|"同源 HTTPS :8080"| Nginx
    ACME -->|"HTTP :80 /.well-known/acme-challenge/"| Nginx
    GHA -->|"HTTPS :8080 健康与部署状态校验"| Nginx

    Nginx -->|"反向代理 /api/v1/*、/health、/docs*"| API
    Nginx -.->|"只读挂载"| WebDir
    Nginx -.->|"只读挂载证书与状态"| TLSState
    API -->|"TCP 5432"| DB
    Certbot -.->|"读写证书与 webroot"| TLSState
    Timers -.->|"触发 tls.py / auto_deploy.py"| TLSState
    Timers -.->|"触发备份与切换"| AutoState
```

### 1.1 容器与静态组件职责

| 组件 | 镜像 / 产物来源 | 网络与暴露边界 | 核心职责 |
| --- | --- | --- | --- |
| `nginx` | 官方 `nginx:1.30.6-trixie`（固定摘要）或 GHCR 备用镜像 | 加入 `frontend` 网络；对外发布 `80` 与 `8080`（容器 `443`） | TLS 1.2/1.3 终止、白名单 API 反向代理、Web 看板静态托管、ACME HTTP-01 验证、脱敏状态文件暴露 |
| `api` | 私有 GHCR 镜像 `ghcr.io/team-party-a/repflow-api`（固定摘要） | 加入 `frontend` 与 `backend` 网络；不发布宿主端口 | FastAPI 业务服务（账号、训练、模板、饮食识别）、健康检查 `/health`、只读在线文档 `/docs` |
| `db` | 官方 `postgres:18.6-trixie`（固定摘要）或 GHCR 备用镜像 | 仅加入 `backend` 内部网络（`internal: true`）；不发布宿主端口 | PostgreSQL 18 数据持久化，数据卷 `postgres_data` 挂载至 `/var/lib/postgresql` |
| `certbot` | 官方 `certbot/certbot:v5.9.0`（固定摘要）或 GHCR 备用镜像 | 隶属 `tls-tools` profile，仅在签发与续期时临时运行 | 通过 webroot HTTP-01 向 Let's Encrypt 申请并续期 `shortlived` IP 证书，不挂载 Docker Socket |
| Web 看板静态产物 | `web/` 目录通过 `npm run build` 构建生成的 `dist/` | 只读挂载至 `nginx` 的 `/var/www/web`（未配置 `WEB_DIST_DIR` 时回落到 `deploy/web-placeholder`） | 与后端 API 同源托管，无需额外 CORS 配置或开放额外端口 |

### 1.2 HTTPS 入口路由与访问边界

生产环境的 `deploy/nginx.tls.conf` 采用显式白名单转发与静态回落策略：

| 入口与路径 | 处理方式与缓存策略 |
| --- | --- |
| HTTP `80` `/.well-known/acme-challenge/*` | 直接从 `/var/www/acme` 提供 ACME HTTP-01 验证文件；HTTP `80` 的其余路径（含 `/`）一律返回 `404` |
| HTTPS `8080` `/health` | 转发至 `api:8000`（连接超时 3 秒、读取超时 5 秒）；正常返回 `200 {"status":"ok"}`，数据库异常或超时返回 `503 {"status":"unavailable"}` |
| HTTPS `8080` `/api/v1/auth/(login\|register)` | 转发至 `api:8000` 并覆写 `X-Real-IP` 为真实来源 IP；按来源 IP 施加请求频率限制（登录 `20r/m`、`burst=20`，注册 `6r/m`、`burst=10`），超限由 `nginx` 直接返回 `429`、`Retry-After` 与 `RATE_LIMITED` 错误体（应用层同时保留滑窗兜底限流） |
| HTTPS `8080` `/api/v1/auth/(logout\|password)`、`/api/v1/workouts*`、`/api/v1/templates*` | 转发至 `api:8000`（连接超时 3 秒、读取超时 15 秒），按接口契约鉴权 |
| HTTPS `8080` `/api/v1/nutrition/*` | 转发至 `api:8000`，限制请求体上限 `4 MiB`（`client_max_body_size 4m`、`proxy_request_buffering off`），超限时由 `nginx` 返回 `413` 与 `IMAGE_TOO_LARGE` 错误体 |
| HTTPS `8080` `/docs` 及 `/docs/(openapi\|nutrition\|templates).yaml` 等静态资源 | 转发至 `api:8000`，提供关闭“试调用”的只读 Swagger UI（5.35.0）与仓库 OpenAPI 契约原文，无需登录 |
| HTTPS `8080` `/.well-known/repflow-tls-status` 与 `/.well-known/repflow-deploy/<run>-<attempt>.json` | 直接读取 `/var/www/tls-status/` 下的脱敏 JSON（`Cache-Control: no-store`），仅包含校验结果、时间戳、提交号、镜像摘要与部署阶段 |
| 未列入白名单的 `/api`、`/api/*`、`/docs/*`、`/.well-known/*`、`/openapi.json` | 显式返回 `404`，不回落至前端 SPA 页面 |
| HTTPS `8080` `/assets/*` | 直接映射 `/var/www/web/assets/*`，命中时返回长期不可变缓存（`public, max-age=31536000, immutable`），缺失时返回 `404` |
| HTTPS `8080` `/index.html` 与其余路径 `/` | 通过 `try_files $uri $uri/ /index.html` 支持前端 SPA 路由，返回 `Cache-Control: no-cache` 与 `X-Content-Type-Options: nosniff`，`/index.html` 附加同源 CSP 策略 |

---

## 2. 环境要求

### 2.1 本地构建与检查环境

其他开发者或评审人员在本地重建后端镜像并执行完整检查时，需准备以下环境：

| 工具 | 版本与要求 | 用途 |
| --- | --- | --- |
| Docker Engine 与 Docker Compose 插件 | 支持 Compose v2（`docker compose`）与 Buildx `--build-context` | 构建后端 `test`/`runtime` 镜像，运行临时 Compose 检查栈 |
| Python | 3.12 及以上（CI 与服务端基线为 3.14） | 运行 `deploy/` 单元测试、`check_https_stack.py` 及镜像来源校验 |
| `curl`、`openssl`、POSIX `sh` | 操作系统标准版本 | `deploy/check.sh` 探活与 `check_https_stack.py` 本地测试证书生成 |
| `uv`（仅本地裸机跑后端测试时需要） | 固定 `0.13.5`（如本机为其他版本，可用 `uv tool run --from uv==0.13.5 uv ...` 隔离运行） | 容器内构建与检查已内置 `uv 0.13.5`，执行 `deploy/check.sh` 时无需在宿主机额外安装 |
| Node.js（仅构建 Web 看板时需要） | 22.18+ 或 24+ | 在 `web/` 目录下执行 `npm ci && npm run build` 生成静态产物 |

### 2.2 生产服务器环境

| 项目 | 要求说明 |
| --- | --- |
| 操作系统与架构 | Ubuntu 26.04 `amd64`（`deploy/install-rootless-docker.sh` 显式校验该发行版与架构） |
| 容器运行时 | Rootless Docker（脚本固定版本：Docker CE `29.9.2`、Compose 插件 `5.6.1`、Buildx 插件 `0.38.1`、`containerd.io 2.4.2-3`），屏蔽系统级 `docker.service`/`docker.socket`/`containerd.service`，启用用户级服务与 `loginctl linger` |
| 低端口绑定能力 | 为 `/usr/bin/rootlesskit` 授予 `cap_net_bind_service=ep`，使 Rootless 容器可监听宿主机 `80` 端口（不修改全局 `ip_unprivileged_port_start`） |
| 网络与云安全组 | 具备公网 IPv4 地址；入站放行 TCP `80`（ACME HTTP-01 验证）与 TCP `8080`（生产 HTTPS 入口）；出站可访问 Let's Encrypt ACME 目录与 GitHub / GHCR（若 Docker Hub 不可达，可启用 GHCR 备用镜像组合） |
| 宿主机工具 | `git`、`python3`、`openssl`、`curl`、`rsync`、`systemd`（支持用户级单元） |

---

## 3. 本地构建与检查

在仓库根目录执行以下命令即可从零构建后端测试与运行镜像，并运行完整的部署检查与部署脚本单元测试。整个过程使用独立临时 Compose 项目与隔离测试卷，不读取、也不影响任何现有 `deploy/.env` 配置或生产数据，结束时自动清理临时容器、网络与数据卷。

```sh
set -eu
docker build --build-context api_contract=docs/api --target test -t repflow-tests:local backend
docker build --build-context api_contract=docs/api --target runtime -t repflow-api:local backend
API_IMAGE=repflow-api:local TEST_IMAGE=repflow-tests:local sh deploy/check.sh
python3 -m unittest discover -s deploy -p 'test_*.py' -v
```

### 3.1 检查内容说明

1. **后端镜像构建**：`backend/Dockerfile` 通过 `--build-context api_contract=docs/api` 将 `openapi.yaml`、`nutrition.yaml`、`templates.yaml` 与经 SHA-256 校验的 Swagger UI 5.35.0 资源打入镜像，并以非 root 用户 `10001:10001` 运行 `uvicorn`。
2. **`deploy/check.sh` 集成检查**：
   - 使用 `--env-file /dev/null` 与临时项目名 `repflow-check-$$` 启动 `db`、`api`、`nginx`，校验 `compose config --quiet`、`nginx -t` 及 `/health` 返回 `200 {"status":"ok"}`。
   - 仅修改临时 `nginx.conf` 副本，依次验证：非法候选配置被 `nginx -t` 拦截且不中断原容器、合法候选配置重建后新响应头生效、回退配置重建后响应头消失。
   - 在临时 `backend` 网络中启动测试镜像，运行 `ruff format --check .`、`ruff check .` 与 `pytest --cov=app --cov-report=term-missing`（连接真实临时 PostgreSQL 实例）。
   - 验证数据库故障恢复：`stop db` 后 `/health` 返回 `503 {"status":"unavailable"}`，重启后恢复 `200`；`pause db` 冻结已有连接时在代理超时窗口内稳定返回 `503` 而非 `504`，解除暂停后恢复 `200`。
   - 验证容器重建换址后的 DNS 刷新：重建 `api` 并占用原 IP 后，`nginx` 仍可通过 Docker 内置 DNS（`resolver 127.0.0.11 valid=5s`）正常转发。
   - 验证数据库持久卷保留：执行 `compose down && compose up -d` 后，比对 PostgreSQL `system_identifier` 保持不变。
   - 自动调用 `deploy/check_https_stack.py`：使用本地一次性测试 CA 与证书（不访问公网 ACME），验证 HTTP `80` 仅服务 ACME 路径、HTTPS 证书链与 IP 校验、证书热更新重载、无效配置拒绝、`/docs` 契约原文一致性、Web 占位页与 SPA 路由回落、白名单外路径 `404`，以及饮食接口回归检查。
3. **`deploy/` 单元测试**：覆盖 TLS 状态机、证书探针、镜像缓存校验、GHCR 私有可见性守卫、GitHub 轮询预算与 ETag、自动部署切换与回退逻辑及发布耗时指标统计。

### 3.2 可选：本地验证 Compose 语法与 Web 看板构建

如需单独核对官方／GHCR Compose 模板语法与镜像来源摘要，或在本地构建 Web 看板静态文件，可在仓库根目录分别执行：

```sh
# 核对主 Compose 中的固定官方镜像摘要与架构（默认模式不发布、不读取 GHCR 凭据）
python3 deploy/mirror_images.py

# 使用占位值离线检查官方与 GHCR 备用组合的 Compose 语法
API_IMAGE=repflow-api:local POSTGRES_PASSWORD=local-check-only \
  NGINX_IMAGE=ghcr.io/team-party-a/repflow-nginx@sha256:0000000000000000000000000000000000000000000000000000000000000000 \
  POSTGRES_IMAGE=ghcr.io/team-party-a/repflow-postgres@sha256:0000000000000000000000000000000000000000000000000000000000000000 \
  docker compose --env-file /dev/null -f deploy/compose.yaml -f deploy/compose.ghcr.yaml config --quiet

# 构建 Web 看板静态产物（输出至 web/dist/）
cd web && npm ci && npm run build
```

---

## 4. 首次部署到服务器

以下操作均以具备 `sudo` 权限的普通运维用户登录目标服务器后执行，切勿直接以 `root` 运行安装脚本。

### 4.1 准备仓库与 Rootless Docker

```sh
git clone --branch dev https://github.com/Team-Party-A/repflow.git "$HOME/repflow"
cd "$HOME/repflow"
sh deploy/install-rootless-docker.sh
```

`install-rootless-docker.sh` 会配置 Docker 官方 apt 源、安装并 `apt-mark hold` 固定版本的 Docker 软件包、屏蔽系统级 Docker 服务、初始化用户级 Rootless Docker 并开启 `linger`。安装完成后退出 SSH 并重新登录，核对服务在无交互会话下仍保持活跃，并授予 `rootlesskit` 低端口绑定能力：

```sh
sudo setcap cap_net_bind_service=ep /usr/bin/rootlesskit
systemctl --user restart docker
docker --context rootless info --format 'Engine={{.ServerVersion}} Security={{json .SecurityOptions}}'
loginctl show-user "$(id -un)" -p Linger
```

> 若后续升级受 `apt-mark hold` 保护的 Docker 软件包，需先评审新版本、解除 hold、安装目标版本并重新 hold，随后重新核查 `getcap /usr/bin/rootlesskit`。

### 4.2 配置私有镜像拉取凭据

CI 在代码合入 `dev`/`main` 后发布私有容器包 `ghcr.io/team-party-a/repflow-api`（以及备用镜像 `repflow-postgres`、`repflow-nginx`、`repflow-certbot`）。运维人员需使用仅含 `read:packages` 权限且设置有效期的 GitHub 只读令牌在服务器上登录 GHCR，并收紧凭据文件权限：

```sh
docker --context rootless login ghcr.io --username YOUR_GITHUB_USERNAME
chmod 700 "$HOME/.docker"
chmod 600 "$HOME/.docker/config.json"
```

### 4.3 创建环境配置文件

1. 在仓库目录复制模板生成 `deploy/.env`（权限 `600`，禁止提交至 Git），至少填写 `API_IMAGE`（来自 CI `manifest` 作业摘要）与随机生成的强 `POSTGRES_PASSWORD`；若使用 GHCR 备用镜像，一并填入 CI `Backup mirror index` 输出的 `NGINX_IMAGE`、`POSTGRES_IMAGE`、`CERTBOT_IMAGE`：

   ```sh
   cd "$HOME/repflow"
   umask 077
   cp -n deploy/.env.example deploy/.env
   chmod 600 deploy/.env
   ```

2. 在仓库外创建宿主机私有 TLS 配置文件 `$HOME/.config/repflow/tls.env`（目录权限 `700`，文件权限 `600`）：

   ```sh
   install -d -m 700 "$HOME/.config/repflow"
   cat > "$HOME/.config/repflow/tls.env" <<'EOF'
   PUBLIC_IP=<服务器公网 IPv4>
   TLS_STATE_DIR=<绝对路径，例如 /home/<user>/.local/state/repflow/tls>
   TLS_USE_GHCR=1
   HTTPS_PORT=8080
   WEB_DIST_DIR=<绝对路径，例如 /home/<user>/.local/state/repflow/web>
   EOF
   chmod 600 "$HOME/.config/repflow/tls.env"
   ```

   各字段详细说明见第 5 节。`TLS_STATE_DIR` 必须位于仓库目录之外（`tls.py` 与 `auto_deploy.py` 均会强制校验）。

### 4.4 准备 Web 看板静态目录

推荐将前端构建产物同步到仓库外的独立只读目录（避免后续 `git checkout --detach` 影响构建文件）。未设置 `WEB_DIST_DIR` 时，Compose 默认挂载仓库内的 `deploy/web-placeholder` 占位页。

```sh
# 若在本地或构建机构建 web/dist，可将产物同步至服务器独立目录
install -d -m 755 "$HOME/.local/state/repflow/web"
rsync -a --delete web/dist/ "$HOME/.local/state/repflow/web/"
```

确保目录权限为 `0755`、静态文件权限为 `0644`，以便 Rootless 容器内的 `nginx` 进程正常读取。

### 4.5 启动数据库与后端并签发 HTTPS 证书

1. 先按目标镜像组合启动 `db` 与 `api` 并执行数据库迁移至最新版本（以下以启用 GHCR 备用镜像为例；若直连 Docker Hub，去掉 `-f deploy/compose.ghcr.yaml` 与 `-f deploy/compose.tls.ghcr.yaml` 并将 `TLS_USE_GHCR=0`）：

   ```sh
   cd "$HOME/repflow"
   set -eu
   set -a
   . "$HOME/.config/repflow/tls.env"
   set +a

   docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     config --quiet
   docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     pull db api nginx certbot
   docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     up -d --wait --wait-timeout 120 db
   docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     run --rm --no-deps -T api alembic upgrade head
   docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     up -d --wait --wait-timeout 120 api
   ```

2. 按顺序引导 HTTP-01 验证、通过 Let's Encrypt staging 演练、签发正式 IP 证书并切换生产 HTTPS 入口：

   ```sh
   python3 deploy/tls.py bootstrap   # 启动仅开放 80 端口 ACME webroot 的引导 nginx
   python3 deploy/tls.py staging     # 在独立 staging 目录完成签发预演，不覆盖正式证书
   python3 deploy/tls.py issue       # 签发正式 shortlived 证书并切换 nginx.tls.conf
   python3 deploy/tls.py dry-run     # 执行一次真实 ACME 续期演练并校验当前证书加载
   ```

3. 启用自动续期与自动部署定时器（具体步骤分别见第 6 节与第 7 节），并验证对外服务：
   - `https://<服务器地址>:8080/health` 返回 `200 {"status":"ok"}`。
   - `https://<服务器地址>:8080/` 正常展示 Web 看板首页，`/docs` 与 `/docs/openapi.yaml` 可正常访问。
   - `http://<服务器地址>/` 返回 `404`（HTTP `80` 仅开放 `/.well-known/acme-challenge/`）。
   - `docker --context rootless compose ... ps` 确认仅 `nginx` 映射宿主端口，`api` 与 `db` 处于 `healthy` 状态。

> 仅在离线或内网最小 HTTP 排障且不承载账号登录时，才可单独使用 `deploy/compose.yaml`（纯 HTTP `nginx.conf`，仅转发 `/health`）。启用 HTTPS 后，切勿仅加载 `deploy/compose.yaml` 重建 `nginx`，以免意外回退为明文 HTTP。

---

## 5. 配置项说明

所有真实配置均在服务器私有路径维护，权限收紧为 `600`，不得提交到 Git 仓库、文档、Issue、PR 或公开日志中。

### 5.1 `deploy/.env.example` 字段逐项说明

生产环境的 `deploy/.env` 由 `deploy/.env.example` 复制并填写，包含以下 20 个字段：

| 字段名 | 必填 | 默认值 | 含义与取值方式 |
| --- | --- | --- | --- |
| `API_IMAGE` | 是 | 无（模板为占位符） | 后端运行镜像的完整不可变摘要，格式 `ghcr.io/team-party-a/repflow-api@sha256:<64位十六进制>`，从 CI `manifest` 作业摘要获取 |
| `POSTGRES_DB` | 否 | `repflow` | PostgreSQL 业务数据库名称，由 `db` 初始化及 `api` 连接共用 |
| `POSTGRES_USER` | 否 | `repflow` | PostgreSQL 业务数据库用户名，须与既有数据卷初始化时的用户一致 |
| `POSTGRES_PASSWORD` | 是 | 空 | PostgreSQL 业务数据库密码；首次部署时在服务器本地生成高强度随机口令，后续更新与回退须与既有数据卷保持一致 |
| `HTTP_PORT` | 否 | `8080` | 仅在单独使用基础明文 `deploy/compose.yaml` 时映射到容器 `80` 的宿主端口；启用 `compose.tls.yaml` 后该端口映射会被 `ACME_HTTP_PORT` 与 `HTTPS_PORT` 覆盖 |
| `NGINX_IMAGE` | 启用 GHCR 备用时必填 | 空 | `compose.ghcr.yaml` 使用的 `nginx` 备用镜像摘要，格式 `ghcr.io/team-party-a/repflow-nginx@sha256:...`，须直接复制 CI `Backup mirror index` 实际输出（不可仅替换域名沿用官方摘要） |
| `POSTGRES_IMAGE` | 启用 GHCR 备用时必填 | 空 | `compose.ghcr.yaml` 使用的 PostgreSQL 备用镜像摘要，格式 `ghcr.io/team-party-a/repflow-postgres@sha256:...`，取值来自 CI `Backup mirror index` 实际输出 |
| `CERTBOT_IMAGE` | 启用 GHCR 备用且启用 HTTPS 时必填 | 空 | `compose.tls.ghcr.yaml` 使用的 Certbot 备用镜像摘要，格式 `ghcr.io/team-party-a/repflow-certbot@sha256:...`，取值来自 CI `Backup mirror index` 实际输出 |
| `ARK_API_KEY` | 启用拍照识餐时必填 | 空 | 火山方舟（Ark）API 密钥；留空时饮食模块仍支持手动记餐，仅关闭拍照识别调用 |
| `ARK_VISION_MODEL` | 启用拍照识餐时必填 | 空 | 火山方舟视觉识别模型名称或推理接入点 ID（如已在方舟开通的多模态模型），用于解析去元数据的 JPEG 餐照（上限 4 MiB） |
| `ARK_TEXT_MODEL` | 否 | 空（复用 `ARK_VISION_MODEL`） | 火山方舟文本营养补全模型或推理接入点 ID；留空时默认复用视觉模型 |
| `ARK_VISION_INPUT_CNY_PER_MTOK` | 否 | 空 | 视觉模型普通输入费率（元 / 百万 token），用于服务端核算单次识别估算费用；未配置或缺少用量时费用记为未知 |
| `ARK_VISION_CACHED_INPUT_CNY_PER_MTOK` | 否 | 空 | 视觉模型命中缓存的输入费率（元 / 百万 token） |
| `ARK_VISION_OUTPUT_CNY_PER_MTOK` | 否 | 空 | 视觉模型输出费率（元 / 百万 token） |
| `ARK_TEXT_INPUT_CNY_PER_MTOK` | 否 | 空 | 文本模型普通输入费率（元 / 百万 token） |
| `ARK_TEXT_CACHED_INPUT_CNY_PER_MTOK` | 否 | 空 | 文本模型命中缓存的输入费率（元 / 百万 token） |
| `ARK_TEXT_OUTPUT_CNY_PER_MTOK` | 否 | 空 | 文本模型输出费率（元 / 百万 token） |
| `NUTRITION_DAILY_LIMIT` | 否 | `100` | 全站每个 UTC 日允许执行的 AI 餐照识别次数上限 |
| `NUTRITION_USER_DAILY_LIMIT` | 否 | `20` | 单个账号每个 UTC 日允许执行的 AI 餐照识别次数上限 |
| `NUTRITION_ACTIVE_LIMIT` | 否 | `4` | 服务端允许同时进行中的 AI 识别并发任务上限（单任务最长等待 90 秒，单次模型请求超时 38 秒） |

> 检查 Compose 配置时务必附加 `--quiet` 参数，避免终端日志展开明文 `POSTGRES_PASSWORD` 或 `ARK_API_KEY`。

### 5.2 宿主机私有运行配置（`$HOME/.config/repflow/tls.env`）

该文件位于仓库外，由 `systemd` 用户服务通过 `EnvironmentFile=%h/.config/repflow/tls.env` 加载，也供人工维护 `tls.py` 与 Compose 时导入：

| 变量名 | 必填 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `PUBLIC_IP` | 是 | 无 | 服务器公网 IPv4 地址，用于签发 IP 证书及本机 TLS SNI / SAN 校验 |
| `TLS_STATE_DIR` | 是 | 无 | 证书、webroot、状态文件与文件锁的宿主机绝对路径（必须位于仓库外，目录权限 `700`） |
| `TLS_USE_GHCR` | 否 | `0` | 设为 `1` 时，`tls.py` 自动附加 `compose.ghcr.yaml` 与 `compose.tls.ghcr.yaml` |
| `HTTPS_PORT` | 否 | `8080` | 宿主机对外提供 HTTPS 的端口，映射到 `nginx` 容器 `443` |
| `ACME_HTTP_PORT` | 否 | `80` | 宿主机对外提供 ACME HTTP-01 验证的端口，映射到 `nginx` 容器 `80` |
| `HTTP_BIND` | 否 | `0.0.0.0` | 宿主机端口监听地址；本地隔离测试时由脚本覆盖为 `127.0.0.1` |
| `WEB_DIST_DIR` | 否 | `./web-placeholder` | Web 看板静态产物目录绝对路径，只读挂载至 `nginx` 的 `/var/www/web` |

### 5.3 GitHub Actions 仓库配置（Secrets 与 Variables）

| 类型与名称 | 默认状态 | 说明 |
| --- | --- | --- |
| Secret `HTTPS_MONITOR_IP` | 首次上线后配置 | 外部监测与自动部署验证使用的服务器公网 IPv4 地址（不出现在日志中） |
| Variable `HTTPS_MONITOR_PORT` | `8080` | 外部监测与自动部署验证使用的 HTTPS 端口 |
| Variable `HTTPS_MONITOR_ENABLED` | 未设置（关闭） | 设为 `true` 后启用每 6 小时一次的 `HTTPS monitor` 外部定时探测 |
| Variable `SWE_AUTO_DEPLOY_ENABLED` | 未设置（关闭） | 设为 `true` 后，`dev` push 的 Backend 工作流在发布镜像后执行外网部署验证与确认作业 |
| Variable `SWE_DEPLOY_NOTIFY` | 未设置（关闭） | 设为 `true` 后，自动部署验证失败时在跟踪 Issue 中触发机器人失败提醒 |
| Variable `SWE_DEPLOY_TEST_FAIL_COMMIT` | 未设置 | 仅用于故障回退演练：临时设为目标测试提交的完整 SHA，强制外网验证失败以验证自动回退，演练完成后移除 |

### 5.4 共享食物库运维命令

饮食模块的共享食物库审核通过运行中的 `api` 环境执行 `python -m app.nutrition_admin` 完成（仅限具备服务端数据库权限的运维入口）：

| 操作 | 命令参数 |
| --- | --- |
| 查看待审投稿及 AI 估算 | `list` |
| 核实投稿或修订共享条目 | `verify <投稿或食物 UUID> --reference '<参考资料及版本>'`（可附 `--profile` 每百克四项营养 JSON） |
| 驳回投稿 | `reject <投稿 UUID>` |
| 合并重复公开条目 | `merge <重复食物 UUID> <保留食物 UUID>` |
| 核对单次识别查库、用量、时延与成本 | `metrics <识别 UUID>` |

---

## 6. HTTPS 证书与续期

### 6.1 证书机制与安全隔离

服务端使用 Certbot `5.9.0` 的 webroot HTTP-01 验证申请 Let's Encrypt `shortlived` ECDSA IP 证书（默认有效期约 160 小时）。客户端按标准 TLS 1.2/1.3 与 IP SAN 校验，无需安装自签 CA 或配置客户端 ATS 例外。

- **状态隔离**：`TLS_STATE_DIR` 下维护 `letsencrypt/`、`staging/`、`logs/`（权限 `700`）及 `webroot/`、`status/`（权限 `755` 供 `nginx` 只读读取）。私钥始终留在宿主机仓库外目录，不进入镜像与仓库。
- **并发互斥**：`tls.py` 与 `auto_deploy.py` 共享 `$TLS_STATE_DIR/operation.lock` 文件锁，避免定时续期、人工切换与自动部署并发修改 `nginx`。
- **配置预检与热加载**：证书续期触发 `--deploy-hook` 写入待加载标记后，`tls.py` 依次校验证书链、IP SAN、剩余有效期，先经临时容器执行 `nginx -t` 再重载 `nginx`，最后比对实际服务送出的证书指纹与 `/health`；任一步骤失败则保留待加载标记待下次重试，并将脱敏状态写入 `status/status.json`（仅含 `ok` 与 `checked_at`）。原始命令错误仅留存在私有 `last-command.log`。

### 6.2 `deploy/tls.py` 常用子命令

在服务器 `$HOME/repflow` 目录加载 `$HOME/.config/repflow/tls.env` 后执行：

| 命令 | 用途 |
| --- | --- |
| `python3 deploy/tls.py bootstrap` | 以 `deploy/nginx.acme.conf` 预检并启动引导 `nginx`（仅服务 80 端口 ACME webroot） |
| `python3 deploy/tls.py staging` | 使用 Let's Encrypt staging 环境演练签发并写入独立 `staging/` 目录（正式签发前必须先通过） |
| `python3 deploy/tls.py issue` | 申请正式 `shortlived` IP 证书并切换加载 `deploy/nginx.tls.conf` |
| `python3 deploy/tls.py renew` | 检查并执行证书续期，必要时校验并热加载 `nginx`（供定时任务或人工续期调用） |
| `python3 deploy/tls.py dry-run` | 执行真实 ACME 续期演练并验证当前正式证书的加载状态 |
| `python3 deploy/tls.py activate` | 预检当前 `deploy/nginx.tls.conf` 并强制重建 `nginx`（更新 nginx 配置或切换 `WEB_DIST_DIR` 时使用） |

### 6.3 用户级自动续期定时器

```sh
cd "$HOME/repflow"
mkdir -p "$HOME/.config/systemd/user"
install -m 644 deploy/repflow-cert-renew.service deploy/repflow-cert-renew.timer "$HOME/.config/systemd/user/"
systemctl --user daemon-reload
systemctl --user start repflow-cert-renew.service
systemctl --user enable --now repflow-cert-renew.timer
systemctl --user list-timers repflow-cert-renew.timer
```

定时器在每日 UTC `00:00` 与 `12:00` 触发（随机延迟不超过 30 分钟，启用 `Persistent=true` 以补跑停机期间错过的任务）。

### 6.4 外部 HTTPS 监测与回退边界

- **外部监测**：`.github/workflows/https-monitor.yml` 每 6 小时（`17 */6 * * *`）以固定 `python:3.14.9-slim-trixie` 镜像运行 `deploy/https_probe.py`，从外部校验 TLS 证书链与 IP 匹配、至少 48 小时剩余有效期、`/health` 返回 `200`，以及最近 26 小时内的续期状态为 `ok`。
- **告警自检**：首次启用 `HTTPS_MONITOR_ENABLED=true` 后，应先手动触发一次正常执行，再使用 `workflow_dispatch` 的 `test_alert=true` 执行一次预期失败以确认通知已送达运维人员。
- **失败保护与回退**：续期失败时不重建 `nginx`，现有未过期证书继续服务；配置修改引发异常时恢复上一版 `deploy/nginx.tls.conf` 后执行 `python3 deploy/tls.py activate`（校验不通过则中止重建）。严禁换回已过期证书。

---

## 7. dev 自动部署与回退

### 7.1 CI 构建、缓存与镜像发布

`.github/workflows/backend.yml` 的执行边界如下：

- **PR 与合并队列**：在 `ubuntu-24.04`（`amd64`）与 `ubuntu-24.04-arm`（`arm64`）两种原生架构上运行全部 `deploy/` 单元测试、镜像构建（Buildx `0.38.1` + 固定摘要 BuildKit `0.34.2`）、`deploy/check.sh` 与 `deploy/mirror_images.py` 只读来源核对；此阶段只导入 GitHub Actions v2 构建缓存，**不发布**任何容器镜像。
- **合入 `dev` / `main` 后**：双架构检查全部通过后发布私有 `ghcr.io/team-party-a/repflow-api`（标签 `sha-<完整提交号>`）并汇总多架构 `manifest` 索引摘要，同时导出架构隔离的构建缓存（`mode=max`）。独立的 `Backup mirror` 作业并行同步官方 `nginx`、`postgres`、`certbot` 镜像至私有 GHCR 备用包并输出校验后的双架构索引摘要。

### 7.2 服务端自动拉取、切换与失败回退机制

生产主机通过用户级定时器 `repflow-auto-deploy.timer`（每 30 秒唤醒一次）驱动 `$HOME/.local/lib/repflow/auto_deploy.py`：

1. **受控轮询**：空闲时每 2 分钟查询 `dev` 分支正在运行的 `Backend` 工作流；候选就绪后以 30 秒间隔最多快速确认 4 次再退回 2 分钟。`$HOME/.local/state/repflow/auto-deploy/github-poll.json` 维护每小时 48 次的滚动 API 预算（发现阶段最多 36 次）、限流退避与 ETag 条件请求。
2. **切换前安全门槛**：
   - 核对服务器仓库无未提交的受跟踪改动、当前版本健康、候选提交属于 `dev` 祖先链且与镜像 `org.opencontainers.image.revision` 一致。
   - **拦截不适合自动切换的变更**：若候选与线上版本之间修改了任意 Compose 文件（`compose.yaml`、`compose.ghcr.yaml`、`compose.tls.yaml`、`compose.tls.ghcr.yaml`），或镜像 `alembic heads` 与线上 `public.alembic_version` 不一致，自动部署直接安全中止，转交人工变更窗口处理。
   - **本地缓存命中与按需拉取**：先经本地 Docker Engine 校验候选镜像根摘要、本机平台完整性与 `revision`，命中则跳过 `docker pull`，缺失时在 240 秒超时内按摘要拉取。
   - **强制前置备份**：切换前自动对数据库执行 `pg_dump -Fc`、使用 `pg_restore --exit-on-error --file=/dev/null` 完成全量归档解码验证并写入 `.sha256` 校验文件。
3. **切换与自动回退**：先将候选及原版本原子落盘至 `releases.json`，检出候选配置提交并启动新 `api`（若 `deploy/nginx.tls.conf` 有变则先 `nginx -t` 再重建 `nginx`），通过本机 HTTPS 复核后向 `/.well-known/repflow-deploy/<run>-<attempt>.json` 发布 `candidate` 状态，并将最新摘要写入 `image.env`。随后等待 GitHub Actions `Verify swe HTTPS` 完成外部校验：
   - 外部校验成功：登记 `deployed` 并更新 `releases.json`。
   - 外部校验失败、取消或超过 22 分钟截止时间：自动检出上一版配置提交与旧镜像摘要，重新验证配置并恢复 `api` 与 `nginx`，本机复核通过后发布 `rolled_back`。若切换中途发生宿主机重启，下次定时唤醒会依据 `releases.json` 中的 `pending` 状态继续完成恢复。
   - 每次发布的耗时与网络增量指标保存在私有 `metrics-<run>-<attempt>.json`。

### 7.3 安装与初始化自动部署服务

在已按第 4 节完成首次 HTTPS 部署且验证健康后，安装用户级脚本与定时器：

```sh
cd "$HOME/repflow"
install -d -m 700 "$HOME/.local/lib/repflow" "$HOME/.config/systemd/user"
install -m 600 deploy/auto_deploy.py deploy/release_probe.py deploy/https_probe.py \
  deploy/github_poll.py deploy/image_cache.py deploy/release_metrics.py "$HOME/.local/lib/repflow/"
install -m 644 deploy/repflow-auto-deploy.service deploy/repflow-auto-deploy.timer "$HOME/.config/systemd/user/"
systemd-run --user --wait --collect --pipe -p "EnvironmentFile=$HOME/.config/repflow/tls.env" \
  /usr/bin/python3 "$HOME/.local/lib/repflow/auto_deploy.py" --initialize
systemctl --user daemon-reload
systemctl --user enable --now repflow-auto-deploy.timer
```

初始化成功后再在 GitHub 仓库将 `SWE_AUTO_DEPLOY_ENABLED` 设为 `true`（按需开启 `SWE_DEPLOY_NOTIFY=true`）。

### 7.4 人工变更窗口与脚本升级

当涉及 Compose 文件改动、Alembic 数据库迁移或升级自动部署脚本本身时，按以下顺序操作：

1. 将 GitHub 仓库变量 `SWE_AUTO_DEPLOY_ENABLED` 暂设为 `false`，等待正在执行的发布结束（`releases.json` 中 `pending` 为 `null`），并停用定时器：
   ```sh
   systemctl --user stop repflow-auto-deploy.timer
   ```
2. 执行人工变更：
   - **升级自动部署脚本**：通过 `git show <已审阅提交>:deploy/<文件名>` 提取上述 6 个 Python 文件及两个 systemd 单元文件安装至 `$HOME/.local/lib/repflow/` 与 `$HOME/.config/systemd/user/`，再执行 `systemctl --user daemon-reload`，避免提前改动生产 checkout。
   - **手工执行 Compose 运维命令**：将 `$HOME/.local/state/repflow/auto-deploy/image.env` 作为最后一个 `--env-file` 传入（或显式指定已核对的 `API_IMAGE`），确保与当前在线摘要一致。
   - **独立更新 Web 看板静态产物**：将新构建的 `web/dist/` 同步至 `WEB_DIST_DIR`（`rsync -a --delete web/dist/ "$WEB_DIST_DIR/"`），目录挂载已生效时无需重启 `api` 或 `db`；若首次切换目录或调整 `deploy/nginx.tls.conf`，加载 `tls.env` 后执行 `python3 deploy/tls.py activate`。回退静态页时同步回上一版产物，或移除 `WEB_DIST_DIR` 后执行 `tls.py activate` 退回默认占位页。
3. 变更验收通过后，归档旧 `releases.json` 并重新执行 `--initialize` 登记新的生产基线，再恢复定时器与 `SWE_AUTO_DEPLOY_ENABLED=true`：
   ```sh
   mv "$HOME/.local/state/repflow/auto-deploy/releases.json" \
      "$HOME/.local/state/repflow/auto-deploy/releases.json.bak-$(date -u +%Y%m%dT%H%M%SZ)"
   systemd-run --user --wait --collect --pipe -p "EnvironmentFile=$HOME/.config/repflow/tls.env" \
     /usr/bin/python3 "$HOME/.local/lib/repflow/auto_deploy.py" --initialize
   systemctl --user start repflow-auto-deploy.timer
   ```

---

## 8. 数据库迁移、备份与恢复

### 8.1 持久卷与迁移链

PostgreSQL 18 数据卷 `postgres_data` 挂载于 `/var/lib/postgresql`，在容器重建、版本更新与回退期间始终保留；严禁在常规运维中执行 `docker compose down -v` 或删除数据卷。后端通过 Alembic 管理业务表结构，当前迁移链如下：

`0001_accounts`（账号与会话）→ `0002_workouts`（训练与组记录）→ `0003_nutrition`（饮食、食物库与识别任务）→ `0004_templates`（训练模板）

数据库引擎跨大版本升级另行安排，Alembic 业务表迁移不能替代数据库引擎升级。

### 8.2 人工数据库迁移标准流程

涉及新增 Alembic 迁移的发布不会由自动部署触发，须先在独立测试库验证从旧结构升级及旧镜像兼容性，再在生产人工变更窗口按以下顺序执行：

1. **暂停自动部署**：按第 7.4 节暂关 `SWE_AUTO_DEPLOY_ENABLED` 并停止 `repflow-auto-deploy.timer`。
2. **创建并校验生产备份**：备份归档存放于权限为 `700` 的私有目录（如 `$HOME/.local/state/repflow/auto-deploy/`）：
   ```sh
   cd "$HOME/repflow"
   set -eu
   backup_file="$HOME/.local/state/repflow/auto-deploy/manual-backup-$(date -u +%Y%m%dT%H%M%SZ).dump"
   docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     exec -T db sh -ceu 'exec pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > "$backup_file"
   chmod 600 "$backup_file"
   sha256sum "$backup_file" > "${backup_file}.sha256"
   # 全量解码校验归档可读性与完整性（比仅列目录更严格）
   docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     exec -T db pg_restore --exit-on-error --file=/dev/null < "$backup_file"
   ```
3. **检出目标提交并拉取候选镜像**：
   ```sh
   git fetch --no-tags origin dev
   git checkout --no-overwrite-ignore --detach <已审阅的目标提交 SHA>
   docker --context rootless pull <目标 API_IMAGE 摘要>
   ```
4. **执行向前迁移并切换服务**：
   ```sh
   API_IMAGE=<目标 API_IMAGE 摘要> docker --context rootless compose \
     --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     run --rm --no-deps --pull never -T api alembic upgrade head
   ```
   若同时更新了 `deploy/nginx.tls.conf` 或 `deploy/compose.tls.yaml`，先校验配置（`nginx -t`），再以目标 `API_IMAGE` 重建 `api` 与 `nginx`，并核对数据库 `SELECT version_num FROM public.alembic_version;` 与新镜像 `alembic heads` 一致。
5. **验收与重登记**：确认外网 HTTPS `/health`、`/docs`、核心业务接口及 GitHub Actions `HTTPS monitor` 均通过后，按第 7.4 节更新 `deploy/.env` 中的 `API_IMAGE`、重建 `releases.json` 并恢复自动部署。

### 8.3 从备份归档恢复数据库

当迁移异常或发生数据损坏且无法通过仅回退应用镜像恢复时，可按以下方式从已验证的 `.dump` 归档恢复（**会覆盖当前业务库内容，操作前须再次核对归档校验和并停止写入**）：

1. 校验备份完整性：`sha256sum -c <backup_file>.sha256` 并再次确认 `pg_restore --exit-on-error --file=/dev/null < <backup_file>` 退出码为 0。
2. 停止 `api` 容器以切断应用连接（保留 `db` 运行）：
   ```sh
   docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     stop api
   ```
3. 执行清空并单事务恢复（`--clean --if-exists --single-transaction --exit-on-error`）：
   ```sh
   docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
     -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
     exec -T db sh -ceu 'exec pg_restore --clean --if-exists --no-owner --single-transaction --exit-on-error -U "$POSTGRES_USER" -d "$POSTGRES_DB"' \
     < <backup_file>
   ```
4. 检出与备份时刻表结构匹配的旧提交与旧 `API_IMAGE` 摘要，重启 `api` 与 `nginx`，验证 `/health` 与数据一致性后再重新初始化 `releases.json`。

> 注意：应用层小版本回退时默认保留新增表结构，避免直接执行破坏性 `alembic downgrade` 导致新业务数据丢失；仅在确认可放弃新增表数据时才执行表结构降级或全库回档。

---

## 9. 日志与常见故障

### 9.1 日志与状态查看方式

各服务在 `deploy/compose.yaml` 中统一采用 Docker `local` 日志驱动，单容器限制 `max-size: 10m`、`max-file: 3`，防止日志占满磁盘。生产 `nginx` 与 `uvicorn` 默认关闭逐请求访问日志（`access_log off` / `--no-access-log`），仅输出错误与业务告警日志，避免泄露敏感路径与凭据。

```sh
# 1. 查看容器标准日志（最近 100 行）
docker --context rootless compose --env-file deploy/.env --env-file "$HOME/.config/repflow/tls.env" \
  -p repflow -f deploy/compose.yaml -f deploy/compose.ghcr.yaml -f deploy/compose.tls.yaml -f deploy/compose.tls.ghcr.yaml \
  logs --tail 100 api nginx db

# 2. 查看自动部署与证书续期定时服务日志
journalctl --user -u repflow-auto-deploy.service -n 100 --no-pager
journalctl --user -u repflow-cert-renew.service -n 100 --no-pager
systemctl --user list-timers repflow-auto-deploy.timer repflow-cert-renew.timer

# 3. 查看脚本最近一次子命令原始错误输出（仅在服务器本地排查，严禁外传）
tail -n 100 "$TLS_STATE_DIR/last-command.log"
tail -n 100 "$HOME/.local/state/repflow/auto-deploy/last-command.log"
```

### 9.2 常见故障与排查

| 故障现象 | 常见原因 | 排查与处理方式 |
| --- | --- | --- |
| `/health` 返回 `503 {"status":"unavailable"}` | `db` 容器未就绪、数据库暂停、连接超时或 `.env` 中 `POSTGRES_PASSWORD` 与既有数据卷不匹配 | 查看 `compose ps` 与 `logs db api`；核对 `POSTGRES_USER`/`POSTGRES_PASSWORD` 是否与数据卷初始化一致，切勿直接删除数据卷 |
| 启动或重建 `nginx` 时无法绑定宿主 `80` 端口 | `rootlesskit` 缺少 `cap_net_bind_service` 能力（例如 Docker 升级后能力重置）或端口被其他进程占用 | 执行 `getcap /usr/bin/rootlesskit` 核查，必要时重新执行 `sudo setcap cap_net_bind_service=ep /usr/bin/rootlesskit && systemctl --user restart docker` |
| 自动部署未触发或报错退出 | (1) 候选包含 Compose 文件改动或 Alembic 迁移；(2) `~/repflow` 存在未清理的受跟踪改动；(3) GHCR 镜像拉取超过 240 秒或只读 PAT 过期；(4) GitHub API 轮询触发限流退避 | 查看 `journalctl --user -u repflow-auto-deploy.service` 与私有 `last-command.log`；架构/迁移改动走第 7.4/8.2 节人工变更窗口；PAT 过期则重新执行 `docker --context rootless login ghcr.io` |
| `HTTPS monitor` 报警失败 | (1) 证书剩余有效期不足 48 小时或续期定时器未运行；(2) 最近 26 小时内续期状态非 `ok`；(3) 公网 8080 不可达；(4) CI runner 临时拉取 Docker Hub 基础镜像抖动 | 先看 `HTTPS monitor` 失败日志区分网络/镜像拉取抖动与真实服务异常；服务侧排查 `systemctl --user status repflow-cert-renew.timer`、`tls.py renew` 与 `$TLS_STATE_DIR/last-command.log` |
| 拉取官方 `nginx`/`postgres`/`certbot` 镜像超时 | 宿主机直连 Docker Hub 受限 | 确认 CI `Backup mirror index` 成功，在 `deploy/.env` 填入对应 GHCR 摘要，并在 `tls.env` 设置 `TLS_USE_GHCR=1`，加载 `compose.ghcr.yaml` 与 `compose.tls.ghcr.yaml` |
| 访问 Web 看板 `/` 显示占位页或 `/assets/*` 返回 `404` | `tls.env` 未设置 `WEB_DIST_DIR`、构建产物未同步到位或目录/文件权限不允许 Rootless `nginx` 读取 | 检查 `WEB_DIST_DIR` 内是否存在 `index.html` 与 `assets/` 且权限为 `0755`/`0644`；若首次修改 `WEB_DIST_DIR`，重新执行 `python3 deploy/tls.py activate` |
| 新增后端路由在公网返回 `404` | `deploy/nginx.tls.conf` 采用显式路由白名单，新路径尚未加入匹配规则或 `nginx` 未强制重建 | 核对 `deploy/nginx.tls.conf` 白名单并在修改后执行 `python3 deploy/tls.py activate` 强制重建 `nginx`（仅热加载或重启 `api` 无法刷新单文件挂载的新配置） |
| 拍照识餐返回 `413` 或超时 | 上传图片超过 `nginx` `4 MiB` 上限；未配置 `ARK_API_KEY`/`ARK_VISION_MODEL`；达到全站/单人配额或模型响应超过 38 秒 | 核对图片大小与压缩流程；检查 `deploy/.env` 中 `ARK_*` 与 `NUTRITION_*` 配额配置，客户端在模型异常时仍可使用手动记餐 |

---

## 附录：阶段性部署验收结论

以下汇总各开发阶段已完成的部署基础设施与生产环境验收结论（均不含敏感配置与服务器地址）：

1. **容器化与双架构 CI 基线**：完成 `backend/Dockerfile` 多阶段构建、Rootless Docker 自动化安装（Ubuntu 26.04 `amd64`，Docker `29.9.2` / Compose `5.6.1` / Buildx `0.38.1` / `containerd.io 2.4.2-3`）、`amd64`/`arm64` 双架构 CI 检查、私有 GHCR 镜像及备用基础镜像同步发布。完成数据库停止／连接暂停 503 超时回归、容器重建 DNS 刷新、数据卷保留、SSH 退出与用户级 Docker 重启自恢复验收。
2. **公网 IP HTTPS 与自动续期**：完成 Let's Encrypt `shortlived` IP 证书（HTTP-01 80 端口验证、HTTPS 8080 端口服务）签发、ACME `dry-run` 续期演练、每日两次 `systemd` 用户级自动续期定时器及每 6 小时一次的 GitHub Actions 外部 `HTTPS monitor` 探测验收；无效 `nginx` 配置拦截与服务回退均通过验证。
3. **dev 自动部署、缓存提速与失败回退**：完成 `auto_deploy.py` 全链路正常发布与受控故障回退实测（含切换前 `pg_dump -Fc` 自动备份与归档校验、本地镜像缓存命中跳过拉取、GitHub API 预算与 ETag 轮询控制及回退通知送达验证）。
4. **业务全量上线与同源 Web 看板托管**：完成账号与会话（`0001_accounts`）、训练记录（`0002_workouts`）、饮食与 AI 识别（`0003_nutrition`）及训练模板（`0004_templates`）的在线迁移与接口发布；完成 `/docs` 只读 OpenAPI 文档与同源 Web 看板静态产物（含 34 项标准动作目录）上线验收，公网白名单路由与 `HTTPS monitor` 持续稳定通过。
