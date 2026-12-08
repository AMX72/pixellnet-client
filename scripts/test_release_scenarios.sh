#!/usr/bin/env bash
# T-027 / А2.5 — сухой прогон выпуска и отката на ВРЕМЕННОЙ папке, имитирующей сервер (primary + mirror). Сервер не нужен,
# ssh/scp/Cloudflare/GitHub не вызываются: DRY_RUN_DIR + ASSETS_DIR (см. upload_release_to_server.sh).
#
# Сценарии: 1 обычный выпуск (как раньше) · 2 выпуск моста · 3 выпуск нового (подготовка --hold, включение) · 4 откат только
# android_app · 5 откат только android · 6 защиты (заморозка, теги -rc, подмена файла) · 7 сервер, где уже лежит старый
# latest.json (восстановление состояния) и порог версии 0.1.106 · 8 режим публикации: по умолчанию «на склад» (hold) для любого
# тега и любой ветки, сразу в latest.json — только явно (маркер publish=now, --publish-now, галочка при ручном запуске, activate) ·
# 9 Windows не отстаёт от верхнего version (T-027 шаг 8, находка 2): запись, после которой Windows-клиент ставил бы тот же zip снова
# и снова (rollback windows, publish --no-windows, activate одной секции), — отказ ДО записи; обход только --allow-windows-lag.
# Запуск: bash scripts/test_release_scenarios.sh      Код выхода 0 = все проверки PASS.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UP="$ROOT/scripts/upload_release_to_server.sh"
W=$(mktemp -d)
if [ -n "${KEEP_TMP:-}" ]; then echo "временная папка (KEEP_TMP): $W"; else trap 'rm -rf "$W"' EXIT; fi
pypath() { cygpath -m "$1" 2>/dev/null || echo "$1"; }

export MIN_APK_BYTES=1000 KEEP_LAST=3 RELEASE_NOW=2026-12-10T12:00:00Z
export DRY_RUN_DIR="$W/srv"
FAILED=0

mkassets() { # <каталог> <legacy|bridge|app> <версия> [publish в маркере: hold|now|…]  (у legacy без 4-го аргумента маркера нет, как у старого CI)
  local d="$1" kind="$2" ver="$3" pub="${4-}" pre=pixellnet abi
  [ "$kind" = app ] && pre=pxllnet
  if [ -z "$pub" ] && [ "$kind" != legacy ]; then pub=now; fi
  rm -rf "$d"; mkdir -p "$d"
  for abi in arm64-v8a armeabi-v7a x86_64; do
    { printf 'PK\003\004'; printf '%s %s %s ' "$kind" "$ver" "$abi"; head -c 1500 /dev/urandom; } > "$d/$pre-$ver-app-$abi-release.apk"
  done
  { printf 'PK\003\004'; head -c 3000 /dev/urandom; } > "$d/$pre-$ver-app-release.apk"   # универсальный: не раздаём
  { printf 'PK\003\004'; printf 'win %s ' "$ver"; head -c 1500 /dev/urandom; } > "$d/pixellnet-windows-x64-$ver.zip"
  { printf 'MZ'; printf 'setup %s ' "$ver"; head -c 1500 /dev/urandom; } > "$d/pixellnet-setup-$ver.exe"
  if [ -n "$pub" ]; then
    printf '{"kind":"%s","package":"x","version":"%s","publish":"%s"}\n' "$kind" "$ver" "$pub" > "$d/android-kind.json"
  fi
}

release() { # <версия> <kind> [аргументы скрипта, например --hold]   (заново создаёт файлы релиза; PUB=<значение> — publish в маркере)
  local ver="$1" kind="$2"; shift 2
  mkassets "$W/assets" "$kind" "$ver" "${PUB-}"
  echo "  \$ upload_release_to_server.sh $* v$ver   (kind=$kind)"
  ASSETS_DIR="$W/assets" bash "$UP" "$@" "v$ver" 2>&1 | sed 's/^/    | /'
}

admin() { # <аргументы>
  echo "  \$ upload_release_to_server.sh $*"
  bash "$UP" "$@" 2>&1 | sed 's/^/    | /'
}

expect_fail() { # <регулярка в сообщении> <команда...>
  local pat="$1"; shift
  local out rc=0
  out=$("$@" 2>&1) || rc=$?
  if [ "$rc" != 0 ] && printf '%s' "$out" | grep -Eq "$pat"; then
    echo "  PASS отказ, как и должно быть: $(printf '%s' "$out" | grep -E "$pat" | head -1 | cut -c1-150)"
  else
    echo "  FAIL ожидали отказ с '$pat', получили rc=$rc:"; printf '%s\n' "$out" | tail -5 | sed 's/^/      /'
    FAILED=1
  fi
}

expect_ok() { # <описание> <команда...>: команда должна завершиться с кодом 0
  local desc="$1"; shift
  if "$@" >"$W/ok.txt" 2>&1; then echo "  PASS $desc"; else echo "  FAIL $desc"; sed 's/^/      /' "$W/ok.txt" | tail -5; FAILED=1; fi
}

