#!/usr/bin/env bash
# Сборка setup.sh из src/*.sh.
#
# Порядок модулей задаётся числовым префиксом имени (00, 01, 10, ... 99),
# поэтому `cat src/*.sh` воспроизводит setup.sh байт в байт.
# Правки вносим только в src/, затем запускаем ./build.sh.
#
#   ./build.sh           собрать setup.sh
#   ./build.sh --check   проверить, что setup.sh соответствует src/ (для CI)
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

out=setup.sh
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

cat src/*.sh > "$tmp"
bash -n "$tmp"

if [ "${1:-}" = "--check" ]; then
    if cmp -s "$tmp" "$out"; then
        echo "OK: $out соответствует src/*.sh"
        exit 0
    fi
    echo "FAIL: $out устарел, запустите ./build.sh" >&2
    diff -u "$out" "$tmp" | head -n 80 >&2 || true
    exit 1
fi

mv "$tmp" "$out"
chmod +x "$out" 2>/dev/null || true
echo "Собрано: $out ($(wc -l < "$out") строк)"
