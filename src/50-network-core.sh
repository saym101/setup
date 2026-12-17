
# =========================================================
# 07. НАСТРОЙКА СЕТИ
# =========================================================

# --- Информация об интерфейсах ---
network_get_default_interface() {
    ip route show default 2>/dev/null | awk '{print $5; exit}'
}

network_get_default_gateway() {
    ip route show default 2>/dev/null | awk '{print $3; exit}'
}

network_get_interface_ipv4() {
    ip -4 -o addr show dev "$1" 2>/dev/null | awk '{print $4}' | head -n1
}

network_get_interface_ipv6() {
    ip -6 -o addr show dev "$1" scope global 2>/dev/null | awk '{print $4}' | head -n1
}

network_get_dns() {
    local dns f
    if command_exists resolvectl; then
        dns=$(resolvectl dns 2>/dev/null | awk -F': ' '{print $2}')
    fi
    if [ -z "$dns" ]; then
        dns=$(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null)
    fi
    # Если резолвер пуст (/etc/resolv.conf без nameserver — типично для
    # ifupdown без resolvconf, где dns-nameservers молча игнорируется),
    # берём DNS из конфигурации ifupdown, чтобы не потерять их при
    # следующем применении настроек и показать реальные значения.
    if [ -z "$dns" ]; then
        dns=$(
            declare -A NET_IF_SEEN=()
            while IFS= read -r f; do
                val=$(awk '$1 == "dns-nameservers" {
                    for (i = 2; i <= NF; i++) { printf "%s%s", sep, $i; sep = " " }
                } END {print ""}' "$f" 2>/dev/null)
                if [ -n "$val" ]; then
                    printf '%s\n' "$val"
                    break
                fi
            done < <(network_interfaces_walk /etc/network/interfaces)
        )
    fi
    # resolvectl выводит глобальные DNS и DNS каждого интерфейса отдельно.
    # Убираем повторы, сохраняя порядок первого появления.
    printf '%s\n' "$dns" | awk '{
        for (i = 1; i <= NF; i++)
            if (!seen[$i]++) {
                printf "%s%s", sep, $i
                sep = " "
            }
    } END {print ""}'
}

# Реально ли резолвер получает DNS (а не только конфиг, в котором они записаны).
network_dns_is_effective() {
    if [ -L /etc/resolv.conf ] && command_exists resolvectl \
        && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        resolvectl dns 2>/dev/null | grep -qE '([0-9]{1,3}\.){3}[0-9]{1,3}|[0-9a-fA-F]+:[0-9a-fA-F:]+'
    else
        grep -qE '^[[:space:]]*nameserver[[:space:]]+' /etc/resolv.conf 2>/dev/null
    fi
}

network_list_interfaces() {
    local default_iface name state ip4 i=1
    default_iface=$(network_get_default_interface)
    NET_IFACES=()
    while IFS= read -r name; do
        name="${name%%@*}"
        [ "$name" = "lo" ] && continue
        NET_IFACES+=("$name")
        state=$(ip -o link show dev "$name" 2>/dev/null | grep -o 'state [A-Z]*' | awk '{print $2}')
        ip4=$(network_get_interface_ipv4 "$name")
        [ -z "$ip4" ] && ip4="—"
        if [ "$name" = "$default_iface" ]; then
            printf "%d. %-10s %-8s %-20s %s\n" "$i" "$name" "$state" "$ip4" "${colors[g]}DEFAULT${colors[x]}"
        else
            printf "%d. %-10s %-8s %-20s\n" "$i" "$name" "$state" "$ip4"
        fi
        ((i++))
    done < <(ip -o link show | awk -F': ' '{print $2}')
}

network_select_interface() {
    network_list_interfaces
    if [ "${#NET_IFACES[@]}" -eq 0 ]; then
        echo "${colors[r]}Сетевые интерфейсы не найдены.${colors[x]}"
        NET_SELECTED_IFACE=""
        return 1
    fi
    if [ "${#NET_IFACES[@]}" -eq 1 ]; then
        NET_SELECTED_IFACE="${NET_IFACES[0]}"
        return 0
    fi
    local choice
    read -r -p "Выберите интерфейс (номер): " choice || { NET_SELECTED_IFACE=""; return 1; }
    if [ -z "$choice" ]; then
        echo "${colors[c]}Отменено.${colors[x]}"
        NET_SELECTED_IFACE=""
        return 1
    fi
    if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#NET_IFACES[@]}" ]; then
        NET_SELECTED_IFACE="${NET_IFACES[$((choice - 1))]}"
        return 0
    fi
    echo "${colors[r]}Неверный выбор.${colors[x]}"
    NET_SELECTED_IFACE=""
    return 1
}

