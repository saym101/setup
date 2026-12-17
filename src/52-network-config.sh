# --- Общий диспетчер применения по backend ---
network_apply_config() {
    local iface="$1" mode="$2" ip="$3" cidr="$4" gw="$5" dns="$6"
    network_require_backend "$iface" || return 1
    case "$NET_BACKEND" in
        netplan) network_apply_netplan "$iface" "$mode" "$ip" "$cidr" "$gw" "$dns" ;;
        networkmanager) network_apply_nm "$iface" "$mode" "$ip" "$cidr" "$gw" "$dns" ;;
        networkd) network_apply_networkd "$iface" "$mode" "$ip" "$cidr" "$gw" "$dns" ;;
        interfaces) network_apply_interfaces "$iface" "$mode" "$ip" "$cidr" "$gw" "$dns" ;;
        *)
            echo "${colors[r]}Не удалось определить сетевой backend. Изменение отменено.${colors[x]}"
            return 1
            ;;
    esac
}

network_show_after_change() {
    local iface="$1" gw
    gw=$(network_get_default_gateway)
    echo
    echo "${colors[g]}=== Новая конфигурация ===${colors[x]}"
    printf "%-12s%s\n" "Interface:" "$iface"
    printf "%-12s%s\n" "MAC:" "$(cat "/sys/class/net/$iface/address" 2>/dev/null)"
    printf "%-12s%s\n" "IPv4:" "$(network_get_interface_ipv4 "$iface")"
    printf "%-12s%s\n" "IPv6:" "$(network_get_interface_ipv6 "$iface")"
    printf "%-12s%s\n" "Gateway:" "$gw"
    printf "%-12s%s\n" "DNS:" "$(network_get_dns)"
    printf "%-12s%s\n" "MTU:" "$(cat "/sys/class/net/$iface/mtu" 2>/dev/null)"
    echo
    if ip link show dev "$iface" 2>/dev/null | grep -q "state UP"; then
        echo "${colors[g]}[OK] Interface UP${colors[x]}"
    else
        echo "${colors[r]}[FAIL] Interface UP${colors[x]}"
    fi
    if [ -n "$gw" ] && ping -c1 -W2 "$gw" >/dev/null 2>&1; then
        echo "${colors[g]}[OK] Gateway${colors[x]}"
    else
        echo "${colors[r]}[FAIL] Gateway${colors[x]}"
    fi
    if getent hosts ya.ru >/dev/null 2>&1; then
        echo "${colors[g]}[OK] DNS resolve${colors[x]}"
    else
        echo "${colors[r]}[FAIL] DNS resolve${colors[x]}"
    fi
    if [ "$running_via_ssh" -eq 1 ]; then
        echo "${colors[g]}[OK] Текущая SSH-сессия активна${colors[x]}"
    fi
    network_check_dns_health
}

# Проверяет, что после изменения сети остались рабочие DNS-серверы,
# и при необходимости сразу предлагает их настроить.
network_check_dns_health() {
    if [ -z "$(network_get_dns)" ] || ! getent hosts ya.ru >/dev/null 2>&1; then
        echo
        echo "${colors[r]}ВНИМАНИЕ: DNS не отвечает или список серверов пуст (/etc/resolv.conf).${colors[x]}"
        confirm "Настроить DNS сейчас?" "y" && network_configure_dns
    fi
}

# --- IPv4: настройка / DHCP-Static ---
network_configure_ipv4() {
    network_select_interface || return
    local iface="$NET_SELECTED_IFACE"
    network_require_backend "$iface" || return 1

    local cur_ip cur_cidr cur_gw cur_dns cur_addr
    cur_addr=$(network_get_interface_ipv4 "$iface")
    cur_ip="${cur_addr%%/*}"
    cur_cidr="${cur_addr##*/}"
    [ -z "$cur_cidr" ] || [ "$cur_cidr" = "$cur_addr" ] && cur_cidr=24
    cur_gw=$(network_get_default_gateway)
    cur_dns=$(network_get_dns)
    if [ -z "$cur_dns" ]; then
        cur_dns="1.1.1.1 8.8.8.8"
        echo "${colors[y]}Текущие DNS не обнаружены, подставлены значения по умолчанию.${colors[x]}"
    fi

    local new_ip new_cidr new_gw new_dns
    echo "${colors[c]}Enter — оставить значение в скобках; очистить поле и нажать Enter — отмена.${colors[x]}"
    read -r -e -i "$cur_ip" -p "IPv4 [$cur_ip]: " new_ip || return 1
    [ -n "$new_ip" ] || { echo "${colors[c]}Отменено.${colors[x]}"; return 1; }
    new_ip="${new_ip:-$cur_ip}"
    read -r -e -i "$cur_cidr" -p "CIDR [$cur_cidr]: " new_cidr || return 1
    [ -n "$new_cidr" ] || { echo "${colors[c]}Отменено.${colors[x]}"; return 1; }
    new_cidr="${new_cidr:-$cur_cidr}"
    if [ -n "$cur_gw" ]; then
        read -r -e -i "$cur_gw" -p "Gateway [$cur_gw]: " new_gw || return 1
        [ -n "$new_gw" ] || { echo "${colors[c]}Отменено.${colors[x]}"; return 1; }
        new_gw="${new_gw:-$cur_gw}"
    else
        read -r -p "Gateway (можно пусто — без шлюза): " new_gw || return 1
    fi
    read -r -e -i "$cur_dns" -p "DNS [$cur_dns]: " new_dns || return 1
    [ -n "$new_dns" ] || { echo "${colors[c]}Отменено.${colors[x]}"; return 1; }
    new_dns="${new_dns:-$cur_dns}"

    if ! validate_ipv4 "$new_ip"; then
        echo "${colors[r]}Некорректный IPv4-адрес.${colors[x]}"
        return 1
    fi
    if ! validate_cidr_prefix "$new_cidr" 32; then
        echo "${colors[r]}Некорректный CIDR.${colors[x]}"
        return 1
    fi
    if [ -n "$new_gw" ] && ! validate_ipv4 "$new_gw"; then
        echo "${colors[r]}Некорректный gateway.${colors[x]}"
        return 1
    fi
    if [ -z "$new_gw" ]; then
        echo "${colors[y]}ВНИМАНИЕ: gateway пуст — маршрута по умолчанию не будет, внешняя сеть станет недоступна.${colors[x]}"
        echo "${colors[y]}Обычно шлюз задаётся здесь; изменить только его можно в пункте 4.${colors[x]}"
    fi
    local d
    for d in $new_dns; do
        if ! validate_ipv4 "$d" && ! validate_ipv6 "$d"; then
            echo "${colors[r]}Некорректный DNS-адрес: $d${colors[x]}"
            return 1
        fi
    done

    if [ -z "$new_dns" ]; then
        echo "${colors[r]}ВНИМАНИЕ: список DNS пуст. После применения сервер останется без DNS-серверов.${colors[x]}"
        confirm_dangerous "Продолжить без DNS?" || { echo "${colors[c]}Отменено.${colors[x]}"; return 1; }
    fi

    if [ "$running_via_ssh" -eq 1 ]; then
        echo
        echo "${colors[r]}ВНИМАНИЕ${colors[x]}"
        echo "Вы подключены к серверу через SSH."
        echo "Текущий адрес сервера: $ssh_server_ip"
        echo "Новый адрес: $new_ip"
        echo "После применения текущая SSH-сессия может быть разорвана."
        echo
        confirm_dangerous "Продолжить смену IP-адреса?" || { echo "${colors[c]}Отменено.${colors[x]}"; return 1; }
    else
        confirm "Применить новую конфигурацию IPv4?" "n" || return 1
    fi

    if network_apply_config "$iface" "static" "$new_ip" "$new_cidr" "$new_gw" "$new_dns"; then
        network_show_after_change "$iface"
    else
        echo "${colors[r]}Применение конфигурации не выполнено.${colors[x]}"
    fi
}

