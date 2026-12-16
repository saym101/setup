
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
        apt-get update
        APT_UPDATED=1
    fi
    apt-get install -y "$pkg"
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

backup_file() {
    local file="$1" backup
    [ -f "$file" ] || return 1
    mkdir -p "$BACKUP_DIR"
    backup="${file}.bak_$(date +%Y%m%d_%H%M%S)"
    if cp -p "$file" "$backup"; then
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
