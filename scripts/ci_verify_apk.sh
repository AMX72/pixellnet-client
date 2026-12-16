#!/usr/bin/env bash
# T-027 / А2.5 — проверка готовых APK: подпись, пакет, метка. Падает при любом расхождении.
#
# usage: ci_verify_apk.sh <каталог с APK> <ожидаемый пакет> <bridge|app> <ожидаемая метка> [manifest]
#   bridge → отпечаток ключа v2, app → отпечаток ключа v3 (android/pixellnet-identities.properties).
#   Пятый аргумент `manifest` (T-027, шаг 3) — ещё и проверить манифест пары: <queries> с обоими пакетами, REQUEST_DELETE_PACKAGES,
#   провайдер выдачи ключа (у моста включён и exported, у нового приложения выключен). Его просит только «Build Android» — для
#   APK, которые собираем сейчас. Без него проверка прежняя (подпись, пакет, метка): выпущенное 0.1.105 этих частей не имеет и иметь не может.
# Нужны apksigner и aapt2 из Android build-tools (на ubuntu-latest лежат в $ANDROID_HOME/build-tools/*).
# Печатает для каждого APK: SHA-256 сертификата подписи, схемы подписи, пакет, versionCode/versionName, метку.
set -euo pipefail

DIR="${1:?каталог с APK}"
EXPECT_PACKAGE="${2:?ожидаемый пакет}"
CERT_KEY="${3:?bridge|app}"
EXPECT_LABEL="${4:?ожидаемая метка}"
CHECK_MANIFEST="${5:-}"
case "$CHECK_MANIFEST" in ""|manifest) ;; *) echo "::error::пятый аргумент — только «manifest» или пусто, получено '$CHECK_MANIFEST'" >&2; exit 1 ;; esac
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IDENT="$HERE/../android/pixellnet-identities.properties"

fail() { echo "::error::$*" >&2; exit 1; }
normalize() { tr -d ':[:space:]' | tr 'A-F' 'a-f'; }