network_configure_dhcp() {
    network_select_interface || return
    local iface="$NET_SELECTED_IFACE" mode_choice
    echo "1. DHCP"
    echo "2. Static"
    read -r -p "Выберите режим: " mode_choice || return
    [ -n "$mode_choice" ] || return
    case "$mode_choice" in
        1)
            if [ "$running_via_ssh" -eq 1 ]; then
                confirm_dangerous "Переключение на DHCP может изменить IP-адрес и разорвать SSH-сессию. Продолжить?" || return
            fi
            if network_apply_config "$iface" "dhcp" "" "" "" ""; then
                network_show_after_change "$iface"
            fi
            ;;
        2) network_configure_ipv4 ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
    esac
}

# Меняем только шлюз: IPv4, CIDR и DNS берутся из текущей конфигурации,
# чтобы не заставлять вводить заново все параметры сети.
network_configure_gateway() {
    network_select_interface || return
    local iface="$NET_SELECTED_IFACE"
    network_require_backend "$iface" || return 1

    if network_iface_uses_dhcp "$iface"; then
        echo "${colors[r]}Интерфейс $iface получает адрес по DHCP — шлюз тоже приходит от DHCP-сервера.${colors[x]}"
        echo "${colors[y]}Чтобы задать свой шлюз, сначала переключите интерфейс на статический IPv4:${colors[x]}"
        echo "${colors[y]}пункт 3 «DHCP / статический IPv4» → 2. Static.${colors[x]}"
        return 1
    fi

    local addr ip cidr cur_gw cur_dns new_gw
    addr=$(network_get_interface_ipv4 "$iface")
    ip="${addr%%/*}"
    cidr="${addr##*/}"
    if [ -z "$ip" ]; then
        echo "${colors[r]}У $iface нет IPv4-адреса — сначала настройте статический IPv4.${colors[x]}"
        return 1
    fi
    [ -n "$cidr" ] && [ "$cidr" != "$addr" ] || cidr=24
    cur_gw=$(network_get_default_gateway)
    cur_dns=$(network_get_dns)

    echo "${colors[c]}Меняется только шлюз. IPv4 $ip/$cidr и DNS «${cur_dns:-—}» остаются как есть.${colors[x]}"
    if [ -n "$cur_gw" ]; then
        read -r -p "Новый gateway [$cur_gw] (Enter — отмена): " new_gw || return 0
        [ -n "$new_gw" ] || { echo "${colors[c]}Отменено.${colors[x]}"; return 0; }
        new_gw="${new_gw:-$cur_gw}"
    else
        echo "${colors[y]}Сейчас шлюз не задан — без него нет маршрута по умолчанию и внешняя сеть недоступна.${colors[x]}"
        read -r -p "Gateway (Enter — отмена): " new_gw || return 0
        [ -n "$new_gw" ] || { echo "${colors[c]}Отменено.${colors[x]}"; return 0; }
    fi

    if ! validate_ipv4 "$new_gw"; then
        echo "${colors[r]}Некорректный IPv4-gateway.${colors[x]}"
        return 1
    fi
    if [ "$new_gw" = "$ip" ]; then
        echo "${colors[r]}Gateway не может совпадать с IPv4-адресом интерфейса.${colors[x]}"
        return 1
    fi

    echo
    echo "${colors[y]}Будет применено:${colors[x]}"
    echo "  IPv4:    $ip/$cidr (без изменений)"
    echo "  Gateway: ${cur_gw:-—} → $new_gw"
    echo "  DNS:     ${cur_dns:-—} (без изменений)"
    echo
    if [ "$running_via_ssh" -eq 1 ]; then
        echo "${colors[y]}Вы подключены через SSH ($ssh_client_ip). Если трафик к вам идёт через старый${colors[x]}"
        echo "${colors[y]}шлюз, сессия может оборваться.${colors[x]}"
        confirm_dangerous "Применить новый gateway?" || { echo "${colors[c]}Отменено.${colors[x]}"; return 1; }
    else
        confirm "Применить новый gateway?" "n" || return 1
    fi

    if network_apply_config "$iface" "static" "$ip" "$cidr" "$new_gw" "$cur_dns"; then
        network_show_after_change "$iface"
    else
        echo "${colors[r]}Применение конфигурации не выполнено.${colors[x]}"
    fi
}

