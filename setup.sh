#!/bin/bash
# wget https://raw.githubusercontent.com/saym101/setup/main/setup.sh
[ -t 1 ] && clear
shopt -s extglob

# =========================================================
# 00. ROOT / ENVIRONMENT CHECK
# =========================================================
if [[ $EUID -ne 0 ]]; then
    echo "Этот скрипт должен быть запущен от имени root."
    echo "Перезапустите его командой: sudo bash $0"
    exit 1
fi

# apt не должен ждать ввода и перезапускать службы через needrestart:
# на Ubuntu 24.04 needrestart иначе останавливает установку вопросом.
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export APT_LISTCHANGES_FRONTEND=none

# =========================================================
# 01. ЦВЕТА И ГЛОБАЛЬНЫЕ ПЕРЕМЕННЫЕ
# =========================================================
if [ -t 1 ] && [ -n "${TERM:-}" ] && command -v tput >/dev/null 2>&1; then
    declare -A colors=(
        [r]=$(tput setaf 1)
        [g]=$(tput setaf 2)
        [y]=$(tput setaf 3)
        [c]=$(tput setaf 6)
        [p]=$(tput setaf 5)
        [x]=$(tput sgr0)
        [b]=$(tput bold)
    )
else
    # Вывод перенаправлен в файл/лог или TERM не задан: без escape-кодов.
    declare -A colors=([r]= [g]= [y]= [c]= [p]= [x]= [b]=)
fi

currhostname=$(cat /etc/hostname 2>/dev/null || hostname)
authorizedfile="/root/.ssh/authorized_keys"
sshconfigfile="/etc/ssh/sshd_config"
DATE=$(date "+%Y-%m-%d")
LAMP_URL="https://raw.githubusercontent.com/saym101/-LAMP-Apache-Angie-PHP-/main/lamp.sh"
standard_packages="
ca-certificates
curl
dnsutils
git
gnupg
htop
iotop
iproute2
jq
lynx
lsof
mc
ncdu
openssh-client
openssh-server
openssl
rsync
socat
traceroute
unzip
wget
zip
@7ZIP@
"
optional_packages="
ethtool
mtr-tiny
net-tools
nmap
smartmontools
sysstat
tcpdump
tmux
qrencode
whois
"
chrony_servers="0.ru.pool.ntp.org 1.ru.pool.ntp.org 2.ru.pool.ntp.org 3.ru.pool.ntp.org"

BACKUP_DIR="/root/.setup_backups"
UFW_BACKUP_DIR="$BACKUP_DIR/ufw"
APT_UPDATED=0

# MOTD runtime-состояние
MOTD_SCRIPT="/etc/update-motd.d/20-server-info"
MOTD_CONFIG="/etc/default/server-info-motd"
MOTD_UPDATE_DIR="/etc/update-motd.d"
MOTD_OPTIONS=(SHOW_HOSTNAME SHOW_OS SHOW_KERNEL SHOW_UPTIME SHOW_NETWORK SHOW_SSH_PORT SHOW_LOAD SHOW_MEMORY SHOW_DISK SHOW_UFW SHOW_FAIL2BAN SHOW_TIME USE_COLORS)
declare -A MOTD_VALUES

# SSH runtime-состояние (заполняется в разделе 03, refresh_ssh_state)
ssh_port=22
ssh_session_port=""
ssh_client_ip=""
ssh_client_port=""
ssh_server_ip=""
running_via_ssh=0

# Сетевые runtime-переменные (используются функциями раздела 05)
NET_BACKEND=""
NET_BACKEND_FILE=""
NET_BACKEND_REASON=""
NET_BACKEND_WARNING=""
NET_CONFIG_ID=""
NET_RENDERER=""
NET_NM_UUID=""
NET_SELECTED_IFACE=""
NET_IFACES=()
NET_REVERT_BACKUP_FILE=""
NET_REVERT_NETPLAN_DIR=""
NET_REVERT_TARGET_FILE=""
NET_REVERT_IFACE=""
NET_REVERT_NM_CONN=""
NET_REVERT_NM_METHOD=""
NET_REVERT_NM_ADDR=""
NET_REVERT_NM_GW=""
NET_REVERT_NM_DNS=""

# Логирование — по умолчанию выключено (см. README: приватные ключи/пароли
# могут попадать на экран, а с логом — и в файл). Включить при отладке:
#   sudo bash setup.sh --log
ENABLE_LOG=0
for arg in "$@"; do
    case "$arg" in
        --log|-l) ENABLE_LOG=1 ;;
    esac
done
if [ "$ENABLE_LOG" -eq 1 ]; then
    LOG_FILE="${PWD}/$(basename "$0" .sh)_${DATE}.log"
    touch "$LOG_FILE" && chmod 600 "$LOG_FILE"
    exec > >(tee -a "$LOG_FILE") 2>&1
    echo "${colors[y]}Логирование включено: $LOG_FILE (в лог может попасть приватный ключ при генерации — удалите файл после отладки).${colors[x]}"
fi

# =========================================================
# 02. ОБЩИЕ СЛУЖЕБНЫЕ ФУНКЦИИ
# =========================================================
confirm() {
    local msg="$1"
    local default="$2"
    local answer
    while true; do
        read -r -p "${msg} [${default,,}] " answer
        answer="${answer,,}"
        if [[ -z "$answer" ]]; then
            answer="${default,,}"
        fi
        case "$answer" in
            y|д) answer="y"; break ;;
            n|н) answer="n"; break ;;
            *) echo "${colors[r]}Неверный ввод. Введите 'y'/'д' или 'n'/'н'.${colors[x]}" ;;
        esac
    done
    [[ "$answer" == "y" ]]
}

confirm_dangerous() {
    local msg="$1"
    local answer
    echo "${colors[r]}${msg}${colors[x]}"
    read -r -p "Введите YES (или ДА) для продолжения: " answer
    [ "$answer" = "YES" ] || [ "$answer" = "ДА" ]
}

pause_menu() {
    read -r -p "${colors[y]}Нажмите Enter для продолжения...${colors[x]}" || true
}

