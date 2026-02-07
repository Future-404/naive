#!/bin/bash

# 定义颜色和配置文件路径
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
PLAIN='\033[0m'
NAIVE_CONFIG="/etc/caddy/naive.conf"

# --- 功能函数 ---

# 开启 BBR 优化
enable_bbr() {
    echo -e "${YELLOW}[INFO] 正在检查 BBR 状态...${PLAIN}"
    if sysctl net.ipv4.tcp_congestion_control | grep -q "bbr"; then
        echo -e "${GREEN}[INFO] BBR 已经开启。${PLAIN}"
    else
        echo -e "${YELLOW}[INFO] 正在开启 BBR 优化...${PLAIN}"
        sed -i '/net.core.default_qdisc/d' /etc/sysctl.conf
        sed -i '/net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf
        echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
        echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
        sysctl -p > /dev/null
        echo -e "${GREEN}[INFO] BBR 开启成功！${PLAIN}"
    fi
}

# 显示客户端配置
show_client_config() {
    # 从配置文件加载变量
    if [ ! -f "$NAIVE_CONFIG" ]; then
        echo -e "${RED}[ERROR] 配置文件 ${NAIVE_CONFIG} 未找到！${PLAIN}"
        return 1
    fi
    source "$NAIVE_CONFIG"

    echo ""
    echo -e "${GREEN}=============================================${PLAIN}"
    echo -e "${GREEN}           NaïveProxy 配置信息           ${PLAIN}"
    echo -e "${GREEN}=============================================${PLAIN}"
    echo -e "域名 (SNI): ${DOMAIN}"
    echo -e "用户名: ${PROXY_USER}"
    echo -e "密码:   ${PROXY_PASS}"
    echo -e "端口:   ${PORT}"
    echo ""
    echo -e "${YELLOW}--- NekoBox / 剪贴板导入链接 ---${PLAIN}"
    echo -e "naive+https://${PROXY_USER}:${PROXY_PASS}@${DOMAIN}:${PORT}?padding=true#Naive-${DOMAIN}"
    echo ""
    echo -e "${YELLOW}--- config.json (电脑端) ---${PLAIN}"
    echo "{
  \"listen\": \"socks://127.0.0.1:1080\",
  \"proxy\": \"https://${PROXY_USER}:${PROXY_PASS}@${DOMAIN}:${PORT}\" 
}"
    echo -e "${GREEN}=============================================${PLAIN}"
}