# --- DNS ---
# DNS меняем только для статического IPv4: на DHCP адрес и DNS выдает
# DHCP-сервер, а "смена DNS" через наш оверрайд молча превращала бы
# DHCP-интерфейс в статический.
network_dns_apply() {
    local dns_list="$1" iface ip cidr gw addr cur_dns d
    network_select_interface || return
    iface="$NET_SELECTED_IFACE"
    if network_iface_uses_dhcp "$iface"; then
        echo "${colors[r]}Интерфейс $iface получает адрес по DHCP — DNS тоже приходят от DHCP-сервера.${colors[x]}"
        echo "${colors[y]}Смена DNS здесь сделала бы интерфейс статическим. Сначала переключите его на${colors[x]}"
        echo "${colors[y]}статику: «DHCP / статический IPv4» → 2. Static, затем повторите настройку DNS.${colors[x]}"
        return 1
    fi
    if [ -z "$dns_list" ]; then
        echo "${colors[r]}ВНИМАНИЕ: список DNS пуст. После применения сервер останется без DNS-серверов.${colors[x]}"
        confirm_dangerous "Продолжить без DNS?" || { echo "${colors[c]}Отменено.${colors[x]}"; return 1; }
    fi
    cur_dns=$(network_get_dns)
    for d in $cur_dns; do
        if [ "$d" = "127.0.0.1" ] || [ "$d" = "127.0.0.53" ]; then
            if [[ " $dns_list " != *" $d "* ]]; then
                echo "${colors[y]}ВНИМАНИЕ: сейчас DNS указывает на локальный резолвер ($d) — это обычно${colors[x]}"
                echo "${colors[y]}означает, что на сервере работает свой кэширующий/рекурсивный DNS${colors[x]}"
                echo "${colors[y]}(unbound/dnsmasq/bind и т.п.), а не забытый дефолт. Новый список его заменит.${colors[x]}"
                confirm_dangerous "Всё равно заменить DNS на «$dns_list»?" || { echo "${colors[c]}Отменено.${colors[x]}"; return 1; }
            fi
            break
        fi
    done
    addr=$(network_get_interface_ipv4 "$iface")
    ip="${addr%%/*}"
    cidr="${addr##*/}"
    [ -n "$ip" ] || { echo "${colors[r]}У $iface нет IPv4-адреса — сначала настройте статический IPv4.${colors[x]}"; return 1; }
    [ -n "$cidr" ] && [ "$cidr" != "$addr" ] || cidr=24
    gw=$(network_get_default_gateway)
    if network_apply_config "$iface" "static" "$ip" "$cidr" "$gw" "$dns_list"; then
        echo "${colors[g]}[OK] DNS обновлён: $dns_list${colors[x]}"
    else
        echo "${colors[r]}[ERROR] Не удалось обновить DNS.${colors[x]}"
    fi
}

network_configure_dns() {
    local c
    while true; do
        echo
        echo "${colors[g]}=== Настройка DNS ===${colors[x]}"
        echo "Текущие DNS: $(network_get_dns)"
        echo "${colors[c]}DNS меняются только для статического IPv4; на DHCP их выдаёт DHCP-сервер.${colors[x]}"
        echo "1. Показать DNS"
        echo "2. Добавить DNS"
        echo "3. Изменить DNS (весь список)"
        echo "4. Удалить DNS"
        echo "5. Восстановить предыдущие настройки"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) network_get_dns ;;
            2)
                local new_dns_ip
                read -r -p "IP DNS-сервера для добавления: " new_dns_ip || continue
                [ -n "$new_dns_ip" ] || continue
                if validate_ipv4 "$new_dns_ip" || validate_ipv6 "$new_dns_ip"; then
                    network_dns_apply "$(echo "$(network_get_dns) $new_dns_ip" | xargs)"
                else
                    echo "${colors[r]}Некорректный адрес.${colors[x]}"
                fi
                ;;
            3)
                local new_dns_list d ok=1 cur_dns_list
                cur_dns_list=$(network_get_dns)
                [ -z "$cur_dns_list" ] && cur_dns_list="1.1.1.1 8.8.8.8"
                read -r -e -i "$cur_dns_list" -p "Новый список DNS через пробел: " new_dns_list || continue
                [ -n "$new_dns_list" ] || continue
                for d in $new_dns_list; do
                    { validate_ipv4 "$d" || validate_ipv6 "$d"; } || ok=0
                done
                if [ "$ok" -eq 1 ]; then
                    network_dns_apply "$new_dns_list"
                else
                    echo "${colors[r]}Список содержит некорректный адрес.${colors[x]}"
                fi
                ;;
            4)
                local del_dns_ip remaining
                read -r -p "IP DNS-сервера для удаления: " del_dns_ip || continue
                [ -n "$del_dns_ip" ] || continue
                remaining=$(network_get_dns | tr ' ' '\n' | grep -vx "$del_dns_ip" | xargs)
                network_dns_apply "$remaining"
                ;;
            5)
                if [ -n "$NET_REVERT_NETPLAN_DIR" ] && [ -d "$NET_REVERT_NETPLAN_DIR" ]; then
                    echo "${colors[y]}Резервная копия текущей сессии: $NET_REVERT_NETPLAN_DIR${colors[x]}"
                    if confirm "Восстановить эту резервную копию?" "n"; then
                        network_netplan_restore_dir "$NET_REVERT_NETPLAN_DIR"
                        netplan apply
                        network_show_after_change "$(network_get_default_interface)"
                    fi
                elif [ -n "$NET_REVERT_BACKUP_FILE" ] && [ -f "$NET_REVERT_BACKUP_FILE" ]; then
                    echo "${colors[y]}Резервная копия текущей сессии: $NET_REVERT_BACKUP_FILE${colors[x]}"
                    if confirm "Восстановить эту резервную копию?" "n"; then
                        restore_file "$NET_REVERT_TARGET_FILE" "$NET_REVERT_BACKUP_FILE"
                        case "$NET_BACKEND" in
                            interfaces)
                                local riface="${NET_REVERT_IFACE:-$(network_get_default_interface)}"
                                ifdown "$riface" 2>/dev/null; ifup "$riface"
                                ;;
                            networkd) systemctl restart systemd-networkd ;;
                        esac
                        network_show_after_change "$(network_get_default_interface)"
                    fi
                else
                    echo "${colors[c]}Нет сохранённой резервной копии в этой сессии.${colors[x]}"
                fi
                ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
    done
}

