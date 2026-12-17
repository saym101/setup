# --- Просмотр и удаление правил ---

ufw_delete_rule() {
    local num rule_line
    while true; do
        echo
        ufw status numbered
        echo
        read -r -p "Номер правила для удаления (Enter — назад): " num || return
        [ -z "$num" ] && return
        if [[ ! "$num" =~ ^[0-9]+$ ]]; then
            echo "${colors[r]}Некорректный номер.${colors[x]}"
            continue
        fi
        rule_line=$(ufw status numbered | grep -E "^\[[[:space:]]*${num}\]")
        if [ -z "$rule_line" ]; then
            echo "${colors[r]}Правило не найдено.${colors[x]}"
            continue
        fi
        echo "${colors[y]}Выбрано: $rule_line${colors[x]}"

        if echo "$rule_line" | grep -qE "(^|[^0-9])${ssh_port}(/tcp|/udp|[^0-9]|$)"; then
            echo "${colors[r]}ВНИМАНИЕ: правило относится к настроенному SSH-порту ($ssh_port).${colors[x]}"
        fi
        if [ -n "$ssh_session_port" ] && echo "$rule_line" | grep -qE "(^|[^0-9])${ssh_session_port}([^0-9]|$)"; then
            echo "${colors[r]}ВНИМАНИЕ: правило относится к порту текущей SSH-сессии ($ssh_session_port).${colors[x]}"
        fi
        if [ -n "$ssh_client_ip" ] && echo "$rule_line" | grep -qF "$ssh_client_ip"; then
            echo "${colors[r]}ВНИМАНИЕ: правило разрешает IP текущего SSH-клиента ($ssh_client_ip).${colors[x]}"
        fi

        if confirm_dangerous "Удалить правило номер $num?"; then
            ufw_run "Правило удалено." "Не удалось удалить правило." ufw --force delete "$num"
        else
            echo "${colors[c]}Отменено.${colors[x]}"
        fi
    done
}

# --- Правила портов ---
ufw_allow_port() {
    local port="$1" proto="$2" comment="$3" cmd
    cmd=(ufw allow "${port}/${proto}")
    [ -n "$comment" ] && cmd+=(comment "$comment")
    ufw_run "Разрешён порт ${port}/${proto}" "Не удалось разрешить порт ${port}/${proto}" "${cmd[@]}"
}

ufw_deny_port() {
    local port="$1" proto="$2" comment="$3" cmd
    cmd=(ufw deny "${port}/${proto}")
    [ -n "$comment" ] && cmd+=(comment "$comment")
    ufw_run "Запрещён порт ${port}/${proto}" "Не удалось запретить порт ${port}/${proto}" "${cmd[@]}"
}

ufw_allow_port_range() {
    ufw_run "Разрешён диапазон ${1}/${2}" "Не удалось разрешить диапазон ${1}/${2}" ufw allow "${1}/${2}"
}

ufw_deny_port_range() {
    ufw_run "Запрещён диапазон ${1}/${2}" "Не удалось запретить диапазон ${1}/${2}" ufw deny "${1}/${2}"
}

ufw_limit_port() {
    ufw_run "Порт ${1}/${2} ограничен (limit)" "Не удалось применить limit к ${1}/${2}" ufw limit "${1}/${2}"
}

# Краткий список действующих правил для заголовков подменю. Экраны больше не
# очищаются, но правила полезно видеть и в самом подменю, а не только в сводке.
ufw_rules_brief() {
    local rules
    rules=$(ufw status numbered 2>/dev/null | sed -n '/^\[/p')
    if [ -n "$rules" ]; then
        echo "${colors[c]}Действующие правила:${colors[x]}"
        printf '%s\n' "$rules"
    else
        echo "${colors[c]}Правил пока нет.${colors[x]}"
    fi
}