# 部署 NaiveProxy
deploy_naive() {
    echo -e "${GREEN}--> 开始部署 NaïveProxy...${PLAIN}"
    
    # 0. 开启 BBR
    enable_bbr
    if ! command -v go &> /dev/null; then
        echo -e "${YELLOW}[INFO] 未检测到 Go 环境，正在获取最新版本信息...${PLAIN}"
        LATEST_GO_VERSION=$(curl -sL https://go.dev/VERSION?m=text | head -n 1)
        if [ -z "$LATEST_GO_VERSION" ]; then
            LATEST_GO_VERSION="go1.25.7"
            echo -e "${RED}[WARN] 获取最新版本失败，使用默认版本: ${LATEST_GO_VERSION}${PLAIN}"
        else
            echo -e "${GREEN}[INFO] 检测到 Go 最新版本: ${LATEST_GO_VERSION}${PLAIN}"
        fi
        GO_FILE="${LATEST_GO_VERSION}.linux-amd64.tar.gz"
        echo -e "${YELLOW}[INFO] 正在下载并安装 ${LATEST_GO_VERSION}...${PLAIN}"
        wget -q -O "$GO_FILE" "https://go.dev/dl/$GO_FILE"
        if [ $? -ne 0 ]; then
            echo -e "${RED}[ERROR] 下载 Go 安装包失败！${PLAIN}"
            exit 1
        fi
        rm -rf /usr/local/go && tar -C /usr/local -xzf "$GO_FILE"
        export PATH=$PATH:/usr/local/go/bin
        if ! grep -q "/usr/local/go/bin" ~/.profile; then
            echo "export PATH=\$PATH:/usr/local/go/bin" >> ~/.profile
        fi
        rm "$GO_FILE"
    else
        echo -e "${GREEN}[INFO] Go 环境已存在: $(go version)${PLAIN}"
    fi
    export PATH=$PATH:/usr/local/go/bin

    # 2. 安装 xcaddy
    if [ ! -f "$HOME/go/bin/xcaddy" ]; then
        echo -e "${YELLOW}[INFO] 正在安装 xcaddy 构建工具...${PLAIN}"
        go install github.com/caddyserver/xcaddy/cmd/xcaddy@latest
    fi

    # 3. 收集用户输入
    echo ""
    read -p "请输入解析到本机的域名 (例如 example.space): " DOMAIN
    read -p "请输入用于申请证书的邮箱 (例如 your@mail.com): " EMAIL
    read -p "请输入代理用户名 (回车随机生成): " PROXY_USER
    if [ -z "$PROXY_USER" ]; then
        PROXY_USER=$(tr -dc 'a-z0-9' </dev/urandom | head -c 8)
        echo -e "${YELLOW}已生成随机用户名: ${PROXY_USER}${PLAIN}"
    fi
    read -p "请输入代理密码 (回车随机生成 UUID): " PROXY_PASS
    if [ -z "$PROXY_PASS" ]; then
        PROXY_PASS=$(cat /proc/sys/kernel/random/uuid)
        echo -e "${YELLOW}已生成随机密码: ${PROXY_PASS}${PLAIN}"
    fi
    read -p "请输入代理端口 (回车默认 443): " PORT
    if [ -z "$PORT" ]; then
        PORT="443"
    fi

    # 4. 自动放行防火墙端口
    echo -e "${YELLOW}[INFO] 正在配置防火墙，放行端口 ${PORT} (TCP/UDP)...${PLAIN}"
    ufw allow ${PORT}/tcp
    ufw allow ${PORT}/udp
    ufw reload
    echo -e "${GREEN}[INFO] 防火墙配置完毕。${PLAIN}"

    # 5. 构建 Caddy
    echo -e "${YELLOW}[INFO] 开始构建 Caddy，这可能需要几分钟...${PLAIN}"
    $HOME/go/bin/xcaddy build --with github.com/caddyserver/forwardproxy=github.com/klzgrad/forwardproxy@naive
    if [ ! -f "./caddy" ]; then
        echo -e "${RED}[ERROR] Caddy 构建失败，请检查网络或日志。${PLAIN}"
        exit 1
    fi
    mv ./caddy /usr/bin/caddy
    chmod +x /usr/bin/caddy
    setcap cap_net_bind_service=+ep /usr/bin/caddy

    # 6. 生成 Caddyfile 和配置文件
    mkdir -p /etc/caddy
    mkdir -p /var/www/html
    echo "{\"code\":403,\"msg\":\"Access denied. Your IP address is not in the whitelist.\",\"data\":null}" > /var/www/html/index.html
    
    cat > /etc/caddy/Caddyfile <<EOF
{
    order forward_proxy before file_server
}
:${PORT}, ${DOMAIN} {
    tls ${EMAIL}
    forward_proxy {
        basic_auth ${PROXY_USER} ${PROXY_PASS}
        hide_ip
        hide_via
        probe_resistance
    }
    file_server {
        root /var/www/html
    }
}
EOF

    # 保存配置
    echo "DOMAIN=${DOMAIN}" > "$NAIVE_CONFIG"
    echo "EMAIL=${EMAIL}" >> "$NAIVE_CONFIG"
    echo "PROXY_USER=${PROXY_USER}" >> "$NAIVE_CONFIG"
    echo "PROXY_PASS=${PROXY_PASS}" >> "$NAIVE_CONFIG"
    echo "PORT=${PORT}" >> "$NAIVE_CONFIG"

    # 7. 配置 Systemd 服务
    cat > /etc/systemd/system/naive.service <<EOF
[Unit]
Description=Caddy with NaiveProxy
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Requires=network-online.target
[Service]
User=root
Group=root
ExecStart=/usr/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/bin/caddy reload --config /etc/caddy/Caddyfile
TimeoutStopSec=5s
LimitNOFILE=1048576
LimitNPROC=512
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE
[Install]
WantedBy=multi-user.target
EOF

    # 8. 启动服务
    echo -e "${YELLOW}[INFO] 正在启动服务...${PLAIN}"
    systemctl daemon-reload
    systemctl enable naive
    systemctl restart naive

    echo -e "${GREEN}--> NaïveProxy 部署成功！${PLAIN}"
    show_client_config
}

# 卸载 NaiveProxy
uninstall_naive() {
    echo -e "${RED}--> 开始卸载 NaïveProxy...${PLAIN}"
    
    # 停止并禁用服务
    systemctl stop naive
    systemctl disable naive
    echo "[OK] 服务已停止并禁用"

    # 移除 service 文件
    rm -f /etc/systemd/system/naive.service
    systemctl daemon-reload
    echo "[OK] Systemd 服务文件已移除"

    # 关闭防火墙端口
    if [ -f "$NAIVE_CONFIG" ]; then
        source "$NAIVE_CONFIG"
        ufw delete allow ${PORT}/tcp
        ufw delete allow ${PORT}/udp
        ufw reload
        echo "[OK] 防火墙规则已移除 (端口: ${PORT})"
    fi

    # 移除文件
    rm -f /usr/bin/caddy
    echo "[OK] Caddy 主程序已移除"
    rm -rf /etc/caddy
    echo "[OK] Caddy 配置文件目录已移除"
    rm -rf /var/www/html
    echo "[OK] Web 根目录已移除"

    echo -e "${GREEN}--> 卸载完成。${PLAIN}"
    echo -e "${YELLOW}注意: Go 环境未被卸载。${PLAIN}"
}


# --- 主菜单 ---
main_menu() {
    clear
    echo -e "${GREEN}=============================================${PLAIN}"
    echo -e "${GREEN}      NaïveProxy + Caddy 管理脚本      ${PLAIN}"
    echo -e "${GREEN}=============================================${PLAIN}"
    echo -e "请选择操作:"
    echo -e "1. 部署 NaïveProxy"
    echo -e "2. 查看订阅信息"
    echo -e "3. 卸载 NaïveProxy"
    echo -e "0. 退出脚本"
    echo ""
    read -p "请输入选项 [0-3]: " choice

    case "$choice" in
        1)
            deploy_naive
            ;;
        2)
            show_client_config
            ;;
        3)
            uninstall_naive
            ;;
        0)
            exit 0
            ;;
        *)
            echo -e "${RED}无效选项，请输入正确的数字。${PLAIN}"
            ;;
    esac
}

# --- 脚本入口 ---
main_menu