# --- IPv6 ---
network_netplan_ipv6_write() {
    local iface="$1" mode="$2" ip6="$3" prefix="$4" gw6="$5"
    local file="/etc/netplan/91-setup-sh-${iface}-ipv6.yaml"
    {
        echo "network:"
        echo "  version: 2"
        echo "  ethernets:"
        echo "    ${NET_CONFIG_ID:-$iface}:"
        if [ "$mode" = "auto" ]; then
            echo "      dhcp6: true"
            echo "      accept-ra: true"
        elif [ "$mode" = "disabled" ]; then
            echo "      dhcp6: false"
            echo "      accept-ra: false"
            echo "      link-local: []"
        else
            echo "      dhcp6: false"
            echo "      accept-ra: false"
            echo "      addresses: [${ip6}/${prefix}]"
            if [ -n "$gw6" ]; then
                echo "      routes:"
                echo "        - to: ::/0"
                echo "          via: ${gw6}"
            fi
        fi
    } > "$file"
    chmod 600 "$file"
}


# sysctl.disable_ipv6 без persistence переживает только до перезагрузки, а на
# backend'ах networkmanager/netplan/networkd сама сетевая служба при
# следующем поднятии линка (DHCP-обновление, carrier-flap, systemctl restart)
# возвращает интерфейс к своей политике ipv6 (auto) и заново включает его —
# поэтому голого 'sysctl -w' на Debian 13 недостаточно даже без перезагрузки.
network_disable_ipv6() {
    local iface="$1"
    local sysctl_file="/etc/sysctl.d/71-setup-sh-disable-ipv6-${iface}.conf"
    network_require_backend "$iface" || return 1
    sysctl -w "net.ipv6.conf.${iface}.disable_ipv6=1" >/dev/null
    mkdir -p /etc/sysctl.d
    printf 'net.ipv6.conf.%s.disable_ipv6 = 1\n' "$iface" > "$sysctl_file"
    case "$NET_BACKEND" in
        networkmanager)
            local conn; conn=$(network_nm_get_connection "$iface")
            if [ -n "$conn" ]; then
                nmcli con mod "$conn" ipv6.method disabled
                nmcli con up "$conn" >/dev/null 2>&1
            fi
            ;;
        netplan)
            network_netplan_ipv6_write "$iface" "disabled"
            netplan apply
            ;;
        networkd)
            local netfile; netfile=$(network_networkd_edit_file "$iface") || return 1
            if [ -f "$netfile" ]; then
                sed -i '/^LinkLocalAddressing=\|^IPv6AcceptRA=/d' "$netfile"
                sed -i '/^\[Network\]/a LinkLocalAddressing=ipv4\nIPv6AcceptRA=false' "$netfile"
                systemctl restart systemd-networkd
            fi
            ;;
        interfaces)
            network_interfaces_ipv6_write "$iface" none
            ;;
    esac
}


network_enable_ipv6() {
    local iface="$1"
    local sysctl_file="/etc/sysctl.d/71-setup-sh-disable-ipv6-${iface}.conf"
    network_require_backend "$iface" || return 1
    rm -f "$sysctl_file"
    sysctl -w "net.ipv6.conf.${iface}.disable_ipv6=0" >/dev/null
    case "$NET_BACKEND" in
        networkmanager)
            local conn; conn=$(network_nm_get_connection "$iface")
            if [ -n "$conn" ]; then
                nmcli con mod "$conn" ipv6.method auto
                nmcli con up "$conn" >/dev/null 2>&1
            fi
            ;;
        netplan)
            network_netplan_ipv6_set "$iface" "auto"
            ;;
        networkd)
            local netfile; netfile=$(network_networkd_edit_file "$iface") || return 1
            [ -f "$netfile" ] || { echo "${colors[r]}Файл $netfile не найден.${colors[x]}"; return 1; }
            backup_file "$netfile" >/dev/null
            sed -i '/^LinkLocalAddressing=\|^IPv6AcceptRA=/d' "$netfile"
            sed -i '/^\[Network\]/a LinkLocalAddressing=yes\nIPv6AcceptRA=true' "$netfile"
            systemctl restart systemd-networkd
            ;;
        interfaces)
            # Убираем статическую inet6-стазу: автонастройка и link-local
            # включаются ядром автоматически после disable_ipv6=0.
            network_interfaces_ipv6_write "$iface" none
            ;;
    esac
}


