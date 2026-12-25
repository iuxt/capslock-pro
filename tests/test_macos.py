#!/usr/bin/env python3
"""macOS 回归测试：仅操作临时文件和测试进程，不改变真实窗口或 Karabiner 配置。"""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


class MacOSTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory(prefix="capslock-pro-tests-")
        cls.directory = Path(cls.scratch.name)
        cls.binary = cls.directory / "move-window-display"
        source = ROOT / "macOS/src/move-window-display.swift"
        subprocess.run(["swiftc", "-O", "-warnings-as-errors", str(source), "-o", str(cls.binary)], check=True)
        helpers = cls.directory / "helpers.swift"
        helpers.write_text(source.read_text().split("// MARK: - Arguments")[0]
                           + (ROOT / "macOS/tests/helpers.swift").read_text())
        cls.harness = cls.directory / "helpers"
        subprocess.run(["swiftc", "-warnings-as-errors", str(helpers), "-o", str(cls.harness)], check=True)

        brightness_source = ROOT / "macOS/src/display-brightness.swift"
        cls.brightness = cls.directory / "display-brightness"
        subprocess.run(["swiftc", "-O", "-warnings-as-errors", str(brightness_source),
                        "-o", str(cls.brightness)], check=True)
        brightness_helpers = cls.directory / "brightness-helpers.swift"
        brightness_helpers.write_text(brightness_source.read_text().split("// MARK: - Arguments")[0]
                                      + (ROOT / "macOS/tests/brightness-helpers.swift").read_text())
        cls.brightness_harness = cls.directory / "brightness-helpers"
        subprocess.run(["swiftc", "-warnings-as-errors", str(brightness_helpers),
                        "-o", str(cls.brightness_harness)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.scratch.cleanup()

    def run_command(self, args, **kwargs):
        return subprocess.run(args, text=True, capture_output=True, timeout=30, **kwargs)

    def wait_for(self, path):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if path.exists() and path.stat().st_size:
                return path.read_text()
            time.sleep(0.02)
        self.fail(f"Timed out waiting for {path}")

    def test_window_handoff_rejects_focus_change(self):
        result = self.run_command([self.harness, "window-handoff"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_fullscreen_rollback_uses_windowed_size(self):
        result = self.run_command([self.harness, "fullscreen-rollback"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_geometry(self):
        result = self.run_command([self.harness, "geometry"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_tiling_layout_and_restore_snapshot(self):
        result = self.run_command([self.harness, "tiling"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_tiling_selection_order_limit_and_repeated_selection(self):
        result = self.run_command([self.harness, "tiling-selection"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_tiling_preserves_other_spaces_and_restores_after_work_area_changes(self):
        with tempfile.TemporaryDirectory(dir=self.directory) as directory:
            result = self.run_command([self.harness, "tiling-restore", Path(directory) / "tiles.json"])
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_tiling_uses_pointer_display_without_visible_focus(self):
        result = self.run_command([self.harness, "tiling-display"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_tiling_reflows_when_a_window_rejects_its_slot(self):
        result = self.run_command([self.harness, "tiling-fallback"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_tiling_fits_four_windows_with_different_minimum_sizes(self):
        result = self.run_command([self.harness, "tiling-adaptive"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_tiling_detects_windows_that_cover_tiles(self):
        result = self.run_command([self.harness, "tiling-obstruction"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_arguments_and_shell_syntax(self):
        for args, expected in [(["--help"], 0), (["--background", "--help"], 0),
                               (["invalid"], 2), (["--background", "invalid"], 2), (["next", "extra"], 2),
                               (["--display", "0", "tile"], 2), (["--display", "1", "next"], 2),
                               (["--display", "0", "tile-select"], 2), (["tile-select", "extra"], 2)]:
            result = self.run_command([self.binary, *args])
            self.assertEqual(result.returncode, expected, result.stderr)
        self.assertEqual(self.run_command(["bash", "-n", ROOT / "macOS/update.sh"]).returncode, 0)

    def test_importable_rules_use_background(self):
        rules = json.loads((ROOT / "macOS/Karabiner-Elements.json").read_text())
        commands = [event["shell_command"] for rule in rules["rules"]
                    for manipulator in rule["manipulators"] for event in manipulator.get("to", [])
                    if "move-window-display" in event.get("shell_command", "")]
        self.assertEqual(len(commands), 9)
        self.assertTrue(all('" --background ' in command for command in commands))
        tiling, picker = [m for rule in rules["rules"] for m in rule["manipulators"] if m["from"]["key_code"] == "g"]
        self.assertIn({"name": "caps_lock pressed", "type": "variable_if", "value": 1}, tiling["conditions"])
        self.assertEqual(tiling["to"][0]["set_variable"], {"name": "capslock_pro.toggle_armed", "value": 0})
        self.assertTrue(tiling["to"][-1]["shell_command"].endswith('" --background tile'))
        self.assertEqual(picker["from"]["modifiers"], {"mandatory": ["command"], "optional": ["caps_lock"]})
        self.assertNotIn("conditions", picker)
        self.assertTrue(picker["to"][-1]["shell_command"].endswith('" --background tile-select'))

    def test_custom_install_and_migration(self):
        with tempfile.TemporaryDirectory(dir=self.directory) as directory:
            directory = Path(directory)
            # 同时覆盖相对路径、空格、单引号和 shell 展开字符。
            bin_dir = directory / "bin ' \" $(touch INJECTED) `touch INJECTED`"
            bin_dir.mkdir()
            binary = bin_dir / "move-window-display"
            shutil.copy2(self.binary, binary)
            shutil.copy2(self.brightness, bin_dir / "display-brightness")
            config_path = directory / "karabiner.json"
            source = json.loads((ROOT / "macOS/Karabiner-Elements.json").read_text())
            old_rules = json.loads(json.dumps(source["rules"]))
            old_rules[0]["description"] = "CAPSLOCK + hjkl to arrow keys (Post CAPSLOCK if press CAPSLOCK alone)"
            for rule in old_rules:
                if any("display-brightness" in event.get("shell_command", "")
                       for m in rule["manipulators"] for event in m.get("to", [])):
                    rule["description"] = "CAPSLOCK + [ / ] to decrease / increase external display hardware brightness"
                    for m in rule["manipulators"]:
                        m["from"]["key_code"] = {"f1": "open_bracket", "f2": "close_bracket"}[m["from"]["key_code"]]
            custom = {"description": "Unrelated", "manipulators": []}
            config = {"profiles": [
                {"selected": True, "complex_modifications": {"rules": [custom] + old_rules}},
                {"selected": False, "complex_modifications": {"rules": [custom]}}
            ]}
            config_path.write_text(json.dumps(config))
            config_path.chmod(0o600)
            # Inspect launchctl calls without registering a service or touching real monitors.
            shim_dir = directory / "shims"
            shim_dir.mkdir()
            launchctl = shim_dir / "launchctl"
            launchctl.write_text(
                '#!/bin/sh\nprintf "%s\\n" "$@" >> "$CAPSLOCK_TEST_LAUNCHCTL"\n'
                'case "$1" in\n'
                '  print) test -f "$HOME/service-loaded" ;;\n'
                '  bootout) rm "$HOME/service-loaded" ;;\n'
                '  *) exit 1 ;;\nesac\n')
            launchctl.chmod(0o755)
            (directory / "service-loaded").touch()
            label = "local.capslock-pro.brightness-restore"
            agent_path = directory / "Launch Agents" / (label + ".plist")
            agent_path.parent.mkdir()
            agent_path.touch()
            prefs = directory / "Library/Application Support/CapsLock-Pro/Brightness"
            prefs.mkdir(parents=True)
            saved = prefs / "01234567-89AB-CDEF-0123-456789ABCDEF.json"
            saved.touch()
            unrelated = prefs / "user.json"
            unrelated.touch()
            cache = directory / "Library/Caches/CapsLock-Pro"
            cache.mkdir(parents=True)
            (cache / "brightness-watcher.lock").touch()
            (cache / "brightness-toast-42.json").touch()
            env = dict(os.environ, HOME=str(directory), CAPSLOCK_PRO_BIN_DIR=bin_dir.name,
                       CAPSLOCK_PRO_KARABINER_CONFIG=str(config_path),
                       CAPSLOCK_PRO_KARABINER_ASSETS_DIR=str(directory / "assets"),
                       CAPSLOCK_PRO_LAUNCH_AGENTS_DIR=str(directory / "Launch Agents"),
                       CAPSLOCK_TEST_LAUNCHCTL=str(directory / "launchctl-calls"),
                       PATH=str(shim_dir) + os.pathsep + os.environ["PATH"])
            for iteration in range(2):
                result = self.run_command([ROOT / "macOS/update.sh"], env=env, cwd=directory)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                if iteration == 0:
                    backup = Path(str(config_path) + ".capslock-pro.backup")
                    self.assertEqual(json.loads(backup.read_text()), config)
                else:
                    self.assertIn("配置已经是最新版本", result.stdout)
            updated = json.loads(config_path.read_text())
            installed = json.loads((directory / "assets/capslock-pro.json").read_text())
            self.assertEqual(updated["profiles"][0]["complex_modifications"]["rules"], [custom] + installed["rules"])
            self.assertEqual(updated["profiles"][1], config["profiles"][1])
            self.assertEqual(config_path.stat().st_mode & 0o777, 0o600)
            self.assertFalse(agent_path.exists())
            self.assertFalse(saved.exists())
            self.assertTrue(unrelated.is_file())
            self.assertFalse((cache / "brightness-watcher.lock").exists())
            self.assertTrue((cache / "brightness-toast-42.json").is_file())
            service = f"gui/{os.getuid()}/{label}"
            calls = (directory / "launchctl-calls").read_text().splitlines()
            self.assertEqual(calls, ["print", service, "bootout", service, "print", service])
            # 执行实际生成的 shell 文本，以确认路径转义和参数传递。
            binary.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$CAPSLOCK_TEST_ARGS"\n')
            marker = directory / "arguments"
            env["CAPSLOCK_TEST_ARGS"] = str(marker)
            command = installed["rules"][-1]["manipulators"][0]["to"][-1]["shell_command"]
            result = self.run_command(["/bin/sh", "-c", command], env=env, cwd=directory)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(marker.read_text().splitlines(), ["--background", "next"])
            self.assertFalse((directory / "INJECTED").exists())

            brightness_binary = bin_dir / "display-brightness"
            brightness_binary.write_text(binary.read_text())
            for key, direction in [("f1", "down"), ("f2", "up")]:
                manipulator = next(m for rule in installed["rules"] for m in rule["manipulators"]
                                   if m["from"]["key_code"] == key)
                self.assertIn({"name": "caps_lock pressed", "type": "variable_if", "value": 1},
                              manipulator["conditions"])
                self.assertEqual(manipulator["to"][0]["set_variable"],
                                 {"name": "capslock_pro.toggle_armed", "value": 0})
                result = self.run_command(["/bin/sh", "-c", manipulator["to"][-1]["shell_command"]],
                                          env=env, cwd=directory)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(marker.read_text().splitlines(), ["--background", direction])
                self.assertFalse((directory / "INJECTED").exists())

    def test_commented_profiles_keep_custom_rules_priority_assets_and_backup(self):
        with tempfile.TemporaryDirectory(dir=self.directory) as directory:
            d = Path(directory)
            source = ROOT / "macOS/Karabiner-Elements.json"
            rules = json.loads(source.read_text())["rules"]
            config = d / "karabiner.json"
            assets = d / "assets"
            assets.mkdir()
            foreign = b'{"title":"Custom shortcuts","rules":[]}\n'
            (assets / "capslock-pro.json").write_bytes(foreign)
            custom = '{"description":"URL https://example.org/*keep*/","manipulators":[]}'
            old = json.dumps(dict(rules[4], manipulators=[], enabled=False))
            active = ('{"name":"Active","complex_modifications":{"rules":['
                      + json.dumps(rules[0]) + ', /* priority */ ' + custom + ', ' + old + ']}}')
            inactive = '{"name":"Other", /* not selected */ "complex_modifications":{}}'
            for profiles in ([active], [active, inactive]):
                original = '// file comment\n{"profiles":[' + ','.join(profiles) + ']}'
                config.write_text(original)
                for iteration in range(2):
                    result = self.run_command(["/usr/bin/python3", ROOT / "macOS/sync_rules.py", source,
                                               assets, config, d])
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual((assets / "capslock-pro.json").read_bytes(), foreign)
                    self.assertEqual(Path(str(config) + ".capslock-pro.backup").read_text(), original)
                    output = config.read_text()
                    self.assertIn("// file comment", output)
                    self.assertIn("/* priority */ " + custom, output)
                    if len(profiles) == 2:
                        self.assertIn(inactive, output)
                    self.assertLess(output.index(custom), output.index(rules[4]["description"]))
                    parsed = json.loads(output.replace("// file comment", "").replace("/* priority */", "")
                                        .replace("/* not selected */", ""))
                    actual = parsed["profiles"][0]["complex_modifications"]["rules"]
                    self.assertFalse(actual[2]["enabled"])
                    self.assertEqual(len(actual), len(rules) + 1)
                    if iteration:
                        self.assertIn("配置已经是最新版本", result.stdout)
                        self.assertEqual(output, first)
                    first = output
            self.assertEqual(sorted(p.name for p in assets.iterdir()), ["capslock-pro-2.json", "capslock-pro.json"])

    def test_brightness_protocol_and_arguments(self):
        result = self.run_command([self.brightness_harness, "protocol"])
        self.assertEqual(result.returncode, 0, result.stderr)
        for args, expected in [(["--help"], 0), (["--background", "--help"], 0),
                               ([], 2), (["invalid"], 2), (["--watch"], 2), (["get", "invalid"], 2),
                               (["get", "-1"], 2), (["list", "3"], 2), (["up", "3", "extra"], 2)]:
            result = self.run_command([self.brightness, *args])
            self.assertEqual(result.returncode, expected, result.stderr)

    def test_toast_activity_during_pending_brightness(self):
        result = self.run_command([self.brightness_harness, "toast-activity", self.directory / "toast-cache"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_viewer_exits_when_toast_is_no_longer_visible(self):
        result = subprocess.run([self.brightness_harness, "expired-toast", self.directory / "expired-toast"],
                                text=True, capture_output=True, timeout=5)
        if result.returncode == 77:
            self.skipTest("No display in this session")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_brightness_preview_and_debounce(self):
        result = self.run_command([self.brightness_harness, "debounce", self.directory / "debounce-cache"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_abandoned_brightness_request_is_not_replayed(self):
        result = self.run_command([self.brightness_harness, "abandoned", self.directory / "abandoned-cache"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_brightness_coalesces_across_processes(self):
        cache = self.directory / "concurrent-brightness"
        cache.mkdir()
        producers = [subprocess.Popen([self.brightness_harness, "enqueue", cache]) for _ in range(8)]
        try:
            for producer in producers:
                self.assertEqual(producer.wait(timeout=5), 0)
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                toast_path = cache / "brightness-toast-42.json"
                if toast_path.exists() and not json.loads(toast_path.read_text())["pending"]:
                    break
                time.sleep(0.02)
            self.assertEqual((cache / "writes").read_text().splitlines(), ["90"])
            toast = json.loads((cache / "brightness-toast-42.json").read_text())
            self.assertEqual(toast["percentage"], 90)
            self.assertFalse(toast["pending"])
        finally:
            for producer in producers:
                if producer.poll() is None:
                    producer.kill()
                    producer.wait(timeout=5)

    def test_brightness_serializes_updates(self):
        counter = self.directory / "counter"
        counter.write_text("0")
        workers = [subprocess.Popen([self.brightness_harness, "increment", counter]) for _ in range(8)]
        try:
            for worker in workers:
                self.assertEqual(worker.wait(timeout=10), 0)
            self.assertEqual(counter.read_text(), "8")
        finally:
            for worker in workers:
                if worker.poll() is None:
                    worker.kill()
                    worker.wait(timeout=5)
        result = self.run_command([self.brightness_harness, "timeout", self.directory / "busy.lock"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_lock_excludes_overlap_and_recovers_after_crash(self):
        lock = self.directory / "operation.lock"
        first = subprocess.Popen([self.harness, "lock", lock, "hold"], stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(first.stdout.readline().strip(), "acquired")
            second = self.run_command([self.harness, "lock", lock])
            self.assertEqual(second.stdout.strip(), "busy")
        finally:
            first.kill()
            first.wait(timeout=5)
            first.stdout.close()
        self.assertEqual(self.run_command([self.harness, "lock", lock]).stdout.strip(), "acquired")

    def test_background_survives_launcher_group_termination(self):
        with tempfile.TemporaryDirectory(dir=self.directory) as directory:
            directory = Path(directory)
            worker = directory / "worker.sh"
            ready = directory / "ready"
            done = directory / "done"
            worker.write_text('cd "$(dirname "$0")"\necho "$$" > ready\nsleep 0.5\necho completed > done\necho logged\n')
            log = directory / "window.log"
            launcher = subprocess.Popen([self.harness, "spawn", worker, log], start_new_session=True)
            try:
                worker_pid = int(self.wait_for(ready).strip())
                self.assertEqual(os.getpgid(worker_pid), worker_pid)
                self.assertNotEqual(os.getpgid(worker_pid), launcher.pid)
                os.killpg(launcher.pid, signal.SIGTERM)
                launcher.wait(timeout=5)
                self.assertEqual(self.wait_for(done).strip(), "completed")
                self.assertEqual(self.wait_for(log).strip(), "logged")
            finally:
                if launcher.poll() is None:
                    os.killpg(launcher.pid, signal.SIGKILL)
                    launcher.wait(timeout=5)


if __name__ == "__main__":
    unittest.main(verbosity=2)
