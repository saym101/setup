#!/bin/bash
# Служба SSH и сокет имитируются; конфиги и ключи создаются только в mktemp.
set -eu
script="${1:-setup.sh}"
fixture_root=$(mktemp -d)
trap 'rm -rf "$fixture_root"' EXIT
awk '/^ssh_auth_effective\(\)/ {copy=1} /^setup_ssh_keys\(\)/ {exit} copy {print}' "$script" > "$fixture_root/helpers"
sed -i "s|/etc/default/ssh|$fixture_root/default-ssh|g" "$fixture_root/helpers"
source "$fixture_root/helpers"
[ "$(grep -c '^setup_ssh_keys()' "$script")" = 1 ]
source <(sed -n '/^setup_ssh_keys()/,/^}/p' "$script")
declare -A colors=([g]="" [r]="" [y]="" [c]="" [x]="")
SSH_CONNECTION="192.0.2.5 45000 192.0.2.10 2222"
sshconfigfile="$fixture_root/sshd_config"
authorizedfile="$fixture_root/authorized_keys"
ssh-keygen -q -t ed25519 -N '' -f "$fixture_root/testkey"
cp "$fixture_root/testkey.pub" "$authorizedfile"
command_exists() { command -v "$1" >/dev/null; }
confirm() {
    if [[ "$1" == *"создать новую пару"* ]]; then return 1; fi
    [ "$answer" = yes ]
}
backup_file() {
    cp "$1" "$1.backup"
    printf '%s\n' "$1.backup"
}
restore_file() { cp "$2" "$1"; }
# Модель Include: первое значение побеждает, как в sshd_config.
mock_read_config() {
    local file="$1" key value rest child pattern
    while read -r key value rest; do
        case "${key,,}" in
            include)
                pattern="${value%\"}"; pattern="${pattern#\"}"
                for child in $pattern; do
                    [ ! -f "$child" ] || mock_read_config "$child"
                done ;;
            pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|permitemptypasswords|permitrootlogin|authenticationmethods)
                key="${key,,}"
                [ -n "${values[$key]:-}" ] || values["$key"]="$value" ;;
        esac
    done < "$file"
}
sshd() {
    printf '%s\n' "$*" >> "$fixture_root/sshd_calls"
    if [ "$1" = -t ]; then
        if [ "$scenario" = syntax ] && [ -e "${sshconfigfile}.setup-key-auth" ]; then return 1; fi
        return 0
    fi
    declare -A values=()
    mock_read_config "$sshconfigfile"
    : "${values[pubkeyauthentication]:=yes}" "${values[passwordauthentication]:=yes}"
    : "${values[kbdinteractiveauthentication]:=yes}" "${values[permitemptypasswords]:=no}"
    : "${values[permitrootlogin]:=yes}" "${values[authenticationmethods]:=any}"
    if [ "$scenario" = match ] && [[ "$*" == *"-C "* ]]; then
        values[passwordauthentication]=yes
    fi
    if [ "$scenario" = root_disabled ] && [[ "$*" == *"-C "* ]]; then
        values[permitrootlogin]=no
    fi
    if [ "$scenario" = mfa ]; then values[authenticationmethods]=publickey,password; fi
    if [ "$scenario" = compatibility ]; then
        values[permitrootlogin]=without-password
    fi
    for key in "${!values[@]}"; do printf '%s %s\n' "$key" "${values[$key]}"; done
}
systemctl() {
    if [ "$1" = show ]; then
        case "$*" in
            *ExecStart*)
                if [ "$scenario" = custom_config ]; then echo "/usr/sbin/sshd -f /other.conf"; else echo "/usr/sbin/sshd -D"; fi ;;
            *Environment*)
                [ "$scenario" != custom_options ] || echo 'SSHD_OPTS=-oPasswordAuthentication=yes' ;;
        esac
        return 0
    fi
    printf '%s\n' "$*" >> "$fixture_root/service_calls"
    case "$1" in
        is-active) [ "$service_active" = yes ] ;;
        reload)
            if [ "$scenario" = reload_failure ] && [ ! -f "$fixture_root/reload_failed" ]; then
                touch "$fixture_root/reload_failed"; return 1
            fi ;;
        start) return 0 ;;
        *) echo "Unexpected systemctl operation: $*" >&2; return 9 ;;
    esac
}
reset_case() {
    scenario="$1"; answer=yes; service_active=yes
    rm -f "${sshconfigfile}.setup-key-auth" "$fixture_root/reload_failed"
    : > "$fixture_root/service_calls"; : > "$fixture_root/sshd_calls"
    mkdir -p "$fixture_root/sshd_config.d"
    printf 'PasswordAuthentication yes\nPermitRootLogin yes\nKbdInteractiveAuthentication yes\n' > "$fixture_root/sshd_config.d/00-password-login.conf"
    printf 'PasswordAuthentication yes\n' > "$fixture_root/sshd_config.d/60-cloudimg-settings.conf"
    printf 'Include "%s/sshd_config.d/*.conf"\nPort 2222\nPasswordAuthentication no\nPermitRootLogin prohibit-password\nPubkeyAuthentication yes\nKbdInteractiveAuthentication no\nPermitEmptyPasswords no\n' "$fixture_root" > "$sshconfigfile"
    cp "$sshconfigfile" "$fixture_root/original"
}
reset_case success
ssh_enable_key_only > "$fixture_root/output"
ssh_validate_key_policy
grep -q '^reload ssh.service$' "$fixture_root/service_calls"
! grep -q 'ssh.socket\|stop\|restart' "$fixture_root/service_calls"
grep -q '^PasswordAuthentication yes$' "$fixture_root/sshd_config.d/00-password-login.conf"
[ "$(head -1 "$sshconfigfile")" = "Include \"${sshconfigfile}.setup-key-auth\"" ]
grep -q 'user=root,host=192.0.2.5,addr=192.0.2.5,laddr=192.0.2.10,lport=2222' "$fixture_root/sshd_calls"
echo 'PASS: vendor yes is overridden; root context is checked; only reload is used'