# systemd-networkd: статический IPv6 пишется в тот же .network, что и IPv4 —
# Address=/Gateway= для IPv6 живут в секции [Network]. Раньше здесь только
# удалялись строки автоконфигурации, и адрес/Gateway не записывались вовсе.
network_networkd_ipv6_static_write() {
    local iface="$1" ip6="$2" prefix="$3" gw6="$4" netfile
    netfile=$(network_networkd_edit_file "$iface") || return 1
    [ -f "$netfile" ] || { echo "${colors[r]}Файл $netfile не найден.${colors[x]}"; return 1; }
    backup_file "$netfile" >/dev/null
    # Убрать прошлые IPv6-адреса и IPv6-шлюзы, сохранив IPv4.
    sed -i -E '/^[[:space:]]*Address=[^ ]*:/d; /^[[:space:]]*Gateway=[^ ]*:/d' "$netfile"
    sed -i '/^LinkLocalAddressing=\|^IPv6AcceptRA=/d' "$netfile"
    if grep -q '^DHCP=yes$' "$netfile"; then
        sed -i 's/^DHCP=yes$/DHCP=ipv4/' "$netfile"
    elif grep -q '^DHCP=ipv6$' "$netfile"; then
        sed -i 's/^DHCP=ipv6$/DHCP=no/' "$netfile"
    fi
    if grep -q '^\[Network\]$' "$netfile"; then
        sed -i "/^\[Network\]/a LinkLocalAddressing=ipv4\nIPv6AcceptRA=false\nAddress=${ip6}/${prefix}" "$netfile"
        [ -n "$gw6" ] && sed -i "/^\[Network\]/a Gateway=${gw6}" "$netfile"
    else
        printf '\n[Network]\nLinkLocalAddressing=ipv4\nIPv6AcceptRA=false\nAddress=%s/%s\n' "$ip6" "$prefix" >> "$netfile"
        [ -n "$gw6" ] && printf 'Gateway=%s\n' "$gw6" >> "$netfile"
    fi
    chmod 600 "$netfile"
    if ! systemctl restart systemd-networkd; then
        echo "${colors[r]}Ошибка перезапуска systemd-networkd.${colors[x]}"
        return 1
    fi
}


network_configure_ipv6() {
    network_select_interface || return
    local iface="$NET_SELECTED_IFACE" cur_ip6 c
    cur_ip6=$(network_get_interface_ipv6 "$iface")
    echo "Текущий IPv6: ${cur_ip6:-нет}"
    echo "1. Автоконфигурация (SLAAC/DHCPv6)"
    echo "2. Статический IPv6"
    echo "3. Отключить IPv6 на интерфейсе"
    echo "0. Назад"
    read -r -p "Выбор: " c || return 0
    [ -z "$c" ] && return 0
    case "$c" in
        1)
            network_enable_ipv6 "$iface"
            ;;
        2)
            local new_ip6 new_prefix new_gw6
            read -r -p "IPv6 адрес: " new_ip6 || return
            [ -n "$new_ip6" ] || return
            read -r -p "Префикс (0-128) [64]: " new_prefix || return
            new_prefix="${new_prefix:-64}"
            read -r -p "Gateway IPv6 (Enter — без шлюза): " new_gw6 || new_gw6=""
            if [ -n "$new_gw6" ] && ! validate_ipv6 "$new_gw6"; then
                echo "${colors[r]}Некорректный IPv6-gateway.${colors[x]}"
                return
            fi
            if ! validate_ipv6 "$new_ip6"; then
                echo "${colors[r]}Некорректный IPv6.${colors[x]}"
                return
            fi
            if ! validate_cidr_prefix "$new_prefix" 128; then
                echo "${colors[r]}Некорректный префикс.${colors[x]}"
                return
            fi
            if [ "$running_via_ssh" -eq 1 ]; then
                confirm_dangerous "Изменение IPv6 может повлиять на доступ. Продолжить?" || return
            fi
            network_require_backend "$iface" || return 1
            rm -f "/etc/sysctl.d/71-setup-sh-disable-ipv6-${iface}.conf"
            sysctl -w "net.ipv6.conf.${iface}.disable_ipv6=0" >/dev/null
            case "$NET_BACKEND" in
                networkmanager)
                    local conn; conn=$(network_nm_get_connection "$iface")
                    if [ -n "$conn" ]; then
                        nmcli con mod "$conn" ipv6.method manual ipv6.addresses "${new_ip6}/${new_prefix}"
                        if [ -n "$new_gw6" ]; then
                            nmcli con mod "$conn" ipv6.gateway "$new_gw6"
                        else
                            nmcli con mod "$conn" ipv6.gateway ""
                        fi
                        nmcli con up "$conn" >/dev/null 2>&1
                    fi
                    ;;
                netplan)
                    network_netplan_ipv6_set "$iface" "static" "$new_ip6" "$new_prefix" "$new_gw6" || return 1
                    ;;
                networkd)
                    network_networkd_ipv6_static_write "$iface" "$new_ip6" "$new_prefix" "$new_gw6"
                    ;;
                interfaces)
                    network_interfaces_ipv6_write "$iface" static "$new_ip6" "$new_prefix" "$new_gw6" || return 1
                    # Применяем сразу, не перезапуская IPv4/SSH: адрес и маршрут
                    # добавляются в ядро, а при загрузке их поднимет ifupdown.
                    ip -6 addr replace "${new_ip6}/${new_prefix}" dev "$iface" || \
                        echo "${colors[r]}Не удалось добавить IPv6-адрес сейчас (после перезагрузки применится конфигурация).${colors[x]}"
                    if [ -n "$new_gw6" ]; then
                        ip -6 route replace default via "$new_gw6" dev "$iface" || \
                            echo "${colors[r]}Не удалось добавить IPv6-маршрут по умолчанию (проверьте шлюз).${colors[x]}"
                    fi
                    ;;
                *) echo "${colors[c]}Автоматическая настройка IPv6 для этого backend не реализована. При необходимости используйте 'ip -6 addr add' вручную.${colors[x]}" ;;
            esac
            ;;
        3)
            if confirm_dangerous "Отключить IPv6 на $iface?"; then
                network_disable_ipv6 "$iface"
                network_check_dns_health
            fi
            ;;
        0) return ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
    esac
}

