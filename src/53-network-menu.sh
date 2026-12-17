# --- Управление интерфейсами ---
network_interfaces_menu() {
    local c
    while true; do
        echo
        echo "${colors[g]}=== Управление интерфейсами ===${colors[x]}"
        network_list_interfaces
        echo
        echo "1. Поднять интерфейс (up)"
        echo "2. Отключить интерфейс (down)"
        echo "3. Перезагрузить сеть"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1)
                network_select_interface || { pause_menu; continue; }
                if ip link set dev "$NET_SELECTED_IFACE" up; then
                    echo "${colors[g]}[OK] Интерфейс поднят.${colors[x]}"
                else
                    echo "${colors[r]}[ERROR]${colors[x]}"
                fi
                ;;
            2)
                network_select_interface || { pause_menu; continue; }
                if [ "$running_via_ssh" -eq 1 ] && [ "$NET_SELECTED_IFACE" = "$(network_get_default_interface)" ]; then
                    echo "${colors[r]}ВНИМАНИЕ: это интерфейс, через который может проходить текущая SSH-сессия.${colors[x]}"
                    show_ssh_state
                fi
                confirm_dangerous "Отключить интерфейс $NET_SELECTED_IFACE?" || { pause_menu; continue; }
                if ip link set dev "$NET_SELECTED_IFACE" down; then
                    echo "${colors[g]}[OK] Интерфейс отключён.${colors[x]}"
                else
                    echo "${colors[r]}[ERROR]${colors[x]}"
                fi
                ;;
            3) network_restart ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

network_restart() {
    network_select_interface || return
    local iface="$NET_SELECTED_IFACE"
    network_require_backend "$iface" || return 1
    echo "${colors[y]}Перезапуск сетевой службы применит текущую сохранённую конфигурацию (может отличаться от состояния runtime).${colors[x]}"
    if [ "$running_via_ssh" -eq 1 ]; then
        show_ssh_state
        echo
        confirm_dangerous "Перезапустить сеть? Текущая SSH-сессия может быть разорвана." || return
    else
        confirm "Перезапустить сетевую службу?" "n" || return
    fi
    case "$NET_BACKEND" in
        netplan)
            if netplan apply; then
                echo "${colors[g]}[OK] Сеть перезапущена (netplan apply).${colors[x]}"
            else
                echo "${colors[r]}[ERROR] Ошибка применения netplan.${colors[x]}"
            fi
            ;;
        networkmanager)
            if nmcli con up "$NET_NM_UUID"; then
                echo "${colors[g]}[OK] NetworkManager перезапущен.${colors[x]}"
            else
                echo "${colors[r]}[ERROR] Ошибка перезапуска NetworkManager.${colors[x]}"
            fi
            ;;
        networkd)
            if networkctl reconfigure "$iface"; then
                echo "${colors[g]}[OK] systemd-networkd перезапущен.${colors[x]}"
            else
                echo "${colors[r]}[ERROR] Ошибка перезапуска systemd-networkd.${colors[x]}"
            fi
            ;;
        interfaces)
            ifdown "$iface" 2>/dev/null
            if ifup "$iface"; then
                echo "${colors[g]}[OK] Интерфейс $iface перезапущен (ifupdown).${colors[x]}"
            else
                echo "${colors[r]}[ERROR] Не удалось поднять $iface.${colors[x]}"
                return 1
            fi
            ;;
        *)
            echo "${colors[r]}Не удалось определить сетевой backend, перезапуск отменён.${colors[x]}"
            return 1
            ;;
    esac
}