# Разделитель между экранами меню. Используется вместо clear в подменю:
# при возврате из вложенного меню предыдущий вывод остаётся в прокрутке,
# и видно, что было до изменения (актуально для сети и правил UFW).
menu_break() {
    echo
    printf '%s\n' "------------------------------------------------------------"
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# apt-get с ожиданием блокировки dpkg: на свежих системах unattended-upgrades
# или apt-daily могут держать lock, и установка без ожидания падает.
apt_get() {
    apt-get -o DPkg::Lock::Timeout=180 "$@"
}

# Пакет есть в индексе apt (для выбора правильного имени пакета между
# версиями дистрибутива, где имя меняется). Требует свежего apt-get update.
apt_pkg_available() {
    apt-cache show "$1" 2>/dev/null | grep -q '^Package:'
}

install_package() {
    local pkg="$1"
    if dpkg -s "$pkg" >/dev/null 2>&1; then
        return 0
    fi
    if [ "$APT_UPDATED" -eq 0 ]; then
        apt_get update
        APT_UPDATED=1
    fi
    apt_get install -y "$pkg"
}

require_command() {
    local cmd="$1" pkg="${2:-$1}"
    command_exists "$cmd" && return 0
    install_package "$pkg"
    command_exists "$cmd"
}

validate_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

validate_ipv4() {
    local ip="$1" part parts
    [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
    IFS='.' read -r -a parts <<< "$ip"
    for part in "${parts[@]}"; do
        [ "$part" -le 255 ] || return 1
    done
    return 0
}

validate_ipv6() {
    local ip="$1"
    [ "$ip" = "::" ] && return 0
    [[ "$ip" =~ ^([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}$ ]]
}

validate_cidr_prefix() {
    local prefix="$1" max="${2:-32}"
    [[ "$prefix" =~ ^[0-9]+$ ]] && [ "$prefix" -ge 0 ] && [ "$prefix" -le "$max" ]
}

validate_cidr() {
    local input="$1" ip prefix
    [[ "$input" == */* ]] || return 1
    ip="${input%%/*}"
    prefix="${input##*/}"
    if validate_ipv4 "$ip"; then
        validate_cidr_prefix "$prefix" 32
    elif validate_ipv6 "$ip"; then
        validate_cidr_prefix "$prefix" 128
    else
        return 1
    fi
}

validate_hostname() {
    [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]
}

# Храним не более трёх копий на конфиг: самую первую (конфиг по умолчанию,
# каким он был до первого изменения) и две последние (перед двумя последними
# изменениями). Старые копии из середины удаляются.
BACKUP_KEEP_OLDEST=1
BACKUP_KEEP_RECENT=2

prune_file_backups() {
    local file="$1"
    local keep_oldest="${2:-$BACKUP_KEEP_OLDEST}"
    local keep_recent="${3:-$BACKUP_KEEP_RECENT}"
    local -a backups=()
    local total i limit
    mapfile -t backups < <(compgen -G "${file}.bak_*" | LC_ALL=C sort)
    total=${#backups[@]}
    limit=$((keep_oldest + keep_recent))
    [ "$total" -le "$limit" ] && return 0
    for ((i = keep_oldest; i < total - keep_recent; i++)); do
        rm -f -- "${backups[$i]}"
    done
    return 0
}

prune_backup_dirs() {
    local parent="$1" pattern="$2"
    local keep_oldest="${3:-$BACKUP_KEEP_OLDEST}"
    local keep_recent="${4:-$BACKUP_KEEP_RECENT}"
    local -a dirs=()
    local total i limit
    mapfile -t dirs < <(compgen -G "${parent}/${pattern}" | LC_ALL=C sort)
    total=${#dirs[@]}
    limit=$((keep_oldest + keep_recent))
    [ "$total" -le "$limit" ] && return 0
    for ((i = keep_oldest; i < total - keep_recent; i++)); do
        [ -d "${dirs[$i]}" ] && rm -rf -- "${dirs[$i]}"
    done
    return 0
}

backup_file() {
    local file="$1" backup base n=1
    [ -f "$file" ] || return 1
    mkdir -p "$BACKUP_DIR"
    base="${file}.bak_$(date +%Y%m%d_%H%M%S)"
    backup="$base"
    # Несколько изменений в одну секунду не должны затирать ту же копию.
    while [ -e "$backup" ]; do
        backup="${base}_${n}"
        n=$((n + 1))
    done
    if cp -p "$file" "$backup"; then
        prune_file_backups "$file"
        echo "$backup"
        return 0
    fi
    return 1
}

restore_file() {
    local file="$1" backup="$2"
    [ -f "$backup" ] || return 1
    cp -p "$backup" "$file"
}

# =========================================================
# 03. ОПРЕДЕЛЕНИЕ СИСТЕМЫ И СОСТОЯНИЕ SSH
# =========================================================
detect_system() {
    local ID="" VERSION_ID="" PRETTY_NAME=""
    if [ -r /etc/os-release ]; then
        . /etc/os-release
    fi
    SYSTEM_NAME="${PRETTY_NAME:-не определена}"
    SYSTEM_SUPPORTED=0
    case "$ID:$VERSION_ID" in
        debian:12|debian:13|ubuntu:20.04|ubuntu:22.04|ubuntu:24.04|ubuntu:25.04|ubuntu:25.10|ubuntu:26.04|ubuntu:26.10)
            SYSTEM_SUPPORTED=1 ;;
    esac
}


# На Ubuntu 22.10+ порт слушает ssh.socket, а Port в sshd_config на него
# не влияет: systemd создаёт слушатель по ListenStream из юнита. Поэтому
# фактический порт берём из сокета, если он активен.
ssh_socket_listen_port() {
    local listen
    command_exists systemctl || return 1
    systemctl is-active --quiet ssh.socket 2>/dev/null || return 1
    listen=$(systemctl show ssh.socket -p Listen --value 2>/dev/null)
    [ -n "$listen" ] || return 1
    printf '%s\n' "$listen" | grep -oE ':[0-9]{1,5} \(Stream\)' | head -n1 | tr -dc '0-9'
}

get_ssh_configured_port() {
    local port
    port=$(ssh_socket_listen_port 2>/dev/null)
    if [ -z "$port" ]; then
        port=$(sshd -T 2>/dev/null | awk 'tolower($1) == "port" {print $2; exit}')
    fi
    if [ -z "$port" ]; then
        port=$(grep -E '^[[:space:]]*Port[[:space:]]+[0-9]+' "$sshconfigfile" 2>/dev/null | awk '{print $2}' | tail -n1)
    fi
    [ -z "$port" ] && port=22
    echo "$port"
}

refresh_ssh_state() {
    ssh_port="$(get_ssh_configured_port)"
    if [ -n "${SSH_CONNECTION:-}" ]; then
        read -r ssh_client_ip ssh_client_port ssh_server_ip ssh_session_port <<< "$SSH_CONNECTION"
        running_via_ssh=1
    else
        ssh_client_ip=""
        ssh_client_port=""
        ssh_server_ip=""
        ssh_session_port=""
        running_via_ssh=0
    fi
}

show_ssh_state() {
    echo "${colors[y]}Текущая SSH-сессия${colors[x]}"
    echo
    if [ "$running_via_ssh" -eq 1 ]; then
        printf "%-24s%s:%s\n" "Клиент:" "$ssh_client_ip" "$ssh_client_port"
        printf "%-24s%s\n" "IP сервера:" "$ssh_server_ip"
        printf "%-24s%s\n" "Порт текущей сессии:" "$ssh_session_port"
        printf "%-24s%s\n" "Настроенный SSH-порт:" "$ssh_port"
        if [ "$ssh_session_port" != "$ssh_port" ]; then
            echo
            echo "${colors[r]}ВНИМАНИЕ${colors[x]}"
            echo "Текущая SSH-сессия работает через TCP/$ssh_session_port."
            echo "В конфигурации sshd уже установлен TCP/$ssh_port."
            echo "Новые подключения должны выполняться через TCP/$ssh_port."
        fi
    else
        echo "${colors[c]}Текущая сессия не является SSH-соединением.${colors[x]}"
    fi
}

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
        apt_get update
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
    if apt_get install -y "${pkg_array[@]}"; then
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
        read -r -e -i "$default_locale" -p "Введите желаемую локаль (Enter с пустой строкой для отмены): " new_locale || { echo; return 0; }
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
                apt_get update && apt_get install -y locales || { echo "${colors[r]}Не удалось установить пакет locales.${colors[x]}"; return; }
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

# =========================================================
# 05. НАСТРОЙКА РАСПОЛОЖЕНИЯ (функции; меню — в конце раздела)
# =========================================================
install_chrony() {
    echo "${colors[g]}Установка Chrony${colors[x]}"
    if command_exists chronyc && [ -f /etc/chrony/chrony.conf ]; then
        echo "${colors[y]}Chrony уже установлен.${colors[x]}"
    elif apt_get update && apt_get install -y chrony; then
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

# =========================================================
# 06. НАСТРОЙКА SSH
# =========================================================
# Проверяем глобальные настройки и Match-контекст root текущего подключения.
ssh_auth_effective() {
    local scope="$1" client="127.0.0.1" client_port server="127.0.0.1" port="22"
    local args=(-T -f "$sshconfigfile")
    if [ "$scope" = "root" ]; then
        if [ -n "${SSH_CONNECTION:-}" ]; then
            read -r client client_port server port <<< "$SSH_CONNECTION"
        fi
        args+=(-C "user=root,host=$client,addr=$client,laddr=$server,lport=$port")
    fi
    sshd "${args[@]}"
}

# Не сообщаем об успехе при другом -f/-o в команде запуска службы.
ssh_check_auth_service() {
    local start environment options=""
    start=$(systemctl show ssh.service -p ExecStart --value) || return 1
    environment=$(systemctl show ssh.service -p Environment --value) || return 1
    if [ -r /etc/default/ssh ]; then
        options=$(awk '/^[[:space:]]*SSHD_OPTS[[:space:]]*=/ {print}' /etc/default/ssh)
    fi
    if printf '%s\n' "$start" "$environment" "$options" | grep -Eq '(^|[[:space:]="])-[fo]'; then
        echo "${colors[r]}У ssh.service обнаружены параметры -f/-o. Сначала проверьте фактический конфиг и параметры запуска SSH; автоматическое изменение отменено.${colors[x]}"
        return 1
    fi
}

ssh_auth_policy_matches() {
    awk -v mode="$1" '
        {value[$1]=$2}
        END {
            kbd_off=(value["kbdinteractiveauthentication"] == "no" ||
                     value["challengeresponseauthentication"] == "no")
            common=(value["pubkeyauthentication"] == "yes" &&
                    kbd_off &&
                    value["permitemptypasswords"] == "no")
            key=(value["passwordauthentication"] == "no" &&
                 (value["permitrootlogin"] == "prohibit-password" ||
                  value["permitrootlogin"] == "without-password") &&
                 (value["authenticationmethods"] == "any" ||
                  value["authenticationmethods"] == "publickey"))
            password=(value["passwordauthentication"] == "yes" &&
                      value["permitrootlogin"] == "yes" &&
                      value["authenticationmethods"] == "any")
            exit !(common && ((mode == "key" && key) || (mode == "password" && password)))
        }
    '
}

ssh_key_policy_matches() {
    ssh_auth_policy_matches key
}


ssh_validate_auth_policy() {
    local mode="$1" scope effective
    for scope in global root; do
        if ! effective=$(ssh_auth_effective "$scope") ||
            ! printf '%s\n' "$effective" | ssh_auth_policy_matches "$mode"; then
            echo "${colors[r]}Настройки SSH ($scope) не соответствуют режиму $mode. Проверьте Include, Match и AuthenticationMethods.${colors[x]}"
            return 1
        fi
    done
}

ssh_validate_key_policy() {
    ssh_validate_auth_policy key
}


# Для смены аутентификации достаточно reload: порт и ssh.socket не меняются.
ssh_reload_auth_config() {
    if systemctl is-active --quiet ssh.service; then
        systemctl reload ssh.service 2>/dev/null || systemctl restart ssh.service
    elif systemctl is-active --quiet ssh.socket; then
        # Socket-активация: ssh.service запускается на каждое подключение и
        # читает конфиг заново. Запускать демон рядом с сокетом нельзя —
        # он попытается занять тот же порт.
        return 0
    else
        systemctl start ssh.service
    fi
}

# OpenSSH < 8.7 (Ubuntu 20.04, Debian 11) не знает директиву
# KbdInteractiveAuthentication — там она называется ChallengeResponseAuthentication.
ssh_kbd_auth_directive() {
    local major minor
    read -r major minor <<< "$(ssh -V 2>&1 | sed -n 's/^OpenSSH_\([0-9]\+\)\.\([0-9]\+\).*/\1 \2/p')"
    if [ -z "${major:-}" ]; then
        # Версию определить не удалось — считаем OpenSSH современным.
        echo KbdInteractiveAuthentication
    elif [ "$major" -gt 8 ] || { [ "$major" -eq 8 ] && [ "${minor:-0}" -ge 7 ]; }; then
        echo KbdInteractiveAuthentication
    else
        echo ChallengeResponseAuthentication
    fi
}

ssh_restore_auth_config() {
    local main_backup="$1" policy_backup="$2" policy_file="${sshconfigfile}.setup-key-auth"
    local result=0
    restore_file "$sshconfigfile" "$main_backup" || result=1
    if [ -n "$policy_backup" ]; then
        restore_file "$policy_file" "$policy_backup" || result=1
    else
        rm -f "$policy_file" || result=1
    fi
    return "$result"
}

ssh_apply_auth_policy() {
    local mode="$1" policy_file="${sshconfigfile}.setup-key-auth" main_backup policy_backup="" tmp scope effective
    case "$mode" in key|password) ;; *) return 1 ;; esac
    ssh_check_auth_service || return 1
    # Не превращаем многофакторную аутентификацию в однофакторную молча.
    for scope in global root; do
        effective=$(ssh_auth_effective "$scope") || return 1
        if printf '%s\n' "$effective" | grep -Eq '^authenticationmethods[[:space:]].*,'; then
            echo "${colors[r]}Для SSH ($scope) настроена MFA. Автоматическое изменение отменено.${colors[x]}"
            return 1
        fi
    done
    sshd -t -f "$sshconfigfile" || return 1
    main_backup=$(backup_file "$sshconfigfile") || return 1
    if [ -e "$policy_file" ]; then
        policy_backup=$(backup_file "$policy_file") || return 1
    fi
    tmp=$(mktemp) || return 1
    if ! {
        printf 'PubkeyAuthentication yes\n%s no\nPermitEmptyPasswords no\n' "$(ssh_kbd_auth_directive)"
        if [ "$mode" = "key" ]; then
            printf 'PasswordAuthentication no\nPermitRootLogin prohibit-password\nAuthenticationMethods publickey\n'
        else
            printf 'PasswordAuthentication yes\nPermitRootLogin yes\nAuthenticationMethods any\n'
        fi
    } > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if ! mv "$tmp" "$policy_file"; then
        rm -f "$tmp"
        return 1
    fi
    tmp=$(mktemp) || { ssh_restore_auth_config "$main_backup" "$policy_backup"; return 1; }
    # Include идёт первым: ранние vendor/cloud-init drop-in больше не побеждают.
    if ! {
        printf 'Include "%s"\n' "$policy_file"
        awk -v path="$policy_file" '
            tolower($1) == "include" && ($2 == path || $2 == "\"" path "\"") {next}
            {print}
        ' "$sshconfigfile"
    } > "$tmp" || ! mv "$tmp" "$sshconfigfile"; then
        rm -f "$tmp"
        ssh_restore_auth_config "$main_backup" "$policy_backup"
        return 1
    fi
    if ! sshd -t -f "$sshconfigfile" || ! ssh_validate_auth_policy "$mode"; then
        if ! ssh_restore_auth_config "$main_backup" "$policy_backup"; then
            echo "${colors[r]}Ошибка восстановления конфигурации. Бэкап: $main_backup${colors[x]}"
        fi
        echo "${colors[r]}Настройки не применены. Reload SSH не выполнялся.${colors[x]}"
        return 1
    fi
    if ! ssh_reload_auth_config || ! ssh_validate_auth_policy "$mode"; then
        echo "${colors[r]}Не удалось применить настройки SSH. Восстанавливаем конфигурацию.${colors[x]}"
        if ! ssh_restore_auth_config "$main_backup" "$policy_backup" ||
            ! sshd -t -f "$sshconfigfile" || ! ssh_reload_auth_config; then
            echo "${colors[r]}Не удалось подтвердить восстановление. Не закрывайте текущую сессию. Бэкап: $main_backup${colors[x]}"
        fi
        return 1
    fi
    if [ "$mode" = "key" ]; then
        echo "${colors[g]}Настройки SSH проверены: вход по ключу, пароль отключён, root=prohibit-password.${colors[x]}"
    else
        echo "${colors[g]}Настройки SSH разрешают root вход по паролю и ключам. Ключи сохранены.${colors[x]}"
    fi
    echo "${colors[y]}Проверьте новое подключение до закрытия текущей сессии. Проверены глобальные настройки и текущий Match-контекст root; другие контексты могут иметь отдельные правила.${colors[x]}"
    echo "${colors[c]}Бэкап: $main_backup; настройки: $policy_file${colors[x]}"
}


ssh_enable_key_only() {
    if [ ! -s "$authorizedfile" ] || ! ssh-keygen -l -f "$authorizedfile" >/dev/null 2>&1; then
        echo "${colors[r]}В $authorizedfile нет распознаваемого публичного ключа. Парольный вход не изменён.${colors[x]}"
        return 1
    fi
    echo "${colors[y]}Проверьте отдельное подключение root именно с нужным ключом, без парольной аутентификации.${colors[x]}"
    if ! confirm "Вход по ключу проверен? Отключить парольную и keyboard-interactive аутентификацию?" "n"; then
        echo "${colors[c]}Ключи сохранены. Настройки аутентификации не изменены.${colors[x]}"
        return 0
    fi
    ssh_apply_auth_policy key
}



ssh_prepare_key_directory() {
    local directory
    directory=$(dirname "$authorizedfile")
    mkdir -p "$directory" &&
        chmod 700 "$directory" &&
        chown root:root "$directory"
}

ssh_public_key_info() {
    printf '%s\n' "$1" | ssh-keygen -l -E sha256 -f /dev/stdin 2>/dev/null
}

# Snapshot не позволяет записать устаревший список после чужого изменения.
ssh_commit_authorized_keys() {
    local snapshot="$1" replacement="$2" existed="$3" backup
    if [ "$existed" -eq 1 ]; then
        if ! cmp -s "$authorizedfile" "$snapshot"; then
            echo "${colors[r]}Список ключей изменился. Повторите операцию.${colors[x]}"
            return 1
        fi
        backup=$(mktemp "${authorizedfile}.bak_$(date +%Y%m%d_%H%M%S)_XXXXXX") || return 1
        if ! cp -p "$authorizedfile" "$backup"; then
            rm -f "$backup"
            return 1
        fi
        echo "${colors[c]}Резервная копия списка ключей: $backup${colors[x]}"
    elif [ -e "$authorizedfile" ]; then
        echo "${colors[r]}Файл ключей уже создан другим процессом. Повторите операцию.${colors[x]}"
        return 1
    fi
    chmod 600 "$replacement" &&
        chown root:root "$replacement" &&
        mv "$replacement" "$authorizedfile"
}


ssh_authorize_public_key() {
    local public_key="$1" type blob comment info fingerprint snapshot replacement existed=0 result=0
    public_key="${public_key%$'\r'}"
    read -r type blob comment <<< "$public_key"
    case "$type" in
        ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;;
        *)
            echo "${colors[r]}Нужен публичный ключ OpenSSH одной строкой: ssh-rsa AAAA... или ssh-ed25519 AAAA... Приватный ключ не принимается.${colors[x]}"
            return 1 ;;
    esac
    public_key="$type $blob${comment:+ $comment}"
    if ! info=$(ssh_public_key_info "$public_key"); then
        echo "${colors[r]}Публичный ключ повреждён или неполон. Скопируйте всю строку.${colors[x]}"
        return 1
    fi
    fingerprint=$(printf '%s\n' "$info" | awk '{print $2}')
    if [ -f "$authorizedfile" ] &&
        ssh-keygen -l -E sha256 -f "$authorizedfile" 2>/dev/null |
            awk -v fp="$fingerprint" '$2 == fp {found=1} END {exit !found}'; then
        echo "${colors[c]}Ключ $fingerprint уже есть. Его существующие ограничения сохранены.${colors[x]}"
        return 0
    fi
    ssh_prepare_key_directory || return 1
    snapshot=$(mktemp) || return 1
    replacement=$(mktemp "$(dirname "$authorizedfile")/.authorized_keys.XXXXXX") ||
        { rm -f "$snapshot"; return 1; }
    if [ -e "$authorizedfile" ]; then
        existed=1
        if ! cp -p "$authorizedfile" "$snapshot"; then
            rm -f "$snapshot" "$replacement"
            return 1
        fi
    fi
    if ! {
        if [ -s "$snapshot" ]; then
            cat "$snapshot"
            printf '\n%s\n' "$public_key"
        else
            printf '%s\n' "$public_key"
        fi
    } > "$replacement" || ! ssh_commit_authorized_keys "$snapshot" "$replacement" "$existed"; then
        result=1
    fi
    rm -f "$snapshot" "$replacement"
    [ "$result" -eq 0 ] && echo "${colors[g]}Добавлен публичный ключ: $fingerprint${colors[x]}"
    return "$result"
}

ssh_import_public_key() {
    local public_key
    echo "${colors[g]}Настроить свою пару ключей: добавить публичный ключ root.${colors[x]}"
    echo "Вставьте одну полную строку из .pub (ssh-rsa AAAA... / ssh-ed25519 AAAA...). Приватный ключ остаётся у вас."
    read -r -p "Публичный ключ (Enter или 0 — назад): " public_key || return 0
    [[ -n "$public_key" && "$public_key" != "0" ]] || return 0
    ssh_authorize_public_key "$public_key" || return 1
    ssh_enable_key_only
}

ssh_create_key_pair() {
    local email directory safe_host key_directory key_path export_file
    while true; do
        read -r -p "Email для ключа (Enter или 0 — назад): " email || return 0
        [[ -n "$email" && "$email" != "0" ]] || return 0
        [[ "$email" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]] && break
        echo "${colors[r]}Некорректный email.${colors[x]}"
    done
    ssh_prepare_key_directory || return 1
    directory=$(dirname "$authorizedfile")
    safe_host="${currhostname//[^a-zA-Z0-9_.-]/_}"
    key_directory=$(mktemp -d "$directory/${safe_host:-host}-$(date +%Y%m%d_%H%M%S)-XXXXXX") || return 1
    key_path="$key_directory/id_ed25519"
    if ! ssh-keygen -q -t ed25519 -C "$email" -f "$key_path" -N ""; then
        echo "${colors[r]}Ошибка генерации ключа. Каталог: $key_directory${colors[x]}"
        return 1
    fi
    ssh_authorize_public_key "$(cat "$key_path.pub")" || return 1
    export_file="$key_path"
    if command_exists puttygen || install_package putty-tools; then
        if puttygen "$key_path" -o "$key_path.ppk" && [ -s "$key_path.ppk" ]; then
            chmod 600 "$key_path.ppk"
            export_file="$key_path.ppk"
        fi
    fi
    echo "${colors[g]}Создана отдельная пара: $key_path и $key_path.pub${colors[x]}"
    echo "Приватный ключ для скачивания: $export_file"
    # Пишем приватные данные только в интерактивный терминал, минуя --log/tee.
    if tty -s; then
        printf '\nПриватный ключ для копирования:\n' > /dev/tty
        if ! cat "$export_file" > /dev/tty; then
            echo "${colors[y]}Не удалось вывести ключ в терминал. Скачайте файл по SFTP.${colors[x]}"
        elif confirm "Приватный ключ скопирован? Удалить приватные файлы этой новой пары с сервера?" "n"; then
            rm -f "$key_path" "$key_path.ppk"
        fi
    else
        echo "Приватные данные не выводятся в лог или перенаправленный вывод. Скачайте файл по SFTP."
    fi
    ssh_enable_key_only
}

ssh_allow_password_login() {
    if [ "$(passwd -S root 2>/dev/null | awk '{print $2}')" != "P" ]; then
        echo "${colors[r]}У root не установлен рабочий пароль или он заблокирован. Сначала задайте его командой: passwd root${colors[x]}"
        return 1
    fi
    confirm_dangerous "Разрешить вход root по паролю? Все существующие ключи останутся действовать." || return 0
    ssh_check_auth_service || return 1
    ssh_apply_auth_policy password
}

ssh_manage_authorized_keys() {
    local snapshot replacement line info fingerprint selected choice result count
    local -a fingerprints=() descriptions=()
    local -A seen=()
    while true; do
        if [ ! -s "$authorizedfile" ]; then
            echo "${colors[c]}В $authorizedfile нет ключей.${colors[x]}"
            return 0
        fi
        snapshot=$(mktemp) || return 1
        cp -p "$authorizedfile" "$snapshot" || { rm -f "$snapshot"; return 1; }
        fingerprints=(); descriptions=(); seen=()
        while IFS= read -r line || [ -n "$line" ]; do
            info=$(ssh_public_key_info "$line") || continue
            fingerprint=$(printf '%s\n' "$info" | awk '{print $2}')
            [ -z "${seen[$fingerprint]:-}" ] || continue
            seen["$fingerprint"]=1
            fingerprints+=("$fingerprint")
            descriptions+=("$info")
        done < "$snapshot"
        echo "${colors[g]}Разрешённые ключи root: $authorizedfile${colors[x]}"
        count="${#fingerprints[@]}"
        if [ "$count" -eq 0 ]; then
            echo "Распознаваемые публичные ключи не найдены. Файл не изменён."
            rm -f "$snapshot"
            return 0
        fi
        for choice in "${!descriptions[@]}"; do
            printf '%d. %s\n' "$((choice + 1))" "${descriptions[$choice]}"
        done
        read -r -p "Номер ключа для отзыва (Enter или 0 — назад): " choice || choice=0
        if [[ -z "$choice" || "$choice" = "0" ]]; then rm -f "$snapshot"; return 0; fi
        if [[ ! "$choice" =~ ^[1-9][0-9]{0,5}$ ]] || [ "$choice" -gt "$count" ]; then
            echo "${colors[r]}Некорректный номер.${colors[x]}"
            rm -f "$snapshot"
            continue
        fi
        selected="${fingerprints[$((choice - 1))]}"
        if [ "$count" -eq 1 ]; then
            if ! ssh_check_auth_service || ! info=$(ssh_auth_effective root) ||
                ! printf '%s\n' "$info" | ssh_auth_policy_matches password ||
                [ "$(passwd -S root 2>/dev/null | awk '{print $2}')" != "P" ]; then
                echo "${colors[r]}Это последний ключ. Сначала разрешите парольный вход пунктом 4 и проверьте его отдельным подключением.${colors[x]}"
                rm -f "$snapshot"
                return 1
            fi
            echo "${colors[y]}Это последний ключ. Подтверждайте только после отдельного успешного входа root по паролю.${colors[x]}"
        else
            echo "${colors[y]}Убедитесь, что у вас есть другой рабочий ключ или проверенный парольный вход.${colors[x]}"
        fi
        if ! confirm_dangerous "Отозвать ключ $selected из $authorizedfile? Все записи этого ключа, включая дубли, будут удалены."; then
            rm -f "$snapshot"
            return 0
        fi
        replacement=$(mktemp "$(dirname "$authorizedfile")/.authorized_keys.XXXXXX") ||
            { rm -f "$snapshot"; return 1; }
        while IFS= read -r line || [ -n "$line" ]; do
            fingerprint=$(ssh_public_key_info "$line" | awk '{print $2}') || fingerprint=""
            [ "$fingerprint" = "$selected" ] || printf '%s\n' "$line"
        done < "$snapshot" > "$replacement"
        result=0
        ssh_commit_authorized_keys "$snapshot" "$replacement" 1 || result=1
        rm -f "$snapshot" "$replacement"
        [ "$result" -eq 0 ] && echo "${colors[g]}Ключ отозван из $authorizedfile. Остальные ключи сохранены.${colors[x]}"
        return "$result"
    done
}

setup_ssh_keys() {
    local choice
    while true; do
        echo
        echo "${colors[g]}=== Управление SSH-доступом root ===${colors[x]}"
        echo "1. Создать новую пару ключей"
        echo "2. Проверить и исправить вход по существующему ключу"
        echo "3. Показать разрешённые ключи / отозвать выбранный"
        echo "4. Разрешить парольный вход, сохранив ключи"
        echo "5. Настроить свою пару ключей (вставить публичный ключ)"
        echo "0. Назад"
        read -r -p "Выбор: " choice || return 0
        [ -z "$choice" ] && return 0
        case "$choice" in
            1) ssh_create_key_pair; pause_menu ;;
            2) ssh_enable_key_only; pause_menu ;;
            3) ssh_manage_authorized_keys; pause_menu ;;
            4) ssh_allow_password_login; pause_menu ;;
            5) ssh_import_public_key; pause_menu ;;
            0) return 0 ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
    done
}


