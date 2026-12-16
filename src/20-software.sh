
# =========================================================
# 04. НАСТРОЙКА ПРОГРАММ
# =========================================================
software_normalize_list() {
    # Схлопывает многострочный список пакетов в одну строку через пробел
    echo "$1" | tr '\n' ' ' | tr -s ' ' | sed 's/^ *//;s/ *$//'
}

# Преднастройка tmux (личный конфиг пользователя, раскатанный ранее вручную
# по флоту): mouse, длинная история, status-bar с hostname/временем,
# vi-биндинги, автоподключение к сессии 'main' при SSH-логине.
software_configure_tmux() {
    local pkg found=0
    for pkg in "$@"; do
        [ "$pkg" = "tmux" ] && found=1
    done
    [ "$found" -eq 1 ] || return 0
    command_exists tmux || return 0

    {
        echo "set -g mouse on"
        echo "set -g history-limit 50000"
        echo "set -g status-left '#[fg=green]#S '"
        echo "set -g status-right '#[fg=cyan]#H #[fg=yellow]%H:%M '"
        echo "setw -g mode-keys vi"
        echo "set -sg escape-time 10"
        echo "set -g renumber-windows on"
        echo "setw -g monitor-activity on"
        echo "set -g visual-activity on"
        echo "bind r source-file /root/.tmux.conf \\; display-message 'Config reloaded'"
    } > /root/.tmux.conf

    if ! grep -q "tmux-autostart" /root/.bashrc 2>/dev/null; then
        {
            echo ""
            echo "# >>> tmux-autostart >>>"
            echo 'if command -v tmux >/dev/null 2>&1 && [ -z "$TMUX" ] && [ -n "$SSH_CONNECTION" ]; then'
            echo '    tmux attach -t main || tmux new -s main'
            echo "fi"
            echo "shopt -s histappend"
            echo 'PROMPT_COMMAND="history -a; $PROMPT_COMMAND"'
            echo "# <<< tmux-autostart <<<"
        } >> /root/.bashrc
    fi
    echo
    echo "${colors[y]}ВНИМАНИЕ: tmux преднастроен под личный конфиг.${colors[x]}"
    echo "${colors[y]}Конфиг лежит в /root/.tmux.conf, автозапуск сессии 'main' добавлен в /root/.bashrc.${colors[x]}"
}

software_install_list() {
    local title="$1" list user_input pkg_array
    if [ "$APT_UPDATED" -eq 0 ]; then
        echo "${colors[y]}Обновление списка пакетов apt...${colors[x]}"
        apt-get update
        APT_UPDATED=1
    fi
    list=$(software_normalize_list "$2")
    # Пакет 7-Zip переименован апстримом: "p7zip-full" на Debian 12/Ubuntu
    # 22.04-24.04, "7zip" начиная с Debian 13/Ubuntu 24.10+. Выбираем то, что
    # реально есть в индексе apt на этой системе.
    if [[ "$list" == *"@7ZIP@"* ]]; then
        local sevenzip_pkg="p7zip-full"
        apt_pkg_available 7zip && sevenzip_pkg="7zip"
        list="${list//@7ZIP@/$sevenzip_pkg}"
    fi
    echo "${colors[r]}Предварительный список программ:${colors[x]}"
    echo "$list"
    while true; do
        read -r -e -i "$list" -p "${colors[y]}Список программ можно изменить (добавить или удалить) или оставить как есть:${colors[x]} " user_input || return 0
        [[ -n "$user_input" ]] && break
    done
    read -r -a pkg_array <<< "$user_input"
    if apt-get install -y "${pkg_array[@]}"; then
        echo "${colors[y]}Установка «$title» завершена.${colors[x]}"
        software_configure_tmux "${pkg_array[@]}"
    else
        echo "${colors[r]}Ошибка при установке пакетов.${colors[x]}"
    fi
    [ -f /usr/share/mc/syntax/sh.syntax ] && cp /usr/share/mc/syntax/sh.syntax /usr/share/mc/syntax/unknown.syntax
}

