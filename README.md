# Debian Server Toolkit

`ccc.sh` 是一个面向 Debian 和 Ubuntu Server 的交互式 Bash 运维脚本，集中提供系统初始化、软件安装、容器部署、反向代理、证书和监控工具等常用操作。

## 支持范围

- 支持 Debian 11、Debian 12，以及 Ubuntu Server 22.04 LTS（jammy）和 24.04 LTS（noble）
- CPU 架构：`amd64`、`arm64`；本次 Ubuntu 集成验证覆盖 `amd64`。第三方工具还取决于上游是否提供对应构建
- 运行环境：Bash 和 APT。需要管理员权限的操作可由 root 直接运行，普通用户需要 `sudo`。系统初始化和服务管理需要已启动的 systemd。

Docker 安装会从 `/etc/os-release` 读取发行版及代号，选择对应的 Debian 或 Ubuntu 软件源。已有匹配的 Docker 官方源或中科大镜像源时，沿用其配置和签名密钥。Ubuntu 软件源需要启用 `universe` 组件以安装 `btop` 等工具。最小镜像中可以直接运行 `bash ccc.sh --help` 和 `bash ccc.sh systeminfo`。仅使用 systemd journal 记录 SSH 登录的服务器上，`install_fail2ban` 会配置 journal 后端并检查 `sshd` jail。

## 下载

```bash
wget https://raw.githubusercontent.com/zero-ljz/debian-server-toolkit/main/ccc.sh
bash ccc.sh
```

建议在执行前先检查脚本内容：

```bash
less ccc.sh
bash -n ccc.sh
```

## 使用

不带参数运行会列出当前版本中的可用函数：

```bash
bash ccc.sh
```

将函数名作为第一个参数即可执行对应操作，其余参数会原样传递给该函数：

```bash
bash ccc.sh systeminfo
bash ccc.sh install_docker
bash ccc.sh deploy_nginx 80 443
bash ccc.sh deploy_postgres 5432
bash ccc.sh create_ssl example.com
```

### 单独复制一个函数

简单函数（例如 `install_monitoring_tools`）可以直接从源码复制到 Bash 中执行。需要管理员权限的命令会在普通用户下使用 `sudo`，root 可直接执行。FRP 和 Gost 会在目标机上自行识别架构。

对于 `install_docker`、`deploy_postgres`、`create_ssl` 等使用共用函数的命令，用 `--declare`（简写 `-d`）导出。生成的文件会带上所需函数，可以复制到另一台服务器后编辑、执行，也可以用 `source` 加载，再按函数名调用。

```bash
bash ccc.sh deploy_postgres --declare > deploy_postgres.sh
# 在目标机上执行，5433 为宿主机端口
bash deploy_postgres.sh 5433
```

自动续期会再次执行 `create_ssl` 的脚本。请把完整工具或导出的证书脚本放在由 root 管理的固定路径，再用 `bash` 执行。交互式调用已加载的函数只签发并重载证书。`upgrade` 用于更新完整的 `ccc.sh`。

`create_proxy` 的第二个参数可以是本地端口或远程 HTTP/HTTPS 地址：

```bash
# 本地服务，保留请求的 Host
bash ccc.sh create_proxy proxy.example.com 1234

# 远程 HTTPS 服务，自动设置上游 Host 和 TLS SNI
bash ccc.sh create_proxy proxy.example.com https://example.com

# 也支持 HTTP 和自定义上游端口
bash ccc.sh create_proxy proxy.example.com http://example.com:8080

# 可选：同时接收 www，并以 301 跳转到指定主域名
bash ccc.sh create_proxy example.com 1234 --www
```

直接填写远程域名（如 `example.com`）时默认使用 HTTPS。远程地址仅支持主机名和可选端口，不支持路径、查询参数或账号密码；末尾的 `/` 会被移除，以保留原始请求路径。自定义端口会包含在上游 Host 中，TLS SNI 始终只使用主机名。

默认不增加 `www`。传入 `--www` 时，在同一站点配置文件内生成独立的 `www.主域名` 跳转块，保留请求路径和查询参数；主域名就是第一个参数，不推断注册域名。已带 `www.` 前缀的域名不能再使用 `--www`。该选项同时适用于本地端口和远程上游。

`create_proxy` 覆盖已有站点配置前会保留 `.conf.bak.随机后缀` 备份。检测到的宿主机 Nginx 和 `nginx1` 容器都通过 `nginx -t` 后才重载；任一校验失败时恢复原配置，首次创建则移除新配置，并返回非零状态。

