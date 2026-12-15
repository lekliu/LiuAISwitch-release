#!/bin/bash
set -e

# ==========================================================
# LiuAISwitch VPS 一键安装与管理脚本
# 适用场景：纯二进制 + systemd，与 sing-box 等服务零冲突共存
# ==========================================================

# 公开分发仓库（只放编译产物和本脚本，源码仓库 lekliu/LiuAISwitch 可保持私有）
RELEASE_REPO="${RELEASE_REPO:-lekliu/LiuAISwitch-release}"
INSTALL_DIR="/opt/liuaiswitch"
BIN_PATH="/usr/local/bin/liuaiswitch"
CTL_PATH="/usr/local/bin/las"
SERVICE_NAME="liuaiswitch"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
ENV_FILE="${INSTALL_DIR}/.env"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
PLAIN='\033[0m'

info()  { echo -e "${CYAN}[INFO]${PLAIN} $1"; }
ok()    { echo -e "${GREEN}[OK]${PLAIN} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${PLAIN} $1"; }
err()   { echo -e "${RED}[ERR]${PLAIN} $1"; exit 1; }

check_root() {
    if [[ $EUID -ne 0 ]]; then
        err "请使用 root 权限运行本脚本 (sudo -i 或 sudo bash ...)"
    fi
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64) ARCH="amd64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *) err "暂不支持当前 CPU 架构: $(uname -m)" ;;
    esac
}

install_deps() {
    local missing=()
    for cmd in curl tar openssl; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
        return
    fi

    info "安装基础依赖: ${missing[*]} ..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y >/dev/null
        apt-get install -y "${missing[@]}" >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y "${missing[@]}" >/dev/null
    elif command -v yum >/dev/null 2>&1; then
        yum install -y "${missing[@]}" >/dev/null
    else
        err "无法自动安装依赖 (${missing[*]})，请手动安装后重试。"
    fi
}

get_latest_tag() {
    local tag=""
    if [[ -n "${GH_TOKEN:-}" ]]; then
        tag=$(curl -fsSL -H "Authorization: Bearer ${GH_TOKEN}" \
            "https://api.github.com/repos/${RELEASE_REPO}/releases/latest" 2>/dev/null \
            | grep -m1 '"tag_name"' | sed -E 's/.*"([^"]+)".*/\1/' || true)
    else
        # 优先通过 github.com 重定向解析最新 tag，避免共享云 IP 触发 api.github.com 限流
        local effective_url
        effective_url=$(curl -sL --max-time 15 -o /dev/null -w '%{url_effective}' \
            "https://github.com/${RELEASE_REPO}/releases/latest" || true)
        if [[ "$effective_url" == *"/releases/tag/"* ]]; then
            tag="${effective_url##*/releases/tag/}"
        fi
        if [[ -z "$tag" ]]; then
            tag=$(curl -sL --max-time 15 "https://api.github.com/repos/${RELEASE_REPO}/releases/latest" \
                | grep -m1 '"tag_name"' | sed -E 's/.*"([^"]+)".*/\1/' || true)
        fi
    fi

    if [[ -z "$tag" ]]; then
        err "获取最新版本失败，请检查仓库 ${RELEASE_REPO} 是否已发布 Release 或网络连通性。"
    fi
    echo "$tag"
}

download_binary() {
    local tag="$1"
    local asset="liuaiswitch-linux-${ARCH}.tar.gz"
    local tmp_dir
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "$tmp_dir"' RETURN

    info "正在下载 LiuAISwitch ${tag} (${ARCH})..."
    if [[ -n "${GH_TOKEN:-}" ]]; then
        local asset_url
        asset_url=$(curl -fsSL -H "Authorization: Bearer ${GH_TOKEN}" \
            "https://api.github.com/repos/${RELEASE_REPO}/releases/tags/${tag}" \
            | grep -B1 "\"name\": \"${asset}\"" -A5 \
            | grep '"url":' | head -n1 | sed -E 's/.*"([^"]+)".*/\1/')
        if [[ -z "$asset_url" ]]; then
            err "未在 Release ${tag} 中找到 ${asset}"
        fi
        curl -fL -H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/octet-stream" \
            "$asset_url" -o "${tmp_dir}/${asset}"
    else
        local url="https://github.com/${RELEASE_REPO}/releases/download/${tag}/${asset}"
        curl -fL --retry 2 "$url" -o "${tmp_dir}/${asset}"
    fi

    tar -xzf "${tmp_dir}/${asset}" -C "$tmp_dir"
    if [[ ! -f "${tmp_dir}/liuaiswitch" ]]; then
        err "压缩包内未找到 liuaiswitch 可执行文件"
    fi

    install -m 755 "${tmp_dir}/liuaiswitch" "$BIN_PATH"
    ok "二进制已安装至 ${BIN_PATH}"
}

write_service() {
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=LiuAISwitch AI API Gateway
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=${BIN_PATH}
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
}

