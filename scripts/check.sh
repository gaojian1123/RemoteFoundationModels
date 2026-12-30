#!/usr/bin/env bash
set -euo pipefail

# Canonical verification & guardrail script for RemoteFoundationModels.
#
# Usage:
#   ./scripts/check.sh [--self-test] [--lint] [--test] [--release] [--platforms] [--docc] [--all] [--scratch-path <dir>]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

MODE="all"
SCRATCH_PATH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --self-test)
      MODE="self-test"
      shift
      ;;
    --lint)
      MODE="lint"
      shift
      ;;
    --test)
      MODE="test"
      shift
      ;;
    --release)
      MODE="release"
      shift
      ;;
    --platforms)
      MODE="platforms"
      shift
      ;;
    --docc)
      MODE="docc"
      shift
      ;;
    --all)
      MODE="all"
      shift
      ;;
    --scratch-path)
      if [[ -z "${2:-}" ]]; then
        echo "Missing value for --scratch-path" >&2
        exit 1
      fi
      SCRATCH_PATH="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '4,8p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

run_static_python() {
  local run_mode="$1"
  local extra_arg="${2:-}"
  python3 - "$REPO_ROOT" "$run_mode" "$extra_arg" <<'PY'
import ast
import contextlib
import glob
import io
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import textwrap
import time

repo_root = sys.argv[1]
run_mode = sys.argv[2]
extra_arg = sys.argv[3] if len(sys.argv) > 3 else ""

ANSI_ESCAPE_RE = re.compile(r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\))")


def extract_build_warnings(log_text: str, repo_root: str):
    """Returns deduplicated ANSI-stripped compiler, SwiftPM manifest, and linker warnings."""
    real_root = os.path.realpath(repo_root)
    seen = set()
    matches = []
    for raw_line in log_text.splitlines():
        clean = ANSI_ESCAPE_RE.sub("", raw_line)
        stripped = clean.strip()
        is_compiler_warn = ": warning:" in clean and (
            repo_root in clean or real_root in clean or "RemoteFoundationModels" in clean
        )
        is_manifest_warn = stripped.startswith("warning:")
        is_linker_warn = stripped.startswith("ld: warning:")
        if (is_compiler_warn or is_manifest_warn or is_linker_warn) and stripped not in seen:
            seen.add(stripped)
            matches.append(stripped)
    return matches


if run_mode == "check-warnings":
    with open(extra_arg, encoding="utf-8", errors="replace") as f:
        for warning_line in extract_build_warnings(f.read(), repo_root):
            print(warning_line)
    sys.exit(0)

def strip_comments(source: str, redact_strings: bool = False):
    """Yields (1-based lineno, code_without_comments) respecting Swift strings, interpolation, regex literals, and nested /* */."""
    n = len(source)
    i = 0
    lineno = 1
    out = []
    block_depth = 0
    in_line_comment = False
    # Stack entries:
    #   ("string", is_multiline: bool, hashes: int)
    #   ("ext_regex", hashes: int)
    #   ("interp", paren_depth: int)
    stack = []

    def append_literal(text: str):
        if redact_strings:
            out.append(" " * len(text))
        else:
            out.append(text)

    def count_hashes(pos: int) -> int:
        c = 0
        while pos + c < n and source[pos + c] == "#":
            c += 1
        return c

    def has_hashes(pos: int, count: int) -> bool:
        return count == 0 or (pos + count <= n and source[pos : pos + count] == "#" * count)

    def try_scan_bare_regex(pos: int):
        """Returns end index (exclusive) if pos starts a Swift 6 bare /.../ regex literal, else None."""
        if pos + 1 >= n or source[pos + 1] in (" ", "\t", "\n", "\r", "/", "*"):
            return None
        if pos > 0:
            prev = source[pos - 1]
            if prev.isalnum() or prev in ("_", ")", "]", "}", '"', "`", "$"):
                return None
        j = pos + 1
        last_was_unescaped_space = False
        while j < n and source[j] not in ("\n", "\r"):
            c = source[j]
            if c == "\\":
                if j + 1 < n and source[j + 1] not in ("\n", "\r"):
                    last_was_unescaped_space = False
                    j += 2
                    continue
                return None
            if c == "/":
                if j + 1 < n and source[j + 1] in ("/", "*"):
                    return None
                if last_was_unescaped_space:
                    return None
                return j + 1
            last_was_unescaped_space = c in (" ", "\t")
            j += 1
        return None

    while i < n:
        ch = source[i]
        if ch == "\n":
            yield lineno, "".join(out)
            out = []
            lineno += 1
            in_line_comment = False
            i += 1
            continue

        if in_line_comment:
            i += 1
            continue

        if block_depth > 0:
            if source.startswith("/*", i):
                block_depth += 1
                i += 2
            elif source.startswith("*/", i):
                block_depth -= 1
                if block_depth == 0:
                    out.append(" ")
                i += 2
            else:
                i += 1
            continue

        if stack and stack[-1][0] == "ext_regex":
            _, hashes = stack[-1]
            if ch == "\\" and i + 1 < n and source[i + 1] != "\n":
                append_literal(source[i : i + 2])
                i += 2
                continue
            if ch == "/" and has_hashes(i + 1, hashes):
                end = i + 1 + hashes
                append_literal(source[i:end])
                stack.pop()
                i = end
                continue
            append_literal(ch)
            i += 1
            continue

        if stack and stack[-1][0] == "string":
            _, is_multiline, hashes = stack[-1]
            if ch == "\\" and has_hashes(i + 1, hashes):
                after = i + 1 + hashes
                if after < n and source[after] == "(":
                    end = after + 1
                    append_literal(source[i:end])
                    stack.append(("interp", 1))
                    i = end
                    continue
                if after < n and source[after] != "\n":
                    end = after + 1
                    append_literal(source[i:end])
                    i = end
                    continue
            if is_multiline and source.startswith('"""', i):
                if i + 3 < n and source[i + 3] == '"':
                    append_literal(ch)
                    i += 1
                    continue
                if has_hashes(i + 3, hashes):
                    end = i + 3 + hashes
                    append_literal(source[i:end])
                    stack.pop()
                    i = end
                    continue
            elif not is_multiline and ch == '"' and has_hashes(i + 1, hashes):
                end = i + 1 + hashes
                append_literal(source[i:end])
                stack.pop()
                i = end
                continue
            append_literal(ch)
            i += 1
            continue

        if source.startswith("//", i):
            in_line_comment = True
            i += 2
            continue
        if source.startswith("/*", i):
            block_depth = 1
            i += 2
            continue
        if ch == "/":
            regex_end = try_scan_bare_regex(i)
            if regex_end is not None:
                append_literal(source[i:regex_end])
                i = regex_end
                continue
        if stack and stack[-1][0] == "interp":
            if ch == "(":
                stack[-1] = ("interp", stack[-1][1] + 1)
                out.append(ch)
                i += 1
                continue
            if ch == ")":
                depth = stack[-1][1]
                if depth == 1:
                    stack.pop()
                else:
                    stack[-1] = ("interp", depth - 1)
                out.append(ch)
                i += 1
                continue
        if ch == "#" or ch == '"':
            h = count_hashes(i)
            q_pos = i + h
            if h > 0 and q_pos < n and source[q_pos] == "/":
                end = q_pos + 1
                append_literal(source[i:end])
                stack.append(("ext_regex", h))
                i = end
                continue
            if source.startswith('"""', q_pos):
                end = q_pos + 3
                append_literal(source[i:end])
                stack.append(("string", True, h))
                i = end
                continue
            if q_pos < n and source[q_pos] == '"':
                end = q_pos + 1
                append_literal(source[i:end])
                stack.append(("string", False, h))
                i = end
                continue

        out.append(ch)
        i += 1

    if out or (n > 0 and source[-1] != "\n"):
        yield lineno, "".join(out)

IMPORT_ATTR_OR_ACCESS = r'(?:public|package|internal|fileprivate|private|@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?)'
IMPORT_KIND = r'(?:typealias|struct|class|enum|protocol|let|var|func|actor)'

FORBIDDEN_IMPORT_RE = re.compile(
    r'(?:^|[;{])[ \t]*'
    r'(?:' + IMPORT_ATTR_OR_ACCESS + r'\s+)*'
    r'(import)\s+(?:' + IMPORT_KIND + r'\s+)?'
    r'(?:UIKit|AppKit)\b',
    re.MULTILINE,
)
FORBIDDEN_CANIMPORT_RE = re.compile(r'canImport\(\s*(?:UIKit|AppKit)\b')

TESTABLE_ALLOWLIST = {
    "Tests/RemoteFoundationModelsTests/BridgedGenerationRequestTests.swift",
    "Tests/RemoteFoundationModelsTests/PreparedGenerationSchemaTests.swift",
    "Tests/RemoteFoundationModelsTests/Shared/RemoteHTTPClientTests.swift",
}
TESTABLE_ALLOWED_MODULE = "RemoteFoundationModelsCore"

PACKAGE_VISIBILITY_ALLOWLIST_TARGETS = {
    "RemoteFoundationModelsCore",
    "RemoteFoundationModelsOpenAI",
}
TEST_SUPPORT_TARGETS = {
    "RemoteFoundationModelsTestSupport",
}