ufw_ports_menu() {
    local c port range proto comment
    while true; do
        echo
        echo "${colors[g]}=== Правила портов ===${colors[x]}"
        ufw_rules_brief
        echo
        echo "1. Разрешить порт"
        echo "2. Запретить порт"
        echo "3. Разрешить диапазон"
        echo "4. Запретить диапазон"
        echo "5. Удалить правило"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1|2|3|4)
                if [ "$c" = "3" ] || [ "$c" = "4" ]; then
                    read -r -p "Диапазон (напр. 6000:6010): " range || continue
                    [ -n "$range" ] || continue
                else
                    read -r -p "Порт (1-65535): " port || continue
                    [ -n "$port" ] || continue
                    if ! validate_port "$port"; then
                        echo "${colors[r]}Некорректный порт.${colors[x]}"
                        pause_menu
                        continue
                    fi
                fi
                proto=$(ufw_select_protocol) || { echo "${colors[c]}Отменено.${colors[x]}"; pause_menu; continue; }
                if [ "$c" = "1" ] || [ "$c" = "2" ]; then
                    read -r -p "Комментарий (можно пусто): " comment || comment=""
                fi
                if [ "$c" = "2" ] && [ "$port" = "$ssh_port" ]; then
                    echo "${colors[r]}ВНИМАНИЕ: это настроенный SSH-порт ($ssh_port). Запрет заблокирует доступ по SSH.${colors[x]}"
                    confirm_dangerous "Всё равно запретить порт $port?" || { pause_menu; continue; }
                fi
                if [ "$proto" = "tcp+udp" ]; then
                    case "$c" in
                        1) ufw_allow_port "$port" tcp "$comment"; ufw_allow_port "$port" udp "$comment" ;;
                        2) ufw_deny_port  "$port" tcp "$comment"; ufw_deny_port  "$port" udp "$comment" ;;
                        3) ufw_allow_port_range "$range" tcp; ufw_allow_port_range "$range" udp ;;
                        4) ufw_deny_port_range  "$range" tcp; ufw_deny_port_range  "$range" udp ;;
                    esac
                else
                    case "$c" in
                        1) ufw_allow_port "$port" "$proto" "$comment" ;;
                        2) ufw_deny_port  "$port" "$proto" "$comment" ;;
                        3) ufw_allow_port_range "$range" "$proto" ;;
                        4) ufw_deny_port_range  "$range" "$proto" ;;
                    esac
                fi
                ;;
            5) ufw_delete_rule ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}
# --- IP и подсети ---
ufw_allow_ip() { ufw_run "Разрешён IP $1" "Не удалось разрешить IP $1" ufw allow from "$1"; }
ufw_deny_ip() { ufw_run "Заблокирован IP $1" "Не удалось заблокировать IP $1" ufw deny from "$1"; }
ufw_allow_subnet() { ufw_run "Разрешена подсеть $1" "Не удалось разрешить подсеть $1" ufw allow from "$1"; }
ufw_deny_subnet() { ufw_run "Заблокирована подсеть $1" "Не удалось заблокировать подсеть $1" ufw deny from "$1"; }

ufw_ip_to_port() {
    local action="$1" ip="$2" port="$3" proto="$4"
    ufw_run "Правило добавлено: $action from $ip to any port $port/$proto" "Не удалось добавить правило" \
        ufw "$action" from "$ip" to any port "$port" proto "$proto"
}

ufw_subnet_to_port() {
    local action="$1" subnet="$2" port="$3" proto="$4"
    ufw_run "Правило добавлено: $action from $subnet to any port $port/$proto" "Не удалось добавить правило" \
        ufw "$action" from "$subnet" to any port "$port" proto "$proto"
}