issue_acme_cert() {
    local domain email
    read -rp "$(echo -e "${YELLOW}请输入已解析到本机的域名 (如 gg.yyfei.com): ${PLAIN}")" domain
    if [[ -z "$domain" ]]; then
        err "域名不能为空"
    fi
    read -rp "$(echo -e "${YELLOW}请输入证书通知邮箱 [admin@${domain}]: ${PLAIN}")" email
    email="${email:-admin@${domain}}"

    if ss -tulpn 2>/dev/null | grep -qE ':80\b'; then
        err "检测到 80 端口已被占用，acme.sh --standalone 模式需要临时使用 80 端口。请先释放 80 端口或改用手动证书路径。"
    fi

    if ! command -v socat >/dev/null 2>&1; then
        info "安装证书申请依赖 socat..."
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -y >/dev/null && apt-get install -y socat >/dev/null
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y socat >/dev/null
        elif command -v yum >/dev/null 2>&1; then
            yum install -y socat >/dev/null
        else
            err "请先手动安装 socat 后重试。"
        fi
    fi

    local acme_bin="/root/.acme.sh/acme.sh"
    if [[ ! -f "$acme_bin" ]]; then
        info "正在安装 acme.sh..."
        curl -fsSL https://get.acme.sh | sh -s email="$email"
    fi

    info "正在为 ${domain} 申请 Let's Encrypt 证书 (需确保域名已解析到本机且放行 80 端口)..."
    "$acme_bin" --issue -d "$domain" --standalone --server letsencrypt

    mkdir -p "${INSTALL_DIR}/cert"
    "$acme_bin" --install-cert -d "$domain" \
        --fullchain-file "${INSTALL_DIR}/cert/cert.pem" \
        --key-file "${INSTALL_DIR}/cert/private.key"

    ok "证书已安装至 ${INSTALL_DIR}/cert/ (支持到期自动续期与热加载)"
}

configure_env() {
    mkdir -p "${INSTALL_DIR}/logs"

    local default_port="8788"
    local default_token
    default_token=$(openssl rand -hex 12 2>/dev/null || echo "admin123")
    local use_tls="n"

    read -rp "$(echo -e "${YELLOW}是否启用原生 HTTPS? [y/N]: ${PLAIN}")" use_tls
    local tls_cert="" tls_key=""
    if [[ "$use_tls" =~ ^[Yy]$ ]]; then
        if ss -tulpn 2>/dev/null | grep -qE ':443\b'; then
            default_port="8443"
        else
            default_port="443"
        fi

        echo "  1) 自动为域名申请免费 Let's Encrypt 证书 (推荐，独立存放在 ${INSTALL_DIR}/cert/)"
        echo "  2) 手动指定已有证书文件路径 (例如 /etc/s-box/cert.pem)"
        local tls_mode
        read -rp "$(echo -e "${YELLOW}请选择证书方式 [1/2，默认 1]: ${PLAIN}")" tls_mode
        tls_mode="${tls_mode:-1}"

        if [[ "$tls_mode" == "1" ]]; then
            issue_acme_cert
            tls_cert="${INSTALL_DIR}/cert/cert.pem"
            tls_key="${INSTALL_DIR}/cert/private.key"
        else
            local default_cert="" default_key=""
            if [[ -f "/etc/s-box/cert.pem" && -f "/etc/s-box/private.key" ]]; then
                default_cert="/etc/s-box/cert.pem"
                default_key="/etc/s-box/private.key"
            fi
            read -rp "$(echo -e "${YELLOW}请输入证书公钥路径 [${default_cert}]: ${PLAIN}")" tls_cert
            tls_cert="${tls_cert:-$default_cert}"
            read -rp "$(echo -e "${YELLOW}请输入证书私钥路径 [${default_key}]: ${PLAIN}")" tls_key
            tls_key="${tls_key:-$default_key}"

            if [[ ! -f "$tls_cert" ]]; then
                err "证书文件不存在: ${tls_cert}"
            fi
            if [[ ! -f "$tls_key" ]]; then
                err "私钥文件不存在: ${tls_key}"
            fi
        fi
    fi

    local port token
    read -rp "$(echo -e "${YELLOW}请输入监听端口 (避免与 sing-box 冲突，默认 ${default_port}): ${PLAIN}")" port
    port="${port:-$default_port}"

    read -rp "$(echo -e "${YELLOW}请输入管理员 ADMIN_TOKEN [默认随机生成]: ${PLAIN}")" token
    token="${token:-$default_token}"

    cat > "$ENV_FILE" <<EOF
PORT=${port}
ADMIN_TOKEN=${token}
DB_PATH=${INSTALL_DIR}/liuaiswitch.db
LOG_FILE=${INSTALL_DIR}/logs/liuaiswitch.log
TZ=Asia/Shanghai
EOF

    if [[ -n "$tls_cert" && -n "$tls_key" ]]; then
        cat >> "$ENV_FILE" <<EOF
TLS_CERT=${tls_cert}
TLS_KEY=${tls_key}
EOF
    fi
    chmod 600 "$ENV_FILE"
    ok "配置已写入 ${ENV_FILE}"
}