# Socket activation требует пересоздать слушатель, а не только reload sshd.
ssh_apply_listener() {
    local socket_active="$1"
    if [ "$socket_active" -eq 1 ]; then
        systemctl daemon-reload || return 1
        # Остановка главного sshd не завершает текущие сессии (KillMode=process),
        # но освобождает порт, чтобы его занял сокет с новым ListenStream.
        systemctl stop ssh.service 2>/dev/null
        systemctl restart ssh.socket
    else
        systemctl reload ssh.service 2>/dev/null || systemctl restart ssh.service
    fi
}

ssh_tcp_accepts() {
    local port="$1" attempt
    for attempt in 1 2 3 4 5; do
        if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

# В режиме ssh.socket слушатель принадлежит systemd, а не процессу sshd,
# поэтому проверять имя процесса бессмысленно — проверяем только порт.
# Дополнительно проверяем реальное TCP-подключение по IPv4 (127.0.0.1):
# бывало, что сокет слушал только IPv6, ss показывал порт, а IPv4-клиенты
# получали Connection refused.
ssh_wait_for_port() {
    local port="$1" socket_active="${2:-0}" attempt
    for ((attempt = 0; attempt < 5; attempt++)); do
        if [ "$socket_active" -eq 1 ]; then
            if ss -H -lnt 2>/dev/null | awk -v port="$port" '
                {
                    addr = $4
                    sub(/^.*:/, "", addr)
                    if (addr == port) found = 1
                }
                END {exit !found}
            ' && ssh_tcp_accepts "$port"; then
                return 0
            fi
        elif ss -H -lntp 2>/dev/null | awk -v port="$port" '
            {
                addr = $4
                sub(/^.*:/, "", addr)
                if (addr == port && $0 ~ /"sshd(-session)?"/) found = 1
            }
            END {exit !found}
        ' && ssh_tcp_accepts "$port"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

change_ssh_port() {
    echo "${colors[g]}Изменение порта SSH${colors[x]}"
    echo "Текущий настроенный порт: $ssh_port"
    read -r -p "Введите новый порт (1-65535, 0 — случайный 1025-49150, Enter — отмена): " new_port_input || return 0

    local new_port socket_active=0 old_port effective_ports
    if [ -z "$new_port_input" ]; then
        echo "${colors[c]}Отменено, порт не изменён.${colors[x]}"
        return 0
    elif [ "$new_port_input" = "0" ]; then
        new_port=$(( RANDOM % 48126 + 1025 ))
    elif validate_port "$new_port_input"; then
        new_port="$new_port_input"
    else
        echo "${colors[r]}Некорректный порт.${colors[x]}"
        return 1
    fi

    if command_exists ss && ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${new_port}\$"; then
        echo "${colors[r]}Порт $new_port уже занят другим процессом.${colors[x]}"
        confirm "Всё равно продолжить?" "n" || return 1
    fi

    command_exists ss || { echo "${colors[r]}Для проверки SSH-порта необходим ss (iproute2).${colors[x]}"; return 1; }
    old_port=$(get_ssh_configured_port)
    if systemctl is-active --quiet ssh.socket; then
        socket_active=1
        # Остановка главного sshd не должна завершить текущие SSH-сессии.
        if [ "$(systemctl show ssh.service -p KillMode --value)" != "process" ]; then
            echo "${colors[r]}Нестандартный KillMode у ssh.service: безопасная смена сокета из SSH-сессии не гарантирована.${colors[x]}"
            return 1
        fi
        echo "${colors[c]}Обнаружен ssh.socket — обновляем сокет и службу SSH.${colors[x]}"
    fi

    local backup
    backup=$(backup_file "$sshconfigfile")
    if [ -z "$backup" ]; then
        echo "${colors[r]}Не удалось создать резервную копию sshd_config.${colors[x]}"
        return 1
    fi

    if grep -qE '^[[:space:]]*#*[[:space:]]*Port[[:space:]]+[0-9]+' "$sshconfigfile"; then
        sed -i -E "s/^[[:space:]]*#*[[:space:]]*Port[[:space:]]+[0-9]+/Port $new_port/" "$sshconfigfile"
    else
        echo "Port $new_port" >> "$sshconfigfile"
    fi

    local errfile
    errfile=$(mktemp)
    if sshd -t 2>"$errfile"; then
        :
    else
        echo "${colors[r]}Ошибка в конфигурации sshd:${colors[x]}"
        cat "$errfile"
        rm -f "$errfile"
        restore_file "$sshconfigfile" "$backup"
        echo "${colors[y]}Конфигурация восстановлена из резервной копии.${colors[x]}"
        return 1
    fi

    effective_ports=$(sshd -T 2>/dev/null | awk 'tolower($1) == "port" {print $2}' | sort -nu)
    if [ "$effective_ports" != "$new_port" ]; then
        echo "${colors[r]}Итоговые порты sshd: $effective_ports. Проверьте Port в Include-файлах; изменение отменено.${colors[x]}"
        restore_file "$sshconfigfile" "$backup"
        rm -f "$errfile"
        return 1
    fi

    # При socket-активации Port в sshd_config игнорируется: порт задаёт
    # ListenStream в юните ssh.socket. Пишем drop-in поверх vendor-юнита.
    local socket_dropin="" socket_backup=""
    if [ "$socket_active" -eq 1 ]; then
        socket_dropin="/etc/systemd/system/ssh.socket.d/10-setup-sh-port.conf"
        mkdir -p "$(dirname "$socket_dropin")" || { restore_file "$sshconfigfile" "$backup"; rm -f "$errfile"; return 1; }
        [ -f "$socket_dropin" ] && socket_backup=$(backup_file "$socket_dropin")
        {
            echo "[Socket]"
            echo "ListenStream="
            echo "ListenStream=0.0.0.0:${new_port}"
            echo "ListenStream=[::]:${new_port}"
        } > "$socket_dropin" || { restore_file "$sshconfigfile" "$backup"; rm -f "$errfile"; return 1; }
        chmod 644 "$socket_dropin"
        echo "${colors[c]}ssh.socket: ListenStream=$new_port ($socket_dropin)${colors[x]}"
    fi

    if ufw_is_installed 2>/dev/null && ufw_is_active 2>/dev/null; then
        if ! ufw status | grep -qE "^${new_port}/tcp"; then
            echo "${colors[y]}UFW активен, но порт $new_port ещё не разрешён.${colors[x]}"
            if confirm "Разрешить TCP/$new_port в UFW перед применением?" "y"; then
                ufw allow "${new_port}/tcp" comment "SSH"
            else
                echo "${colors[r]}Внимание: без правила UFW новые подключения на $new_port могут быть заблокированы.${colors[x]}"
            fi
        fi
    fi

    if ssh_apply_listener "$socket_active" &&
        { if [ "$socket_active" -eq 1 ]; then systemctl is-active --quiet ssh.socket; else systemctl is-active --quiet ssh.service; fi; } &&
        ssh_wait_for_port "$new_port" "$socket_active"; then
        ssh_port="$new_port"
        rm -f "$errfile"
        echo "${colors[g]}SSH слушает TCP/$ssh_port.${colors[x]}"
        echo "${colors[y]}Проверьте новое SSH-подключение, прежде чем закрывать текущую сессию. Внешний файрвол проверяется отдельно.${colors[x]}"
        return 0
    fi

    echo "${colors[r]}Новый SSH-порт не применён. Восстанавливаем конфигурацию из $backup.${colors[x]}"
    if [ -n "$socket_dropin" ]; then
        if [ -n "$socket_backup" ]; then
            restore_file "$socket_dropin" "$socket_backup"
        else
            rm -f "$socket_dropin"
        fi
    fi
    if restore_file "$sshconfigfile" "$backup" &&
        ssh_apply_listener "$socket_active" &&
        ssh_wait_for_port "$old_port" "$socket_active"; then
        ssh_port="$old_port"
        echo "${colors[y]}Конфигурация восстановлена, SSH слушает TCP/$old_port.${colors[x]}"
    else
        echo "${colors[r]}Не удалось подтвердить восстановление SSH. Не закрывайте текущую сессию; проверьте службу через консоль.${colors[x]}"
    fi
    rm -f "$errfile"
    return 1
}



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

# --- Сводка состояния и главное меню UFW ---
# Реально слушающие TCP/UDP порты — не зависит от состояния/правил UFW.
# Нужно для случая "зашли настраивать UFW на уже работающем сервере"
# (например, FastPanel с его 80/443/FTP) — правила UFW тут ни при чём,
# порт слушается и доступен снаружи независимо от того, что скажет UFW,
# пока сам UFW не включён (или включён, но правила это явно не разрешают
# и не запрещают — связи между списком правил и реальным listen нет).
ufw_listening_ports() {
    command_exists ss || return 0
    {
        ss -tlnp 2>/dev/null | tail -n +2 | awk '{print "tcp", $4, $NF}'
        ss -ulnp 2>/dev/null | tail -n +2 | awk '{print "udp", $4, $NF}'
    } | while read -r proto addr proc; do
        local port host scope
        port="${addr##*:}"
        host="${addr%:*}"
        # 0.0.0.0/[::] — слушает на всех интерфейсах, реально доступно снаружи
        # (если не блокирует UFW). 127.0.0.1/[::1] — только с этой же машины,
        # например SSH-туннель/port-forward: такое не нужно "закрывать", оно
        # и так снаружи не видно. Конкретный IP — привязано только к нему.
        case "$host" in
            0.0.0.0|"[::]") scope="" ;;
            127.0.0.1|"[::1]") scope="localhost" ;;
            *) scope="$host" ;;
        esac
        proc=$(echo "$proc" | sed -n 's/.*(("\([^"]*\)".*/\1/p')
        printf "%s/%s\t%s\t%s\n" "$proto" "$port" "${proc:-?}" "$scope"
    done | sort -t/ -k2,2n -k1,1 | uniq
}