setup_software() {
    echo "${colors[g]}Установка рекомендуемого набора ПО${colors[x]}"
    if confirm "${colors[y]}Установить рекомендуемый набор программ?${colors[x]}" "n"; then
        software_install_list "рекомендуемый набор" "$standard_packages
$optional_packages"
    else
        echo "${colors[r]}Установка отменена.${colors[x]}"
    fi
}

software_menu() {
    local c
    while true; do
        menu_break
        echo "${colors[g]}=== Установка ПО ===${colors[x]}"
        echo
        echo "1. Установить рекомендуемый набор (возможно изменить список вручную)"
        echo "0. Назад"
        read -r -p "${colors[y]}Выбор:${colors[x]} " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) setup_software; pause_menu ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
    done
}

# 2. Locale
setup_locale() {
    echo "${colors[g]}Устанавливаем корректную локаль...${colors[x]}"
    local current_locale
    current_locale=$(locale | grep "^LANG=" | cut -d'=' -f2 | tr -d '"')
    echo "${colors[g]}Текущая локаль: LANG=$current_locale${colors[x]}"
    if confirm "${colors[y]}Меняем локаль?${colors[x]}" "n"; then
        local default_locale="ru_RU.UTF-8"
        if [ "$current_locale" = "$default_locale" ]; then
            echo "${colors[y]}Текущая локаль уже установлена как '$default_locale'.${colors[x]}"
            if ! confirm "${colors[y]}Всё равно хотите ввести другую локаль?${colors[x]}" "n"; then
                echo "${colors[r]}Изменение локали отменено.${colors[x]}"
                return
            fi
        fi
        read -r -e -i "$default_locale" -p "Введите желаемую локаль (Enter с пустой строкой для отмены): " new_locale
        if [ -z "$new_locale" ]; then
            echo "${colors[r]}Изменение локали отменено.${colors[x]}"
            return
        fi
        if ! [[ "$new_locale" =~ ^[A-Za-z_]+\.[A-Za-z0-9-]+$ ]]; then
            echo "${colors[r]}Неверный формат локали (пример: ru_RU.UTF-8).${colors[x]}"
            return
        fi
        if ! grep -qiE "Debian|Ubuntu" /etc/os-release; then
            echo "${colors[r]}Ваша ОС не поддерживается для автоматической установки локали.${colors[x]}"
            return
        fi
        # locale -a показывает нормализованное имя (utf8 вместо UTF-8)
        local norm="${new_locale/UTF-8/utf8}"
        if ! locale -a | grep -qix -e "$new_locale" -e "$norm"; then
            echo "${colors[y]}Локаль '$new_locale' не сгенерирована на этом сервере.${colors[x]}"
            if ! confirm "${colors[y]}Сгенерировать её?${colors[x]}" "y"; then
                echo "${colors[r]}Изменение локали отменено.${colors[x]}"
                return
            fi
            if ! dpkg -s locales >/dev/null 2>&1; then
                apt-get update && apt-get install -y locales || { echo "${colors[r]}Не удалось установить пакет locales.${colors[x]}"; return; }
            fi
            if ! grep -qE "^#?[[:space:]]*${new_locale} " /etc/locale.gen; then
                echo "${colors[r]}Локаль '$new_locale' отсутствует в /etc/locale.gen.${colors[x]}"
                return
            fi
            sed -i -E "s/^#[[:space:]]*(${new_locale} )/\1/" /etc/locale.gen
            if ! locale-gen; then
                echo "${colors[r]}locale-gen завершился с ошибкой.${colors[x]}"
                return
            fi
        fi
        if command_exists update-locale; then
            update-locale LANG="$new_locale"
        else
            echo "LANG=\"$new_locale\"" > /etc/default/locale
        fi
        echo "${colors[y]}Локаль '$new_locale' успешно установлена. Применится после перелогина.${colors[x]}"
    else
        echo "${colors[r]}Отмена установки локализации.${colors[x]}"
    fi
}