ssh_enable_key_only > "$fixture_root/output"
[ "$(grep -Fc "Include \"${sshconfigfile}.setup-key-auth\"" "$sshconfigfile")" = 1 ]
echo 'PASS: repeated application has one managed Include'

reset_case decline
answer=no
ssh_enable_key_only > "$fixture_root/output"
cmp "$sshconfigfile" "$fixture_root/original"
[ ! -e "${sshconfigfile}.setup-key-auth" ]
[ ! -s "$fixture_root/service_calls" ]
echo 'PASS: declining key verification preserves authentication'

reset_case empty_keys
cp "$authorizedfile" "$fixture_root/saved.pub"; : > "$authorizedfile"
if ssh_enable_key_only > "$fixture_root/output"; then exit 1; fi
cmp "$sshconfigfile" "$fixture_root/original"
[ ! -s "$fixture_root/service_calls" ]
cp "$fixture_root/saved.pub" "$authorizedfile"
echo 'PASS: missing public keys prevent password disabling'

reset_case invalid_key
cp "$authorizedfile" "$fixture_root/saved.pub"
printf 'not-a-public-key\n' > "$authorizedfile"
if ssh_enable_key_only > "$fixture_root/output"; then exit 1; fi
cmp "$sshconfigfile" "$fixture_root/original"
[ ! -s "$fixture_root/service_calls" ]
cp "$fixture_root/saved.pub" "$authorizedfile"
echo 'PASS: malformed public keys prevent password disabling'

for scenario in syntax match root_disabled mfa custom_config custom_options; do
    reset_case "$scenario"
    if ssh_enable_key_only > "$fixture_root/output"; then echo "FAIL: $scenario"; exit 1; fi
    cmp "$sshconfigfile" "$fixture_root/original"
    [ ! -e "${sshconfigfile}.setup-key-auth" ]
    [ ! -s "$fixture_root/service_calls" ]
    echo "PASS: $scenario rolls back before reload"
done

reset_case reload_failure
if ssh_enable_key_only > "$fixture_root/output"; then exit 1; fi
cmp "$sshconfigfile" "$fixture_root/original"
[ ! -e "${sshconfigfile}.setup-key-auth" ]
[ "$(grep -c '^reload ssh.service$' "$fixture_root/service_calls")" = 2 ]
echo 'PASS: failed reload restores config and reloads the old settings'

reset_case reload_failure
printf 'PubkeyAuthentication yes\nPasswordAuthentication yes\n' > "${sshconfigfile}.setup-key-auth"
cp "${sshconfigfile}.setup-key-auth" "$fixture_root/old_policy"
if ssh_enable_key_only > "$fixture_root/output"; then exit 1; fi
cmp "${sshconfigfile}.setup-key-auth" "$fixture_root/old_policy"
cmp "$sshconfigfile" "$fixture_root/original"
echo 'PASS: existing managed policy is also restored'

reset_case compatibility
ssh_enable_key_only > "$fixture_root/output"
echo 'PASS: prohibit-password / without-password output compatibility'

reset_case console
SSH_CONNECTION=""
service_active=no
ssh_enable_key_only > "$fixture_root/output"
grep -q '^start ssh.service$' "$fixture_root/service_calls"
echo 'PASS: console setup can start an inactive service'

reset_case reuse_key
pause_menu() { :; }
setup_ssh_keys <<< $'2\n0\n' > "$fixture_root/output"
ssh_validate_key_policy
echo 'PASS: an existing key can be kept while correcting the authentication policy'

# Возврат к паролю меняет только политику аутентификации, ключи остаются.
reset_case success
SSH_CONNECTION="192.0.2.5 45000 192.0.2.10 2222"
cp "$authorizedfile" "$fixture_root/keys_before_password"
ssh_enable_key_only > "$fixture_root/output"
ssh_apply_auth_policy password > "$fixture_root/output"
ssh_validate_auth_policy password
cmp "$authorizedfile" "$fixture_root/keys_before_password"
grep -q '^AuthenticationMethods any$' "${sshconfigfile}.setup-key-auth"
echo 'PASS: password mode permits password and retains keys'

reset_case success
ssh_enable_key_only > "$fixture_root/output"
cp "$sshconfigfile" "$fixture_root/key_main"
cp "${sshconfigfile}.setup-key-auth" "$fixture_root/key_policy"
scenario=reload_failure
if ssh_apply_auth_policy password > "$fixture_root/output"; then exit 1; fi
cmp "$sshconfigfile" "$fixture_root/key_main"
cmp "${sshconfigfile}.setup-key-auth" "$fixture_root/key_policy"
ssh_validate_key_policy
echo 'PASS: failed password-mode reload restores the key-only policy'

reset_case mfa
if ssh_apply_auth_policy password > "$fixture_root/output"; then exit 1; fi
cmp "$sshconfigfile" "$fixture_root/original"
[ ! -s "$fixture_root/service_calls" ]
echo 'PASS: password mode does not silently disable MFA'