ufw_show_summary() {
    local installed="нет" status="—" ipv6="—" logging="—" default_in default_out default_routed rules_count=0
    if ufw_is_installed; then
        installed="да"
        status=$(ufw status | awk -F': ' '/^Status/{print $2}')
        if grep -qi '^IPV6=yes' /etc/default/ufw 2>/dev/null; then ipv6="включён"; else ipv6="выключен"; fi
        logging=$(ufw_show_logging | awk -F': ' '{print $2}')
        default_in=$(ufw status verbose | grep -i "Default:" | sed -n 's/.*Default: \([a-z]*\) (incoming).*/\1/p')
        default_out=$(ufw status verbose | grep -i "Default:" | sed -n 's/.*, \([a-z]*\) (outgoing).*/\1/p')
        default_routed=$(ufw status verbose | grep -i "Default:" | sed -n 's/.*, \([a-z]*\) (routed).*/\1/p')
        rules_count=$(ufw status numbered | grep -c "^\[")
    fi

    echo "${colors[g]}=== UFW ===${colors[x]}"
    echo
    printf "%-18s%s\n" "Installed:" "$installed"
    printf "%-18s%s\n" "Status:" "$status"
    printf "%-18s%s\n" "Logging:" "$logging"
    printf "%-18s%s\n" "IPv6:" "$ipv6"
    echo
    echo "Default:"
    printf " %-17s%s\n" "incoming:" "${default_in:-—}"
    printf " %-17s%s\n" "outgoing:" "${default_out:-—}"
    printf " %-17s%s\n" "routed:" "${default_routed:-—}"
    echo
    printf "%-18s%s\n" "SSH configured:" "TCP/$ssh_port"
    [ -n "$ssh_session_port" ] && printf "%-18s%s\n" "SSH session:" "TCP/$ssh_session_port"
    [ -n "$ssh_client_ip" ] && printf "%-18s%s\n" "SSH client:" "$ssh_client_ip"
    echo
    printf "%-18s%s\n" "Rules:" "$rules_count"
    echo
    echo "${colors[p]}${colors[b]}Реально слушающие порты (не зависит от правил UFW):${colors[x]}"
    local ports_info
    ports_info=$(ufw_listening_ports)
    if [ -n "$ports_info" ]; then
        echo "$ports_info" | while IFS=$'\t' read -r portproto proc scope; do
            case "$scope" in
                "") printf "${colors[p]} %-10s${colors[x]}%s\n" "$portproto" "$proc" ;;
                localhost) printf "${colors[c]} %-10s${colors[x]}%-18s${colors[c]}(только localhost, снаружи недоступен)${colors[x]}\n" "$portproto" "$proc" ;;
                *) printf "${colors[p]} %-10s${colors[x]}%-18s${colors[c]}(только $scope)${colors[x]}\n" "$portproto" "$proc" ;;
            esac
        done
    else
        echo "  —"
    fi
}

