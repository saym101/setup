# --- Подтверждение с автоматическим откатом (для операций через SSH) ---
# Если SSH-сессия оборвётся, скрипт получит SIGHUP и не успеет вернуть
# конфигурацию. Поэтому откат запускается отдельным процессом (setsid —
# переживает SIGHUP), который через 120 секунд проверит маркер подтверждения
# и при его отсутствии выполнит откат сам.
NET_ROLLBACK_DIR="${NET_ROLLBACK_DIR:-/run}"
NET_ROLLBACK_MARKER="$NET_ROLLBACK_DIR/setup-sh-netrollback-ok"

network_schedule_rollback() {
    local revert_func="$1" script="$NET_ROLLBACK_DIR/setup-sh-netrollback-$$.sh"
    rm -f "$NET_ROLLBACK_MARKER"
    {
        echo '#!/bin/bash'
        # Ждём столько же, сколько интерактивное подтверждение.
        echo 'sleep 120'
        printf '[ ! -f %q ] || exit 0\n' "$NET_ROLLBACK_MARKER"
        echo 'exec >>/var/log/setup-sh-net-rollback.log 2>&1'
        printf 'echo "[$(date "+%%F %%T")] avtomaticheskiy otkat: %s"\n' "$revert_func"
        declare -f "$revert_func"
        printf 'NET_REVERT_NM_CONN=%q\n' "$NET_REVERT_NM_CONN"
        printf 'NET_REVERT_NM_METHOD=%q\n' "$NET_REVERT_NM_METHOD"
        printf 'NET_REVERT_NM_ADDR=%q\n' "$NET_REVERT_NM_ADDR"
        printf 'NET_REVERT_NM_GW=%q\n' "$NET_REVERT_NM_GW"
        printf 'NET_REVERT_NM_DNS=%q\n' "$NET_REVERT_NM_DNS"
        printf 'NET_REVERT_BACKUP_FILE=%q\n' "$NET_REVERT_BACKUP_FILE"
        printf 'NET_REVERT_TARGET_FILE=%q\n' "$NET_REVERT_TARGET_FILE"
        printf 'NET_REVERT_IFACE=%q\n' "$NET_REVERT_IFACE"
        printf '%s\n' "$revert_func"
        printf 'rm -f %q\n' "$script"
    } > "$script" || return 1
    chmod 700 "$script"
    if command_exists setsid; then
        setsid "$script" </dev/null >/dev/null 2>&1 &
    else
        nohup "$script" </dev/null >/dev/null 2>&1 &
    fi
    echo "${colors[y]}Страховка включена: если связь оборвётся, через 120с конфигурация откатится сама.${colors[x]}"
}

network_cancel_rollback() {
    touch "$NET_ROLLBACK_MARKER" 2>/dev/null || true
    rm -f "$NET_ROLLBACK_DIR"/setup-sh-netrollback-*.sh 2>/dev/null || true
}

network_confirm_or_rollback() {
    local revert_func="$1" _confirm_input
    echo
    echo "${colors[y]}Изменения применены.${colors[x]}"
    echo "${colors[y]}Если соединение работает — нажмите Enter в течение 120 секунд, чтобы подтвердить.${colors[x]}"
    echo "${colors[y]}Если ничего не нажать (или связь оборвётся), будет выполнен откат.${colors[x]}"
    network_schedule_rollback "$revert_func"
    if read -r -t 120 -p "Подтвердить [Enter]: " _confirm_input; then
        network_cancel_rollback
        echo "${colors[g]}Изменения подтверждены.${colors[x]}"
        return 0
    else
        echo
        echo "${colors[r]}Тайм-аут истёк. Выполняется откат...${colors[x]}"
        network_cancel_rollback
        "$revert_func"
        return 1
    fi
}

