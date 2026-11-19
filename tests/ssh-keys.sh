#!/bin/bash
# Реальные ssh-keygen/файлы, но без обращения к настоящей службе SSH.
set -eu
script="${1:-setup.sh}"
fixture_root=$(mktemp -d)
trap 'rm -rf "$fixture_root"' EXIT
awk '/^ssh_auth_effective\(\)/ {copy=1} /^ssh_apply_listener\(\)/ {exit} copy {print}' "$script" > "$fixture_root/helpers"
source "$fixture_root/helpers"
declare -A colors=([g]="" [r]="" [y]="" [c]="" [x]="")
authorizedfile="$fixture_root/root/.ssh/authorized_keys"
currhostname="fixture-host"
DATE=2026-11-19
mkdir -p "$(dirname "$authorizedfile")"
chown() { :; }
tty() { return 1; }
date() { printf '20261119_120000\n'; }
install_package() { return 1; }
command_exists() {
    [ "$1" != puttygen ] || return 1
    command -v "$1" >/dev/null
}
confirm() { [ "$answer" = yes ]; }
confirm_dangerous() { [ "$danger" = yes ]; }
pause_menu() { :; }
backup_file() { cp "$1" "$1.backup"; printf '%s\n' "$1.backup"; }
passwd() { printf 'root %s 2026-11-19 0 99999 7 -1\n' "$password_status"; }
ssh_check_auth_service() { return 0; }
ssh_apply_auth_policy() { auth_state="$1"; printf '%s\n' "$1" >> "$fixture_root/policy_calls"; }
ssh_auth_effective() {
    printf 'pubkeyauthentication yes\nkbdinteractiveauthentication no\npermitemptypasswords no\n'
    if [ "$auth_state" = password ]; then
        printf 'passwordauthentication yes\npermitrootlogin yes\nauthenticationmethods any\n'
    else
        printf 'passwordauthentication no\npermitrootlogin without-password\nauthenticationmethods publickey\n'
    fi
}
answer=no; danger=yes; password_status=P; auth_state=key
for name in client other; do ssh-keygen -q -t ed25519 -N '' -f "$fixture_root/$name"; done
client=$(cat "$fixture_root/client.pub")
other=$(cat "$fixture_root/other.pub")

ssh_import_public_key <<< "$client" > "$fixture_root/output"
[ "$(ssh-keygen -l -E sha256 -f "$authorizedfile" | wc -l)" = 1 ]
[ ! -e "$fixture_root/policy_calls" ]
echo 'PASS: import authorizes a real public key without changing authentication on decline'

ssh_import_public_key <<< "$client changed-comment" > "$fixture_root/output"
[ "$(ssh-keygen -l -E sha256 -f "$authorizedfile" | wc -l)" = 1 ]
echo 'PASS: duplicate key with another comment is not appended'

printf 'from="192.0.2.0/24" %s\n' "$client" > "$authorizedfile"
cp "$authorizedfile" "$fixture_root/restricted"
ssh_import_public_key <<< "$client" > "$fixture_root/output"
cmp "$authorizedfile" "$fixture_root/restricted"
echo 'PASS: existing key restrictions are not removed by reimport'

for invalid in 'ssh-rsa broken' '-----BEGIN OPENSSH PRIVATE KEY-----' 'PuTTY-User-Key-File-3: ssh-rsa'; do
    if ssh_import_public_key <<< "$invalid" > "$fixture_root/output"; then exit 1; fi
    cmp "$authorizedfile" "$fixture_root/restricted"
    ! grep -q 'BEGIN OPENSSH PRIVATE KEY' "$fixture_root/output"
done
echo 'PASS: malformed and private-key inputs are rejected without exposing their contents'

ssh_import_public_key <<< 0 > "$fixture_root/output"
ssh_import_public_key <<< '' > "$fixture_root/output"
ssh_import_public_key < /dev/null > "$fixture_root/output"
cmp "$authorizedfile" "$fixture_root/restricted"
echo 'PASS: import cancellation preserves keys'