ufw_menu() {
    local c
    if ! ufw_is_installed; then
        if confirm "UFW не установлен. Установить?" "y"; then
            ufw_install || return
        else
            return
        fi
    fi
    while true; do
        menu_break
        ufw_show_summary
        echo
        echo "1.  Управление UFW"
        echo "2.  Показать правила"
        echo "3.  Правила портов"
        echo "4.  Правила IP / подсетей"
        echo "5.  Правила интерфейсов"
        echo "6.  Исходящий трафик"
        echo "7.  Routed / Forward"
        echo "8.  Защита SSH"
        echo "9.  Профили приложений"
        echo "10. Логирование"
        echo "11. Политики по умолчанию"
        echo "12. Расширенный конструктор правила"
        echo "13. Резервная копия / восстановление"
        echo "0.  Назад"
        read -r -p "${colors[y]}Выбор:${colors[x]} " c || return 0
        [ -z "$c" ] && return 0
        case "$c" in
            1) ufw_service_menu ;;
            2) ufw_show_verbose_status; pause_menu ;;
            3) ufw_ports_menu ;;
            4) ufw_ip_menu ;;
            5) ufw_interface_menu ;;
            6) ufw_outgoing_menu ;;
            7) ufw_routed_menu ;;
            8) ufw_ssh_menu ;;
            9) ufw_app_menu ;;
            10) ufw_logging_menu ;;
            11) ufw_set_default_policies; pause_menu ;;
            12) ufw_rule_builder; pause_menu ;;
            13) ufw_backup_menu ;;
            0) return ;;
            *) echo "${colors[r]}Неверный выбор.${colors[x]}" ;;
        esac
    done
}

