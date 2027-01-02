#!/usr/bin/env python3
"""Compare the macOS Swift API against a published release tag."""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
PRODUCT = "RemoteFoundationModels"


def output(*args, cwd=ROOT):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def build(package):
    command = ["swift", "build", "-c", "release"]
    if package == ROOT:
        # Reuse the Release build from check.sh.
        command.extend(["-Xswiftc", "-warnings-as-errors"])
    subprocess.run([*command, "--quiet"], cwd=package, check=True)
    return output(*command, "--show-bin-path", cwd=package)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", help="Local stable release tag (MAJOR.MINOR.PATCH)")
    parser.add_argument("--strict", action="store_true", help="Fail on API breaks even against a 0.x release")
    args = parser.parse_args()
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", args.tag):
        parser.error("expected a stable release tag such as 0.16.0")

    strict = args.strict or not args.tag.startswith("0.")
    with tempfile.TemporaryDirectory(prefix="rfm-api-") as tmp:
        release = Path(tmp) / "release"
        release.mkdir()
        archive = Path(tmp) / "release.tar"
        subprocess.run(["git", "archive", "--output", archive, f"refs/tags/{args.tag}"], cwd=ROOT, check=True)
        subprocess.run(["tar", "-xf", archive, "-C", release], check=True)

        # SwiftPM's product-only comparison can miss declarations in re-exported targets.
        package = json.loads(output("swift", "package", "describe", "--type", "json", cwd=release))
        modules = sorted(t["name"] for t in package["targets"] if PRODUCT in t.get("product_memberships", []))
        if PRODUCT not in modules:
            raise SystemExit(f"Missing {PRODUCT} in release {args.tag}")
        print(f"API baseline: {args.tag} ({'strict' if strict else 'advisory'}): {', '.join(modules)}", flush=True)
        version = next(p["version"] for p in package["platforms"] if p["name"] == "macos")
        triple = json.loads(output("swift", "-print-target-info"))["target"]["unversionedTriple"]
        digester = [
            "xcrun", "swift-api-digester", "-abort-on-module-fail", "-swift-version", "6",
            "-sdk", output("xcrun", "--sdk", "macosx", "--show-sdk-path"),
            "-target", triple + version,
        ]
        for module in modules:
            digester.extend(["-module", module])
        baseline = Path(tmp) / "baseline.json"
        subprocess.run([*digester, "-dump-sdk", "-I", build(release), "-o", baseline], check=True)
        symbols = json.loads(baseline.read_text())["ABIRoot"]["children"]
        missing = set(modules) - {symbol.get("moduleName") for symbol in symbols}
        if missing:
            raise SystemExit(f"Missing modules in API baseline: {', '.join(sorted(missing))}")

        check = [*digester, "-diagnose-sdk", "-compiler-style-diags", "-enable-remove-deprecated-check"]
        if strict:
            # This flag promotes source API diagnostics to errors without enabling ABI mode.
            check.append("-error-on-abi-breakage")
        subprocess.run([*check, "-I", build(ROOT), "-baseline-path", baseline], check=True)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
