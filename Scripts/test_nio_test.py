"""Keep cold compilation separate from the bounded TLS test run."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("nio_harness", ROOT / "Scripts/test-nio.py")
HARNESS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(HARNESS)


class HarnessBuildTests(unittest.TestCase):
    def run_harness(self, args=None, failure=None, output="Executed 39 tests, with 0 failures"):
        args = args or SimpleNamespace(all=False, coverage=False, sanitize_thread=False)
        temporary = ROOT / ".tmp"
        temporary.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="nio-harness-test-", dir=temporary) as directory:
            target = Path(directory)
            target.resolve().relative_to((ROOT / ".tmp").resolve())
            commands = []

            def run(command, **options):
                commands.append((command, options))
                if command[1] == failure:
                    raise subprocess.CalledProcessError(1, command)
                options["stdout"].write(output if command[1] == "test" else "Build complete")
                return SimpleNamespace(returncode=0)

            with patch.object(HARNESS.subprocess, "run", side_effect=run):
                result = HARNESS.run_tests(ROOT, target, {}, args)
            return result, commands

    def test_build_precedes_skip_build_test_without_extending_test_deadline(self):
        count, commands = self.run_harness()
        self.assertEqual(count, 39)
        self.assertEqual([command[1] for command, _ in commands], ["build", "test"])
        self.assertIn("--build-tests", commands[0][0])
        self.assertIn("--skip-build", commands[1][0])
        self.assertEqual(commands[0][1]["timeout"], 600)
        self.assertEqual(commands[1][1]["timeout"], 180)

    def test_instrumentation_matches_build_and_test(self):
        args = SimpleNamespace(all=True, coverage=True, sanitize_thread=True)
        fixture_pass = "\n".join(f"Test Case '-[LuxoClientTests.{name}]' passed" for name in HARNESS.FULL_FIXTURE_TESTS)
        count, commands = self.run_harness(args, output="Executed 39 tests, with 0 failures\n" + fixture_pass)
        self.assertEqual(count, 39)
        for command, options in commands:
            self.assertIn("--enable-code-coverage", command)
            self.assertIn("--sanitize", command)
            self.assertIn("thread", command)
            self.assertNotIn("--filter", command)
            self.assertEqual(options["timeout"], 600)

    def test_build_failure_never_starts_tests(self):
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_harness(failure="build")

    def test_diagnostics_keep_early_xctest_failures_and_the_log_tail(self):
        failure = "Tests/Drain.swift:32: error: -[ClientTests testDrain] : expected response"
        case = "Test Case '-[ClientTests testDrain]' failed (0.003 seconds)."
        passing = "Test Case '-[ClientTests testAnother]' passed (0.003 seconds)."
        noise = "noise\n" * 2000
        tail = "Executed 702 tests, with 1 failure"
        text = "\n".join([passing, failure, case, noise, tail])
        report = HARNESS.failure_excerpt(text)
        self.assertIn(failure, report)
        self.assertIn(case, report)
        self.assertNotIn(passing, report)
        self.assertTrue(report.endswith(tail))
        self.assertEqual(HARNESS.failure_excerpt(failure), failure)
        self.assertEqual(HARNESS.failure_excerpt(noise), noise[-8000:])

    def test_diagnostics_bound_failure_count_and_line_size(self):
        failures = [f"A.swift:{i}: error: " + "x" * 2000 for i in range(100)]
        report = HARNESS.failure_excerpt("\n".join(failures) + "\n" + "y" * 9000)
        self.assertIn("A.swift:0:", report)
        self.assertNotIn("A.swift:20:", report)
        self.assertLessEqual(len(report), 8000 + 20 * 601)

    def test_test_failure_still_propagates(self):
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_harness(failure="test")

    def test_incomplete_or_skipped_results_are_rejected(self):
        for output in ["", "Executed 35 tests, with 0 failures", "Executed 39 tests, with 0 failures; skipped 1"]:
            with self.subTest(output=output), self.assertRaises(RuntimeError):
                self.run_harness(output=output)

    def test_swift_build_sums_bundles_and_ignores_empty_filtered_suites(self):
        def bundle(name, count):
            return (f"Test Suite '{name}.xctest' passed at 12:00.\n"
                    f"\t Executed {count} tests, with 0 failures (0 unexpected)\n"
                    f"Test Suite 'All tests' passed at 12:00.\n"
                    f"\t Executed {count} tests, with 0 failures (0 unexpected)\n")

        live = "\n".join(f"Test Case '-[LuxoClientTests.{name}]' passed" for name in HARNESS.FULL_FIXTURE_TESTS)
        nio = bundle("LuxoNIOTests", 39)
        client = bundle("LuxoClientTests", 620)
        compiler = bundle("LuxoCompilerTests", 62)
        self.assertEqual(HARNESS.test_count(nio + bundle("LuxoClientTests", 0), False), 39)
        self.assertEqual(HARNESS.test_count(nio + compiler + client + live, True), 721)
        self.assertEqual(HARNESS.test_count(bundle("LuxoClientPackageTests", 721) + live, True), 721)
        for incomplete in [client + nio, client + compiler, compiler + nio, client + compiler + nio + nio]:
            with self.assertRaises(RuntimeError):
                HARNESS.test_count(incomplete + live, True)

    def test_host_sdk_is_shared_with_the_nested_compilers(self):
        with patch.object(HARNESS.sys, "platform", "darwin"), patch.object(
                HARNESS.subprocess, "check_output", return_value="/Selected Xcode/MacOSX.sdk\n") as sdk:
            environment = HARNESS.host_environment({"PATH": "/usr/bin"})
            sdk.assert_called_once_with(
                ["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30, env={"PATH": "/usr/bin"})
            self.assertEqual(environment["SDKROOT"], "/Selected Xcode/MacOSX.sdk")
            self.assertEqual(environment["PATH"], "/usr/bin")
        with patch.object(HARNESS.sys, "platform", "linux"):
            self.assertEqual(HARNESS.host_environment({"PATH": "/usr/bin"}), {"PATH": "/usr/bin"})

    def test_full_suite_rejects_missing_live_case_even_with_zero_skips(self):
        named = sorted(HARNESS.FULL_FIXTURE_TESTS)
        passed = "\n".join(f"Test Case '-[LuxoClientTests.{name}]' passed" for name in named[:-1])
        with self.assertRaisesRegex(RuntimeError, "Missing live suite results"):
            HARNESS.test_count("Executed 638 tests, with 0 failures\n" + passed, True)


if __name__ == "__main__":
    unittest.main()
