
# =========================================================
# 11. НАСТРОЙКА MOTD
# =========================================================

# --- Состояние и конфигурация ---
motd_is_installed() { [ -f "$MOTD_SCRIPT" ]; }

motd_status() {
    if [ ! -f "$MOTD_SCRIPT" ]; then
        echo "NOT INSTALLED"
    elif [ -x "$MOTD_SCRIPT" ]; then
        echo "ENABLED"
    else
        echo "DISABLED"
    fi
}

motd_load_config() {
    local opt val
    for opt in "${MOTD_OPTIONS[@]}"; do
        MOTD_VALUES[$opt]=1
    done
    if [ -f "$MOTD_CONFIG" ]; then
        for opt in "${MOTD_OPTIONS[@]}"; do
            val=$(grep -E "^${opt}=" "$MOTD_CONFIG" 2>/dev/null | tail -n1 | cut -d= -f2)
            [[ "$val" =~ ^[01]$ ]] && MOTD_VALUES[$opt]="$val"
        done
    fi
}

motd_save_config() {
    {
        echo "SHOW_HOSTNAME=${MOTD_VALUES[SHOW_HOSTNAME]}"
        echo "SHOW_OS=${MOTD_VALUES[SHOW_OS]}"
        echo "SHOW_KERNEL=${MOTD_VALUES[SHOW_KERNEL]}"
        echo "SHOW_UPTIME=${MOTD_VALUES[SHOW_UPTIME]}"
        echo
        echo "SHOW_NETWORK=${MOTD_VALUES[SHOW_NETWORK]}"
        echo "SHOW_SSH_PORT=${MOTD_VALUES[SHOW_SSH_PORT]}"
        echo
        echo "SHOW_LOAD=${MOTD_VALUES[SHOW_LOAD]}"
        echo "SHOW_MEMORY=${MOTD_VALUES[SHOW_MEMORY]}"
        echo "SHOW_DISK=${MOTD_VALUES[SHOW_DISK]}"
        echo
        echo "SHOW_UFW=${MOTD_VALUES[SHOW_UFW]}"
        echo "SHOW_FAIL2BAN=${MOTD_VALUES[SHOW_FAIL2BAN]}"
        echo
        echo "SHOW_TIME=${MOTD_VALUES[SHOW_TIME]}"
        echo
        echo "USE_COLORS=${MOTD_VALUES[USE_COLORS]}"
    } > "$MOTD_CONFIG"
    chmod 644 "$MOTD_CONFIG"
}

# Единый механизм изменения одного параметра — только через whitelist MOTD_OPTIONS
motd_set_option() {
    local name="$1" value="$2"
    [[ " ${MOTD_OPTIONS[*]} " == *" $name "* ]] || return 1
    [[ "$value" =~ ^[01]$ ]] || return 1
    MOTD_VALUES[$name]="$value"
    motd_save_config
}

motd_toggle_item() {
    local name="$1" new
    if [ "${MOTD_VALUES[$name]}" = "1" ]; then new=0; else new=1; fi
    motd_set_option "$name" "$new"
}

motd_enable_all() {
    local opt
    for opt in "${MOTD_OPTIONS[@]}"; do
        MOTD_VALUES[$opt]=1
    done
    motd_save_config
}

motd_disable_all() {
    local opt
    for opt in "${MOTD_OPTIONS[@]}"; do
        [ "$opt" = "USE_COLORS" ] && continue
        MOTD_VALUES[$opt]=0
    done
    motd_save_config
}

motd_restore_defaults() { motd_enable_all; }

