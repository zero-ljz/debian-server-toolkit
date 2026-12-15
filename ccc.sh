#!/bin/bash

# encoding=utf-8
# line ending=\n

# wget https://raw.githubusercontent.com/zero-ljz/debian-server-toolkit/main/ccc.sh
# bash ./ccc.sh

log() {
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" | "${sudo_cmd[@]}" tee -a /var/log/ccc_script.log
}

# Keep an existing swap device or fstab entry, including inactive swap partitions.
_configure_swap() (
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local file=/swapfile active configured size_mb stage answer
    active=$("${sudo_cmd[@]}" swapon --show=NAME --noheadings) || return 1
    configured=$(awk '$1 !~ /^#/ && $3 == "swap" {print $1; exit}' /etc/fstab) || return 1
    if [[ -n $active || -n $configured || -e $file || -L $file ]]; then return 0; fi

    echo '设置 Swap'
    read -r -t 5 -p '是否继续？ (y):' answer
    [[ $? == 142 || $answer == y ]] || return 0
    size_mb=$(awk '/^MemTotal:/ {print 2 * int($2 / 1024)}' /proc/meminfo) || return 1
    [[ $size_mb =~ ^[1-9][0-9]*$ ]] || return 1
    stage=$("${sudo_cmd[@]}" mktemp "${file}.XXXXXX") || return 1
    trap '"${sudo_cmd[@]}" rm -f -- "$stage"' EXIT
    if ! "${sudo_cmd[@]}" fallocate -l "${size_mb}M" "$stage"; then
        "${sudo_cmd[@]}" dd if=/dev/zero of="$stage" bs=1M count="$size_mb" status=none || return 1
    fi
    "${sudo_cmd[@]}" mkswap "$stage" || return 1
    # Publish exclusively; another invocation may already own /swapfile.
    "${sudo_cmd[@]}" ln -T -- "$stage" "$file" || return 1
    "${sudo_cmd[@]}" rm -- "$stage" || return 1
    if ! "${sudo_cmd[@]}" swapon "$file"; then
        "${sudo_cmd[@]}" rm -- "$file"
        return 1
    fi
    printf '\n%s none swap sw 0 0\n' "$file" | "${sudo_cmd[@]}" tee -a /etc/fstab >/dev/null || {
        printf 'Swap 已启用，请检查 /etc/fstab 的写入错误。\n' >&2
        return 1
    }
)

_enable_bbr() (
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local config=/etc/sysctl.d/99-ccc-bbr.conf stage previous_cc previous_qdisc
    previous_cc=$(sysctl -n net.ipv4.tcp_congestion_control) || return 1
    previous_qdisc=$(sysctl -n net.core.default_qdisc) || return 1
    stage=$("${sudo_cmd[@]}" mktemp "${config}.XXXXXX") || return 1
    trap '"${sudo_cmd[@]}" rm -f -- "$stage"' EXIT
    printf '%s\n' 'net.core.default_qdisc=fq' 'net.ipv4.tcp_congestion_control=bbr' |
        "${sudo_cmd[@]}" install -m 0644 /dev/stdin "$stage" || return 1
    if "${sudo_cmd[@]}" sysctl -p "$stage" && [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]] &&
        "${sudo_cmd[@]}" mv -fT -- "$stage" "$config"; then
        return 0
    fi
    "${sudo_cmd[@]}" sysctl -w "net.core.default_qdisc=$previous_qdisc" "net.ipv4.tcp_congestion_control=$previous_cc"
    return 1
)

system_init(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f _configure_swap _enable_bbr "${FUNCNAME[0]}"
        return
    fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)

    if [[ ! -d /run/systemd/system ]]; then
        printf 'system_init 需要已启动 systemd 的 Debian 或 Ubuntu 服务器。\n' >&2
        return 1
    fi

    echo -e "\n\n\n------------------------------安装必备组件 && 系统配置------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    echo -e "\n\n\n 配置语言"
    read -t 5 -p "是否继续？ (y):" answer
    if [[ "$answer" == "y" || $? -eq 142 ]]; then
        if ! command -v locale-gen >/dev/null; then
            "${sudo_cmd[@]}" apt-get update && "${sudo_cmd[@]}" apt-get install -y locales || return 1
        fi
        # dpkg-reconfigure locales
        # 启用一个区域设置
        "${sudo_cmd[@]}" sed -i '/^# zh_CN.UTF-8 UTF-8$/s/^#//' /etc/locale.gen
        # 生成区域设置
        "${sudo_cmd[@]}" locale-gen || return 1
        # 设置系统环境的默认区域
        "${sudo_cmd[@]}" update-locale LANG=zh_CN.UTF-8 || return 1
    fi

    echo -e "\n\n\n 配置时区"
    read -t 5 -p "是否继续？ (y):" answer
    if [[ "$answer" == "y" || $? -eq 142 ]]; then
        # dpkg-reconfigure tzdata
        "${sudo_cmd[@]}" timedatectl set-timezone Asia/Shanghai
    fi

    echo -e "\n\n\n 设置ssh 120*720=86400 24小时不断开连接"
    read -t 5 -p "是否继续？ (y):" answer
    if [[ "$answer" == "y" || $? -eq 142 ]]; then
        # ssh.socket can be listening before systemd creates ssh.service's RuntimeDirectory.
        if [[ ! -d /run/sshd ]]; then
            "${sudo_cmd[@]}" install -d -m 0755 -o root -g root /run/sshd || return 1
        fi
        local ssh_backup
        ssh_backup=$("${sudo_cmd[@]}" mktemp /etc/ssh/sshd_config-OLD-XXXXXXXX) || return 1
        "${sudo_cmd[@]}" cp -p /etc/ssh/sshd_config "$ssh_backup" || return 1
        if ! "${sudo_cmd[@]}" sed -i -e 's/^#\?TCPKeepAlive.*/TCPKeepAlive yes/' \
            -e 's/^#ClientAliveInterval 0$/ClientAliveInterval 120/' \
            -e 's/^#ClientAliveCountMax 3$/ClientAliveCountMax 720/' /etc/ssh/sshd_config ||
            ! "${sudo_cmd[@]}" /usr/sbin/sshd -t || ! "${sudo_cmd[@]}" systemctl try-reload-or-restart ssh.service; then
            "${sudo_cmd[@]}" cp -p "$ssh_backup" /etc/ssh/sshd_config
            return 1
        fi
    fi

    _configure_swap || return 1

    if [ ! -f "/etc/systemd/zram-generator.conf" ]; then
        echo -e "\n\n\n开启 ZRAM 内存压缩 (高并发服务器不建议开启)"
        read -t 5 -p "是否继续？ (y):" answer
        if [[ "$answer" == "y" || $? -eq 142 ]]; then
            "${sudo_cmd[@]}" apt update && "${sudo_cmd[@]}" apt install -y systemd-zram-generator
            "${sudo_cmd[@]}" tee /etc/systemd/zram-generator.conf <<EOF >/dev/null
[zram0]
zram-size = ram * 0.75
compression-algorithm = zstd
swap-priority = 100
EOF
            "${sudo_cmd[@]}" systemctl daemon-reload
            "${sudo_cmd[@]}" systemctl start systemd-zram-setup@zram0.service
            echo "ZRAM 配置完成，当前状态："
            "${sudo_cmd[@]}" swapon --show
        fi
    fi

    local congestion_control
    congestion_control=$(sysctl -n net.ipv4.tcp_congestion_control) || return 1
    if [[ $congestion_control != bbr ]]; then
        echo -e "\n\n\n启用 Google BBR"
        read -t 5 -p "是否继续？ (y):" answer
        if [[ $? == 142 || $answer == y ]]; then _enable_bbr || return 1; fi
    fi

    echo -e "\n\n\n 安装必备组件"
    read -t 5 -p "是否继续？ (y):" answer
    if [[ "$answer" == "y" || $? -eq 142 ]]; then
        "${sudo_cmd[@]}" apt -y install openssl aptitude telnet perl lsof
        "${sudo_cmd[@]}" apt -y install sqlite3 lua5.3
        "${sudo_cmd[@]}" apt install -y \
        curl \
        wget \
        git \
        vim \
        nano \
        htop \
        tmux \
        tree \
        unzip \
        zip \
        net-tools \
        dnsutils \
        ca-certificates \
        gnupg
    fi

}

install_python(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [version]"
        return
    fi
    
    echo -e "\n\n\n------------------------------安装 Python + pyenv + UV ------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    local version=${1:-3.10.11} # 3.12.10

    # sudo apt -y install python3 python3-pip python3-venv python3-dev python3-setuptools

    # debian编译依赖包集合
    "${sudo_cmd[@]}" apt-get update && "${sudo_cmd[@]}" apt-get install -y build-essential libssl-dev zlib1g-dev libbz2-dev libreadline-dev libsqlite3-dev wget curl llvm libncurses-dev xz-utils tk-dev libxml2-dev libxmlsec1-dev libffi-dev liblzma-dev uuid-dev || return 1
    # 安装pyenv
    curl https://pyenv.run | bash
    # 注入环境变量并写入 ~/.bashrc
    if ! grep -q "pyenv init" ~/.bashrc; then
        echo 'export PYENV_ROOT="$HOME/.pyenv"' >> ~/.bashrc
        echo 'export PATH="$HOME/.pyenv/bin:$PATH"' >> ~/.bashrc
        echo 'eval "$(pyenv init - bash)"' >> ~/.bashrc
        echo 'eval "$(pyenv virtualenv-init -)"' >> ~/.bashrc
    fi
    # 让当前脚本运行环境中临时生效，以便后续执行 pyenv 命令
    export PATH="$HOME/.pyenv/bin:$PATH"
    eval "$(pyenv init - bash)"
    eval "$(pyenv virtualenv-init -)"
    # 执行编译安装
    pyenv install ${version}
    pyenv global ${version}

    if read -t 5 -p "是否使用pypi中国大陆镜像源？ (y): " answer && [ "$answer" == "y" ]; then
        pip config set global.index-url https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple
    fi

    # 已过时
    # sudo apt install -y pipx
    # pipx ensurepath

    # 安装uv
    curl -LsSf https://astral.sh/uv/install.sh | sh
}

install_supervisor(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log

    echo -e "\n\n\n------------------------------安装 Supervisor 进程管理器------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return
    
    # 使用系统包管理器安装，避免现代操作系统上的 PEP 668 pip 全局安装限制
    "${sudo_cmd[@]}" apt-get update && "${sudo_cmd[@]}" apt-get install -y supervisor || return 1
    
    # 确保配置支持 *.ini 后缀，且是幂等的（避免多次运行脚本重复追加）
    if [ -f "/etc/supervisor/supervisord.conf" ]; then
        if ! grep -q '\*\.ini' /etc/supervisor/supervisord.conf; then
            "${sudo_cmd[@]}" sed -i 's|files = /etc/supervisor/conf.d/\*.conf|files = /etc/supervisor/conf.d/*.conf /etc/supervisor/conf.d/*.ini|g' /etc/supervisor/supervisord.conf
        fi
    fi
    
    "${sudo_cmd[@]}" systemctl daemon-reload || return 1
    "${sudo_cmd[@]}" systemctl enable --now supervisor || return 1
    "$message" "Supervisor 已通过 Systemd 成功启动并设置开机自启"
}

