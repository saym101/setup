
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