TESTABLE_IMPORT_RE = re.compile(
    r'(?:^|[;{])[ \t]*'
    r'(?:' + IMPORT_ATTR_OR_ACCESS + r'\s+)*'
    r'(@testable)\s+'
    r'(?:' + IMPORT_ATTR_OR_ACCESS + r'\s+)*'
    r'import\s+(?:' + IMPORT_KIND + r'\s+)?'
    r'(RemoteFoundationModels[A-Za-z0-9_]*)\b',
    re.MULTILINE,
)

SWIFT_DECL_MODIFIERS = (
    r'final|indirect|override|required|convenience|dynamic|lazy|weak|unowned(?:\((?:safe|unsafe)\))?'
    r'|nonisolated(?:\((?:unsafe|nonsending)\))?|isolated|consuming|borrowing|mutating|nonmutating'
    r'|static|class|distributed|open|public|internal|fileprivate|private|actor|async|inout'
)
SWIFT_DECL_KEYWORDS = (
    r'import|func|var|let|struct|class|enum|protocol|actor|extension|typealias|init|subscript|operator|precedencegroup|macro'
)
PACKAGE_SETTER_RE = re.compile(r'(\bpackage\s*\(\s*set\s*\))')
PACKAGE_DECL_RE = re.compile(
    r'(?:^|[;{])[ \t]*'
    r'(?:(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?|\b(?:' + SWIFT_DECL_MODIFIERS + r'))\s+)*'
    r'(\bpackage\b)(?=\s+(?:@[A-Za-z_]|(?:private|fileprivate|internal|public|open)\s*\(\s*set\s*\)|(?:'
    + SWIFT_DECL_MODIFIERS + r'|' + SWIFT_DECL_KEYWORDS + r')(?![A-Za-z0-9_])))',
    re.MULTILINE,
)

DEFAULT_LOC_CEILING = 800


def check_platform_isolation(raw: str, rel_path: str):
    violations = []
    redacted_lines = list(strip_comments(raw, redact_strings=True))
    for lineno, code in redacted_lines:
        if FORBIDDEN_CANIMPORT_RE.search(code):
            violations.append(
                f"[platform-isolation] {rel_path}:{lineno}: UIKit/AppKit are forbidden in RemoteFoundationModels"
            )
    joined = "\n".join(code for _, code in redacted_lines)
    for match in FORBIDDEN_IMPORT_RE.finditer(joined):
        lineno = joined[:match.start(1)].count("\n") + 1
        violations.append(f"[platform-isolation] {rel_path}:{lineno}: forbidden UIKit/AppKit import")
    return violations


def find_testable_imports(raw: str):
    joined = "\n".join(code for _, code in strip_comments(raw, redact_strings=True))
    return [
        (joined[:match.start(1)].count("\n") + 1, match.group(2))
        for match in TESTABLE_IMPORT_RE.finditer(joined)
    ]


def check_testable_seam(
    raw: str,
    rel_path: str,
    allowlist,
    allowed_module: str = TESTABLE_ALLOWED_MODULE,
):
    violations = []
    imports = find_testable_imports(raw)
    allowed_hits = 0
    for lineno, module in imports:
        if rel_path not in allowlist:
            violations.append(
                f"[testable-seam-allowlist] {rel_path}:{lineno}: @testable import {module} is restricted to the deep-module allowlist"
            )
        elif module != allowed_module:
            violations.append(
                f"[testable-seam-allowlist] {rel_path}:{lineno}: allowlisted @testable imports must target {allowed_module}, not {module}"
            )
        else:
            allowed_hits += 1
    if rel_path in allowlist and allowed_hits == 0:
        violations.append(
            f"[testable-seam-allowlist] {rel_path}: listed in allowlist but does not use @testable import {allowed_module}"
        )
    return violations


def find_package_visibility_lines(raw: str):
    joined = "\n".join(code for _, code in strip_comments(raw, redact_strings=True))
    seen = set()
    for pattern in (PACKAGE_SETTER_RE, PACKAGE_DECL_RE):
        for match in pattern.finditer(joined):
            seen.add(joined[:match.start(1)].count("\n") + 1)
    return sorted(seen)


def target_name_for_source_path(rel_path: str):
    parts = rel_path.replace("\\", "/").split("/")
    if len(parts) >= 2 and parts[0] == "Sources":
        return parts[1]
    return None


def check_package_visibility(
    raw: str,
    rel_path: str,
    allowlisted_targets=PACKAGE_VISIBILITY_ALLOWLIST_TARGETS,
):
    target = target_name_for_source_path(rel_path)
    if target in allowlisted_targets:
        return []
    allowed_display = ", ".join(sorted(allowlisted_targets))
    return [
        f"[testable-seam-allowlist] {rel_path}:{lineno}: use internal instead of package visibility in {target or rel_path} (package is permitted exclusively in {allowed_display})"
        for lineno in find_package_visibility_lines(raw)
    ]


def effective_loc(raw: str) -> int:
    return sum(1 for _, code in strip_comments(raw) if code.strip())


def load_python_script_namespace(script_path: str, module_name: str):
    source = open(script_path, encoding="utf-8").read()
    tree = ast.parse(source, filename=script_path)
    namespace = {"__name__": module_name, "__file__": script_path}
    exec(compile(tree, script_path, "exec"), namespace)
    return namespace


def extract_pr_label_check_namespace(workflow_path: str):
    content = open(workflow_path, encoding="utf-8").read()
    match = re.search(
        r"^(?P<indent>[ \t]*)python3 - <<'PY'\n(?P<body>.*?)\n(?P=indent)PY[ \t]*$",
        content,
        re.MULTILINE | re.DOTALL,
    )
    if not match:
        raise AssertionError(f"Could not extract embedded Python script from {workflow_path}")
    source = textwrap.dedent(match.group("body")) + "\n"
    tree = ast.parse(source, filename=workflow_path)
    if tree.body and isinstance(tree.body[-1], ast.Expr):
        call = tree.body[-1].value
        if (
            isinstance(call, ast.Call)
            and isinstance(call.func, ast.Attribute)
            and isinstance(call.func.value, ast.Name)
            and call.func.value.id == "sys"
            and call.func.attr == "exit"
        ):
            tree.body.pop()
    namespace = {"__name__": "pr_label_check_self_test"}
    exec(compile(tree, workflow_path, "exec"), namespace)
    return namespace


def extract_ci_changes_classifier(workflow_path: str):
    content = open(workflow_path, encoding="utf-8").read()
    step_match = re.search(
        r"^(?P<indent>[ \t]*)- name: Classify changed files[^\n]*\n"
        r"(?:(?P=indent)  (?!run:)[^\n]*\n)*"
        r"(?P=indent)  run: \|\n"
        r"(?P<body>(?:(?:(?P=indent)    .*|[ \t]*)(?:\n|$))+)",
        content,
        re.MULTILINE,
    )
    if not step_match:
        raise AssertionError(f"Could not extract Classify changed files step from {workflow_path}")
    source = textwrap.dedent(step_match.group("body"))
    # Keep only the pure verification_mode definition (skip git diff execution).
    tree = ast.parse(source, filename=workflow_path)
    kept = [
        node for node in tree.body
        if isinstance(node, (ast.Import, ast.ImportFrom, ast.FunctionDef))
    ]
    mod = ast.Module(body=kept, type_ignores=[])
    namespace = {"__name__": "ci_changes_classifier_self_test"}
    exec(compile(mod, workflow_path, "exec"), namespace)
    return namespace


def extract_ci_xcode_selector_step(workflow_path: str):
    content = open(workflow_path, encoding="utf-8").read()
    step_match = re.search(
        r"^(?P<indent>[ \t]*)- name: Select latest Xcode[^\n]*\n"
        r"(?P=indent)  run: \|\n"
        r"(?:(?:(?P=indent)    .*|[ \t]*)(?:\n|$))+",
        content,
        re.MULTILINE,
    )
    if not step_match:
        raise AssertionError(f"Could not extract Select latest Xcode step from {workflow_path}")
    run_script = textwrap.dedent(step_match.group(0).split("run: |\n", 1)[1])
    py_match = re.search(
        r"^(?P<indent>[ \t]*)python3 - <<'PY'\n(?P<body>.*?)\n(?P=indent)PY[ \t]*$",
        run_script,
        re.MULTILINE | re.DOTALL,
    )
    if not py_match:
        raise AssertionError(f"Could not extract Xcode selector Python script from {workflow_path}")
    source = textwrap.dedent(py_match.group("body")) + "\n"
    tree = ast.parse(source, filename=workflow_path)
    namespace = {"__name__": "ci_xcode_selector_self_test"}
    exec(compile(tree, workflow_path, "exec"), namespace)
    return run_script, namespace