# --- Маршрутизация ---
network_route_add() {
    local dest gw iface metric cmd
    read -r -p "Destination (напр. 10.10.0.0/24 или default): " dest || return
    [ -n "$dest" ] || return
    read -r -p "Gateway (можно пусто): " gw || return
    network_select_interface || return
    iface="$NET_SELECTED_IFACE"
    read -r -p "Metric (можно пусто): " metric || metric=""

    if [ "$dest" != "default" ] && ! validate_cidr "$dest"; then
        echo "${colors[r]}Некорректный destination.${colors[x]}"
        return
    fi
    if [ -n "$gw" ] && ! validate_ipv4 "$gw" && ! validate_ipv6 "$gw"; then
        echo "${colors[r]}Некорректный gateway.${colors[x]}"
        return
    fi

    cmd=(ip route add "$dest")
    [ -n "$gw" ] && cmd+=(via "$gw")
    [ -n "$iface" ] && cmd+=(dev "$iface")
    [ -n "$metric" ] && cmd+=(metric "$metric")

    echo "${colors[y]}Будет выполнено: ${cmd[*]}${colors[x]}"
    confirm "Добавить маршрут?" "y" || return
    if "${cmd[@]}"; then
        echo "${colors[g]}[OK] Маршрут добавлен.${colors[x]}"
        echo "${colors[c]}Маршрут действует до перезагрузки (runtime).${colors[x]}"
    else
        echo "${colors[r]}[ERROR] Не удалось добавить маршрут.${colors[x]}"
    fi
}

network_route_delete() {
    local num target line i=1
    local list=()
    # Маршруты ядра (подключённая подсеть, proto kernel) не относятся к
    # добавленным вручную — не показываем их и не даём случайно удалить.
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            *"proto kernel"*) continue ;;
        esac
        list+=("$line")
        printf '%2d) %s\n' "$i" "$line"
        i=$((i + 1))
    done < <(ip route show)
    if [ "${#list[@]}" -eq 0 ]; then
        echo "${colors[c]}Статических маршрутов для удаления нет (маршруты ядра не показываются).${colors[x]}"
        return
    fi
    read -r -p "Номер маршрута для удаления (Enter — отмена): " num || return
    [ -n "$num" ] || return
    if [[ ! "$num" =~ ^[0-9]+$ ]] || [ "$num" -lt 1 ] || [ "$num" -gt "${#list[@]}" ]; then
        echo "${colors[r]}Маршрут не найден.${colors[x]}"
        return
    fi
    target="${list[$((num - 1))]}"
    echo "Будет удалён: $target"
    case "$target" in
        default*)
            echo "${colors[r]}ВНИМАНИЕ: это маршрут по умолчанию — после удаления пропадёт внешняя сеть.${colors[x]}"
            confirm_dangerous "Удалить маршрут по умолчанию?" || return
            ;;
        *) confirm_dangerous "Удалить этот маршрут?" || return ;;
    esac
    # shellcheck disable=SC2086
    if ip route del $target; then
        echo "${colors[g]}[OK] Маршрут удалён.${colors[x]}"
    else
        echo "${colors[r]}[ERROR] Не удалось удалить маршрут.${colors[x]}"
    fi
}

network_routes_menu() {
    local c
    while true; do
        echo
        echo "${colors[g]}=== Маршрутизация ===${colors[x]}"
        ip route show
        echo
        echo "1. Показать маршруты"
        echo "2. Добавить статический маршрут"
        echo "3. Удалить статический маршрут"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ip route show ;;
            2) network_route_add ;;
            3) network_route_delete ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

# --- MTU ---
network_change_mtu() {
    network_select_interface || return
    local iface="$NET_SELECTED_IFACE" cur_mtu new_mtu
    cur_mtu=$(cat "/sys/class/net/$iface/mtu" 2>/dev/null)
    read -r -p "Новый MTU для $iface [$cur_mtu] (Enter — отмена): " new_mtu || return
    [ -n "$new_mtu" ] || return
    new_mtu="${new_mtu:-$cur_mtu}"
    if [[ ! "$new_mtu" =~ ^[0-9]+$ ]] || [ "$new_mtu" -lt 68 ] || [ "$new_mtu" -gt 9000 ]; then
        echo "${colors[r]}Некорректное значение MTU (68-9000).${colors[x]}"
        return
    fi
    network_require_backend "$iface" || return 1
    if ip link set dev "$iface" mtu "$new_mtu"; then
        echo "${colors[g]}[OK] MTU изменён на $new_mtu.${colors[x]}"
    else
        echo "${colors[r]}[ERROR] Не удалось изменить MTU.${colors[x]}"
        return
    fi
    case "$NET_BACKEND" in
        netplan)
            local file="/etc/netplan/92-setup-sh-${iface}-mtu.yaml"
            {
                echo "network:"
                echo "  version: 2"
                echo "  ethernets:"
                echo "    ${NET_CONFIG_ID:-$iface}:"
                echo "      mtu: ${new_mtu}"
            } > "$file"
            chmod 600 "$file"
            netplan apply
            ;;
        networkmanager)
            local conn; conn=$(network_nm_get_connection "$iface")
            [ -n "$conn" ] && nmcli con mod "$conn" 802-3-ethernet.mtu "$new_mtu"
            ;;
        networkd)
            local nf; nf=$(network_networkd_edit_file "$iface") || return 1
            if [ -f "$nf" ]; then
                backup_file "$nf" >/dev/null
                if grep -q '^\[Link\]' "$nf"; then
                    if grep -q '^MTUBytes=' "$nf"; then
                        sed -i "s/^MTUBytes=.*/MTUBytes=$new_mtu/" "$nf"
                    else
                        sed -i "/^\[Link\]/a MTUBytes=$new_mtu" "$nf"
                    fi
                else
                    printf '\n[Link]\nMTUBytes=%s\n' "$new_mtu" >> "$nf"
                fi
                systemctl restart systemd-networkd
                echo "${colors[g]}MTU сохранён в $nf${colors[x]}"
            fi
            ;;
        interfaces)
            local file="${NET_BACKEND_FILE:-/etc/network/interfaces}" tmp
            if [ -f "$file" ]; then
                backup_file "$file" >/dev/null
                tmp=$(mktemp)
                awk -v iface="$iface" -v mtu="$new_mtu" '
                    $1 == "iface" { in_if = ($2 == iface && $3 == "inet") }
                    $1 == "auto" || $1 == "allow-hotplug" || $1 == "source" || $1 == "source-directory" || $1 == "mapping" { in_if = 0 }
                    in_if && $1 == "mtu" { next }
                    { print }
                    in_if && $1 == "iface" { print "    mtu " mtu }
                ' "$file" > "$tmp" && cat "$tmp" > "$file"
                rm -f "$tmp"
                echo "${colors[g]}MTU сохранён в $file (строка mtu)${colors[x]}"
            fi
            ;;
        *) echo "${colors[c]}Значение применено только на время работы (runtime). Для постоянства отредактируйте конфигурацию backend вручную.${colors[x]}" ;;
    esac
}