printf 'old private file sentinel\n' > "$(dirname "$authorizedfile")/$currhostname-$DATE"
ssh_create_key_pair <<< 'first@example.org' > "$fixture_root/output"
! grep -q 'BEGIN .*PRIVATE KEY' "$fixture_root/output"
ssh_create_key_pair <<< 'second@example.org' > "$fixture_root/output"
! grep -q 'BEGIN .*PRIVATE KEY' "$fixture_root/output"
keys=("$(dirname "$authorizedfile")"/*/id_rsa)
[ "${#keys[@]}" = 2 ]
[ "${keys[0]}" != "${keys[1]}" ]
[ -s "${keys[0]}" ] && [ -s "${keys[1]}" ]
grep -q '^old private file sentinel$' "$(dirname "$authorizedfile")/$currhostname-$DATE"
[ "$(ssh-keygen -l -E sha256 -f "$authorizedfile" | wc -l)" = 3 ]
backups=("$(dirname "$authorizedfile")"/authorized_keys.bak_*)
[ "${#backups[@]}" = 2 ]
echo 'PASS: two generations in the same second preserve both pairs, old files and distinct backups'

rsa=$(cat "${keys[0]}.pub")
ssh_import_public_key <<< "$rsa" > "$fixture_root/output"
[ "$(ssh-keygen -l -E sha256 -f "$authorizedfile" | wc -l)" = 3 ]
echo 'PASS: long RSA public-key input is accepted and deduplicated'
ssh-keygen -q -t ecdsa -b 256 -N '' -f "$fixture_root/ecdsa"
ssh_import_public_key <<< "$(cat "$fixture_root/ecdsa.pub")" > "$fixture_root/output"
[ "$(ssh-keygen -l -E sha256 -f "$authorizedfile" | wc -l)" = 4 ]
echo 'PASS: ECDSA public-key input is accepted'

# Отзывается криптографический ключ, а не только одна строка-дубль.
printf '# retained comment\nfrom="192.0.2.0/24" %s\n%s duplicate\n%s\n' "$client" "$client" "$other" > "$authorizedfile"
ssh_manage_authorized_keys <<< 1 > "$fixture_root/output"
[ "$(ssh-keygen -l -E sha256 -f "$authorizedfile" | wc -l)" = 1 ]
grep -q '^# retained comment$' "$authorizedfile"
grep -qF "$other" "$authorizedfile"
echo 'PASS: revoke removes all duplicates of the selected key and preserves other keys/comments'

cp "$authorizedfile" "$fixture_root/one-key"
if ssh_manage_authorized_keys <<< 1 > "$fixture_root/output"; then exit 1; fi
cmp "$authorizedfile" "$fixture_root/one-key"
echo 'PASS: last key is protected when password login is disabled'

ssh_allow_password_login > "$fixture_root/output"
[ "$auth_state" = password ]
cmp "$authorizedfile" "$fixture_root/one-key"
echo 'PASS: enabling password login retains the existing key'

danger=no
ssh_manage_authorized_keys <<< 1 > "$fixture_root/output"
cmp "$authorizedfile" "$fixture_root/one-key"
echo 'PASS: declining revoke preserves the last key'
danger=yes
ssh_manage_authorized_keys <<< 1 > "$fixture_root/output"
! ssh-keygen -l -E sha256 -f "$authorizedfile" >/dev/null 2>&1
echo 'PASS: confirmed last-key revoke is available after password mode is enabled'

password_status=L; auth_state=key
if ssh_allow_password_login > "$fixture_root/output"; then exit 1; fi
[ "$auth_state" = key ]
echo 'PASS: locked root password prevents misleading password-mode enabling'

printf '%s\n' "$other" > "$authorizedfile"
cp "$authorizedfile" "$fixture_root/snapshot"
printf '%s\n' "$client" >> "$authorizedfile"
printf '' > "$fixture_root/replacement"
if ssh_commit_authorized_keys "$fixture_root/snapshot" "$fixture_root/replacement" 1 > "$fixture_root/output"; then exit 1; fi
grep -qF "$other" "$authorizedfile"
grep -qF "$client" "$authorizedfile"
echo 'PASS: concurrent key-list changes are not overwritten'

# Буква в меню не становится пунктом 1; EOF и 0 всегда возвращают назад.
setup_ssh_keys <<< $'x\n0\n' > "$fixture_root/output"
grep -q 'Неверный выбор' "$fixture_root/output"
setup_ssh_keys < /dev/null > "$fixture_root/output"
echo 'PASS: invalid menu input, back and EOF are handled'