def run_self_tests(root: str):
    failures = []

    def expect(condition: bool, message: str):
        if not condition:
            failures.append(f"[self-test] {message}")

    # 1. [platform-isolation] negative + benign cases
    iso_bad = "\n".join([
        "import Foundation",
        "import UIKit",
        "#if canImport(AppKit)",
        "let x = 1",
        "#endif",
        "// import UIKit",
        "/* canImport(AppKit) */",
        'let str = "canImport(AppKit)"',
        'let multi = """',
        "import UIKit",
        "#if canImport(AppKit)",
        '"""',
    ])
    iso_hits = check_platform_isolation(iso_bad, "Sample.swift")
    expect(
        len(iso_hits) == 2
        and any("Sample.swift:2:" in h for h in iso_hits)
        and any("Sample.swift:3:" in h for h in iso_hits),
        f"platform-isolation mismatch: {iso_hits}",
    )

    # 2. [testable-seam-allowlist] multi-target @testable detection, Core-only allowlist & non-false-positives
    testable_core = "\n".join([
        "import RemoteFoundationModels",
        "import struct RemoteFoundationModelsCore.JSONObject",
        "@testable import OtherModule",
        "@testable import RemoteFoundationModelsCore",
        "@testable",
        "import RemoteFoundationModelsCore",
        "@testable import struct RemoteFoundationModelsCore.PreparedGenerationSchema",
        "@preconcurrency @testable internal import RemoteFoundationModelsCore",
        "// @testable import RemoteFoundationModelsCore",
        'let s = "@testable import RemoteFoundationModelsOpenAI"',
    ])
    testable_core_hits = find_testable_imports(testable_core)
    expect(
        testable_core_hits
        == [
            (4, "RemoteFoundationModelsCore"),
            (5, "RemoteFoundationModelsCore"),
            (7, "RemoteFoundationModelsCore"),
            (8, "RemoteFoundationModelsCore"),
        ],
        f"@testable core imports mismatch: {testable_core_hits}",
    )

    testable_other_targets = "\n".join([
        "@testable import RemoteFoundationModels",
        "@testable import RemoteFoundationModelsOpenAI",
        "@testable import RemoteFoundationModelsGemini",
        "@testable import RemoteFoundationModelsOpenAICompatible",
    ])
    other_target_hits = find_testable_imports(testable_other_targets)
    expect(
        other_target_hits
        == [
            (1, "RemoteFoundationModels"),
            (2, "RemoteFoundationModelsOpenAI"),
            (3, "RemoteFoundationModelsGemini"),
            (4, "RemoteFoundationModelsOpenAICompatible"),
        ],
        f"@testable multi-target detection mismatch: {other_target_hits}",
    )

    allowlist_sample = {"Tests/Allowed.swift"}
    expect(
        len(check_testable_seam(testable_core, "Tests/Forbidden.swift", allowlist_sample)) == 4,
        "forbidden @testable Core check",
    )
    expect(
        len(check_testable_seam(testable_other_targets, "Tests/Forbidden.swift", allowlist_sample)) == 4,
        "forbidden @testable non-Core targets check",
    )
    expect(
        len(check_testable_seam(testable_core, "Tests/Allowed.swift", allowlist_sample)) == 0,
        "allowed @testable Core check",
    )
    expect(
        len(check_testable_seam(testable_other_targets, "Tests/Allowed.swift", allowlist_sample)) == 5,
        "allowlisted file must reject non-Core @testable targets and flag missing Core import",
    )
    expect(
        len(check_testable_seam("import RemoteFoundationModelsCore\n", "Tests/Allowed.swift", allowlist_sample)) == 1,
        "stale allowlist entry check",
    )

    # 3. [testable-seam-allowlist] two-target `package` allowlist vs leaf-target ban & non-false-positives
    package_sample = "\n".join([
        "package var topLevel = 1",
        "struct S {",
        "  package func indented() {}",
        "  package private(set) var guarded = 0",
        "  final package class Inner {}",
        "  public package(set) var setter = 0",
        "  nonisolated(nonsending) package func asyncA() async {}",
        "  package nonisolated(nonsending) func asyncB() async {}",
        "  unowned(unsafe) package var ref: AnyObject",
        "  let package = 1",
        "  func f(package: String) {}",
        '  let text = "package var x"',
        "  /// package default",
        "  /* package struct Ignored {} */",
        "}",
    ])
    pkg_lines = find_package_visibility_lines(package_sample)
    expect(
        pkg_lines == [1, 3, 4, 5, 6, 7, 8, 9],
        f"package visibility lines expected [1, 3, 4, 5, 6, 7, 8, 9], got {pkg_lines}",
    )
    expect(
        len(check_package_visibility(package_sample, "Sources/RemoteFoundationModelsCore/Seam.swift")) == 0,
        "RemoteFoundationModelsCore must permit package visibility",
    )
    expect(
        len(check_package_visibility(package_sample, "Sources/RemoteFoundationModelsOpenAI/Seam.swift")) == 0,
        "RemoteFoundationModelsOpenAI must permit package visibility",
    )
    for leaf_path in (
        "Sources/RemoteFoundationModelsGemini/Leaf.swift",
        "Sources/RemoteFoundationModels/Umbrella.swift",
        "Sources/RemoteFoundationModelsOpenAICompatible/Leaf.swift",
    ):
        leaf_hits = check_package_visibility(package_sample, leaf_path)
        expect(len(leaf_hits) == 8, f"leaf target {leaf_path} must reject package visibility: {leaf_hits}")

    # 4. .github/workflows/pr-label-check.yml embedded Python script
    workflow_path = os.path.join(root, ".github", "workflows", "pr-label-check.yml")
    release_yml_path = os.path.join(root, ".github", "release.yml")
    pr_ns = extract_pr_label_check_namespace(workflow_path)

    allowed_by_key, _ = pr_ns["load_allowed_labels"](release_yml_path)
    expect("*" not in allowed_by_key, "load_allowed_labels must ignore wildcard '*'")
    expect("ci" in allowed_by_key and "ignore-for-release" in allowed_by_key, "release.yml labels loaded")

    env_keys = (
        "RELEASE_YML_PATH",
        "GITHUB_EVENT_PATH",
        "GITHUB_REPOSITORY",
        "GH_TOKEN",
        "GITHUB_ACTIONS",
        "GITHUB_API_URL",
    )

    def invoke_label_check(tmp_dir: str, name: str, pr_obj: dict):
        event_file = os.path.join(tmp_dir, f"{name}.json")
        with open(event_file, "w", encoding="utf-8") as fh:
            json.dump({"pull_request": pr_obj}, fh)
        saved = {k: os.environ.get(k) for k in env_keys}
        try:
            for k in env_keys:
                os.environ.pop(k, None)
            os.environ["RELEASE_YML_PATH"] = release_yml_path
            os.environ["GITHUB_EVENT_PATH"] = event_file
            os.environ["GITHUB_REPOSITORY"] = "gaojian1123/RemoteFoundationModels"
            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            with contextlib.redirect_stdout(stdout_buf), contextlib.redirect_stderr(stderr_buf):
                rc = pr_ns["main"]()
            return rc, stdout_buf.getvalue(), stderr_buf.getvalue()
        finally:
            for k, val in saved.items():
                if val is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = val

    with tempfile.TemporaryDirectory(prefix="rfm-label-selftest-") as tmp_dir:
        rc, out, err = invoke_label_check(tmp_dir, "draft", {"number": 10, "draft": True, "labels": []})
        expect(rc == 0 and "SKIPPED" in out, f"draft PR must pass: rc={rc} out={out!r} err={err!r}")

        rc, out, err = invoke_label_check(tmp_dir, "empty", {"number": 42, "draft": False, "labels": []})
        expect(
            rc == 1
            and "::error::" in err
            and "External contributors without label permissions" in err
            and "issues/42/labels" in err,
            f"ready PR without labels must fail with external contributor note: rc={rc} err={err!r}",
        )

        rc, out, err = invoke_label_check(
            tmp_dir,
            "unrelated",
            {"number": 43, "draft": False, "labels": [{"name": "triage"}, {"name": "needs-review"}]},
        )
        expect(rc == 1 and "triage" in err, f"unrelated labels must fail: rc={rc} err={err!r}")

        rc, out, err = invoke_label_check(
            tmp_dir,
            "wildcard",
            {"number": 44, "draft": False, "labels": [{"name": "*"}]},
        )
        expect(rc == 1, f"wildcard '*' label must be rejected: rc={rc} out={out!r}")

        rc, out, err = invoke_label_check(
            tmp_dir,
            "single",
            {"number": 45, "draft": False, "labels": [{"name": "bug"}]},
        )
        expect(rc == 0 and "PASSED" in out and "bug" in out, f"single valid label must pass: rc={rc} out={out!r}")

        rc, out, err = invoke_label_check(
            tmp_dir,
            "multi",
            {"number": 46, "draft": False, "labels": [{"name": "ci"}, {"name": "documentation"}]},
        )
        expect(
            rc == 0 and "ci" in out and "documentation" in out,
            f"multiple valid labels must pass: rc={rc} out={out!r}",
        )

        rc, out, err = invoke_label_check(
            tmp_dir,
            "exclude",
            {"number": 47, "draft": False, "labels": [{"name": "ignore-for-release"}]},
        )
        expect(rc == 0 and "ignore-for-release" in out, f"exclude.labels entry must pass: rc={rc} out={out!r}")

    # Suite 5: ANSI-stripped build warning detection (Swift compiler, SwiftPM manifest, linker)
    sample_log = "\n".join([
        f"{repo_root}/Sources/RemoteFoundationModelsTestSupport/LoopbackHTTPServer.swift:313:21: "
        "\x1b[1;33mwarning: \x1b[1;39mresult of call to 'withLock' is unused\x1b[0;0m "
        "[#\x1b]8;;https://docs.swift.org/compiler/documentation/diagnostics/no-usage\x1b\\NoUsage\x1b]8;;\x1b\\]",
        "\x1b[1;33mwarning:\x1b[0m found 1 file(s) which are unhandled; explicitly declare them as resources or exclude",
        "ld: warning: ignoring duplicate libraries: '-lc++'",
        "/External/OtherPkg/Foo.swift:10:1: \x1b[1;33mwarning:\x1b[0m third-party noise",
        "Build complete! (1.23s)",
    ])
    found_warnings = extract_build_warnings(sample_log, repo_root)
    expect(
        len(found_warnings) == 3,
        f"extract_build_warnings should detect compiler+manifest+linker warnings and ignore third-party: {found_warnings!r}",
    )
    expect(
        any("LoopbackHTTPServer.swift:313:21: warning: result of call to 'withLock' is unused [#NoUsage]" in w for w in found_warnings),
        f"extract_build_warnings should strip CSI and OSC-8 escapes cleanly: {found_warnings!r}",
    )
    expect(
        any(w.startswith("warning: found 1 file(s)") for w in found_warnings),
        f"extract_build_warnings should catch ANSI-colored SwiftPM manifest warnings: {found_warnings!r}",
    )
    expect(
        any(w.startswith("ld: warning:") for w in found_warnings),
        f"extract_build_warnings should catch linker warnings: {found_warnings!r}",
    )

    # Suite 6: .github/workflows/ci.yml Xcode selection (>= 27.3, prefer stable, fallback RC, exclude beta)
    ci_workflow_path = os.path.join(root, ".github", "workflows", "ci.yml")
    ci_run_script, ci_ns = extract_ci_xcode_selector_step(ci_workflow_path)
    bash_bin = "/bin/bash" if os.path.isfile("/bin/bash") else "bash"
    bash_res = subprocess.run([bash_bin, "-n"], input=ci_run_script, capture_output=True, text=True)
    expect(
        bash_res.returncode == 0,
        f"ci.yml Select latest Xcode shell step must pass {bash_bin} -n: {(bash_res.stderr or bash_res.stdout).strip()}",
    )
    select_xcode = ci_ns.get("select_xcode")
    expect(callable(select_xcode), "ci.yml Xcode selector must define select_xcode(applications_dir, min_version)")

    if callable(select_xcode):
        def make_xcode(apps_dir: str, bundle_name: str, version: str) -> str:
            app_path = os.path.join(apps_dir, bundle_name)
            os.makedirs(os.path.join(app_path, "Contents"), exist_ok=True)
            with open(os.path.join(app_path, "Contents", "Info.plist"), "wb") as fh:
                plistlib.dump({"CFBundleShortVersionString": version}, fh)
            return app_path

        def expect_selected(apps_dir: str, expected_path: str, desc: str):
            actual = select_xcode(apps_dir)
            expect(
                os.path.realpath(actual) == os.path.realpath(expected_path),
                f"{desc}: expected {os.path.realpath(expected_path)!r}, got {actual!r}",
            )

        def expect_rejected(apps_dir: str, desc: str):
            try:
                actual = select_xcode(apps_dir)
            except SystemExit:
                return
            expect(False, f"{desc}: expected SystemExit, got {actual!r}")

        # 6a. Current xcode-27-arm64 runner layout: 27.0-27.2 stable + 27.3 RC (GM 27C47) with Xcode_27.3.app symlink
        with tempfile.TemporaryDirectory(prefix="rfm-xcode-selftest-") as apps_dir:
            make_xcode(apps_dir, "Xcode_27.app", "27.0")
            make_xcode(apps_dir, "Xcode_27.1.app", "27.1")
            make_xcode(apps_dir, "Xcode_27.2.app", "27.2")
            rc_27_3 = make_xcode(apps_dir, "Xcode_27.3_Release_Candidate.app", "27.3")
            os.symlink(rc_27_3, os.path.join(apps_dir, "Xcode_27.3.app"))
            os.symlink(rc_27_3, os.path.join(apps_dir, "Xcode_27.3.0.app"))
            expect_selected(apps_dir, rc_27_3, "fallback to >= 27.3 RC when no stable >= 27.3 exists")

        # 6b. Prefer stable >= 27.3 over a higher-version RC (even when symlinked as Xcode_27.4.app)
        with tempfile.TemporaryDirectory(prefix="rfm-xcode-selftest-") as apps_dir:
            stable_27_3 = make_xcode(apps_dir, "Xcode_27.3.app", "27.3")
            rc_27_4 = make_xcode(apps_dir, "Xcode_27.4_Release_Candidate.app", "27.4")
            os.symlink(rc_27_4, os.path.join(apps_dir, "Xcode_27.4.app"))
            expect_selected(apps_dir, stable_27_3, "prefer stable 27.3 over 27.4 RC")

        # 6c. Prefer stable 27.3 over 27.3 RC, and upgrade to stable 27.3.1 when present
        with tempfile.TemporaryDirectory(prefix="rfm-xcode-selftest-") as apps_dir:
            stable_27_3 = make_xcode(apps_dir, "Xcode_27.3.app", "27.3")
            make_xcode(apps_dir, "Xcode_27.3_Release_Candidate.app", "27.3")
            expect_selected(apps_dir, stable_27_3, "prefer stable 27.3 over 27.3 RC")
            stable_27_3_1 = make_xcode(apps_dir, "Xcode_27.3.1.app", "27.3.1")
            expect_selected(apps_dir, stable_27_3_1, "pick highest stable patch 27.3.1")

        # 6d. Never select beta even when symlinked as Xcode_27.4.app; keep 27.3 RC fallback
        with tempfile.TemporaryDirectory(prefix="rfm-xcode-selftest-") as apps_dir:
            rc_27_3 = make_xcode(apps_dir, "Xcode_27.3_Release_Candidate.app", "27.3")
            beta_27_4 = make_xcode(apps_dir, "Xcode_27.4_beta_1.app", "27.4")
            os.symlink(beta_27_4, os.path.join(apps_dir, "Xcode_27.4.app"))
            expect_selected(apps_dir, rc_27_3, "exclude beta behind version symlink")

        # 6e. Enforce >= 27.3 floor and reject beta-only >= 27.3
        with tempfile.TemporaryDirectory(prefix="rfm-xcode-selftest-") as apps_dir:
            make_xcode(apps_dir, "Xcode_27.2.app", "27.2")
            beta_27_3 = make_xcode(apps_dir, "Xcode_27.3_Beta_2.app", "27.3")
            os.symlink(beta_27_3, os.path.join(apps_dir, "Xcode_27.3.app"))
            expect_rejected(apps_dir, "reject Xcode < 27.3 and 27.3 beta")

    # Suite 7: .github/workflows/ci.yml change classifier covers the unified DocC catalog
    changes_ns = extract_ci_changes_classifier(ci_workflow_path)
    verification_mode = changes_ns.get("verification_mode")
    expect(callable(verification_mode), "ci.yml Classify changed files must define verification_mode(paths)")
    if callable(verification_mode):
        protocol_docc = "Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md"
        gateway_docc = "Sources/RemoteFoundationModels/Documentation.docc/OpenRouterGuide.md"
        expect(
            verification_mode([protocol_docc]) == "docc",
            "protocol DocC-only changes should select docc mode",
        )
        expect(
            verification_mode([protocol_docc, gateway_docc]) == "docc",
            "multi-article DocC-only changes should select docc mode",
        )
        expect(
            verification_mode([protocol_docc, "Sources/RemoteFoundationModelsOpenAI/OpenAIOptions.swift"]) == "full",
            "mixed DocC + OpenAI Swift changes should select full mode",
        )
        expect(
            verification_mode([gateway_docc, "Sources/RemoteFoundationModelsOpenAICompatible/OpenRouterEndpoint.swift"])
            == "full",
            "mixed DocC + OpenAICompatible Swift changes should select full mode",
        )
        expect(
            verification_mode([protocol_docc, "README.md"]) == "full",
            "mixed DocC + Markdown changes should select full mode",
        )
        expect(
            verification_mode([
                "README.md",
                "README.zh-CN.md",
                "GLOSSARY.md",
                "CONTRIBUTING.md",
                "docs/adr/0011-split-official-core-and-openai-compatible-dialect-extensions.md",
            ])
            == "docs",
            "Markdown-only changes across root and docs/ should select docs mode",
        )
        expect(
            verification_mode([
                ".github/PULL_REQUEST_TEMPLATE.md",
                ".github/ISSUE_TEMPLATE/bug_report.yml",
                ".github/instructions/wire-streaming-review.instructions.md",
            ])
            == "docs",
            "GitHub template and instruction-only changes should select docs mode",
        )
        expect(
            verification_mode(["Sources/RemoteFoundationModelsOpenAICompatible/OpenAI.swift"]) == "full",
            "OpenAICompatible source changes should select full mode",
        )
        expect(
            verification_mode([".spi.yml"]) == "full",
            "Swift Package Index config changes should select full mode",
        )
        expect(
            verification_mode([]) == "full",
            "empty change list should fall back to full mode",
        )

    # Suite 8: scripts/spi-xcode-monitor.py & .github/workflows/spi-xcode-monitor.yml
    spi_workflow_path = os.path.join(root, ".github", "workflows", "spi-xcode-monitor.yml")
    spi_workflow_text = open(spi_workflow_path, encoding="utf-8").read()
    expect(
        "python3 scripts/spi-xcode-monitor.py" in spi_workflow_text and len(spi_workflow_text) < 21000,
        "spi-xcode-monitor.yml must invoke scripts/spi-xcode-monitor.py and stay under GitHub Actions run limits",
    )
    spi_script_path = os.path.join(root, "scripts", "spi-xcode-monitor.py")
    spi_ns = load_python_script_namespace(spi_script_path, "spi_xcode_monitor_self_test")

    expect(
        spi_ns["compare_versions"]((27, 2, 0), (27, 2)) == 0
        and spi_ns["compare_versions"]((27, 1, 9), (27, 2)) < 0
        and spi_ns["compare_versions"]((27, 2, 1), (27, 2)) > 0
        and spi_ns["compare_versions"]((28, 0), (27, 3)) > 0,
        "SPI monitor version comparison must zero-pad tuples accurately",
    )
    expect(
        spi_ns["format_version"]((27, 2, 0)) == "27.2"
        and spi_ns["format_version"]((27, 0, 0)) == "27.0"
        and spi_ns["format_version"]((27, 2, 1)) == "27.2.1",
        "SPI monitor format_version should trim only trailing patch zero",
    )
    expect(
        spi_ns["parse_swift_tools_version"]("// swift-tools-version: 6.4\nimport PackageDescription\n") == (6, 4),
        "parse_swift_tools_version must extract major.minor from Package.swift",
    )

    sample_spi_swift = textwrap.dedent("""
        extension SwiftVersion {
            // static let v6_5: Self = .init(6, 5, 0)
            static let v6_2: Self = .init(6, 2, 0)
            static let v6_3: Self = .init(6, 3, 0)
            static let v6_4: Self = .init(6, 4, 0)
            static var allActive: [Self] {
                [.v6_2, .v6_3, .v6_4] // .v6_5
            }
            var xcodeVersion: String? {
                switch self {
                    case .v6_2: return "Xcode 26.3"
                    case .v6_3: return "Xcode 26.4"
                    case .v6_4: return "Xcode 27.0"
                    default: return nil
                }
            }
        }
    """)
    parsed_active, parsed_decl = spi_ns["parse_spi_swift_version_config"](sample_spi_swift)
    expect(
        parsed_active == [(6, 2), (6, 3), (6, 4)] and parsed_decl.get((6, 4)) == (27, 0),
        f"parse_spi_swift_version_config mismatch: active={parsed_active!r} decl={parsed_decl!r}",
    )

    sample_pkg_html = (
        '<h3>Swift 6.4</h3><ul class="build-results">'
        '<li class="row"><div class="row-labels"><strong>macOS (Xcode)</strong></div>'
        '<div class="results"><div class="succeeded"><a href="/builds/AAA-111">Succeeded</a></div></div></li>'
        '<li class="row"><div class="row-labels"><strong>Linux</strong></div>'
        '<div class="results"><div class="failed"><a href="/builds/BBB-222">Failed</a></div></div></li>'
        '</ul><h3>Footer</h3><li class="row"><div class="row-labels"><strong>iOS</strong></div>'
        '<div class="results"><a href="/builds/CCC-333">Succeeded</a></div></li>'
    )
    parsed_pkg = spi_ns["parse_package_builds_html"](sample_pkg_html)
    expect(
        len(parsed_pkg.get((6, 4), [])) == 1
        and parsed_pkg[(6, 4)][0]["path"] == "/builds/AAA-111"
        and parsed_pkg[(6, 4)][0]["platform"] == "macOS (Xcode)",
        f"parse_package_builds_html must keep only Apple builds in Swift sections: {parsed_pkg!r}",
    )

    sample_monitor_html = (
        '<div class="build-monitor">'
        '<a href="/builds/TRIG-1"><div class="row">'
        '<div class="package-name"><h3>iOS<span> by Author</span></h3></div>'
        '<div class="status other"><span>Triggered</span><small>1 minute ago</small></div>'
        '<div class="reference"><span class="stable">1.0.0</span></div>'
        '<div>Swift 6.4</div><div>iOS</div></div></a>'
        '<a href="/builds/OK-2"><div class="row">'
        '<div class="package-name"><h3>Swift 6.4<span> by Author</span></h3></div>'
        '<div class="status ok"><span>Successful</span><small>5 minutes ago</small></div>'
        '<div class="reference"><span class="beta">1.0.0</span></div>'
        '<div>Swift 6.4</div><div>macOS (Xcode)</div></div></a>'
        '<a href="/builds/PATCH-4"><div class="row">'
        '<div class="package-name"><h3>PkgPatch<span> by Author</span></h3></div>'
        '<div class="status ok"><span>Successful</span><small>5 minutes ago</small></div>'
        '<div>Swift 6.4.1</div><div>iOS</div></div></a>'
        '<a href="/builds/LIN-3"><div class="row">'
        '<div class="package-name"><h3>Pkg<span> by Author</span></h3></div>'
        '<div class="status ok"><span>Successful</span><small>6 minutes ago</small></div>'
        '<div>Swift 6.4</div><div>Linux</div></div></a>'
        '</div>'
    )
    parsed_mon = spi_ns["parse_build_monitor_html"](sample_monitor_html)
    expect(
        len(parsed_mon.get((6, 4), [])) == 2
        and [e["path"] for e in parsed_mon[(6, 4)]] == ["/builds/OK-2", "/builds/PATCH-4"]
        and parsed_mon[(6, 4)][0]["platform"] == "macOS (Xcode)"
        and parsed_mon[(6, 4)][1]["platform"] == "iOS",
        f"parse_build_monitor_html must accept patch Swift versions (6.4.1), skip Triggered/Linux, and ignore package-name collisions: {parsed_mon!r}",
    )

    # Build detail: prefer DEVELOPER_DIR over summary label and ignore Build Log text
    detail_dev_dir = spi_ns["parse_build_detail_html"](
        "<h2>Build Information</h2>"
        "<p><strong>Successful</strong> build of Pkg, with <strong>Swift 6.4.1</strong> for "
        "<strong>macOS (Xcode)</strong> using <strong>Xcode 27.0</strong> on <strong>30 Dec 2026 03:12:39 UTC</strong>.</p>"
        "<h3>Build Command</h3><pre><code>env DEVELOPER_DIR=/Applications/Xcode-27.2.0.app xcrun xcodebuild</code></pre>"
        '<h3>Build Log</h3><pre id="build-log"><code>DEVELOPER_DIR=/Applications/Xcode-99.0.0.app</code></pre>'
    )
    expect(
        detail_dev_dir["xcode_version"] == (27, 2, 0)
        and detail_dev_dir["xcode_source"] == "developer_dir"
        and detail_dev_dir["is_prerelease"] is False
        and detail_dev_dir["swift_version"] == (6, 4, 1)
        and detail_dev_dir["built_at"] == "30 Dec 2026 03:12:39 UTC",
        f"parse_build_detail_html should prefer Build Command DEVELOPER_DIR and stop at Build Log: {detail_dev_dir!r}",
    )

    # Summary label alone must never satisfy authoritative readiness when DEVELOPER_DIR is missing/unparseable
    detail_summary_only_html = (
        "<h2>Build Information</h2>"
        "<p><strong>Successful</strong> build of Pkg, with <strong>Swift 6.4</strong> for "
        "<strong>macOS (Xcode)</strong> using <strong>Xcode 27.3</strong> on <strong>30 Dec 2026 03:12:39 UTC</strong>.</p>"
        "<h3>Build Command</h3><pre><code>env DEVELOPER_DIR=/Applications/Xcode.app xcrun xcodebuild</code></pre>"
    )
    detail_summary_only = spi_ns["parse_build_detail_html"](detail_summary_only_html)
    expect(
        detail_summary_only["xcode_version"] is None
        and detail_summary_only["xcode_source"] is None
        and detail_summary_only["summary_xcode"] == (27, 3),
        f"parse_build_detail_html must reject summary-only Xcode labels for readiness: {detail_summary_only!r}",
    )

    # probe_candidates must accept patch Swift 6.4.1 into (6, 4) bucket and skip summary-only builds
    patch_detail_html = (
        "<h2>Build Information</h2>"
        "<p><strong>Successful</strong> build of Pkg, with <strong>Swift 6.4.1</strong> for "
        "<strong>iOS</strong> using <strong>Xcode 27.2</strong> on <strong>30 Dec 2026 03:12:39 UTC</strong>.</p>"
        "<h3>Build Command</h3><pre><code>env DEVELOPER_DIR=/Applications/Xcode-27.2.0.app xcrun xcodebuild</code></pre>"
    )
    probed = spi_ns["probe_candidates"](
        (6, 4),
        [
            {"platform": "macOS (Xcode)", "path": "/builds/SUMMARY-ONLY", "status": "Successful"},
            {"platform": "iOS", "path": "/builds/PATCH-641", "status": "Successful"},
        ],
        max_samples=2,
        max_probes=4,
        fetcher=lambda url, _max_bytes: detail_summary_only_html if url.endswith("/SUMMARY-ONLY") else patch_detail_html,
    )
    expect(
        len(probed) == 1
        and probed[0]["url"].endswith("/builds/PATCH-641")
        and probed[0]["xcode_version"] == (27, 2, 0),
        f"probe_candidates must reject summary-only builds and accept Swift 6.4.1 for (6, 4): {probed!r}",
    )

    # Mixed-status feed order: a newest Failed 27.0 build followed by two older Successful 27.2 builds
    # must be probed within the 2-sample limit and block readiness.
    mixed_status_monitor_html = (
        '<div class="build-monitor">'
        '<a href="/builds/FAIL-270"><div class="row">'
        '<div class="package-name"><h3>NewestFail<span> by A</span></h3></div>'
        '<div class="status failed"><span>Failed</span><small>1 minute ago</small></div>'
        '<div>Swift 6.4</div><div>iOS</div></div></a>'
        '<a href="/builds/OK-272-A"><div class="row">'
        '<div class="package-name"><h3>OlderOkA<span> by B</span></h3></div>'
        '<div class="status ok"><span>Successful</span><small>2 minutes ago</small></div>'
        '<div>Swift 6.4</div><div>macOS (Xcode)</div></div></a>'
        '<a href="/builds/OK-272-B"><div class="row">'
        '<div class="package-name"><h3>OlderOkB<span> by C</span></h3></div>'
        '<div class="status ok"><span>Successful</span><small>3 minutes ago</small></div>'
        '<div>Swift 6.4</div><div>iOS</div></div></a>'
        '</div>'
    )
    mixed_status_parsed = spi_ns["parse_build_monitor_html"](mixed_status_monitor_html)
    mixed_status_pages = {
        "https://swiftpackageindex.com/builds/FAIL-270": (
            "<h2>Build Information</h2>"
            "<p><strong>Failed</strong> to build NewestFail, with <strong>Swift 6.4</strong> for "
            "<strong>iOS</strong> using <strong>Xcode 27.0</strong> on <strong>30 Dec 2026 03:20:00 UTC</strong>.</p>"
            "<h3>Build Command</h3><pre><code>env DEVELOPER_DIR=/Applications/Xcode-27.0.0.app xcrun xcodebuild</code></pre>"
        ),
        "https://swiftpackageindex.com/builds/OK-272-A": (
            "<h2>Build Information</h2>"
            "<p><strong>Successful</strong> build of OlderOkA, with <strong>Swift 6.4</strong> for "
            "<strong>macOS (Xcode)</strong> using <strong>Xcode 27.2</strong> on <strong>30 Dec 2026 03:19:00 UTC</strong>.</p>"
            "<h3>Build Command</h3><pre><code>env DEVELOPER_DIR=/Applications/Xcode-27.2.0.app xcrun xcodebuild</code></pre>"
        ),
        "https://swiftpackageindex.com/builds/OK-272-B": (
            "<h2>Build Information</h2>"
            "<p><strong>Successful</strong> build of OlderOkB, with <strong>Swift 6.4</strong> for "
            "<strong>iOS</strong> using <strong>Xcode 27.2</strong> on <strong>30 Dec 2026 03:18:00 UTC</strong>.</p>"
            "<h3>Build Command</h3><pre><code>env DEVELOPER_DIR=/Applications/Xcode-27.2.0.app xcrun xcodebuild</code></pre>"
        ),
    }
    mixed_status_obs = spi_ns["collect_observations"](
        [(6, 4)],
        mixed_status_parsed,
        {},
        lambda url, _max_bytes: mixed_status_pages[url],
    )
    mixed_status_eval = spi_ns["evaluate_spi_readiness"]([(6, 4)], mixed_status_obs, {})
    expect(
        mixed_status_obs[(6, 4)] is not None
        and mixed_status_obs[(6, 4)]["xcode_version"] == (27, 0, 0)
        and mixed_status_eval["ready"] is False,
        f"newest Failed 27.0 build must not be skipped behind older Successful 27.2 builds: {mixed_status_obs!r}",
    )

    # Package-only fallback (no /build-monitor samples): a succeeded macOS 27.2 build alongside a
    # failed iOS 27.0 build must retain both platform rows and block readiness.
    pkg_fallback_html = (
        '<h3>Swift 6.4</h3><ul class="build-results">'
        '<li class="row"><div class="row-labels"><strong>macOS (Xcode)</strong></div>'
        '<div class="results"><div class="succeeded"><a href="/builds/PKG-MAC-272">Succeeded</a></div></div></li>'
        '<li class="row"><div class="row-labels"><strong>iOS</strong></div>'
        '<div class="results"><div class="failed"><a href="/builds/PKG-IOS-270">Failed</a></div></div></li>'
        "</ul>"
    )
    pkg_fallback_parsed = spi_ns["parse_package_builds_html"](pkg_fallback_html)
    pkg_fallback_pages = {
        "https://swiftpackageindex.com/builds/PKG-MAC-272": (
            "<h2>Build Information</h2>"
            "<p><strong>Successful</strong> build of Pkg, with <strong>Swift 6.4</strong> for "
            "<strong>macOS (Xcode)</strong> using <strong>Xcode 27.2</strong> on <strong>30 Dec 2026 03:10:00 UTC</strong>.</p>"
            "<h3>Build Command</h3><pre><code>env DEVELOPER_DIR=/Applications/Xcode-27.2.0.app xcrun xcodebuild</code></pre>"
        ),
        "https://swiftpackageindex.com/builds/PKG-IOS-270": (
            "<h2>Build Information</h2>"
            "<p><strong>Failed</strong> to build Pkg, with <strong>Swift 6.4</strong> for "
            "<strong>iOS</strong> using <strong>Xcode 27.0</strong> on <strong>30 Dec 2026 03:15:00 UTC</strong>.</p>"
            "<h3>Build Command</h3><pre><code>env DEVELOPER_DIR=/Applications/Xcode-27.0.0.app xcrun xcodebuild</code></pre>"
        ),
    }
    pkg_fallback_obs = spi_ns["collect_observations"](
        [(6, 4)],
        {},
        pkg_fallback_parsed,
        lambda url, _max_bytes: pkg_fallback_pages[url],
    )
    pkg_fallback_eval = spi_ns["evaluate_spi_readiness"]([(6, 4)], pkg_fallback_obs, {})
    expect(
        pkg_fallback_obs[(6, 4)] is not None
        and pkg_fallback_obs[(6, 4)]["xcode_version"] == (27, 0, 0)
        and len(pkg_fallback_obs[(6, 4)]["samples"]) == 2
        and pkg_fallback_eval["ready"] is False,
        f"package-only fallback must retain failed platform rows and block readiness: {pkg_fallback_obs!r}",
    )

    for prerelease_bundle, expected_ver in (
        ("Xcode-27.3.0-Beta.1.app", (27, 3, 0)),
        ("Xcode-27.2.0-RC.1.app", (27, 2, 0)),
        ("Xcode_27.2_Release_Candidate.app", (27, 2)),
    ):
        detail_pre = spi_ns["parse_build_detail_html"](
            "<h2>Build Information</h2>"
            "<p>Successful build with <strong>Swift 6.4</strong> on <strong>30 Dec 2026 03:12:39 UTC</strong>.</p>"
            f"<h3>Build Command</h3><pre><code>env DEVELOPER_DIR=/Applications/{prerelease_bundle} xcrun swift build</code></pre>"
        )
        expect(
            detail_pre["xcode_version"] == expected_ver and detail_pre["is_prerelease"] is True,
            f"parse_build_detail_html must flag prerelease Xcode bundle {prerelease_bundle}: {detail_pre!r}",
        )
        pre_obs = spi_ns["select_authoritative_observation"](
            [{**detail_pre, "url": "https://swiftpackageindex.com/builds/PRE", "platform": "iOS", "status": "Successful"}],
            [],
        )
        eval_pre = spi_ns["evaluate_spi_readiness"]([(6, 4)], {(6, 4): pre_obs}, {})
        expect(
            eval_pre["ready"] is False,
            f"prerelease bundle {prerelease_bundle} must not mark SPI ready: {eval_pre!r}",
        )

    # Rolling-upgrade safety: mixed 27.2 + 27.0 live samples must pick 27.0 (not ready),
    # even when a newer package build succeeded on 27.2 or live samples include a prerelease build
    sample_27_0 = {
        "xcode_version": (27, 0, 0),
        "is_prerelease": False,
        "bundle_name": "Xcode-27.0.0.app",
        "built_at": "30 Dec 2026 03:10:00 UTC",
        "url": "https://swiftpackageindex.com/builds/OLD",
        "platform": "iOS",
        "status": "Successful",
    }
    sample_27_2 = {
        "xcode_version": (27, 2, 0),
        "is_prerelease": False,
        "bundle_name": "Xcode-27.2.0.app",
        "built_at": "30 Dec 2026 03:12:00 UTC",
        "url": "https://swiftpackageindex.com/builds/NEW",
        "platform": "macOS (Xcode)",
        "status": "Successful",
    }
    sample_27_2_newer_pkg = {
        "xcode_version": (27, 2, 0),
        "is_prerelease": False,
        "bundle_name": "Xcode-27.2.0.app",
        "built_at": "30 Dec 2026 03:15:00 UTC",
        "url": "https://swiftpackageindex.com/builds/PKG-NEW",
        "platform": "macOS (Xcode)",
        "status": "Succeeded",
    }
    sample_27_3 = {
        "xcode_version": (27, 3, 0),
        "is_prerelease": False,
        "bundle_name": "Xcode-27.3.0.app",
        "built_at": "30 Dec 2026 03:15:00 UTC",
        "url": "https://swiftpackageindex.com/builds/NEW273",
        "platform": "macOS (Xcode)",
        "status": "Successful",
    }
    mixed_obs = spi_ns["select_authoritative_observation"]([sample_27_2, sample_27_0], [])
    expect(
        mixed_obs is not None and mixed_obs["xcode_version"] == (27, 0, 0),
        f"mixed live samples must select minimum Xcode version: {mixed_obs!r}",
    )
    mixed_with_newer_pkg = spi_ns["select_authoritative_observation"](
        [sample_27_2, sample_27_0],
        [sample_27_2_newer_pkg],
    )
    expect(
        mixed_with_newer_pkg is not None
        and mixed_with_newer_pkg["xcode_version"] == (27, 0, 0)
        and len(mixed_with_newer_pkg["samples"]) == 3,
        f"newer package build must retain live samples in min-version check: {mixed_with_newer_pkg!r}",
    )
    sample_live_prerelease = {**sample_27_2, "is_prerelease": True, "bundle_name": "Xcode-27.2.0-RC.1.app"}
    newer_pkg_with_live_prerelease = spi_ns["select_authoritative_observation"](
        [sample_live_prerelease],
        [sample_27_2_newer_pkg],
    )
    expect(
        newer_pkg_with_live_prerelease is not None and newer_pkg_with_live_prerelease["is_prerelease"] is True,
        f"newer stable package build must retain live prerelease flag: {newer_pkg_with_live_prerelease!r}",
    )

    # Multi-Swift gating: Swift 6.4 on 27.0 + Swift 6.5 on 27.3 must NOT trigger
    obs_64_old = spi_ns["select_authoritative_observation"]([sample_27_0], [])
    obs_65_new = spi_ns["select_authoritative_observation"]([sample_27_3], [])
    eval_multi_blocked = spi_ns["evaluate_spi_readiness"](
        [(6, 4), (6, 5)],
        {(6, 4): obs_64_old, (6, 5): obs_65_new},
        {(6, 4): (27, 0), (6, 5): (27, 3)},
    )
    expect(
        eval_multi_blocked["ready"] is False,
        f"Swift 6.4 < 27.2 must block readiness even when Swift 6.5 >= 27.2: {eval_multi_blocked!r}",
    )

    # Unconfirmed active toolchain list must preserve diagnostic rows but block readiness
    eval_unconfirmed = spi_ns["evaluate_spi_readiness"](
        [(6, 5)],
        {(6, 5): obs_65_new},
        {},
        active_list_confirmed=False,
    )
    expect(
        eval_unconfirmed["ready"] is False
        and eval_unconfirmed["tvos_ready"] is False
        and len(eval_unconfirmed["rows"]) == 1
        and eval_unconfirmed["rows"][0]["observation"] is not None,
        f"unconfirmed active toolchain list must keep diagnostic observations but block readiness: {eval_unconfirmed!r}",
    )

    # Prerelease Xcode >= 27.2 must NOT trigger
    sample_prerelease = {**sample_27_3, "is_prerelease": True, "bundle_name": "Xcode-27.3.0-Beta.1.app"}
    eval_prerelease = spi_ns["evaluate_spi_readiness"](
        [(6, 4)],
        {(6, 4): spi_ns["select_authoritative_observation"]([sample_prerelease], [])},
        {},
    )
    expect(eval_prerelease["ready"] is False, f"prerelease Xcode must not mark SPI ready: {eval_prerelease!r}")

    # Ready at 27.2 (tvos_ready=False) and ready at 27.3 (tvos_ready=True) + issue rendering
    obs_27_2 = spi_ns["select_authoritative_observation"]([sample_27_2], [sample_27_0])
    eval_27_2 = spi_ns["evaluate_spi_readiness"]([(6, 4)], {(6, 4): obs_27_2}, {(6, 4): (27, 0)})
    expect(
        eval_27_2["ready"] is True and eval_27_2["tvos_ready"] is False,
        f"Xcode 27.2 must be ready with tvos_ready=False: {eval_27_2!r}",
    )
    issue_title, issue_body = spi_ns["render_issue_content"](
        "gaojian1123/RemoteFoundationModels",
        (6, 4),
        eval_27_2,
        [("Sources/RemoteFoundationModelsCore/Bridge/PromptFile.swift", 1)],
    )
    expect(
        "Xcode 27.2" in issue_title
        and spi_ns["ISSUE_MARKER"] in issue_body
        and "still below **27.3**" in issue_body
        and "PromptFile.swift" in issue_body
        and "last recorded SPI build" in issue_body,
        f"rendered 27.2 issue missing expected fields: title={issue_title!r}",
    )

    obs_27_3 = spi_ns["select_authoritative_observation"]([sample_27_3], [sample_27_3])
    eval_27_3 = spi_ns["evaluate_spi_readiness"]([(6, 4)], {(6, 4): obs_27_3}, {(6, 4): (27, 3)})
    expect(
        eval_27_3["ready"] is True and eval_27_3["tvos_ready"] is True,
        f"Xcode 27.3 must be ready with tvos_ready=True: {eval_27_3!r}",
    )
    _, issue_body_273 = spi_ns["render_issue_content"](
        "gaojian1123/RemoteFoundationModels",
        (6, 4),
        eval_27_3,
        [("Sources/RemoteFoundationModelsCore/Bridge/PromptFile.swift", 1)],
    )
    expect(
        "tvOS compatibility build should now succeed too" in issue_body_273,
        "rendered 27.3 issue should note tvOS readiness",
    )

    # Live repo guard scan sanity check (skips gracefully when guards are eventually removed)
    with tempfile.TemporaryDirectory(prefix="rfm-spi-guard-selftest-") as tmp_repo:
        os.makedirs(os.path.join(tmp_repo, "Sources", "A"))
        with open(os.path.join(tmp_repo, "Sources", "A", "One.swift"), "w", encoding="utf-8") as fh:
            fh.write("// #if canImport(FoundationModels, _version: 2.1.14)\n#if canImport(FoundationModels, _version: 2.1.14)\n#endif\n")
        found_guards = spi_ns["find_guard_occurrences"](tmp_repo)
        expect(
            found_guards == [("Sources/A/One.swift", 1)],
            f"find_guard_occurrences must ignore commented directives and count active ones: {found_guards!r}",
        )

    # Deduplication: skip PR entries even if body contains marker, follow Link rel="next", match closed issues
    orig_gh_req = spi_ns["github_request_json"]
    try:
        page1_url = "https://api.github.com/repos/gaojian1123/RemoteFoundationModels/issues?state=all&per_page=100"
        page2_url = "https://api.github.com/repos/gaojian1123/RemoteFoundationModels/issues?state=all&per_page=100&page=2"

        def fake_gh_req(url, token, method="GET", payload=None):
            if url == page1_url:
                return (
                    [
                        {"number": 70, "state": "open", "pull_request": {}, "body": spi_ns["ISSUE_MARKER"]},
                        {"number": 69, "state": "open", "body": "Unrelated issue"},
                    ],
                    {"link": f'<{page1_url}>; rel="prev", <{page2_url}>; rel="next"'},
                )
            if url == page2_url:
                return (
                    [{"number": 68, "state": "closed", "body": f"{spi_ns['ISSUE_MARKER']}\nTracked"}],
                    {},
                )
            raise AssertionError(f"Unexpected GitHub API URL: {url}")

        spi_ns["github_request_json"] = fake_gh_req
        matched_issue = spi_ns["find_existing_monitor_issue"](
            "gaojian1123/RemoteFoundationModels",
            "dummy-token",
            "https://api.github.com",
        )
        expect(
            matched_issue is not None and matched_issue["number"] == 68 and matched_issue["state"] == "closed",
            f"find_existing_monitor_issue must skip PRs, paginate Link headers, and match closed issues: {matched_issue!r}",
        )

        # Fail closed when pagination cap is reached before exhausting issues
        cap_raised = False
        try:
            spi_ns["find_existing_monitor_issue"](
                "gaojian1123/RemoteFoundationModels",
                "dummy-token",
                "https://api.github.com",
                max_pages=1,
            )
        except RuntimeError as exc:
            cap_raised = "pagination cap" in str(exc)
        expect(
            cap_raised,
            "find_existing_monitor_issue must fail closed when pagination cap is reached with more pages remaining",
        )
    finally:
        spi_ns["github_request_json"] = orig_gh_req

    return failures