# --- Генерация системного скрипта /etc/update-motd.d/20-server-info ---
motd_write_script() {
    cat > "$MOTD_SCRIPT" <<'MOTD_SCRIPT_EOF'
#!/bin/bash
# =========================================================
# Dynamic MOTD - Server Information
# Сгенерировано setup.sh. Настраивается через setup.sh (MOTD),
# ручные правки этого файла будут перезаписаны при переустановке.
# =========================================================

CONFIG_FILE="/etc/default/server-info-motd"

SHOW_HOSTNAME=1
SHOW_OS=1
SHOW_KERNEL=1
SHOW_UPTIME=1
SHOW_NETWORK=1
SHOW_SSH_PORT=1
SHOW_LOAD=1
SHOW_MEMORY=1
SHOW_DISK=1
SHOW_UFW=1
SHOW_FAIL2BAN=1
SHOW_TIME=1
USE_COLORS=1

if [ -f "$CONFIG_FILE" ]; then
    # shellcheck source=/etc/default/server-info-motd
    . "$CONFIG_FILE"
fi

if [ "$USE_COLORS" = "1" ]; then
    RESET='\033[0m'
    BOLD='\033[1m'
    GREEN='\033[32m'
    YELLOW='\033[33m'
    RED='\033[31m'
    CYAN='\033[36m'
else
    RESET=''
    BOLD=''
    GREEN=''
    YELLOW=''
    RED=''
    CYAN=''
fi

group_system=0
[ "$SHOW_HOSTNAME" = "1" ] && group_system=1
[ "$SHOW_OS" = "1" ] && group_system=1
[ "$SHOW_KERNEL" = "1" ] && group_system=1
[ "$SHOW_UPTIME" = "1" ] && group_system=1

group_network=0
[ "$SHOW_NETWORK" = "1" ] && group_network=1
[ "$SHOW_SSH_PORT" = "1" ] && group_network=1

group_resources=0
[ "$SHOW_LOAD" = "1" ] && group_resources=1
[ "$SHOW_MEMORY" = "1" ] && group_resources=1
[ "$SHOW_DISK" = "1" ] && group_resources=1

group_security=0
[ "$SHOW_UFW" = "1" ] && group_security=1
[ "$SHOW_FAIL2BAN" = "1" ] && group_security=1

group_time=0
[ "$SHOW_TIME" = "1" ] && group_time=1

if [ "$group_system" = "0" ] && [ "$group_network" = "0" ] && [ "$group_resources" = "0" ] && \
   [ "$group_security" = "0" ] && [ "$group_time" = "0" ]; then
    exit 0
fi

# ---------------------------------------------------------
# System
# ---------------------------------------------------------

if [ "$SHOW_HOSTNAME" = "1" ]; then
    HOSTNAME_VAL=$(hostname -f 2>/dev/null || hostname)
fi

if [ "$SHOW_OS" = "1" ]; then
    OS_VAL=$(
        awk -F= '
            $1 == "PRETTY_NAME" {
                sub(/^"/, "", $2)
                sub(/"$/, "", $2)
                print $2
                exit
            }
        ' /etc/os-release 2>/dev/null
    )
    OS_VAL=${OS_VAL:-Unknown}
fi

[ "$SHOW_KERNEL" = "1" ] && KERNEL_VAL=$(uname -r)

if [ "$SHOW_UPTIME" = "1" ]; then
    UPTIME_VAL=$(uptime -p 2>/dev/null)
    UPTIME_VAL=${UPTIME_VAL#up }
    UPTIME_VAL=${UPTIME_VAL:-N/A}
fi

# ---------------------------------------------------------
# Network
# ---------------------------------------------------------

if [ "$SHOW_NETWORK" = "1" ]; then
    DEFAULT_ROUTE=$(ip route show default 2>/dev/null | head -n 1)
    DEFAULT_IF=$(awk '{print $5}' <<< "$DEFAULT_ROUTE")
    GATEWAY=$(awk '{print $3}' <<< "$DEFAULT_ROUTE")

    if [ -n "$DEFAULT_IF" ]; then
        IPV4=$(
            ip -4 -o addr show dev "$DEFAULT_IF" scope global 2>/dev/null |
            awk 'NR == 1 {print $4}'
        )
    fi

    DEFAULT_IF=${DEFAULT_IF:-N/A}
    IPV4=${IPV4:-N/A}
    GATEWAY=${GATEWAY:-N/A}

    NETWORK_INFO="$DEFAULT_IF | $IPV4 | GW $GATEWAY"
fi

if [ "$SHOW_SSH_PORT" = "1" ]; then
    SSH_PORT_VAL=$(
        sshd -T 2>/dev/null |
        awk 'tolower($1) == "port" {print $2; exit}'
    )
    SSH_PORT_VAL=${SSH_PORT_VAL:-22}
fi

# ---------------------------------------------------------
# Resources
# ---------------------------------------------------------

[ "$SHOW_LOAD" = "1" ] && LOAD_VAL=$(awk '{print $1", "$2", "$3}' /proc/loadavg 2>/dev/null)
[ "$SHOW_LOAD" = "1" ] && LOAD_VAL=${LOAD_VAL:-N/A}

if [ "$SHOW_MEMORY" = "1" ]; then
    read -r MEM_TOTAL MEM_USED < <(
        free -h 2>/dev/null |
        awk '/^Mem:/ {print $2, $3}'
    )
    MEM_TOTAL=${MEM_TOTAL:-N/A}
    MEM_USED=${MEM_USED:-N/A}
fi

if [ "$SHOW_DISK" = "1" ]; then
    read -r DISK_TOTAL DISK_USED DISK_PERCENT < <(
        df -hP / 2>/dev/null |
        awk 'NR == 2 {print $2, $3, $5}'
    )
    DISK_TOTAL=${DISK_TOTAL:-N/A}
    DISK_USED=${DISK_USED:-N/A}
    DISK_PERCENT=${DISK_PERCENT:-N/A}
fi

# ---------------------------------------------------------
# Security
# ---------------------------------------------------------

if [ "$SHOW_UFW" = "1" ]; then
    if command -v ufw >/dev/null 2>&1; then
        if ufw status 2>/dev/null | grep -q '^Status: active'; then
            UFW_STATUS="ACTIVE"
            UFW_COLOR="$GREEN"
        else
            UFW_STATUS="INACTIVE"
            UFW_COLOR="$RED"
        fi
    else
        UFW_STATUS="not installed"
        UFW_COLOR="$YELLOW"
    fi
fi

if [ "$SHOW_FAIL2BAN" = "1" ]; then
    if command -v fail2ban-client >/dev/null 2>&1; then
        if systemctl is-active --quiet fail2ban 2>/dev/null; then
            F2B_STATUS="ACTIVE"
            F2B_COLOR="$GREEN"
            JAILS=$(timeout 1 fail2ban-client status 2>/dev/null | awk -F: '/Jail list/ {print $2}')
            if [ -n "$JAILS" ]; then
                JAIL_COUNT=$(echo "$JAILS" | tr ',' '\n' | grep -c '[^[:space:]]')
                [ "$JAIL_COUNT" -gt 0 ] && F2B_STATUS="ACTIVE ($JAIL_COUNT jails)"
            fi
        else
            F2B_STATUS="INACTIVE"
            F2B_COLOR="$RED"
        fi
    else
        F2B_STATUS="not installed"
        F2B_COLOR="$YELLOW"
    fi
fi

# ---------------------------------------------------------
# Time
# ---------------------------------------------------------

[ "$SHOW_TIME" = "1" ] && CURRENT_TIME=$(date '+%Y-%m-%d %H:%M:%S %Z')

# ---------------------------------------------------------
# Output helpers
# ---------------------------------------------------------

print_border() {
    printf '%b+--------------------------------------------------------------+%b\n' \
        "$CYAN" "$RESET"
}

print_row() {
    local label="$1"
    local value="$2"

    printf '%b|%b %-14s %-45s %b|%b\n' \
        "$CYAN" "$RESET" "$label" "$value" "$CYAN" "$RESET"
}

print_status_row() {
    local label="$1"
    local value="$2"
    local color="$3"

    printf '%b|%b %-14s %b%-45s%b %b|%b\n' \
        "$CYAN" "$RESET" \
        "$label" \
        "$color" "$value" "$RESET" \
        "$CYAN" "$RESET"
}

# ---------------------------------------------------------
# Output
# ---------------------------------------------------------

printf '\n'

print_border

printf '%b|%b                 %bSERVER INFORMATION%b                           %b|%b\n' \
    "$CYAN" "$RESET" "$BOLD" "$RESET" "$CYAN" "$RESET"

print_border

if [ "$group_system" = "1" ]; then
    [ "$SHOW_HOSTNAME" = "1" ] && print_row "Hostname:" "$HOSTNAME_VAL"
    [ "$SHOW_OS" = "1" ] && print_row "OS:" "$OS_VAL"
    [ "$SHOW_KERNEL" = "1" ] && print_row "Kernel:" "$KERNEL_VAL"
    [ "$SHOW_UPTIME" = "1" ] && print_row "Uptime:" "$UPTIME_VAL"
    print_border
fi

if [ "$group_network" = "1" ]; then
    [ "$SHOW_NETWORK" = "1" ] && print_row "Network:" "$NETWORK_INFO"
    [ "$SHOW_SSH_PORT" = "1" ] && print_row "SSH port:" "$SSH_PORT_VAL"
    print_border
fi

if [ "$group_resources" = "1" ]; then
    [ "$SHOW_LOAD" = "1" ] && print_row "Load:" "$LOAD_VAL"
    [ "$SHOW_MEMORY" = "1" ] && print_row "Memory:" "$MEM_USED / $MEM_TOTAL"
    [ "$SHOW_DISK" = "1" ] && print_row "Disk /:" "$DISK_USED / $DISK_TOTAL ($DISK_PERCENT)"
    print_border
fi

if [ "$group_security" = "1" ]; then
    [ "$SHOW_UFW" = "1" ] && print_status_row "UFW:" "$UFW_STATUS" "$UFW_COLOR"
    [ "$SHOW_FAIL2BAN" = "1" ] && print_status_row "Fail2Ban:" "$F2B_STATUS" "$F2B_COLOR"
    print_border
fi

if [ "$group_time" = "1" ]; then
    print_row "Time:" "$CURRENT_TIME"
    print_border
fi

printf '\n'
MOTD_SCRIPT_EOF
    chmod 755 "$MOTD_SCRIPT"
}

motd_offer_disable_10uname() {
    local f="$MOTD_UPDATE_DIR/10-uname"
    if [ -f "$f" ] && [ -x "$f" ]; then
        echo
        echo "${colors[y]}Обнаружен стандартный MOTD: 10-uname${colors[x]}"
        echo "Он может выводить дополнительную строку uname перед Server Information."
        if confirm "Отключить 10-uname?" "n"; then
            chmod -x "$f"
            echo "${colors[g]}[OK] 10-uname отключён (chmod -x).${colors[x]}"
        fi
    fi
}

motd_install() {
    echo "${colors[g]}Установка Server Information MOTD${colors[x]}"
    mkdir -p "$MOTD_UPDATE_DIR"

    if [ -f "$MOTD_SCRIPT" ]; then
        local backup
        backup=$(backup_file "$MOTD_SCRIPT")
        [ -n "$backup" ] && echo "${colors[y]}Резервная копия: $backup${colors[x]}"
    fi

    motd_write_script

    if [ -f "$MOTD_CONFIG" ]; then
        echo "${colors[c]}Найдена существующая конфигурация: $MOTD_CONFIG (оставлена без изменений).${colors[x]}"
        motd_load_config
    else
        motd_restore_defaults
        echo "${colors[y]}Создана конфигурация по умолчанию: $MOTD_CONFIG${colors[x]}"
    fi

    local errfile
    errfile=$(mktemp)
    trap 'rm -f "$errfile"' RETURN
    if bash -n "$MOTD_SCRIPT" 2>"$errfile"; then
        echo "${colors[g]}[OK] MOTD установлен: $MOTD_SCRIPT${colors[x]}"
    else
        echo "${colors[r]}[ERROR] Синтаксическая ошибка в сгенерированном MOTD:${colors[x]}"
        cat "$errfile"
        return 1
    fi

    motd_offer_disable_10uname
}

motd_enable() {
    if ! motd_is_installed; then
        echo "${colors[r]}MOTD не установлен. Сначала выполните установку.${colors[x]}"
        return 1
    fi
    chmod +x "$MOTD_SCRIPT"
    echo "${colors[g]}[OK] MOTD включён.${colors[x]}"
}

motd_disable() {
    if ! motd_is_installed; then
        echo "${colors[r]}MOTD не установлен.${colors[x]}"
        return 1
    fi
    chmod -x "$MOTD_SCRIPT"
    echo "${colors[g]}[OK] MOTD отключён (файл и настройки сохранены).${colors[x]}"
}

motd_remove() {
    if ! motd_is_installed && [ ! -f "$MOTD_CONFIG" ]; then
        echo "${colors[c]}MOTD не установлен.${colors[x]}"
        return
    fi
    confirm_dangerous "Удалить Server Information MOTD и его настройки?" || return
    rm -f "$MOTD_SCRIPT" "$MOTD_CONFIG"
    echo "${colors[g]}[OK] MOTD и его конфигурация удалены.${colors[x]}"
}

motd_preview() {
    if ! motd_is_installed; then
        echo "${colors[r]}MOTD ещё не установлен.${colors[x]}"
        return 1
    fi
    echo "${colors[g]}=== Preview ===${colors[x]}"
    echo
    bash "$MOTD_SCRIPT"
}

motd_show_status() {
    motd_load_config
    echo "${colors[g]}=== Текущие настройки MOTD ===${colors[x]}"
    echo "Статус:       $(motd_status)"
    echo "Файл:         $MOTD_SCRIPT"
    echo "Конфигурация: $MOTD_CONFIG"
    echo
    local opt
    for opt in "${MOTD_OPTIONS[@]}"; do
        if [ "${MOTD_VALUES[$opt]}" = "1" ]; then
            printf "  %-16s %s\n" "$opt" "${colors[g]}ON${colors[x]}"
        else
            printf "  %-16s %s\n" "$opt" "${colors[r]}OFF${colors[x]}"
        fi
    done
}

# --- Меню выбора отображаемых пунктов ---
motd_item_line() {
    local num="$1" name="$2" label="$3" state
    if [ "${MOTD_VALUES[$name]}" = "1" ]; then state="[ON ]"; else state="[OFF]"; fi
    printf "%s %2d. %s\n" "$state" "$num" "$label"
}

motd_items_menu() {
    local c
    while true; do
        motd_load_config
        menu_break
        echo "${colors[g]}=== Отображаемые пункты MOTD ===${colors[x]}"
        echo
        motd_item_line 1 SHOW_HOSTNAME "Hostname"
        motd_item_line 2 SHOW_OS "OS"
        motd_item_line 3 SHOW_KERNEL "Kernel"
        motd_item_line 4 SHOW_UPTIME "Uptime"
        echo
        motd_item_line 5 SHOW_NETWORK "Network"
        motd_item_line 6 SHOW_SSH_PORT "SSH port"
        echo
        motd_item_line 7 SHOW_LOAD "Load average"
        motd_item_line 8 SHOW_MEMORY "Memory"
        motd_item_line 9 SHOW_DISK "Disk /"
        echo
        motd_item_line 10 SHOW_UFW "UFW"
        motd_item_line 11 SHOW_FAIL2BAN "Fail2Ban"
        echo
        motd_item_line 12 SHOW_TIME "Date / Time"
        echo
        motd_item_line 13 USE_COLORS "Colors"
        echo
        echo "14. Включить всё"
        echo "15. Отключить всё"
        echo "16. Восстановить рекомендуемые настройки"
        echo
        echo "0. Назад"
        read -r -p "${colors[y]}Выбор:${colors[x]} " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) motd_toggle_item SHOW_HOSTNAME ;;
            2) motd_toggle_item SHOW_OS ;;
            3) motd_toggle_item SHOW_KERNEL ;;
            4) motd_toggle_item SHOW_UPTIME ;;
            5) motd_toggle_item SHOW_NETWORK ;;
            6) motd_toggle_item SHOW_SSH_PORT ;;
            7) motd_toggle_item SHOW_LOAD ;;
            8) motd_toggle_item SHOW_MEMORY ;;
            9) motd_toggle_item SHOW_DISK ;;
            10) motd_toggle_item SHOW_UFW ;;
            11) motd_toggle_item SHOW_FAIL2BAN ;;
            12) motd_toggle_item SHOW_TIME ;;
            13) motd_toggle_item USE_COLORS ;;
            14) motd_enable_all ;;
            15) motd_disable_all ;;
            16) confirm "Восстановить рекомендуемые настройки?" "y" && motd_restore_defaults ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
    done
}