ufw_ip_menu() {
    local c ip sn port proto
    while true; do
        echo
        echo "${colors[g]}=== Правила IP / подсетей ===${colors[x]}"
        ufw_rules_brief
        echo
        echo "1. Разрешить IP"
        echo "2. Заблокировать IP"
        echo "3. Разрешить подсеть"
        echo "4. Заблокировать подсеть"
        echo "5. Разрешить IP -> порт"
        echo "6. Заблокировать IP -> порт"
        echo "7. Разрешить подсеть -> порт"
        echo "8. Заблокировать подсеть -> порт"
        echo "9. Удалить правило"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1)
                read -r -p "IP: " ip || continue
                [ -n "$ip" ] || continue
                if validate_ipv4 "$ip" || validate_ipv6 "$ip"; then
                    ufw_allow_ip "$ip"
                else
                    echo "${colors[r]}Некорректный IP.${colors[x]}"
                fi
                ;;
            2)
                read -r -p "IP: " ip || continue
                [ -n "$ip" ] || continue
                if { validate_ipv4 "$ip" || validate_ipv6 "$ip"; }; then
                    if [ -n "$ssh_client_ip" ] && [ "$ip" = "$ssh_client_ip" ]; then
                        echo "${colors[r]}ВНИМАНИЕ: это IP текущего SSH-клиента ($ssh_client_ip). Блокировка разорвёт вашу сессию.${colors[x]}"
                        confirm_dangerous "Всё равно заблокировать IP $ip?" && ufw_deny_ip "$ip"
                    else
                        ufw_deny_ip "$ip"
                    fi
                else
                    echo "${colors[r]}Некорректный IP.${colors[x]}"
                fi
                ;;
            3|4)
                read -r -p "Подсеть (CIDR): " sn || continue
                [ -n "$sn" ] || continue
                if validate_cidr "$sn"; then
                    if [ "$c" = "3" ]; then ufw_allow_subnet "$sn"; else ufw_deny_subnet "$sn"; fi
                else
                    echo "${colors[r]}Некорректная подсеть.${colors[x]}"
                fi
                ;;
            5|6|7|8)
                if [ "$c" = "5" ] || [ "$c" = "6" ]; then
                    read -r -p "IP: " ip || continue
                    [ -n "$ip" ] || continue
                    if ! { validate_ipv4 "$ip" || validate_ipv6 "$ip"; }; then
                        echo "${colors[r]}Некорректный IP.${colors[x]}"
                        pause_menu
                        continue
                    fi
                else
                    read -r -p "Подсеть (CIDR): " sn || continue
                    [ -n "$sn" ] || continue
                    if ! validate_cidr "$sn"; then
                        echo "${colors[r]}Некорректная подсеть.${colors[x]}"
                        pause_menu
                        continue
                    fi
                fi
                read -r -p "Порт: " port || continue
                [ -n "$port" ] || continue
                if ! validate_port "$port"; then
                    echo "${colors[r]}Некорректный порт.${colors[x]}"
                    pause_menu
                    continue
                fi
                proto=$(ufw_select_protocol) || { echo "${colors[c]}Отменено.${colors[x]}"; pause_menu; continue; }
                case "$c" in
                    5) ufw_ip_to_port allow "$ip" "$port" "$proto" ;;
                    6) ufw_ip_to_port deny "$ip" "$port" "$proto" ;;
                    7) ufw_subnet_to_port allow "$sn" "$port" "$proto" ;;
                    8) ufw_subnet_to_port deny "$sn" "$port" "$proto" ;;
                esac
                ;;
            9) ufw_delete_rule ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

# --- Правила интерфейсов ---
ufw_interface_rule() {
    local action="$1" direction="$2" iface="$3"
    if [ "$direction" = "in" ]; then
        ufw_run "Правило добавлено: $action in on $iface" "Не удалось добавить правило" ufw "$action" in on "$iface"
    else
        ufw_run "Правило добавлено: $action out on $iface" "Не удалось добавить правило" ufw "$action" out on "$iface"
    fi
}

ufw_interface_menu() {
    local c
    while true; do
        echo
        echo "${colors[g]}=== Правила интерфейсов ===${colors[x]}"
        echo "1. Allow IN on interface"
        echo "2. Deny IN on interface"
        echo "3. Allow OUT on interface"
        echo "4. Deny OUT on interface"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) network_select_interface && ufw_interface_rule allow in "$NET_SELECTED_IFACE" ;;
            2) network_select_interface && ufw_interface_rule deny in "$NET_SELECTED_IFACE" ;;
            3) network_select_interface && ufw_interface_rule allow out "$NET_SELECTED_IFACE" ;;
            4) network_select_interface && ufw_interface_rule deny out "$NET_SELECTED_IFACE" ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