def swift_files(subdirs):
    found = []
    for sub in subdirs:
        base = os.path.join(repo_root, sub)
        if not os.path.isdir(base):
            continue
        for root, _, files in os.walk(base):
            for name in files:
                if name.endswith(".swift"):
                    found.append(os.path.join(root, name))
    found.sort()
    return found


def rel(path):
    return os.path.relpath(path, repo_root)


t0 = time.perf_counter()
self_test_errors = run_self_tests(repo_root)
self_test_ms = (time.perf_counter() - t0) * 1000.0

if self_test_errors:
    print(f"Static guardrail self-tests FAILED with {len(self_test_errors)} failure(s):", file=sys.stderr)
    for err in self_test_errors:
        print(f"  - {err}", file=sys.stderr)
    sys.exit(1)

if run_mode == "self-test":
    print(f"Static guardrail self-tests PASSED (8 suites, {self_test_ms:.1f}ms).")
    sys.exit(0)

errors = []
all_swift = [os.path.join(repo_root, "Package.swift")] + swift_files(["Sources", "Tests"])

# 1. Zero UIKit / AppKit imports across the entire package
for path in all_swift:
    raw = open(path, encoding="utf-8").read()
    errors.extend(check_platform_isolation(raw, rel(path)))

# 2. Testable-seam discipline: `package` declarations permitted exclusively in the designated seam
#    targets (`RemoteFoundationModelsCore` and `RemoteFoundationModelsOpenAI`), leaf targets strictly
#    `internal`, and `@testable import RemoteFoundationModelsCore` restricted to the 3-file allowlist.
for allowed_rel in sorted(TESTABLE_ALLOWLIST):
    if not os.path.isfile(os.path.join(repo_root, allowed_rel)):
        errors.append(
            f"[testable-seam-allowlist] Allowlisted test file does not exist (remove stale entry): {allowed_rel}"
        )