create_supervisor(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} app_name \"command\" working_dir"
        return
    fi

    local app_name="$1"
    local command="$2"
    local working_dir="${3:-"/usr/local/bin/"}"

    "${sudo_cmd[@]}" tee /etc/supervisor/conf.d/${app_name}.ini <<EOF >/dev/null
[program:${app_name}]
directory=${working_dir}
command=${command}
;user=root
autostart=true
autorestart=true       ; 如果进程终止,自动重启
;startsecs=10          ; 进程启动后等待n秒钟如果没有退出则视为启动成功
;priority=999          ; 启动优先级
stderr_logfile=/var/log/${app_name}.err
stdout_logfile=/var/log/${app_name}.log
;stdout_logfile_maxbytes=2MB
;stderr_logfile_maxbytes=2MB
;environment=CODENATION_ENV=prod,DEBUG=false,ENVIRONMENT=production
;numprocs=1            ; 启动进程数
;startretries=3        ; 启动重试次数
;process_name=%(program_name)s_%(process_num)02d
EOF

    # 重新读取配置文件
    "${sudo_cmd[@]}" supervisorctl reread
    # 应用更改
    "${sudo_cmd[@]}" supervisorctl update

    # supervisorctl restart ${app_name}
    # 重载配置和重启所有进程
    # supervisorctl reload
    # 重启匹配的命令行的进程
    # pkill -f 'supervisord -c /etc/supervisor/supervisord.conf'
}

create_service(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} app_name command working_dir"
        return
    fi

    local app_name="$1"
    local command="$2"
    local working_dir="${3:-"/usr/local/bin/"}"

    "${sudo_cmd[@]}" touch /etc/systemd/system/${app_name}.service
    "${sudo_cmd[@]}" chmod 755 /etc/systemd/system/${app_name}.service
    "${sudo_cmd[@]}" tee /etc/systemd/system/${app_name}.service <<EOF >/dev/null
[Unit]
Description=${app_name}
# 确保网络完全在线后再启动（比普通的 network.target 更稳，防止应用启动时因网络未就绪报错）
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
# 建议：如果应用不需要特殊系统权限，将 root 改为低权限用户（如 nobody）
User=root
WorkingDirectory=$working_dir
ExecStart=$command

# 核心续命三件套
Restart=always
RestartSec=5
# 防止程序死循环崩溃时无限重启把 CPU 飙满，如果 60 秒内重启超过 5 次则彻底停止
StartLimitIntervalSec=60
StartLimitBurst=5

[Install]
WantedBy=multi-user.target

EOF
}

# Ask APT to expand enabled .list and deb822 stanzas, including architecture filters.
_existing_docker_repo() {
    local distro=$1 suite=$2 arch=$3 targets uri repo existing='' compatible=0
    targets=$(apt-get indextargets --no-release-info --format '$(URI)') || return 1
    while IFS= read -r uri; do
        case "$uri" in
            https://download.docker.com/linux/*|https://mirrors.ustc.edu.cn/docker-ce/linux/*) ;;
            *) continue ;;
        esac
        repo=${uri%%/dists/*}
        if [[ $repo != */linux/"$distro" || $uri != "$repo/dists/$suite/"* ||
              ( -n $existing && $repo != "$existing" ) ]]; then
            printf 'Docker 软件源与当前系统或其他源冲突，请检查 APT 配置：%s\n' "$uri" >&2
            return 1
        fi
        existing=$repo
        if [[ $uri == "$repo/dists/$suite/stable/binary-$arch/Packages" ]]; then compatible=1; fi
    done <<< "$targets"
    if [[ -n $existing && $compatible == 0 ]]; then
        printf '已有 Docker 软件源缺少 stable/%s，请检查 APT 配置。\n' "$arch" >&2
        return 1
    fi
    printf '%s' "$existing"
}

install_docker() (
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f _existing_docker_repo "${FUNCNAME[0]}"
        return
    fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    
    local ID= VERSION_CODENAME= UBUNTU_CODENAME= suite arch
    # shellcheck source=/dev/null
    . /etc/os-release || return 1
    case "$ID" in
        ubuntu) suite=${UBUNTU_CODENAME:-$VERSION_CODENAME} ;;
        debian) suite=$VERSION_CODENAME ;;
        *) printf 'Docker 安装仅支持 Debian 和 Ubuntu。\n' >&2; return 1 ;;
    esac
    if [[ ! $suite =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
        printf '无法确定 %s 的 Docker APT 发行版代号。\n' "$ID" >&2
        return 1
    fi
    arch=$(dpkg --print-architecture) || return 1

    echo -e "\n\n\n------------------------------安装 Docker------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    # curl -fsSL https://get.docker.com -o get-docker.sh
    # sh get-docker.sh

    local host="download.docker.com"
    read -t 5 -p "是否使用中国大陆镜像？ (y): " answer && [ "$answer" == "y" ] && host="mirrors.ustc.edu.cn/docker-ce"

    local existing
    existing=$(_existing_docker_repo "$ID" "$suite" "$arch") || return 1
    if [[ -n $existing ]]; then
        printf '复用已配置的 Docker 软件源 %s\n' "$existing"
    else
        if [[ -e /etc/apt/sources.list.d/docker.list || -L /etc/apt/sources.list.d/docker.list ||
              -e /etc/apt/sources.list.d/docker.sources || -L /etc/apt/sources.list.d/docker.sources ]]; then
            printf '已有 Docker 源文件但未找到兼容的启用项，请检查 /etc/apt/sources.list.d。\n' >&2
            return 1
        fi
        "${sudo_cmd[@]}" apt-get update && "${sudo_cmd[@]}" apt-get -y install ca-certificates curl gnupg || return 1
        local repo="https://${host}/linux/${ID}"
        local keydir
        keydir=$(mktemp -d) || return 1
        trap 'rm -rf -- "$keydir"' EXIT
        curl -fsSL "${repo}/gpg" -o "$keydir/docker.asc" || return 1
        gpg --batch --dearmor -o "$keydir/docker.gpg" "$keydir/docker.asc" || return 1
        "${sudo_cmd[@]}" install -d -m 0755 /etc/apt/keyrings || return 1
        "${sudo_cmd[@]}" install -m 0644 "$keydir/docker.gpg" /etc/apt/keyrings/docker.gpg || return 1
        printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.gpg] %s %s stable\n' "$arch" "$repo" "$suite" |
            "${sudo_cmd[@]}" install -m 0644 /dev/stdin /etc/apt/sources.list.d/docker.list || return 1
    fi
    "${sudo_cmd[@]}" apt-get update && "${sudo_cmd[@]}" apt-get -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || return 1

    if read -t 5 -p "是否使用中国大陆注册表？ (y): " answer && [ "$answer" == "y" ]; then
        "${sudo_cmd[@]}" tee /etc/docker/daemon.json <<EOF >/dev/null
{
  "registry-mirrors": [
    "https://docker.1panel.live",
    "https://docker.1panel.dev",
    "https://docker.1ms.run",
    "https://docker.m.daocloud.io"
  ]
}
EOF
        # 备用 http://mirrors.ustc.edu.cn http://hub.daocloud.io
    fi
)

