
# =========================================================
# 05. НАСТРОЙКА РАСПОЛОЖЕНИЯ (функции; меню — в конце раздела)
# =========================================================
install_chrony() {
    echo "${colors[g]}Установка Chrony${colors[x]}"
    if command_exists chronyc && [ -f /etc/chrony/chrony.conf ]; then
        echo "${colors[y]}Chrony уже установлен.${colors[x]}"
    elif apt-get update && apt-get install -y chrony; then
        echo "${colors[y]}Chrony успешно установлен (конфиг по умолчанию).${colors[x]}"
    else
        echo "${colors[r]}Ошибка при установке Chrony.${colors[x]}"
        return
    fi
    systemctl enable --now chrony
}

setup_chrony() {
    echo "${colors[g]}Настройка Chrony${colors[x]}"
    if ! command_exists chronyc || ! [ -f /etc/chrony/chrony.conf ]; then
        echo "${colors[r]}Chrony не установлен. Сначала выполните пункт 1.${colors[x]}"
        return
    fi
    local default_servers input_servers
    default_servers=$(echo "$chrony_servers" | tr '\n' '|' | sed 's/|$//')
    while true; do
        echo "${colors[c]}Предлагаемый список: $default_servers${colors[x]}"
        echo "Введите новый список; 1 — применить предложенный; 0 или Enter — отмена."
        if ! read -r -e -p "${colors[y]}NTP-серверы: ${colors[x]}" input_servers; then
            echo
            echo "${colors[c]}Изменение NTP-серверов отменено.${colors[x]}"
            return 0
        fi
        echo -n "${colors[x]}"
        if [[ "$input_servers" = "0" || -z "${input_servers//[[:space:]]/}" ]]; then
            echo "${colors[r]}Изменение NTP-серверов отменено.${colors[x]}"
            return
        fi
        [ "$input_servers" != "1" ] || input_servers="$default_servers"
        if [[ "$input_servers" =~ ^[a-zA-Z0-9\ .\|\-]+$ ]]; then
            break
        fi
        echo "${colors[r]}Неверный формат ввода.${colors[x]}"
    done
    local new_servers
    new_servers=$(echo "$input_servers" | tr '|' '\n' | tr ' ' '\n' | grep -v '^$')
    if [ -n "$new_servers" ]; then
        if ! systemctl is-active --quiet chrony; then
            systemctl start chrony
            sleep 2
            if ! systemctl is-active --quiet chrony; then
                echo "${colors[r]}Не удалось запустить службу chrony.${colors[x]}"
                return
            fi
        fi
        local backup_path
        backup_path=$(backup_file /etc/chrony/chrony.conf 2>/dev/null) || backup_path=""
        if [ -z "$backup_path" ]; then
            backup_path="/etc/chrony/chrony.conf.bak_$(date +%Y%m%d_%H%M%S)"
            cp /etc/chrony/chrony.conf "$backup_path"
            prune_file_backups /etc/chrony/chrony.conf
        fi
        local temp_conf
        temp_conf=$(mktemp)
        grep -v "^pool" /etc/chrony/chrony.conf > "$temp_conf"
        while IFS= read -r server; do
            echo "pool $server iburst" >> "$temp_conf"
        done <<< "$new_servers"
        mv "$temp_conf" /etc/chrony/chrony.conf
        chmod 644 /etc/chrony/chrony.conf
        if systemctl restart chrony; then
            echo "${colors[y]}NTP-серверы обновлены. Бэкап конфига: $backup_path${colors[x]}"
        else
            echo "${colors[r]}Ошибка при перезапуске Chrony.${colors[x]}"
        fi
    fi
}