network_show_status() {
    local iface ip4 ip6 gw dns
    iface=$(network_get_default_interface)
    # Без маршрута по умолчанию (например, установщик не записал шлюз)
    # показываем интерфейс с глобальным IPv4, иначе строка выглядит пустой.
    if [ -z "$iface" ]; then
        iface=$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR == 1 {print $2}')
    fi
    [ -z "$iface" ] && iface="—"
    ip4=$(network_get_interface_ipv4 "$iface"); [ -z "$ip4" ] && ip4="—"
    ip6=$(network_get_interface_ipv6 "$iface"); [ -z "$ip6" ] && ip6="—"
    gw=$(network_get_default_gateway); [ -z "$gw" ] && gw="—"
    dns=$(network_get_dns); [ -z "$dns" ] && dns="—"
    printf "%-22s%s\n" "Текущий hostname:" "$(hostname)"
    printf "%-22s%s\n" "Основной интерфейс:" "$iface"
    printf "%-22s%s\n" "IPv4:" "$ip4"
    printf "%-22s%s\n" "IPv6:" "$ip6"
    printf "%-22s%s\n" "Gateway:" "$gw"
    printf "%-22s%s\n" "DNS:" "$dns"
    if [ "$gw" = "—" ] && [ "$ip4" != "—" ]; then
        echo "${colors[y]}Шлюз не задан: маршрута по умолчанию нет, внешняя сеть недоступна.${colors[x]}"
        echo "${colors[y]}Задайте его в пункте 4 «Изменить gateway».${colors[x]}"
    fi
    if [ "$dns" != "—" ] && ! network_dns_is_effective; then
        echo "${colors[y]}DNS есть в конфигурации, но /etc/resolv.conf не содержит nameserver —${colors[x]}"
        echo "${colors[y]}имена не резолвятся. Пункт 5 «Настроить DNS» → 3. Изменить DNS (весь список)${colors[x]}"
        echo "${colors[y]}применит их (можно оставить текущий список как есть).${colors[x]}"
    fi
}

network_show_full_config() {
    local iface
    iface=$(network_get_default_interface)
    [ -z "$iface" ] || network_show_backend "$iface" || :
    echo
    echo "${colors[g]}=== ip addr ===${colors[x]}"
    ip addr show
    echo
    echo "${colors[g]}=== ip route ===${colors[x]}"
    ip route show
    echo
    echo "${colors[g]}=== DNS ===${colors[x]}"
    network_get_dns
}