# chk <primary|mirror> "<что проверяем>" "<python-выражение: m = манифест, ex(имя) = файл есть, sha(имя), link(имя) = на что указывает ссылка>"
chk() {
  python3 -I -X utf8 - "$(pypath "$DRY_RUN_DIR/$1/www")" "$2" "$3" <<'PY' || FAILED=1
import hashlib, json, os, sys
D, desc, expr = sys.argv[1:4]
m = json.load(open(os.path.join(D, "latest.json"), encoding="utf-8"))
def ex(n): return os.path.exists(os.path.join(D, n))
def sha(n): return hashlib.sha256(open(os.path.join(D, n), "rb").read()).hexdigest()
def link(n):
    p = os.path.join(D, n)
    if os.path.islink(p): return os.path.basename(os.readlink(p))
    h = sha(n)  # копия вместо симлинка (Windows без прав): ищем файл с тем же содержимым
    for f in sorted(os.listdir(D)):
        q = os.path.join(D, f)
        if f != n and not f.startswith(".") and os.path.isfile(q) and not os.path.islink(q) and sha(f) == h:
            return f
def abi_only(sec): return set(m[sec]) <= {"arm64", "armv7", "x86_64"}
ok = bool(eval(expr))
print(("  PASS " if ok else "  FAIL ") + desc)
sys.exit(0 if ok else 1)
PY
}
both() { chk primary "$1 [primary]" "$2"; chk mirror "$1 [mirror]" "$2"; }

show() { # <primary|mirror>
  python3 -I -X utf8 - "$(pypath "$DRY_RUN_DIR/$1/www")" <<'PY'
import json, os, sys
D = sys.argv[1]
m = json.load(open(os.path.join(D, "latest.json"), encoding="utf-8"))
print("    latest.json: version=%s schema=%s published_at=%s" % (m["version"], m.get("schema"), m.get("published_at")))
for sec in ("android", "android_app", "migration", "windows"):
    if sec not in m:
        print("      %-11s —" % sec); continue
    v = m[sec]
    if sec == "migration":
        print("      %-11s %s" % (sec, json.dumps(v, ensure_ascii=False)))
    else:
        extra = {k: x for k, x in v.items() if not isinstance(x, dict)}
        files = {k: x["file"] for k, x in v.items() if isinstance(x, dict) and "file" in x}
        print("      %-11s %s %s" % (sec, extra or "", files))
print("    files: " + " ".join(sorted(f for f in os.listdir(D) if not f.startswith("."))))
PY
}
state() { # <primary|mirror>: снимки секций и заморозка из release_manifest.py show
  python3 -X utf8 "$ROOT/scripts/release_manifest.py" --root "$(pypath "$DRY_RUN_DIR/$1/www")" show | sed -n '1,/манифест, как он/p' | sed '$d' | sed 's/^/    state: /'
}
heading() { echo; echo "================ $* ================"; }
sha_of() { python3 -I -c "import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],'rb').read()).hexdigest())" "$(pypath "$DRY_RUN_DIR/primary/www/$1")"; }

