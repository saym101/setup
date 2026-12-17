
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