# --- Исходящий трафик ---
ufw_outgoing_menu() {
    local c port ip proto
    while true; do
        echo
        echo "${colors[g]}=== Исходящий трафик ===${colors[x]}"
        echo "1. Разрешить исходящий порт"
        echo "2. Запретить исходящий порт"
        echo "3. Разрешить соединения к IP"
        echo "4. Запретить соединения к IP"
        echo "5. IP + destination port"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1|2)
                read -r -p "Порт: " port || continue
                [ -n "$port" ] || continue
                proto=$(ufw_select_protocol) || { echo "${colors[c]}Отменено.${colors[x]}"; pause_menu; continue; }
                if ! validate_port "$port"; then
                    echo "${colors[r]}Некорректный порт.${colors[x]}"
                    pause_menu
                    continue
                fi
                if [ "$c" = "2" ]; then
                    echo "${colors[y]}Запрет исходящего трафика может нарушить работу сервисов (обновления, DNS и т.д.).${colors[x]}"
                    confirm "Продолжить?" "n" || { pause_menu; continue; }
                    ufw_run "Запрещён исходящий порт $port/$proto" "Ошибка" ufw deny out "${port}/${proto}"
                else
                    ufw_run "Разрешён исходящий порт $port/$proto" "Ошибка" ufw allow out "${port}/${proto}"
                fi
                ;;
            3|4)
                read -r -p "IP назначения: " ip || continue
                [ -n "$ip" ] || continue
                if ! { validate_ipv4 "$ip" || validate_ipv6 "$ip"; }; then
                    echo "${colors[r]}Некорректный IP.${colors[x]}"
                    pause_menu
                    continue
                fi
                if [ "$c" = "4" ]; then
                    echo "${colors[y]}Запрет исходящего трафика может нарушить работу сервисов.${colors[x]}"
                    confirm "Продолжить?" "n" || { pause_menu; continue; }
                    ufw_run "Запрещены исходящие к $ip" "Ошибка" ufw deny out to "$ip"
                else
                    ufw_run "Разрешены исходящие к $ip" "Ошибка" ufw allow out to "$ip"
                fi
                ;;
            5)
                read -r -p "IP назначения: " ip || continue
                [ -n "$ip" ] || continue
                read -r -p "Порт назначения: " port || continue
                [ -n "$port" ] || continue
                proto=$(ufw_select_protocol) || { echo "${colors[c]}Отменено.${colors[x]}"; pause_menu; continue; }
                if { validate_ipv4 "$ip" || validate_ipv6 "$ip"; } && validate_port "$port"; then
                    ufw_run "Разрешено: to $ip port $port/$proto" "Ошибка" ufw allow out to "$ip" port "$port" proto "$proto"
                else
                    echo "${colors[r]}Некорректные данные.${colors[x]}"
                fi
                ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

