#!/usr/bin/env bash
# Выпуск собран из lib/main_prod.dart (Environment.prod), а не из lib/main.dart (Environment.dev)? — проверка готового файла без устройства.
#
# В AOT-снимке Dart (libapp.so на Android, data/app.so на Windows) лежит адрес корневой библиотеки:
#   сборка из lib/main.dart      -> строка "package:hiddify/main.dart"
#   сборка из lib/main_prod.dart -> строка "package:hiddify/main_prod.dart"
# Проверено 28.11.2026 на настоящих выпусках 0.1.105 (собраны из main.dart): в libapp.so Android и app.so Windows ровно одна
# строка "package:hiddify/main.dart" и нет main_prod.dart.
#
# usage: ci_check_entrypoint.sh <каталог с APK | один APK | libapp.so | app.so> <main_prod|main>
# Для APK проверяются все libapp.so внутри (arm64-v8a, armeabi-v7a, x86_64 — какие есть). Код выхода 1 — не то, что ожидали.
set -euo pipefail

TARGET="${1:?каталог с APK, APK или файл app.so}"
WANT="${2:?main_prod или main}"
case "$WANT" in main_prod|main) ;; *) echo "::error::ожидание должно быть main_prod или main" >&2; exit 2 ;; esac

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
bad=0
checked=0

check_file() { # <файл> <как показать>
  local f="$1" label="$2" dev prod
  dev=$(grep -a -c -F "package:hiddify/main.dart" "$f" || true)
  prod=$(grep -a -c -F "package:hiddify/main_prod.dart" "$f" || true)
  checked=$((checked + 1))
  echo "  $label: main.dart=$dev main_prod.dart=$prod"
  if [ "$WANT" = main_prod ]; then
    if [ "$prod" -lt 1 ] || [ "$dev" -gt 0 ]; then
      echo "::error::$label собран не из lib/main_prod.dart (main.dart=$dev, main_prod.dart=$prod)"; bad=1
    fi
  else
    if [ "$dev" -lt 1 ] || [ "$prod" -gt 0 ]; then
      echo "::error::$label собран не из lib/main.dart (main.dart=$dev, main_prod.dart=$prod)"; bad=1
    fi
  fi
}

check_apk() { # <apk>
  local apk="$1" entry n=0
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    n=$((n + 1))
    unzip -p "$apk" "$entry" > "$TMP/libapp.so"
    check_file "$TMP/libapp.so" "$(basename "$apk"):$entry"
  done < <(unzip -Z1 "$apk" | grep -E '^lib/[^/]+/libapp\.so$' || true)
  if [ "$n" = 0 ]; then echo "::error::в $apk нет lib/*/libapp.so"; bad=1; fi
}

if [ -d "$TARGET" ]; then
  shopt -s nullglob
  apks=("$TARGET"/*.apk)
  [ "${#apks[@]}" -gt 0 ] || { echo "::error::в $TARGET нет APK" >&2; exit 1; }
  for a in "${apks[@]}"; do check_apk "$a"; done
elif [[ "$TARGET" == *.apk ]]; then
  check_apk "$TARGET"
elif [ -f "$TARGET" ]; then
  check_file "$TARGET" "$(basename "$TARGET")"
else
  echo "::error::нет такого файла или каталога: $TARGET" >&2; exit 1
fi

[ "$bad" = 0 ] || { echo "Проверка точки входа НЕ пройдена"; exit 1; }
echo "Точка входа: lib/$WANT.dart — проверено файлов: $checked"