# --- Определение сетевого backend ---
network_interfaces_walk() {
    local file="$1" directive patterns pattern path child
    [ -f "$file" ] || return 0
    file=$(readlink -f "$file") || return 0
    [ -z "${NET_IF_SEEN[$file]:-}" ] || return 0
    NET_IF_SEEN["$file"]=1
    printf '%s\n' "$file"
    while read -r directive patterns; do
        for pattern in $patterns; do
            [[ "$pattern" = /* ]] || pattern="$(dirname "$file")/$pattern"
            while IFS= read -r path; do
                if [ "$directive" = "source-directory" ]; then
                    for child in "$path"/*; do
                        [[ "${child##*/}" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
                        network_interfaces_walk "$child"
                    done
                else
                    network_interfaces_walk "$path"
                fi
            done < <(compgen -G "$pattern")
        done
    done < <(awk '$1 == "source" || $1 == "source-directory" {
        directive=$1; $1=""; sub(/^[ \t]+/, ""); print directive, $0
    }' "$file")
}

network_interfaces_sources() (
    local iface="$1" file
    declare -A NET_IF_SEEN=()
    while IFS= read -r file; do
        awk -v iface="$iface" '$1 == "iface" && $2 == iface && $3 == "inet" {found=1}
            END {exit !found}' "$file" && printf '%s\n' "$file"
    done < <(network_interfaces_walk /etc/network/interfaces)
)

# ID из применённого .network/профиля может отличаться от имени интерфейса.
network_netplan_sources() {
    command_exists python3 || return 1
    python3 - "$1" "$2" <<'NETPLAN_SOURCES_PY'
import pathlib
import sys
try:
    import yaml
    selected = {}
    for folder in ("/lib/netplan", "/etc/netplan", "/run/netplan"):
        for path in sorted(pathlib.Path(folder).glob("*.yaml")):
            selected[path.name] = path
    sources = []
    match = {}
    for name, path in sorted(selected.items()):
        data = yaml.safe_load(path.read_text()) or {}
        if sys.argv[1] in data.get("network", {}).get("ethernets", {}):
            if path.parent != pathlib.Path("/etc/netplan"):
                sys.exit(1)
            match.update(data["network"]["ethernets"][sys.argv[1]].get("match", {}))
            sources.append(str(path))
    if not sources:
        sys.exit(1)
    if match:
        if "macaddress" not in match and match.get("name") != sys.argv[2]:
            sys.exit(1)
    elif sys.argv[1] != sys.argv[2]:
        sys.exit(1)
    print("\n".join(sources))
except ImportError:
    sys.exit(1)
except Exception:
    sys.exit(1)
NETPLAN_SOURCES_PY
}


network_detect_backend() {
    local iface="${1:-${NET_SELECTED_IFACE:-}}" status file uuid="" nm_file="" state=""
    local eni_files="" eni_active=0 nd_file="" owners=0 profiles=0
    NET_BACKEND="unknown"
    NET_BACKEND_FILE=""
    NET_BACKEND_REASON=""
    NET_BACKEND_WARNING=""
    NET_CONFIG_ID=""
    NET_RENDERER=""
    NET_NM_UUID=""
    [ -n "$iface" ] || { NET_BACKEND_REASON="Сначала выберите интерфейс."; return 1; }

    if command_exists ifquery; then
        eni_files=$(network_interfaces_sources "$iface")
        if [ -n "$eni_files" ] && ifquery "$iface" >/dev/null 2>&1 &&
            awk -F= -v iface="$iface" '$1 == iface {found=1} END {exit !found}' /run/network/ifstate 2>/dev/null; then
            eni_active=1
        fi
    fi

    if command_exists networkctl && systemctl is-active --quiet systemd-networkd 2>/dev/null; then
        status=$(LC_ALL=C SYSTEMD_COLORS=0 networkctl status "$iface" --no-pager 2>/dev/null)
        if [[ "$status" != *"(unmanaged)"* ]]; then
            nd_file=$(printf '%s\n' "$status" | sed -n 's/^[[:space:]]*Network File:[[:space:]]*//p' | head -n1)
            [[ "$nd_file" = /*.network ]] || nd_file=""
        fi
    fi

    if command_exists nmcli && systemctl is-active --quiet NetworkManager 2>/dev/null; then
        uuid=$(LC_ALL=C nmcli -g GENERAL.CON-UUID device show "$iface" 2>/dev/null)
        state=$(LC_ALL=C nmcli -g GENERAL.STATE device show "$iface" 2>/dev/null)
        [[ "$uuid" =~ ^[0-9a-fA-F-]{36}$ && "$state" != *externally* ]] || uuid=""
    fi
    [ -z "$nd_file" ] || ((owners+=1))
    [ -z "$uuid" ] || ((owners+=1))
    [ "$eni_active" -eq 0 ] || ((owners+=1))
    if [ "$owners" -gt 1 ]; then
        NET_BACKEND="conflict"
        NET_BACKEND_REASON="У $iface несколько владельцев: networkd=${nd_file:-нет}; NetworkManager=${uuid:-нет}; ifupdown=${eni_files:-нет}. Изменение отменено."
        return 1
    fi

    if [ -n "$uuid" ]; then
        NET_NM_UUID="$uuid"
        for file in /run/NetworkManager/system-connections/*.nmconnection /etc/NetworkManager/system-connections/*.nmconnection; do
            [ -f "$file" ] || continue
            if awk -F= -v uuid="$uuid" '$1 == "uuid" && $2 == uuid {found=1} END {exit !found}' "$file"; then
                nm_file="$file"
                ((profiles+=1))
            fi
        done
        if [ "$profiles" -ne 1 ]; then
            NET_BACKEND_REASON="Для активного UUID $uuid найдено файлов профиля: $profiles. Источник настроек NetworkManager неоднозначен."
            return 1
        fi
        NET_BACKEND="networkmanager"
        NET_BACKEND_FILE="${nm_file:-UUID $uuid (nmcli)}"
        if [[ "${nm_file##*/}" = netplan-*.nmconnection ]]; then
            NET_CONFIG_ID="${nm_file##*/}"
            NET_CONFIG_ID="${NET_CONFIG_ID#netplan-}"
            NET_CONFIG_ID="${NET_CONFIG_ID%.nmconnection}"
            NET_RENDERER="NetworkManager"
        fi
    elif [ -n "$nd_file" ]; then
        NET_BACKEND="networkd"
        NET_BACKEND_FILE="$nd_file"
        if [[ "${nd_file##*/}" = 10-netplan-*.network ]]; then
            NET_CONFIG_ID="${nd_file##*/}"
            NET_CONFIG_ID="${NET_CONFIG_ID#10-netplan-}"
            NET_CONFIG_ID="${NET_CONFIG_ID%.network}"
            NET_RENDERER="networkd"
        fi
    elif [ -n "$eni_files" ] && ifquery "$iface" >/dev/null 2>&1; then
        NET_BACKEND="interfaces"
        NET_BACKEND_FILE="$eni_files"
        if [[ "$eni_files" = *$'\n'* ]]; then
            NET_BACKEND_REASON="IPv4 интерфейса $iface описан в нескольких ifupdown-файлах: $eni_files"
            NET_BACKEND="conflict"
            return 1
        fi
    else
        NET_BACKEND_REASON="Не найден владелец $iface. Наличие пакета или активной службы само по себе не определяет управление интерфейсом."
        return 1
    fi

    if [ -n "$NET_CONFIG_ID" ]; then
        if ! command_exists netplan || ! [[ "$NET_CONFIG_ID" =~ ^[a-zA-Z0-9_-]+$ ]] ||
            ! file=$(network_netplan_sources "$NET_CONFIG_ID" "$iface"); then
            NET_BACKEND="unknown"
            NET_BACKEND_REASON="Применён конфиг Netplan ($NET_CONFIG_ID), но не найден исходный Ethernet YAML в /etc/netplan. Нужны netplan, python3 и python3-yaml."
            return 1
        fi
        NET_BACKEND="netplan"
        NET_BACKEND_FILE="$file"
    fi
    if [ -n "$eni_files" ] && [ "$NET_BACKEND" != "interfaces" ]; then
        NET_BACKEND_WARNING="Есть также конфигурация ifupdown: $eni_files. Её текущее применение не подтверждено; проверьте перед перезагрузкой."
    fi
    return 0
}




network_show_backend() {
    local result=0
    network_detect_backend "${1:-${NET_SELECTED_IFACE:-}}" || result=1
    echo "${colors[c]}Интерфейс: ${1:-${NET_SELECTED_IFACE:-не выбран}}; backend: $NET_BACKEND${colors[x]}"
    [ -z "$NET_BACKEND_FILE" ] || echo "${colors[c]}Источник конфигурации: $NET_BACKEND_FILE${colors[x]}"
    [ -z "$NET_BACKEND_WARNING" ] || echo "${colors[y]}$NET_BACKEND_WARNING${colors[x]}"
    [ -z "$NET_BACKEND_REASON" ] || echo "${colors[r]}$NET_BACKEND_REASON${colors[x]}"
    return "$result"
}

network_networkd_target() {
    local iface="$1" dropin
    awk -v iface="$iface" '
        /^\[/ {match_section=($0 == "[Match]")}
        match_section && /^Name=/ {value=substr($0,6); if (value == iface) exact=1; else other=1}
        END {exit !(exact && !other)}
    ' "$NET_BACKEND_FILE" || return 1
    for dropin in /etc/systemd/network/"${NET_BACKEND_FILE##*/}".d/*.conf \
        /run/systemd/network/"${NET_BACKEND_FILE##*/}".d/*.conf \
        /usr/lib/systemd/network/"${NET_BACKEND_FILE##*/}".d/*.conf \
        /lib/systemd/network/"${NET_BACKEND_FILE##*/}".d/*.conf; do
        [ ! -f "$dropin" ] || return 1
    done
    printf '/etc/systemd/network/%s\n' "${NET_BACKEND_FILE##*/}"
}


network_require_backend() {
    local iface="$1"
    network_show_backend "$iface" || return 1
    if [ "$NET_BACKEND" = "networkd" ] && ! network_networkd_target "$iface" >/dev/null; then
        echo "${colors[r]}$NET_BACKEND_FILE не содержит точный Match Name=$iface. Общий .network или конфиг с drop-in автоматически не изменяется.${colors[x]}"
        return 1
    fi
}


network_networkd_edit_file() {
    local target
    target=$(network_networkd_target "$1") || return 1
    if [ ! -f "$target" ]; then
        mkdir -p /etc/systemd/network || return 1
        cp -p "$NET_BACKEND_FILE" "$target" || return 1
    fi
    printf '%s\n' "$target"
}


