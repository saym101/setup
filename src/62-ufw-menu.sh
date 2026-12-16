# --- Сводка состояния и главное меню UFW ---
# Реально слушающие TCP/UDP порты — не зависит от состояния/правил UFW.
# Нужно для случая "зашли настраивать UFW на уже работающем сервере"
# (например, FastPanel с его 80/443/FTP) — правила UFW тут ни при чём,
# порт слушается и доступен снаружи независимо от того, что скажет UFW,
# пока сам UFW не включён (или включён, но правила это явно не разрешают
# и не запрещают — связи между списком правил и реальным listen нет).
ufw_listening_ports() {
    command_exists ss || return 0
    {
        ss -tlnp 2>/dev/null | tail -n +2 | awk '{print "tcp", $4, $NF}'
        ss -ulnp 2>/dev/null | tail -n +2 | awk '{print "udp", $4, $NF}'
    } | while read -r proto addr proc; do
        local port host scope
        port="${addr##*:}"
        host="${addr%:*}"
        # 0.0.0.0/[::] — слушает на всех интерфейсах, реально доступно снаружи
        # (если не блокирует UFW). 127.0.0.1/[::1] — только с этой же машины,
        # например SSH-туннель/port-forward: такое не нужно "закрывать", оно
        # и так снаружи не видно. Конкретный IP — привязано только к нему.
        case "$host" in
            0.0.0.0|"[::]") scope="" ;;
            127.0.0.1|"[::1]") scope="localhost" ;;
            *) scope="$host" ;;
        esac
        proc=$(echo "$proc" | sed -n 's/.*(("\([^"]*\)".*/\1/p')
        printf "%s/%s\t%s\t%s\n" "$proto" "$port" "${proc:-?}" "$scope"
    done | sort -t/ -k2,2n -k1,1 | uniq
}

ufw_show_summary() {
    local installed="нет" status="—" ipv6="—" logging="—" default_in default_out default_routed rules_count=0
    if ufw_is_installed; then
        installed="да"
        status=$(ufw status | awk -F': ' '/^Status/{print $2}')
        if grep -qi '^IPV6=yes' /etc/default/ufw 2>/dev/null; then ipv6="включён"; else ipv6="выключен"; fi
        logging=$(ufw_show_logging | awk -F': ' '{print $2}')
        default_in=$(ufw status verbose | grep -i "Default:" | sed -n 's/.*Default: \([a-z]*\) (incoming).*/\1/p')
        default_out=$(ufw status verbose | grep -i "Default:" | sed -n 's/.*, \([a-z]*\) (outgoing).*/\1/p')
        default_routed=$(ufw status verbose | grep -i "Default:" | sed -n 's/.*, \([a-z]*\) (routed).*/\1/p')
        rules_count=$(ufw status numbered | grep -c "^\[")
    fi

    echo "${colors[g]}=== UFW ===${colors[x]}"
    echo
    printf "%-18s%s\n" "Installed:" "$installed"
    printf "%-18s%s\n" "Status:" "$status"
    printf "%-18s%s\n" "Logging:" "$logging"
    printf "%-18s%s\n" "IPv6:" "$ipv6"
    echo
    echo "Default:"
    printf " %-17s%s\n" "incoming:" "${default_in:-—}"
    printf " %-17s%s\n" "outgoing:" "${default_out:-—}"
    printf " %-17s%s\n" "routed:" "${default_routed:-—}"
    echo
    printf "%-18s%s\n" "SSH configured:" "TCP/$ssh_port"
    [ -n "$ssh_session_port" ] && printf "%-18s%s\n" "SSH session:" "TCP/$ssh_session_port"
    [ -n "$ssh_client_ip" ] && printf "%-18s%s\n" "SSH client:" "$ssh_client_ip"
    echo
    printf "%-18s%s\n" "Rules:" "$rules_count"
    echo
    echo "${colors[p]}${colors[b]}Реально слушающие порты (не зависит от правил UFW):${colors[x]}"
    local ports_info
    ports_info=$(ufw_listening_ports)
    if [ -n "$ports_info" ]; then
        echo "$ports_info" | while IFS=$'\t' read -r portproto proc scope; do
            case "$scope" in
                "") printf "${colors[p]} %-10s${colors[x]}%s\n" "$portproto" "$proc" ;;
                localhost) printf "${colors[c]} %-10s${colors[x]}%-18s${colors[c]}(только localhost, снаружи недоступен)${colors[x]}\n" "$portproto" "$proc" ;;
                *) printf "${colors[p]} %-10s${colors[x]}%-18s${colors[c]}(только $scope)${colors[x]}\n" "$portproto" "$proc" ;;
            esac
        done
    else
        echo "  —"
    fi
}

ufw_menu() {
    local c
    if ! ufw_is_installed; then
        if confirm "UFW не установлен. Установить?" "y"; then
            ufw_install || return
        else
            return
        fi
    fi
    while true; do
        menu_break
        ufw_show_summary
        echo
        echo "1.  Управление UFW"
        echo "2.  Показать правила"
        echo "3.  Правила портов"
        echo "4.  Правила IP / подсетей"
        echo "5.  Правила интерфейсов"
        echo "6.  Исходящий трафик"
        echo "7.  Routed / Forward"
        echo "8.  Защита SSH"
        echo "9.  Профили приложений"
        echo "10. Логирование"
        echo "11. Политики по умолчанию"
        echo "12. Расширенный конструктор правила"
        echo "13. Резервная копия / восстановление"
        echo "0.  Назад"
        read -r -p "${colors[y]}Выбор:${colors[x]} " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ufw_service_menu ;;
            2) ufw_show_verbose_status; pause_menu ;;
            3) ufw_ports_menu ;;
            4) ufw_ip_menu ;;
            5) ufw_interface_menu ;;
            6) ufw_outgoing_menu ;;
            7) ufw_routed_menu ;;
            8) ufw_ssh_menu ;;
            9) ufw_app_menu ;;
            10) ufw_logging_menu ;;
            11) ufw_set_default_policies; pause_menu ;;
            12) ufw_rule_builder; pause_menu ;;
            13) ufw_backup_menu ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
    done
}

configure_ufw() {
    ufw_menu
}
