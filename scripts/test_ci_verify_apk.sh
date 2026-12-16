#!/usr/bin/env bash
# T-027, шаг 3 — проверка самого scripts/ci_verify_apk.sh: когда он смотрит манифест пары, а когда нет. Без Android SDK:
# apksigner и aapt2 подставные (печатают то, что им велено), APK — пустые файлы.
#
# Случай, ради которого тест: выпущенный APK 0.1.105 не имеет ни <queries> на новое приложение, ни провайдера выдачи ключа, ни
# REQUEST_DELETE_PACKAGES, и проверять их у него нельзя (шаг «ci_verify_apk.sh on the real published v0.1.105 APK» в android-gradle-smoke.yml).
# Манифест проверяется только по пятому аргументу `manifest` — его передаёт «Build Android» для собираемых сейчас APK.
#
# ВАЖНО: форматы вывода aapt2 здесь — предположение (то, что разбирает скрипт); настоящий вывод увидит «Build Android».
# usage: bash scripts/test_ci_verify_apk.sh
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/ci_verify_apk.sh"
IDENT="$HERE/../android/pixellnet-identities.properties"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

digest() { grep -m1 "^$1\.cert\.sha256=" "$IDENT" | cut -d= -f2- | tr -d ':' | tr 'A-F' 'a-f'; }
V2="$(digest bridge)"
V3="$(digest app)"
[ -n "$V2" ] && [ -n "$V3" ] || { echo "нет отпечатков в $IDENT"; exit 2; }

# --- подставной SDK
BT="$TMP/sdk/build-tools/35.0.0"
mkdir -p "$BT"
cat > "$BT/apksigner" <<'EOF'
#!/usr/bin/env bash
# apksigner verify --print-certs -v <apk>
echo "Verifies"
echo "Verified using v1 scheme (JAR signing): false"
echo "Verified using v2 scheme (APK Signature Scheme v2): true"
echo "Verified using v3 scheme (APK Signature Scheme v3): true"
echo "Number of signers: 1"
echo "Signer #1 certificate DN: CN=PIXELLNET"
echo "Signer #1 certificate SHA-256 digest: ${STUB_DIGEST}"
EOF
cat > "$BT/aapt2" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "dump badging")
    echo "package: name='${STUB_PKG}' versionCode='1' versionName='0.1.105' platformBuildVersionName='15'"
    echo "application-label:'${STUB_LABEL}'"
    ;;
  "dump xmltree")
    if [ -n "${STUB_TREE:-}" ] && [ -f "$STUB_TREE" ]; then cat "$STUB_TREE"; else exit 1; fi
    ;;
esac
EOF
chmod +x "$BT/apksigner" "$BT/aapt2"
export ANDROID_HOME="$TMP/sdk"

# --- подставные манифесты (формат `aapt2 dump xmltree`)
A='http://schemas.android.com/apk/res/android'
tree() { # <файл> <суффикс пакета> <разрешение: yes|no> <провайдер: none|on|off|noexport>
  local f="$1" s="$2" perm="$3" prov="$4"
  {
    echo "N: android=$A"
    echo "  E: manifest (line=2)"
    [ "$perm" = yes ] && echo "    E: uses-permission (line=20)
      A: $A:name(0x01010003)=\"android.permission.REQUEST_DELETE_PACKAGES\" (Raw: \"android.permission.REQUEST_DELETE_PACKAGES\")"
    echo "    E: queries (line=30)"
    if [ "$perm" = yes ]; then
      echo "      E: package (line=36)
        A: $A:name(0x01010003)=\"com.pixellnet.vpn$s\" (Raw: \"com.pixellnet.vpn$s\")
      E: package (line=37)
        A: $A:name(0x01010003)=\"com.pxllnet.app$s\" (Raw: \"com.pxllnet.app$s\")"
    fi
    echo "    E: application (line=40)"
    case "$prov" in
      on)       echo "      E: provider (line=200)
        A: $A:name(0x01010003)=\"com.hiddify.hiddify.migration.platform.MigrationProvider\"
        A: $A:enabled(0x0101000e)=true
        A: $A:exported(0x01010010)=true
        A: $A:grantUriPermissions(0x0101001b)=false" ;;
      off)      echo "      E: provider (line=200)
        A: $A:name(0x01010003)=\"com.hiddify.hiddify.migration.platform.MigrationProvider\"
        A: $A:enabled(0x0101000e)=false
        A: $A:exported(0x01010010)=true" ;;
      noexport) echo "      E: provider (line=200)
        A: $A:name(0x01010003)=\"com.hiddify.hiddify.migration.platform.MigrationProvider\"
        A: $A:enabled(0x0101000e)=true
        A: $A:exported(0x01010010)=false" ;;
    esac
    echo "      E: provider (line=210)
        A: $A:name(0x01010003)=\"androidx.core.content.FileProvider\"
        A: $A:exported(0x01010010)=false"
  } > "$f"
}
tree "$TMP/old.txt"        ""    no  none     # выпущенный 0.1.105: ничего этого нет
tree "$TMP/bridge.txt"     ""    yes on
tree "$TMP/bridge-mig.txt" ".mig" yes on
tree "$TMP/app.txt"        ""    yes off
tree "$TMP/app-on.txt"     ""    yes on       # ошибка сборки: у нового приложения провайдер включён
tree "$TMP/bridge-no.txt"  ""    yes none     # у моста провайдера нет
tree "$TMP/bridge-nx.txt"  ""    yes noexport # у моста провайдер не exported

mkdir -p "$TMP/apks"
: > "$TMP/apks/a.apk"