# Часовой пояс задаётся смещением от UTC, без выбора локации.
# В tzdata знак инвертирован: UTC+3 = Etc/GMT-3, UTC-4 = Etc/GMT+4.
setup_timezone() {
    echo "${colors[g]}Настройка часового пояса${colors[x]}"
    local current_timezone
    current_timezone=$(timedatectl show -p Timezone --value 2>/dev/null)
    [ -z "$current_timezone" ] && current_timezone="Не определён"
    echo "${colors[g]}Текущий часовой пояс: $current_timezone (UTC$(date +%:z))${colors[x]}"
    echo "Введите смещение от UTC числом: -12 ... -1, 0, +1 ... +14"
    echo "Примеры: +3 (Москва), +7 (Новосибирск), -4 (восточное побережье США летом), 0 (UTC)"
    local offset n tz
    while true; do
        read -r -p "Смещение UTC (Enter для отмены): " offset
        if [ -z "$offset" ]; then
            echo "${colors[r]}Изменение часового пояса отменено.${colors[x]}"
            return
        fi
        offset="${offset#UTC}"; offset="${offset#utc}"
        if [[ "$offset" =~ ^([+-]?)([0-9]{1,2})$ ]]; then
            n=$((10#${BASH_REMATCH[2]}))
            if [ "$n" -eq 0 ]; then
                tz="Etc/UTC"; break
            elif [ "${BASH_REMATCH[1]}" = "-" ] && [ "$n" -le 12 ]; then
                tz="Etc/GMT+$n"; break
            elif [ "${BASH_REMATCH[1]}" != "-" ] && [ "$n" -le 14 ]; then
                tz="Etc/GMT-$n"; break
            fi
        fi
        echo "${colors[r]}Некорректный ввод. Допустимо от -12 до +14.${colors[x]}"
    done
    if timedatectl set-timezone "$tz"; then
        echo "${colors[y]}Часовой пояс изменён на $tz (UTC$(date +%:z)).${colors[x]}"
    else
        echo "${colors[r]}Не удалось сменить часовой пояс на $tz.${colors[x]}"
    fi
}

# -p печатает конфигурацию с include/confdir и завершает chronyd без запуска.
show_chrony_configured_sources() {
    local config="/etc/chrony/chrony.conf" parsed sources
    echo "${colors[y]}NTP-серверы и пулы в конфигурации ($config и подключённые файлы):${colors[x]}"
    if [ ! -f "$config" ]; then
        echo "${colors[r]}Файл конфигурации не найден.${colors[x]}"
        return
    fi
    if ! command_exists chronyd; then
        echo "${colors[r]}Команда chronyd не найдена, прочитать итоговую конфигурацию не удалось.${colors[x]}"
        return
    fi
    if ! parsed=$(chronyd -p -f "$config" 2>/dev/null); then
        echo "${colors[r]}Не удалось разобрать конфигурацию Chrony. Проверьте: chronyd -p -f $config${colors[x]}"
        return
    fi
    sources=$(printf '%s\n' "$parsed" | awk 'tolower($1) ~ /^(server|pool|peer|sourcedir)$/')
    if [ -n "$sources" ]; then
        printf '%s\n' "$sources"
    else
        echo "Директивы server/pool/peer/sourcedir не найдены."
    fi
}

show_time_status() {
    timedatectl
    echo
    if command_exists chronyc; then
        show_chrony_configured_sources
        echo
        echo "${colors[y]}Текущие источники синхронизации (chronyc sources):${colors[x]}"
        chronyc sources
    else
        echo "${colors[r]}Chrony не установлен.${colors[x]}"
    fi
}

run_time_sync() {
    if ! command_exists chronyc; then
        echo "${colors[r]}Chrony не установлен. Сначала выполните пункт 1.${colors[x]}"
        return
    fi
    chronyc -a makestep
    # chronyc waitsync сам ждёт, пока chrony не выберет источник и не
    # скорректирует время; "Leap status: Normal" этого не гарантирует.
    if chronyc waitsync 10 1 >/dev/null 2>&1; then
        echo "${colors[g]}[OK] Время синхронизировано.${colors[x]}"
        echo
        timedatectl
        return
    fi
    echo "${colors[r]}[FAIL] Время не синхронизировано.${colors[x]}"
    echo "Проверьте источники (пункт 4) и доступность NTP-серверов (UDP 123)."
    echo
    timedatectl
}

location_menu() {
    while true; do
        menu_break
        echo "${colors[g]}=== Настройка NTP ===${colors[x]}"
        echo
        echo "1. Установка Chrony"
        echo "2. Настроить Chrony"
        echo "3. Изменить часовой пояс"
        echo "4. Время сервера, часовой пояс и источники синхронизации"
        echo "5. Запустить синхронизацию времени"
        echo "0. Назад"
        read -r -p "${colors[y]}Выбор:${colors[x]} " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) install_chrony; pause_menu ;;
            2) setup_chrony; pause_menu ;;
            3) setup_timezone; pause_menu ;;
            4) show_time_status; pause_menu ;;
            5) run_time_sync; pause_menu ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
    done
}