# --- Диагностика сети ---
network_diagnostics_menu() {
    local c
    while true; do
        menu_break
        echo "${colors[g]}=== Диагностика сети ===${colors[x]}"
        echo "1. ip addr"
        echo "2. ip link"
        echo "3. ip route"
        echo "4. Проверить gateway"
        echo "5. Проверить DNS"
        echo "6. Ping IP"
        echo "7. Ping hostname"
        echo "8. Показать открытые локальные порты"
        echo "9. Показать активные TCP/UDP соединения"
        echo "10. Проверить удалённый TCP-порт"
        echo "11. Показать DNS-конфигурацию"
        echo "12. Показать текущую SSH-сессию"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ip addr ;;
            2) ip link ;;
            3) ip route ;;
            4)
                local gw; gw=$(network_get_default_gateway)
                if [ -n "$gw" ] && ping -c3 -W2 "$gw" >/dev/null 2>&1; then
                    echo "${colors[g]}[OK] Gateway $gw доступен.${colors[x]}"
                else
                    echo "${colors[r]}[FAIL] Gateway недоступен.${colors[x]}"
                fi
                ;;
            5)
                if getent hosts ya.ru >/dev/null 2>&1; then
                    echo "${colors[g]}[OK] DNS резолвинг работает.${colors[x]}"
                else
                    echo "${colors[r]}[FAIL] DNS резолвинг не работает.${colors[x]}"
                    if [ -n "$(network_get_dns)" ] && ! network_dns_is_effective; then
                        echo "${colors[y]}DNS записаны в конфиге, но не применены к резолверу (/etc/resolv.conf без nameserver).${colors[x]}"
                        echo "${colors[y]}Откройте «Настроить DNS» → 3. Изменить DNS (весь список) и подтвердите список.${colors[x]}"
                    fi
                fi
                ;;
            6)
                local target_ip; read -r -p "IP для ping: " target_ip || continue
                [ -n "$target_ip" ] || continue
                ping -c4 "$target_ip"
                ;;
            7)
                local target_host; read -r -p "Hostname для ping: " target_host || continue
                [ -n "$target_host" ] || continue
                ping -c4 "$target_host"
                ;;
            8)
                if command_exists ss; then ss -tulnp; else netstat -tulnp; fi
                ;;
            9)
                if command_exists ss; then ss -tunp; else netstat -tunp; fi
                ;;
            10)
                local rhost rport
                read -r -p "Хост: " rhost || continue
                [ -n "$rhost" ] || continue
                read -r -p "Порт: " rport || continue
                [ -n "$rport" ] || continue
                if validate_port "$rport"; then
                    if timeout 3 bash -c "echo >/dev/tcp/$rhost/$rport" 2>/dev/null; then
                        echo "${colors[g]}[OK] Порт $rport на $rhost открыт.${colors[x]}"
                    else
                        echo "${colors[r]}[FAIL] Порт $rport на $rhost недоступен.${colors[x]}"
                    fi
                else
                    echo "${colors[r]}Некорректный порт.${colors[x]}"
                fi
                ;;
            11)
                if command_exists resolvectl; then resolvectl dns; else cat /etc/resolv.conf; fi
                ;;
            12)
                refresh_ssh_state
                show_ssh_state
                ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

# --- Hostname (перенесено из раздела "Настройка программ") ---
setup_hostname() {
    echo "${colors[g]}Установка hostname${colors[x]}"
    local current_hostname new_hostname
    current_hostname=$(hostname)
    echo "Текущее имя хоста: $current_hostname"
    if confirm "${colors[y]}Хотите изменить имя хоста?${colors[x]}" "n"; then
        read -r -p "Введите новое имя хоста (Enter — назад): " new_hostname || return 0
        [ -n "$new_hostname" ] || return 0
        if ! validate_hostname "$new_hostname"; then
            echo "${colors[r]}Имя хоста должно содержать только буквы, цифры и дефисы, и не быть пустым.${colors[x]}"
            return 1
        fi
        echo "$new_hostname" > /etc/hostname
        hostname "$new_hostname"
        currhostname="$new_hostname"
        backup_file /etc/hosts >/dev/null
        if grep -qE '^[[:space:]]*127\.0\.1\.1[[:space:]]' /etc/hosts; then
            sed -i "s/^127\.0\.1\.1[[:space:]]\+.*$/127.0.1.1\t$new_hostname/" /etc/hosts
        else
            printf '127.0.1.1\t%s\n' "$new_hostname" >> /etc/hosts
        fi
        # cloud-init иначе вернёт старое имя при следующей загрузке.
        if [ -d /etc/cloud/cloud.cfg.d ]; then
            printf 'preserve_hostname: true\n' > /etc/cloud/cloud.cfg.d/99-setup-sh-preserve-hostname.cfg
            echo "${colors[c]}cloud-init: preserve_hostname=true (имя не будет перезаписано при загрузке).${colors[x]}"
        fi
        echo "${colors[y]}Имя хоста успешно изменено на $new_hostname.${colors[x]}"
    else
        echo "${colors[r]}Отмена изменения имени хоста.${colors[x]}"
    fi
}

# --- Главное меню раздела "Настройка сети" ---
network_menu() {
    local c
    while true; do
        menu_break
        echo "${colors[g]}=== Настройка сети ===${colors[x]}"
        echo
        network_show_status
        echo
        echo "1. Показать полную конфигурацию сети"
        echo "2. Настроить IPv4"
        echo "3. DHCP / статический IPv4"
        echo "4. Изменить gateway"
        echo "5. Настроить DNS"
        echo "6. Настроить IPv6"
        echo "7. Управление маршрутами"
        echo "8. Изменить MTU"
        echo "9. Изменить MAC-адрес"
        echo "10. Нормализовать DHCP client-id (MAC вместо DUID)"
        echo "11. Управление интерфейсами"
        echo "12. Изменить hostname"
        echo "13. Диагностика сети"
        echo "0. Назад"
        read -r -p "${colors[y]}Выбор:${colors[x]} " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) network_show_full_config; pause_menu ;;
            2) network_configure_ipv4; pause_menu ;;
            3) network_configure_dhcp; pause_menu ;;
            4) network_configure_gateway; pause_menu ;;
            5) network_configure_dns ;;
            6) network_configure_ipv6; pause_menu ;;
            7) network_routes_menu ;;
            8) network_change_mtu; pause_menu ;;
            9) network_change_mac; pause_menu ;;
            10) network_fix_dhcp_clientid; pause_menu ;;
            11) network_interfaces_menu ;;
            12) setup_hostname; pause_menu ;;
            13) network_diagnostics_menu ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
    done
}