for path in swift_files(["Tests"]):
    raw = open(path, encoding="utf-8").read()
    errors.extend(check_testable_seam(raw, rel(path), TESTABLE_ALLOWLIST))

sources_root = os.path.join(repo_root, "Sources")
for seam_target in sorted(PACKAGE_VISIBILITY_ALLOWLIST_TARGETS):
    if not os.path.isdir(os.path.join(sources_root, seam_target)):
        errors.append(
            f"[testable-seam-allowlist] Allowlisted package-visibility target does not exist: Sources/{seam_target}"
        )

prod_target_dirs = [
    os.path.join("Sources", name)
    for name in sorted(os.listdir(sources_root))
    if os.path.isdir(os.path.join(sources_root, name)) and name not in TEST_SUPPORT_TARGETS
]
prod_swift = swift_files(prod_target_dirs)

for path in swift_files(["Sources"]):
    raw = open(path, encoding="utf-8").read()
    errors.extend(check_package_visibility(raw, rel(path), PACKAGE_VISIBILITY_ALLOWLIST_TARGETS))

# 3. 800 effective-LOC ceiling (excluding comments and blank lines) for all production Swift targets
for path in prod_swift:
    raw = open(path, encoding="utf-8").read()
    loc = effective_loc(raw)
    if loc > DEFAULT_LOC_CEILING:
        errors.append(
            f"[file-size-ceiling] {rel(path)}: {loc} effective lines (excluding comments and blank lines) exceeds ceiling {DEFAULT_LOC_CEILING}; split into a focused sibling file"
        )