# --- MAC-адрес ---
network_random_mac() {
    printf '02:%02x:%02x:%02x:%02x:%02x\n' \
        "$((RANDOM % 256))" "$((RANDOM % 256))" "$((RANDOM % 256))" "$((RANDOM % 256))" "$((RANDOM % 256))"
}

network_change_mac() {
    network_select_interface || return
    local iface="$NET_SELECTED_IFACE" cur_mac new_mac mode
    cur_mac=$(cat "/sys/class/net/$iface/address" 2>/dev/null)
    echo "Текущий MAC-адрес $iface: $cur_mac"
    echo "1. Задать конкретный MAC-адрес"
    echo "2. Сгенерировать случайный MAC"
    echo "0. Назад"
    read -r -p "Выбор: " mode || return 0
    [ -z "$mode" ] && return 0
    case "$mode" in
        1) read -r -p "Новый MAC-адрес (XX:XX:XX:XX:XX:XX): " new_mac || return ;;
        2)
            new_mac=$(network_random_mac)
            echo "Сгенерирован: $new_mac"
            ;;
        0) return ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}"; return ;;
    esac

    if ! [[ "$new_mac" =~ ^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}$ ]]; then
        echo "${colors[r]}Некорректный формат MAC-адреса.${colors[x]}"
        return 1
    fi

    if [ "$running_via_ssh" -eq 1 ] && [ "$iface" = "$(network_get_default_interface)" ]; then
        echo "${colors[r]}ВНИМАНИЕ: это интерфейс, через который может проходить текущая SSH-сессия. Смена MAC кратковременно отключит интерфейс.${colors[x]}"
        show_ssh_state
    fi
    confirm_dangerous "Сменить MAC-адрес $iface на $new_mac?" || return

    network_require_backend "$iface" || return 1
    if ip link set dev "$iface" down && ip link set dev "$iface" address "$new_mac" && ip link set dev "$iface" up; then
        echo "${colors[g]}[OK] MAC-адрес изменён (runtime): $new_mac${colors[x]}"
    else
        echo "${colors[r]}[ERROR] Не удалось изменить MAC-адрес.${colors[x]}"
        ip link set dev "$iface" up 2>/dev/null
        return 1
    fi

    case "$NET_BACKEND" in
        netplan)
            local file="/etc/netplan/93-setup-sh-${iface}-mac.yaml"
            {
                echo "network:"
                echo "  version: 2"
                echo "  ethernets:"
                echo "    ${NET_CONFIG_ID:-$iface}:"
                echo "      macaddress: ${new_mac}"
            } > "$file"
            chmod 600 "$file"
            netplan apply
            ;;
        networkmanager)
            local conn; conn=$(network_nm_get_connection "$iface")
            [ -n "$conn" ] && nmcli con mod "$conn" 802-3-ethernet.cloned-mac-address "$new_mac"
            ;;
        networkd)
            local link_file="/etc/systemd/network/10-${iface}.link"
            {
                echo "[Match]"
                echo "OriginalName=${iface}"
                echo
                echo "[Link]"
                echo "MACAddress=${new_mac}"
            } > "$link_file"
            echo "${colors[y]}Файл $link_file создан. Правило udev применится при следующей загрузке/пересоздании интерфейса.${colors[x]}"
            ;;
        interfaces)
            local file="${NET_BACKEND_FILE:-/etc/network/interfaces}" tmp
            if grep -qE "^iface[[:space:]]+${iface}[[:space:]]+inet[[:space:]]" "$file" 2>/dev/null; then
                backup_file "$file" >/dev/null
                tmp=$(mktemp)
                awk -v iface="$iface" -v mac="$new_mac" '
                    $1 == "iface" { in_if = ($2 == iface && $3 == "inet") }
                    $1 == "auto" || $1 == "allow-hotplug" || $1 == "source" || $1 == "source-directory" || $1 == "mapping" { in_if = 0 }
                    in_if && $1 == "hwaddress" { next }
                    { print }
                    in_if && $1 == "iface" { print "    hwaddress ether " mac }
                ' "$file" > "$tmp" && cat "$tmp" > "$file"
                rm -f "$tmp"
                echo "${colors[y]}Добавлена строка 'hwaddress ether' в $file.${colors[x]}"
            else
                echo "${colors[c]}Секция iface для $iface не найдена в $file — MAC изменён только на время работы (runtime).${colors[x]}"
            fi
            ;;
        *) echo "${colors[c]}MAC изменён только на время работы (runtime). Для постоянства настройте backend вручную.${colors[x]}" ;;
    esac
}