fails=0
n=0
# run <описание> <ожидание: pass|fail> <пакет> <bridge|app> <метка> <отпечаток> <дерево|-> [5-й аргумент] [-- проверяемые подстроки вывода...]
run() {
  local desc="$1" want="$2" pkg="$3" key="$4" label="$5" dg="$6" tr="$7" flag="${8:-}"
  shift 8
  local expect_out=("$@")
  n=$((n + 1))
  local out rc
  out="$(STUB_PKG="$pkg" STUB_LABEL="$label" STUB_DIGEST="$dg" STUB_TREE="$([ "$tr" = "-" ] && echo "" || echo "$TMP/$tr")" \
    bash "$SCRIPT" "$TMP/apks" "$pkg" "$key" "$label" $flag 2>&1)"
  rc=$?
  local ok=1
  if [ "$want" = pass ] && [ $rc -ne 0 ]; then ok=0; fi
  if [ "$want" = fail ] && [ $rc -eq 0 ]; then ok=0; fi
  for s in "${expect_out[@]}"; do
    printf '%s' "$out" | grep -qF -- "$s" || { ok=0; echo "    нет в выводе: «$s»"; }
  done
  if [ $ok = 1 ]; then
    echo "PASS $n: $desc"
  else
    echo "FAIL $n: $desc (ожидали $want, код $rc)"
    printf '%s\n' "$out" | sed 's/^/    | /' | tail -25
    fails=$((fails + 1))
  fi
}

# --- 1. выпущенное 0.1.105: без пятого аргумента манифест не смотрим (это и чинит упавший smoke)
run "0.1.105 без «manifest»: подпись и пакет проверены, манифест — нет" pass com.pixellnet.vpn bridge PIXELLNET "$V2" old.txt "" \
  "манифест пары: не проверяется" "Проверка APK пройдена"
run "0.1.105 с чужим ключом: по-прежнему отказ (подпись)" fail com.pixellnet.vpn app PIXELLNET "$V2" old.txt "" \
  "подписан не тем ключом"

# --- 2. тот же старый манифест, но «manifest»: ровно те три ошибки, что видел CI
run "старый манифест с «manifest»: отказ, три ошибки про <queries>, провайдер и exported" fail com.pixellnet.vpn bridge PIXELLNET "$V2" old.txt manifest \
  "нет com.pxllnet.app (<queries>)" "у моста нет провайдера MigrationProvider" "у провайдера моста нет exported=true" "нет разрешения REQUEST_DELETE_PACKAGES"

# --- 3. собираемые APK с «manifest»
run "мост: <queries>, разрешение, провайдер включён и exported" pass com.pixellnet.vpn bridge "PIXELLNET (старое)" "$V2" bridge.txt manifest \
  "Проверка APK пройдена"
run "пара β, мост .mig: имена с суффиксом" pass com.pixellnet.vpn.mig bridge "PIXELLNET (старое) β" "$V2" bridge-mig.txt manifest \
  "Проверка APK пройдена"
run "пара β, но в манифесте имена без суффикса: отказ" fail com.pixellnet.vpn.mig bridge "PIXELLNET (старое) β" "$V2" bridge.txt manifest \
  "com.pixellnet.vpn.mig (<queries>)"
run "новое приложение: провайдер выключен" pass com.pxllnet.app app PXLLNET "$V3" app.txt manifest \
  "Проверка APK пройдена"
run "новое приложение с ВКЛЮЧЁННЫМ провайдером: отказ" fail com.pxllnet.app app PXLLNET "$V3" app-on.txt manifest \
  "у нового приложения провайдер MigrationProvider не выключен"
run "мост без провайдера: отказ" fail com.pixellnet.vpn bridge "PIXELLNET (старое)" "$V2" bridge-no.txt manifest \
  "у моста нет провайдера MigrationProvider"
run "мост с провайдером не exported: отказ" fail com.pixellnet.vpn bridge "PIXELLNET (старое)" "$V2" bridge-nx.txt manifest \
  "у провайдера моста нет exported=true"

# --- 4. aapt2 не показал манифест: предупреждение, не отказ
run "aapt2 не показал манифест: предупреждение, подпись и пакет всё равно проверены" pass com.pixellnet.vpn bridge PIXELLNET "$V2" - manifest \
  "проверка <queries> и провайдера пропущена"

# --- 5. посторонний пятый аргумент
run "незнакомый пятый аргумент: отказ" fail com.pixellnet.vpn bridge PIXELLNET "$V2" old.txt oops \
  "пятый аргумент"

# --- 6. манифест больше буфера канала (64 КБ): нужные строки в начале, после них много лишнего. Раньше `printf | grep -q` при pipefail
#        давал ложное «в манифесте нет com.pxllnet.app (<queries>)» (CI 16.12.2026, запуск №272, четвёртый APK). Гонка, поэтому — несколько раз.
{ cat "$TMP/bridge.txt"; yes '      A: android:name="padding.padding.padding.padding.padding.padding.padding"' | head -c 600000; } > "$TMP/big-bridge.txt"
{ cat "$TMP/app.txt";    yes '      A: android:name="padding.padding.padding.padding.padding.padding.padding"' | head -c 600000; } > "$TMP/big-app.txt"
for i in 1 2 3 4 5 6; do
  run "большой манифест моста (600 КБ), прогон $i: нет ложного отказа" pass com.pixellnet.vpn bridge "PIXELLNET (старое)" "$V2" big-bridge.txt manifest \
    "Проверка APK пройдена"
  run "большой манифест нового приложения (600 КБ), прогон $i: нет ложного отказа" pass com.pxllnet.app app PXLLNET "$V3" big-app.txt manifest \
    "Проверка APK пройдена"
done

echo "----"
if [ $fails -eq 0 ]; then
  echo "Все $n сценариев ci_verify_apk.sh прошли"
else
  echo "Не прошло сценариев: $fails из $n"
  exit 1
fi
