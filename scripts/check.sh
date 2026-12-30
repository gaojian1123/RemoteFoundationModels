#!/usr/bin/env bash
set -euo pipefail

# Canonical verification & guardrail script for RemoteFoundationModels.
#
# Usage:
#   ./scripts/check.sh [--self-test] [--lint] [--test] [--release] [--platforms] [--docc] [--all] [--clean] [--scratch-path <dir>]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

MODE="all"
SCRATCH_PATH=""
CLEAN_DERIVED_DATA=0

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
    --clean)
      CLEAN_DERIVED_DATA=1
      shift
      ;;
    --scratch-path)
      if [[ -z "${2:-}" ]]; then
        echo "Missing value for --scratch-path" >&2
        exit 1
      fi
      SCRATCH_PATH="$(python3 -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$2")"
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

def strip_comments(source: str, redact_strings: bool = False, doc_comments=None):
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
            if (
                doc_comments is not None
                and not stack
                and not "".join(out).strip()
                and source.startswith("///", i)
                and not source.startswith("////", i)
            ):
                eol = source.find("\n", i)
                if eol == -1:
                    eol = n
                doc_comments.append((lineno, source[i + 3 : eol]))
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


TOP_LEVEL_PUBLIC_TYPE_RE = re.compile(
    r'^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*public\s+(?:final\s+)?'
    r'(?:struct|class|enum|protocol|actor|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)',
    re.MULTILINE,
)
PUBLIC_METHOD_RE = re.compile(
    r'^\s+public\s+func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(',
    re.MULTILINE,
)
LOCAL_DECL_RE = re.compile(
    r'^\s*(?:(?:public|internal|package|fileprivate|private|final|static|class|override|mutating|nonmutating)\s+)*'
    r'(?:struct|class|enum|protocol|actor|typealias|func)\s+([A-Za-z_][A-Za-z0-9_]*)',
    re.MULTILINE,
)
DOCC_SYMBOL_LINK_RE = re.compile(r'``([^`\s]+)``')


def extract_top_level_public_symbols(raw: str):
    code = "\n".join(line for _, line in strip_comments(raw, redact_strings=True))
    return set(TOP_LEVEL_PUBLIC_TYPE_RE.findall(code))


def extract_public_methods(raw: str):
    code = "\n".join(line for _, line in strip_comments(raw, redact_strings=True))
    return set(PUBLIC_METHOD_RE.findall(code))


def extract_local_declared_symbols(raw: str):
    code = "\n".join(line for _, line in strip_comments(raw, redact_strings=True))
    return set(LOCAL_DECL_RE.findall(code))


def check_cross_target_docc_links(raw: str, rel_path: str, foreign_symbols, local_symbols):
    violations = []
    doc_lines = []
    for _ in strip_comments(raw, doc_comments=doc_lines):
        pass
    in_fence = False
    prev_lineno = None
    for lineno, doc in doc_lines:
        if prev_lineno is not None and lineno != prev_lineno + 1:
            in_fence = False
        prev_lineno = lineno
        if doc.strip().startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        for sym_match in DOCC_SYMBOL_LINK_RE.finditer(doc):
            symbol = sym_match.group(1)
            root = re.split(r'[/(\.]', symbol, maxsplit=1)[0]
            if root in foreign_symbols and root not in local_symbols:
                violations.append(
                    f"[docc-cross-target-link] {rel_path}:{lineno}: double-backtick DocC link '``{symbol}``' "
                    f"references a symbol from an upstream internal target; use single backticks '`{symbol}`' "
                    f"or a target-qualified link"
                )
    return violations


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

    # Suite 8: [docc-cross-target-link] catches upstream double-backtick links in non-Core Swift doc comments
    docc_foreign = {"RemoteModelOptions", "RemoteModelError", "OpenAIModelOptions", "listModels"}
    docc_local = {"OpenAIChatCompletionsModel", "LocalShadow"}
    docc_sample = "\n".join([
        "/// Extends ``RemoteModelOptions`` with shared settings.",
        "/// Throws ``RemoteModelError/invalidConfiguration(message:)`` on failure.",
        "/// Same contract as ``listModels(requestTimeout:retryPolicy:maxPages:)``.",
        "/// Extends ``OpenAIModelOptions`` directly.",
        "/// Uses `RemoteModelOptions`, `RemoteModelError`, and `listModels(requestTimeout:retryPolicy:maxPages:)`.",
        "/// Qualified link ``RemoteFoundationModelsCore/RemoteModelOptions`` is allowed.",
        "/// Same-target link ``OpenAIChatCompletionsModel`` and local ``LocalShadow`` are allowed.",
        "/// ```swift",
        "/// // ``RemoteModelOptions`` inside a fenced code block is ignored",
        "/// ```",
        "// Regular comment ``RemoteModelOptions`` is ignored",
        "//// Four-slash regular comment ``RemoteModelOptions`` is ignored",
        'let multiline = """',
        "/// See ``RemoteModelError`` inside a multiline string literal.",
        '"""',
        'let rawMultiline = #"""',
        "/// See ``RemoteModelOptions`` inside a raw multiline string literal.",
        '"""#',
        "/*",
        "/// See ``RemoteModelError`` inside a block comment.",
        "/* nested",
        "/// See ``OpenAIModelOptions`` inside a nested block comment.",
        "*/",
        "*/",
    ])
    docc_hits = check_cross_target_docc_links(
        docc_sample,
        "Sources/RemoteFoundationModelsOpenAICompatible/Sample.swift",
        docc_foreign,
        docc_local,
    )
    expect(
        len(docc_hits) == 4
        and any("Sample.swift:1:" in h for h in docc_hits)
        and any("Sample.swift:2:" in h for h in docc_hits)
        and any("Sample.swift:3:" in h for h in docc_hits)
        and any("Sample.swift:4:" in h for h in docc_hits),
        f"docc-cross-target-link mismatch: {docc_hits}",
    )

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