# --- netplan ---
# Netplan объединяет значения из ВСЕХ yaml-файлов для одного интерфейса, а не
# перекрывает их последним по алфавиту файлом — ни одиночные ключи (gateway4),
# ни списки (nameservers.addresses). Облачный образ (cloud-init) прописывает
# в своём 50-cloud-init.yaml и устаревший gateway4, и свой список DNS; наш
# оверрайд добавляет современный "routes: default" и свой список DNS — в
# итоге netplan либо падает с "Conflicting default route declarations", либо
# молча склеивает оба списка DNS (старые серверы никогда не исчезают).
# Нейтрализуем (комментируем) указанный ключ для этого интерфейса в ЧУЖИХ
# netplan-файлах — свои собственные 9N-setup-sh-*.yaml не трогаем — так,
# чтобы единственным источником для этого ключа оставался наш оверрайд.
# Работает и с однострочными ключами (gateway4), и с вложенными блоками
# (nameservers: со своими addresses:/search: на следующих строках).
network_netplan_strip_foreign_key() {
    local iface="$1" key="$2" f tmp
    for f in /etc/netplan/*.yaml; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in
            9[0-9]-setup-sh-*) continue ;;
        esac
        grep -qE "^[[:space:]]*${iface}:[[:space:]]*$" "$f" || continue
        grep -qE "^[[:space:]]*${key}:" "$f" || continue
        backup_file "$f" >/dev/null
        tmp=$(mktemp)
        awk -v iface="${iface}:" -v key="${key}:" '
            BEGIN { in_iface = 0; iface_indent = -1; in_key = 0; key_indent = -1 }
            {
                line = $0
                n = match(line, /[^ \t]/)
                indent = (n > 0) ? n - 1 : -1
                key_line = line
                sub(/^[ \t]*/, "", key_line)

                if (key_line == iface) {
                    in_iface = 1; iface_indent = indent; in_key = 0
                    print line
                    next
                }
                if (in_iface && key_line != "" && indent <= iface_indent) {
                    in_iface = 0; in_key = 0
                }
                if (in_iface && in_key && key_line != "" && indent <= key_indent) {
                    in_key = 0
                }
                if (in_iface && !in_key && index(key_line, key) == 1) {
                    in_key = 1
                    key_indent = indent
                    prefix = substr(line, 1, indent)
                    print prefix "# " key_line " — отключено setup.sh (конфликт с оверрайдом 9N-setup-sh-*.yaml)"
                    next
                }
                if (in_key) {
                    print "#" line
                    next
                }
                print line
            }
        ' "$f" > "$tmp" && mv "$tmp" "$f" && chmod 600 "$f"
        echo "${colors[y]}В $f отключён «$key» для $iface (конфликтовал с нашим оверрайдом).${colors[x]}"
    done
}

network_netplan_write_override() {
    local iface="$1" mode="$2" ip="$3" cidr="$4" gw="$5" dns="$6"
    local file="/etc/netplan/90-setup-sh-${iface}.yaml"
    local renderer="${NET_RENDERER:-networkd}"
    {
        echo "network:"
        echo "  version: 2"
        echo "  ethernets:"
        echo "    ${NET_CONFIG_ID:-$iface}:"
        echo "      renderer: $renderer"
        if [ "$mode" = "dhcp" ]; then
            echo "      dhcp4: true"
        else
            echo "      dhcp4: false"
            echo "      addresses: [${ip}/${cidr}]"
            if [ -n "$gw" ]; then
                echo "      routes:"
                echo "        - to: default"
                echo "          via: ${gw}"
            fi
            if [ -n "$dns" ]; then
                echo "      nameservers:"
                echo "        addresses: [${dns// /, }]"
            fi
        fi
    } > "$file"
    chmod 600 "$file"
    echo "$file"
}


# Откат всех yaml-файлов netplan к копии, снятой перед изменением.
# Нужен, потому что strip_foreign_key правит чужие файлы на месте: при ошибке
# netplan generate/try одного удаления нашего оверрайда недостаточно.
network_netplan_restore_dir() {
    local backup_dir="$1" target_dir="${2:-/etc/netplan}" f base
    for f in "$backup_dir"/*.yaml; do
        [ -f "$f" ] || continue
        cp -p "$f" "$target_dir/${f##*/}" || return 1
    done
    for f in "$target_dir"/*.yaml; do
        [ -f "$f" ] || continue
        base="${f##*/}"
        [ -f "$backup_dir/$base" ] && continue
        case "$base" in
            9[0-9]-setup-sh-*) rm -f "$f" ;;
        esac
    done
    return 0
}


# netplan try возвращает 0 и при принятии, и при откате, а при stdin не-терминале
# (EOF) мгновенно откатывает применённую конфигурацию, оставляя YAML изменённым.
# Поэтому try запускаем только в интерактивном терминале и судим по выводу
# ("Configuration accepted"), иначе применяем через netplan apply и проверяем
# фактическое состояние.
network_netplan_try_apply() {
    local out
    if [ -t 0 ]; then
        out=$(mktemp)
        netplan try --timeout 120 2>&1 | tee "$out"
        if grep -q "Configuration accepted" "$out"; then
            rm -f "$out"
            return 0
        fi
        rm -f "$out"
        return 1
    fi
    netplan apply
}