install_nodejs(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [version]"
        return
    fi
    
    echo -e "\n\n\n------------------------------安装 Nodejs + nvm + pnpm ------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    local version=${1:-24} # 22
    
    "${sudo_cmd[@]}" apt -y install npm
    # 使用版本管理器安装nodejs https://learn.microsoft.com/zh-cn/windows/dev-environment/javascript/nodejs-on-wsl?source=recommendations
    curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/master/install.sh | bash

    # 运行以下操作可以不用重启终端就能使用nvm
    export NVM_DIR="$HOME/.nvm"
    [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"  # This loads nvm
    [ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"  # This loads nvm bash_completion
    # 安装Nodejs 24 LTS
    nvm install ${version}
    nvm use ${version}

    # npm install -g yarn
    npm install -g pnpm

    # 查看全局包，并且只显示顶级包，而不会列出其依赖项
    #npm list -g --depth 0

    # npm config set registry https://registry.npmjs.org/
    # npm config set registry https://registry.npmmirror.com
}

_valid_domain_name(){
    local domain="${1:-}"
    [[ ${#domain} -le 253 && "$domain" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]]
}

_valid_www_domain(){
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ "$1" == [wW][wW][wW].* ]] || ! _valid_domain_name "www.$1"; then
        "$message" "ERROR: --www requires a primary domain without a www. prefix and room for that prefix."
        return 1
    fi
}

_certificate_covers_domains(){
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local certificate="$1" domain
    shift
    for domain in "$@"; do
        # x509 -checkhost 在不匹配时仍可能返回 0；verify 会正确返回失败。
        "${sudo_cmd[@]}" openssl verify -verify_hostname "$domain" -partial_chain \
            -trusted "$certificate" "$certificate" >/dev/null 2>&1 || return 1
    done
}

create_ssl() (
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f _valid_domain_name _valid_www_domain _certificate_covers_domains "${FUNCNAME[0]}"
        return
    fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} domain_name [--www]"
        printf '%s\n' "--www includes www.domain_name; existing www certificate coverage is preserved on renewal."
        return
    fi

    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || ! _valid_domain_name "$1" ||
        { [ "$#" -eq 2 ] && [ "$2" != "--www" ]; }; then
        printf '%s\n' "Usage: ${FUNCNAME} domain_name [--www]"
        return 1
    fi
    local domain_name="$1"
    local www=0
    if [ "${2:-}" = "--www" ]; then
        _valid_www_domain "$domain_name" || return 1
        www=1
    fi
    local acme_dir="/var/www/challenges/${domain_name}/"
    local SSL_DIR="/var/ssl"
    local ACCOUNT_KEY="$SSL_DIR/account.key"
    local DOMAIN_KEY="$SSL_DIR/${domain_name}.key"
    local DOMAIN_FULLCHAIN_CRT="$SSL_DIR/${domain_name}.fullchain.crt"
    local DOMAIN_CSR="$SSL_DIR/${domain_name}.csr"

    # 读取 SAN 而非校验证书有效期，过期证书也不能在续期时丢失 www。
    local existing_san
    if "${sudo_cmd[@]}" test -s "$DOMAIN_FULLCHAIN_CRT" &&
        existing_san=$("${sudo_cmd[@]}" openssl x509 -noout -ext subjectAltName -in "$DOMAIN_FULLCHAIN_CRT" 2>/dev/null); then
        if printf '%s\n' "$existing_san" | tr ', \t\r\n' '\n' | grep -Fxiq -- "DNS:www.${domain_name}"; then
            www=1
        fi
    fi
    local -a domains=("$domain_name")
    local subject_alt_name="DNS:${domain_name}"
    if [ "$www" -eq 1 ]; then
        _valid_www_domain "$domain_name" || return 1
        domains+=("www.${domain_name}")
        subject_alt_name+=",DNS:www.${domain_name}"
    fi

    if [ "${CRON_EXECUTION:-}" = "1" ] && "${sudo_cmd[@]}" test -s "$DOMAIN_FULLCHAIN_CRT" &&
        "${sudo_cmd[@]}" openssl x509 -checkend 2592000 -noout -in "$DOMAIN_FULLCHAIN_CRT" >/dev/null 2>&1 &&
        _certificate_covers_domains "$DOMAIN_FULLCHAIN_CRT" "${domains[@]}"; then
        return 0
    fi

    local -a nginx_command
    if command -v docker >/dev/null 2>&1 && "${sudo_cmd[@]}" docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'nginx1'; then
        nginx_command=("${sudo_cmd[@]}" docker exec nginx1 nginx)
    elif command -v nginx >/dev/null 2>&1; then
        nginx_command=("${sudo_cmd[@]}" nginx)
    else
        "$message" "ERROR: No running nginx1 container or host nginx found; cannot reload the certificate."
        return 1
    fi

    "${sudo_cmd[@]}" install -d -m 0755 -o root -g root "$SSL_DIR" "$acme_dir" || return 1
    local work_dir
    work_dir=$("${sudo_cmd[@]}" mktemp -d "$SSL_DIR/.acme-${domain_name}.XXXXXX") || return 1
    # root 创建的 0700 临时目录，避免执行其他用户预先放置的程序。
    trap '"${sudo_cmd[@]}" rm -rf -- "$work_dir"' EXIT
    local ACME_TINY="$work_dir/acme_tiny.py"
    local TMP_FULLCHAIN_CRT="$work_dir/fullchain.crt"

    # 先生成完整密钥再以硬链接发布；并发申请也不会覆盖已有密钥。
    local key bits
    for key in "$ACCOUNT_KEY" "$DOMAIN_KEY"; do
        if ! "${sudo_cmd[@]}" test -e "$key"; then
            bits=2048
            [ "$key" = "$ACCOUNT_KEY" ] && bits=4096
            "${sudo_cmd[@]}" openssl genrsa -out "$work_dir/new.key" "$bits" || return 1
            "${sudo_cmd[@]}" chmod 600 "$work_dir/new.key" || return 1
            "${sudo_cmd[@]}" ln -- "$work_dir/new.key" "$key" || { "${sudo_cmd[@]}" test -s "$key" || return 1; }
            "${sudo_cmd[@]}" rm -- "$work_dir/new.key" || return 1
        fi
        "${sudo_cmd[@]}" openssl pkey -in "$key" -noout >/dev/null || return 1
    done

    "$message" "Generate CSR..."
    "${sudo_cmd[@]}" openssl req -new -sha256 -key "$DOMAIN_KEY" -subj "/" \
        -addext "subjectAltName=${subject_alt_name}" -out "$work_dir/domain.csr" || return 1
    "${sudo_cmd[@]}" install -m 0644 "$work_dir/domain.csr" "$DOMAIN_CSR" || return 1
    if ! "${sudo_cmd[@]}" wget --quiet -O "$ACME_TINY" https://raw.githubusercontent.com/diafygi/acme-tiny/master/acme_tiny.py; then
        "$message" "ERROR: ACME client download failed; no client executed."
        return 1
    fi
    # 同时检查签发程序和证书写入的状态；挑战文件需能被 Nginx 读取。
    if ! (set -o pipefail
        "${sudo_cmd[@]}" sh -c 'umask 022; exec /usr/bin/python3 "$@"' sh "$ACME_TINY" \
            --account-key "$ACCOUNT_KEY" --csr "$work_dir/domain.csr" --acme-dir "$acme_dir" |
            "${sudo_cmd[@]}" tee "$TMP_FULLCHAIN_CRT" >/dev/null
    ); then
        "$message" "ERROR: SSL generation failed; existing certificate preserved."
        return 1
    fi
    "${sudo_cmd[@]}" openssl x509 -checkend 0 -noout -in "$TMP_FULLCHAIN_CRT" >/dev/null || return 1
    if ! _certificate_covers_domains "$TMP_FULLCHAIN_CRT" "${domains[@]}"; then
        "$message" "ERROR: Certificate does not cover all requested domains or is invalid; existing certificate preserved."
        return 1
    fi
    local cert_public_key domain_public_key
    cert_public_key=$("${sudo_cmd[@]}" openssl x509 -pubkey -noout -in "$TMP_FULLCHAIN_CRT") || return 1
    domain_public_key=$("${sudo_cmd[@]}" openssl pkey -pubout -in "$DOMAIN_KEY") || return 1
    if [ "$cert_public_key" != "$domain_public_key" ]; then
        "$message" "ERROR: Certificate does not match the domain key."
        return 1
    fi

    local had_certificate=0
    if "${sudo_cmd[@]}" test -e "$DOMAIN_FULLCHAIN_CRT"; then
        "${sudo_cmd[@]}" cp -p -- "$DOMAIN_FULLCHAIN_CRT" "$work_dir/previous.crt" || return 1
        had_certificate=1
    fi
    "${sudo_cmd[@]}" chmod 644 "$TMP_FULLCHAIN_CRT" || return 1
    "${sudo_cmd[@]}" mv -f -- "$TMP_FULLCHAIN_CRT" "$DOMAIN_FULLCHAIN_CRT" || return 1
    if ! "${nginx_command[@]}" -t || ! "${nginx_command[@]}" -s reload; then
        if [ "$had_certificate" -eq 1 ]; then
            if ! "${sudo_cmd[@]}" mv -f -- "$work_dir/previous.crt" "$DOMAIN_FULLCHAIN_CRT"; then
                trap - EXIT
                "$message" "ERROR: Reload and restore failed; recover the previous certificate from $work_dir/previous.crt."
                return 1
            fi
        else
            "${sudo_cmd[@]}" rm -f -- "$DOMAIN_FULLCHAIN_CRT" || return 1
        fi
        "$message" "ERROR: Nginx validation/reload failed; renewal is not complete."
        return 1
    fi

    # 只有通过固定脚本入口执行时，该路径才可供 cron 再次调用。
    if [[ ${BASH_SOURCE[0]:-} != "$0" || ${_ccc_ssl_entry:-} != "$0" ]]; then
        "$message" "证书已安装，Nginx 已重载。请通过固定路径的脚本执行 create_ssl 以登记自动续期。"
        return 0
    fi
    local current_script
    current_script=$(readlink -f -- "$0") || return 1
    # 签发并重载成功后才登记定时任务，路径中的空格使用 shell 转义。
    if [[ "$current_script" == *$'\n'* || "$current_script" == *%* ]]; then
        "$message" "ERROR: Certificate installed, but cron cannot use a script path containing a newline or %."
        return 1
    fi
    local cron_job cron_contents updated_cron
    printf -v cron_job '15 3 * * * CRON_EXECUTION=1 bash %q create_ssl %q' "$current_script" "$domain_name"
    [ "$www" -eq 1 ] && cron_job+=" --www"
    cron_job+=" # ccc:ssl ${domain_name}"
    if ! cron_contents=$("${sudo_cmd[@]}" sh -c 'LC_ALL=C crontab -l 2>"$1"' sh "$work_dir/cron.err"); then
        if ! "${sudo_cmd[@]}" grep -q '^no crontab for ' "$work_dir/cron.err"; then
            "$message" "ERROR: Certificate installed, but the existing crontab could not be read; no cron changes made."
            return 1
        fi
        cron_contents=""
    fi
    # 按主域名替换本工具的任务，兼容旧版无标记的每日任务及脚本路径变更。
    updated_cron=$(printf '%s\n' "$cron_contents" | awk -v domain="$domain_name" '
        function ends_with(line, suffix) {
            return length(line) >= length(suffix) && substr(line, length(line) - length(suffix) + 1) == suffix
        }
        ends_with($0, " # ccc:ssl " domain) { next }
        index($0, "15 3 * * * CRON_EXECUTION=1 bash ") == 1 &&
            (ends_with($0, " create_ssl " domain) || ends_with($0, " create_ssl " domain " --www")) { next }
        { print }
    ') || return 1
    updated_cron="${updated_cron:+${updated_cron}$'\n'}${cron_job}"
    if [ "$updated_cron" != "$cron_contents" ]; then
        printf '%s\n' "$updated_cron" | "${sudo_cmd[@]}" crontab - || return 1
    fi
    "$message" "Certificate installed and Nginx reloaded. Enable HTTPS: run enable_https ${domain_name} [--no-redirect]"
)

create_proxy(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f _valid_domain_name _valid_www_domain "${FUNCNAME[0]}"
        return
    fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} domain_name local_port|upstream_url [--www]"
        printf '%s\n' "Examples: ${FUNCNAME} proxy.example.com 1234 | ${FUNCNAME} proxy.example.com https://example.com"
        printf '%s\n' "Upstream: http(s)://hostname[:port] (no path); bare hostnames default to HTTPS."
        printf '%s\n' "--www adds www.domain_name and redirects it to domain_name with HTTP 301."
        return
    fi

    if [ "$#" -lt 2 ] || [ "$#" -gt 3 ] || ! _valid_domain_name "$1" || [ -z "$2" ] ||
        { [ "$#" -eq 3 ] && [ "$3" != "--www" ]; }; then
        printf '%s\n' "Usage: ${FUNCNAME} domain_name local_port|upstream_url [--www]"
        return 1
    fi

    local domain_name="$1"
    local target="$2"
    local www=0
    if [ "${3:-}" = "--www" ]; then
        _valid_www_domain "$domain_name" || return 1
        www=1
    fi
    local upstream_url upstream_host upstream_port
    local proxy_host='$host'
    local proxy_ssl_config=""

    if [[ "$target" =~ ^[0-9]+$ ]]; then
        upstream_port="$target"
        upstream_url="http://127.0.0.1:${upstream_port}"
    else
        # 未指定协议的远程域名默认使用 HTTPS。
        [[ "$target" == *://* ]] || target="https://${target}"
        local upstream_pattern='^(https?)://([a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?)(:([0-9]+))?/?$'
        if [[ ! "$target" =~ $upstream_pattern ]]; then
            "$message" "ERROR: Upstream must be a local port or http(s)://hostname[:port] without a path."
            return 1
        fi
        upstream_host="${BASH_REMATCH[2]}"
        upstream_port="${BASH_REMATCH[5]}"
        upstream_url="${target%/}"
        proxy_host="${upstream_host}${upstream_port:+:${upstream_port}}"
        if [[ "$upstream_url" == https://* ]]; then
            # TLS SNI 只包含主机名，不包含端口。
            proxy_ssl_config="
        proxy_ssl_server_name on;
        proxy_ssl_name ${upstream_host};"
        fi
    fi

    if [ -n "$upstream_port" ]; then
        if [ "${#upstream_port}" -gt 5 ] || (( 10#$upstream_port < 1 || 10#$upstream_port > 65535 )); then
            "$message" "ERROR: Upstream port must be between 1 and 65535."
            return 1
        fi
    fi

    local config_file="/etc/nginx/conf.d/${domain_name}.conf"
    local backup_file=""
    # 先备份，兼容直接在 conf.d 目录中执行；备份不参与 Nginx 配置加载。
    if "${sudo_cmd[@]}" test -e "$config_file"; then
        backup_file=$("${sudo_cmd[@]}" mktemp "${config_file}.bak.XXXXXX") || return 1
        if ! "${sudo_cmd[@]}" cp -p -- "$config_file" "$backup_file"; then
            "${sudo_cmd[@]}" rm -f -- "$backup_file"
            "$message" "ERROR: Could not back up ${config_file}; no changes made."
            return 1
        fi
    fi

    cat >"${domain_name}.conf" <<EOF || return 1
# 反向代理配置

# 引入 upstream 配置
#include upstream.conf;

# 定义反向代理
# ccc:proxy ${domain_name}
server {
    listen 80;
    listen  [::]:80;
    server_name ${domain_name};

    # 日志记录
    access_log /var/log/nginx/${domain_name}.access.log;
    error_log /var/log/nginx/${domain_name}.error.log;

    # SSL/TLS 配置
    # listen 443 ssl;
    # listen [::]:443 ssl;
    # ssl_certificate /var/ssl/${domain_name}.fullchain.crt;
    # ssl_certificate_key /var/ssl/${domain_name}.key;
    # ssl_protocols TLSv1.2 TLSv1.3;

    # 申请证书需要用到的配置
    location /.well-known/acme-challenge/ {
        alias /var/www/challenges/${domain_name}/;
        try_files \$uri =404;
    }

    location / {
        # if (\$scheme = http ) {
        #     return 301 https://\$host\$request_uri;
        # }

        # 设置代理缓存
        #proxy_cache my_cache;
        #proxy_cache_valid 200 10m;

        #add_header Content-Security-Policy upgrade-insecure-requests;
        proxy_http_version 1.1;
        proxy_pass_header Server;
        proxy_set_header X-Forwarded-Host \$server_name;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Host ${proxy_host};
        proxy_redirect off;
        proxy_pass ${upstream_url};${proxy_ssl_config}

        # WebSocket 转发支持
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";

        # wordpress容器需要设置
        # proxy_redirect off;

        # 安全配置
        # 设置请求头
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }

    # 设置请求大小限制
    # client_max_body_size 10m;

    # 设置连接超时
    # proxy_connect_timeout 5s;
    # proxy_read_timeout 10s;

    # 健康检查
    # check interval=30s rise=2 fall=3 timeout=5s;

    # 防止直接访问代理
    # deny all;
}

EOF

    if [ "$www" -eq 1 ]; then
        cat >>"${domain_name}.conf" <<EOF || return 1
# ccc:www ${domain_name}
server {
    listen 80;
    listen [::]:80;
    server_name www.${domain_name};

    # listen 443 ssl;
    # listen [::]:443 ssl;
    # ssl_certificate /var/ssl/${domain_name}.fullchain.crt;
    # ssl_certificate_key /var/ssl/${domain_name}.key;
    # ssl_protocols TLSv1.2 TLSv1.3;

    location /.well-known/acme-challenge/ {
        alias /var/www/challenges/${domain_name}/;
        try_files \$uri =404;
    }

    location / {
        return 301 http://${domain_name}\$request_uri;
    }
}
EOF
    fi

    if ! "${sudo_cmd[@]}" test "./${domain_name}.conf" -ef "$config_file"; then
        "${sudo_cmd[@]}" cp -- "./${domain_name}.conf" "$config_file" || return 1
    fi

    local host_nginx=0 container_nginx=0 validation_failed=0
    # 所有可用实例校验通过后才重载，防止部分实例先加载了待回滚配置。
    if command -v nginx >/dev/null 2>&1; then
        host_nginx=1
        "${sudo_cmd[@]}" nginx -t || validation_failed=1
    fi
    if command -v docker >/dev/null 2>&1 && "${sudo_cmd[@]}" docker ps --format '{{.Names}}' | grep -qx 'nginx1'; then
        container_nginx=1
        "${sudo_cmd[@]}" docker exec nginx1 nginx -t || validation_failed=1
    fi
    if [ "$validation_failed" -eq 1 ]; then
        if [ -n "$backup_file" ]; then
            if ! "${sudo_cmd[@]}" cp -p -- "$backup_file" "$config_file"; then
                "$message" "ERROR: Nginx validation and restore failed. Restore ${config_file} from ${backup_file} manually."
                return 1
            fi
        elif ! "${sudo_cmd[@]}" rm -f -- "$config_file"; then
            "$message" "ERROR: Nginx validation failed; remove ${config_file} manually."
            return 1
        fi
        "$message" "ERROR: Nginx validation failed; previous config restored (new config removed on first creation)."
        return 1
    fi
    if [ "$host_nginx" -eq 1 ]; then "${sudo_cmd[@]}" nginx -s reload || return 1; fi
    if [ "$container_nginx" -eq 1 ]; then "${sudo_cmd[@]}" docker exec nginx1 nginx -s reload || return 1; fi
    return 0
}

enable_https(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f _valid_domain_name _certificate_covers_domains "${FUNCNAME[0]}"
        return
    fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} domain_name [--no-redirect]"
        printf '%s\n' "Enable HTTPS and redirect HTTP to HTTPS by default; --no-redirect disables the redirect."
        printf '%s\n' "For --www sites, www always redirects to the primary domain; --no-redirect preserves the request scheme."
        return
    fi
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || { [ "$#" -eq 2 ] && [ "$2" != "--no-redirect" ]; }; then
        printf '%s\n' "Usage: ${FUNCNAME} domain_name [--no-redirect]"
        return 1
    fi

    local domain_name="$1"
    if ! _valid_domain_name "$domain_name"; then
        "$message" "ERROR: Invalid domain name."
        return 1
    fi
    local config_file="/etc/nginx/conf.d/${domain_name}.conf"
    local certificate="/var/ssl/${domain_name}.fullchain.crt"
    local private_key="/var/ssl/${domain_name}.key"
    local redirect=1
    [ "${2:-}" = "--no-redirect" ] && redirect=0

    if ! "${sudo_cmd[@]}" test -f "$config_file"; then
        "$message" "ERROR: Config not found: ${config_file}"
        return 1
    fi
    if ! "${sudo_cmd[@]}" test -s "$certificate" || ! "${sudo_cmd[@]}" test -s "$private_key"; then
        "$message" "ERROR: Certificate or private key missing/empty. Run create_ssl ${domain_name} first."
        return 1
    fi

    # 优先使用 deploy_nginx 创建的容器，否则使用宿主机 Nginx。
    local -a nginx_command
    if command -v docker >/dev/null 2>&1 && "${sudo_cmd[@]}" docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'nginx1'; then
        nginx_command=("${sudo_cmd[@]}" docker exec nginx1 nginx)
    elif command -v nginx >/dev/null 2>&1; then
        nginx_command=("${sudo_cmd[@]}" nginx)
    else
        "$message" "ERROR: No running nginx1 container or host nginx executable found."
        return 1
    fi

    local temp_file backup_file
    temp_file=$(mktemp) || return 1
    # 处理 TLS 和完整的三行跳转块；跳转统一放入 location /，保留 HTTP ACME 验证。
    # 兼容旧模板中 server 层的跳转块，并补齐 IPv6 监听。
    # 兼容旧的单 server 模板；双 server 配置必须带主站及 www 标记。
    if ! "${sudo_cmd[@]}" awk -v domain="$domain_name" -v redirect="$redirect" '
        function clean(line) {
            sub(/^[[:space:]]*#[[:space:]]*/, "", line)
            sub(/^[[:space:]]*/, "", line)
            sub(/[[:space:]]*$/, "", line)
            return line
        }
        function uncomment(line) {
            sub(/#[ \t]?/, "", line)
            return line
        }
        BEGIN {
            settings["listen 443 ssl;"] = 1
            settings["listen [::]:443 ssl;"] = 1
            settings["ssl_certificate /var/ssl/" domain ".fullchain.crt;"] = 1
            settings["ssl_certificate_key /var/ssl/" domain ".key;"] = 1
            settings["ssl_protocols TLSv1.2 TLSv1.3;"] = 1
        }
        FNR == NR {
            if (clean($0) == "server {") first_server++
            if (clean($0) == "listen [::]:443 ssl;") ipv6[first_server]++
            next
        }
        {
            line = clean($0)
            if (line == "ccc:proxy " domain || line == "ccc:www " domain) {
                if (pending != "") exit 1
                pending = line
                print "# " line
                next
            }
            if (pending != "" && line != "server {") exit 1
            if (line == "server {") {
                servers++
                if (servers > 2) exit 1
                markers[servers] = pending
                pending = ""
            }
            if (line ~ /^server_name /) {
                expected = servers == 1 ? domain : "www." domain
                if (line != "server_name " expected ";") exit 1
                names[servers]++
            }
            if (line in settings) {
                seen[servers, line]++
                $0 = uncomment($0)
            }
            if (line == "listen 443 ssl;" && !ipv6[servers]) {
                print $0
                print "    listen [::]:443 ssl;"
                seen[servers, "listen [::]:443 ssl;"]++
                next
            }
            if (line == "if ($scheme = http ) {") {
                if (servers != 1) exit 1
                redirects++
                if ((getline action) != 1 || clean(action) != "return 301 https://$host$request_uri;") exit 1
                if ((getline closing) != 1 || clean(closing) != "}") exit 1
                next
            }
            if (servers == 2 && line ~ /^return /) exit 1
            if (line == "location /.well-known/acme-challenge/ {") challenges[servers]++
            if (line == "alias /var/www/challenges/" domain "/;") aliases[servers]++
            if (line == "location / {") {
                locations[servers]++
                print
                if (servers == 1) {
                    prefix = redirect ? "        " : "        # "
                    print prefix "if ($scheme = http ) {"
                    print prefix "    return 301 https://$host$request_uri;"
                    print prefix "}"
                } else {
                    # www 只允许 location / 内的完整跳转块，避免拦截 ACME。
                    if ((getline action) != 1) exit 1
                    action = clean(action)
                    if (action != "return 301 http://" domain "$request_uri;" &&
                        action != "return 301 https://" domain "$request_uri;" &&
                        action != "return 301 $scheme://" domain "$request_uri;") exit 1
                    if ((getline closing) != 1 || clean(closing) != "}") exit 1
                    www_redirects++
                    print "        return 301 " (redirect ? "https" : "$scheme") "://" domain "$request_uri;"
                    print closing
                }
                next
            }
            print
        }
        END {
            if (servers < 1 || servers > 2 || redirects != 1 || pending != "") exit 1
            if (servers == 1 && markers[1] != "" && markers[1] != "ccc:proxy " domain) exit 1
            if (servers == 2 && (markers[1] != "ccc:proxy " domain ||
                                markers[2] != "ccc:www " domain || www_redirects != 1)) exit 1
            for (server = 1; server <= servers; server++) {
                for (setting in settings) if (seen[server, setting] != 1) exit 1
                if (names[server] != 1 || locations[server] != 1) exit 1
                if (servers == 2 && (challenges[server] != 1 || aliases[server] != 1)) exit 1
            }
        }
    ' "$config_file" "$config_file" > "$temp_file"; then
        rm -f -- "$temp_file"
        "$message" "ERROR: Config does not match the create_proxy HTTPS template; no changes made."
        return 1
    fi

    local -a domains=("$domain_name")
    if grep -Fxq -- "# ccc:www ${domain_name}" "$temp_file"; then
        domains+=("www.${domain_name}")
    fi
    if ! _certificate_covers_domains "$certificate" "${domains[@]}"; then
        rm -f -- "$temp_file"
        "$message" "ERROR: Certificate is invalid or does not cover all site domains. Run create_ssl ${domain_name} with --www for a www site."
        return 1
    fi

    # 备份不以 .conf 结尾，避免被 Nginx 当作站点配置加载。
    if ! backup_file=$("${sudo_cmd[@]}" mktemp "${config_file}.bak.XXXXXX"); then
        rm -f -- "$temp_file"
        return 1
    fi
    if ! "${sudo_cmd[@]}" cp -p -- "$config_file" "$backup_file"; then
        rm -f -- "$temp_file"
        "${sudo_cmd[@]}" rm -f -- "$backup_file"
        "$message" "ERROR: Could not back up ${config_file}; no changes made."
        return 1
    fi

    if ! "${sudo_cmd[@]}" cp -- "$temp_file" "$config_file" || ! "${nginx_command[@]}" -t || ! "${nginx_command[@]}" -s reload; then
        rm -f -- "$temp_file"
        if "${sudo_cmd[@]}" cp -p -- "$backup_file" "$config_file"; then
            "$message" "ERROR: HTTPS activation failed; original config restored from ${backup_file}."
        else
            "$message" "ERROR: HTTPS activation and restore failed. Restore ${config_file} from ${backup_file} manually."
        fi
        return 1
    fi

    rm -f -- "$temp_file"
    "$message" "HTTPS enabled for ${domain_name}. Backup: ${backup_file}"
}

_deploy_database_container() (
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    local container="$1" volume="$2" password_file="$3" password_variable="$4"
    shift 4
    local password password_temp=""
    trap '[ -z "$password_temp" ] || rm -f -- "$password_temp"' EXIT

    "${sudo_cmd[@]}" docker info >/dev/null || return 1
    if "${sudo_cmd[@]}" docker container inspect "$container" >/dev/null 2>&1; then
        "$message" "ERROR: Container $container already exists; its data and saved password were preserved."
        return 1
    fi
    if [ -e "$password_file" ]; then
        if [ ! -f "$password_file" ] || [ ! -s "$password_file" ]; then
            "$message" "ERROR: $password_file must contain the existing database password."
            return 1
        fi
        password=$(cat -- "$password_file") || return 1
        if [ -z "$password" ] || [[ "$password" == *$'\n'* || "$password" == *$'\r'* ]]; then
            "$message" "ERROR: $password_file must contain one non-empty password line."
            return 1
        fi
    elif "${sudo_cmd[@]}" docker volume inspect "$volume" >/dev/null 2>&1; then
        "$message" "ERROR: Volume $volume already exists. Restore its original password in $password_file before redeploying."
        return 1
    else
        password=$(openssl rand -hex 16) || return 1
        password_temp=$(mktemp "${password_file}.tmp.XXXXXX") || return 1
        printf '%s\n' "$password" > "$password_temp" || return 1
        # 初始化数据前持久保存新密码，失败重试仍可复用；绝不覆盖已有文件。
        if ! ln -- "$password_temp" "$password_file"; then
            "$message" "ERROR: Could not save $password_file without overwriting an existing file; deployment stopped."
            return 1
        fi
    fi

    "${sudo_cmd[@]}" docker network inspect network1 >/dev/null 2>&1 || "${sudo_cmd[@]}" docker network create network1 || return 1
    "${sudo_cmd[@]}" docker volume create "$volume" >/dev/null || return 1
    "${sudo_cmd[@]}" docker run -d --name "$container" --restart=always --network network1 \
        --env "${password_variable}=${password}" "$@"
)

deploy_mysql(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f _deploy_database_container "${FUNCNAME[0]}"
        return
    fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [port]"
        return
    fi
    
    local port=${1:-3306}
    "$message" "安装 MySQL"
    # docker run -dp ${port}:3306 --name mysql1 --restart=always --network network1 --network-alias mysql -v mysql-data:/var/lib/mysql \
    # -e MYSQL_ROOT_PASSWORD=${MYSQL_ROOT_PASSWORD} \
    # -e TZ=Asia/Shanghai \
    # -e MYSQL_USER=user1 \
    # -e MYSQL_PASSWORD=123 \
    # -e MYSQL_DATABASE=db1 \
    # -e MYSQL_CHARSET=utf8mb4 \
    # -e MYSQL_COLLATION=utf8mb4_unicode_ci \
    # mysql:5.7-debian \
    # --character-set-server=utf8mb4 \
    # --collation-server=utf8mb4_unicode_ci

    _deploy_database_container mysql1 mysql-data MYSQL_ROOT_PASSWORD.txt MARIADB_ROOT_PASSWORD \
        -p "${port}:3306" \
        --network-alias mysql \
        -v mysql-data:/var/lib/mysql \
        --env TZ=Asia/Shanghai \
        --env MARIADB_USER=user1 \
        --env MARIADB_PASSWORD=123 \
        --env MARIADB_DATABASE=db1 \
        --env MARIADB_CHARSET=utf8mb4 \
        --env MARIADB_COLLATION=utf8mb4_unicode_ci \
        mariadb:10.6-jammy \
        --character-set-server=utf8mb4 \
        --collation-server=utf8mb4_unicode_ci || return 1

    # 旧版本
    # docker exec -it mysql1 sed -i -E 's/max_connections(\s*)= [0-9]+/max_connections\1= 1000/g' /etc/mysql/my.cnf
    # docker exec -it mysql1 sed -i -E 's/wait_timeout(\s*)= [0-9]+/wait_timeout\1= 86400/g' /etc/mysql/my.cnf

    "${sudo_cmd[@]}" docker exec mysql1 sed -i -E 's/max_connections(\s*)= [0-9]+/max_connections\1= 1000/g' /etc/mysql/mariadb.conf.d/50-server.cnf || return 1
    "${sudo_cmd[@]}" docker exec mysql1 sed -i -E 's/wait_timeout(\s*)= [0-9]+/wait_timeout\1= 86400/g' /etc/mysql/mariadb.conf.d/50-server.cnf
}

create_database(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f _valid_domain_name "${FUNCNAME[0]}"
        return
    fi
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} domain_name"
        return
    fi
    
    if [ "$#" -ne 1 ] || ! _valid_domain_name "$1"; then
        "$message" "ERROR: Provide one valid domain name."
        return 1
    fi
    local domain_name="$1" MYSQL_ROOT_PASSWORD
    MYSQL_ROOT_PASSWORD=$(cat MYSQL_ROOT_PASSWORD.txt) || return 1
    [ -n "$MYSQL_ROOT_PASSWORD" ] || return 1

    # 将创建数据库的sql语句写入sql文件并通过-i参数和<输入重定向符号传递给容器内的命令执行
    local db_password
    db_password=$(openssl rand -hex 16) || return 1
    local db_user=${domain_name//./_}
    if [ "${#db_user}" -gt 61 ]; then
        "$message" "ERROR: The generated database name exceeds MariaDB's 64-character limit."
        return 1
    fi
    
    cat >"${domain_name}.sql" <<EOF || return 1
CREATE DATABASE \`${db_user}_db\`
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;
CREATE USER '${db_user}'@'%' IDENTIFIED BY '${db_password}';
GRANT ALL PRIVILEGES ON \`${db_user}_db\`.* TO '${db_user}'@'%';
FLUSH PRIVILEGES;
EOF

    local cmd
    printf -v cmd 'mysql -h 127.0.0.1 -P 3306 -u root --password=%q < %q' "$MYSQL_ROOT_PASSWORD" "${domain_name}.sql"
    "$message" "请执行${cmd}创建数据库和用户 mysql://${db_user}:${db_password}@mysql:3306/${db_user}_db"
    "$message" "在容器内创建需执行 sudo docker exec -i mysql1 ${cmd}"
}

deploy_redis(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [port]"
        return
    fi
    
    local port=${1:-6379}
    "${sudo_cmd[@]}" docker network inspect network1 >/dev/null 2>&1 || "${sudo_cmd[@]}" docker network create network1

    "${sudo_cmd[@]}" mkdir -p /opt/redis1
    "${sudo_cmd[@]}" chmod 777 /opt/redis1
    "$message" "安装 Redis"
    "${sudo_cmd[@]}" docker run -dp "${port}:6379" \
        --name redis1 \
        --restart=always \
        --network network1 \
        --network-alias redis \
        -v /opt/redis1:/data \
        -e TZ=Asia/Shanghai \
        redis:7.2-bookworm \
        redis-server --save 60 1 --loglevel warning --requirepass "123qweQ!"
    # 传给redis服务器的启动参数：若每60秒至少有一个键被修改了1次，就将数据持久化到磁盘，只记录警告及更高级别的日志
    # 连接字符串
    # redis://default:123qweQ!@localhost:6379/0
    # 连接方式：redis-cli
    # docker run -it --network redis --rm redis redis-cli -h redis1
}

deploy_postgres(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f _deploy_database_container "${FUNCNAME[0]}"
        return
    fi
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [port]"
        return
    fi
    
    local port=${1:-5432}
    "$message" "安装 PostgreSQL"
    _deploy_database_container postgres1 postgre-data PGSQL_ROOT_PASSWORD.txt POSTGRES_PASSWORD \
        -p "${port}:5432" \
        --network-alias postgres \
        -e TZ=Asia/Shanghai \
        -e POSTGRES_USER=postgres \
        -e POSTGRES_DB=postgres \
        -e POSTGRES_INITDB_ARGS="--encoding=UTF8 --locale=C" \
        -e PGDATA=/var/lib/postgresql/data \
        -v postgre-data:/var/lib/postgresql/data \
        postgres:16-bookworm -c shared_buffers=256MB -c max_connections=200
}

deploy_rabbitmq(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [port]"
        return
    fi
    
    local port=${1:-5672}
    "${sudo_cmd[@]}" docker network inspect network1 >/dev/null 2>&1 || "${sudo_cmd[@]}" docker network create network1

    "$message" "安装 RabbitMQ"
    "${sudo_cmd[@]}" docker run -dp "${port}:5672" -p 15672:15672 \
        --name rabbitmq1 \
        --restart=always \
        --network network1 \
        --network-alias rabbitmq \
        -e TZ=Asia/Shanghai \
        -e RABBITMQ_DEFAULT_USER=user1 \
        -e RABBITMQ_DEFAULT_PASS=123qwe123@ \
        rabbitmq
}

create_default_vhost(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    "${sudo_cmd[@]}" mkdir -p /var/www/html
    "${sudo_cmd[@]}" touch /var/www/html/index.html
    "${sudo_cmd[@]}" chmod 755 /var/www/html/index.html
    "${sudo_cmd[@]}" tee /var/www/html/index.html <<EOF >/dev/null
<!DOCTYPE html>
<html lang="zh-Hans">
<head>
    <meta charset="UTF-8">
    <link rel="icon" href="data:,">
    <title>404 Not Found</title>
</head>
<body>
    <center><h1>404 未找到站点</h1></center><hr>
    <center><p>抱歉，您访问的站点不存在。</p></center>
    <hr><center>nginx</center>
</body>
EOF

    "${sudo_cmd[@]}" tee /etc/nginx/conf.d/default.conf << 'EOF' >/dev/null
server {
  listen 80 default_server;
  listen [::]:80 default_server;

  root /var/www/html;

  index index.html index.htm index.nginx-debian.html;

  server_name _;

  location / {
   try_files $uri $uri/ =404;
  }
}
EOF
}

deploy_nginx(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f create_default_vhost "${FUNCNAME[0]}"
        return
    fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    
    "$message" "安装 Nginx"
    # 修改后的检测逻辑
    if "${sudo_cmd[@]}" ss -tulpn | grep -q ':80 '; then
        "$message" "错误: 宿主机 80 端口已被监听（占用），请先停止相关服务后再部署！"
        return 1
    fi
    "${sudo_cmd[@]}" docker run -d \
        --name nginx1 \
        --restart=always \
        --network host \
        -v /var/www:/var/www \
        -v /var/ssl:/var/ssl \
        -v /etc/nginx/conf.d:/etc/nginx/conf.d \
        -e TZ=Asia/Shanghai \
        nginx:stable-alpine

    create_default_vhost
    "${sudo_cmd[@]}" docker exec nginx1 nginx -t && "${sudo_cmd[@]}" docker exec nginx1 nginx -s reload
}

deploy_portainer(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [local_port]"
        return
    fi
    
    echo -e "\n\n\n------------------------------部署 Portainer------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    local local_port=${1:-9000}
    # https://docs.portainer.io/start/install/server/docker/linux
    "${sudo_cmd[@]}" docker volume create portainer_data
    "${sudo_cmd[@]}" docker run -d -p "${local_port}:9000" \
        --name portainer1 \
        --restart=always \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v portainer_data:/data \
        -e TZ=Asia/Shanghai \
        portainer/portainer-ce
    # 汉化版
    # docker run -d -p ${local_port}:9000 --name portainer1 --restart=always -v /var/run/docker.sock:/var/run/docker.sock -v portainer_data:/data -e TZ=Asia/Shanghai 6053537/portainer
}

deploy_wordpress(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [local_port]"
        return
    fi
    
    echo -e "\n\n\n------------------------------部署 Wordpress------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    local local_port=${1:-8000}
    "${sudo_cmd[@]}" mkdir -p /opt/wordpress1
    "${sudo_cmd[@]}" chmod 777 /opt/wordpress1
    "${sudo_cmd[@]}" docker run -dp "127.0.0.1:${local_port}:80" \
        --name wordpress1 \
        --restart=always \
        --network network1 \
        -v /opt/wordpress1:/var/www/html \
        -e TZ=Asia/Shanghai \
        -e WORDPRESS_CONFIG_EXTRA="define( 'FORCE_SSL_ADMIN', true ); if( strpos( \$_SERVER['HTTP_X_FORWARDED_PROTO'], 'https') !== false ) { \$_SERVER['HTTPS'] = 'on'; }" \
        wordpress
}

deploy_gitea(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [local_port] [ssh_port]"
        return
    fi
    
    echo -e "\n\n\n------------------------------部署 Gitea------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    local local_port=${1:-3000}
    local ssh_port=${2:-222}
    "${sudo_cmd[@]}" docker info >/dev/null || return 1
    if "${sudo_cmd[@]}" docker container inspect gitea1 >/dev/null 2>&1; then
        "$message" "ERROR: gitea1 already exists. Preserve its volumes and follow the README migration steps before recreating it."
        return 1
    fi
    # rootless 镜像固定以 1000:1000 运行，USER_UID/USER_GID 不会更改此用户。
    "${sudo_cmd[@]}" install -d -m 0755 -o 1000 -g 1000 /opt/gitea/data /opt/gitea/config || return 1
    "${sudo_cmd[@]}" docker run -d \
        --name gitea1 \
        --restart=always \
        -p "127.0.0.1:${local_port}:3000" -p "${ssh_port}:2222" \
        -v /opt/gitea/data:/var/lib/gitea \
        -v /opt/gitea/config:/etc/gitea \
        -v /etc/timezone:/etc/timezone:ro \
        -v /etc/localtime:/etc/localtime:ro \
        gitea/gitea:1-rootless
    # rootless版默认监听2222, 否则监听22

    # 对外展示的 SSH_PORT 应与 ssh_port 一致；rootless 的 SSH_LISTEN_PORT 为 2222。

    # ssh://git@git.iapp.run:222/zero-ljz/repo.git
}


install_aria2(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f create_service "${FUNCNAME[0]}"
        return
    fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    echo -e "\n\n\n------------------------------安装 Aria2------------------------------"
    echo "是否继续？ (y)" && read -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return
    "${sudo_cmd[@]}" apt -y install aria2 || return 1
    "${sudo_cmd[@]}" mkdir -p /etc/aria2/ || return 1
    "${sudo_cmd[@]}" touch /etc/aria2/aria2.session || return 1
    "${sudo_cmd[@]}" wget -O /etc/aria2/aria2.conf https://1fxdpq.dm.files.1drv.com/y4mIiwJL9lNeIdO8lXxaVlJ8CgaezUd3kIe7r8ZcAFytG78pUdSN0RprxwsYBW87AwMyXDAtEc3mLeTYBWHf_D4ngSWtjlCGvsoyA9YVs5Vs2X5taFFJmyl-5VgrMoj4EIKg0PsNXX-U6WC5INaaAK8fCrltwvj0lM0cRW0CuHSfxyAJZ0HaNph3kBqMCrtTwO5M_XR22RkpTRzolxlli3TxQ || return 1

    echo -e "\n\n\n 使用 systemd 守护 Aria2c RPC Server 进程"
    create_service aria2c "aria2c --conf-path=/etc/aria2/aria2.conf" /etc/aria2/ || return 1
    "${sudo_cmd[@]}" systemctl daemon-reload || return 1
    "${sudo_cmd[@]}" systemctl enable aria2c || return 1
    "${sudo_cmd[@]}" systemctl restart aria2c
    # 防火墙需要放行6800

}


install_frp(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local arch
    echo -e "\n\n\n------------------------------安装 Frp------------------------------"
    echo -e "\n\n\n下载 Frp 二进制包"
    arch=$(dpkg --print-architecture) || return 1
    wget --no-check-certificate -O "frp_0.58.0_linux_${arch}.tar.gz" "https://github.com/fatedier/frp/releases/download/v0.58.0/frp_0.58.0_linux_${arch}.tar.gz" || return 1
    "${sudo_cmd[@]}" tar xzvf "frp_0.58.0_linux_${arch}.tar.gz" -C /usr/local/bin/ || return 1
    "${sudo_cmd[@]}" mv "/usr/local/bin/frp_0.58.0_linux_${arch}" /usr/local/bin/frp || return 1

    "${sudo_cmd[@]}" tee /usr/local/bin/frp/frps.ini <<EOF >/dev/null || return 1
[common]
bind_addr = 0.0.0.0
bind_port = 7000

vhost_http_port = 8080

dashboard_port = 7500
dashboard_user = admin
dashboard_pwd = admin

EOF

}

install_frps()
{
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f install_frp create_service "${FUNCNAME[0]}"
        return
    fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    install_frp || return 1

    echo -e "\n\n\n 使用 systemd 守护 Frps 进程"
    create_service frps "/usr/local/bin/frp/frps -c /usr/local/bin/frp/frps.ini" /usr/local/bin/frp || return 1
    "${sudo_cmd[@]}" systemctl daemon-reload || return 1
    "${sudo_cmd[@]}" systemctl enable frps || return 1
    "${sudo_cmd[@]}" systemctl restart frps
}


install_gost(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f create_service "${FUNCNAME[0]}"
        return
    fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local arch
    local message=echo
    declare -F log >/dev/null && message=log

    echo -e "\n\n\n------------------------------安装 Gost 隧道工具------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return
    
    # 更新系统并安装解压工具
    "${sudo_cmd[@]}" apt update && "${sudo_cmd[@]}" apt install -y wget gzip || return 1

    # 下载最新的 gost 2.11.5 版本（这是最经典的稳定版本）
    arch=$(dpkg --print-architecture) || return 1
    wget "https://github.com/ginuerzh/gost/releases/download/v2.11.5/gost-linux-${arch}-2.11.5.gz" || return 1

    # 解压并重命名
    gzip -d "gost-linux-${arch}-2.11.5.gz" || return 1
    mv "gost-linux-${arch}-2.11.5" gost || return 1

    # 赋予执行权限并移动到系统目录
    chmod +x gost || return 1
    "${sudo_cmd[@]}" mv gost /usr/local/bin/ || return 1
    
    echo -e "\n\n\n 生成配置文件"
    "${sudo_cmd[@]}" mkdir -p /etc/gost || return 1
    
    "${sudo_cmd[@]}" tee /etc/gost/config.json << 'EOF' >/dev/null || return 1
{
"Debug": true,
"Retries": 3,
"ServeNodes": [
    "tcp://:9999/111.111.111.111:8888",
    "udp://:9999/111.111.111.111:8888",

    "tcp://:7777/111.111.111.111:5555",
    "udp://:7777/111.111.111.111:5555"
]
}
EOF

    # 在中转机上执行，把本地的 9999 端口流量转发到高延迟机的 8888 端口
    # /usr/local/bin/gost -L tcp://:9999/111.111.111.111:8888 -L udp://:9999/111.111.111.111:8888

    echo -e "\n\n\n 使用 Systemd 配置 Gost 开机自启"
    local GOST_BIN
    GOST_BIN=$(command -v gost || echo "/usr/local/bin/gost")
    create_service "gost" "${GOST_BIN} -C /etc/gost/config.json" "/etc/gost" || return 1
    "${sudo_cmd[@]}" systemctl daemon-reload || return 1
    "${sudo_cmd[@]}" systemctl enable gost || return 1
    "${sudo_cmd[@]}" systemctl start gost || return 1
    "$message" "Gost 已通过 Systemd 成功启动并设置开机自启"
}







docker_build_run() (
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} repo_url port_port"
        return
    fi
    
    if [ "$#" -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
        printf '%s\n' "Usage: ${FUNCNAME} repo_url port_port"
        return 1
    fi
    local url="$1" p="$2"
    local repo="${url%/}"
    repo="${repo##*/}"
    repo="${repo##*:}"
    repo="${repo%.git}"
    if [[ ! "$repo" =~ ^[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*$ ]]; then
        "$message" "ERROR: Repository name must be a valid lowercase Docker image name."
        return 1
    fi

    # bash /root/ccc.sh docker_build_run https://github.com/zero-ljz/iapp.git 777:8000
    # 只清理本次创建的临时目录，不删除源仓库或当前目录中的同名目录。
    local work_dir
    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/ccc-build.XXXXXX") || return 1
    trap 'rm -rf -- "$work_dir"' EXIT
    git clone -- "$url" "$work_dir/source" || return 1
    "${sudo_cmd[@]}" docker build -t "$repo" "$work_dir/source" || return 1

    # 克隆和构建成功后才替换旧容器，保留旧镜像供恢复。
    if "${sudo_cmd[@]}" docker container inspect "${repo}1" >/dev/null 2>&1; then
        "${sudo_cmd[@]}" docker rm -f "${repo}1" || return 1
    fi
    "${sudo_cmd[@]}" docker run -p "$p" --name "${repo}1" "$repo" || return 1
    "${sudo_cmd[@]}" docker exec -it "${repo}1" sh
)

deploy_debian() {
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)

    # 创建空的 Debian 容器并保持运行
    "${sudo_cmd[@]}" docker run -d --name debian1 --network host debian:bullseye sleep infinity || return 1

    local commands=$(cat <<EOF
set -e
apt-get update
apt-get -y install --no-install-recommends wget curl nano micro
rm -rf /var/lib/apt/lists/*
EOF
    )
    "${sudo_cmd[@]}" docker exec debian1 bash -c "$commands"
}

deploy_python_app() {
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} repo_url http_port command"
        return
    fi
    # sudo docker rm -f iapp && sudo bash ccc.sh deploy_python_app https://github.com/zero-ljz/iapp.git 8000 "python3 -m gunicorn -w 2 -b 0.0.0.0:8000 -k gevent app:app"
    local repo_url="${1:-}"
    local http_port="${2:-8000}"
    local command="${3:-"python3 -m gunicorn -b 0.0.0.0:8000 app:app"}"
    local repo="${repo_url##*/}" repo_arg commands
    repo="${repo%.git}"
    if [[ ! "$repo" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
        "$message" "ERROR: Provide a repository URL with a valid repository name."
        return 1
    fi
    printf -v repo_arg '%q' "$repo_url"
    commands=$(cat <<EOF

set -e
apt-get update
apt-get -y install --no-install-recommends git wget ca-certificates
if [ -d .git ]; then git pull; else git clone ${repo_arg} .; fi
# pip config set global.index-url https://pypi.mirrors.ustc.edu.cn/simple/
python3 -m pip install -r requirements.txt
${command}
EOF
    )
    "${sudo_cmd[@]}" docker run -d -p "${http_port}:8000" \
        --name "$repo" \
        --restart=always \
        -v "/opt/${repo}:/usr/src/app" \
        -w /usr/src/app \
        -e TZ=Asia/Shanghai \
        python:3.10.11-slim-bullseye bash -c "$commands" || return 1
    "${sudo_cmd[@]}" docker logs "$repo"
}

deploy_node_app() {
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} repo_url http_port command"
        return
    fi

    local repo_url="${1:-}"
    local http_port="${2:-3000}"
    local command="${3:-"npm start"}"
    local repo="${repo_url##*/}" repo_arg commands
    repo="${repo%.git}"
    if [[ ! "$repo" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
        "$message" "ERROR: Provide a repository URL with a valid repository name."
        return 1
    fi
    printf -v repo_arg '%q' "$repo_url"
    commands=$(cat <<EOF

set -e
apt-get update
apt-get -y install --no-install-recommends git wget ca-certificates
if [ -d .git ]; then git pull; else git clone ${repo_arg} .; fi
npm install --production --silent
${command}
EOF
)
    "${sudo_cmd[@]}" docker run -d -p "${http_port}:3000" \
        --name "$repo" \
        --restart=always \
        -v "/opt/${repo}:/usr/src/app" \
        -w /usr/src/app \
        -e TZ=Asia/Shanghai \
        -e NODE_ENV=production \
        node:lts-bullseye-slim bash -c "$commands" || return 1
    "${sudo_cmd[@]}" docker logs "$repo"
}

deploy_php_app() {
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} app_name http_port"
        return
    fi

    local app_name="$1"
    local http_port="$2"
    "${sudo_cmd[@]}" docker run -d -p "${http_port}:80" --name "$app_name" -v "/opt/${app_name}:/var/www/html" php:7.4-apache || return 1
    # 容器内站点配置文件 /etc/apache2/sites-available/000-default.conf
    # 在php官方docker镜像中安装扩展
    "${sudo_cmd[@]}" docker exec "$app_name" sh -c '
        set -eu
        installer=$(mktemp)
        trap '\''rm -f -- "$installer"'\'' EXIT
        curl -fsSL https://github.com/mlocati/docker-php-extension-installer/releases/latest/download/install-php-extensions -o "$installer"
        sh "$installer" gd xdebug pdo_mysql
    '
    #docker exec -t ${app_name} chmod -R 755 /var/www/html
    # download_php_apps /opt/${app_name}
}

# nginx 部署静态网站
# docker run -dp 8080:80 --name web1 --restart=always -v /opt/web1:/usr/share/nginx/html nginx:stable-alpine-slim

install_fail2ban(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log

    echo -e "\n\n\n------------------------------安装 fail2ban------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    "${sudo_cmd[@]}" apt-get update && "${sudo_cmd[@]}" apt-get install -y fail2ban python3-systemd || return 1
    # Minimal Ubuntu Server installations may keep SSH logs only in the journal.
    # Package defaults enable the sshd jail; administrator .local overrides take precedence.
    local journal_conf=/etc/fail2ban/jail.d/00-ccc-sshd.conf
    # Older toolkit versions copied the entire package config into jail.local.
    if "${sudo_cmd[@]}" cmp -s /etc/fail2ban/jail.conf /etc/fail2ban/jail.local; then
        journal_conf=/etc/fail2ban/jail.d/00-ccc-sshd.local
    fi
    if [[ ! -e /var/log/auth.log && ! -e $journal_conf ]]; then
        printf '[sshd]\nbackend = systemd\n' | "${sudo_cmd[@]}" install -m 0644 /dev/stdin "$journal_conf" || return 1
    fi
    "${sudo_cmd[@]}" fail2ban-client -t || return 1
    "${sudo_cmd[@]}" systemctl enable fail2ban || return 1
    if "${sudo_cmd[@]}" systemctl is-active --quiet fail2ban; then
        "${sudo_cmd[@]}" fail2ban-client reload || return 1
    else
        "${sudo_cmd[@]}" systemctl start fail2ban || return 1
    fi
    local attempt
    for attempt in {1..10}; do
        if "${sudo_cmd[@]}" fail2ban-client status sshd >/dev/null 2>&1; then
            "$message" "fail2ban 已启动，sshd jail 正在运行。"
            return 0
        fi
        sleep 1
    done
    printf 'fail2ban 的 sshd jail 未就绪，请检查 journalctl -u fail2ban。\n' >&2
    return 1
}

install_monitoring_tools(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log

    echo -e "\n\n\n------------------------------安装系统监控工具 (htop, btop, ncdu)------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    "${sudo_cmd[@]}" apt-get update && "${sudo_cmd[@]}" apt-get install -y htop btop ncdu || return 1
    "$message" "系统监控工具 (htop, btop, ncdu) 安装完成！"
}

deploy_netdata(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [port]"
        return
    fi

    echo -e "\n\n\n------------------------------部署 Netdata 监控------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    local port=${1:-19999}
    "${sudo_cmd[@]}" docker run -d --name=netdata1 \
        -p "${port}:19999" \
        --pid=host \
        -v netdataconfig:/etc/netdata \
        -v netdatalib:/var/lib/netdata \
        -v netdatacache:/var/cache/netdata \
        -v /etc/passwd:/host/etc/passwd:ro \
        -v /etc/group:/host/etc/group:ro \
        -v /proc:/host/proc:ro \
        -v /sys:/host/sys:ro \
        -v /etc/os-release:/host/etc/os-release:ro \
        -v /var/run/docker.sock:/var/run/docker.sock:ro \
        --restart always \
        --cap-add SYS_PTRACE \
        --security-opt apparmor=unconfined \
        netdata/netdata
    "$message" "Netdata 部署成功，请访问 http://IP:${port}"
}

deploy_adminer(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [port]"
        return
    fi

    echo -e "\n\n\n------------------------------部署 Adminer 数据库管理工具------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    local port=${1:-8080}
    "${sudo_cmd[@]}" docker network inspect network1 >/dev/null 2>&1 || "${sudo_cmd[@]}" docker network create network1
    "${sudo_cmd[@]}" docker run -d --name adminer1 \
        --restart always \
        --network network1 \
        -p "${port}:8080" \
        adminer
    "$message" "Adminer 部署成功，请访问 http://IP:${port} (可在登录页指定主机为 mysql1 等)"
}

deploy_redis_commander(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [port] [redis_host] [redis_port] [redis_password]"
        return
    fi

    echo -e "\n\n\n------------------------------部署 Redis Commander 可视化后台------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    local port=${1:-8081}
    local redis_host=${2:-"redis1"}
    local redis_port=${3:-6379}
    local redis_pass=${4:-"123qweQ!"}

    "${sudo_cmd[@]}" docker network inspect network1 >/dev/null 2>&1 || "${sudo_cmd[@]}" docker network create network1 || return 1
    "${sudo_cmd[@]}" docker run -d --name redis-commander1 \
        --restart always \
        --network network1 \
        -p "${port}:8081" \
        -e REDIS_HOST="$redis_host" \
        -e REDIS_PORT="$redis_port" \
        -e REDIS_DB=0 \
        -e REDIS_PASSWORD="$redis_pass" \
        rediscommander/redis-commander:latest || return 1
    "$message" "Redis Commander 部署成功，请访问 http://IP:${port}"
}

install_rclone(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log

    echo -e "\n\n\n------------------------------安装 Rclone 备份/同步工具------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    curl https://rclone.org/install.sh | "${sudo_cmd[@]}" bash
    "$message" "Rclone 安装完成，请输入 rclone config 配置您的云盘/对象存储"
}

deploy_filebrowser(){
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local answer
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} [port] [root_dir]"
        return
    fi

    echo -e "\n\n\n------------------------------部署 File Browser 网盘与文件管理器------------------------------"
    read -p "是否继续？ (y)" -t 5 answer && [ ! $? -eq 142 ] && [ "$answer" != "y" ] && return

    local port=${1:-8082}
    local root_dir=${2:-"/"}

    "${sudo_cmd[@]}" mkdir -p /opt/filebrowser
    "${sudo_cmd[@]}" touch /opt/filebrowser/filebrowser.db
    "${sudo_cmd[@]}" chmod 666 /opt/filebrowser/filebrowser.db

    "${sudo_cmd[@]}" docker run -d --name filebrowser1 \
        --restart always \
        -v "${root_dir}:/srv" \
        -v /opt/filebrowser/filebrowser.db:/database/filebrowser.db \
        -p "${port}:80" \
        -e TZ=Asia/Shanghai \
        filebrowser/filebrowser
    "$message" "File Browser 部署成功，请访问 http://IP:${port} (默认用户名/密码: admin/admin)"
}

deploy_screego() (
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
        declare -f _valid_domain_name "${FUNCNAME[0]}"
        return
    fi
    local domain=${1:-} port=${2-5050} answer message=echo
    local -a sudo_cmd=()
    (( EUID == 0 )) || sudo_cmd=(sudo)
    declare -F log >/dev/null && message=log
    if [[ $domain == -h || $domain == --help ]]; then
        printf '%s\n' "Usage: ${FUNCNAME} domain_name [local_port]" \
            "示例：${FUNCNAME} share.example.com 5050" \
            "域名须直连服务器。通过本机 HTTPS 反代访问，房主登录后建房，访客凭链接加入。" \
            "首次部署可用环境变量 SCREEGO_PASSWORD 覆盖公开的默认密码。"
        return
    fi
    if (( $# > 2 )) || ! _valid_domain_name "$domain" || [[ $domain != *.* || $domain =~ ^[0-9.]+$ ]] ||
        [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 || port == 3478 )); then
        printf '请提供有效域名和本机 Web 端口（1–65535，排除 TURN 端口 3478）。用法：%s domain_name [local_port]\n' "${FUNCNAME}" >&2
        return 1
    fi

    printf '部署 Screego 屏幕共享，Web 监听 127.0.0.1:%s，TURN 使用 3478 和 UDP 50000–50200。\n' "$port"
    read -r -t 5 -p '是否继续？ (y)' answer
    [[ $? == 142 || $answer == y ]] || return 0

    "${sudo_cmd[@]}" docker info >/dev/null || return 1
    if "${sudo_cmd[@]}" docker container inspect screego1 >/dev/null 2>&1; then
        "$message" "容器 screego1 已存在，保留原容器和账号。"
        return 1
    fi

    local dir=/opt/screego stage password salt hash health
    if "${sudo_cmd[@]}" test -e "$dir"; then
        if ! "${sudo_cmd[@]}" test -s "$dir/users" || ! "${sudo_cmd[@]}" test -s "$dir/password"; then
            "$message" "请先检查 $dir 中的 users 和 password 文件，未覆盖已有配置。"
            return 1
        fi
    else
        password=${SCREEGO_PASSWORD:-'123qweQ!'}
        if [[ -z ${SCREEGO_PASSWORD:-} ]]; then
            printf '警告：正在使用公开的默认密码，公网部署建议设置 SCREEGO_PASSWORD。\n' >&2
        fi
        # 通过标准输入生成 bcrypt 哈希，避免把明文密码传给命令行或 Docker。
        salt=$(openssl rand -hex 11) || return 1
        hash=$(perl -e '
            chomp(my $pw = <STDIN>);
            die "SCREEGO_PASSWORD 必须是单行，最多 72 字节。\n" if !eof(STDIN) || $pw =~ /\r/ || length($pw) > 72;
            print crypt($pw, "\$2b\$12\$$ARGV[0]")
        ' "$salt" <<< "$password") || return 1
        if [[ ! $hash =~ ^\$2b\$12\$[./A-Za-z0-9]{53}$ ]]; then
            "$message" "生成 Screego 密码失败，请检查系统是否支持 bcrypt。"
            return 1
        fi
        stage=$("${sudo_cmd[@]}" mktemp -d "${dir}.XXXXXXXX") || return 1
        trap '[[ -z $stage ]] || "${sudo_cmd[@]}" rm -rf -- "$stage"' EXIT
        "${sudo_cmd[@]}" install -m 0600 /dev/stdin "$stage/password" <<< "$password" || return 1
        # 官方镜像以 UID 1001 运行，只读挂载哈希文件。
        "${sudo_cmd[@]}" install -m 0400 -o 1001 /dev/stdin "$stage/users" <<< "admin:$hash" || return 1
        "${sudo_cmd[@]}" mv -T -- "$stage" "$dir" || return 1
        stage=""
    fi

    "${sudo_cmd[@]}" docker run -d --name screego1 --restart=always --network host \
        -e "SCREEGO_EXTERNAL_IP=dns:$domain" \
        -e "SCREEGO_SERVER_ADDRESS=127.0.0.1:$port" \
        -e SCREEGO_TRUST_PROXY_HEADERS=true \
        -e SCREEGO_TURN_PORT_RANGE=50000:50200 \
        -e SCREEGO_TURN_DENY_PEERS=0.0.0.0/8,10.0.0.0/8,100.64.0.0/10,127.0.0.0/8,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16,::/128,::1/128,fc00::/7,fe80::/10 \
        -e SCREEGO_AUTH_MODE=all -e SCREEGO_USERS_FILE=/users \
        -v "$dir/users:/users:ro" ghcr.io/screego/server:1.12.6 || return 1
    # 主机网络下端口可能已被其他 Web 服务占用，不能只看 HTTP 状态码。
    if ! health=$(curl -fs --noproxy '*' --retry 4 --retry-connrefused --retry-delay 1 --max-time 3 \
        "http://127.0.0.1:$port/health") || [[ $health != *'"status":"up"'* || $health != *'"clients":'* ]]; then
        "$message" "Screego 健康检查失败，请查看 sudo docker logs screego1 并检查端口占用。"
        return 1
    fi
    "$message" "Screego 已启动。房主账号 admin，执行 sudo cat $dir/password 查看密码。"
    printf '请放行 3478/TCP、3478/UDP 和 50000–50200/UDP。首次配置 HTTPS 后访问 https://%s\n' "$domain"
    printf 'bash ccc.sh create_proxy %s %s\nbash ccc.sh create_ssl %s\nbash ccc.sh enable_https %s\n' "$domain" "$port" "$domain" "$domain"
)

upgrade() (
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    local message=echo
    declare -F log >/dev/null && message=log
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' "Description: Upgrade this script, Perform this operation in the working directory"
        exit 0
    fi
    if [[ ${BASH_SOURCE[0]:-} != "$0" ]] || ! declare -F _declare_command >/dev/null; then
        printf 'upgrade 用于更新完整工具脚本，请通过 bash ccc.sh upgrade 执行。\n' >&2
        return 1
    fi
    local url="https://raw.githubusercontent.com/zero-ljz/debian-server-toolkit/main/ccc.sh"
    "$message" "正在从 ${url} 下载最新版本脚本..."
    
    local script_path script_dir ownership
    script_path=$(readlink -f -- "${BASH_SOURCE[0]}") || return 1
    if [ ! -f "$script_path" ]; then
        "$message" "错误：无法确定脚本路径，升级失败"
        return 1
    fi
    script_dir=$(dirname -- "$script_path") || return 1
    ownership=$(stat -c '%u:%g' -- "$script_path") || return 1
    local -a privilege=()
    # 用户目录内自行更新；受保护目录或不同属主的文件通过 sudo 保留原属主。
    if (( EUID != 0 )) && { [ ! -w "$script_dir" ] || [ ! -x "$script_dir" ] || [ "$ownership" != "$(id -u):$(id -g)" ]; }; then
        privilege=(sudo)
    fi

    local tmp_file staged_file=""
    tmp_file=$(mktemp) || return 1
    trap 'rm -f -- "$tmp_file"; if [ -n "$staged_file" ]; then "${privilege[@]}" rm -f -- "$staged_file"; fi' EXIT
    if ! curl -LfsS "$url" -o "$tmp_file"; then
        "$message" "错误：下载失败，原脚本未修改"
        return 1
    fi
    if [ ! -s "$tmp_file" ] || ! bash -n "$tmp_file"; then
        "$message" "错误：下载的脚本为空或 Bash 语法检查失败，原脚本未修改"
        return 1
    fi

    # 同目录暂存后原子替换，避免跨文件系统移动或写入失败损坏原脚本。
    staged_file=$("${privilege[@]}" mktemp "${script_path}.new.XXXXXX") || return 1
    if ! "${privilege[@]}" cp -- "$tmp_file" "$staged_file" ||
        ! "${privilege[@]}" chown --reference="$script_path" "$staged_file" ||
        ! "${privilege[@]}" chmod --reference="$script_path" "$staged_file" ||
        ! "${privilege[@]}" mv -fT -- "$staged_file" "$script_path"; then
        "$message" "错误：脚本替换失败，原脚本未修改"
        return 1
    fi
    staged_file=""
    "$message" "脚本更新成功！"
)

systeminfo()
{
    if [[ ${1:-} == -d || ${1:-} == --declare ]]; then declare -f "${FUNCNAME[0]}"; return; fi
    uname -a || return 1
    cat /etc/os-release || return 1
    if command -v lscpu >/dev/null; then lscpu; fi
    df -h || return 1
    if command -v free >/dev/null; then free -h; fi
    if [[ -d /run/systemd/system ]]; then
        if command -v hostnamectl >/dev/null; then hostnamectl; fi
        if command -v timedatectl >/dev/null; then timedatectl; fi
    fi
    if command -v curl >/dev/null; then
        curl -fsS --max-time 5 https://ipinfo.io || printf '公网 IP 信息暂不可用。\n' >&2
    fi
}

# 导出可直接执行或 source 的脚本。只附带该命令实际调用的共用函数。
_declare_command() {
    local name=$1
    if [[ $name == upgrade ]]; then
        # 自更新针对完整工具，保留原有的纯函数声明供查看。
        upgrade --declare
        return
    fi
    printf '#!/bin/bash\n'
    "$name" --declare || return 1
    printf '\nif [[ ${BASH_SOURCE[0]} == "$0" ]]; then\n'
    if [[ $name == create_ssl ]]; then
        # 兼容完整工具和已登记的 cron 参数格式。
        printf '    [[ ${1:-} != create_ssl ]] || shift\n    _ccc_ssl_entry=$0\n'
    fi
    printf '    %s "$@"\nfi\n' "$name"
}

[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0

# 获取函数名
function_name=${1:-default}
if (( $# )); then shift; fi

# 获取可用函数列表
function_list=$(compgen -A function | grep -v '^_')

# 定义在不传入参数时默认执行的函数
function default()
{
    printf 'Usage: bash %s [function_name] [-h] [arguments]\n' "${0##*/}"
    echo -e "\nAvailable functions:"
    for func in $function_list; do
        echo "  $func"
    done
    echo
}

if [[ ${1:-} == -d || ${1:-} == --declare ]]; then
    if [[ $function_name == _* || $function_name == default ]] || ! grep -Fxq -- "$function_name" <<< "$function_list"; then
        printf '无法导出命令 %s。\n' "$function_name" >&2
        exit 1
    fi
    _declare_command "$function_name"
    exit $?
fi

# 调用指定的函数，并传递参数
case "$function_name" in
    -h|--help) default ;;
    create_ssl) _ccc_ssl_entry=$0 create_ssl "$@" ;;
    *) "$function_name" "$@" ;;
esac
