#!/usr/bin/env python3
"""macOS 回归测试：仅操作临时文件和测试进程，不改变真实窗口或显示器亮度。"""
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]


class MacOSTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory(prefix="capslock-pro-tests-")
        cls.directory = Path(cls.scratch.name)
        build = cls.directory / "standalone"
        subprocess.run(["make", f"BUILD_DIR={build}", "SWIFTFLAGS=-O -warnings-as-errors"],
                       cwd=ROOT, check=True)
        cls.binary = build / "capslock-pro"

        def compile_tests(name):
            sources = sorted((ROOT / "src" / name).rglob("*.swift"))
            sources += sorted((ROOT / "src" / "shared").rglob("*.swift"))
            output = cls.directory / name
            subprocess.run(["swiftc", "-warnings-as-errors", *sources, f"tests/{name}/main.swift",
                            "-o", output], cwd=ROOT, check=True)
            return output

        cls.keyboard = compile_tests("keyboard")
        cls.harness = compile_tests("window")
        cls.brightness_harness = compile_tests("brightness")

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

    def test_window_command_parsing(self):
        result = self.run_command([self.harness, "window-commands"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_window_handoff_rejects_focus_change(self):
        result = self.run_command([self.harness, "window-handoff"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_window_shortcuts_reject_overlap_and_stale_targets(self):
        result = self.run_command([self.harness, "window-shortcuts"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_picker_agent_reuses_port_and_drops_overlapping_requests(self):
        result = self.run_command([self.harness, "picker-agent"])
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

    def test_tiling_waits_for_delayed_resize_before_saving(self):
        result = self.run_command([self.harness, "tiling-delayed-size"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_resize_toggles_despite_minimum_window_size(self):
        result = self.run_command([self.harness, "resize-toggle"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_tiling_discards_closed_windows_but_keeps_other_spaces(self):
        result = self.run_command([self.harness, "tiling-closed-windows"])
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

    def test_keyboard(self):
        result = self.run_command([self.keyboard, "core"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_newline_ignores_shift_and_other_held_modifiers(self):
        result = self.run_command([self.keyboard, "newline-modifiers"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_mapping_detects_new_conflicts_without_removing_third_party_entries(self):
        result = self.run_command([self.keyboard, "mapping-conflicts"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_single_executable(self):
        self.assertEqual(list(self.binary.parent.iterdir()), [self.binary])
        for command in ([], ["window"], ["brightness"]):
            result = self.run_command([self.binary, *command, "--help"], cwd=self.binary.parent)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(" ".join(["capslock-pro", *command]), result.stdout)

    def test_window_arguments(self):
        for args, expected in [(["--help"], 0), (["--background", "--help"], 0),
                               (["invalid"], 2), (["--background", "invalid"], 2), (["next", "extra"], 2),
                               (["--display", "0", "tile"], 2), (["--display", "1", "next"], 2),
                               (["--display", "0", "tile-select"], 2), (["tile-select", "extra"], 2)]:
            result = self.run_command([self.binary, "window", *args])
            self.assertEqual(result.returncode, expected, result.stderr)

    def test_brightness_protocol_and_arguments(self):
        result = self.run_command([self.brightness_harness, "protocol"])
        self.assertEqual(result.returncode, 0, result.stderr)
        for args, expected in [(["--help"], 0), (["--background", "--help"], 0),
                               ([], 2), (["invalid"], 2), (["--watch"], 2), (["get", "invalid"], 2),
                               (["get", "-1"], 2), (["list", "3"], 2), (["up", "3", "extra"], 2)]:
            result = self.run_command([self.binary, "brightness", *args])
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

    def test_brightness_rechecks_external_changes_before_writing(self):
        result = self.run_command([self.brightness_harness, "external-change", self.directory / "external-change"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_brightness_key_at_settle_deadline_defers_write(self):
        result = self.run_command([self.brightness_harness, "settle-race", self.directory / "settle-race"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_brightness_recovers_from_missing_or_invalid_cache(self):
        result = self.run_command([self.brightness_harness, "cache-recovery", self.directory / "cache-recovery"])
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