old_latest_json() { # <каталог www>: старый latest.json версии 0.1.105 (как писал прежний скрипт: без schema) и файлы под него
  python3 -I -X utf8 - "$(pypath "$1")" <<'PY'
import hashlib, json, os, sys
D = sys.argv[1]
def put(name, data):
    open(os.path.join(D, name), "wb").write(data)
    return {"file": name, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
m = {"version": "0.1.105", "published_at": "2026-11-27T11:58:00Z",
     "android": {"arm64": put("pixellnet-0.1.105-arm64.apk", b"PK\x03\x04old-arm64" * 200),
                 "armv7": put("pixellnet-0.1.105-armv7.apk", b"PK\x03\x04old-armv7" * 200),
                 "x86_64": put("pixellnet-0.1.105-x86_64.apk", b"PK\x03\x04old-x86" * 200)},
     "windows": {"zip": put("pxl-win-v0.1.105.zip", b"PK\x03\x04winzip" * 200),
                 "setup": put("pixellnet-setup-0.1.105.exe", b"MZsetup" * 200)}}
json.dump(m, open(os.path.join(D, "latest.json"), "w"), indent=2)
print("  подготовлен старый latest.json версии 0.1.105 (как писал прежний скрипт)")
PY
}

# ============================================================================================================================
heading "1. ОБЫЧНЫЙ ВЫПУСК (как раньше): 0.1.102 … 0.1.105, ротация «хранить 3»"
for v in 0.1.102 0.1.103 0.1.104 0.1.105; do release "$v" legacy --publish-now | tail -4; done
show primary
both "версия 0.1.105, секции только android и windows" "m['version']=='0.1.105' and 'android_app' not in m and 'migration' not in m and 'android' in m and 'windows' in m"
both "android — формат старых клиентов: только ключи ABI" "abi_only('android') and set(m['android'])=={'arm64','armv7','x86_64'}"
both "android.arm64: файл, размер, SHA-256 совпадают с диском" "m['android']['arm64']['file']=='pixellnet-0.1.105-arm64.apk' and m['android']['arm64']['sha256']==sha('pixellnet-0.1.105-arm64.apk')"
both "ссылка latest ведёт на 0.1.105" "link('pixellnet-latest-arm64.apk')=='pixellnet-0.1.105-arm64.apk' and link('pixellnet-setup-latest.exe')=='pixellnet-setup-0.1.105.exe'"
both "ротация: 0.1.102 удалена, 0.1.103-0.1.105 на месте" "not ex('pixellnet-0.1.102-arm64.apk') and not ex('pxl-win-v0.1.102.zip') and all(ex('pixellnet-0.1.%s-arm64.apk'%v) for v in ('103','104','105'))"
both "универсальный APK не раздаётся" "not any('app-release' in f for f in os.listdir(D))"

# ============================================================================================================================
heading "2. ВЫПУСК МОСТА 0.1.106 (kind=bridge, в маркере релиза publish=now)"
release 0.1.106 bridge | tail -6
show primary
state primary
both "версия 0.1.106; android = файлы моста вне шаблона ротации" "m['version']=='0.1.106' and m['android']['arm64']['file']=='pixellnet-bridge-0.1.106-arm64.apk' and abi_only('android')"
both "windows 0.1.106 тоже обновился" "m['windows']['zip']['file']=='pxl-win-v0.1.106.zip'"
both "нового приложения в манифесте нет" "'android_app' not in m and 'migration' not in m"
both "latest.apk НЕ уехал на мост (остался на обычном 0.1.105)" "link('pixellnet-latest-arm64.apk')=='pixellnet-0.1.105-arm64.apk'"
both "все три файла моста на диске" "all(ex('pixellnet-bridge-0.1.106-%s.apk'%a) for a in ('arm64','armv7','x86_64'))"
ANDROID_BRIDGE_SHA=$(sha_of pixellnet-bridge-0.1.106-arm64.apk)
admin show | grep -E "заморожены" || true

# ============================================================================================================================
heading "3. ВЫПУСК НОВОГО ПРИЛОЖЕНИЯ 0.1.107 (kind=app): подготовка --hold, потом включение"
expect_fail "без опубликованного android_app" bash "$UP" migration --enabled true
release 0.1.107 app --hold | tail -6
both "HOLD: манифест не тронут (версия 0.1.106, нового приложения нет)" "m['version']=='0.1.106' and 'android_app' not in m and m['windows']['zip']['file']=='pxl-win-v0.1.106.zip'"
both "HOLD: файлы нового приложения уже на сервере" "ex('pxllnet-0.1.107-arm64.apk') and ex('pxllnet-0.1.107-armv7.apk') and ex('pxllnet-0.1.107-x86_64.apk')"
both "HOLD: ссылка latest.apk не двинулась" "link('pixellnet-latest-arm64.apk')=='pixellnet-0.1.105-arm64.apk'"
admin activate all 0.1.107 | tail -8
show primary
both "версия 0.1.107; android_app: пакет, версия, ABI" "m['version']=='0.1.107' and m['android_app']['package']=='com.pxllnet.app' and m['android_app']['version']=='0.1.107' and m['android_app']['arm64']['file']=='pxllnet-0.1.107-arm64.apk' and set(m['android_app'])=={'package','version','arm64','armv7','x86_64'}"
both "android (мост) заморожен и не изменился" "m['android']['arm64']['file']=='pixellnet-bridge-0.1.106-arm64.apk' and m['android']['arm64']['sha256']==sha('pixellnet-bridge-0.1.106-arm64.apk')"
both "latest.apk -> новое приложение" "link('pixellnet-latest-arm64.apk')=='pxllnet-0.1.107-arm64.apk'"
both "windows 0.1.107" "m['windows']['zip']['file']=='pxl-win-v0.1.107.zip'"
admin migration --enabled true --min-bridge-version 0.1.106 --remind-in-days 14 | tail -3
both "migration: enabled, min_bridge_version, дата срока К-2 (+14 дней)" "m['migration']=={'enabled': True, 'min_bridge_version': '0.1.106', 'remind_every_launch_from': '2026-12-24T12:00:00Z'}"
release 0.1.108 app | tail -4
both "выпуск 0.1.108: android_app 0.1.108, мост и migration не тронуты" "m['version']=='0.1.108' and m['android_app']['version']=='0.1.108' and m['android']['arm64']['file']=='pixellnet-bridge-0.1.106-arm64.apk' and m['migration']['enabled'] is True"
echo "  — повтор той же заливки (те же файлы) идемпотентен:"
ASSETS_DIR="$W/assets" bash "$UP" v0.1.108 2>&1 | tail -2 | sed 's/^/    | /'
both "после повтора всё то же" "m['version']=='0.1.108' and m['android_app']['version']=='0.1.108'"
admin verify | tail -3

# ============================================================================================================================
heading "4. ОТКАТ ТОЛЬКО android_app (0.1.108 -> 0.1.107, затем снять совсем, затем вернуть)"
WIN_ZIP_BEFORE=$(sha_of pxl-win-v0.1.108.zip)
admin rollback android_app | tail -4
show primary
both "android_app 0.1.107, остальное нетронуто (мост, windows 0.1.108, migration)" "m['android_app']['version']=='0.1.107' and m['android']['arm64']['file']=='pixellnet-bridge-0.1.106-arm64.apk' and m['windows']['zip']['file']=='pxl-win-v0.1.108.zip' and m['migration']['enabled'] is True"
both "верхний version не ниже 0.1.106 (здесь 0.1.108 от windows)" "tuple(map(int,m['version'].split('.')))>=(0,1,106)"
both "latest.apk -> 0.1.107" "link('pixellnet-latest-arm64.apk')=='pxllnet-0.1.107-arm64.apk'"
admin rollback android_app none | tail -5
both "новое приложение снято: секции android_app нет, мост на месте, migration авто-выключен" "'android_app' not in m and m['android']['arm64']['file']=='pixellnet-bridge-0.1.106-arm64.apk' and m['migration']['enabled'] is False"
both "latest.apk вернулся на последний обычный выпуск" "link('pixellnet-latest-arm64.apk')=='pixellnet-0.1.105-arm64.apk'"
both "версия не ниже 0.1.106 и без android_app" "tuple(map(int,m['version'].split('.')))>=(0,1,106)"
admin activate android_app 0.1.108 | tail -3
admin migration --enabled true --remind-in-days 14 | tail -2
both "вернули: android_app 0.1.108, migration включён" "m['android_app']['version']=='0.1.108' and m['migration']['enabled'] is True and link('pixellnet-latest-arm64.apk')=='pxllnet-0.1.108-arm64.apk'"
[ "$(sha_of pxl-win-v0.1.108.zip)" = "$WIN_ZIP_BEFORE" ] && echo "  PASS файл Windows за всё время не менялся" || { echo "  FAIL файл Windows изменился"; FAILED=1; }

# ============================================================================================================================
heading "5. ОТКАТ ТОЛЬКО android (мост): выпуск исправленного моста 0.1.109 -> откат на мост 0.1.106"
release 0.1.109 bridge | tail -4
both "android = мост 0.1.109, android_app и migration не тронуты" "m['android']['arm64']['file']=='pixellnet-bridge-0.1.109-arm64.apk' and m['android_app']['version']=='0.1.108' and m['migration']['enabled'] is True and m['version']=='0.1.109'"
admin rollback android | tail -3
show primary
both "android снова мост 0.1.106 (тот же SHA-256), android_app 0.1.108, windows 0.1.109, migration — как были" "m['android']['arm64']['file']=='pixellnet-bridge-0.1.106-arm64.apk' and m['android']['arm64']['sha256']=='$ANDROID_BRIDGE_SHA' and m['android_app']['version']=='0.1.108' and m['windows']['zip']['file']=='pxl-win-v0.1.109.zip' and m['migration']['enabled'] is True"
both "верхний version не ниже 0.1.106" "tuple(map(int,m['version'].split('.')))>=(0,1,106)"
both "latest.apk -> новое приложение 0.1.108" "link('pixellnet-latest-arm64.apk')=='pxllnet-0.1.108-arm64.apk'"
expect_fail "ДО моста" bash "$UP" rollback android 0.1.105
echo "  — ротация с KEEP_LAST=1: мост и ссылки целы, лишние обычные выпуски удаляются"
KEEP_LAST=1 bash "$UP" rotate 2>&1 | grep -c rotated | sed 's/^/    удалено файлов (primary+mirror): /' || true
both "после ротации KEEP=1: файлы моста 0.1.106 и 0.1.109 на месте" "all(ex('pixellnet-bridge-%s-%s.apk'%(v,a)) for v in ('0.1.106','0.1.109') for a in ('arm64','armv7','x86_64'))"
both "после ротации KEEP=1: цель latest.apk и файлы откатных снимков на месте" "ex('pxllnet-0.1.108-arm64.apk') and ex('pxllnet-0.1.107-arm64.apk') and ex('pixellnet-0.1.105-arm64.apk') and not ex('pixellnet-0.1.103-arm64.apk')"
admin verify | tail -3

# ============================================================================================================================
heading "6. ЗАЩИТЫ"
mkassets "$W/assets" legacy 0.1.110
expect_fail "заморожена" env ASSETS_DIR="$W/assets" bash "$UP" v0.1.110
both "отказ случился ДО заливки: файлов 0.1.110 на серверах нет" "not ex('pixellnet-0.1.110-arm64.apk') and not ex('pxl-win-v0.1.110.zip')"
expect_fail "не вида vX.Y.Z" bash "$UP" v0.1.110-rc1
expect_fail "не вида vX.Y.Z" bash "$UP" v0.1.110-beta
mkassets "$W/assets" bridge 0.1.109   # тот же выпуск моста, те же имена файлов, другие байты (подмена)
expect_fail "SHA-256 не совпал" env ASSETS_DIR="$W/assets" bash "$UP" v0.1.109
both "после отказа файлы моста 0.1.109 на сервере не перезаписаны (манифест ссылается на них же в истории)" "ex('pixellnet-bridge-0.1.109-arm64.apk') and m['windows']['zip']['sha256']==sha('pxl-win-v0.1.109.zip')"
mkassets "$W/assets" app 0.1.108
expect_fail "ниже текущей" env ASSETS_DIR="$W/assets" bash "$UP" v0.1.108
mkassets "$W/assets" app 0.1.111
rm "$W/assets/pixellnet-setup-0.1.111.exe"
echo "  \$ неполный релиз (нет Windows-установщика) -> ждём вторую платформу, ничего не трогаем"
ASSETS_DIR="$W/assets" bash "$UP" v0.1.111 2>&1 | grep -E "incomplete" | sed 's/^/    | /'
both "после неполного релиза 0.1.111 манифест прежний" "m['version']=='0.1.109' and not ex('pxllnet-0.1.111-arm64.apk')"
mkassets "$W/assets" app 0.1.112
printf 'MZ-not-an-apk' > "$W/assets/pxllnet-0.1.112-app-arm64-v8a-release.apk"
expect_fail "нет сигнатуры PK|слишком мал" env ASSETS_DIR="$W/assets" bash "$UP" v0.1.112
mkassets "$W/assets" app 0.1.113
printf '{"kind":"oops"}' > "$W/assets/android-kind.json"
expect_fail "не разобран" env ASSETS_DIR="$W/assets" bash "$UP" v0.1.113

# ============================================================================================================================
heading "7. СЕРВЕР, где уже лежит старый latest.json (состояния ещё нет) и порог 0.1.106"
export DRY_RUN_DIR="$W/srv2"
WWW="$DRY_RUN_DIR/primary/www"; mkdir -p "$WWW"
python3 -I -X utf8 - "$(pypath "$WWW")" <<'PY'
import hashlib, json, os, sys
D = sys.argv[1]
def put(name, data):
    open(os.path.join(D, name), "wb").write(data)
    return {"file": name, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
m = {"version": "0.1.105", "published_at": "2026-11-27T11:58:00Z",
     "android": {"arm64": put("pixellnet-0.1.105-arm64.apk", b"PK\x03\x04old-arm64" * 200),
                 "armv7": put("pixellnet-0.1.105-armv7.apk", b"PK\x03\x04old-armv7" * 200),
                 "x86_64": put("pixellnet-0.1.105-x86_64.apk", b"PK\x03\x04old-x86" * 200)},
     "windows": {"zip": put("pxl-win-v0.1.105.zip", b"PK\x03\x04winzip" * 200),
                 "setup": put("pixellnet-setup-0.1.105.exe", b"MZsetup" * 200)}}
json.dump(m, open(os.path.join(D, "latest.json"), "w"), indent=2)
print("  подготовлен старый latest.json версии 0.1.105 (как писал прежний скрипт)")
PY
DRY_MIRRORS="" release 0.1.106 bridge | tail -3
chk primary "состояние восстановлено из старого манифеста: android был 0.1.105 (обычный), стал мост 0.1.106" "m['version']=='0.1.106' and m['android']['arm64']['file']=='pixellnet-bridge-0.1.106-arm64.apk' and ex('pixellnet-0.1.105-arm64.apk')"
# Раньше здесь стояло «откат ТОЛЬКО windows на 0.1.105 проходит, версия всё равно 0.1.106» — то есть тест закреплял сам цикл: клиент
# Windows 0.1.105 видел бы «0.1.106 > 0.1.105» и ставил бы тот же pxl-win-v0.1.105.zip снова и снова. Теперь — отказ ДО записи.
CUR_SHA7=$(sha_of latest.json)
expect_fail "windows 0.1.105 ниже верхнего version 0.1.106" env DRY_MIRRORS="" bash "$UP" rollback windows 0.1.105
chk primary "откат ТОЛЬКО windows на 0.1.105 отклонён ДО записи: latest.json те же байты, версия 0.1.106, windows 0.1.106, android не тронут" "sha('latest.json')=='$CUR_SHA7' and m['version']=='0.1.106' and m['windows']['zip']['file']=='pxl-win-v0.1.106.zip' and m['android']['arm64']['file']=='pixellnet-bridge-0.1.106-arm64.apk'"
echo "  — маркер publish=hold внутри релиза (так будут идти теги этой ветки, .github/android-release-variant):"
mkassets "$W/assets" app 0.1.107 hold
DRY_MIRRORS="" ASSETS_DIR="$W/assets" bash "$UP" v0.1.107 2>&1 | grep -E "kind=|HOLD|staged" | sed 's/^/    | /'
chk primary "маркер hold: файлы нового приложения на сервере, манифест и ссылки не тронуты" "ex('pxllnet-0.1.107-arm64.apk') and m['version']=='0.1.106' and 'android_app' not in m and link('pixellnet-latest-arm64.apk')=='pixellnet-0.1.105-arm64.apk'"
DRY_MIRRORS="" admin verify | tail -2

# ============================================================================================================================
heading "8. РЕЖИМ ПУБЛИКАЦИИ: по умолчанию «на склад» для любого тега; сразу в latest.json — только явно (решение 06.12.2026)"
export DRY_RUN_DIR="$W/srv3"
mkdir -p "$DRY_RUN_DIR/primary/www" "$DRY_RUN_DIR/mirror/www"
old_latest_json "$DRY_RUN_DIR/primary/www"
cp -a "$DRY_RUN_DIR/primary/www/." "$DRY_RUN_DIR/mirror/www/"
CUR_SHA=$(sha_of latest.json)
both "исходно: боевой старый latest.json 0.1.105 (без schema), на обоих хостах одинаковый" "m['version']=='0.1.105' and 'schema' not in m and sha('latest.json')=='$CUR_SHA'"

untouched() { both "$1" "sha('latest.json')=='$CUR_SHA'"; }   # манифест не тронут: те же байты, что до выпуска
published() { # <версия> <описание>: манифест записан, ссылка latest.apk на этой версии
  CUR_SHA=$(sha_of latest.json)
  both "$2" "m['version']=='$1' and m['schema']==2 and m['android']['arm64']['file']=='pixellnet-$1-arm64.apk' and link('pixellnet-latest-arm64.apk')=='pixellnet-$1-arm64.apk'"
}
on_servers() { both "$2" "ex('pixellnet-$1-arm64.apk') and ex('pxl-win-v$1.zip') and ex('pixellnet-setup-$1.exe')"; }
said() { # <регулярка в выводе последнего запуска> <описание>
  if grep -Eq "$1" "$W/last.txt"; then echo "  PASS $2"; else echo "  FAIL $2"; sed 's/^/      /' "$W/last.txt" | tail -5; FAILED=1; fi
}
lastlines() { grep -E "$1" "$W/last.txt" || true; }

echo "-- 8.1 тег на main: код без нового CI, в релизе нет android-kind.json, флагов нет -> hold"
release 0.1.201 legacy > "$W/last.txt"; lastlines "kind=|staged"
said "kind=legacy publish=hold \(по умолчанию" "8.1 режим — hold «по умолчанию»"
untouched "8.1 манифест latest.json не тронут (те же байты)"
on_servers 0.1.201 "8.1 файлы 0.1.201 на обоих серверах, SHA-256 сверены"
state primary | grep -E "android|windows" || true
echo "-- 8.2 activate — запись (явной командой)"
admin activate all 0.1.201 | tail -3
published 0.1.201 "8.2 activate all 0.1.201: latest.json записан (schema 2), ссылка latest.apk -> 0.1.201"

echo "-- 8.3 маркер publish=hold -> hold"
PUB=hold release 0.1.202 legacy > "$W/last.txt"; lastlines "kind=|staged"
said "publish=hold \(маркер publish=hold" "8.3 режим — hold по маркеру"
untouched "8.3 манифест не тронут"

echo "-- 8.4 маркер publish=now -> запись"
PUB=now release 0.1.203 legacy > "$W/last.txt"; lastlines "kind=|done"
said "publish=now \(маркер publish=now" "8.4 режим — now по маркеру"
published 0.1.203 "8.4 маркер now: latest.json записан сразу, ссылки на 0.1.203"

echo "-- 8.5 ручной запуск БЕЗ галочки (MANUAL_RUN=1) -> hold, даже если в релизе маркер now"
MANUAL_RUN=1 PUB=now release 0.1.204 legacy > "$W/last.txt"; lastlines "kind=|staged"
said "publish=hold \(ручной запуск без publish_now" "8.5 режим — hold: ручной запуск без галочки"
untouched "8.5 манифест не тронут (остался 0.1.203)"
on_servers 0.1.204 "8.5 файлы 0.1.204 на серверах (на складе)"

echo "-- 8.6 ручной запуск С галочкой (MANUAL_RUN=1 PUBLISH_NOW=1) -> запись, даже если в релизе маркер hold"
MANUAL_RUN=1 PUBLISH_NOW=1 PUB=hold release 0.1.205 legacy > "$W/last.txt"; lastlines "kind=|done"
said "publish=now \(явно: --publish-now" "8.6 режим — now по галочке"
published 0.1.205 "8.6 галочка: latest.json записан"

echo "-- 8.7 флаг --publish-now при маркере hold -> запись"
PUB=hold release 0.1.206 legacy --publish-now > "$W/last.txt"; lastlines "kind=|done"
published 0.1.206 "8.7 --publish-now: latest.json записан"

echo "-- 8.8 явное «не публиковать» сильнее маркера now: HOLD=1 и --hold"
HOLD=1 PUB=now release 0.1.207 legacy > "$W/last.txt"; lastlines "kind=|staged"
said "publish=hold \(явно: --hold" "8.8 HOLD=1 при маркере now -> hold"
untouched "8.8 манифест не тронут (HOLD=1)"
PUB=now release 0.1.208 legacy --hold > "$W/last.txt"; lastlines "kind=|staged"
said "publish=hold \(явно: --hold" "8.8 --hold при маркере now -> hold"
untouched "8.8 манифест не тронут (--hold)"

echo "-- 8.9 противоречие: «не публиковать» и «публиковать сразу» вместе -> отказ ДО заливки"
mkassets "$W/assets" legacy 0.1.209 now
expect_fail "противоречие" env ASSETS_DIR="$W/assets" bash "$UP" --hold --publish-now v0.1.209
expect_fail "противоречие" env ASSETS_DIR="$W/assets" HOLD=1 PUBLISH_NOW=1 bash "$UP" v0.1.209
both "8.9 отказ ДО заливки: файлов 0.1.209 на серверах нет, манифест тот же" "not ex('pixellnet-0.1.209-arm64.apk') and sha('latest.json')=='$CUR_SHA'"

echo "-- 8.10 устаревший маркер publish=live (старый CI) -> hold с предупреждением, не запись"
PUB=live release 0.1.210 legacy > "$W/last.txt"; lastlines "WARNING|kind=|staged"
said "устаревшее publish=live" "8.10 предупреждение про устаревшее live"
said "publish=hold" "8.10 режим — hold"
untouched "8.10 манифест не тронут"

echo "-- 8.11 непонятное значение в маркере -> отказ (не гадаем)"
mkassets "$W/assets" legacy 0.1.211 maybe
expect_fail "не разобран" env ASSETS_DIR="$W/assets" bash "$UP" v0.1.211
both "8.11 файлов 0.1.211 на серверах нет, манифест тот же" "not ex('pixellnet-0.1.211-arm64.apk') and sha('latest.json')=='$CUR_SHA'"

echo "-- 8.12 RC-теги не выкладываются никогда: ни по умолчанию, ни с --publish-now, ни с галочкой"
mkassets "$W/assets" legacy 0.1.212 now
expect_fail "не вида vX.Y.Z" env ASSETS_DIR="$W/assets" bash "$UP" v0.1.212-rc1
expect_fail "не вида vX.Y.Z" env ASSETS_DIR="$W/assets" bash "$UP" --publish-now v0.1.212-rc1
expect_fail "не вида vX.Y.Z" env ASSETS_DIR="$W/assets" MANUAL_RUN=1 PUBLISH_NOW=1 bash "$UP" v0.1.212-rc1
expect_fail "не вида vX.Y.Z" env ASSETS_DIR="$W/assets" bash "$UP" v0.1.212-beta
both "8.12 файлов RC на серверах нет, манифест тот же" "not ex('pixellnet-0.1.212-arm64.apk') and sha('latest.json')=='$CUR_SHA'"

echo "-- 8.13 сам инструмент manifest: publish без --now = hold; --hold вместе с --now — ошибка; --now записывает"
RM="$ROOT/scripts/release_manifest.py"; WWW3="$(pypath "$DRY_RUN_DIR/primary/www")"
python3 -X utf8 "$RM" --root "$WWW3" publish --kind legacy --version 0.1.210 2>&1 | sed 's/^/    | /'
chk primary "8.13 publish без --now: манифест не тронут (hold)" "sha('latest.json')=='$CUR_SHA'"
expect_fail "противоречие" python3 -X utf8 "$RM" --root "$WWW3" publish --kind legacy --version 0.1.210 --hold --now
chk primary "8.13 после отказа манифест не тронут" "sha('latest.json')=='$CUR_SHA'"
python3 -X utf8 "$RM" --root "$WWW3" publish --kind legacy --version 0.1.210 --now 2>&1 | sed 's/^/    | /'
chk primary "8.13 publish --now: манифест записан" "m['version']=='0.1.210' and m['android']['arm64']['file']=='pixellnet-0.1.210-arm64.apk'"

# ============================================================================================================================
heading "9. WINDOWS НЕ ОТСТАЁТ ОТ ВЕРХНЕГО version (T-027 шаг 8, находка 2): отстающая запись — отказ ДО записи"
# Клиент Windows (0.1.105 и новее) сравнивает с собой ВЕРХНИЙ version, а файл берёт из windows.zip. Верхний выше версии Windows —
# клиент «обновляется» на тот же zip снова и снова. Каждая защита ниже — со сценарием, где она ДОЛЖНА отказать, и проверкой, что
# отказ случился ДО записи (те же байты latest.json), плюс контроль «нормальный путь проходит» (иначе защита = «запретить всё»).
export DRY_RUN_DIR="$W/srv4"
mkdir -p "$DRY_RUN_DIR/primary/www" "$DRY_RUN_DIR/mirror/www"
WWW4="$(pypath "$DRY_RUN_DIR/primary/www")"; RM="$ROOT/scripts/release_manifest.py"
release 0.1.105 legacy --publish-now | tail -1
release 0.1.106 bridge | tail -1
release 0.1.107 app --hold | tail -1
CUR_SHA=$(sha_of latest.json)
both "9.0 исходно: манифест 0.1.106 (мост + Windows 0.1.106), новое приложение 0.1.107 на складе (вместе с Windows 0.1.107)" "m['version']=='0.1.106' and m['windows']['zip']['file']=='pxl-win-v0.1.106.zip' and 'android_app' not in m"

echo "-- 9.1 activate ОДНОЙ секции (android_app 0.1.107) при Windows 0.1.106 -> отказ"
expect_fail "windows 0.1.106 ниже верхнего version 0.1.107" bash "$UP" activate android_app 0.1.107
both "9.1 отказ ДО записи: latest.json те же байты на обоих серверах, нового приложения в манифесте нет" "sha('latest.json')=='$CUR_SHA' and 'android_app' not in m"

echo "-- 9.2 контроль: activate all 0.1.107 проходит (Windows едет вместе с android_app)"
admin activate all 0.1.107 | tail -2
CUR_SHA=$(sha_of latest.json)
both "9.2 версия 0.1.107, android_app 0.1.107, windows 0.1.107" "m['version']=='0.1.107' and m['android_app']['version']=='0.1.107' and m['windows']['zip']['file']=='pxl-win-v0.1.107.zip'"
expect_ok "9.2 verify на согласованном манифесте: код 0" python3 -X utf8 "$RM" --root "$WWW4" verify

echo "-- 9.3 откат ТОЛЬКО windows (0.1.107 -> предыдущий 0.1.106) при верхнем 0.1.107 -> отказ"
expect_fail "windows 0.1.106 ниже верхнего version 0.1.107" bash "$UP" rollback windows
both "9.3 отказ ДО записи: latest.json те же байты, Windows остался 0.1.107" "sha('latest.json')=='$CUR_SHA' and m['windows']['zip']['file']=='pxl-win-v0.1.107.zip'"

echo "-- 9.4 publish --now --no-windows нового выпуска 0.1.108 при Windows 0.1.107 -> отказ (прямой вызов инструмента: обёртка --no-windows не передаёт)"
{ printf 'PK\003\004'; head -c 1500 /dev/urandom; } > "$DRY_RUN_DIR/primary/www/pxllnet-0.1.108-arm64.apk"
expect_fail "windows 0.1.107 ниже верхнего version 0.1.108" python3 -X utf8 "$RM" --root "$WWW4" publish --kind app --version 0.1.108 --now --no-windows
chk primary "9.4 отказ ДО записи: latest.json те же байты, android_app остался 0.1.107" "sha('latest.json')=='$CUR_SHA' and m['version']=='0.1.107' and m['android_app']['version']=='0.1.107'"
expect_ok "9.4 после отказа state.json цел: verify код 0 (снимок 0.1.108 не стал текущим)" python3 -X utf8 "$RM" --root "$WWW4" verify

echo "-- 9.5 осознанный обход --allow-windows-lag: запись проходит с предупреждением, verify потом падает (код 1)"
python3 -X utf8 "$RM" --root "$WWW4" publish --kind app --version 0.1.108 --now --no-windows --allow-windows-lag > "$W/last.txt" 2>&1 || true
sed 's/^/    | /' "$W/last.txt" | tail -3
said "WARNING: windows 0.1.107 ниже верхнего version 0.1.108" "9.5 предупреждение выведено"
chk primary "9.5 манифест записан: версия 0.1.108, Windows остался 0.1.107 (осознанно)" "m['version']=='0.1.108' and m['windows']['zip']['file']=='pxl-win-v0.1.107.zip'"
if grep -q '"windows-lag-allowed"' "$DRY_RUN_DIR/primary/www.state/state.json"; then echo "  PASS 9.5 обход записан в журнал state.json"; else echo "  FAIL 9.5 обход не записан в журнал"; FAILED=1; fi
expect_fail "VERIFY FAIL: windows 0.1.107 ниже верхнего version 0.1.108" python3 -X utf8 "$RM" --root "$WWW4" verify

echo "-- 9.6 стоп-краны при отставании: migration (не двигает верхний version) и снятие приложения (лечит) проходят без обхода"
expect_ok "9.6 migration --enabled false при отставании не блокируется" python3 -X utf8 "$RM" --root "$WWW4" migration --enabled false
expect_ok "9.6 rollback android_app none (верхний version падает до Windows) проходит без обхода" python3 -X utf8 "$RM" --root "$WWW4" rollback android_app none
chk primary "9.6 приложения в манифесте нет, версия 0.1.107 = Windows 0.1.107" "'android_app' not in m and m['version']=='0.1.107' and m['windows']['zip']['file']=='pxl-win-v0.1.107.zip'"
expect_ok "9.6 verify после лечения: код 0" python3 -X utf8 "$RM" --root "$WWW4" verify

echo "-- 9.7 следующий обычный выпуск (Windows в комплекте) держит инвариант"
release 0.1.109 app --publish-now | tail -1
both "9.7 версия 0.1.109, android_app 0.1.109, windows 0.1.109" "m['version']=='0.1.109' and m['android_app']['version']=='0.1.109' and m['windows']['zip']['file']=='pxl-win-v0.1.109.zip'"
expect_ok "9.7 verify: код 0" python3 -X utf8 "$RM" --root "$WWW4" verify

echo
if [ "$FAILED" = 0 ]; then echo "ИТОГ: все проверки PASS"; else echo "ИТОГ: ЕСТЬ FAIL"; exit 1; fi