# 4. Zero tracked secret env files
git_dir = os.path.join(repo_root, ".git")
if os.path.exists(git_dir):
    tracked = subprocess.check_output(
        ["git", "-c", f"safe.directory={repo_root}", "-C", repo_root, "ls-files"],
        text=True,
    ).splitlines()
    for p in tracked:
        base = os.path.basename(p)
        if base in (".env", ".env.local", "byok.env", "byok-matrix.env") or base.endswith(".env.local"):
            errors.append(f"[tracked-secret-file] {p}: secret env file must never be committed to git")

# 5. Shell script syntax check
for sh_path in sorted(glob.glob(os.path.join(repo_root, "scripts", "**", "*.sh"), recursive=True)):
    res = subprocess.run(["bash", "-n", sh_path], capture_output=True, text=True)
    if res.returncode != 0:
        msg = (res.stderr or res.stdout).strip().splitlines()[0] if (res.stderr or res.stdout) else "syntax error"
        errors.append(f"[script-syntax] {rel(sh_path)}: {msg}")

if errors:
    print(f"Static lint FAILED with {len(errors)} violation(s):", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    sys.exit(1)

print(f"Static lint PASSED ({len(all_swift)} Swift files checked; self-tests passed in {self_test_ms:.1f}ms).")
PY
}