configure_ufw() {
    ufw_menu
}

# =========================================================
# 09. НАСТРОЙКА ПОЛЬЗОВАТЕЛЕЙ
# =========================================================
add_new_user() {
    echo "${colors[g]}Добавление пользователя${colors[x]}"
    local login_dir="${PWD}/login"
    mkdir -p "$login_dir"
    chmod 700 "$login_dir"

    local existing_files=()
    while IFS= read -r -d '' file; do
        existing_files+=("$file")
    done < <(find "$login_dir" -maxdepth 1 -name '*_temp_*.txt' -print0 2>/dev/null | sort -z)
    local total_files=${#existing_files[@]}

    if [ "$total_files" -gt 0 ]; then
        echo "${colors[c]}Найдены сохранённые данные для входа ($total_files):${colors[x]}"
        echo ""
        for i in "${!existing_files[@]}"; do
            echo "$((i + 1))) $(basename "${existing_files[$i]}")"
        done
        echo ""
        while true; do
            read -r -p "Показать содержимое файла (введи номер или Enter для пропуска): " file_choice
            if [ -z "$file_choice" ]; then
                echo "${colors[g]}Пропускаем просмотр.${colors[x]}"
                break
            elif [[ "$file_choice" =~ ^[0-9]+$ ]] && [ "$file_choice" -ge 1 ] && [ "$file_choice" -le "$total_files" ]; then
                local selected_index=$((file_choice - 1))
                local selected_file="${existing_files[$selected_index]}"
                if [ -f "$selected_file" ]; then
                    echo ""
                    echo "${colors[g]}=== $(basename "$selected_file") ===${colors[x]}"
                    cat "$selected_file"
                    echo ""
                    if confirm "${colors[y]}Показать ещё один файл?${colors[x]}" "n"; then
                        continue
                    else
                        break
                    fi
                else
                    echo "${colors[r]}Файл не найден.${colors[x]}"
                fi
            else
                echo "${colors[r]}Неверный номер. Введите 1-$total_files или Enter для пропуска.${colors[x]}"
            fi
        done
        echo ""
    fi

    if confirm "Хотите добавить нового пользователя?" "n"; then
        mapfile -t all_users < <(awk -F: '$3 >= 1000 && $3 < 65534 {print $1}' /etc/passwd | sort)
        local total_users=${#all_users[@]}

        if [ "$total_users" -gt 0 ]; then
            echo "${colors[c]}Существующие пользователи в системе ($total_users):${colors[x]}"
            local per_page=36 cols=3 page=0
            local total_pages=$(( (total_users + per_page - 1) / per_page ))
            while true; do
                menu_break
                echo "${colors[g]}=== Существующие пользователи (страница $((page + 1)) из $total_pages) ===${colors[x]}"
                echo "---------------------------------"
                local start=$((page * per_page))
                local page_users=("${all_users[@]:$start:$per_page}")
                local page_count=${#page_users[@]}
                local col_size=$(( (page_count + cols - 1) / cols ))
                for row in $(seq 0 $((col_size - 1))); do
                    local line=""
                    for col in $(seq 0 $((cols - 1))); do
                        local idx=$((col * col_size + row))
                        if [ "$idx" -lt "$page_count" ]; then
                            local user="${page_users[$idx]}"
                            local sudo_mark=""
                            if id -nG "$user" 2>/dev/null | grep -qw "sudo"; then
                                sudo_mark="${colors[y]}*${colors[x]}"
                            fi
                            line+=$(printf "%-15s" "$user$sudo_mark")
                        fi
                    done
                    echo "$line"
                done
                echo "---------------------------------"
                echo "${colors[c]}* = пользователь в группе sudo${colors[x]}"
                echo ""
                if [ "$total_pages" -gt 1 ]; then
                    echo "Навигация: [N]ext [B]ack [Q]Продолжить"
                    read -r -p "Выберите действие: " nav_choice
                    case $nav_choice in
                        [Nn])
                            if [ $((page + 1)) -lt "$total_pages" ]; then ((page++)); else echo "${colors[r]}Это последняя страница.${colors[x]}"; sleep 1; fi
                            ;;
                        [Bb])
                            if [ "$page" -gt 0 ]; then ((page--)); else echo "${colors[r]}Это первая страница.${colors[x]}"; sleep 1; fi
                            ;;
                        [Qq]) break ;;
                        *) echo "${colors[r]}Неверный ввод. Продолжаем...${colors[x]}"; sleep 1; break ;;
                    esac
                else
                    echo "${colors[g]}Все пользователи показаны. Нажмите Enter для продолжения...${colors[x]}"
                    read -r
                    break
                fi
            done
        else
            echo "${colors[r]}В системе нет обычных пользователей.${colors[x]}"
        fi

        menu_break
        echo "${colors[g]}=== Создание нового пользователя ===${colors[x]}"
        while true; do
            read -r -p "Введите имя: " new_user || { echo; echo "${colors[c]}Отменено.${colors[x]}"; return 0; }
            if [[ "$new_user" =~ ^[a-zA-Z0-9_]+$ ]] && ! id -u "$new_user" >/dev/null 2>&1; then
                break
            else
                echo "${colors[r]}Неверное имя или пользователь существует.${colors[x]}"
            fi
        done

        while true; do
            read -s -r -p "Введите пароль: " new_user_password || { echo; echo "${colors[c]}Отменено.${colors[x]}"; return 0; }
            echo
            read -s -r -p "Повторите пароль: " new_user_password_confirm || { echo; echo "${colors[c]}Отменено.${colors[x]}"; return 0; }
            echo
            [ -n "$new_user_password" ] && [ "$new_user_password" = "$new_user_password_confirm" ] && break
            echo "${colors[r]}Пароли не совпадают или пустые.${colors[x]}"
        done

        if ! useradd -m -s /bin/bash "$new_user"; then
            echo "${colors[r]}Не удалось создать пользователя '$new_user'.${colors[x]}"
            return 1
        fi
        chpasswd <<< "$new_user:$new_user_password"

        local user_ssh_dir="/home/$new_user/.ssh"
        mkdir -p "$user_ssh_dir"
        local user_key_path="$user_ssh_dir/id_rsa"
        ssh-keygen -t rsa -b 4096 -C "$new_user@$currhostname" -f "$user_key_path" -N "" >/dev/null 2>&1

        local user_ppk_path=""
        if command -v puttygen >/dev/null 2>&1; then
            user_ppk_path="$user_ssh_dir/$new_user.ppk"
            puttygen "$user_key_path" -o "$user_ppk_path" 2>/dev/null
        fi

        chmod 700 "$user_ssh_dir"
        chmod 600 "$user_key_path"
        [ -f "$user_ppk_path" ] && chmod 600 "$user_ppk_path"
        cat "$user_key_path.pub" > "$user_ssh_dir/authorized_keys"
        chmod 600 "$user_ssh_dir/authorized_keys"
        chown -R "$new_user:$new_user" "$user_ssh_dir"

        local pass_file="${login_dir}/${new_user}_temp_${DATE}.txt"
        {
            echo "=== Временные данные для входа ==="
            echo "Дата: $(date '+%Y-%m-%d %H:%M:%S')"
            echo "Пользователь: $new_user"
            echo "Пароль: $new_user_password"
            echo "SSH Ключ (private): $user_key_path"
            [ -n "$user_ppk_path" ] && echo "SSH Ключ (PPK): $user_ppk_path"
            echo "==================================="
        } > "$pass_file"
        chmod 600 "$pass_file"

        echo -e "${colors[y]}Данные для '$new_user' сохранены в: ${pass_file}${colors[x]}"
        echo -e "${colors[r]}СКАЧАЙТЕ ЭТОТ ФАЙЛ И УДАЛИТЕ ЕГО С СЕРВЕРА!${colors[x]}"
        echo -e "${colors[r]}WARNING: this file contains a plaintext password and points to an unencrypted private key ($user_key_path). Download it and delete it (and the key) from the server!${colors[x]}"
        unset new_user_password

        local old_files=()
        for f in "$login_dir"/"${new_user}"_temp_*.txt; do
            [ -e "$f" ] || continue
            [[ "$f" != "$pass_file" ]] && old_files+=("$f")
        done
        if [ "${#old_files[@]}" -gt 0 ]; then
            echo "${colors[r]}Найдены старые файлы для '$new_user':${colors[x]}"
            printf '  %s\n' "${old_files[@]}"
            if confirm "Удалить старые файлы?" "y"; then
                rm -f "${old_files[@]}"
                echo "${colors[g]}Старые файлы удалены.${colors[x]}"
            fi
        fi

        if confirm "${colors[y]}Добавить пользователя '$new_user' в группу sudo?${colors[x]}" "y"; then
            if getent group sudo >/dev/null; then
                usermod -aG sudo "$new_user"
                echo "${colors[y]}Пользователь добавлен в группу sudo.${colors[x]}"
            else
                echo "${colors[r]}Группа sudo не найдена. Пропускаем.${colors[x]}"
            fi
        fi

        mkdir -p "/home/$new_user"/{.config,.local/share}
        chown -R "$new_user:$new_user" "/home/$new_user"

        if confirm "Создать дополнительные папки (backup projects)?${colors[x]}" "n"; then
            read -r -p "Папки через пробел: " custom_folders
            for folder in $custom_folders; do
                mkdir -p "/home/$new_user/$folder"
                chown "$new_user:$new_user" "/home/$new_user/$folder"
            done
        fi

        touch "/home/$new_user/.bashrc"
        chown "$new_user:$new_user" "/home/$new_user/.bashrc"
        echo "${colors[y]}Пользователь '$new_user' настроен и готов к входу по паролю и ключу.${colors[x]}"
        echo "${colors[c]}Пароль временный — попросите пользователя сменить его командой passwd после первого входа.${colors[x]}"
    fi
}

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