为反向代理站点开启访客访问的 HTTPS，先申请证书，再启用配置：

```bash
bash ccc.sh create_ssl proxy.example.com
# 默认将 HTTP 请求以 301 跳转到 HTTPS（ACME 验证路径除外）
bash ccc.sh enable_https proxy.example.com

# 可选：保留 HTTP 直接访问，同时取消已有跳转
bash ccc.sh enable_https proxy.example.com --no-redirect
```

需要 `www` 时，先将主域名和 `www` 的 DNS 都指向提供此站点的服务器，并确保 HTTP 的 80 端口可访问，再依次执行：

```bash
bash ccc.sh create_proxy example.com 1234 --www
bash ccc.sh create_ssl example.com --www
bash ccc.sh enable_https example.com
```

`create_ssl --www` 申请同时包含 `example.com` 和 `www.example.com` 的一张证书，继续保存为 `/var/ssl/example.com.fullchain.crt`，使用同名 `.key` 私钥。即使 `www` 仅用于跳转，也必须有覆盖它的证书，因为 HTTPS 握手发生在跳转之前。两个域名共用 `/var/www/challenges/example.com/` 验证目录，任一域名签发失败都会保留原证书，不会退回只签发主域名。

| `www` 站点状态 | 普通请求跳转行为（均为 301） |
| --- | --- |
| 尚未开启 HTTPS | `http://www.example.com/a?b=1` → `http://example.com/a?b=1` |
| `enable_https example.com` | HTTP、HTTPS 的 `www` 请求均直接 → `https://example.com/a?b=1` |
| `enable_https example.com --no-redirect` | `www` 跳主域名并保留原协议；主域名同时提供 HTTP 和 HTTPS |

`enable_https` 修改 `/etc/nginx/conf.d/域名.conf`，适用于 `create_proxy` 生成的单个 `server` 配置，以及带 `ccc:proxy`、`ccc:www` 标记的双 `server` 配置。它检查 `/var/ssl/` 中的证书和私钥是否存在且非空，并校验证书有效性及全部站点域名的覆盖范围，然后启用 IPv4、IPv6 TLS 监听及证书配置。默认开启 HTTP 到 HTTPS 的 301 跳转；`--no-redirect` 仅关闭协议跳转，仍保留 `www` 到主域名的跳转，再次省略该参数执行则重新开启协议跳转。跳转只作用于 `location /`，两个域名的 `/.well-known/acme-challenge/` 都保持 HTTP 直接访问，便于证书续签。旧版模板的跳转块会移入 `location /`，缺少 `listen [::]:443 ssl;` 时会自动补齐；重复执行不会重复添加指令。

修改前会保留 `.conf.bak.随机后缀` 备份，执行 `nginx -t` 通过后才重载；写入、校验或重载失败时恢复原配置。优先使用正在运行的 `nginx1` 容器，否则使用宿主机 Nginx。修改过模板结构的自定义配置可能被拒绝，需要手动处理。

`create_ssl` 使用 root 创建的私有临时目录下载 ACME 客户端，下载或签发失败立即退出。私钥及 CSR 操作统一通过 `sudo` 执行，签发结果检查有效期、全部申请域名及公钥后才替换证书，并检查、重载上述 Nginx。重载失败会恢复旧证书（首次申请则移除未成功加载的新证书），便于下次重试。重载成功后才添加每日 03:15 的检查任务，时间采用服务器时区；仅当剩余有效期超过 30 天且覆盖全部所需域名时，定时检查才跳过申请。已有证书的 SAN 包含 `www.主域名` 时，即使省略 `--www`，后续申请仍保留它，包括对过期证书的续期。定时任务会保留 `--www`，按主域名更新并合并本工具生成的旧任务，不影响其他任务。脚本需要保留在固定路径，路径不能含换行或 `%`。

部分函数提供帮助信息：

```bash
bash ccc.sh deploy_postgres --help
```

`docker_build_run repo_url 8080:80` 会在私有临时目录中克隆和构建，成功后才删除同名旧容器并运行新镜像。支持远程仓库地址和本地仓库路径，仓库名须符合 Docker 小写镜像名称规则；源仓库及当前目录中的同名目录不会被删除。克隆或构建失败时保留原容器，旧镜像不主动删除，临时克隆目录在函数退出时清理。