run_self_test() {
  echo "==> [self-test] Running static guardrail and PR label check self-tests..."
  run_static_python "self-test"
}

run_static_lint() {
  echo "==> [lint] Running self-tests and checking platform isolation, testable-seam allowlist, file-size ceilings, secret files, and script syntax..."
  run_static_python "lint"
}

run_format_lint() {
  echo "==> [format] Running swift format lint --strict..."
  if ! swift format --version >/dev/null 2>&1; then
    echo "FAILED [format]: 'swift format' is not available in the active Swift toolchain (requires Swift 6+)." >&2
    return 1
  fi
  (
    cd "$REPO_ROOT"
    swift format lint --strict -r -p Sources Tests Package.swift
  )
  echo "==> [format] swift-format lint PASSED."
}

check_warnings() {
  local label="$1"
  local log_file="$2"
  local warnings
  warnings="$(run_static_python "check-warnings" "$log_file")"
  if [[ -n "$warnings" ]]; then
    echo "FAILED [$label]: build warning(s) emitted (full log: $log_file):" >&2
    echo "$warnings" >&2
    return 1
  fi
}

run_tests() {
  local log_file
  log_file="$(mktemp -t rfm-test-XXXXXX.log)"
  trap 'rm -f "$log_file"' RETURN

  local args=(test --package-path "$REPO_ROOT" -Xswiftc -warnings-as-errors)
  if [[ -n "$SCRATCH_PATH" ]]; then
    args+=(--scratch-path "$SCRATCH_PATH")
  fi

  echo "==> [test] swift ${args[*]}"
  set +e
  swift "${args[@]}" >"$log_file" 2>&1
  local rc=$?
  set -e

  if [[ $rc -ne 0 ]]; then
    echo "FAILED [test] (exit $rc). Relevant log:" >&2
    grep -E '(error:|✘|FAILED|Test Case.*failed|Issue recorded|failed after)' "$log_file" | tail -n 60 >&2 || true
    echo "--- last 30 lines ---" >&2
    tail -n 30 "$log_file" >&2
    return $rc
  fi

  check_warnings "test" "$log_file"
  grep -E 'Test run with .* passed' "$log_file" || true
  echo "==> [test] PASSED with zero warnings."
}

