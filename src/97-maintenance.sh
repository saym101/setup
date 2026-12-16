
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
