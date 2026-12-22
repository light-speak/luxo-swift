"""Validate the production Swift SDK against disposable Go TLS endpoints."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from live_fixtures import core_revision, full_test_environment, managed_peer, ready_line


def source_hashes(root):
    files = [root / "Package.swift", root / "Package.resolved", Path(__file__).resolve(), root / "Scripts/live_fixtures.py",
             *sorted((root / "Sources").rglob("*.swift")),
             *sorted((root / "Tests").rglob("*.swift")),
             *sorted((root / "Tests/Fixtures/NIO").glob("*.go")),
             root / "Tests/Fixtures/WSRenewal/main.go"]
    files = [path for path in files if not any(part in {".tmp", ".build", ".git"}
                                             for part in path.relative_to(root).parts)]
    return {str(path.relative_to(root)): hashlib.sha256(path.read_bytes()).hexdigest() for path in files}


def build_fixture(root, output, credentials):
    fixture = root / "Tests/Fixtures/NIO"
    with (output / "build.log").open("w") as log:
        for name, executable in [("certificate.go", "tlscert"), ("server.go", "server")]:
            subprocess.run(["go", "build", "-o", str(output / executable), str(fixture / name)],
                           cwd=root, check=True, timeout=120, stdout=log, stderr=log)
            subprocess.run(["go", "vet", str(fixture / name)], cwd=root, check=True,
                           timeout=120, stdout=log, stderr=log)
    wrong = credentials / "wrong"
    wrong.mkdir()
    for directory in [credentials, wrong]:
        subprocess.run([str(output / "tlscert"), str(directory)], check=True, timeout=10)


def fixture_environment(server, credentials):
    endpoints = json.loads(ready_line(server.stdout))
    return dict(os.environ, LUXO_NIO_TEST_H2=endpoints["h2"], LUXO_NIO_TEST_H1=endpoints["h1"],
                LUXO_NIO_TEST_CERT=str(credentials / "server.crt"),
                LUXO_NIO_TEST_WRONG_CERT=str(credentials / "wrong/server.crt"))


FULL_FIXTURE_TESTS = {
    "CodegenTests testRealIntrospectionRejectsRedirect",
    "HTTPResponseCollectorTests testBusinessRedirectsDoNotReplayCredentialsOrBody",
    "WebSocketDecodeTests testLiveGoPeerCallsKeepNativeDepthBudgetsAndRecover",
    "WebSocketDecodeTests testLiveGoPeerStreamDepthFailureOnlyRetiresItsSubscription",
    "WebSocketTerminalTests testLiveGoServiceRestartClose",
    "WebSocketRecoveryTests testLiveGoResubscriptionReadsAppliedCursor",
    "WebSocketDrainTests testLiveGoDrainsBeforeOpeningReplacementSocket",
    "WebSocketRenewalTests testLiveGoExpiryRefreshAndReconnect",
    "WebSocketRenewalTests testLiveGoGatewayStreamExpiryNeverReplaysSubscriptions",
}


def host_environment(environment):
    if sys.platform != "darwin":
        return environment
    # A skip-build invocation can inherit the separate Command Line Tools SDK.
    # Match nested swiftc calls to the SDK selected by Xcode for the host build.
    sdk = subprocess.check_output(
        ["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30, env=environment).strip()
    return dict(environment, SDKROOT=sdk)


def run_tests(root, output, environment, args):
    options = ["--disable-sandbox", "--package-path", str(root),
               "--scratch-path", str(root / ".build"), "--disable-automatic-resolution",
               "-j", "2", "-Xswiftc", "-warnings-as-errors"]
    if args.coverage:
        options += ["--enable-code-coverage"]
    if args.sanitize_thread:
        options += ["--sanitize", "thread"]
    # Always compile current sources before using the no-build test invocation.
    # Cold dependency builds must not consume the network-test deadline.
    with (output / "swift-build.log").open("w") as log:
        subprocess.run(["swift", "build", "--build-tests", *options], cwd=root,
                       env=environment, check=True, timeout=600, stdout=log, stderr=log)
    command = ["swift", "test", "--skip-build", *options]
    if not args.all:
        command += ["--filter", "LuxoNIOTests"]
    with (output / "test.log").open("w") as log:
        subprocess.run(command, cwd=root, env=environment, check=True,
                       timeout=600 if args.all else 180, stdout=log, stderr=log)
    return test_count((output / "test.log").read_text(), args.all)


def test_count(text, full):
    # Swift Build runs one XCTest bundle per target, including empty bundles for filtered runs.
    bundles = re.findall(r"^Test Suite '([^']+)\.xctest' passed .*?\n\s*Executed (\d+) tests?, with 0 failures",
                         text, re.MULTILINE)
    if bundles:
        counts = {name: int(value) for name, value in bundles}
        if len(counts) != len(bundles):
            raise RuntimeError("Duplicate XCTest bundle results")
        if full and set(counts) != {"LuxoClientPackageTests"}:
            if not all(counts.get(name) for name in ("LuxoClientTests", "LuxoCompilerTests", "LuxoNIOTests")):
                raise RuntimeError("Incomplete XCTest bundle results")
        count = sum(counts.values())
    else:
        totals = re.findall(r"Executed (\d+) tests, with 0 failures", text)
        count = int(totals[-1]) if totals else 0
    if re.search(r"\bskipped\b|\.xctest' failed", text, re.IGNORECASE) or not count or (not full and count != 39):
        raise RuntimeError("Expected all selected tests with zero failures and skips")
    if full:
        passed = set(re.findall(r"Test Case '-\[LuxoClientTests\.([^\]]+)\]' passed", text))
        missing = FULL_FIXTURE_TESTS - passed
        if missing:
            raise RuntimeError("Missing live suite results: " + ", ".join(sorted(missing)))
    return count


def failure_excerpt(text):
    # XCTest emits the assertion next to the failed case, often far before the final summary.
    tail = text[-8000:]
    start = len(text) - len(tail)
    failures = []
    for match in re.finditer(r"^.*(?:\.swift:\d+(?::\d+)?: error:|Test Case '.+' failed).*", text, re.MULTILINE):
        if match.start() >= start or len(failures) == 20:
            break
        failures.append(match.group()[:600])
    return "\n".join([*failures, tail])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--all", action="store_true", help="Run all tests with TLS fixtures available")
    parser.add_argument("--coverage", action="store_true", help="Enable source coverage")
    parser.add_argument("--sanitize-thread", action="store_true", help="Enable Thread Sanitizer")
    parser.add_argument("--core", type=Path, help="Path to the pinned Core fixture checkout")
    parser.add_argument("--core-revision", help="Exact Core revision used to build the WebSocket peers")
    args = parser.parse_args()
    if args.all and (not args.core or not args.core_revision):
        parser.error("--all requires --core and --core-revision for the real WebSocket fixtures")
    root = Path(__file__).resolve().parents[1]
    temporary = root / ".tmp"
    temporary.mkdir(exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="swift-nio-integration-", dir=temporary))
    credentials = output / "credentials"
    credentials.mkdir()
    server = None
    result = {"status": "failed", "output": str(output), "formal_sdk": True}
    try:
        result["sdk_source_sha256"] = source_hashes(root)
        build_fixture(root, output, credentials)
        with managed_peer(output / "server", output / "server.log", credentials / "server.crt",
                          credentials / "server.key") as server:
            environment = host_environment(fixture_environment(server, credentials))
            if args.all:
                core = args.core.resolve()
                result["core_fixture_revision"] = core_revision(core, args.core_revision)
                with full_test_environment(root, core, output, environment) as complete:
                    result["tests"] = run_tests(root, output, complete, args)
                core_revision(core, args.core_revision)
            else:
                result["tests"] = run_tests(root, output, environment, args)
            if source_hashes(root) != result["sdk_source_sha256"]:
                raise RuntimeError("SDK input changed during integration")
        result["status"] = "passed"
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError):
        for name in ("build.log", "core-fixture-build.log", "server.log", "ws-codable.log", "ws-renewal.log",
                     "swift-build.log", "test.log"):
            log = output / name
            if log.is_file():
                text = log.read_text(errors="replace")
                excerpt = failure_excerpt(text) if name == "test.log" else text[-8000:]
                print(f"{name}:\n{excerpt}", flush=True)
        raise
    finally:
        try:
            result["server_exit"] = None if server is None else server.returncode
            for name in ("server", "tlscert", "ws-codable", "ws-renewal"):
                (output / name).unlink(missing_ok=True)
        finally:
            credentials.resolve().relative_to(temporary.resolve())
            shutil.rmtree(credentials)
            result["credentials_removed"] = not credentials.exists()
            (output / "result.json").write_text(json.dumps(result, indent=2) + "\n")
            print(json.dumps(result | {"sdk_source_sha256": "see result.json"}))
    if result["status"] != "passed":
        raise RuntimeError("Integration cleanup failed")


if __name__ == "__main__":
    main()
