
# =========================================================
# 10. НАСТРОЙКА FAIL2BAN
# =========================================================
setup_fail2ban() {
    echo "${colors[g]}Установка и настройка fail2ban${colors[x]}"
    local local_jail="/etc/fail2ban/jail.local"
    local local_jail_d="/etc/fail2ban/jail.d"

    if ! command -v fail2ban-client >/dev/null 2>&1; then
        echo "${colors[r]}Fail2ban не найден в системе.${colors[x]}"
        if confirm "${colors[y]}Установить fail2ban?${colors[x]}" "n"; then
            echo "${colors[y]}Устанавливаем fail2ban...${colors[x]}"
            if apt_get update && apt_get install -y fail2ban; then
                if ! command -v fail2ban-client >/dev/null 2>&1; then
                    echo "${colors[r]}Ошибка: fail2ban не установлен после выполнения команды.${colors[x]}"
                    return 1
                fi
                echo "${colors[g]}Fail2ban успешно установлен.${colors[x]}"
                local installed_version
                installed_version="$(dpkg-query -W -f='${Version}' fail2ban 2>/dev/null)"
                echo "${colors[g]}Версия Fail2Ban: ${installed_version:-неизвестна}${colors[x]}"
            else
                echo "${colors[r]}Ошибка при установке fail2ban.${colors[x]}"
                return 1
            fi
        else
            echo "${colors[c]}Установка отменена пользователем.${colors[x]}"
            return 0
        fi
    else
        echo "${colors[g]}Fail2ban обнаружен в системе.${colors[x]}"
    fi

    get_all_protected_ports() {
        local ports_list=""
        [ -f "$local_jail" ] && ports_list+="$(grep -E "^port\s*=" "$local_jail" 2>/dev/null | cut -d'=' -f2 | tr -d ' ')"$'\n'
        if [ -d "$local_jail_d" ]; then
            for conf in "$local_jail_d"/*.conf; do
                [ -f "$conf" ] || continue
                ports_list+="$(grep -E "^port\s*=" "$conf" 2>/dev/null | cut -d'=' -f2 | tr -d ' ')"$'\n'
            done
        fi
        echo "$ports_list" | tr ',' '\n' | grep -E '^[0-9]+$' | sort -u
    }

    check_port_conflicts() {
        local new_ports="$1"
        local existing_ports
        existing_ports=$(get_all_protected_ports)
        local conflicts=""
        for port in $(echo "$new_ports" | tr ',' '\n'); do
            if echo "$existing_ports" | grep -qx "$port"; then
                conflicts+="$port "
            fi
        done
        echo "$conflicts"
    }

    find_rule_by_port() {
        local search_port="$1"
        local found_file=""
        if [ -d "$local_jail_d" ]; then
            for conf in "$local_jail_d"/*.conf; do
                [ -f "$conf" ] || continue
                local ports
                ports=$(grep -E "^port\s*=" "$conf" 2>/dev/null | cut -d'=' -f2 | tr -d ' ')
                if echo "$ports" | tr ',' '\n' | grep -qx "$search_port"; then
                    found_file="$conf"
                    break
                fi
            done
        fi
        if [ -z "$found_file" ] && [ -f "$local_jail" ]; then
            local ports
            ports=$(grep -E "^port\s*=" "$local_jail" 2>/dev/null | cut -d'=' -f2 | tr -d ' ')
            if echo "$ports" | tr ',' '\n' | grep -qx "$search_port"; then
                found_file="$local_jail"
            fi
        fi
        echo "$found_file"
    }


    # Пользовательские jail-секции. Пакетные defaults и общие [DEFAULT] не предлагаем удалять.
    list_custom_jail_sections() {
        local file
        while IFS= read -r file; do
            [ -f "$file" ] || continue
            case "$(basename "$file")" in defaults*.conf|99-setup-sshd-journal.local) continue ;; esac
            awk '/^[[:space:]]*\[[^]]+\][[:space:]]*$/ {
                section = $0
                gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", section)
                if (section != "DEFAULT" && section != "") print section
            }' "$file" | while IFS= read -r section; do
                printf '%s\t%s\n' "$file" "$section"
            done
        done < <(printf '%s\n' "$local_jail" "$local_jail_d"/*.conf)
    }

    jail_section_value() {
        local file="$1" jail="$2" key="$3"
        awk -v target="[$jail]" -v key="$key" '
            /^[[:space:]]*\[[^]]+\][[:space:]]*$/ {
                in_section = ($0 == target)
                next
            }
            in_section && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
                sub(/^[^=]*=[[:space:]]*/, "")
                sub(/[[:space:]]+#.*$/, "")
                print
                exit
            }
        ' "$file"
    }

    remove_jail_section() {
        local file="$1" jail="$2" temp
        temp=$(mktemp "${file}.tmp.XXXXXX") || return 1
        if ! awk -v target="[$jail]" '
                function trim(value) {
                    sub(/^[[:space:]]+/, "", value)
                    sub(/[[:space:]]+$/, "", value)
                    return value
                }
                /^[[:space:]]*\[[^]]+\][[:space:]]*$/ {
                    skip = (trim($0) == target)
                    if (skip) { removed = 1; next }
                }
                !skip { print }
                END { if (!removed) exit 3 }
            ' "$file" > "$temp"; then
            rm -f "$temp"
            return 1
        fi
        chmod --reference="$file" "$temp" &&
            mv -f "$temp" "$file" || { rm -f "$temp"; return 1; }
        return 0
    }

    # Удалить не файл целиком, а только jail-секции, где задан этот порт.
    # Иначе порт в jail.local уносил бы вместе с собой все остальные правила.
    remove_jail_for_port() {
        local file="$1" port="$2" removed=0 f section ports
        while IFS=$'\t' read -r f section; do
            [ "$f" = "$file" ] || continue
            ports=$(jail_section_value "$file" "$section" port | tr ',' ' ')
            if printf '%s\n' " $ports " | grep -qw -- "$port"; then
                remove_jail_section "$file" "$section" && removed=1
            fi
        done < <(list_custom_jail_sections)
        if [ "$removed" -eq 0 ]; then
            echo "${colors[y]}Порт $port задан в $file вне пользовательской секции — удалите правило вручную.${colors[x]}"
        fi
        return 0
    }

    mkdir -p "$local_jail_d"

    if [ ! -f "$local_jail" ]; then
        {
            echo "[DEFAULT]"
            echo "bantime  = 10h"
            echo "findtime  = 20m"
            echo "maxretry = 5"
            echo "ignoreip = 127.0.0.1/8 ::1"
        } > "$local_jail"
        echo "${colors[g]}Создан базовый конфиг: $local_jail${colors[x]}"
    fi

    # Debian/Ubuntu may not create /var/log/auth.log; use journald for SSH.
    # .local files are parsed after jail.local and package defaults.
    local sshd_override="${local_jail_d}/99-setup-sshd-journal.local"
    cat > "$sshd_override" <<'FAIL2BAN_SSHD_OVERRIDE'