network_netplan_active_matches() {
    local iface="$1" mode="$2" ip="$3" cidr="$4" gw="$5"
    [ "$mode" = "dhcp" ] && return 0
    [ "$(network_get_interface_ipv4 "$iface")" = "${ip}/${cidr}" ] || return 1
    if [ -n "$gw" ] && [ "$(network_get_default_gateway)" != "$gw" ]; then
        return 1
    fi
    return 0
}

# Записать IPv6-оверрайд netplan и применить его с откатом при отклонении.
network_netplan_ipv6_set() {
    local iface="$1" mode="$2" ip6="$3" prefix="$4" gw6="$5"
    local file="/etc/netplan/91-setup-sh-${iface}-ipv6.yaml" old="" rc=0
    if [ -f "$file" ]; then
        old=$(mktemp)
        cp -p "$file" "$old" || old=""
    fi
    network_netplan_ipv6_write "$iface" "$mode" "$ip6" "$prefix" "$gw6"
    if ! netplan generate; then
        echo "${colors[r]}Ошибка в конфигурации netplan (IPv6).${colors[x]}"
        rc=1
    elif [ -t 0 ]; then
        echo "${colors[y]}Применяем через 'netplan try' (автоматический откат через 120с, если не подтвердить Enter)...${colors[x]}"
        if network_netplan_try_apply; then
            rc=0
        else
            echo "${colors[r]}Изменения IPv6 отклонены или произошёл откат.${colors[x]}"
            rc=1
        fi
    elif network_netplan_try_apply; then
        rc=0
    else
        echo "${colors[r]}Не удалось применить IPv6-конфигурацию (netplan apply).${colors[x]}"
        rc=1
    fi
    if [ "$rc" -eq 0 ] && [ "$mode" = "static" ] && \
        ! ip -6 -o addr show dev "$iface" 2>/dev/null | grep -qF "${ip6}/"; then
        echo "${colors[r]}IPv6-адрес ${ip6}/${prefix} не появился на $iface.${colors[x]}"
        rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        if [ -n "$old" ] && [ -f "$old" ]; then
            cp -p "$old" "$file"
        else
            rm -f "$file"
        fi
        netplan apply >/dev/null 2>&1 || true
    fi
    [ -n "$old" ] && rm -f "$old"
    return "$rc"
}