# --- DHCP client-id (реальный MAC вместо DUID) ---
# Cloud-init образы Proxmox (и вообще системы с рендерером systemd-networkd/
# NetworkManager) по умолчанию шлют DHCP-серверу client-id вида DUID-LLT —
# длинную hex-строку (IAID + тип + hwtype + время + MAC), а не сам MAC. В
# таблице аренд роутера это выглядит примерно как
# "1199683500010001323e9c01bc2411996835" вместо "bc:24:11:99:68:35" (сам MAC
# в этой строке есть — это её последние 6 байт). Классический ifupdown+dhclient
# так не делает и сразу шлёт MAC. Эта функция принудительно переключает
# client-id на обычный MAC для любого backend'а.
network_iface_uses_dhcp() {
    # Адрес, полученный по DHCP, ip addr всегда помечает флагом "dynamic" —
    # это верно для любого backend'а и не требует разбора конфигов.
    ip -4 -o addr show dev "$1" 2>/dev/null | grep -q ' dynamic '
}

network_fix_dhcp_clientid() {
    network_select_interface || return
    local iface="$NET_SELECTED_IFACE"

    if ! network_iface_uses_dhcp "$iface"; then
        echo "${colors[y]}Интерфейс $iface сейчас настроен статически — DHCP-запросы вообще не${colors[x]}"
        echo "${colors[y]}отправляются, поэтому client-id (ни длинный DUID, ни обычный MAC)${colors[x]}"
        echo "${colors[y]}роутеру сейчас не передаётся. Если нужно нормализовать client-id —${colors[x]}"
        echo "${colors[y]}сначала верните DHCP (пункт 3), примените, и уже потом снова статику.${colors[x]}"
        confirm "Всё равно записать настройку (пригодится при следующем включении DHCP)?" "n" || return 0
    else
        echo "На cloud-init/Proxmox-образах DHCP client-id по умолчанию — это DUID"
        echo "(длинная hex-строка), а не MAC-адрес интерфейса. Роутер/DHCP-сервер"
        echo "видит именно client-id, а не аппаратный MAC."
        confirm_dangerous "Настроить $iface на отправку обычного MAC как DHCP client-id?" || return
    fi

    network_require_backend "$iface" || return 1
    case "$NET_BACKEND" in
        netplan)
            local file="/etc/netplan/92-setup-sh-${iface}-dhcp-id.yaml"
            {
                echo "network:"
                echo "  version: 2"
                echo "  ethernets:"
                echo "    ${NET_CONFIG_ID:-$iface}:"
                echo "      dhcp-identifier: mac"
            } > "$file"
            chmod 600 "$file"
            if netplan apply; then
                echo "${colors[g]}[OK] dhcp-identifier: mac прописан для $iface (netplan).${colors[x]}"
            else
                echo "${colors[r]}[ERROR] netplan apply завершился с ошибкой.${colors[x]}"
                return 1
            fi
            ;;
        networkmanager)
            local conn; conn=$(network_nm_get_connection "$iface")
            if [ -z "$conn" ]; then
                echo "${colors[r]}Активное подключение NetworkManager для $iface не найдено.${colors[x]}"
                return 1
            fi
            nmcli con mod "$conn" ipv4.dhcp-client-id mac
            nmcli con up "$conn" >/dev/null 2>&1
            echo "${colors[g]}[OK] ipv4.dhcp-client-id=mac установлен для подключения $conn.${colors[x]}"
            ;;
        networkd)
            local file; file=$(network_networkd_edit_file "$iface") || return 1
            if [ ! -f "$file" ]; then
                echo "${colors[r]}Файл $file не найден — сначала настройте интерфейс через IPv4/DHCP в этом скрипте.${colors[x]}"
                return 1
            fi
            backup_file "$file" >/dev/null
            if grep -q "^\[DHCPv4\]" "$file"; then
                if grep -q "^ClientIdentifier=" "$file"; then
                    sed -i "s/^ClientIdentifier=.*/ClientIdentifier=mac/" "$file"
                else
                    sed -i "/^\[DHCPv4\]/a ClientIdentifier=mac" "$file"
                fi
            else
                printf '\n[DHCPv4]\nClientIdentifier=mac\n' >> "$file"
            fi
            systemctl restart systemd-networkd
            networkctl reconfigure "$iface" 2>/dev/null
            echo "${colors[g]}[OK] ClientIdentifier=mac прописан в $file.${colors[x]}"
            ;;
        interfaces)
            local file="/etc/dhcp/dhclient.conf"
            if [ ! -f "$file" ]; then
                # На статике isc-dhcp-client вполне может быть не установлен —
                # ставим, чтобы настройка сработала при следующем включении DHCP.
                install_package isc-dhcp-client || { echo "${colors[r]}Не удалось установить isc-dhcp-client.${colors[x]}"; return 1; }
                if [ ! -f "$file" ]; then
                    echo "${colors[r]}Файл $file всё ещё не найден после установки пакета.${colors[x]}"
                    return 1
                fi
            fi
            backup_file "$file" >/dev/null
            if grep -q "^[[:space:]]*send dhcp-client-identifier" "$file"; then
                sed -i "s/^[[:space:]]*send dhcp-client-identifier.*/send dhcp-client-identifier = hardware;/" "$file"
            else
                echo "send dhcp-client-identifier = hardware;" >> "$file"
            fi
            ifdown "$iface" 2>/dev/null; ifup "$iface"
            echo "${colors[g]}[OK] dhclient настроен отправлять аппаратный MAC как client-id.${colors[x]}"
            ;;
        *) echo "${colors[c]}Backend не определён — настройте DHCP client-id вручную.${colors[x]}" ;;
    esac
}