[sshd]
backend = systemd
logpath =
FAIL2BAN_SSHD_OVERRIDE
    chmod 644 "$sshd_override"

    if ! systemctl is-active --quiet fail2ban; then
        if ! systemctl start fail2ban; then
            echo "${colors[r]}Не удалось запустить Fail2Ban после подготовки конфигурации.${colors[x]}"
            journalctl -u fail2ban -n 20 --no-pager
            return 1
        fi
    fi
    local fail2ban_ready=false
    for _ in {1..10}; do
        if systemctl is-active --quiet fail2ban && fail2ban-client ping >/dev/null 2>&1; then
            fail2ban_ready=true
            break
        fi
        sleep 1
    done
    if [ "$fail2ban_ready" != true ]; then
        echo "${colors[r]}Fail2Ban не запустился с подготовленной конфигурацией.${colors[x]}"
        journalctl -u fail2ban -n 20 --no-pager
        return 1
    fi

    while true; do
        menu_break
        local fail2ban_version
        fail2ban_version="$(fail2ban-client version)"
        echo "${colors[y]}=== Управление Fail2Ban ===${colors[x]}"
        echo "${colors[g]}Текущая версия: ${colors[r]}$fail2ban_version${colors[x]}"
        echo ""
        echo "${colors[c]}Правила в файлах конфигурации:${colors[x]}"
        local has_rules=false
        if [ -f "$local_jail" ]; then
            local jail_ports
            jail_ports=$(grep -E "^port\s*=" "$local_jail" 2>/dev/null | cut -d'=' -f2 | tr -d ' ')
            if [ -n "$jail_ports" ]; then
                echo "  - jail.local: порты $jail_ports"
                has_rules=true
            fi
        fi
        if [ -d "$local_jail_d" ]; then
            for conf in "$local_jail_d"/*.conf; do
                [ -f "$conf" ] || continue
                local conf_name; conf_name=$(basename "$conf")
                local conf_ports
                conf_ports=$(grep -E "^port\s*=" "$conf" 2>/dev/null | cut -d'=' -f2 | tr -d ' ')
                if [ -n "$conf_ports" ]; then
                    echo "  - $conf_name: порты $conf_ports"
                    has_rules=true
                fi
            done
        fi
        if [ -d "$local_jail_d" ]; then
            local jail_id filter_id
            for conf in "$local_jail_d"/*.conf; do
                [ -f "$conf" ] || continue
                jail_id=$(awk '/^\[.*\]$/ && $0 != "[DEFAULT]" {gsub(/^\[|\]$/, ""); print; exit}' "$conf")
                [ -n "$jail_id" ] || continue
                filter_id=$(awk -F= '/^[[:space:]]*filter[[:space:]]*=/ {sub(/^[^=]*=/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print; exit}' "$conf")
                [ -n "$filter_id" ] || filter_id="$jail_id"
                if [ ! -f "/etc/fail2ban/filter.d/${filter_id}.conf" ]; then
                    echo "  ! $conf: отсутствует фильтр /etc/fail2ban/filter.d/${filter_id}.conf"
                fi
            done
        fi
        [ "$has_rules" = false ] && echo "  (нет правил)"
        echo ""
        echo "${colors[y]}Выберите действие:${colors[x]}"
        echo "1) Добавить новое правило для порта/сервиса"
        echo "2) Удалить правило"
        echo "3) Перезапустить Fail2Ban"
        echo "4) Просмотреть журнал jail"
        echo "5) Проверить настройки CommuniGate"
        echo "6) Выйти в главное меню"
        echo ""
        read -r -p "Ваш выбор (Enter — назад): " action_choice || return 0
        [ -z "$action_choice" ] && return 0

        case $action_choice in
            1)
                echo ""
                echo "${colors[c]}Добавить новое правило для:${colors[x]}"
                echo "1) SSH (порт $ssh_port)"
                echo "2) Web (80, 443)"
                echo "3) Почта (25, 465, 587)"
                echo "4) CommuniGate Pro (WebAdmin 8010 / Webmail 8100 / свой порт)"
                echo "5) Ввести порт вручную"
                read -r -p "Выберите вариант (1-5, Enter — отмена): " port_choice || continue
                [ -n "$port_choice" ] || continue
                local jail_name="" jail_filter="" jail_port="" jail_log="" jail_backend="polling" setup_communigate=0 cg_service="" cg_choice="" cg_custom_type=""
                local cg_filter_action="" cg_watcher_script_action="" cg_watcher_unit_action=""
                case $port_choice in
                    # SSH may be logged to journald without /var/log/auth.log.
                    1) jail_name="sshd"; jail_filter="sshd"; jail_port="$ssh_port"; jail_backend="systemd" ;;
                    2)
                        jail_name="webserver-auth"
                        jail_port="80,443"
                        # Определяем активный веб-сервер для правильного пути к логу
                        if command -v angie &>/dev/null; then
                            jail_filter="nginx-http-auth"
                            jail_log="/var/log/angie/error.log"
                        elif command -v nginx &>/dev/null; then
                            jail_filter="nginx-http-auth"
                            jail_log="/var/log/nginx/error.log"
                        elif command -v apache2 &>/dev/null; then
                            jail_filter="apache-auth"
                            jail_log="/var/log/apache2/error.log"
                        else
                            jail_filter=""
                            jail_log=""
                        fi
                        ;;
                    3) jail_name="postfix"; jail_filter="postfix"; jail_port="25,465,587"; jail_log="/var/log/mail.log" ;;
                    4)
                        echo "1) WebAdmin (HTTPA), порт по умолчанию 8010"
                        echo "2) Веб-интерфейс почты (HTTPU), порт по умолчанию 8100"
                        echo "3) Пользовательский порт"
                        read -r -p "Выберите интерфейс (1-3, Enter — отмена): " cg_choice || continue
                        [ -n "$cg_choice" ] || continue
                        case "$cg_choice" in
                            1)
                                cg_service="HTTPA"
                                read -r -p "Порт WebAdmin (Enter: 8010): " jail_port || continue
                                [ -z "$jail_port" ] && jail_port="8010"
                                ;;
                            2)
                                cg_service="HTTPU"
                                read -r -p "Порт веб-интерфейса почты (Enter: 8100): " jail_port || continue
                                [ -z "$jail_port" ] && jail_port="8100"
                                ;;
                            3)
                                read -r -p "Введите порт CommuniGate (Enter — отмена): " jail_port || continue
                                [ -n "$jail_port" ] || continue
                                echo "1) WebAdmin (HTTPA)"
                                echo "2) Веб-интерфейс почты (HTTPU)"
                                read -r -p "Какой интерфейс работает на этом порту (1-2): " cg_custom_type || continue
                                case "$cg_custom_type" in
                                    1) cg_service="HTTPA" ;;
                                    2) cg_service="HTTPU" ;;
                                    *) cg_service="" ;;
                                esac
                                ;;
                            *) cg_service="" ;;
                        esac
                        if [ -z "$cg_service" ] || ! validate_port "$jail_port"; then
                            echo "${colors[r]}Нужно выбрать тип интерфейса и указать порт от 1 до 65535.${colors[x]}"
                            read -r -p "Нажмите Enter для продолжения..."
                            continue
                        fi
                        jail_name="communigate-${cg_service,,}-${jail_port}"
                        jail_filter="communigate-${cg_service,,}-current-day"
                        jail_log="/var/CommuniGate/SystemLogs/$(date +%F).log"
                        setup_communigate=1
                        ;;
                    5)
                        read -r -p "Введите имя правила (латиница, напр. myapp; Enter — отмена): " jail_name || continue
                        [ -n "$jail_name" ] || continue
                        read -r -p "Введите порт(ы) через запятую: " jail_port || continue
                        [ -n "$jail_port" ] || continue
                        read -r -p "Путь к логу (напр. /var/log/syslog): " jail_log || continue
                        [ -z "$jail_log" ] && jail_log="/var/log/syslog"
                        read -r -p "Имя фильтра Fail2Ban (без .conf): " jail_filter || continue
                        [ -z "$jail_filter" ] && jail_filter="$jail_name"
                        jail_filter="${jail_filter%.conf}"
                        ;;
                esac

                if [ -z "$jail_name" ] || [ -z "$jail_filter" ] || [ -z "$jail_port" ]; then
                    if [ "$port_choice" = "2" ] && [ -z "$jail_filter" ]; then
                        echo "${colors[r]}Веб-сервер (nginx / apache2 / angie) не найден в системе.${colors[x]}"
                        echo "${colors[y]}Установите веб-сервер (пункт 11 LAMP/LEMP) и повторите, либо добавьте своё правило вручную.${colors[x]}"
                    else
                        echo "${colors[r]}Не удалось определить имя правила, фильтр или порт.${colors[x]}"
                    fi
                    read -r -p "Нажмите Enter для продолжения..."
                    continue
                fi
                if ! [[ "$jail_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] ||
                    ! [[ "$jail_filter" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
                    echo "${colors[r]}Имя правила и фильтра должны содержать только латинские буквы, цифры, точку, дефис или подчёркивание.${colors[x]}"
                    read -r -p "Нажмите Enter для продолжения..."
                    continue
                fi



                if [ "$setup_communigate" -eq 1 ]; then
                    if [ ! -f "$jail_log" ]; then
                        echo "${colors[r]}Не найден текущий дневной лог CommuniGate: $jail_log${colors[x]}"
                        read -r -p "Нажмите Enter для продолжения..."
                        continue
                    fi
                    local filter_file="/etc/fail2ban/filter.d/$jail_filter.conf" filter_temp
                    if [ ! -f "$filter_file" ]; then
                        cg_filter_action="создан"
                        filter_temp=$(mktemp "${filter_file}.tmp.XXXXXX") || {
                            echo "${colors[r]}Не удалось создать временный файл фильтра CommuniGate.${colors[x]}"
                            read -r -p "Нажмите Enter для продолжения..."
                            continue
                        }
                        {
                            printf '%s\n' '[Definition]'
                            printf '%s\n' "# CommuniGate $cg_service login failures"
                            printf '%s\n' 'datepattern = ^%H:%M:%S\.%f'
                            printf '%s\n' "failregex = ^\\s*\\d{2}:\\d{2}:\\d{2}\\.\\d{3}\\s+\\d+\\s+$cg_service-\\d+\\(\\[<HOST>\\]:\\d+\\)\\s+failed to login as .+\\. Error Code=.*$"
                            printf '%s\n' 'ignoreregex ='
                        } > "$filter_temp" && chmod 644 "$filter_temp" && mv -f "$filter_temp" "$filter_file" || {
                            rm -f "$filter_temp"
                            echo "${colors[r]}Не удалось установить фильтр CommuniGate $cg_service.${colors[x]}"
                            read -r -p "Нажмите Enter для продолжения..."
                            continue
                        }
                        echo "${colors[g]}Создан фильтр $filter_file${colors[x]}"
                    else
                        cg_filter_action="уже существовал, используется"
                    fi
                fi

                if [ ! -f "/etc/fail2ban/filter.d/$jail_filter.conf" ]; then
                    echo "${colors[r]}Фильтр не найден: /etc/fail2ban/filter.d/$jail_filter.conf${colors[x]}"
                    echo "${colors[y]}Правило не создано. Создайте фильтр или укажите существующий.${colors[x]}"
                    read -r -p "Нажмите Enter для продолжения..."
                    continue
                fi
                if [ "$jail_backend" != "systemd" ] && ! compgen -G "$jail_log" >/dev/null; then
                    echo "${colors[r]}Файл лога не найден: $jail_log${colors[x]}"
                    echo "${colors[y]}Правило не создано. Укажите существующий лог или выберите backend systemd для журнала systemd.${colors[x]}"
                    read -r -p "Нажмите Enter для продолжения..."
                    continue
                fi

                if [ "$setup_communigate" -eq 1 ]; then
                    local watcher_script="/usr/local/sbin/fail2ban-communigate-logwatch"
                    local watcher_unit="/etc/systemd/system/fail2ban-communigate-logwatch.service"
                    if [ -f "$watcher_script" ]; then
                        backup_file "$watcher_script" >/dev/null
                        cg_watcher_script_action="обновлён"
                    else
                        cg_watcher_script_action="создан"
                    fi
                    if [ -f "$watcher_unit" ]; then
                        backup_file "$watcher_unit" >/dev/null
                        cg_watcher_unit_action="обновлён"
                    else
                        cg_watcher_unit_action="создан"
                    fi
                    cat > "$watcher_script" <<'COMMUNIGATE_WATCHER'
#!/bin/bash
log_dir="/var/CommuniGate/SystemLogs"
while true; do
    current_log="${log_dir}/$(date +%F).log"
    active_jails=$(fail2ban-client status 2>/dev/null | sed -n 's/^[[:space:]]*Jail list:[[:space:]]*//p' | tr ',' '\n')
    while IFS= read -r jail_name; do
        jail_name="$(printf '%s' "$jail_name" | xargs)"
        case "$jail_name" in
            communigate-httpa-*|communigate-httpu-*|communigate-webadmin) ;;
            *) continue ;;
        esac
        monitored=$(fail2ban-client get "$jail_name" logpath 2>/dev/null || true)
        mapfile -t watched_logs < <(printf '%s\n' "$monitored" | grep -oE '/var/CommuniGate/SystemLogs/[0-9]{4}-[0-9]{2}-[0-9]{2}\.log' | sort -u)
        for watched_log in "${watched_logs[@]}"; do
            if [ "$watched_log" != "$current_log" ] || [ ! -f "$current_log" ]; then
                fail2ban-client set "$jail_name" dellogpath "$watched_log" >/dev/null 2>&1 || true
            fi
        done
        if [ -f "$current_log" ] && ! printf '%s\n' "${watched_logs[@]}" | grep -Fqx -- "$current_log"; then
            # Newly created daily log: read records written since midnight.
            fail2ban-client set "$jail_name" addlogpath "$current_log" >/dev/null 2>&1 || true
        fi
    done <<< "$active_jails"
    sleep 10
