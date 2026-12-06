#!/usr/bin/env python3
"""Тесты плана сборок Android (scripts/ci_plan_android.py). Запуск: python3 scripts/test_ci_plan_android.py -v"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ci_plan_android as p  # noqa: E402

IDENT = p.read_properties(p.IDENTITIES_FILE)


def run(event, ref, variant=None, sbs=None, file_variant="legacy", publish="hold"):
    env = {
        "EVENT_NAME": event,
        "REF": ref,
        "REF_NAME": ref.split("/", 2)[-1],
        "INPUT_VARIANT": variant or "",
        "INPUT_SIDE_BY_SIDE": "true" if sbs else "",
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