# 5. Cross-target DocC double-backtick symbol links in non-Core Swift doc comments
core_docc_symbols = set()
for path in swift_files(["Sources/RemoteFoundationModelsCore"]):
    raw = open(path, encoding="utf-8").read()
    core_docc_symbols |= extract_top_level_public_symbols(raw)
    if os.path.basename(path) == "RemoteEndpoint.swift":
        core_docc_symbols |= extract_public_methods(raw)

openai_docc_symbols = set()
for path in swift_files(["Sources/RemoteFoundationModelsOpenAI"]):
    openai_docc_symbols |= extract_top_level_public_symbols(open(path, encoding="utf-8").read())

cross_target_foreign_symbols = {
    "RemoteFoundationModelsOpenAI": core_docc_symbols,
    "RemoteFoundationModelsGemini": core_docc_symbols,
    "RemoteFoundationModelsOpenAICompatible": core_docc_symbols | openai_docc_symbols,
}
for target_name, foreign_syms in cross_target_foreign_symbols.items():
    target_files = swift_files([f"Sources/{target_name}"])
    local_syms = set()
    target_contents = {}
    for path in target_files:
        raw = open(path, encoding="utf-8").read()
        target_contents[path] = raw
        local_syms |= extract_local_declared_symbols(raw)
    for path, raw in target_contents.items():
        errors.extend(check_cross_target_docc_links(raw, rel(path), foreign_syms, local_syms))

# 6. Shell script syntax check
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
  echo "==> [lint] Running self-tests and checking platform isolation, testable-seam allowlist, DocC links, file-size ceilings, secret files, and script syntax..."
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

  local cache_dir="${SCRATCH_PATH:-$REPO_ROOT/.build}/xcode-check/platforms"
  if [[ "$CLEAN_DERIVED_DATA" -eq 1 ]]; then
    rm -rf "$cache_dir"
  fi
  mkdir -p "$cache_dir"

  local logs_dir
  logs_dir="$(mktemp -d -t rfm-platforms-logs-XXXXXX)"
  trap 'rm -rf "$logs_dir"' RETURN

  local platforms=(iOS tvOS visionOS watchOS)
  local platform
  for platform in "${platforms[@]}"; do
    local log_file="$logs_dir/$platform.log"
    local derived_dir="$cache_dir/$platform"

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

  local docc_dir="${SCRATCH_PATH:-$REPO_ROOT/.build}/xcode-check/docc"
  if [[ "$CLEAN_DERIVED_DATA" -eq 1 ]]; then
    rm -rf "$docc_dir"
  fi
  mkdir -p "$docc_dir"

  local log_file
  log_file="$(mktemp -t rfm-docc-XXXXXX.log)"
  trap 'rm -f "$log_file"' RETURN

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
  ) >"$log_file" 2>&1
  local rc=$?
  set -e

  if [[ $rc -ne 0 ]]; then
    echo "FAILED [docc] (exit $rc). Relevant log:" >&2
    grep -E '(error:|warning:|BUILD DOCUMENTATION FAILED|Unable to find a destination)' "$log_file" | tail -n 60 >&2 || true
    echo "--- last 30 lines ---" >&2
    tail -n 30 "$log_file" >&2
    return $rc
  fi

  check_warnings "docc" "$log_file"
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
    run_docc
    run_platform_builds
    ;;
esac
