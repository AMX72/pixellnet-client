#!/usr/bin/env python3
"""Тесты плана сборок Android (scripts/ci_plan_android.py). Запуск: python3 scripts/test_ci_plan_android.py -v"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ci_plan_android as p  # noqa: E402

IDENT = p.read_properties(p.IDENTITIES_FILE)


def run(event, ref, variant=None, sbs=None, file_variant="legacy", publish="hold", pprof=None):
    env = {
        "EVENT_NAME": event,
        "REF": ref,
        "REF_NAME": ref.split("/", 2)[-1],
        "INPUT_VARIANT": variant or "",
        "INPUT_SIDE_BY_SIDE": "true" if sbs else "",
        "INPUT_PPROF": "" if pprof is None else ("true" if pprof else "false"),
    }
    return p.plan(env, {"variant": file_variant, "publish": publish}, IDENT)


class PlanTests(unittest.TestCase):
    def test_feat_core5_keeps_old_behaviour(self):
        # feat/core-5.9.1 и любая обычная feat/** — как до T-027: один пакет .core5, метка «PIXELLNET β», без выпуска
        for br in ("feat/core-5.9.1", "feat/languages-0.1.106", "feat/key-switch-reconnect"):
            items = run("push", "refs/heads/" + br)
            self.assertEqual(len(items), 1, br)
            it = items[0]
            self.assertEqual((it["kind"], it["mode"], it["suffix"], it["label"]), ("legacy", "bridge", ".core5", "PIXELLNET β"))
            self.assertEqual(it["expect_package"], "com.pixellnet.vpn.core5")
            self.assertEqual(it["release"], "false")
            self.assertEqual(it["artifact"], "pixellnet-android-apk")

    def test_pair_branches(self):
        for br in ("feat/bridge-0.1.106", "feat/app-0.1.107", "feat/mig-test"):
            items = run("push", "refs/heads/" + br, file_variant="bridge", publish="hold")
            self.assertEqual([i["kind"] for i in items], ["bridge", "app"], br)
            self.assertEqual([i["expect_package"] for i in items], ["com.pixellnet.vpn.mig", "com.pxllnet.app.mig"])
            self.assertEqual([i["expect_cert"] for i in items], ["bridge", "app"])
            self.assertEqual([i["expect_label"] for i in items], ["PIXELLNET (старое) β", "PXLLNET β"])
            self.assertTrue(all(i["release"] == "false" and i["suffix"] == ".mig" for i in items))
            self.assertEqual(len({i["artifact"] for i in items}), 2)

    def test_pair_branch_regex_is_not_greedy(self):
        # feat/bridging-something и feat/application-x — не пара
        self.assertEqual(run("push", "refs/heads/feat/bridging-x")[0]["suffix"], ".core5")
        self.assertEqual(run("push", "refs/heads/feat/application-x")[0]["suffix"], ".core5")

    def test_rc_branch_no_suffix_no_release(self):
        it = run("push", "refs/heads/rc/0.1.106", file_variant="bridge")[0]
        self.assertEqual((it["kind"], it["suffix"], it["release"]), ("bridge", "", "false"))
        self.assertEqual(it["expect_package"], "com.pixellnet.vpn")
        it = run("push", "refs/heads/rc/0.1.107", file_variant="app")[0]
        self.assertEqual((it["kind"], it["expect_package"], it["release"]), ("app", "com.pxllnet.app", "false"))
        it = run("push", "refs/heads/rc/x", file_variant="legacy")[0]
        self.assertEqual(it["kind"], "bridge")

    def test_tag_uses_variant_file(self):
        it = run("push", "refs/tags/v0.1.106", file_variant="bridge", publish="hold")[0]
        self.assertEqual((it["kind"], it["release"], it["publish"], it["asset_prefix"]), ("bridge", "true", "hold", "pixellnet"))
        it = run("push", "refs/tags/v0.1.107", file_variant="app", publish="now")[0]
        self.assertEqual((it["kind"], it["release"], it["publish"], it["asset_prefix"]), ("app", "true", "now", "pxllnet"))
        self.assertEqual(it["expect_package"], "com.pxllnet.app")
        self.assertEqual((it["expect_cert"], it["expect_label"]), ("app", "PXLLNET"))
        it = run("push", "refs/tags/v0.1.105")[0]  # без файла = как раньше по виду, но публикация — на склад (hold), не сразу
        self.assertEqual((it["kind"], it["release"], it["suffix"], it["expect_package"]), ("legacy", "true", "", "com.pixellnet.vpn"))
        self.assertEqual(it["publish"], "hold")
        self.assertEqual((it["label"], it["expect_label"]), ("PIXELLNET", "PIXELLNET"))

    def test_rc_tag_builds_real_packages(self):
        it = run("push", "refs/tags/v0.1.106-rc1", file_variant="bridge")[0]
        self.assertEqual((it["suffix"], it["expect_package"]), ("", "com.pixellnet.vpn"))

    def test_dispatch(self):
        self.assertEqual([i["kind"] for i in run("workflow_dispatch", "refs/heads/main", variant="pair")], ["bridge", "app"])
        it = run("workflow_dispatch", "refs/heads/main", variant="app", sbs=True)[0]
        self.assertEqual((it["expect_package"], it["release"]), ("com.pxllnet.app.mig", "false"))
        it = run("workflow_dispatch", "refs/heads/main", variant="bridge")[0]
        self.assertEqual(it["expect_package"], "com.pixellnet.vpn")
        # auto + side_by_side на обычной ветке — как раньше (.core5)
        it = run("workflow_dispatch", "refs/heads/main", variant="auto", sbs=True)[0]
        self.assertEqual(it["suffix"], ".core5")
        # auto без side_by_side — как раньше: пакет без суффикса, без выпуска
        it = run("workflow_dispatch", "refs/heads/main", variant="auto")[0]
        self.assertEqual((it["suffix"], it["release"]), ("", "false"))

    def test_variant_file_validation(self):
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as f:
            f.write("# c\nvariant=bridgee\n")
        try:
            with self.assertRaises(SystemExit):
                p.read_variant_file(f.name)
        finally:
            os.unlink(f.name)
        # нет файла — «на склад»: режим hold безусловный по умолчанию
        self.assertEqual(p.read_variant_file("/nonexistent/file"), {"variant": "legacy", "publish": "hold"})

    def test_publish_values(self):
        import tempfile

        def read(text):
            with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as f:
                f.write(text)
            try:
                return p.read_variant_file(f.name)
            finally:
                os.unlink(f.name)

        self.assertEqual(read("variant=bridge\n")["publish"], "hold")  # строки publish нет — hold
        self.assertEqual(read("variant=bridge\npublish=hold\n")["publish"], "hold")
        self.assertEqual(read("variant=app\npublish=now\n")["publish"], "now")
        for bad in ("live", "yes", "", "NOW"):
            with self.assertRaises(SystemExit, msg="publish=%r должен отвергаться" % bad):
                read("variant=bridge\npublish=%s\n" % bad)

    def test_only_an_explicit_now_publishes_now(self):
        # любой выпуск (тег) без явного now идёт на склад; ветки и ручные сборки выпуска не делают вовсе
        for variant in ("legacy", "bridge", "app"):
            self.assertEqual(run("push", "refs/tags/v0.1.200", file_variant=variant)[0]["publish"], "hold")
        for ref in ("refs/heads/main", "refs/heads/feat/x", "refs/heads/rc/0.1.106", "refs/heads/feat/bridge-0.1.106"):
            for it in run("push", ref):
                self.assertEqual((it["release"], it["publish"]), ("false", "hold"), ref)


class PprofPlanTests(unittest.TestCase):
    """T-027, 7в: сборка для профиля ядра — только ручной запуск со входом pprof; одна сборка, пакет .prof, без выпуска."""

    def test_normal_builds_never_have_pprof(self):
        refs = ("refs/heads/main", "refs/heads/feat/x", "refs/heads/feat/bridge-0.1.106", "refs/heads/feat/app-0.1.107",
                "refs/heads/rc/0.1.106", "refs/tags/v0.1.106", "refs/tags/v0.1.106-rc1", "refs/tags/v0.1.107")
        for ref in refs:
            for event in ("push", "workflow_dispatch"):
                for pprof in (None, False):  # вход не передан (push) или стоит «выключено» (ручной запуск по умолчанию)
                    for it in run(event, ref, file_variant="app", pprof=pprof):
                        self.assertEqual(it["pprof"], "false", (event, ref, pprof))
                        self.assertNotIn(".prof", it["suffix"], (event, ref))
                        self.assertFalse(it["expect_package"].endswith(".prof"), (event, ref))
        for variant in ("auto", "bridge", "app", "pair"):
            for it in run("workflow_dispatch", "refs/heads/main", variant=variant, pprof=False):
                self.assertEqual(it["pprof"], "false", variant)

    def test_pprof_off_is_the_same_plan_as_no_input(self):
        for ref in ("refs/heads/main", "refs/heads/feat/app-0.1.107", "refs/tags/v0.1.107"):
            self.assertEqual(run("workflow_dispatch", ref, file_variant="app"), run("workflow_dispatch", ref, file_variant="app", pprof=False), ref)

    def test_pprof_app_build(self):
        items = run("workflow_dispatch", "refs/heads/feat/app-0.1.107", variant="app", pprof=True)
        self.assertEqual(len(items), 1)
        it = items[0]
        self.assertEqual((it["kind"], it["mode"], it["suffix"], it["pprof"]), ("app", "app", ".prof", "true"))
        self.assertEqual(it["expect_package"], "com.pxllnet.app.prof")
        self.assertEqual((it["label"], it["expect_label"]), ("PXLLNET prof", "PXLLNET prof"))
        self.assertEqual((it["expect_cert"], it["release"], it["publish"]), ("app", "false", "hold"))
        self.assertEqual((it["id"], it["artifact"]), ("app-prof", "pixellnet-android-app-prof"))

    def test_pprof_never_collides_with_beta_or_working_package(self):
        pkg = run("workflow_dispatch", "refs/heads/main", variant="app", pprof=True)[0]["expect_package"]
        self.assertNotIn(pkg, {"com.pxllnet.app", "com.pxllnet.app.mig", "com.pixellnet.vpn", "com.pixellnet.vpn.mig", "com.pixellnet.vpn.core5"})

    def test_pprof_on_a_pair_branch_or_pair_variant_builds_only_the_app(self):
        # ядро у моста и нового приложения одно — две одинаковые сборки профиля ни к чему
        for variant in ("auto", "pair"):
            items = run("workflow_dispatch", "refs/heads/feat/app-0.1.107", variant=variant, pprof=True)
            self.assertEqual([i["kind"] for i in items], ["app"], variant)
            self.assertEqual(items[0]["expect_package"], "com.pxllnet.app.prof")

    def test_pprof_bridge_and_legacy(self):
        it = run("workflow_dispatch", "refs/heads/main", variant="bridge", pprof=True)[0]
        self.assertEqual((it["kind"], it["expect_package"], it["expect_label"], it["expect_cert"]), ("bridge", "com.pixellnet.vpn.prof", "PIXELLNET (старое) prof", "bridge"))
        it = run("workflow_dispatch", "refs/heads/main", variant="auto", pprof=True)[0]  # обычная ветка: legacy
        self.assertEqual((it["kind"], it["expect_package"], it["expect_label"]), ("legacy", "com.pixellnet.vpn.prof", "PIXELLNET prof"))
        self.assertEqual(it["artifact"], "pixellnet-android-legacy-prof", "не имя артефакта обычной legacy-сборки")

    def test_pprof_on_a_tag_ref_is_never_a_release(self):
        # ручной запуск на теге: без pprof был бы выпуск (release=true), с pprof — никогда
        base = run("workflow_dispatch", "refs/tags/v0.1.107", file_variant="app", publish="now")[0]
        self.assertEqual(base["release"], "true")
        it = run("workflow_dispatch", "refs/tags/v0.1.107", file_variant="app", publish="now", pprof=True)[0]
        self.assertEqual((it["release"], it["publish"], it["pprof"]), ("false", "hold", "true"))

    def test_entry_itself_never_makes_a_release_out_of_a_pprof_build(self):
        # второй слой защиты: даже если вызвать entry() напрямую с просьбой о выпуске, pprof-сборка выпуском не станет
        for kind in ("legacy", "bridge", "app"):
            it = p.entry(kind, "", True, "now", IDENT, pprof=True)
            self.assertEqual((it["release"], it["publish"], it["suffix"], it["pprof"]), ("false", "hold", ".prof", "true"), kind)
        it = p.entry("app", "", True, "now", IDENT)  # без pprof — как просили
        self.assertEqual((it["release"], it["publish"], it["pprof"]), ("true", "now", "false"))

    def test_pprof_is_refused_outside_a_manual_run(self):
        for event in ("push", "pull_request", "schedule"):
            with self.assertRaises(SystemExit, msg=event):
                run(event, "refs/heads/feat/app-0.1.107", pprof=True)

    def test_only_the_word_true_turns_it_on(self):
        for junk in ("yes", "1", "True ", "on", "TRUE"):
            env = {"EVENT_NAME": "workflow_dispatch", "REF": "refs/heads/main", "REF_NAME": "main", "INPUT_VARIANT": "app", "INPUT_SIDE_BY_SIDE": "", "INPUT_PPROF": junk}
            it = p.plan(env, {"variant": "legacy", "publish": "hold"}, IDENT)[0]
            # «True » и «TRUE» после strip().lower() — это true (так присылает GitHub для boolean); «yes», «1», «on» — нет
            self.assertEqual(it["pprof"], "true" if junk.strip().lower() == "true" else "false", junk)


class CoreFlagsAndPprofWorkflowTests(unittest.TestCase):
    """Тексты workflow и патча: ядро без -N -l, pprof-определение — только по просьбе, обе проверки на месте."""

    @staticmethod
    def _read(*parts):
        with open(os.path.join(p.ROOT, *parts), encoding="utf-8", newline="") as f:
            return f.read().replace("\r\n", "\n")

    def setUp(self):
        self.wf = self._read(".github", "workflows", "build-android.yml")

    def test_pprof_input_is_a_boolean_that_is_off_by_default(self):
        import re
        m = re.search(r"\n      pprof:\n(?P<body>(?:        .*\n)+)", self.wf)
        self.assertIsNotNone(m, "нет входа pprof у workflow_dispatch")
        self.assertRegex(m.group("body"), r"type: boolean")
        self.assertRegex(m.group("body"), r"default: false")

    def test_the_plan_gets_the_input_and_the_build_gets_the_matrix_flag(self):
        self.assertIn("INPUT_PPROF: ${{ inputs.pprof }}", self.wf)
        self.assertIn("PPROF: ${{ matrix.pprof }}", self.wf)

    def test_dart_define_exists_exactly_once_and_only_under_the_pprof_condition(self):
        lines = self.wf.split("\n")
        # сборка приложения получает определение в одном месте; строки «flutter test» (проверки самого определения) и комментарии не в счёт
        found = [k for k, l in enumerate(lines)
                 if "--dart-define=PIXELLNET_PPROF=true" in l and not l.lstrip().startswith("#") and "flutter test" not in l]
        self.assertEqual(len(found), 1, "определение передаётся в одном месте")
        i = found[0]
        self.assertIn('if [ "${PPROF}" = "true" ]; then', lines[i - 1], "определение — только под условием плана")
        self.assertIn("EXTRA+=(", lines[i])
        self.assertIn("fi", lines[i + 1])
        build = [l for l in lines if "flutter build apk" in l]
        self.assertTrue(build and all("PIXELLNET_PPROF" not in l for l in build), "в самой команде сборки определения нет")

    def test_no_other_workflow_passes_the_pprof_define(self):
        d = os.path.join(p.ROOT, ".github", "workflows")
        for name in sorted(os.listdir(d)):
            if name.endswith((".yml", ".yaml")) and name != "build-android.yml":
                self.assertNotIn("PIXELLNET_PPROF", self._read(".github", "workflows", name), name)

    def test_flutter_build_still_uses_main_prod(self):
        import re
        logical = re.sub(r"\\\n\s*", " ", self.wf)
        builds = re.findall(r"flutter build apk[^\n]*", logical)
        self.assertEqual(len(builds), 1)
        self.assertIn("-t lib/main_prod.dart", builds[0])

    def test_marker_gate_runs_after_the_build_and_decides_by_the_matrix(self):
        self.assertIn("scripts/ci_check_pprof.sh out", self.wf)
        i = self.wf.index("scripts/ci_check_pprof.sh out")
        self.assertGreater(i, self.wf.index("flutter build apk --release"))
        self.assertLess(i, self.wf.index("Upload artifact"))
        window = self.wf[i - 400:i + 100]
        self.assertIn('if [ "${PPROF}" = "true" ]; then WANT=yes; else WANT=no; fi', window)
        self.assertIn("PPROF: ${{ matrix.pprof }}", window)

    def test_core_flags_are_checked_twice_dry_run_before_the_build_and_the_real_log_after(self):
        dry = self.wf.index("make -n android")
        real = self.wf.index("make android TAGS=")
        self.assertLess(self.wf.index("git apply ../hiddify-core-pixellnet.patch"), dry, "ворота — после патча")
        self.assertLess(dry, real)
        self.assertIn("ci_check_core_flags.sh ../make-android-dryrun.log", self.wf)
        self.assertIn("ci_check_core_flags.sh ../make-android.log", self.wf)
        self.assertLess(real, self.wf.index("ci_check_core_flags.sh ../make-android.log"))
        # конвейер с tee: без pipefail падение make не заметили бы
        build = self.wf[real - 200:real + 400]
        self.assertIn("set -o pipefail", build)
        self.assertIn("2>&1 | tee ../make-android.log", build)

    def test_the_core_patch_removes_the_flags_and_adds_none(self):
        patch = self._read("hiddify-core-pixellnet.patch")
        self.assertTrue(patch.startswith("diff --git a/Makefile b/Makefile\n"), "часть для Makefile")
        part = patch.split("\ndiff --git ", 1)[0]
        removed = [l for l in part.split("\n") if l.startswith("-") and not l.startswith("---")]
        added = [l for l in part.split("\n") if l.startswith("+") and not l.startswith("+++")]
        self.assertEqual(len(removed), 1)
        self.assertIn("gomobile bind", removed[0])
        self.assertIn('-gcflags "all=-N -l"', removed[0], "убирается ровно строка с -N -l")
        code = [l for l in added if not l.startswith("+#")]
        self.assertEqual(len(code), 1)
        self.assertIn("gomobile bind", code[0])
        self.assertNotIn("gcflags", code[0], "в новой команде -gcflags нет вовсе (оптимизации и инлайн — по умолчанию Go)")
        for l in added:
            self.assertNotIn("-gcflags", l)
            self.assertNotIn("-N -l", l)
        # вся остальная строка сборки та же: убран только кусок с флагами
        self.assertEqual(code[0][1:], removed[0][1:].replace(' -gcflags "all=-N -l"', ""))

    def test_smoke_workflow_runs_both_gate_self_tests(self):
        smoke = self._read(".github", "workflows", "android-gradle-smoke.yml")
        self.assertIn("bash scripts/test_ci_check_core_flags.sh", smoke)
        self.assertIn("bash scripts/test_ci_check_pprof.sh", smoke)

    def test_dart_pprof_tests_run_in_both_modes(self):
        self.assertIn("flutter test test/core/model/environment_pprof_test.dart", self.wf)
        self.assertIn("flutter test --dart-define=PIXELLNET_PPROF=true test/core/model/environment_pprof_test.dart", self.wf)

    def test_core_idle_cpu_gates_run_after_the_patch_and_before_the_core_build(self):
        # T-027 (14.12, P0 и P1 разбора CPU в фоне): тесты снимков горутин (пакет hcoretest) и монитора (-run Monitoring)
        # идут после наложения патча и до сборки AAR; Windows тоже проверяет монитор (патч общий).
        patched = self.wf.index("git apply ../hiddify-core-pixellnet.patch")
        build = self.wf.index("make android TAGS=")
        guard = self.wf.index("./v2/grpcguard/ ./v2/grpcguard/hcoretest/")
        monitor = self.wf.index("-run Monitoring ./v2/config/pixellnettest/")
        self.assertLess(patched, guard)
        self.assertLess(guard, build)
        self.assertLess(patched, monitor)
        self.assertLess(monitor, build)
        windows = self._read(".github", "workflows", "build-windows.yml")
        self.assertIn("-run Monitoring ./v2/config/pixellnettest/", windows)
        self.assertLess(windows.index("git apply ../hiddify-core-pixellnet.patch"), windows.index("-run Monitoring ./v2/config/pixellnettest/"))
        self.assertLess(windows.index("-run Monitoring ./v2/config/pixellnettest/"), windows.index("make windows-amd64"))

    def test_the_core_patch_carries_the_idle_cpu_changes_and_their_tests(self):
        patch = self._read("hiddify-core-pixellnet.patch")
        # P0: одно место запуска писателя, интервал 10 минут, тест на «один писатель»
        self.assertIn("startGoroutineSnapshots(static.BaseContext, sWorkingPath, sSetupMode)", patch)
        self.assertNotIn("+\tgo writeGoroutineSnapshots(static.BaseContext", patch)
        self.assertIn("+const GoroutineSnapshotInterval = 10 * time.Minute", patch)
        self.assertIn("diff --git a/v2/grpcguard/hcoretest/goroutine_snapshots_test.go", patch)
        # P1: monitoring и cache_file вне условия Clash API, Clash API — внутри
        self.assertIn("diff --git a/v2/config/pixellnettest/monitoring_test.go", patch)
        self.assertIn("+\toptions.Experimental = &option.ExperimentalOptions{\n", patch)
        self.assertIn("+\t\toptions.Experimental.ClashAPI = &option.ClashAPIOptions{\n", patch)

    def test_the_core_patch_keeps_the_service_platform_from_the_window(self):
        # T-027 (14.12, находка 8.5/8.6): Setup окна (платформа nil) не затирает платформу службы; Close службы её отпускает.
        # Тесты — в пакете hcoretest, который уже идёт в воротах «Core gRPC guard tests» до сборки AAR.
        patch = self._read("hiddify-core-pixellnet.patch")
        self.assertIn("diff --git a/v2/hcore/platform_ref.go", patch)
        self.assertIn("diff --git a/v2/grpcguard/hcoretest/platform_test.go", patch)
        self.assertIn("+\trememberPlatformLocked(params.Mode, platformInterface)\n", patch)
        self.assertIn("+\treleasePlatform(mode)\n", patch)
        # прежние безусловные присваивания в Setup ушли
        self.assertNotIn("+\tstatic.globalPlatformInterface = platformInterface\n\ttcpConn", patch)
        self.assertIn("-\tstatic.globalPlatformInterface = platformInterface\n", patch)
        self.assertIn("./v2/grpcguard/ ./v2/grpcguard/hcoretest/", self.wf)

    def test_core_network_recovery_gate_runs_after_the_patch_and_before_the_build_in_both_workflows(self):
        # T-038 (23.12): тесты восстановления сети (sing-tun, монитор, libbox, route, пул «Автовыбора», адреса проверки)
        # идут по пропатченному дереву до сборки; патч один и тот же для двух систем
        windows = self._read(".github", "workflows", "build-windows.yml")
        for name, wf, build in (("android", self.wf, "make android TAGS="), ("windows", windows, "make windows-amd64")):
            gate = wf.index("Core network recovery tests (T-038) - gate")
            self.assertLess(wf.index("git apply ../hiddify-core-pixellnet.patch"), gate, name)
            self.assertLess(gate, wf.index(build), name)
            step = wf[gate:wf.index(build)]
            for package in ("github.com/sagernet/sing-tun", "github.com/sagernet/sing-box/common/monitoring",
                            "github.com/sagernet/sing-box/route", "github.com/sagernet/sing-box/experimental/libbox",
                            "github.com/sagernet/sing-box/protocol/group/balancer", "./v2/config/pixellnettest/"):
                self.assertIn(package, step, name)
            for pattern in ("TestH_NetworkChanged", "TestH_NoDefault", "TestH_Monitor", "TestH_Pool"):
                self.assertIn(pattern, step, name)
            self.assertIn("set -e", step, "первая упавшая проверка останавливает шаг: " + name)

    def test_the_core_patch_carries_the_network_recovery_changes_and_their_tests(self):
        patch = self._read("hiddify-core-pixellnet.patch")
        for path in (
            "hiddify-sing-box/replace/sing-tun/monitor_shared.go",  # повтор поиска маршрута, RecheckNow
            "hiddify-sing-box/replace/sing-tun/h_monitor_no_route_test.go",
            "hiddify-sing-box/route/network.go",  # проверка после сна, ветка «race»
            "hiddify-sing-box/route/h_interface_wait.go",
            "hiddify-sing-box/route/h_interface_wait_test.go",
            "hiddify-sing-box/route/h_power_resume_test.go",
            "hiddify-sing-box/route/h_interface_repeat_test.go",
            "hiddify-sing-box/experimental/libbox/monitor.go",  # G1: повтор, дедуп «сети нет»
            "hiddify-sing-box/experimental/libbox/h_monitor_retry_test.go",
            "hiddify-sing-box/experimental/libbox/h_monitor_repeat_test.go",
            "hiddify-sing-box/common/monitoring/outbound_monitoring.go",  # M2
            "hiddify-sing-box/common/monitoring/h_link_index_test.go",
            "hiddify-sing-box/common/monitoring/h_network_changed_test.go",  # не чаще раза в 30 с: круг проверок после смены сети
            "hiddify-sing-box/experimental/libbox/h_monitor_close_test.go",  # поздний отчёт после Close
            "hiddify-sing-box/protocol/group/balancer/h_pool_stay_test.go",  # слот держится 60 с
            "hiddify-sing-box/protocol/group/balancer/h_pool.go",  # возврат на канал с одним потоком
            "hiddify-sing-box/protocol/group/balancer/h_pool_preferred_test.go",
            "hiddify-sing-box/option/balancer.go",
            "v2/config/pixellnettest/test_urls_test.go",  # M1
            "v2/config/pixellnettest/test_hosts_dns_test.go",  # ipv4_only для доменов проверки
            "v2/config/pixellnettest/auto_preferred_test.go",
        ):
            self.assertIn("diff --git a/%s b/%s\n" % (path, path), patch, path)
        # пути подмодулей идут ПОСЛЕ всех путей самого ядра: тест про Makefile (первая часть) и разбор по «a/v2/» их не задевают
        self.assertGreater(patch.index("diff --git a/hiddify-sing-box/"), patch.rindex("diff --git a/v2/"))
        # M1: в списке адресов проверки нет https-адресов
        self.assertIn('+\t"http://connectivitycheck.gstatic.com/generate_204",\n', patch)
        self.assertNotIn('+\t\t"https://www.google.com/generate_204"', patch)
        # повтор поиска маршрута: 1, 2, 5, 10 и 30 секунд
        self.assertIn(
            "var noRouteRetryDelays = []time.Duration{time.Second, 2 * time.Second, 5 * time.Second, 10 * time.Second, 30 * time.Second}",
            patch,
        )

    def test_both_core_builds_gate_the_background_cpu_changes(self):
        # T-039 (24.12): ожидание TUN в gVisor без удержания P и Mobile.runtimeStats() — тесты идут до сборки ядра;
        # само ожидание (сборка только под Linux) запускается в сборке Android на ubuntu
        windows = self._read(".github", "workflows", "build-windows.yml")
        for name, wf, build in (("android", self.wf, "make android TAGS="), ("windows", windows, "make windows-amd64")):
            gate = wf.index("Core CPU in background tests (T-039) - gate")
            self.assertLess(wf.index("git apply ../hiddify-core-pixellnet.patch"), gate, name)
            self.assertLess(gate, wf.index(build), name)
            step = wf[gate:wf.index(build)]
            self.assertIn("set -e", step, name)
            for package in ("./v2/hcore/runtimestats/", "./v2/grpcguard/hcoretest/"):
                self.assertIn(package, step, name)
        self.assertIn("github.com/sagernet/gvisor/pkg/rawfile", self.wf)

    def test_the_core_patch_carries_the_background_cpu_changes_and_their_tests(self):
        patch = self._read("hiddify-core-pixellnet.patch")
        for path in (
            "hiddify-sing-box/replace/gvisor/pkg/rawfile/rawfile_unsafe.go",
            "hiddify-sing-box/replace/gvisor/pkg/rawfile/h_blocking_poll_test.go",
            "platform/mobile/mobile.go",  # Mobile.runtimeStats()
            "v2/hcore/runtime_stats.go",
            "v2/hcore/runtimestats/runtimestats.go",
            "v2/hcore/runtimestats/runtimestats_test.go",
            "v2/grpcguard/hcoretest/runtime_stats_test.go",
        ):
            self.assertIn("diff --git a/%s b/%s\n" % (path, path), patch, path)
        # ожидание TUN идёт через BlockingPoll, прямого ppoll в нём нет
        self.assertIn("+\t_, errno := BlockingPoll(&pevents[0], len(pevents), nil)\n", patch)
        self.assertIn("-\t_, _, errno := unix.Syscall6(unix.SYS_PPOLL,", patch)
        self.assertIn("+func RuntimeStats() string {\n", patch)

    def test_both_core_builds_gate_the_channel_check_rounds(self):
        # T-039 (25.12): одна смена сети — один круг проверок каналов (P1, P2, P3, P8): ворота идут до сборки ядра
        windows = self._read(".github", "workflows", "build-windows.yml")
        for name, wf, build in (("android", self.wf, "make android TAGS="), ("windows", windows, "make windows-amd64")):
            gate = wf.index("Core channel-check rounds (T-039) - gate")
            self.assertLess(wf.index("git apply ../hiddify-core-pixellnet.patch"), gate, name)
            self.assertLess(gate, wf.index(build), name)
            step = wf[gate:wf.index(build)]
            self.assertIn("set -e", step, name)
            self.assertIn("-run 'TestH_Rounds'", step, name)
        patch = self._read("hiddify-core-pixellnet.patch")
        for path in (
            "hiddify-sing-box/adapter/h_interface_flags.go",
            "hiddify-sing-box/common/monitoring/h_rounds_test.go",
            "hiddify-sing-box/experimental/libbox/h_monitor_dns_only_test.go",
            "hiddify-sing-box/route/h_rounds_test.go",
            "v2/grpcguard/hcoretest/network_paused_test.go",
            "v2/hcore/network_down.go",
            "v2/hcore/connectivity.go",
        ):
            self.assertIn("diff --git a/%s b/%s\n" % (path, path), patch, path)
    def test_both_core_builds_gate_the_ipv6_only_host(self):
        # T-039 (27.12): настройки, собранные без сети, не считают компьютер «только IPv6»
        windows = self._read(".github", "workflows", "build-windows.yml")
        for name, wf, build in (("android", self.wf, "make android TAGS="), ("windows", windows, "make windows-amd64")):
            gate = wf.index("Core IPv6-only host (T-039) - gate")
            self.assertLess(wf.index("git apply ../hiddify-core-pixellnet.patch"), gate, name)
            self.assertLess(gate, wf.index(build), name)
            step = wf[gate:wf.index(build)]
            self.assertIn("set -e", step, name)
            self.assertIn("./v2/config/hostip/", step, name)
        patch = self._read("hiddify-core-pixellnet.patch")
        for path in ("v2/config/hostip/hostip.go", "v2/config/hostip/hostip_test.go", "v2/config/ipv6_only.go"):
            self.assertIn("diff --git a/%s b/%s\n" % (path, path), patch, path)

    def test_both_core_builds_gate_the_weak_pc_changes(self):
        # T-040 (27.12): слабый ПК — DNS и предел box.log: ворота идут до сборки ядра
        windows = self._read(".github", "workflows", "build-windows.yml")
        for name, wf, build in (("android", self.wf, "make android TAGS="), ("windows", windows, "make windows-amd64")):
            gate = wf.index("Core weak PC (T-040) - gate")
            self.assertLess(wf.index("git apply ../hiddify-core-pixellnet.patch"), gate, name)
            self.assertLess(gate, wf.index(build), name)
            step = wf[gate:wf.index(build)]
            self.assertIn("set -e", step, name)
            for run in ("-run 'TestWeakPC|TestDNSCache'", "-run 'TestH_FileLog'", "-run 'TestH_GroupSequentialLastServer|TestH_GroupSequentialBounds|TestH_GroupSequentialShares|TestH_GroupSequentialEmptyAnswer|TestH_GroupSequentialFiltered'"):
                self.assertIn(run, step, name)
        patch = self._read("hiddify-core-pixellnet.patch")
        for path in (
            "v2/config/pixellnettest/weak_pc_test.go",
            "v2/hcore/diagnostics.go",
            "hiddify-sing-box/dns/transport/group.go",
            "hiddify-sing-box/dns/transport/h_group_sequential_empty_test.go",
            "hiddify-sing-box/dns/transport/h_group_sequential.go",
            "hiddify-sing-box/dns/transport/h_group_sequential_last_test.go",
            "hiddify-sing-box/log/h_file_log.go",
            "hiddify-sing-box/log/h_file_log_test.go",
            "hiddify-sing-box/log/observable.go",
        ):
            self.assertIn("diff --git a/%s b/%s\n" % (path, path), patch, path)

    def test_both_core_builds_gate_the_xhttp_connections(self):
        # T-040 (27.12): XHTTP не копит TCP-соединения: тесты пакета идут до сборки ядра
        windows = self._read(".github", "workflows", "build-windows.yml")
        for name, wf, build in (("android", self.wf, "make android TAGS="), ("windows", windows, "make windows-amd64")):
            gate = wf.index("Core XHTTP connections (T-040) - gate")
            self.assertLess(wf.index("git apply ../hiddify-core-pixellnet.patch"), gate, name)
            self.assertLess(gate, wf.index(build), name)
            step = wf[gate:wf.index(build)]
            self.assertIn("set -e", step, name)
            self.assertIn("github.com/sagernet/sing-box/transport/v2rayxhttp", step, name)
        patch = self._read("hiddify-core-pixellnet.patch")
        for path in ("client.go", "conn.go", "dialer.go", "h_upload_pool.go", "h_upload_pool_test.go"):
            path = "hiddify-sing-box/transport/v2rayxhttp/" + path
            self.assertIn("diff --git a/%s b/%s\n" % (path, path), patch, path)

    def test_both_core_builds_gate_the_auto_select_order(self):
        # T-040 (28.12): XHTTP по h2/h3 — впереди WS и Reality, по http/1.1 — позади: тесты порядка до сборки ядра
        windows = self._read(".github", "workflows", "build-windows.yml")
        for name, wf, build in (("android", self.wf, "make android TAGS="), ("windows", windows, "make windows-amd64")):
            gate = wf.index("Core auto-select order (T-040) - gate")
            self.assertLess(wf.index("git apply ../hiddify-core-pixellnet.patch"), gate, name)
            self.assertLess(gate, wf.index(build), name)
            step = wf[gate:wf.index(build)]
            self.assertIn("set -e", step, name)
            self.assertIn("TestAutoSelectOrder", step, name)
        patch = self._read("hiddify-core-pixellnet.patch")
        for path in ("v2/config/pixellnettest/auto_order_test.go",
                     "hiddify-sing-box/transport/v2rayxhttp/h_http_version.go",
                     "hiddify-sing-box/transport/v2rayxhttp/h_http_version_test.go"):
            self.assertIn("diff --git a/%s b/%s\n" % (path, path), patch, path)

class EntrypointTests(unittest.TestCase):
    def test_every_flutter_build_uses_main_prod(self):
        # Выпуск — из lib/main_prod.dart (Environment.prod): в lib/main.dart (dev) ядро открывает pprof на 127.0.0.1:6060,
        # отладка включена по умолчанию и в версии «dev». Любая сборка приложения в CI обязана указывать -t lib/main_prod.dart.
        import re
        wf = os.path.join(p.ROOT, ".github", "workflows")
        found = 0
        for name in sorted(os.listdir(wf)):
            if not name.endswith((".yml", ".yaml")):
                continue
            with open(os.path.join(wf, name), encoding="utf-8") as f:
                text = f.read()
            logical = re.sub(r"\\\r?\n\s*", " ", text)  # строки, склеенные обратной косой чертой
            for m in re.finditer(r"flutter build (?:apk|appbundle|windows|ipa|linux|macos|ios)\b[^\n]*", logical):
                found += 1
                self.assertIn("lib/main_prod.dart", m.group(0), "%s: сборка без -t lib/main_prod.dart: %s" % (name, m.group(0)[:100]))
        self.assertGreaterEqual(found, 3, "ожидали не меньше трёх сборок (Android, smoke, Windows), нашли %d" % found)


class UploadWorkflowTests(unittest.TestCase):
    """upload-to-server.yml (для workflow_run берётся из main): режим по умолчанию — «на склад», сразу — только явно."""

    def setUp(self):
        with open(os.path.join(p.ROOT, ".github", "workflows", "upload-to-server.yml"), encoding="utf-8") as f:
            self.text = f.read()

    def test_manual_run_has_publish_now_unchecked_by_default(self):
        import re
        m = re.search(r"\n      publish_now:\n(?P<body>(?:        .*\n)+)", self.text)
        self.assertIsNotNone(m, "нет входа publish_now у workflow_dispatch")
        self.assertRegex(m.group("body"), r"type: boolean")
        self.assertRegex(m.group("body"), r"default: false")
        self.assertNotRegex(self.text, r"\n      hold:\n", "вход hold заменён на publish_now (по умолчанию и так hold)")

    def test_env_passes_explicit_choices_only(self):
        self.assertIn("PUBLISH_NOW: ${{ github.event.inputs.publish_now == 'true' && '1' || '' }}", self.text)
        self.assertIn("MANUAL_RUN: ${{ github.event_name == 'workflow_dispatch' && '1' || '' }}", self.text)
        self.assertNotIn("          HOLD:", self.text, "HOLD из входа больше не передаётся")

    def test_prerelease_tags_are_still_refused(self):
        self.assertIn("!contains(github.event.workflow_run.head_branch, '-')", self.text)
        self.assertIn("!contains(github.event.workflow_run.head_branch, '/')", self.text)
        self.assertIn(r"^v[0-9]+\.[0-9]+\.[0-9]+$", self.text)

    def test_no_push_trigger(self):
        head = self.text.split("\njobs:", 1)[0]
        self.assertNotRegex(head, r"\n  push:", "upload-to-server не должен запускаться от push")


class VerifyApkCallTests(unittest.TestCase):
    """Проверка манифеста пары (ci_verify_apk.sh, пятый аргумент `manifest`) просится только там, где APK собираем сейчас."""

    def _calls(self, name):
        import re
        with open(os.path.join(p.ROOT, ".github", "workflows", name), encoding="utf-8") as f:
            text = f.read()
        logical = re.sub(r"\\\r?\n\s*", " ", text)
        return [m.group(0) for m in re.finditer(r"bash scripts/ci_verify_apk\.sh[^\n]*", logical)]

    def test_build_android_asks_for_the_manifest_check(self):
        calls = self._calls("build-android.yml")
        self.assertTrue(calls, "в build-android.yml нет вызова ci_verify_apk.sh")
        for c in calls:
            self.assertRegex(c, r'"\$EXPECT_LABEL"\s+manifest\b', "сборка обязана просить проверку манифеста пары: " + c)

    def test_published_0_1_105_is_checked_without_the_manifest(self):
        # в выпущенном 0.1.105 нет ни <queries> на новое приложение, ни провайдера выдачи ключа: манифест у него не проверяем
        calls = self._calls("android-gradle-smoke.yml")
        self.assertGreaterEqual(len(calls), 2)
        for c in calls:
            self.assertNotRegex(c, r"\bmanifest\b", "выпущенное 0.1.105 не имеет частей моста: " + c)


if __name__ == "__main__":
    unittest.main()