# --- Routed / Forward ---
ufw_route_rule() {
    local action="$1" src dst iface_in iface_out port cmd
    read -r -p "Source CIDR (пусто = any, 0 — отмена): " src || return 0
    [ "$src" = "0" ] && return 0
    read -r -p "Destination CIDR (пусто = any): " dst || return 0
    network_select_interface || return 0
    iface_in="$NET_SELECTED_IFACE"
    read -r -p "Out interface (можно пусто): " iface_out || return 0
    read -r -p "Порт (можно пусто, 0 — отмена): " port || return 0
    [ "$port" = "0" ] && return 0

    if [ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" != "1" ]; then
        echo "${colors[y]}IP forwarding сейчас отключён. Routed-правила UFW не будут иметь эффекта, пока forwarding не включён.${colors[x]}"
        if confirm_dangerous "Включить net.ipv4.ip_forward (постоянно)?"; then
            sysctl -w net.ipv4.ip_forward=1
            printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/70-setup-sh-ip-forward.conf
            if [ -f /etc/default/ufw ] && grep -qE '^[[:space:]]*DEFAULT_FORWARD_POLICY=' /etc/default/ufw; then
                backup_file /etc/default/ufw >/dev/null
                sed -i 's/^[[:space:]]*DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
                echo "${colors[y]}UFW: DEFAULT_FORWARD_POLICY=ACCEPT (иначе routed-правила не работают).${colors[x]}"
            fi
        fi
    fi

    # UFW требует, чтобы интерфейсы (in on / out on) шли до from/to.
    cmd=(ufw route "$action")
    [ -n "$iface_in" ] && cmd+=(in on "$iface_in")
    [ -n "$iface_out" ] && cmd+=(out on "$iface_out")
    [ -n "$src" ] && cmd+=(from "$src")
    [ -n "$dst" ] && cmd+=(to "$dst")
    [ -n "$port" ] && cmd+=(port "$port")

    echo "${colors[y]}Будет выполнено: ${cmd[*]}${colors[x]}"
    confirm "Продолжить?" "y" || return
    ufw_run "Routed-правило добавлено." "Ошибка добавления routed-правила." "${cmd[@]}"
}

ufw_routed_menu() {
    local c in_if out_if
    while true; do
        echo
        echo "${colors[g]}=== Routed / Forward ===${colors[x]}"
        ufw status verbose | grep -i routed
        echo "1. Показать routed policy"
        echo "2. Allow route"
        echo "3. Deny route"
        echo "4. Правило interface -> interface"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ufw status verbose | grep -i routed ;;
            2) ufw_route_rule allow ;;
            3) ufw_route_rule deny ;;
            4)
                network_select_interface; in_if="$NET_SELECTED_IFACE"
                network_select_interface; out_if="$NET_SELECTED_IFACE"
                ufw_run "Route $in_if -> $out_if разрешён." "Ошибка." ufw route allow in on "$in_if" out on "$out_if"
                ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

# --- Защита SSH ---
ufw_protect_ssh() { ufw_allow_port "$ssh_port" tcp "SSH"; }
ufw_limit_ssh() { ufw_run "SSH TCP/$ssh_port ограничен (limit)." "Ошибка." ufw limit "${ssh_port}/tcp"; }

ufw_ssh_menu() {
    local c ip sn
    while true; do
        echo
        echo "${colors[g]}=== Защита SSH ===${colors[x]}"
        echo "Настроенный порт: $ssh_port"
        echo "1. Разрешить текущий SSH-порт"
        echo "2. Разрешить SSH только с определённого IP"
        echo "3. Разрешить SSH только из подсети"
        echo "4. Ограничить SSH через ufw limit"
        echo "5. Показать SSH-правила UFW"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ufw_protect_ssh ;;
            2)
                read -r -p "IP-адрес: " ip || continue
                [ -n "$ip" ] || continue
                if validate_ipv4 "$ip" || validate_ipv6 "$ip"; then
                    ufw_ip_to_port allow "$ip" "$ssh_port" tcp
                else
                    echo "${colors[r]}Некорректный IP.${colors[x]}"
                fi
                ;;
            3)
                read -r -p "Подсеть (CIDR): " sn || continue
                [ -n "$sn" ] || continue
                if validate_cidr "$sn"; then
                    ufw_subnet_to_port allow "$sn" "$ssh_port" tcp
                else
                    echo "${colors[r]}Некорректная подсеть.${colors[x]}"
                fi
                ;;
            4)
                echo "${colors[y]}ufw limit ограничивает число подключений с одного IP за короткое время (защита от перебора паролей).${colors[x]}"
                confirm "Применить limit к SSH TCP/$ssh_port?" "y" && ufw_limit_ssh
                ;;
            5) ufw status numbered | grep -E "${ssh_port}/tcp|SSH" ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