# --- Управление другими MOTD-скриптами в /etc/update-motd.d ---
motd_other_scripts_menu() {
    local files=() f name state choice i
    while true; do
        menu_break
        echo "${colors[g]}=== /etc/update-motd.d ===${colors[x]}"
        echo
        files=()
        for f in "$MOTD_UPDATE_DIR"/*; do
            [ -f "$f" ] || continue
            files+=("$f")
        done
        if [ "${#files[@]}" -eq 0 ]; then
            echo "${colors[c]}Файлы не найдены.${colors[x]}"
            pause_menu
            return
        fi
        i=1
        for f in "${files[@]}"; do
            name=$(basename "$f")
            if [ -x "$f" ]; then state="[ON ]"; else state="[OFF]"; fi
            printf "%s %2d. %s\n" "$state" "$i" "$name"
            ((i++))
        done
        echo
        echo "Введите номер для переключения."
        echo "0. Назад"
        read -r -p "${colors[y]}Выбор:${colors[x]} " choice || return 0
        [ -z "$choice" ] && return 0
        if [ "$choice" = "0" ]; then return; fi
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#files[@]}" ]; then
            f="${files[$((choice - 1))]}"
            if [ -x "$f" ]; then
                chmod -x "$f"
                echo "${colors[g]}[OK] $(basename "$f") отключён.${colors[x]}"
            else
                chmod +x "$f"
                echo "${colors[g]}[OK] $(basename "$f") включён.${colors[x]}"
            fi
            pause_menu
        else
            echo "${colors[r]}Неверный выбор.${colors[x]}"
            pause_menu
        fi
    done
}

# --- Главное меню MOTD ---
motd_menu() {
    local c status status_color
    while true; do
        motd_load_config
        menu_break
        status=$(motd_status)
        case "$status" in
            ENABLED) status_color="${colors[g]}" ;;
            DISABLED) status_color="${colors[r]}" ;;
            *) status_color="${colors[y]}" ;;
        esac
        echo "${colors[g]}=== Server MOTD ===${colors[x]}"
        echo
        echo "Статус: ${status_color}${status}${colors[x]}"
        echo "Файл:   $MOTD_SCRIPT"
        echo
        echo "1. Подключить / обновить MOTD"
        echo "2. Включить MOTD"
        echo "3. Отключить MOTD"
        echo "4. Настроить отображаемые пункты"
        echo "5. Предпросмотр"
        echo "6. Показать текущие настройки"
        echo "7. Восстановить настройки по умолчанию"
        echo "8. Удалить MOTD"
        echo "9. Управление другими MOTD-скриптами"
        echo "0. Назад"
        read -r -p "${colors[y]}Выбор:${colors[x]} " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) motd_install; pause_menu ;;
            2) motd_enable; pause_menu ;;
            3) motd_disable; pause_menu ;;
            4) motd_items_menu ;;
            5) motd_preview; pause_menu ;;
            6) motd_show_status; pause_menu ;;
            7) confirm_dangerous "Восстановить рекомендуемые настройки MOTD?" && motd_restore_defaults; pause_menu ;;
            8) motd_remove; pause_menu ;;
            9) motd_other_scripts_menu ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
    done
}
