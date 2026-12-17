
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