# --- Профили приложений ---
ufw_app_list() { ufw app list; }
ufw_app_info() {
    local app
    read -r -p "Название профиля: " app || return
    [ -n "$app" ] || return
    ufw app info "$app"
}
ufw_app_allow() {
    local app
    ufw app list
    read -r -p "Название профиля для разрешения: " app || return
    [ -n "$app" ] || return
    ufw_run "Профиль $app разрешён." "Ошибка." ufw allow "$app"
}
ufw_app_delete() {
    local app
    ufw status numbered
    read -r -p "Название профиля для удаления правила: " app || return
    [ -n "$app" ] || return
    ufw_run "Правило профиля $app удалено." "Ошибка." ufw delete allow "$app"
}
ufw_app_menu() {
    local c
    while true; do
        echo
        echo "${colors[g]}=== Профили приложений ===${colors[x]}"
        echo "1. ufw app list"
        echo "2. Информация о профиле"
        echo "3. Разрешить профиль"
        echo "4. Удалить правило профиля"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ufw_app_list ;;
            2) ufw_app_info ;;
            3) ufw_app_allow ;;
            4) ufw_app_delete ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

# --- Логирование ---
ufw_show_logging() { ufw status verbose | grep -i "Logging"; }
ufw_set_logging() {
    local lvl
    echo "Текущий уровень: $(ufw_show_logging)"
    echo "off low medium high full"
    read -r -p "Новый уровень логирования: " lvl || return
    [ -n "$lvl" ] || return
    case "$lvl" in
        off|low) ufw logging "$lvl" ;;
        medium|high|full)
            echo "${colors[y]}Внимание: уровень '$lvl' может создавать большой объём логов.${colors[x]}"
            confirm "Продолжить?" "n" && ufw logging "$lvl"
            ;;
        *) echo "${colors[r]}Неверный уровень.${colors[x]}"; return ;;
    esac
    echo "${colors[g]}[OK] Уровень логирования: $(ufw_show_logging)${colors[x]}"
}
ufw_logging_menu() {
    local c
    while true; do
        echo
        echo "${colors[g]}=== Логирование UFW ===${colors[x]}"
        ufw_show_logging
        echo "1. Изменить уровень логирования"
        echo "2. Показать последние записи UFW"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ufw_set_logging ;;
            2)
                if [ -f /var/log/ufw.log ]; then
                    tail -n 50 /var/log/ufw.log
                else
                    journalctl -k -n 50 --no-pager 2>/dev/null | grep -i UFW
                fi
                ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

# --- Политики по умолчанию ---
ufw_show_default_policies() { ufw status verbose | grep -i "Default:"; }
ufw_set_default_policies() {
    local which target pc policy
    echo "${colors[c]}Текущие политики:${colors[x]}"
    ufw_show_default_policies
    echo
    echo "1. Incoming"
    echo "2. Outgoing"
    echo "3. Routed"
    read -r -p "Что изменить (Enter — отмена): " which || return
    [ -n "$which" ] || return
    case "$which" in
        1) target="incoming" ;;
        2) target="outgoing" ;;
        3) target="routed" ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}"; return ;;
    esac
    echo "1. allow"
    echo "2. deny"
    echo "3. reject"
    read -r -p "Новая политика (Enter — отмена): " pc || return
    [ -n "$pc" ] || return
    case "$pc" in
        1) policy="allow" ;;
        2) policy="deny" ;;
        3) policy="reject" ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}"; return ;;
    esac
    if [ "$target" = "outgoing" ] && [ "$policy" != "allow" ]; then
        echo "${colors[r]}ВНИМАНИЕ: запрет исходящего трафика по умолчанию может нарушить работу сервера (обновления, DNS и т.д.).${colors[x]}"
        confirm_dangerous "Продолжить?" || return
    fi
    ufw_run "Политика $target установлена: $policy." "Не удалось изменить политику." ufw default "$policy" "$target"
}

