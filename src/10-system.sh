
# =========================================================
# 03. ОПРЕДЕЛЕНИЕ СИСТЕМЫ И СОСТОЯНИЕ SSH
# =========================================================
detect_system() {
    local ID="" VERSION_ID="" PRETTY_NAME=""
    if [ -r /etc/os-release ]; then
        . /etc/os-release
    fi
    SYSTEM_NAME="${PRETTY_NAME:-не определена}"
    SYSTEM_SUPPORTED=0
    case "$ID:$VERSION_ID" in
        debian:12|debian:13|ubuntu:20.04|ubuntu:22.04|ubuntu:24.04|ubuntu:25.04|ubuntu:25.10|ubuntu:26.04|ubuntu:26.10)
            SYSTEM_SUPPORTED=1 ;;
    esac
}


# На Ubuntu 22.10+ порт слушает ssh.socket, а Port в sshd_config на него
# не влияет: systemd создаёт слушатель по ListenStream из юнита. Поэтому
# фактический порт берём из сокета, если он активен.
ssh_socket_listen_port() {
    local listen
    command_exists systemctl || return 1
    systemctl is-active --quiet ssh.socket 2>/dev/null || return 1
    listen=$(systemctl show ssh.socket -p Listen --value 2>/dev/null)
    [ -n "$listen" ] || return 1
    printf '%s\n' "$listen" | grep -oE ':[0-9]{1,5} \(Stream\)' | head -n1 | tr -dc '0-9'
}

get_ssh_configured_port() {
    local port
    port=$(ssh_socket_listen_port 2>/dev/null)
    if [ -z "$port" ]; then
        port=$(sshd -T 2>/dev/null | awk 'tolower($1) == "port" {print $2; exit}')
    fi
    if [ -z "$port" ]; then
        port=$(grep -E '^[[:space:]]*Port[[:space:]]+[0-9]+' "$sshconfigfile" 2>/dev/null | awk '{print $2}' | tail -n1)
    fi
    [ -z "$port" ] && port=22
    echo "$port"
}

refresh_ssh_state() {
    ssh_port="$(get_ssh_configured_port)"
    if [ -n "${SSH_CONNECTION:-}" ]; then
        read -r ssh_client_ip ssh_client_port ssh_server_ip ssh_session_port <<< "$SSH_CONNECTION"
        running_via_ssh=1
    else
        ssh_client_ip=""
        ssh_client_port=""
        ssh_server_ip=""
        ssh_session_port=""
        running_via_ssh=0
    fi
}

show_ssh_state() {
    echo "${colors[y]}Текущая SSH-сессия${colors[x]}"
    echo
    if [ "$running_via_ssh" -eq 1 ]; then
        printf "%-24s%s:%s\n" "Клиент:" "$ssh_client_ip" "$ssh_client_port"
        printf "%-24s%s\n" "IP сервера:" "$ssh_server_ip"
        printf "%-24s%s\n" "Порт текущей сессии:" "$ssh_session_port"
        printf "%-24s%s\n" "Настроенный SSH-порт:" "$ssh_port"
        if [ "$ssh_session_port" != "$ssh_port" ]; then
            echo
            echo "${colors[r]}ВНИМАНИЕ${colors[x]}"
            echo "Текущая SSH-сессия работает через TCP/$ssh_session_port."
            echo "В конфигурации sshd уже установлен TCP/$ssh_port."
            echo "Новые подключения должны выполняться через TCP/$ssh_port."
        fi
    else
        echo "${colors[c]}Текущая сессия не является SSH-соединением.${colors[x]}"
    fi
}
