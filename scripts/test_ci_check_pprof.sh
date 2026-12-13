#!/usr/bin/env bash
# T-027, шаг 7в — проверка самого scripts/ci_check_pprof.sh (ворота «метка pprof — только в сборке для профиля»).
# Ворота должны уметь падать в обе стороны: метка в обычной сборке — отказ; нет метки в сборке для профиля — отказ (проверка не пустая).
# APK — настоящие zip-архивы с lib/<abi>/libapp.so (собираются python3: `zip` на раннере может не быть), содержимое — подставное.
# usage: bash scripts/test_ci_check_pprof.sh
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/ci_check_pprof.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fails=0

PLAIN='...package:hiddify/main_prod.dart...Logger.bootstrap...'
WITH='...package:hiddify/main_prod.dart...PIXELLNET-PPROF-BUILD: measurement build, core debug mode on...'

# mkapk <apk> <abi=содержимое>...   (abi=- — без libapp.so)
mkapk() {
  local out="$1"; shift
  python3 -I -c 'import sys,zipfile
z=zipfile.ZipFile(sys.argv[1],"w")
z.writestr("AndroidManifest.xml","x")
for a in sys.argv[2:]:
    abi,_,body=a.partition("=")
    if body!="-": z.writestr("lib/%s/libapp.so"%abi,body)
z.close()' "$out" "$@"
}

# check <имя> <ожидаемый выход> <каталог|файл> <yes|no>
check() {
  local name="$1" want="$2" target="$3" mode="$4" got
  bash "$SCRIPT" "$target" "$mode" > "$TMP/out.txt" 2>&1
  got=$?
  if [ "$got" = "$want" ]; then echo "ok   $name (выход $got)"; else echo "FAIL $name: выход $got, ожидали $want"; sed 's/^/     | /' "$TMP/out.txt"; fails=$((fails + 1)); fi
}

d() { rm -rf "$TMP/d"; mkdir -p "$TMP/d"; echo "$TMP/d"; }

D=$(d); mkapk "$D/a.apk" "arm64-v8a=$WITH" "armeabi-v7a=$WITH";   check "сборка с pprof, ждём yes: метка есть - проходит" 0 "$D" yes
D=$(d); mkapk "$D/a.apk" "arm64-v8a=$WITH";                       check "сборка с pprof, ждём no - отказ (метка в обычной сборке)" 1 "$D" no
D=$(d); mkapk "$D/a.apk" "arm64-v8a=$PLAIN" "armeabi-v7a=$PLAIN"; check "обычная сборка, ждём no - проходит" 0 "$D" no
D=$(d); mkapk "$D/a.apk" "arm64-v8a=$PLAIN";                      check "обычная сборка, ждём yes - отказ (проверка не пустая)" 1 "$D" yes
D=$(d); mkapk "$D/a.apk" "arm64-v8a=$PLAIN" "x86_64=$WITH";       check "метка только в одной архитектуре, ждём no - отказ" 1 "$D" no
D=$(d); mkapk "$D/a.apk" "arm64-v8a=$WITH" "x86_64=$PLAIN";       check "метка не во всех архитектурах, ждём yes - отказ" 1 "$D" yes
D=$(d); mkapk "$D/a.apk" "arm64-v8a=-";                           check "в APK нет libapp.so - отказ" 1 "$D" no
D=$(d);                                                           check "в каталоге нет APK - отказ" 1 "$D" no
D=$(d); mkapk "$D/one.apk" "arm64-v8a=$WITH"; mkapk "$D/two.apk" "arm64-v8a=$PLAIN"; check "два APK, в одном метка, ждём no - отказ" 1 "$D" no

printf '%s' "$WITH" > "$TMP/libapp.so";  check "прямо файл libapp.so с меткой, ждём yes" 0 "$TMP/libapp.so" yes
printf '%s' "$PLAIN" > "$TMP/libapp.so"; check "прямо файл libapp.so без метки, ждём no" 0 "$TMP/libapp.so" no
check "неверный второй аргумент - выход 2" 2 "$TMP/libapp.so" maybe
check "нет такого файла - выход 2" 2 "$TMP/нет-такого" no

echo
if [ "$fails" = 0 ]; then echo "Все сценарии ворот метки pprof прошли"; else echo "Не прошло сценариев: $fails"; exit 1; fi