# --- Расширенный конструктор правила ---
ufw_rule_builder() {
    echo "${colors[g]}=== Расширенный конструктор правила ===${colors[x]}"
    local action direction proto src dst sport dport iface comment a d p s ds cmd pattern_check

    echo "Действие: 1) ALLOW 2) DENY 3) REJECT 4) LIMIT"
    read -r -p "Выбор: " a || return 0
    [ -z "$a" ] && return 0
    case "$a" in
        1) action="allow" ;; 2) action="deny" ;; 3) action="reject" ;; 4) action="limit" ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}"; return ;;
    esac

    echo "Направление: 1) IN 2) OUT 3) ROUTE"
    read -r -p "Выбор: " d || return 0
    [ -z "$d" ] && return 0
    case "$d" in
        1) direction="in" ;; 2) direction="out" ;; 3) direction="route" ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}"; return ;;
    esac

    echo "Протокол: 1) TCP 2) UDP 3) ANY"
    read -r -p "Выбор: " p || return 0
    [ -z "$p" ] && return 0
    case "$p" in
        1) proto="tcp" ;; 2) proto="udp" ;; 3) proto="any" ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}"; return ;;
    esac

    echo "Source: 1) ANY 2) IP 3) CIDR"
    read -r -p "Выбор: " s || return 0
    [ -z "$s" ] && return 0
    case "$s" in
        1) src="any" ;;
        2) read -r -p "Source IP (Enter — отмена): " src || return 0; [ -n "$src" ] || return 0; { validate_ipv4 "$src" || validate_ipv6 "$src"; } || { echo "${colors[r]}Некорректный IP.${colors[x]}"; return; } ;;
        3) read -r -p "Source CIDR (Enter — отмена): " src || return 0; [ -n "$src" ] || return 0; validate_cidr "$src" || { echo "${colors[r]}Некорректный CIDR.${colors[x]}"; return; } ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}"; return ;;
    esac

    echo "Destination: 1) ANY 2) IP 3) CIDR"
    read -r -p "Выбор: " ds || return 0
    [ -z "$ds" ] && return 0
    case "$ds" in
        1) dst="any" ;;
        2) read -r -p "Destination IP (Enter — отмена): " dst || return 0; [ -n "$dst" ] || return 0; { validate_ipv4 "$dst" || validate_ipv6 "$dst"; } || { echo "${colors[r]}Некорректный IP.${colors[x]}"; return; } ;;
        3) read -r -p "Destination CIDR (Enter — отмена): " dst || return 0; [ -n "$dst" ] || return 0; validate_cidr "$dst" || { echo "${colors[r]}Некорректный CIDR.${colors[x]}"; return; } ;;
        *) echo "${colors[r]}Неверный выбор.${colors[x]}"; return ;;
    esac

    read -r -p "Source port (можно пусто): " sport || return 0
    if [ -n "$sport" ] && ! validate_port "$sport"; then echo "${colors[r]}Некорректный source port.${colors[x]}"; return; fi
    read -r -p "Destination port (можно пусто): " dport || return 0
    if [ -n "$dport" ] && ! validate_port "$dport"; then echo "${colors[r]}Некорректный destination port.${colors[x]}"; return; fi
    read -r -p "Interface (можно пусто): " iface || return 0
    read -r -p "Comment (можно пусто): " comment || return 0

    echo
    echo "${colors[y]}Будет добавлено правило:${colors[x]}"
    echo
    echo "$(echo "$action" | tr '[:lower:]' '[:upper:]') $(echo "$direction" | tr '[:lower:]' '[:upper:]') $(echo "$proto" | tr '[:lower:]' '[:upper:]')"
    echo "FROM ${src}${sport:+ PORT $sport}"
    echo "TO ${dst}${dport:+ PORT $dport}"
    [ -n "$iface" ] && echo "INTERFACE $iface"
    [ -n "$comment" ] && echo "COMMENT $comment"
    echo

    pattern_check="${dport:-$sport}"
    if [ -n "$pattern_check" ] && ufw_rule_exists "${pattern_check}/${proto}.*$(echo "$action" | tr '[:lower:]' '[:upper:]')"; then
        echo "${colors[y]}Возможно похожее правило уже существует. Проверьте 'ufw status' перед продолжением.${colors[x]}"
    fi

    confirm "Продолжить?" "y" || { echo "${colors[c]}Отменено.${colors[x]}"; return; }

    cmd=(ufw)
    if [ "$direction" = "route" ]; then
        cmd+=(route "$action")
        # Для route интерфейс задаётся как входящий (in on) и должен идти до from/to.
        [ -n "$iface" ] && cmd+=(in on "$iface")
    else
        cmd+=("$action" "$direction")
        [ -n "$iface" ] && cmd+=(on "$iface")
    fi
    [ "$proto" != "any" ] && cmd+=(proto "$proto")
    cmd+=(from "$src")
    [ -n "$sport" ] && cmd+=(port "$sport")
    cmd+=(to "$dst")
    [ -n "$dport" ] && cmd+=(port "$dport")
    [ -n "$comment" ] && cmd+=(comment "$comment")

    ufw_run "Правило добавлено." "Не удалось добавить правило." "${cmd[@]}"
}

