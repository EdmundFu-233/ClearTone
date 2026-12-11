#!/usr/bin/env python3
"""Offline tests for helper staging and synthetic iOS codesign output."""

import importlib.util
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


def load_script(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


stage_helper_runtime = load_script("stage_helper_runtime")


class HelperStagingTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="cleartone-stage-test-")
        self.root = Path(self.temporary.name)
        self.source = self.root / "source/HelperRuntime"
        self.destination = self.root / "app/Contents/Resources/HelperRuntime"
        (self.source / "bin").mkdir(parents=True)
        (self.source / "api").mkdir()
        (self.source / "bin/node").write_bytes(b"official-node")
        (self.source / "bin/node").chmod(0o755)
        (self.source / "bin/node 2").write_bytes(b"sync-conflict-node")
        for name in stage_helper_runtime.API_FILES:
            (self.source / "api" / name).write_text(f"{name}\n", encoding="utf-8")
        for name in stage_helper_runtime.API_DIRECTORIES:
            (self.source / "api" / name).mkdir()
        (self.source / "api/module/route.js").write_text("canonical", encoding="utf-8")
        (self.source / "api/module/route 2.js").write_text("conflict", encoding="utf-8")
        (self.source / "api/util/.DS_Store").write_bytes(b"metadata")
        package = self.source / "api/node_modules/example"
        package.mkdir()
        (package / "index.js").write_text("canonical", encoding="utf-8")
        (package / "index 2.js").write_text("conflict", encoding="utf-8")
        (package / "index.d.ts").write_text("canonical", encoding="utf-8")
        (package / "index.d 2.ts").write_text("conflict", encoding="utf-8")
        (package / "README.md").write_text("package docs", encoding="utf-8")
        (self.source / "api/test").mkdir()
        (self.source / "api/test/not-production.js").write_text("test", encoding="utf-8")
        (self.source / "api/README 2.md").write_text("user copy", encoding="utf-8")

    def tearDown(self):
        self.temporary.cleanup()

    def test_allowlist_filters_conflicts_without_touching_source(self):
        manifest, skipped = stage_helper_runtime.stage_runtime(self.source, self.destination)
        self.assertGreater(manifest[0], 0)
        self.assertGreaterEqual(len(skipped), 4)
        self.assertEqual((self.destination / "bin/node").read_bytes(), b"official-node")
        self.assertEqual(list((self.destination / "bin").iterdir()), [self.destination / "bin/node"])
        self.assertTrue((self.destination / "api/module/route.js").is_file())
        self.assertTrue((self.destination / "api/node_modules/example/README.md").is_file())
        self.assertFalse((self.destination / "api/test").exists())
        self.assertFalse(list(self.destination.rglob("* 2*")))
        self.assertFalse(list(self.destination.rglob(".DS_Store")))
        self.assertEqual((self.source / "bin/node 2").read_bytes(), b"sync-conflict-node")
        self.assertEqual((self.source / "api/README 2.md").read_text(encoding="utf-8"), "user copy")
        self.assertTrue((self.source / "api/module/route 2.js").is_file())
        stage_helper_runtime.validate_runtime(self.destination)

    def test_restaging_replaces_stale_payload_atomically(self):
        stage_helper_runtime.stage_runtime(self.source, self.destination)
        stale = self.destination / "api/node_modules/stale.js"
        stale.write_text("stale", encoding="utf-8")
        stage_helper_runtime.stage_runtime(self.source, self.destination)
        self.assertFalse(stale.exists())
        self.assertFalse(list(self.destination.parent.glob(".HelperRuntime-stage-*")))
        self.assertFalse(list(self.destination.parent.glob(".HelperRuntime.old-*")))


class SyntheticCodesignTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="cleartone-sign-test-")
        self.root = Path(self.temporary.name)
        self.app = self.root / "ClearToneiOS.app"
        self.widget = self.app / "PlugIns/ClearToneWidget.appex"
        self.widget.mkdir(parents=True)
        self.fixtures = self.root / "fixtures"
        self.fixtures.mkdir()
        self.log = self.root / "codesign-calls.log"
        self.fake_codesign = self.root / "fake-codesign.py"
        self.fake_codesign.write_text(
            """#!/usr/bin/env python3
import os
from pathlib import Path
import sys
fixtures = Path(os.environ['CT_TEST_FIXTURES'])
target = Path(sys.argv[-1])
component = 'widget' if target.suffix == '.appex' else 'app'
with Path(os.environ['CT_TEST_LOG']).open('a', encoding='utf-8') as log:
    log.write(str(target) + '\\n')
mode = (fixtures / (component + '.mode')).read_text(encoding='utf-8').strip()
if mode == 'unsigned':
    sys.stderr.write(str(target) + ': code object is not signed at all\\n')
    sys.exit(1)
if mode == 'error':
    sys.stderr.write('synthetic codesign failure\\n')
    sys.exit(1)
payload = fixtures / (component + '.plist')
if payload.exists():
    sys.stdout.buffer.write(payload.read_bytes())
""",
            encoding="utf-8",
        )
        self.fake_codesign.chmod(0o755)
        self.set_component("app", {"application-identifier": "TEAM.com.cleartone.ios"})
        self.set_component("widget", {"team-identifier": "TEAM"})

    def tearDown(self):
        self.temporary.cleanup()

    def set_component(self, component, entitlements=None, mode="ok", raw=None, binary=False):
        (self.fixtures / f"{component}.mode").write_text(mode, encoding="utf-8")
        payload = self.fixtures / f"{component}.plist"
        if raw is not None:
            payload.write_bytes(raw)
        elif entitlements is not None:
            payload.write_bytes(
                plistlib.dumps(
                    entitlements,
                    fmt=plistlib.FMT_BINARY if binary else plistlib.FMT_XML,
                )
            )
        elif payload.exists():
            payload.unlink()

    def run_checker(self, require_signed=False):
        environment = os.environ.copy()
        environment.update(
            CT_CODESIGN=str(self.fake_codesign),
            CT_TEST_FIXTURES=str(self.fixtures),
            CT_TEST_LOG=str(self.log),
        )
        command = [
            sys.executable,
            str(ROOT / "scripts/check_ios_entitlements.py"),
            str(self.app),
        ]
        if require_signed:
            command.append("--require-signed")
        return subprocess.run(command, env=environment, capture_output=True, text=True)

    def calls(self):
        return self.log.read_text(encoding="utf-8").splitlines()

    def test_main_and_widget_xml_and_binary_plists_are_checked_separately(self):
        self.set_component("widget", {"team-identifier": "TEAM"}, binary=True)
        result = self.run_checker()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.calls()), 2)
        self.assertTrue(self.calls()[0].endswith("ClearToneiOS.app"))
        self.assertTrue(self.calls()[1].endswith("PlugIns/ClearToneWidget.appex"))
        self.assertIn("2 个有签名，0 个未签名", result.stdout)

    def test_empty_widget_entitlement_is_distinct_and_allowed(self):
        for raw in (b"", plistlib.dumps({})):
            with self.subTest(raw=raw):
                self.log.write_text("", encoding="utf-8")
                self.set_component("widget", raw=raw)
                result = self.run_checker()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("[空 entitlement] App Extension", result.stdout)
                self.assertNotIn("不可解析", result.stderr)
                self.assertNotIn("[未签名] App Extension", result.stdout)

    def test_unsigned_components_are_skipped_unless_signature_is_required(self):
        self.set_component("app", mode="unsigned")
        self.set_component("widget", mode="unsigned")
        result = self.run_checker()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.count("[未签名]"), 2)
        self.assertIn("0 个有签名，2 个未签名", result.stdout)
        required = self.run_checker(require_signed=True)
        self.assertNotEqual(required.returncode, 0)
        self.assertIn("此构建要求每个组件都有签名", required.stderr)

    def test_malformed_widget_plist_is_an_error_not_empty_entitlement(self):
        self.set_component("widget", raw=b"<plist><dict>")
        result = self.run_checker()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ClearToneWidget.appex", result.stderr)
        self.assertIn("不可解析为 plist", result.stderr)
        self.assertNotIn("[空 entitlement] App Extension", result.stdout)
        self.assertEqual(len(self.calls()), 2, "主 App 与 Widget 都应实际调用 codesign")

    def test_non_dictionary_widget_plist_is_rejected(self):
        self.set_component("widget", raw=plistlib.dumps(["not", "a", "dictionary"]))
        result = self.run_checker()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("顶层必须是字典", result.stderr)

    def test_paid_widget_capability_is_rejected(self):
        self.set_component(
            "widget",
            {
                "application-identifier": "TEAM.com.cleartone.ios.widget",
                "com.apple.developer.icloud-container-identifiers": ["iCloud.example"],
            },
        )
        result = self.run_checker()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("com.apple.developer.icloud-container-identifiers", result.stderr)
        self.assertIn("Personal Team", result.stderr)

    def test_other_codesign_failure_is_not_misreported_as_unsigned(self):
        self.set_component("widget", mode="error")
        result = self.run_checker()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("codesign 无法检查", result.stderr)
        self.assertIn("synthetic codesign failure", result.stderr)
        self.assertNotIn("[未签名] App Extension", result.stdout)


if __name__ == "__main__":
    unittest.main()
