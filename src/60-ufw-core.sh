
# =========================================================
# 08. НАСТРОЙКА UFW
# =========================================================

# --- Базовые проверки и общий раннер команд ---
ufw_is_installed() { command_exists ufw; }
ufw_is_active() { ufw status 2>/dev/null | grep -q "Status: active"; }

ufw_run() {
    local ok_msg="$1" fail_msg="$2"
    shift 2
    if "$@"; then
        echo "${colors[g]}[OK] $ok_msg${colors[x]}"
        return 0
    else
        echo "${colors[r]}[ERROR] $fail_msg${colors[x]}"
        return 1
    fi
}

ufw_rule_exists() {
    ufw status 2>/dev/null | grep -qiE "$1"
}

# ufw status при выключенном UFW не показывает правила, поэтому для проверки
# наличия правила смотрим ещё и сохранённый набор (ufw show added).
ufw_has_port_rule() {
    local port="$1" proto="${2:-tcp}"
    { ufw status 2>/dev/null; ufw show added 2>/dev/null; } |
        grep -qE "(^|[[:space:]])${port}/${proto}([[:space:]]|$)"
}

ufw_select_protocol() {
    echo "1. TCP" >&2
    echo "2. UDP" >&2
    echo "3. TCP + UDP" >&2
    local p
    while true; do
        read -r -p "Протокол: " p || return 1
        [ -n "$p" ] || return 1
        case "$p" in
            1) echo "tcp"; return 0 ;;
            2) echo "udp"; return 0 ;;
            3) echo "tcp+udp"; return 0 ;;
            *) echo "${colors[r]}Неверный выбор. Введите 1, 2 или 3.${colors[x]}" >&2 ;;
        esac
    done
}

# --- Управление службой UFW ---
ufw_install() {
    if ufw_is_installed; then
        echo "${colors[c]}UFW уже установлен.${colors[x]}"
        return 0
    fi
    if install_package ufw && ufw_is_installed; then
        echo "${colors[g]}UFW установлен.${colors[x]}"
        return 0
    fi
    echo "${colors[r]}Ошибка установки UFW.${colors[x]}"
    return 1
}

ufw_remove() {
    confirm_dangerous "Полностью удалить пакет UFW?" || return
    if apt_get remove -y ufw; then
        echo "${colors[g]}[OK] UFW удалён.${colors[x]}"
    else
        echo "${colors[r]}[ERROR] Ошибка удаления UFW.${colors[x]}"
    fi
}

ufw_enable() {
    if ! ufw_is_installed; then
        echo "${colors[r]}UFW не установлен.${colors[x]}"
        return 1
    fi
    echo "${colors[c]}Настроенный SSH-порт: $ssh_port${colors[x]}"
    if [ "$running_via_ssh" -eq 1 ]; then
        show_ssh_state
        echo
    fi
    if ! ufw_has_port_rule "$ssh_port" tcp; then
        echo "${colors[y]}Для SSH TCP/$ssh_port отсутствует разрешающее правило.${colors[x]}"
        if confirm "Создать его перед включением UFW?" "y"; then
            ufw allow "${ssh_port}/tcp" comment "SSH"
        else
            echo "${colors[r]}ВНИМАНИЕ: без этого правила вы рискуете потерять доступ по SSH после включения UFW.${colors[x]}"
            confirm_dangerous "Всё равно включить UFW?" || return 1
        fi
    fi
    if [ -n "$ssh_session_port" ] && [ "$ssh_session_port" != "$ssh_port" ] && ! ufw_has_port_rule "$ssh_session_port" tcp; then
        echo "${colors[y]}Текущая SSH-сессия использует TCP/$ssh_session_port, для него нет правила.${colors[x]}"
        confirm "Разрешить также TCP/$ssh_session_port (текущая сессия)?" "y" && ufw allow "${ssh_session_port}/tcp" comment "SSH session"
    fi
    if ufw --force enable; then
        systemctl enable ufw >/dev/null 2>&1
        echo "${colors[g]}[OK] UFW включён.${colors[x]}"
    else
        echo "${colors[r]}[ERROR] Не удалось включить UFW.${colors[x]}"
        return 1
    fi
}

ufw_disable() {
    confirm_dangerous "Отключить UFW? Сервер останется без файрвола." || return
    ufw_run "UFW отключён." "Не удалось отключить UFW." ufw disable
}

ufw_reload() {
    ufw_run "UFW перезагружен." "Не удалось перезагрузить UFW." ufw reload
}

ufw_reset() {
    confirm_dangerous "СБРОСИТЬ ВСЕ правила UFW к значениям по умолчанию?" || return
    confirm "Создать резервную копию перед сбросом?" "y" && ufw_backup
    ufw_run "UFW сброшен." "Не удалось сбросить UFW." ufw --force reset
}

ufw_show_verbose_status() { ufw status verbose; }

ufw_service_menu() {
    local c
    while true; do
        echo
        echo "${colors[g]}=== Управление UFW ===${colors[x]}"
        echo "1. Включить UFW"
        echo "2. Отключить UFW"
        echo "3. Reload"
        echo "4. Reset"
        echo "5. Удалить UFW"
        echo "6. Подробный статус"
        echo "0. Назад"
        read -r -p "Выбор: " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ufw_enable ;;
            2) ufw_disable ;;
            3) ufw_reload ;;
            4) ufw_reset ;;
            5) ufw_remove ;;
            6) ufw_show_verbose_status ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
        pause_menu
    done
}