run_release_build() {
  local log_file
  log_file="$(mktemp -t rfm-release-XXXXXX.log)"
  trap 'rm -f "$log_file"' RETURN

  local args=(build -c release --package-path "$REPO_ROOT" -Xswiftc -warnings-as-errors)
  if [[ -n "$SCRATCH_PATH" ]]; then
    args+=(--scratch-path "$SCRATCH_PATH")
  fi

  echo "==> [release] swift ${args[*]}"
  set +e
  swift "${args[@]}" >"$log_file" 2>&1
  local rc=$?
  set -e

  if [[ $rc -ne 0 ]]; then
    echo "FAILED [release] (exit $rc). Relevant log:" >&2
    grep -E '(error:|warning:)' "$log_file" | tail -n 60 >&2 || true
    return $rc
  fi

  check_warnings "release" "$log_file"
  echo "==> [release] PASSED with zero warnings."
}

run_platform_builds() {
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "==> [platforms] Skipping Apple platform test builds on non-macOS host ($(uname -s))."
    return 0
  fi
  if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "FAILED [platforms]: 'xcodebuild' is not available (requires Xcode 27.3+ on macOS)." >&2
    return 1
  fi

  local platforms_dir
  platforms_dir="$(mktemp -d -t rfm-platforms-XXXXXX)"
  trap 'rm -rf "$platforms_dir"' RETURN

  local platforms=(iOS tvOS visionOS watchOS)
  local platform
  for platform in "${platforms[@]}"; do
    local log_file="$platforms_dir/$platform.log"
    local derived_dir="$platforms_dir/$platform"

    echo "==> [platforms/$platform] xcodebuild build-for-testing (generic/platform=$platform)..."
    set +e
    (
      cd "$REPO_ROOT"
      xcodebuild build-for-testing \
        -scheme RemoteFoundationModels \
        -destination "generic/platform=$platform" \
        -derivedDataPath "$derived_dir" \
        CODE_SIGNING_ALLOWED=NO \
        'OTHER_SWIFT_FLAGS=$(inherited) -warnings-as-errors'
    ) >"$log_file" 2>&1
    local rc=$?
    set -e

    if [[ $rc -ne 0 ]]; then
      echo "FAILED [platforms/$platform] (exit $rc). Relevant log:" >&2
      grep -E '(error:|warning:|BUILD FAILED|Unable to find a destination)' "$log_file" | tail -n 60 >&2 || true
      echo "--- last 30 lines ---" >&2
      tail -n 30 "$log_file" >&2
      return $rc
    fi

    check_warnings "platforms/$platform" "$log_file"
    echo "==> [platforms/$platform] PASSED with zero warnings."
  done

  echo "==> [platforms] PASSED with zero warnings (${platforms[*]})."
}

run_docc() {
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "==> [docc] Skipping DocC verification on non-macOS host ($(uname -s))."
    return 0
  fi
  if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "FAILED [docc]: 'xcodebuild' is not available (requires Xcode 27.2+ on macOS)." >&2
    return 1
  fi

  local docc_dir
  docc_dir="$(mktemp -d -t rfm-docc-XXXXXX)"
  trap 'rm -rf "$docc_dir"' RETURN

  echo "==> [docc] Running xcodebuild docbuild (RemoteFoundationModels) with --warnings-as-errors..."
  set +e
  (
    cd "$REPO_ROOT"
    xcodebuild docbuild \
      -scheme RemoteFoundationModels \
      -destination 'platform=macOS' \
      -derivedDataPath "$docc_dir" \
      -quiet \
      OTHER_DOCC_FLAGS="--warnings-as-errors"
  )
  local rc=$?
  set -e

  if [[ $rc -ne 0 ]]; then
    echo "FAILED [docc] (exit $rc)." >&2
    return $rc
  fi
  echo "==> [docc] PASSED with zero warnings (RemoteFoundationModels)."
}

case "$MODE" in
  self-test)
    run_self_test
    ;;
  lint)
    run_static_lint
    run_format_lint
    ;;
  test)
    run_static_lint
    run_format_lint
    run_tests
    ;;
  release)
    run_static_lint
    run_format_lint
    run_release_build
    ;;
  platforms)
    run_static_lint
    run_format_lint
    run_platform_builds
    ;;
  docc)
    run_docc
    ;;
  all)
    run_static_lint
    run_format_lint
    run_tests
    run_release_build
    run_platform_builds
    run_docc
    ;;
esac
