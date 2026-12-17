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