done
COMMUNIGATE_WATCHER
                    if [ $? -ne 0 ] || ! chmod 755 "$watcher_script"; then
                        echo "${colors[r]}Не удалось установить наблюдатель смены дневного лога.${colors[x]}"
                        read -r -p "Нажмите Enter для продолжения..."
                        continue
                    fi
                    cat > "$watcher_unit" <<'COMMUNIGATE_UNIT'
[Unit]
Description=Watch current CommuniGate Pro log for Fail2Ban
After=fail2ban.service
Wants=fail2ban.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/fail2ban-communigate-logwatch
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
COMMUNIGATE_UNIT
                fi

                if [ -n "$jail_port" ]; then
                    local conflicts
                    conflicts=$(check_port_conflicts "$jail_port")
                    if [ -n "$conflicts" ]; then
                        echo ""
                        echo "${colors[r]}ВНИМАНИЕ: Обнаружены конфликты портов!${colors[x]}"
                        echo "Следующие порты уже защищены:"
                        for conflict_port in $conflicts; do
                            local conflict_file
                            conflict_file=$(find_rule_by_port "$conflict_port")
                            echo "  - Порт $conflict_port в файле: ${conflict_file:-unknown}"
                        done
                        echo ""
                        echo "${colors[y]}Выберите действие:${colors[x]}"
                        echo "1) Заменить старое правило (удалить конфликтующее)"
                        echo "2) Добавить всё равно (риск конфликта)"
                        echo "3) Отменить"
                        read -r -p "Ваш выбор (Enter — отмена): " conflict_choice || { continue; }
                        case $conflict_choice in
                            1)
                                for conflict_port in $conflicts; do
                                    local conflict_file
                                    conflict_file=$(find_rule_by_port "$conflict_port")
                                    if [ -n "$conflict_file" ] && [ -f "$conflict_file" ]; then
                                        echo "${colors[c]}Удаляем правило с портом $conflict_port: $conflict_file${colors[x]}"
                                        backup_file "$conflict_file" >/dev/null 2>&1 || true
                                        remove_jail_for_port "$conflict_file" "$conflict_port"
                                        if ! grep -qE '^[[:space:]]*\[[^]]+\]' "$conflict_file" 2>/dev/null; then
                                            rm -f "$conflict_file"
                                        fi
                                    fi
                                done
                                echo "${colors[g]}Конфликтующие правила удалены.${colors[x]}"
                                ;;
                            2) echo "${colors[r]}Добавляем с риском конфликта.${colors[x]}" ;;
                            3)
                                echo "${colors[c]}Отмена.${colors[x]}"
                                read -r -p "Нажмите Enter для продолжения..."
                                continue
                                ;;
                        esac
                    fi
                fi

                local rule_file="${local_jail_d}/${jail_name}.conf"
                [ -f "$rule_file" ] && backup_file "$rule_file" >/dev/null 2>&1 || true
                {
                    echo "[${jail_name}]"
                    echo "enabled = true"
                    echo "filter = $jail_filter"
                    echo "port = $jail_port"
                    if [ "$jail_backend" = "systemd" ]; then
                        # Empty value overrides the file path inherited from jail.conf.
                        echo "logpath ="
                    elif [ -n "$jail_log" ]; then
                        if [ "$setup_communigate" -eq 1 ]; then
                            echo "logpath = $jail_log tail"
                        else
                            echo "logpath = $jail_log"
                        fi
                    fi
                    echo "backend = $jail_backend"
                    echo "maxretry = 5"
                    echo "bantime = 10h"
                } > "$rule_file"
                echo "${colors[g]}Правило создано: $rule_file${colors[x]}"
                if [ "$setup_communigate" -eq 1 ]; then
                    echo "Дополнительные файлы обработки CommuniGate:"
                    echo "  Фильтр ($cg_filter_action): /etc/fail2ban/filter.d/$jail_filter.conf"
                    echo "  Скрипт переключения дневного лога ($cg_watcher_script_action): /usr/local/sbin/fail2ban-communigate-logwatch"
                    echo "  Systemd-служба ($cg_watcher_unit_action): /etc/systemd/system/fail2ban-communigate-logwatch.service"
                    echo "  Текущий дневной лог: $jail_log"
                fi
                echo ""
                cat "$rule_file"
                echo ""

                if confirm "${colors[y]}Применить и перезапустить fail2ban?${colors[x]}" "y"; then
                    if ! fail2ban-client reload; then
                        echo "${colors[r]}Не удалось перечитать конфигурацию Fail2Ban.${colors[x]}"
                    else
                        sleep 2
                        if systemctl is-active --quiet fail2ban &&
                            fail2ban-client status "$jail_name" >/dev/null 2>&1; then
                            echo "${colors[g]}Jail $jail_name активен.${colors[x]}"
                            fail2ban-client status "$jail_name"
                            if [ "$setup_communigate" -eq 1 ]; then
                                if systemctl daemon-reload && systemctl enable --now fail2ban-communigate-logwatch.service; then
                                    echo "${colors[g]}Наблюдатель текущего дневного лога включён.${colors[x]}"
                                else
                                    echo "${colors[r]}Jail активен, но не удалось включить наблюдатель смены дневного лога.${colors[x]}"
                                fi
                            fi
                        else
                            echo "${colors[r]}Fail2Ban принял reload, но jail '$jail_name' не активен.${colors[x]}"
                            echo "${colors[y]}Проверьте фильтр и конфигурацию; текущие активные jail:${colors[x]}"
                            fail2ban-client status 2>/dev/null || true
                        fi
                    fi
                else
                    echo "${colors[r]}Конфигурация не применена.${colors[x]}"
                fi
                read -r -p "Нажмите Enter для продолжения..."
                ;;

            2)
                local all_rule_entries=()
                mapfile -t all_rule_entries < <(list_custom_jail_sections)
                if [ "${#all_rule_entries[@]}" -eq 0 ]; then
                    echo "${colors[r]}Пользовательские jail-правила не найдены.${colors[x]}"
                    read -r -p "Нажмите Enter для продолжения..."
                    continue
                fi
                echo ""
                echo "${colors[c]}Выберите пользовательское правило для удаления:${colors[x]}"
                local entry_file entry_jail
                for i in "${!all_rule_entries[@]}"; do
                    IFS=$'\t' read -r entry_file entry_jail <<< "${all_rule_entries[$i]}"
                    echo "  $((i + 1))) $entry_file [$entry_jail]"
                done
                echo "  0) Отмена"
                read -r -p "Введите номер (Enter — отмена): " del_choice || continue
                if [ -z "$del_choice" ]; then
                    echo "${colors[c]}Отменено.${colors[x]}"
                elif [[ "$del_choice" =~ ^[0-9]+$ ]] && [ "$del_choice" -ge 1 ] && [ "$del_choice" -le "${#all_rule_entries[@]}" ]; then
                    IFS=$'\t' read -r del_file del_jail <<< "${all_rule_entries[$((del_choice - 1))]}"
                    echo "${colors[y]}Будет удалена только секция [$del_jail] из файла:${colors[x]}"
                    echo "$del_file"
                    if confirm "${colors[r]}Продолжить удаление?${colors[x]}" "n"; then
                        if remove_jail_section "$del_file" "$del_jail"; then
                            echo "${colors[g]}Секция [$del_jail] удалена.${colors[x]}"
                            if ! grep -qE '^[[:space:]]*\[[^]]+\]' "$del_file" 2>/dev/null; then
                                rm -f "$del_file"
                                echo "${colors[c]}Файл $del_file больше не содержит секций и удалён.${colors[x]}"
                            fi
                            if confirm "${colors[y]}Перезапустить Fail2Ban сейчас?${colors[x]}" "y"; then
                                if systemctl restart fail2ban && systemctl is-active --quiet fail2ban; then
                                    echo "${colors[g]}Fail2Ban перезапущен.${colors[x]}"
                                    fail2ban-client status 2>/dev/null || true
                                else
                                    echo "${colors[r]}Не удалось перезапустить Fail2Ban; проверьте конфигурацию.${colors[x]}"
                                    journalctl -u fail2ban -n 20 --no-pager
                                fi
                            fi
                        else
                            echo "${colors[r]}Не удалось удалить секцию.${colors[x]}"
                        fi
                    else
                        echo "${colors[c]}Удаление отменено.${colors[x]}"
                    fi
                else
                    echo "${colors[c]}Удаление отменено или указан неверный номер.${colors[x]}"
                fi
                read -r -p "Нажмите Enter для продолжения..."
                ;;
            3)
                if systemctl restart fail2ban && systemctl is-active --quiet fail2ban; then
                    echo "${colors[g]}Fail2Ban перезапущен.${colors[x]}"
                    fail2ban-client status 2>/dev/null || true
                else
                    echo "${colors[r]}Не удалось перезапустить Fail2Ban.${colors[x]}"
                    journalctl -u fail2ban -n 20 --no-pager
                fi
                read -r -p "Нажмите Enter для продолжения..."
                ;;

            4)
                local all_rule_entries=() entry_file entry_jail selected_jail configured_logpath
                mapfile -t all_rule_entries < <(list_custom_jail_sections)
                if [ "${#all_rule_entries[@]}" -eq 0 ]; then
                    echo "${colors[y]}Пользовательские jail-конфиги не найдены.${colors[x]}"
                    read -r -p "Нажмите Enter для продолжения..."
                    continue
                fi
                echo ""
                echo "${colors[c]}Выберите jail для просмотра его лога:${colors[x]}"
                for i in "${!all_rule_entries[@]}"; do
                    IFS=$'\t' read -r entry_file entry_jail <<< "${all_rule_entries[$i]}"
                    echo "  $((i + 1))) [$entry_jail] — $entry_file"
                done
                echo "  0) Отмена"
                read -r -p "Введите номер (Enter — отмена): " jail_choice || continue
                if [ -z "$jail_choice" ]; then
                    echo "${colors[c]}Отменено.${colors[x]}"
                elif [[ "$jail_choice" =~ ^[0-9]+$ ]] && [ "$jail_choice" -ge 1 ] && [ "$jail_choice" -le "${#all_rule_entries[@]}" ]; then
                    IFS=$'\t' read -r entry_file selected_jail <<< "${all_rule_entries[$((jail_choice - 1))]}"
                    configured_logpath=$(awk -v target="[$selected_jail]" '
                        /^[[:space:]]*\[[^]]+\][[:space:]]*$/ {
                            in_section = ($0 == target)
                            next
                        }
                        in_section && /^[[:space:]]*logpath[[:space:]]*=/ {
                            sub(/^[^=]*=[[:space:]]*/, "")
                            print
                            exit
                        }
                    ' "$entry_file")
                    echo ""
                    echo "${colors[y]}Последние строки лога для [$selected_jail]:${colors[x]}"
                    if [ -n "$configured_logpath" ] && [[ "$configured_logpath" != *'$('* ]]; then
                        local matched_log=0 log_file
                        while IFS= read -r log_file; do
                            [ -f "$log_file" ] || continue
                            matched_log=1
                            echo "--- $log_file ---"
                            tail -n 50 -- "$log_file"
                        done < <(compgen -G "$configured_logpath" || true)
                        if [ "$matched_log" -eq 0 ]; then
                            echo "${colors[r]}Файл лога не найден или недоступен: $configured_logpath${colors[x]}"
                        fi
                    else
                        echo "${colors[y]}В конфиге нет явного logpath. События самого Fail2Ban для этого jail:${colors[x]}"
                        journalctl -u fail2ban --no-pager -n 500 2>/dev/null |
                            grep -F "[$selected_jail]" | tail -n 50 ||
                            echo "${colors[y]}Записи для этого jail не найдены в журнале Fail2Ban.${colors[x]}"
                    fi
                else
                    echo "${colors[c]}Просмотр отменён.${colors[x]}"
                fi
                read -r -p "Нажмите Enter для продолжения..."
                ;;
            5)
                local all_rule_entries=() entry_file entry_jail cg_found=0 cg_today_log="/var/CommuniGate/SystemLogs/$(date +%F).log"
                local cg_filter cg_port cg_logpath cg_backend cg_enabled cg_status cg_monitored cg_monitored_paths cg_stale_paths cg_watcher_enabled
                mapfile -t all_rule_entries < <(list_custom_jail_sections)
                echo ""
                echo "${colors[c]}Проверка правил CommuniGate:${colors[x]}"
                for i in "${!all_rule_entries[@]}"; do
                    IFS=$'\t' read -r entry_file entry_jail <<< "${all_rule_entries[$i]}"
                    case "$entry_jail" in
                        communigate-httpa-*|communigate-httpu-*|communigate-webadmin) ;;
                        *) continue ;;
                    esac
                    cg_found=1
                    cg_filter=$(jail_section_value "$entry_file" "$entry_jail" filter)
                    cg_port=$(jail_section_value "$entry_file" "$entry_jail" port)
                    cg_logpath=$(jail_section_value "$entry_file" "$entry_jail" logpath)
                    cg_backend=$(jail_section_value "$entry_file" "$entry_jail" backend)
                    cg_enabled=$(jail_section_value "$entry_file" "$entry_jail" enabled)
                    echo ""
                    echo "Jail: [$entry_jail]"
                    echo "  Конфигурация: $entry_file"
                    echo "  Включён в конфиге: ${cg_enabled:-не указано}"
                    echo "  Порт: ${cg_port:-не указан}"
                    echo "  Фильтр: ${cg_filter:-не указан}"
                    echo "  Backend: ${cg_backend:-не указан}"
                    echo "  Logpath в конфиге: ${cg_logpath:-не указан}"
                    if [ -n "$cg_filter" ] && [ -f "/etc/fail2ban/filter.d/${cg_filter}.conf" ]; then
                        echo "  Файл фильтра: /etc/fail2ban/filter.d/${cg_filter}.conf (найден)"
                    else
                        echo "  ${colors[r]}Файл фильтра отсутствует.${colors[x]}"
                    fi
                    if [[ "$cg_logpath" == "$cg_today_log"* ]]; then
                        echo "  Дневной лог: $cg_today_log $( [ -f "$cg_today_log" ] && echo '(существует)' || echo '(не найден)' )"
                    else
                        echo "  ${colors[y]}Ожидаемый дневной лог сегодня: $cg_today_log${colors[x]}"
                    fi

                    if cg_status=$(fail2ban-client status "$entry_jail" 2>&1); then
                        echo "  Статус jail: активен"
                        printf '%s\n' "$cg_status" | sed 's/^/    /'
                        cg_monitored=$(fail2ban-client get "$entry_jail" logpath 2>&1 || true)
                        cg_monitored_paths=$(printf '%s\n' "$cg_monitored" | grep -oE '/var/CommuniGate/SystemLogs/[0-9]{4}-[0-9]{2}-[0-9]{2}\.log' | sort -u)
                        echo "  Логи, которые сейчас видит Fail2Ban:"
                        if [ -n "$cg_monitored_paths" ]; then
                            while IFS= read -r cg_path; do echo "    $cg_path"; done <<< "$cg_monitored_paths"
                        else
                            echo "    Не удалось определить по ответу fail2ban-client:"
                            printf '    %s\n' "$cg_monitored"
                        fi
                        if printf '%s\n' "$cg_monitored_paths" | grep -Fqx -- "$cg_today_log"; then
                            echo "  ${colors[g]}Проверка: Fail2Ban наблюдает текущий дневной лог.${colors[x]}"
                        else
                            echo "  ${colors[r]}Проверка: текущий дневной лог не найден среди активных путей jail.${colors[x]}"
                        fi
                        cg_stale_paths=$(printf '%s\n' "$cg_monitored_paths" | grep -E '^/var/CommuniGate/SystemLogs/[0-9]{4}-[0-9]{2}-[0-9]{2}\.log$' | grep -vF -- "$cg_today_log" || true)
                        if [ -n "$cg_stale_paths" ]; then
                            echo "  ${colors[r]}ВНИМАНИЕ: jail также отслеживает другой дневной лог.${colors[x]}"
                        fi
                    else
                        echo "  ${colors[r]}Статус jail: не активен или не загружен.${colors[x]}"
                        printf '  %s\n' "$cg_status"
                    fi
                done
                if [ "$cg_found" -eq 0 ]; then
                    echo "  Правила CommuniGate не найдены в пользовательских конфигурациях."
                fi
                cg_status="не активен"
                systemctl is-active --quiet fail2ban-communigate-logwatch.service && cg_status="активен"
                if cg_watcher_enabled=$(systemctl is-enabled fail2ban-communigate-logwatch.service 2>/dev/null); then
                    :
                else
                    cg_watcher_enabled="не включён"
                fi
                echo "Watcher: $cg_status, автозапуск: $cg_watcher_enabled"
                echo "Скрипт watcher: /usr/local/sbin/fail2ban-communigate-logwatch"
                echo "Unit: /etc/systemd/system/fail2ban-communigate-logwatch.service"
                read -r -p "Нажмите Enter для продолжения..."
                ;;
            6)
                echo "${colors[g]}Выход в главное меню.${colors[x]}"
                break
                ;;
            *)
                echo "${colors[r]}Неверный выбор.${colors[x]}"
                read -r -p "Нажмите Enter для продолжения..."
                ;;
        esac
    done
}
