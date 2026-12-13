#!/usr/bin/env bash
# T-027, шаг 7в — проверка самого scripts/ci_check_core_flags.sh (ворота «ядро собирается с оптимизациями»).
# Ворота должны уметь падать: старая команда upstream (с `-gcflags "all=-N -l"`) — отказ; наша — проходит; пустой вывод — отказ.
# usage: bash scripts/test_ci_check_core_flags.sh
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/ci_check_core_flags.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fails=0

BASE='CGO_LDFLAGS="-O2 -g -s -w -Wl,-z,max-page-size=16384" gomobile bind -v -androidapi=21 -javapkg=com.hiddify.core -libname=hiddify-core -tags=with_gvisor,with_quic -trimpath -ldflags="-s -w" -target=android'
TAIL='-o bin/hiddify-core.aar github.com/sagernet/sing-box/experimental/libbox ./platform/mobile'

# run <имя> <ожидаемый код: 0|1> <текст вывода>
run() {
  local name="$1" want="$2" text="$3" got
  printf '%s\n' "$text" > "$TMP/log.txt"
  bash "$SCRIPT" "$TMP/log.txt" > "$TMP/out.txt" 2>&1
  got=$?
  if [ "$got" = "$want" ]; then
    echo "ok   $name (выход $got)"
  else
    echo "FAIL $name: выход $got, ожидали $want"; sed 's/^/     | /' "$TMP/out.txt"; fails=$((fails + 1))
  fi
}

run "наша команда (без -gcflags) проходит"            0 "go install -v x
$BASE $TAIL"
run "upstream: -gcflags \"all=-N -l\" - отказ"        1 "$BASE -gcflags \"all=-N -l\" $TAIL"
run "только -N - отказ"                                1 "$BASE -gcflags \"all=-N\" $TAIL"
run "только -l - отказ"                                1 "$BASE -gcflags=all=-l $TAIL"
run "-gcflags=-N без кавычек - отказ"                  1 "$BASE -gcflags=-N $TAIL"
run "-gcflags='all=-N -l' в апострофах - отказ"        1 "$BASE -gcflags 'all=-N -l' $TAIL"
run "флаг вернулся во второй строке журнала - отказ"   1 "$BASE $TAIL
go build -gcflags=all=-N -l ./x"
run "безвредный -gcflags (-m) проходит"                0 "$BASE -gcflags=all=-m $TAIL"
run "-l=4 (глубина инлайна) - не отключение, проходит" 0 "$BASE -gcflags=all=-l=4 $TAIL"
run "-ldflags и -lang не путаются с -l"                0 "$BASE -gcflags=-lang=go1.22 $TAIL"
run "нет строки gomobile bind - отказ (не пустая проверка)" 1 "make: Nothing to be done for 'android'."
run "пустой файл - отказ"                              1 ""
run "комментарий в Makefile не считается командой"     0 "# gcflags here switch off -N -l (comment, not a command)
$BASE $TAIL"

# нет файла - код 2
bash "$SCRIPT" "$TMP/нет-такого.txt" > /dev/null 2>&1; got=$?
if [ "$got" = 2 ]; then echo "ok   нет файла -> выход 2"; else echo "FAIL нет файла: выход $got, ожидали 2"; fails=$((fails + 1)); fi

# настоящий Makefile ядра после патча, если он под рукой: путь в переменной CORE_MAKEFILE (в CI — hiddify-core/Makefile)
if [ -n "${CORE_MAKEFILE:-}" ] && [ -f "$CORE_MAKEFILE" ]; then
  line=$(grep -a 'gomobile bind' "$CORE_MAKEFILE" | grep -a -- '-target=android' || true)
  run "настоящий Makefile ядра после патча: цель android" 0 "$line"
fi

echo
if [ "$fails" = 0 ]; then echo "Все сценарии ворот флагов ядра прошли"; else echo "Не прошло сценариев: $fails"; exit 1; fi
