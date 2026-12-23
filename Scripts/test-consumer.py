"""Build the generator, then consume its output in a separate SwiftPM app."""

from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading


ROOT = Path(__file__).resolve().parents[1]
CONSUMER = ROOT / "Tests/Consumer"
FIXTURES = CONSUMER / "Fixtures"
APP = "LuxoGeneratedConsumer"
STRICT = ("-Xswiftc", "-warnings-as-errors", "-Xswiftc", "-strict-concurrency=complete")


def generate(executable, sources):
    handler = partial(SimpleHTTPRequestHandler, directory=str(FIXTURES))
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            url = f"http://127.0.0.1:{server.server_port}/luxo.schema.json"
            subprocess.run([executable, "--generate", url, sources], check=True, timeout=60)
        finally:
            server.shutdown()
            worker.join()


def check(consumer):
    # Preserve the fixture packages' relative paths to the SDK in a clean directory.
    shutil.copyfile(CONSUMER / "Package.swift", consumer / "Package.swift")
    shutil.copytree(CONSUMER / "Sources", consumer / "Sources")
    subprocess.run(["swift", "build", "--product", "LuxoConsumer", *STRICT], cwd=consumer, check=True)

    app = consumer / "Generated"
    sources = app / "Sources" / APP
    generate(consumer / ".build/debug/LuxoConsumer", sources)
    manifest = sources / "LuxoSelection.json"
    original = manifest.read_bytes()
    if json.loads(original)["module"] != APP:
        raise RuntimeError("The selection manifest must name the generated Swift target")
    shutil.copyfile(CONSUMER / "Generated/Package.swift", app / "Package.swift")
    for fixture in FIXTURES.glob("*.swift"):
        name = "main.swift" if fixture.name == "GeneratedMain.swift" else fixture.name
        shutil.copyfile(fixture, sources / name)

    for config in ("debug", "release"):
        subprocess.run(["swift", "run", "-c", config, *STRICT, APP], cwd=app, check=True)
        if manifest.read_bytes() != original:
            raise RuntimeError(f"{config} build changed LuxoSelection.json")


if __name__ == "__main__":
    scratch = ROOT / ".tmp"
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch, prefix="consumer-") as directory:
        check(Path(directory))