# =========================================================
# 12. ВНЕШНИЕ УСТАНОВЩИКИ
# =========================================================
setup_lamp() {
echo "${colors[g]}Настройка LAMP/LEMP${colors[x]}"
local lamp_dir="${PWD}"
local lamp_script="${lamp_dir}/lamp.sh"
# Скачиваем если нет или предлагаем обновить
if [ -f "$lamp_script" ]; then
echo "${colors[y]}Найден существующий lamp.sh: $lamp_script${colors[x]}"
if confirm "${colors[y]}Скачать актуальную версию с GitHub?${colors[x]}" "n"; then
if wget -q --timeout=30 -O "${lamp_script}.new" "$LAMP_URL" 2>/dev/null && [ -s "${lamp_script}.new" ]; then
local lamp_backup
lamp_backup=$(backup_file "$lamp_script" 2>/dev/null) || lamp_backup=""
if [ -z "$lamp_backup" ]; then
lamp_backup="${lamp_script}.bak_${DATE}"
cp "$lamp_script" "$lamp_backup"
prune_file_backups "$lamp_script"
fi
mv "${lamp_script}.new" "$lamp_script"
echo "${colors[g]}Обновлён. Старая версия: ${lamp_backup}${colors[x]}"
else
rm -f "${lamp_script}.new"
echo "${colors[r]}Ошибка загрузки. Используем существующий скрипт.${colors[x]}"
fi
fi
else
echo "${colors[c]}Скачиваю lamp.sh с GitHub...${colors[x]}"
if wget -q --timeout=30 -O "$lamp_script" "$LAMP_URL" 2>/dev/null && [ -s "$lamp_script" ]; then
echo "${colors[g]}Загружено: $lamp_script${colors[x]}"
else
rm -f "$lamp_script"
echo "${colors[r]}Ошибка загрузки lamp.sh с GitHub.${colors[x]}"
echo "${colors[y]}Проверьте доступ к: $LAMP_URL${colors[x]}"
return 1
fi
fi
chmod +x "$lamp_script"
# MariaDB 11.8 на Ubuntu 26.10+ поставляет только клиент mariadb, без
# симлинка mysql, а внешний lamp.sh вызывает mysql. Пробрасываем обёртку
# в дочерний bash, чтобы установка MariaDB отработала и на таких системах.
if ! command_exists mysql && command_exists mariadb; then
    mysql() { mariadb "$@"; }
    export -f mysql
fi
echo ""
echo "${colors[g]}Запуск lamp.sh...${colors[x]}"
echo "${colors[c]}Скрипт останется в: $lamp_script${colors[x]}"
echo ""
bash "$lamp_script"
}