save_shortcut() {
    mkdir -p "$INSTALL_DIR"
    if [[ -f "$0" && "$0" != "/dev/fd/"* && "$0" != "/proc/self/fd/"* ]]; then
        cp -f "$0" "${INSTALL_DIR}/install.sh"
        chmod +x "${INSTALL_DIR}/install.sh"
        ln -sf "${INSTALL_DIR}/install.sh" "$CTL_PATH"
    else
        # 通过管道运行 bash <(curl ...) 时下载脚本自身作为快捷命令
        if curl -fsSL "https://raw.githubusercontent.com/${RELEASE_REPO}/main/install.sh" -o "${INSTALL_DIR}/install.sh" 2>/dev/null; then
            chmod +x "${INSTALL_DIR}/install.sh"
            ln -sf "${INSTALL_DIR}/install.sh" "$CTL_PATH"
        fi
    fi
}

print_access_info() {
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    local scheme="http"
    if [[ -n "${TLS_CERT:-}" ]]; then
        scheme="https"
    fi
    local ip
    ip=$(curl -fsSL4 --max-time 3 https://api.ipify.org 2>/dev/null || echo "<你的服务器IP>")

    echo ""
    echo "==================================================="
    ok "LiuAISwitch 运行中！"
    echo "  访问地址: ${scheme}://${ip}:${PORT}/ui (若启用 HTTPS 请使用对应域名)"
    echo "  管理密钥: ${ADMIN_TOKEN}"
    echo "  配置路径: ${ENV_FILE}"
    echo "  快捷管理: 输入 las 随时打开本菜单"
    warn "注意: 脚本未修改防火墙，请确保安全组/防火墙已放行 TCP ${PORT} 端口。"
    echo "==================================================="
}

do_install() {
    info "开始安装 LiuAISwitch..."
    detect_arch
    install_deps
    info "正在获取最新版本信息 (${RELEASE_REPO})..."
    local tag
    tag=$(get_latest_tag)
    ok "检测到最新版本: ${tag}"
    download_binary "$tag"
    configure_env
    write_service
    systemctl restart "$SERVICE_NAME"
    save_shortcut
    print_access_info
}

do_update() {
    if [[ ! -f "$BIN_PATH" ]]; then
        err "尚未安装 LiuAISwitch，请先选择安装。"
    fi
    detect_arch
    info "正在检查最新版本 (${RELEASE_REPO})..."
    local tag
    tag=$(get_latest_tag)
    download_binary "$tag"
    systemctl restart "$SERVICE_NAME"
    ok "已更新至 ${tag} 并重启服务 (数据与配置均已保留)"
}

do_uninstall() {
    read -rp "$(echo -e "${RED}确认卸载 LiuAISwitch? 是否同时删除数据库和配置? [y/N/all]: ${PLAIN}")" confirm
    if [[ ! "$confirm" =~ ^([Yy]|all)$ ]]; then
        return
    fi

    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    rm -f "$SERVICE_FILE" "$BIN_PATH" "$CTL_PATH"
    systemctl daemon-reload

    if [[ "$confirm" == "all" ]]; then
        rm -rf "$INSTALL_DIR"
        ok "已彻底卸载并删除所有数据。"
    else
        ok "已卸载程序与服务，数据目录保留在 ${INSTALL_DIR}。"
    fi
}

show_menu() {
    clear 2>/dev/null || true
    local status_text="${RED}未运行${PLAIN}"
    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
        status_text="${GREEN}运行中${PLAIN}"
    fi

    echo "==================================================="
    echo "          LiuAISwitch VPS 管理脚本 (las)"
    echo "          当前状态: ${status_text}"
    echo "==================================================="
    echo "  1. 安装 / 重新配置 LiuAISwitch"
    echo "  2. 更新到最新版本 (保留数据)"
    echo "  3. 修改端口 / Token / TLS 证书配置"
    echo "  4. 启动服务"
    echo "  5. 停止服务"
    echo "  6. 重启服务"
    echo "  7. 查看实时日志"
    echo "  8. 卸载 LiuAISwitch"
    echo "  0. 退出"
    echo "==================================================="
    read -rp "请输入选项 [0-8]: " choice
    case "$choice" in
        1) do_install ;;
        2) do_update ;;
        3) configure_env && systemctl restart "$SERVICE_NAME" && print_access_info ;;
        4) systemctl start "$SERVICE_NAME" && ok "服务已启动" ;;
        5) systemctl stop "$SERVICE_NAME" && ok "服务已停止" ;;
        6) systemctl restart "$SERVICE_NAME" && ok "服务已重启" ;;
        7) journalctl -u "$SERVICE_NAME" -f -n 50 ;;
        8) do_uninstall ;;
        0) exit 0 ;;
        *) warn "无效选项" ;;
    esac
}

check_root
# 若首次通过 curl 管道执行且尚未安装，直接进入安装流程；否则显示管理菜单
if [[ ! -f "$BIN_PATH" && ( "$0" == "/dev/fd/"* || "$0" == "/proc/self/fd/"* || "$1" == "install" ) ]]; then
    do_install
else
    show_menu
fi