network_apply_netplan() {
    local iface="$1" mode="$2" ip="$3" cidr="$4" gw="$5" dns="$6"
    local backup_dir file errfile yaml
    backup_dir="$BACKUP_DIR/netplan_$(date +%Y%m%d_%H%M%S)"
    local bn=1
    while [ -e "$backup_dir" ]; do
        backup_dir="$BACKUP_DIR/netplan_$(date +%Y%m%d_%H%M%S)_${bn}"
        bn=$((bn + 1))
    done
    mkdir -p "$backup_dir"
    cp -p /etc/netplan/*.yaml "$backup_dir/" 2>/dev/null || true
    NET_REVERT_NETPLAN_DIR="$backup_dir"
    prune_backup_dirs "$BACKUP_DIR" "netplan_*"
    # cloud-init при следующей загрузке перегенерирует 50-cloud-init.yaml и
    # вернёт старую сеть. Отключаем управление сетью cloud-init, если он есть.
    if [ -d /etc/cloud/cloud.cfg.d ] && [ -f /etc/cloud/cloud.cfg ]; then
        local ci_cfg="/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg"
        if [ ! -f "$ci_cfg" ]; then
            printf 'network: {config: disabled}\n' > "$ci_cfg" && chmod 600 "$ci_cfg" &&
                echo "${colors[y]}cloud-init: управление сетью отключено ($ci_cfg).${colors[x]}"
        fi
    fi
    # Netplan читает все YAML, включая файлы установщика и cloud-init.
    for yaml in /etc/netplan/*.yaml; do
        [ -f "$yaml" ] || continue
        if ! chmod 600 "$yaml"; then
            echo "${colors[r]}Не удалось ограничить права $yaml.${colors[x]}"
            return 1
        fi
    done
    if [ "$mode" != "dhcp" ]; then
        [ -n "$gw" ]  && network_netplan_strip_foreign_key "${NET_CONFIG_ID:-$iface}" "gateway4"
        [ -n "$dns" ] && network_netplan_strip_foreign_key "${NET_CONFIG_ID:-$iface}" "nameservers"
    fi
    file=$(network_netplan_write_override "$iface" "$mode" "$ip" "$cidr" "$gw" "$dns")
    errfile=$(mktemp)
    trap 'rm -f "$errfile"' RETURN
    if ! netplan generate 2>"$errfile"; then
        echo "${colors[r]}Ошибка в конфигурации netplan:${colors[x]}"
        cat "$errfile"
        # Возвращаем ВСЕ yaml, включая чужие: strip выше уже закомментировал
        # gateway4/nameservers, и без отката маршрут мог бы пропасть.
        network_netplan_restore_dir "$backup_dir"
        netplan apply >/dev/null 2>&1 || true
        return 1
    fi
    echo "${colors[y]}Backup сохранён в: $backup_dir${colors[x]}"
    if [ -t 0 ]; then
        echo "${colors[y]}Применяем через 'netplan try' (автоматический откат через 120с, если не подтвердить Enter)...${colors[x]}"
    else
        echo "${colors[y]}Применяем через 'netplan apply'...${colors[x]}"
    fi
    if network_netplan_try_apply && network_netplan_active_matches "$iface" "$mode" "$ip" "$cidr" "$gw"; then
        echo "${colors[g]}Конфигурация применена и подтверждена.${colors[x]}"
        echo "${colors[c]}Файл: $file; бэкап: $backup_dir${colors[x]}"
        return 0
    else
        echo "${colors[r]}Изменения отклонены, откатились или не применились.${colors[x]}"
        network_netplan_restore_dir "$backup_dir"
        netplan apply >/dev/null 2>&1 || true
        return 1
    fi
}


# --- NetworkManager ---
network_nm_get_connection() {
    nmcli -g GENERAL.CON-UUID device show "$1" 2>/dev/null
}

network_revert_nm() {
    nmcli con mod "$NET_REVERT_NM_CONN" ipv4.method "$NET_REVERT_NM_METHOD" ipv4.addresses "$NET_REVERT_NM_ADDR" ipv4.gateway "$NET_REVERT_NM_GW" ipv4.dns "$NET_REVERT_NM_DNS"
    nmcli con up "$NET_REVERT_NM_CONN" >/dev/null 2>&1
}

network_apply_nm() {
    local iface="$1" mode="$2" ip="$3" cidr="$4" gw="$5" dns="$6" conn
    conn=$(network_nm_get_connection "$iface")
    if [ -z "$conn" ]; then
        echo "${colors[r]}Активное подключение NetworkManager для $iface не найдено.${colors[x]}"
        return 1
    fi
    NET_REVERT_NM_CONN="$conn"
    NET_REVERT_NM_METHOD=$(nmcli -g ipv4.method con show "$conn")
    NET_REVERT_NM_ADDR=$(nmcli -g ipv4.addresses con show "$conn")
    NET_REVERT_NM_GW=$(nmcli -g ipv4.gateway con show "$conn")
    NET_REVERT_NM_DNS=$(nmcli -g ipv4.dns con show "$conn")

    if [ "$mode" = "dhcp" ]; then
        nmcli con mod "$conn" ipv4.method auto ipv4.addresses "" ipv4.gateway "" ipv4.dns ""
    else
        nmcli con mod "$conn" ipv4.method manual ipv4.addresses "${ip}/${cidr}" ipv4.gateway "$gw" ipv4.dns "$dns"
    fi
    if ! nmcli con up "$conn" >/dev/null 2>&1; then
        echo "${colors[r]}Ошибка применения настроек NetworkManager.${colors[x]}"
        network_revert_nm
        return 1
    fi
    if [ "$running_via_ssh" -eq 1 ]; then
        network_confirm_or_rollback network_revert_nm
    fi
}

# --- systemd-networkd ---
network_revert_networkd() {
    if [ -n "$NET_REVERT_BACKUP_FILE" ] && [ -f "$NET_REVERT_BACKUP_FILE" ]; then
        cp -p "$NET_REVERT_BACKUP_FILE" "$NET_REVERT_TARGET_FILE"
    else
        rm -f "$NET_REVERT_TARGET_FILE"
    fi
    systemctl restart systemd-networkd
}

network_apply_networkd() {
    local iface="$1" mode="$2" ip="$3" cidr="$4" gw="$5" dns="$6" d
    local file
    file=$(network_networkd_target "$iface") || return 1
    mkdir -p /etc/systemd/network || return 1
    # Сложные секции требуют сохранения маршрутов/адресов отдельным редактором.
    if grep -qE '^\[(Route|Address)\]' "$NET_BACKEND_FILE"; then
        echo "${colors[r]}В $NET_BACKEND_FILE есть отдельные Route/Address-секции; автоматическая замена IPv4 отменена.${colors[x]}"
        return 1
    fi
    local tmp dhcp_mode old_dhcp
    old_dhcp=$(awk -F= '/^\[/ {section=($0 == "[Network]")} section && $1 == "DHCP" {v=$2} END {print v}' "$NET_BACKEND_FILE")
    dhcp_mode="no"
    case "$old_dhcp" in yes|ipv6) dhcp_mode="ipv6" ;; esac
    if [ "$mode" = "dhcp" ]; then
        if [ "$dhcp_mode" = "ipv6" ]; then dhcp_mode="yes"; else dhcp_mode="ipv4"; fi
    fi
    NET_REVERT_TARGET_FILE="$file"
    NET_REVERT_BACKUP_FILE=""
    [ -f "$file" ] && NET_REVERT_BACKUP_FILE=$(backup_file "$file")
    tmp=$(mktemp)
    # Сохраняем IPv6 и остальные параметры применённого .network.
    awk '
        /^\[/ {section=($0 == "[Network]")}
        section && /^(DHCP|DNS)=/ {next}
        section && /^(Address|Gateway)=/ && index($0, ":") == 0 {next}
        {print}
    ' "$NET_BACKEND_FILE" > "$tmp" || { rm -f "$tmp"; return 1; }
    {
        echo
        echo "[Network]"
        echo "DHCP=$dhcp_mode"
        if [ "$mode" != "dhcp" ]; then
            echo "Address=${ip}/${cidr}"
            [ -n "$gw" ] && echo "Gateway=${gw}"
            for d in $dns; do
                echo "DNS=${d}"
            done
        fi
    } >> "$tmp"
    mv "$tmp" "$file" || return 1
    chmod 600 "$file"
    if ! systemctl restart systemd-networkd; then
        echo "${colors[r]}Ошибка перезапуска systemd-networkd.${colors[x]}"
        network_revert_networkd
        return 1
    fi
    if [ "$running_via_ssh" -eq 1 ]; then
        network_confirm_or_rollback network_revert_networkd
    fi
}



# --- /etc/network/interfaces ---
# Управление IPv6-стазой для ifupdown (Debian 12/13):
#   mode=static — добавить/заменить iface <iface> inet6 static
#   mode=none   — удалить нашу(и любые) inet6-стазу (автоконфигурация/link-local
#                 работают по умолчанию, без стазы)
network_interfaces_ipv6_write() {
    local iface="$1" mode="$2" ip6="$3" prefix="$4" gw6="$5"
    local file="${NET_BACKEND_FILE:-/etc/network/interfaces}" tmp
    [ -f "$file" ] || { echo "${colors[r]}Файл $file не найден.${colors[x]}"; return 1; }
    backup_file "$file" >/dev/null || return 1
    tmp=$(mktemp)
    awk -v iface="$iface" '
        $1 == "iface" && $2 == iface && $3 == "inet6" { skip = 1; next }
        $1 == "iface" || $1 == "auto" || $1 == "allow-hotplug" || \
        $1 == "source" || $1 == "source-directory" || $1 == "mapping" { skip = 0 }
        !skip { print }
    ' "$file" > "$tmp"
    if [ "$mode" = "static" ]; then
        {
            echo ""
            echo "iface ${iface} inet6 static"
            echo "    address ${ip6}/${prefix}"
            [ -n "$gw6" ] && echo "    gateway ${gw6}"
        } >> "$tmp"
    fi
    cat "$tmp" > "$file"
    rm -f "$tmp"
    return 0
}

network_cidr_to_netmask() {
    local cidr="$1" i mask="" full_octets partial
    full_octets=$((cidr / 8))
    partial=$((cidr % 8))
    for ((i = 0; i < 4; i++)); do
        if [ "$i" -lt "$full_octets" ]; then
            mask+="255"
        elif [ "$i" -eq "$full_octets" ] && [ "$partial" -gt 0 ]; then
            mask+=$((256 - 2 ** (8 - partial)))
        else
            mask+="0"
        fi
        [ "$i" -lt 3 ] && mask+="."
    done
    echo "$mask"
}

network_revert_interfaces() {
    if [ -n "$NET_REVERT_BACKUP_FILE" ] && [ -f "$NET_REVERT_BACKUP_FILE" ]; then
        cp -p "$NET_REVERT_BACKUP_FILE" "$NET_REVERT_TARGET_FILE"
        ifdown "$NET_REVERT_IFACE" 2>/dev/null
        ifup "$NET_REVERT_IFACE" 2>/dev/null
    fi
}

network_apply_interfaces() {
    local iface="$1" mode="$2" ip="$3" cidr="$4" gw="$5" dns="$6"
    local file="$NET_BACKEND_FILE" tmp d use_resolvectl_hook=0
    NET_REVERT_TARGET_FILE="$file"
    NET_REVERT_IFACE="$iface"
    NET_REVERT_BACKUP_FILE=$(backup_file "$file")
    # На Debian 12+ /etc/resolv.conf обычно симлинк на stub-resolv.conf
    # systemd-resolved. dns-nameservers в этом случае ifupdown'ом молча
    # игнорируется (нет хука resolvconf), а прямая перезапись resolv.conf
    # ничего не даст — резолвинг всё равно идёт через 127.0.0.53. Регистрируем
    # DNS для интерфейса через resolvectl хуком post-up, чтобы это применялось
    # и сейчас, и при каждом следующем ifup (в т.ч. после перезагрузки).
    if [ "$mode" != "dhcp" ] && [ -n "$dns" ] && [ -L /etc/resolv.conf ] \
        && command_exists resolvectl && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        use_resolvectl_hook=1
    fi
    tmp=$(mktemp)
    awk -v iface="$iface" '
        BEGIN {skip=0}
        $1 == "iface" {
            skip=($2 == iface && $3 == "inet")
            if (skip) next
        }
        $1 == "auto" || $1 == "allow-hotplug" {
            skip=0
            line=$1; count=0
            for (i=2; i<=NF; i++)
                if ($i != iface) {line=line " " $i; count++}
            if (count) print line
            next
        }
        $1 == "source" || $1 == "source-directory" {skip=0}
        !skip {print}
    ' "$file" > "$tmp"
    {
        echo ""
        echo "auto ${iface}"
        if [ "$mode" = "dhcp" ]; then
            echo "iface ${iface} inet dhcp"
        else
            echo "iface ${iface} inet static"
            echo "    address ${ip}"
            echo "    netmask $(network_cidr_to_netmask "$cidr")"
            [ -n "$gw" ] && echo "    gateway ${gw}"
            if [ -n "$dns" ]; then
                echo "    dns-nameservers ${dns}"
                if [ "$use_resolvectl_hook" -eq 1 ]; then
                    echo "    post-up resolvectl dns ${iface} ${dns}"
                    echo "    post-up resolvectl domain ${iface} '~.'"
                fi
            fi
        fi
    } >> "$tmp"
    mv "$tmp" "$file"
    if ! { ifdown "$iface" 2>/dev/null; ifup "$iface"; }; then
        echo "${colors[r]}Ошибка применения через ifup/ifdown.${colors[x]}"
        network_revert_interfaces
        return 1
    fi
    if [ "$use_resolvectl_hook" -eq 1 ]; then
        # Подстраховка на случай, если post-up по какой-то причине не сработал
        # (например, ifup не пересоздавал линк, а просто освежил адрес).
        resolvectl dns "$iface" $dns >/dev/null 2>&1
        resolvectl domain "$iface" '~.' >/dev/null 2>&1
    elif [ "$mode" != "dhcp" ] && [ -n "$dns" ] && [ ! -L /etc/resolv.conf ]; then
        # Классический ifupdown без systemd-resolved и без пакета resolvconf:
        # dns-nameservers молча игнорируется, а dhclient при выходе из DHCP
        # чистит свои старые записи — /etc/resolv.conf остаётся пустым.
        # Прописываем DNS напрямую как страховку.
        backup_file /etc/resolv.conf >/dev/null
        {
            for d in $dns; do
                echo "nameserver $d"
            done
        } > /etc/resolv.conf
    fi
    if [ "$running_via_ssh" -eq 1 ]; then
        network_confirm_or_rollback network_revert_interfaces
    fi
}