# --- Резервная копия / восстановление UFW ---
ufw_backup() {
    mkdir -p "$UFW_BACKUP_DIR"
    local dest
    dest="$UFW_BACKUP_DIR/ufw_backup_$(date +%Y%m%d_%H%M%S)"
    local bn=1
    while [ -e "$dest" ]; do
        dest="$UFW_BACKUP_DIR/ufw_backup_$(date +%Y%m%d_%H%M%S)_${bn}"
        bn=$((bn + 1))
    done
    mkdir -p "$dest"
    if cp -p /etc/ufw/user.rules /etc/ufw/user6.rules /etc/ufw/before.rules /etc/ufw/after.rules "$dest/" 2>/dev/null; then
        prune_backup_dirs "$UFW_BACKUP_DIR" "ufw_backup_*"
        # Политики и параметры forwarding живут не в rules-файлах.
        cp -p /etc/default/ufw "$dest/default_ufw" 2>/dev/null || true
        cp -p /etc/ufw/sysctl.conf "$dest/sysctl.conf" 2>/dev/null || true
        echo "${colors[g]}[OK] Резервная копия UFW создана: $dest${colors[x]}"
    else
        echo "${colors[r]}[ERROR] Не удалось создать полную резервную копию.${colors[x]}"
    fi
}

ufw_restore() {
    local backups=() i=1 b num chosen
    if [ ! -d "$UFW_BACKUP_DIR" ] || [ -z "$(ls -A "$UFW_BACKUP_DIR" 2>/dev/null)" ]; then
        echo "${colors[c]}Резервные копии не найдены.${colors[x]}"
        return
    fi
    backups=("$UFW_BACKUP_DIR"/*)
    for b in "${backups[@]}"; do
        echo "$i. $(basename "$b")"
        ((i++))
    done
    read -r -p "Номер резервной копии для восстановления: " num || return
    [ -n "$num" ] || return
    if [[ ! "$num" =~ ^[0-9]+$ ]] || [ "$num" -lt 1 ] || [ "$num" -gt "${#backups[@]}" ]; then
        echo "${colors[r]}Неверный номер.${colors[x]}"
        return
    fi
    chosen="${backups[$((num - 1))]}"
    if [ "$running_via_ssh" -eq 1 ]; then
        echo "${colors[y]}ВНИМАНИЕ: восстановление правил UFW из резервной копии может закрыть текущий доступ по SSH, если в бэкапе не было правила для порта $ssh_port.${colors[x]}"
    fi
    confirm_dangerous "Восстановить правила UFW из $chosen?" || return
    cp -p "$chosen"/*.rules /etc/ufw/ 2>/dev/null
    [ -f "$chosen/default_ufw" ] && cp -p "$chosen/default_ufw" /etc/default/ufw
    [ -f "$chosen/sysctl.conf" ] && cp -p "$chosen/sysctl.conf" /etc/ufw/sysctl.conf
    ufw_run "Правила восстановлены и перезагружены." "Не удалось перезагрузить UFW после восстановления." ufw reload
}

ufw_backup_menu() {
    local c
    while true; do
        echo
        echo "${colors[g]}=== Резервная копия / восстановление UFW ===${colors[x]}"
        echo "1. Создать backup UFW"
        echo "2. Показать существующие backup"
        echo "3. Восстановить backup"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ufw_backup ;;
            2) [ -d "$UFW_BACKUP_DIR" ] && ls -1 "$UFW_BACKUP_DIR" || echo "${colors[c]}Нет резервных копий.${colors[x]}" ;;
            3) ufw_restore ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