EXPECT_CERT=$(grep -m1 "^${CERT_KEY}\.cert\.sha256=" "$IDENT" | cut -d= -f2-)
[ -n "$EXPECT_CERT" ] || fail "в $IDENT нет ${CERT_KEY}.cert.sha256"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
BT=$(ls -d "$SDK"/build-tools/*/ 2>/dev/null | sed 's#/$##' | sort -V | tail -1 || true)
[ -n "$BT" ] && [ -x "$BT/apksigner" ] || fail "не найден apksigner в $SDK/build-tools"
APKSIGNER="$BT/apksigner"
AAPT2="$BT/aapt2"
echo "build-tools: $BT"
echo "ожидаем: пакет=$EXPECT_PACKAGE, отпечаток($CERT_KEY)=$EXPECT_CERT, метка='$EXPECT_LABEL'"

shopt -s nullglob
apks=("$DIR"/*.apk)
[ "${#apks[@]}" -gt 0 ] || fail "в $DIR нет APK"
bad=0
for apk in "${apks[@]}"; do
  name=$(basename "$apk")
  echo "---- $name ($(( $(wc -c < "$apk") / 1024 )) КБ)"
  if ! sig=$("$APKSIGNER" verify --print-certs -v "$apk" 2>&1); then
    echo "$sig" | sed 's/^/  /'
    echo "::error::apksigner verify не прошёл для $name"; bad=1; continue
  fi
  # Строки apksigner про подписи печатаем как есть: формат менялся между версиями build-tools, в журнале должно быть видно, что он сказал.
  printf '%s\n' "$sig" | grep -E 'certificate|signers|Verified using|WARNING|ERROR' | sed 's/^/  | /' || true
  signers=$(printf '%s\n' "$sig" | awk -F': *' '/^Number of signers:/ {print $2; exit}')
  digest=$(printf '%s\n' "$sig" | awk '/certificate SHA-256 digest:/ {print $NF; exit}')
  schemes=$(printf '%s\n' "$sig" | awk '/^Verified using v[0-9.]+ scheme.*: true/ {printf "%s ", $3}')
  echo "  подписей: ${signers:-?}; схемы: ${schemes:-?}"
  echo "  отпечаток SHA-256 сертификата: $digest"
  if [ "$(printf '%s' "$digest" | normalize)" != "$(printf '%s' "$EXPECT_CERT" | normalize)" ]; then
    echo "::error::$name подписан не тем ключом: $digest, ожидался $EXPECT_CERT ($CERT_KEY)"; bad=1
  fi
  [ "${signers:-1}" = "1" ] || { echo "::error::$name: подписантов $signers, ожидался 1"; bad=1; }

  badging=$("$AAPT2" dump badging "$apk" 2>/dev/null || true)
  pkg=$(printf '%s\n' "$badging" | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | sed -n 1p)
  vcode=$(printf '%s\n' "$badging" | sed -n "s/^package: .*versionCode='\([^']*\)'.*/\1/p" | sed -n 1p)
  vname=$(printf '%s\n' "$badging" | sed -n "s/^package: .*versionName='\([^']*\)'.*/\1/p" | sed -n 1p)
  label=$(printf '%s\n' "$badging" | sed -n "s/^application-label:'\(.*\)'$/\1/p" | sed -n 1p)
  # T-027: у моста метка — строка-ресурс с переводами (@string/app_label_old): aapt2 печатает основную `application-label:'…'`
  # (английская) и по строке на язык `application-label-ru:'…'`. Ожидаемая метка может быть любой из них.
  all_labels=$(printf '%s\n' "$badging" | sed -n "s/^application-label\(-[A-Za-z0-9_-]*\)\{0,1\}:'\(.*\)'$/\2/p")
  echo "  пакет: $pkg; versionCode=$vcode; versionName=$vname; метка: '$label'"
  echo "  все метки по языкам: $(printf '%s' "$all_labels" | tr '\n' '|')"
  [ "$pkg" = "$EXPECT_PACKAGE" ] || { echo "::error::$name: пакет '$pkg', ожидался '$EXPECT_PACKAGE'"; bad=1; }
  if [ "$label" != "$EXPECT_LABEL" ] && ! printf '%s\n' "$all_labels" | grep -qxF -- "$EXPECT_LABEL"; then
    echo "::error::$name: метка '$label', ожидалась '$EXPECT_LABEL' (ни основная, ни одна из языковых не совпала)"; bad=1
  fi

  # T-027, шаг 3: манифест пары — только если попросили (`manifest`): у выпущенных до моста APK (0.1.105) этих частей нет.
  if [ "$CHECK_MANIFEST" != "manifest" ]; then
    echo "  манифест пары: не проверяется (пятый аргумент «manifest» не задан)"
    continue
  fi
  # Манифест пары. Оба приложения видят друг друга (<queries>), есть REQUEST_DELETE_PACKAGES, а служба выдачи
  # ключа (MigrationProvider) включена у моста и выключена у нового приложения. Читаем `aapt2 dump xmltree`; если аапт не смог
  # показать манифест — только предупреждение (формат вывода менялся между версиями build-tools), а не отказ.
  tree=$("$AAPT2" dump xmltree --file AndroidManifest.xml "$apk" 2>/dev/null || "$AAPT2" dump xmltree "$apk" --file AndroidManifest.xml 2>/dev/null || true)
  if [ -z "$tree" ]; then
    echo "::warning::$name: aapt2 не показал AndroidManifest.xml — проверка <queries> и провайдера пропущена"
  else
    suffix="${EXPECT_PACKAGE#com.pixellnet.vpn}"; suffix="${suffix#com.pxllnet.app}"
    # Вывод aapt2 больше буфера канала (64 КБ). Конвейер `printf | grep -q` при `pipefail` даёт ложный отказ: grep -q выходит на
    # первом совпадении, printf ещё пишет, получает SIGPIPE (статус 141) — тогда «нет совпадения» говорится при том, что оно есть
    # (так упал запуск №272 на четвёртом APK: «в манифесте нет com.pxllnet.app (<queries>)», хотя пакет в манифесте был). Здесь-строка
    # (<<<) пишется целиком до запуска grep и SIGPIPE не бывает.
    grep -q 'android.permission.REQUEST_DELETE_PACKAGES' <<<"$tree" || { echo "::error::$name: нет разрешения REQUEST_DELETE_PACKAGES"; bad=1; }
    grep -q "\"com.pixellnet.vpn$suffix\"" <<<"$tree" || { echo "::error::$name: в манифесте нет com.pixellnet.vpn$suffix (<queries>)"; bad=1; }
    grep -q "\"com.pxllnet.app$suffix\"" <<<"$tree" || { echo "::error::$name: в манифесте нет com.pxllnet.app$suffix (<queries>)"; bad=1; }
    block=$(printf '%s\n' "$tree" | grep -A10 'migration.platform.MigrationProvider' | head -14 || true)
    echo "  провайдер выдачи ключа: $(printf '%s' "$block" | grep -c 'MigrationProvider') описание(й); строки enabled/exported: $(printf '%s\n' "$block" | grep -E 'enabled|exported' | sed 's/^ *//' | tr '\n' ' ')"
    if [ "$CERT_KEY" = "bridge" ]; then
      [ -n "$block" ] || { echo "::error::$name: у моста нет провайдера MigrationProvider"; bad=1; }
      if printf '%s\n' "$block" | grep -E 'android:enabled' | grep -qE '=false|0x0$'; then
        echo "::error::$name: у моста провайдер MigrationProvider ВЫКЛЮЧЕН"; bad=1
      fi
      printf '%s\n' "$block" | grep -E 'android:exported' | grep -qE '=true|0xffffffff' || { echo "::error::$name: у провайдера моста нет exported=true"; bad=1; }
    else
      if [ -n "$block" ] && ! printf '%s\n' "$block" | grep -E 'android:enabled' | grep -qE '=false|0x0$'; then
        echo "::error::$name: у нового приложения провайдер MigrationProvider не выключен"; bad=1
      fi
    fi
  fi
done
[ "$bad" = 0 ] || fail "проверка APK не прошла"
echo "Проверка APK пройдена: ${#apks[@]} файл(ов), пакет $EXPECT_PACKAGE, ключ $CERT_KEY"