更新当前脚本：

```bash
bash ccc.sh upgrade
```

`upgrade` 会从本仓库 `main` 分支下载最新的 `ccc.sh`，通过非空及 Bash 语法检查后，在脚本所在目录暂存并原子替换。更新保留原文件的属主和权限；目标目录不可写或文件属主不同于当前用户时，会使用 `sudo`。下载、校验或替换失败会返回非零状态，保留原脚本，不报告更新成功。

## Screego 公网屏幕共享

准备一个直接解析到服务器公网 IP 的域名（不经过 CDN 代理），并在同一台服务器上准备好 Docker 和 Nginx。防火墙和云安全组需放行 TCP 80、443、3478 以及 UDP 3478、50000–50200。Web 端口默认只监听 `127.0.0.1:5050`，无需对外开放。

首次部署的默认账号为 `admin`，密码为 `123qweQ!`。**默认密码公开，知道它的人都能建房并使用服务器带宽。** 公网部署建议在首次运行 `deploy_screego` 前通过 `SCREEGO_PASSWORD` 设置独立密码（单行，最多 72 字节）。已有账号的密码不会随环境变量改变。

将下列域名换成自己的域名。首次部署时，依次启动 Screego、创建反向代理、申请证书并开启 HTTPS。若要更换本机端口，请同时修改前两条命令中的 `5050`。

```bash
# 可选，取消下一行注释可用随机密码覆盖默认密码
# export SCREEGO_PASSWORD="$(openssl rand -hex 16)"
bash ccc.sh deploy_screego share.example.com 5050
unset SCREEGO_PASSWORD
bash ccc.sh create_proxy share.example.com 5050
bash ccc.sh create_ssl share.example.com
bash ccc.sh enable_https share.example.com
sudo cat /opt/screego/password
```

打开 `https://share.example.com`，用 `admin` 和上面查到的密码登录。建房时选择 TURN 以支持跨网络连接，把房间链接发给朋友即可。持有链接的人可直接加入，请只分享给受邀者。

`deploy_screego` 使用主机网络运行 `screego1`，通过域名解析 TURN 地址。首次部署用 OpenSSL 和 Perl 生成带随机盐的 bcrypt 哈希。明文密码保存在服务器的 `/opt/screego/password`（权限 `0600`），容器只读挂载哈希文件 `/opt/screego/users`。同名容器存在时停止部署，重建时复用这两个文件。容器重启后需重新登录。部署命令仅检查本机服务状态，HTTPS 和公网中继连通性需要另行验证。

## 数据库凭据与重复部署

`deploy_mysql`、`deploy_postgres` 在同名容器存在时退出，不覆盖原密码记录。重建容器时，会复用当前目录中的 `MYSQL_ROOT_PASSWORD.txt`、`PGSQL_ROOT_PASSWORD.txt`。只有全新数据卷且没有密码文件时才生成新密码，以仅当前用户可读写、禁止覆盖已有文件的方式保存，然后才创建数据卷和容器；首次部署失败也保留这份密码，供检查和重试。

已有 `mysql-data` 或 `postgre-data` 数据卷而缺少密码文件时，脚本会停止：必须恢复该数据库原来的密码记录，不能用新生成的密码冒充原密码。请备份密码文件，并在同一工作目录执行部署。失败的首次创建可能留下空卷，应先核实其内容，再决定如何处理；不要直接删除未知数据卷。

`create_database` 支持包含连字符的域名，对生成的数据库名使用反引号引用，并拒绝非法域名和超过数据库名称长度限制的输入。

## Gitea 持久化与旧实例迁移

`deploy_gitea` 使用 rootless 镜像，将 `/opt/gitea/data` 挂载到 `/var/lib/gitea`，将 `/opt/gitea/config` 挂载到 `/etc/gitea`。这两个目录由镜像使用的 UID/GID `1000:1000` 写入。同名 `gitea1` 容器存在时，部署会停止。

旧版本挂载的 `/data` 不是该镜像实际使用的数据目录。已有实例请先查看 `docker inspect gitea1` 中的 `Mounts`，记录 `/var/lib/gitea` 和 `/etc/gitea` 对应的卷，并备份外部数据库（如使用）。下面的步骤会停止旧实例，需要在维护时间操作；目标 `/opt/gitea/data`、`/opt/gitea/config` 应不存在或为空，已有内容时先检查并备份，不能直接混合复制：