# =========================================================
# 13. ОБСЛУЖИВАНИЕ СИСТЕМЫ
# =========================================================
clean_apt_cache() {
    echo "${colors[g]}Очистка системного кэша${colors[x]}"
    if confirm "${colors[y]}Очистить кэш и историю?${colors[x]}" "n"; then
        apt-get clean 2>/dev/null
        rm -rf /var/cache/apt/archives/* /var/lib/apt/lists/*
        if [ -n "$BASH" ]; then
            history -c
            [ -f ~/.bash_history ] && cat /dev/null > ~/.bash_history
        fi
        echo "${colors[y]}Готово!${colors[x]}"
    fi
}

reboot_system() {
    echo "${colors[g]}Завершение настройки${colors[x]}"
    if confirm "${colors[r]}Перезагрузить систему?${colors[x]}" "n"; then
        reboot
    fi
}

# =========================================================
# 14. ГЛАВНОЕ МЕНЮ
# =========================================================

# Первоначальное определение ОС и SSH-сессии.
detect_system
refresh_ssh_state

while true; do
    menu_break
    echo "${colors[g]}=== Настройка Debian/Ubuntu ===${colors[x]}"
    echo "${colors[c]}Система: $SYSTEM_NAME${colors[x]}"
    [ "$SYSTEM_SUPPORTED" -eq 1 ] || echo "${colors[y]}Эта версия ОС не входит в целевой список скрипта.${colors[x]}"
    echo "${colors[r]}Задайте предварительно пароль для root командой 'sudo passwd root'.${colors[x]}"
    echo
    echo "${colors[y]}Выберите номер нужного пункта:${colors[x]}"
    echo
    echo "${colors[c]}1.${colors[x]}  ${colors[g]}Установка ПО${colors[x]}"
    echo "${colors[c]}2.${colors[x]}  ${colors[g]}Настройка сети${colors[x]}"
    echo "${colors[c]}3.${colors[x]}  ${colors[g]}Изменить локаль${colors[x]}"
    echo "${colors[c]}4.${colors[x]}  ${colors[g]}Настройка NTP${colors[x]}"
    echo "${colors[c]}5.${colors[x]}  ${colors[g]}Управление SSH-ключами и входом${colors[x]}"
    echo "${colors[c]}6.${colors[x]}  ${colors[g]}Изменить порт SSH${colors[x]}"
    echo "${colors[c]}7.${colors[x]}  ${colors[g]}Установить и настроить UFW${colors[x]}"
    echo "${colors[c]}8.${colors[x]}  ${colors[g]}Добавить пользователя${colors[x]}"
    echo "${colors[c]}9.${colors[x]}  ${colors[g]}Настроить Fail2Ban${colors[x]}"
    echo "${colors[c]}10.${colors[x]} ${colors[g]}Настройка вывода информации в консоль SSH через MOTD${colors[x]}"
    echo "${colors[c]}11.${colors[x]} ${colors[g]}Настройка LAMP/LEMP${colors[x]}"
    echo "${colors[c]}12.${colors[x]} ${colors[g]}Очистить apt кеш и историю${colors[x]}"
    echo "${colors[c]}13.${colors[x]} ${colors[g]}Перезагрузить систему${colors[x]}"
    echo "${colors[c]}0.${colors[x]}  Выход"
    echo
    read -r -p "${colors[y]}Введите номер:${colors[x]} " choice || exit 0
    [ -z "$choice" ] && continue
    case $choice in
        1)  software_menu ;;
        2)  network_menu ;;
        3)  setup_locale; pause_menu ;;
        4)  location_menu ;;
        5)  setup_ssh_keys ;;
        6)  change_ssh_port; pause_menu ;;
        7)  configure_ufw ;;
        8)  add_new_user; pause_menu ;;
        9)  setup_fail2ban ;;
        10) motd_menu ;;
        11) setup_lamp; pause_menu ;;
        12) clean_apt_cache; pause_menu ;;
        13) reboot_system; pause_menu ;;
        0)  exit 0 ;;
        *)  echo "${colors[r]}Неверный выбор.${colors[x]}"; pause_menu ;;
    esac
done
