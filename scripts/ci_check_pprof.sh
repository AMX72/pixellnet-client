#!/usr/bin/env bash
# T-027, шаг 7в: сборка с pprof (профиль ядра) — только когда её просили, и никогда по случайности.
#
# Вход CI `pprof` (ручной запуск Build Android) добавляет `--dart-define=PIXELLNET_PPROF=true`: отладка ядра включена, ядро
# открывает pprof на 127.0.0.1:6060. Такая сборка — отдельный пакет `.prof`, без выпуска, не для людей. Обычная сборка (ветка, тег,
# RC) этого определения не получает. Проверка — по самому файлу, а не по тому, что мы собирались передать:
#   в lib/core/model/environment.dart метка `Environment.pprofMarker` равна "PIXELLNET-PPROF-BUILD" при PIXELLNET_PPROF=true и пустой
#   строке без него; условие считается при сборке, поэтому строки метки в libapp.so обычной сборки нет совсем.
# Проверено 13.12.2026 на `dart compile exe` (Dart 3.10.4, как во Flutter 3.38): с -DPIXELLNET_PPROF=true метка в файле одна, без — ни одной.
#
# usage: ci_check_pprof.sh <каталог с APK | один APK | libapp.so> <yes|no>
#   yes — метка ДОЛЖНА быть в каждом libapp.so (сборка с pprof; иначе проверка пустая — отказ);
#   no  — метки НЕ должно быть ни в одном (обычная сборка).
# Для APK проверяются все lib/*/libapp.so. Код выхода 1 — не то, что ожидали; 2 — неверный вызов.
set -euo pipefail

MARKER="PIXELLNET-PPROF-BUILD"
TARGET="${1:?каталог с APK, APK или файл libapp.so}"
WANT="${2:?yes или no}"
case "$WANT" in yes|no) ;; *) echo "::error::второй аргумент — yes или no" >&2; exit 2 ;; esac

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
bad=0
checked=0

check_file() { # <файл> <как показать>
  local f="$1" label="$2" n
  n=$(grep -a -c -F "$MARKER" "$f" || true)
  checked=$((checked + 1))
  echo "  $label: метка pprof: $n"
  if [ "$WANT" = yes ] && [ "$n" -lt 1 ]; then
    echo "::error::$label: сборка с pprof, а метки нет (определение PIXELLNET_PPROF не дошло до сборки)"; bad=1
  fi
  if [ "$WANT" = no ] && [ "$n" -gt 0 ]; then
    echo "::error::$label: в обычной сборке есть метка pprof — отладка ядра и порт 6060 попали бы к людям"; bad=1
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
  echo "::error::нет такого файла или каталога: $TARGET" >&2; exit 2
fi

[ "$bad" = 0 ] || { echo "Проверка метки pprof НЕ пройдена"; exit 1; }
echo "Метка pprof: ожидали «$WANT» — проверено файлов: $checked"