```bash
sudo docker stop gitea1 &&
sudo install -d -m 0755 /opt/gitea/data /opt/gitea/config &&
sudo docker cp -a gitea1:/var/lib/gitea/. /opt/gitea/data/ &&
sudo docker cp -a gitea1:/etc/gitea/. /opt/gitea/config/ &&
sudo chown -R 1000:1000 /opt/gitea/data /opt/gitea/config
```

确认复制成功，检查仓库、数据库及 `app.ini`，并确认本地 `gitea/gitea:1-rootless` 仍是旧容器使用的镜像版本（迁移时避免同时升级），再执行：

```bash
sudo docker rename gitea1 gitea1-before-migration &&
bash ccc.sh deploy_gitea 3000 222
```

新实例应使用原来的端口。旧容器及其卷保留用于恢复；验证仓库、登录、SSH 和配置正常后再自行清理，验证前不要删除旧卷。复制配置时保留原文件权限，尤其是含数据库密码的 `app.ini`。

## 功能概览

| 分类 | 主要函数 |
| --- | --- |
| 系统 | `system_init`、`systeminfo`、`install_fail2ban`、`install_monitoring_tools` |
| 开发环境 | `install_python`、`install_nodejs`、`install_supervisor` |
| 服务配置 | `create_service`、`create_supervisor`、`create_proxy`、`create_ssl`、`enable_https`、`create_default_vhost` |
| 容器与数据服务 | `install_docker`、`deploy_mysql`、`deploy_redis`、`deploy_postgres`、`deploy_rabbitmq` |
| Web 与应用 | `deploy_nginx`、`deploy_wordpress`、`deploy_gitea`、`deploy_screego`、`deploy_python_app`、`deploy_node_app`、`deploy_php_app` |
| 网络工具 | `install_aria2`、`install_frp`、`install_frps`、`install_gost` |
| 管理与监控 | `deploy_portainer`、`deploy_netdata`、`deploy_adminer`、`deploy_redis_commander`、`deploy_filebrowser` |

以脚本不带参数输出的函数列表为准。

## 风险说明

此脚本会执行具有系统级影响的操作，不应在不了解具体函数内容的情况下直接用于生产环境。

- 多数操作需要管理员权限，会修改 `/etc` 下的配置、systemd 服务、软件源、Swap、SSH、Nginx 和定时任务。
- 28 处交互读取设置了超时，其中部分逻辑会在约 5 秒无输入后视为继续执行。不要把交互式函数当作可无人值守运行的安全脚本。
- 部署函数可能创建或替换同名 Docker 容器、网络、数据目录和端口映射。
- Redis、RabbitMQ 等函数包含示例默认密码。公开服务前必须改为独立的强密码，并限制监听地址和防火墙规则。
- `upgrade` 会替换正在运行的脚本文件。升级前应检查新版本差异，并保留已验证版本。
- 脚本会从 GitHub 和多个第三方站点下载程序或安装脚本。生产环境应固定版本并自行验证来源和校验值。

执行前请备份相关配置和数据，并优先在临时虚拟机中验证目标函数。

## 检查

仓库的 GitHub Actions 会对每次推送和拉取请求执行：

```bash
bash -n ccc.sh
shellcheck --severity=error ccc.sh
python3 -m unittest discover -s tests -v
```

当前 ShellCheck 仅阻止错误级问题。脚本包含较多历史代码，警告和风格问题应在不改变既有部署行为的前提下逐步处理。

回归测试需要 Linux、Bash、Python 3、Perl 和 OpenSSL，使用临时目录及模拟命令检查部署和证书失败路径，不执行真实部署或访问 ACME 服务。安装 Nginx 后，还会在本地临时端口验证 HTTP/HTTPS 的 `www` 跳转、路径和查询参数保留、主站代理及两个域名的 ACME 文件访问；未安装 Nginx 时跳过该项，CI 会安装并运行它。`.gitattributes` 固定 Shell 脚本使用 LF，避免 Windows 检出后在 Linux 上出现 CRLF 语法错误。

Ubuntu 集成检查在干净的 22.04 和 24.04 amd64 容器中实际安装监控工具、Docker Engine 和 CLI 插件，并以普通用户运行包含本地 Nginx HTTP/TLS 请求的回归测试。可在仓库根目录复现，例如：

```bash
docker run --rm -v "$PWD:/src:ro" -w /src ubuntu:24.04 bash tests/ubuntu-smoke.sh
```
