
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
