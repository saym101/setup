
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
