#!/usr/bin/env bash
set -euo pipefail

# Canonical verification & guardrail script for RemoteFoundationModels.
#
# Usage:
#   ./scripts/check.sh [--lint] [--test] [--release] [--all] [--scratch-path <dir>]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

MODE="all"
SCRATCH_PATH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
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
      sed -n '4,10p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

run_static_lint() {
  echo "==> [lint] Checking platform isolation, testable-seam allowlist, file-size ceilings, secret files, and script syntax..."
  python3 - "$REPO_ROOT" <<'PY'
import glob
import os
import re
import subprocess
import sys

repo_root = sys.argv[1]
errors = []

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

all_swift = [os.path.join(repo_root, "Package.swift")] + swift_files(["Sources", "Tests"])

# 1. Zero UIKit / AppKit imports across the entire package
import_prefix = (
    r'^\s*(?:(?:public|package|internal|fileprivate|private'
    r'|@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?)\s+)*'
    r'import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func|actor)\s+)?'
)
forbidden_import_re = re.compile(import_prefix + r'(?:UIKit|AppKit)\b')
forbidden_canimport_re = re.compile(r'canImport\(\s*(?:UIKit|AppKit)\b')

for path in all_swift:
    raw = open(path, encoding="utf-8").read()
    for lineno, line in enumerate(raw.splitlines(), 1):
        if forbidden_canimport_re.search(line):
            errors.append(f"[platform-isolation] {rel(path)}:{lineno}: UIKit/AppKit are forbidden in RemoteFoundationModels")
    for lineno, code in strip_comments(raw):
        if forbidden_import_re.search(code):
            errors.append(f"[platform-isolation] {rel(path)}:{lineno}: forbidden UIKit/AppKit import")

# 2. Testable-seam discipline: zero `package` declarations in production sources and
#    `@testable import RemoteFoundationModels` restricted to the explicit deep-module allowlist.
testable_allowlist = {
    "Tests/RemoteFoundationModelsTests/BridgedGenerationRequestTests.swift",
    "Tests/RemoteFoundationModelsTests/PreparedGenerationSchemaTests.swift",
    "Tests/RemoteFoundationModelsTests/Shared/EncodedImageCacheTests.swift",
    "Tests/RemoteFoundationModelsTests/Shared/RemoteHTTPClientTests.swift",
}
for allowed_rel in sorted(testable_allowlist):
    if not os.path.isfile(os.path.join(repo_root, allowed_rel)):
        errors.append(
            f"[testable-seam-allowlist] Allowlisted test file does not exist (remove stale entry): {allowed_rel}"
        )

import_attr_or_access = r'(?:public|package|internal|fileprivate|private|@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?)'
import_kind = r'(?:typealias|struct|class|enum|protocol|let|var|func|actor)'
testable_import_re = re.compile(
    r'(?:^|[;{])[ \t]*'
    r'(?:' + import_attr_or_access + r'\s+)*'
    r'(@testable)\s+'
    r'(?:' + import_attr_or_access + r'\s+)*'
    r'import\s+(?:' + import_kind + r'\s+)?'
    r'RemoteFoundationModels\b',
    re.MULTILINE,
)
for path in swift_files(["Tests"]):
    rel_path = rel(path)
    raw = open(path, encoding="utf-8").read()
    joined = "\n".join(code for _, code in strip_comments(raw, redact_strings=True))
    has_testable = False
    for match in testable_import_re.finditer(joined):
        has_testable = True
        if rel_path not in testable_allowlist:
            lineno = joined[:match.start(1)].count("\n") + 1
            errors.append(
                f"[testable-seam-allowlist] {rel_path}:{lineno}: @testable import RemoteFoundationModels is restricted to the deep-module allowlist"
            )
    if rel_path in testable_allowlist and not has_testable:
        errors.append(
            f"[testable-seam-allowlist] {rel_path}: listed in allowlist but does not use @testable import RemoteFoundationModels"
        )

swift_decl_modifiers = (
    r'final|indirect|override|required|convenience|dynamic|lazy|weak|unowned(?:\((?:safe|unsafe)\))?'
    r'|nonisolated(?:\((?:unsafe|nonsending)\))?|isolated|consuming|borrowing|mutating|nonmutating'
    r'|static|class|distributed|open|public|internal|fileprivate|private|actor|async|inout'
)
swift_decl_keywords = (
    r'import|func|var|let|struct|class|enum|protocol|actor|extension|typealias|init|subscript|operator|precedencegroup|macro'
)
package_setter_re = re.compile(r'(\bpackage\s*\(\s*set\s*\))')
package_decl_re = re.compile(
    r'(?:^|[;{])[ \t]*'
    r'(?:(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?|\b(?:' + swift_decl_modifiers + r'))\s+)*'
    r'(\bpackage\b)(?=\s+(?:@[A-Za-z_]|(?:private|fileprivate|internal|public|open)\s*\(\s*set\s*\)|(?:'
    + swift_decl_modifiers + r'|' + swift_decl_keywords + r')(?![A-Za-z0-9_])))',
    re.MULTILINE,
)
prod_swift = swift_files(["Sources/RemoteFoundationModels"])
for path in prod_swift:
    raw = open(path, encoding="utf-8").read()
    joined = "\n".join(code for _, code in strip_comments(raw, redact_strings=True))
    seen_lines = set()
    for pattern in (package_setter_re, package_decl_re):
        for match in pattern.finditer(joined):
            lineno = joined[:match.start(1)].count("\n") + 1
            if lineno not in seen_lines:
                seen_lines.add(lineno)
                errors.append(
                    f"[testable-seam-allowlist] {rel(path)}:{lineno}: use internal instead of package visibility in Sources/RemoteFoundationModels"
                )

# 3. 800 effective-LOC ceiling (excluding comments and blank lines) for non-test production Swift files
DEFAULT_LOC_CEILING = 800
for path in prod_swift:
    raw = open(path, encoding="utf-8").read()
    loc = sum(1 for _, code in strip_comments(raw) if code.strip())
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

print(f"Static lint PASSED ({len(all_swift)} Swift files checked).")
PY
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
  warnings="$(python3 - "$REPO_ROOT" "$log_file" <<'PY'
import os, sys
repo_root, log_path = sys.argv[1:3]
real_root = os.path.realpath(repo_root)
seen = set()
matches = []
with open(log_path, encoding="utf-8", errors="replace") as f:
    for line in f:
        stripped = line.strip()
        is_compiler_warn = ": warning:" in line and (
            repo_root in line or real_root in line or "RemoteFoundationModels" in line
        )
        is_manifest_warn = stripped.startswith("warning:")
        if (is_compiler_warn or is_manifest_warn) and stripped not in seen:
            seen.add(stripped)
            matches.append(stripped)
for m in matches:
    print(m)
PY
)"
  if [[ -n "$warnings" ]]; then
    echo "FAILED [$label]: compiler warning(s) emitted (full log: $log_file):" >&2
    echo "$warnings" >&2
    return 1
  fi
}

run_tests() {
  local log_file
  log_file="$(mktemp -t rfm-test-XXXXXX.log)"
  trap 'rm -f "$log_file"' RETURN

  local args=(test --package-path "$REPO_ROOT")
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

  local args=(build -c release --package-path "$REPO_ROOT")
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

case "$MODE" in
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
  all)
    run_static_lint
    run_format_lint
    run_tests
    run_release_build
    ;;
esac
