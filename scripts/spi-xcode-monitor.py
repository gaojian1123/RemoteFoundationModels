#!/usr/bin/env python3
from __future__ import annotations

from datetime import datetime, timezone
from html.parser import HTMLParser
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request


GUARD_RE = re.compile(
    r"^[ \t]*#(?:else)?if\b[^\n]*\bcanImport\s*\(\s*FoundationModels\s*,\s*_version\s*:\s*2\.1\.14\s*\)",
    re.MULTILINE,
)
SWIFT_TOOLS_RE = re.compile(r"^\s*//\s*swift-tools-version\s*:\s*(\d+)\.(\d+)(?:\.\d+)?", re.MULTILINE)
SWIFT_HEADING_RE = re.compile(r"^Swift\s+(\d+)\.(\d+)(?:\.\d+)?$")
BUILD_PATH_RE = re.compile(r"^/builds/[A-Za-z0-9-]+$")
DEVELOPER_DIR_RE = re.compile(r"""DEVELOPER_DIR=(?:"([^"]+)"|'([^']+)'|(\S+))""")
XCODE_BUNDLE_RE = re.compile(r"\bXcode[-_ ]?(\d+(?:\.\d+)*)(?:[^/]*)?\.app\b", re.IGNORECASE)
PRERELEASE_RE = re.compile(r"(?<![a-z])(?:beta|rc|release[_ -]?candidate)(?![a-z])", re.IGNORECASE)
SUMMARY_SWIFT_RE = re.compile(r"\bwith\s+Swift\s+(\d+(?:\.\d+)+)\b")
SUMMARY_XCODE_RE = re.compile(
    r"\busing\s+Xcode\s+(\d+(?:\.\d+)*)(?:\s+((?:beta|rc|release[_ -]?candidate)\b[^.]*))?",
    re.IGNORECASE,
)
SUMMARY_DATE_RE = re.compile(r"\bon\s+(\d{1,2}\s+[A-Za-z]{3}\s+\d{4}\s+\d{2}:\d{2}:\d{2}\s+UTC)\b")
NEXT_LINK_RE = re.compile(r'<([^>]+)>;\s*rel="next"')

DEFAULT_MIN_SWIFT_VERSION = (6, 4)
TARGET_XCODE_VERSION = (27, 2)
TVOS_XCODE_VERSION = (27, 3)
ISSUE_MARKER = "<!-- spi-xcode-monitor:foundationmodels-2.1.14 -->"
ISSUE_LABELS = ["enhancement", "needs-triage"]

SPI_BASE_URL = "https://swiftpackageindex.com"
SPI_SERVER_SWIFT_VERSION_URL = (
    "https://raw.githubusercontent.com/SwiftPackageIndex/SwiftPackageIndex-Server/"
    "main/Sources/App/Core/SwiftVersion%2BBuild.swift"
)
SPI_SERVER_SWIFT_VERSION_BLOB_URL = (
    "https://github.com/SwiftPackageIndex/SwiftPackageIndex-Server/"
    "blob/main/Sources/App/Core/SwiftVersion+Build.swift"
)
USER_AGENT = "RemoteFoundationModels-SPI-Xcode-Monitor (+https://github.com/gaojian1123/RemoteFoundationModels)"

APPLE_PLATFORMS_PRIORITY = (
    "macOS (Xcode)",
    "iOS",
    "macOS (SPM)",
    "visionOS",
    "watchOS",
    "tvOS",
)
APPLE_PLATFORM_RANK = {name: idx for idx, name in enumerate(APPLE_PLATFORMS_PRIORITY)}
INCOMPLETE_BUILD_STATUSES = {"triggered", "pending", "infrastructureerror", "infrastructure error"}
BUILD_DETAIL_MAX_BYTES = 65536
MAX_MONITOR_SAMPLES_PER_SWIFT = 2
MAX_MONITOR_CANDIDATES_TO_PROBE = 6
MAX_PACKAGE_CANDIDATES_TO_PROBE = 18
MAX_ISSUE_PAGES = 50


def parse_version(raw: str) -> tuple[int, ...]:
    parts = tuple(int(p) for p in raw.strip().split("."))
    if not parts:
        raise ValueError(f"Empty version string: {raw!r}")
    return parts


def compare_versions(a: tuple[int, ...], b: tuple[int, ...]) -> int:
    width = max(len(a), len(b))
    pa = a + (0,) * (width - len(a))
    pb = b + (0,) * (width - len(b))
    return (pa > pb) - (pa < pb)


def format_version(ver: tuple[int, ...]) -> str:
    parts = list(ver)
    while len(parts) > 2 and parts[-1] == 0:
        parts.pop()
    return ".".join(str(p) for p in parts)


def parse_utc_timestamp(raw: str | None) -> datetime | None:
    if not raw:
        return None
    try:
        return datetime.strptime(raw.strip(), "%d %b %Y %H:%M:%S UTC").replace(tzinfo=timezone.utc)
    except ValueError:
        return None


def parse_swift_tools_version(package_swift_text: str) -> tuple[int, int]:
    match = SWIFT_TOOLS_RE.search(package_swift_text)
    if not match:
        return DEFAULT_MIN_SWIFT_VERSION
    return (int(match.group(1)), int(match.group(2)))


def find_guard_occurrences(repo_root: str) -> list[tuple[str, int]]:
    hits = []
    for subdir in ("Sources", "Tests"):
        base = os.path.join(repo_root, subdir)
        if not os.path.isdir(base):
            continue
        for root, _, files in os.walk(base):
            for name in files:
                if not name.endswith(".swift"):
                    continue
                full_path = os.path.join(root, name)
                with open(full_path, encoding="utf-8") as fh:
                    count = len(GUARD_RE.findall(fh.read()))
                if count > 0:
                    rel_path = os.path.relpath(full_path, repo_root).replace(os.sep, "/")
                    hits.append((rel_path, count))
    hits.sort()
    return hits


def strip_swift_comments(source: str) -> str:
    out = []
    i = 0
    n = len(source)
    block_depth = 0
    in_string = False
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""
        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                i += 2
            else:
                if ch == "\n":
                    out.append("\n")
                i += 1
        elif in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(nxt)
                i += 2
            else:
                if ch == '"':
                    in_string = False
                i += 1
        else:
            if ch == "/" and nxt == "/":
                i += 2
                while i < n and source[i] != "\n":
                    i += 1
            elif ch == "/" and nxt == "*":
                block_depth = 1
                i += 2
            else:
                if ch == '"':
                    in_string = True
                out.append(ch)
                i += 1
    return "".join(out)


def extract_brace_block(source: str, start_pos: int) -> str:
    open_idx = source.find("{", start_pos)
    if open_idx < 0:
        return ""
    depth = 0
    for idx in range(open_idx, len(source)):
        ch = source[idx]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return source[open_idx + 1 : idx]
    return ""


def resolve_swift_version_symbol(symbol: str, defs: dict[str, tuple[int, int]]) -> tuple[int, int] | None:
    if symbol in defs:
        return defs[symbol]
    match = re.fullmatch(r"v(\d+)_(\d+)", symbol)
    if match:
        return (int(match.group(1)), int(match.group(2)))
    return None


def parse_spi_swift_version_config(
    swift_source: str,
) -> tuple[list[tuple[int, int]], dict[tuple[int, int], tuple[int, ...]]]:
    cleaned = strip_swift_comments(swift_source)
    defs: dict[str, tuple[int, int]] = {}
    for match in re.finditer(
        r"static\s+let\s+(v\w+)\b[^=\n]*=\s*(?:SwiftVersion)?(?:\.init)?\s*\(\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*\d+)?\s*\)",
        cleaned,
    ):
        defs[match.group(1)] = (int(match.group(2)), int(match.group(3)))

    active: list[tuple[int, int]] = []
    active_match = re.search(r"static\s+var\s+allActive\b", cleaned)
    if active_match:
        block = extract_brace_block(cleaned, active_match.end())
        for sym_match in re.finditer(r"\.(v\w+)\b", block):
            ver = resolve_swift_version_symbol(sym_match.group(1), defs)
            if ver is not None and ver not in active:
                active.append(ver)

    declared_xcode: dict[tuple[int, int], tuple[int, ...]] = {}
    xcode_match = re.search(r"\bvar\s+xcodeVersion\b", cleaned)
    if xcode_match:
        block = extract_brace_block(cleaned, xcode_match.end())
        for case_match in re.finditer(
            r"case\s+\.(v\w+)\s*:\s*return\s+\"Xcode\s+(\d+(?:\.\d+)*)[^\"]*\"",
            block,
        ):
            ver = resolve_swift_version_symbol(case_match.group(1), defs)
            if ver is not None:
                declared_xcode[ver] = parse_version(case_match.group(2))

    active.sort()
    return active, declared_xcode


class PackageBuildsParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.builds_by_swift: dict[tuple[int, int], list[dict]] = {}
        self.current_swift: tuple[int, int] | None = None
        self._in_h3 = False
        self._h3_buf: list[str] = []
        self._in_row = False
        self._row_depth = 0
        self._row_labels_depth = 0
        self._results_depth = 0
        self._in_platform_strong = False
        self._platform_buf: list[str] = []
        self._row_platform: str | None = None
        self._row_links: list[tuple[str, str]] = []
        self._current_link_href: str | None = None
        self._link_buf: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]):
        attr_map = dict(attrs)
        classes = set((attr_map.get("class") or "").split())

        if tag == "h3" and not self._in_row:
            self._in_h3 = True
            self._h3_buf = []
            return

        if tag == "li" and "row" in classes and self.current_swift is not None and not self._in_row:
            self._in_row = True
            self._row_depth = 1
            self._row_labels_depth = 0
            self._results_depth = 0
            self._row_platform = None
            self._row_links = []
            return

        if not self._in_row:
            return

        if tag == "li":
            self._row_depth += 1
        elif tag == "div":
            if self._row_labels_depth > 0:
                self._row_labels_depth += 1
            elif "row-labels" in classes:
                self._row_labels_depth = 1
            if self._results_depth > 0:
                self._results_depth += 1
            elif "results" in classes:
                self._results_depth = 1
        elif tag == "strong" and self._row_labels_depth > 0:
            self._in_platform_strong = True
            self._platform_buf = []
        elif tag == "a" and self._results_depth > 0:
            href = (attr_map.get("href") or "").strip()
            if BUILD_PATH_RE.fullmatch(href):
                self._current_link_href = href
                self._link_buf = []

    def handle_endtag(self, tag: str):
        if tag == "h3" and self._in_h3:
            self._in_h3 = False
            text = "".join(self._h3_buf).strip()
            match = SWIFT_HEADING_RE.fullmatch(text)
            if match:
                self.current_swift = (int(match.group(1)), int(match.group(2)))
                self.builds_by_swift.setdefault(self.current_swift, [])
            else:
                self.current_swift = None
            return

        if not self._in_row:
            return

        if tag == "strong" and self._in_platform_strong:
            self._in_platform_strong = False
            self._row_platform = "".join(self._platform_buf).strip()
        elif tag == "a" and self._current_link_href is not None:
            status = "".join(self._link_buf).strip()
            self._row_links.append((self._current_link_href, status))
            self._current_link_href = None
        elif tag == "div":
            if self._row_labels_depth > 0:
                self._row_labels_depth -= 1
            if self._results_depth > 0:
                self._results_depth -= 1
        elif tag == "li":
            self._row_depth -= 1
            if self._row_depth == 0:
                if (
                    self.current_swift is not None
                    and self._row_platform in APPLE_PLATFORM_RANK
                    and self._row_links
                ):
                    bucket = self.builds_by_swift.setdefault(self.current_swift, [])
                    for href, status in self._row_links:
                        if status.casefold() in INCOMPLETE_BUILD_STATUSES:
                            continue
                        bucket.append({
                            "platform": self._row_platform,
                            "path": href,
                            "status": status,
                        })
                self._in_row = False

    def handle_data(self, data: str):
        if self._in_h3:
            self._h3_buf.append(data)
        elif self._in_platform_strong:
            self._platform_buf.append(data)
        elif self._current_link_href is not None:
            self._link_buf.append(data)


def parse_package_builds_html(html_text: str) -> dict[tuple[int, int], list[dict]]:
    parser = PackageBuildsParser()
    parser.feed(html_text)
    parser.close()
    return parser.builds_by_swift


class BuildMonitorParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.builds_by_swift: dict[tuple[int, int], list[dict]] = {}
        self._monitor_depth = 0
        self._current_href: str | None = None
        self._in_row = False
        self._row_depth = 0
        self._ignored_depth = 0
        self._status_depth = 0
        self._in_status_span = False
        self._status_buf: list[str] = []
        self._row_status: str | None = None
        self._plain_div_depth = 0
        self._plain_div_buf: list[str] = []
        self._row_swift: tuple[int, int] | None = None
        self._row_platform: str | None = None

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]):
        attr_map = dict(attrs)
        classes = set((attr_map.get("class") or "").split())

        if self._monitor_depth == 0:
            if tag == "div" and "build-monitor" in classes:
                self._monitor_depth = 1
            return

        if tag == "div":
            self._monitor_depth += 1

        if tag == "a" and self._current_href is None:
            href = (attr_map.get("href") or "").strip()
            if BUILD_PATH_RE.fullmatch(href):
                self._current_href = href
                self._in_row = False
                self._row_depth = 0
                self._ignored_depth = 0
                self._status_depth = 0
                self._in_status_span = False
                self._row_status = None
                self._plain_div_depth = 0
                self._row_swift = None
                self._row_platform = None
            return

        if self._current_href is None:
            return

        if tag == "div":
            if not self._in_row:
                if "row" in classes:
                    self._in_row = True
                    self._row_depth = 1
                return
            self._row_depth += 1
            if self._ignored_depth > 0:
                self._ignored_depth += 1
            elif self._status_depth > 0:
                self._status_depth += 1
            elif self._plain_div_depth > 0:
                self._plain_div_depth += 1
            elif "package-name" in classes or "reference" in classes:
                self._ignored_depth = 1
            elif "status" in classes:
                self._status_depth = 1
            else:
                self._plain_div_depth = 1
                self._plain_div_buf = []
        elif tag == "span" and self._status_depth > 0 and self._row_status is None:
            self._in_status_span = True
            self._status_buf = []

    def handle_endtag(self, tag: str):
        if self._monitor_depth == 0:
            return

        if tag == "span" and self._in_status_span:
            self._in_status_span = False
            self._row_status = "".join(self._status_buf).strip()
        elif tag == "div":
            if self._current_href is not None and self._in_row:
                if self._ignored_depth > 0:
                    self._ignored_depth -= 1
                elif self._status_depth > 0:
                    self._status_depth -= 1
                elif self._plain_div_depth > 0:
                    self._plain_div_depth -= 1
                    if self._plain_div_depth == 0:
                        text = "".join(self._plain_div_buf).strip()
                        swift_match = SWIFT_HEADING_RE.fullmatch(text)
                        if swift_match:
                            self._row_swift = (int(swift_match.group(1)), int(swift_match.group(2)))
                        elif text in APPLE_PLATFORM_RANK:
                            self._row_platform = text
                self._row_depth -= 1
                if self._row_depth == 0:
                    self._in_row = False
            self._monitor_depth -= 1
        elif tag == "a" and self._current_href is not None:
            status = (self._row_status or "").strip()
            if (
                self._row_swift is not None
                and self._row_platform in APPLE_PLATFORM_RANK
                and status
                and status.casefold() not in INCOMPLETE_BUILD_STATUSES
            ):
                self.builds_by_swift.setdefault(self._row_swift, []).append({
                    "platform": self._row_platform,
                    "path": self._current_href,
                    "status": status,
                })
            self._current_href = None

    def handle_data(self, data: str):
        if self._in_status_span:
            self._status_buf.append(data)
        elif self._plain_div_depth > 0:
            self._plain_div_buf.append(data)


def parse_build_monitor_html(html_text: str) -> dict[tuple[int, int], list[dict]]:
    parser = BuildMonitorParser()
    parser.feed(html_text)
    parser.close()
    return parser.builds_by_swift


class BuildDetailParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.summary_text = ""
        self.command_text = ""
        self._stop = False
        self._heading_tag: str | None = None
        self._heading_buf: list[str] = []
        self._expect_summary_p = False
        self._in_summary_p = False
        self._summary_buf: list[str] = []
        self._expect_command_pre = False
        self._in_command_pre = False
        self._command_buf: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]):
        if self._stop:
            return
        attr_map = dict(attrs)
        if tag == "pre" and attr_map.get("id") == "build-log":
            self._stop = True
            return
        if tag in ("h2", "h3"):
            self._heading_tag = tag
            self._heading_buf = []
            self._expect_summary_p = False
            self._expect_command_pre = False
        elif tag == "p" and self._expect_summary_p:
            self._in_summary_p = True
            self._summary_buf = []
            self._expect_summary_p = False
        elif tag == "pre" and self._expect_command_pre:
            self._in_command_pre = True
            self._command_buf = []
            self._expect_command_pre = False

    def handle_endtag(self, tag: str):
        if self._stop:
            return
        if tag == self._heading_tag:
            heading = "".join(self._heading_buf).strip()
            self._heading_tag = None
            if tag == "h2" and heading == "Build Information" and not self.summary_text:
                self._expect_summary_p = True
            elif tag == "h3" and heading == "Build Command" and not self.command_text:
                self._expect_command_pre = True
            elif tag == "h3" and heading == "Build Log":
                self._stop = True
        elif tag == "p" and self._in_summary_p:
            self._in_summary_p = False
            self.summary_text = " ".join("".join(self._summary_buf).split())
        elif tag == "pre" and self._in_command_pre:
            self._in_command_pre = False
            self.command_text = "".join(self._command_buf).strip()

    def handle_data(self, data: str):
        if self._stop:
            return
        if self._heading_tag is not None:
            self._heading_buf.append(data)
        elif self._in_summary_p:
            self._summary_buf.append(data)
        elif self._in_command_pre:
            self._command_buf.append(data)


def parse_build_detail_html(html_text: str) -> dict:
    parser = BuildDetailParser()
    parser.feed(html_text)
    parser.close()

    developer_dir = None
    bundle_name = None
    dev_dir_version = None
    dev_dir_is_prerelease = False
    dev_match = DEVELOPER_DIR_RE.search(parser.command_text)
    if dev_match:
        developer_dir = dev_match.group(1) or dev_match.group(2) or dev_match.group(3)
        bundle_match = XCODE_BUNDLE_RE.search(os.path.basename(developer_dir.rstrip("/")))
        if bundle_match:
            bundle_name = bundle_match.group(0)
            dev_dir_version = parse_version(bundle_match.group(1))
            dev_dir_is_prerelease = bool(PRERELEASE_RE.search(bundle_name))

    summary_swift = None
    swift_match = SUMMARY_SWIFT_RE.search(parser.summary_text)
    if swift_match:
        summary_swift = parse_version(swift_match.group(1))

    summary_xcode = None
    summary_is_prerelease = False
    xcode_match = SUMMARY_XCODE_RE.search(parser.summary_text)
    if xcode_match:
        summary_xcode = parse_version(xcode_match.group(1))
        summary_is_prerelease = bool(xcode_match.group(2))

    built_at = None
    date_match = SUMMARY_DATE_RE.search(parser.summary_text)
    if date_match:
        built_at = date_match.group(1)

    # SPI's summary "using Xcode X.Y" label comes from SwiftVersion.xcodeVersion rather than
    # the recorded build toolchain; require a parsed DEVELOPER_DIR version for readiness.
    if dev_dir_version is not None:
        xcode_version = dev_dir_version
        xcode_source = "developer_dir"
        is_prerelease = dev_dir_is_prerelease
    else:
        xcode_version = None
        xcode_source = None
        is_prerelease = False

    return {
        "xcode_version": xcode_version,
        "xcode_source": xcode_source,
        "developer_dir": developer_dir,
        "bundle_name": bundle_name,
        "summary_xcode": summary_xcode,
        "summary_is_prerelease": summary_is_prerelease,
        "swift_version": summary_swift,
        "built_at": built_at,
        "is_prerelease": is_prerelease,
    }


def fetch_text(url: str, max_bytes: int | None = None, headers: dict[str, str] | None = None) -> str:
    req_headers = {"User-Agent": USER_AGENT}
    if headers:
        req_headers.update(headers)
    last_error: Exception | None = None
    for attempt in range(3):
        req = urllib.request.Request(url, headers=req_headers)
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                raw = resp.read(max_bytes) if max_bytes is not None else resp.read()
                return raw.decode("utf-8", errors="replace")
        except urllib.error.HTTPError as exc:
            last_error = RuntimeError(f"HTTP {exc.code} for {url}")
            if exc.code not in (429, 500, 502, 503, 504) or attempt == 2:
                raise last_error from None
        except (urllib.error.URLError, TimeoutError) as exc:
            reason = getattr(exc, "reason", exc)
            last_error = RuntimeError(f"Network error for {url}: {reason}")
            if attempt == 2:
                raise last_error from None
        time.sleep(2 ** (attempt + 1))
    raise last_error or RuntimeError(f"Failed to fetch {url}")


def probe_candidates(
    swift_version: tuple[int, int],
    candidates: list[dict],
    max_samples: int,
    max_probes: int,
    fetcher,
) -> list[dict]:
    samples = []
    seen_paths = set()
    probes = 0
    for entry in candidates:
        if len(samples) >= max_samples or probes >= max_probes:
            break
        path = entry["path"]
        if path in seen_paths or not BUILD_PATH_RE.fullmatch(path):
            continue
        seen_paths.add(path)
        probes += 1
        url = f"{SPI_BASE_URL}{path}"
        try:
            detail_html = fetcher(url, BUILD_DETAIL_MAX_BYTES)
        except Exception as exc:
            print(f"::warning::Failed to fetch SPI build detail {url}: {exc}", file=sys.stderr)
            continue
        detail = parse_build_detail_html(detail_html)
        if detail["xcode_version"] is None:
            continue
        if (
            detail["swift_version"] is not None
            and detail["swift_version"][:2] != swift_version[:2]
        ):
            continue
        samples.append({
            **detail,
            "url": url,
            "platform": entry["platform"],
            "status": entry["status"],
        })
    return samples


def select_authoritative_observation(
    monitor_samples: list[dict],
    package_samples: list[dict],
) -> dict | None:
    pkg_latest = None
    if package_samples:
        pkg_latest = package_samples[0]
        pkg_latest_time = parse_utc_timestamp(pkg_latest.get("built_at"))
        for sample in package_samples[1:]:
            sample_time = parse_utc_timestamp(sample.get("built_at"))
            if sample_time is not None and (pkg_latest_time is None or sample_time > pkg_latest_time):
                pkg_latest = sample
                pkg_latest_time = sample_time

    if monitor_samples:
        monitor_times = [parse_utc_timestamp(s.get("built_at")) for s in monitor_samples]
        valid_monitor_times = [t for t in monitor_times if t is not None]
        max_monitor_time = max(valid_monitor_times) if valid_monitor_times else None

        effective: list[tuple[dict, str]] = []
        seen_urls: set[str | None] = set()
        if max_monitor_time is not None:
            for sample in package_samples:
                pkg_time = parse_utc_timestamp(sample.get("built_at"))
                if pkg_time is not None and pkg_time > max_monitor_time and sample.get("url") not in seen_urls:
                    effective.append((sample, "package_builds"))
                    seen_urls.add(sample.get("url"))
        for sample in monitor_samples:
            if sample.get("url") not in seen_urls:
                effective.append((sample, "build_monitor"))
                seen_urls.add(sample.get("url"))
    elif package_samples:
        effective = []
        seen_urls = set()
        for sample in package_samples:
            if sample.get("url") not in seen_urls:
                effective.append((sample, "package_builds"))
                seen_urls.add(sample.get("url"))
    else:
        return None

    # Pick the lowest observed Xcode version across all retained samples so a half-upgraded
    # builder fleet cannot trigger prematurely.
    min_sample, min_origin = effective[0]
    for sample, sample_origin in effective[1:]:
        if compare_versions(sample["xcode_version"], min_sample["xcode_version"]) < 0:
            min_sample, min_origin = sample, sample_origin
    return {
        "xcode_version": min_sample["xcode_version"],
        "is_prerelease": any(s["is_prerelease"] for s, _ in effective),
        "origin": min_origin,
        "sample": min_sample,
        "samples": [s for s, _ in effective],
        "package_sample": pkg_latest,
    }


def collect_observations(
    active_swift_versions: list[tuple[int, int]],
    monitor_builds: dict[tuple[int, int], list[dict]],
    package_builds: dict[tuple[int, int], list[dict]],
    fetcher,
) -> dict[tuple[int, int], dict | None]:
    observations: dict[tuple[int, int], dict | None] = {}
    for sv in active_swift_versions:
        # Preserve SPI's newest-first /build-monitor feed order regardless of build outcome
        # so recent completed failures on older builders are never pushed behind older successes.
        mon_candidates = list(monitor_builds.get(sv, []))
        # Probe all completed Apple platform rows for the package regardless of outcome so
        # package-only fallback checks cannot miss a failed platform built on an older Xcode.
        pkg_candidates = sorted(
            package_builds.get(sv, []),
            key=lambda item: APPLE_PLATFORM_RANK.get(item["platform"], 99),
        )
        mon_samples = probe_candidates(
            sv,
            mon_candidates,
            MAX_MONITOR_SAMPLES_PER_SWIFT,
            MAX_MONITOR_CANDIDATES_TO_PROBE,
            fetcher,
        )
        pkg_samples = probe_candidates(
            sv,
            pkg_candidates,
            len(pkg_candidates),
            MAX_PACKAGE_CANDIDATES_TO_PROBE,
            fetcher,
        )
        observations[sv] = select_authoritative_observation(mon_samples, pkg_samples)
    return observations


def evaluate_spi_readiness(
    active_swift_versions: list[tuple[int, int]],
    observations: dict[tuple[int, int], dict | None],
    declared_xcode: dict[tuple[int, int], tuple[int, ...]],
    target_xcode: tuple[int, ...] = TARGET_XCODE_VERSION,
    tvos_xcode: tuple[int, ...] = TVOS_XCODE_VERSION,
    active_list_confirmed: bool = True,
) -> dict:
    if not active_swift_versions:
        return {
            "ready": False,
            "tvos_ready": False,
            "all_unresolved": True,
            "min_xcode": None,
            "reason": "No active Swift versions >= package swift-tools-version were discovered.",
            "rows": [],
        }

    rows = []
    unresolved = 0
    min_xcode: tuple[int, ...] | None = None
    all_meet_target = True
    all_meet_tvos = True

    for sv in sorted(active_swift_versions):
        obs = observations.get(sv)
        decl = declared_xcode.get(sv)
        if obs is None:
            unresolved += 1
            all_meet_target = False
            all_meet_tvos = False
            rows.append({
                "swift": sv,
                "observation": None,
                "declared_xcode": decl,
                "meets_target": False,
                "meets_tvos": False,
            })
            continue

        ver = obs["xcode_version"]
        is_prerelease = obs["is_prerelease"]
        meets_target = (not is_prerelease) and compare_versions(ver, target_xcode) >= 0
        meets_tvos = (not is_prerelease) and compare_versions(ver, tvos_xcode) >= 0
        if not meets_target:
            all_meet_target = False
        if not meets_tvos:
            all_meet_tvos = False
        if min_xcode is None or compare_versions(ver, min_xcode) < 0:
            min_xcode = ver
        rows.append({
            "swift": sv,
            "observation": obs,
            "declared_xcode": decl,
            "meets_target": meets_target,
            "meets_tvos": meets_tvos,
        })

    all_unresolved = unresolved == len(active_swift_versions)
    if all_unresolved:
        reason = "Could not observe an Xcode version for any active Swift >= package floor."
    elif not active_list_confirmed:
        reason = (
            "Active Swift version list could not be confirmed from SPI SwiftVersion+Build.swift; "
            "blocking issue creation (diagnostics only)."
        )
    elif unresolved > 0:
        reason = f"Waiting for completed Apple builds on {unresolved} active Swift version(s)."
    elif not all_meet_target:
        reason = (
            f"SPI still has active Swift >= {format_version(min(active_swift_versions))} "
            f"builds below stable Xcode {format_version(target_xcode)}."
        )
    else:
        reason = (
            f"All active SPI Swift >= {format_version(min(active_swift_versions))} "
            f"Apple builds now use Xcode >= {format_version(target_xcode)} "
            f"(minimum observed: Xcode {format_version(min_xcode)})."
        )

    return {
        "ready": active_list_confirmed and (not all_unresolved) and unresolved == 0 and all_meet_target,
        "tvos_ready": active_list_confirmed and (not all_unresolved) and unresolved == 0 and all_meet_tvos,
        "all_unresolved": all_unresolved,
        "active_list_confirmed": active_list_confirmed,
        "min_xcode": min_xcode,
        "reason": reason,
        "rows": rows,
    }


def render_issue_content(
    repo: str,
    min_swift: tuple[int, int],
    evaluation: dict,
    guard_occurrences: list[tuple[str, int]],
) -> tuple[str, str]:
    min_xcode_str = format_version(evaluation["min_xcode"])
    title = (
        f"Remove #if canImport(FoundationModels, _version: 2.1.14) guards "
        f"(SPI now uses Xcode {min_xcode_str})"
    )
    package_builds_url = f"{SPI_BASE_URL}/{repo}/builds"
    total_matches = sum(count for _, count in guard_occurrences)
    total_files = len(guard_occurrences)

    if evaluation["tvos_ready"]:
        tvos_note = (
            f"> **tvOS note:** All observed SPI Xcode versions are also **>= {format_version(TVOS_XCODE_VERSION)}** "
            f"(minimum observed: `Xcode {min_xcode_str}`), so SPI's tvOS compatibility build should now succeed too."
        )
    else:
        tvos_note = (
            f"> **tvOS note:** Minimum observed SPI Xcode (`Xcode {min_xcode_str}`) is still below "
            f"**{format_version(TVOS_XCODE_VERSION)}**. Removing `#if canImport(FoundationModels, _version: 2.1.14)` "
            f"is safe for iOS/macOS/visionOS/watchOS/DocC, while SPI's tvOS build will continue to require Xcode {format_version(TVOS_XCODE_VERSION)}+."
        )

    table_lines = [
        "| Swift | Observed Xcode | Evidence | Build Date (UTC) | SPI-Server Label |",
        "|---|---|---|---|---|",
    ]
    stale_package_notes = []
    for row in evaluation["rows"]:
        sv_str = format_version(row["swift"])
        obs = row["observation"]
        sample = obs["sample"]
        obs_ver = f"Xcode {format_version(obs['xcode_version'])}"
        if sample.get("bundle_name"):
            obs_ver += f" (`{sample['bundle_name']}`)"
        origin_label = "SPI build-monitor" if obs["origin"] == "build_monitor" else "Package builds"
        evidence_link = f"[{origin_label} — {sample['platform']}]({sample['url']})"
        built_at = sample.get("built_at") or "unknown"
        decl = f"Xcode {format_version(row['declared_xcode'])}" if row["declared_xcode"] else "n/a"
        table_lines.append(f"| Swift {sv_str} | {obs_ver} | {evidence_link} | {built_at} | {decl} |")

        pkg = obs.get("package_sample")
        if (
            obs["origin"] == "build_monitor"
            and pkg is not None
            and compare_versions(pkg["xcode_version"], TARGET_XCODE_VERSION) < 0
        ):
            pkg_ver = format_version(pkg["xcode_version"])
            pkg_date = pkg.get("built_at") or "unknown date"
            stale_package_notes.append(
                f"- Swift {sv_str}: the package's last recorded SPI build ([{pkg['platform']}]({pkg['url']})) "
                f"ran on Xcode {pkg_ver} ({pkg_date}); SPI will rebuild with Xcode {format_version(obs['xcode_version'])} "
                f"on the next push or release."
            )

    guard_lines = [f"- `{path}` ({count})" for path, count in guard_occurrences]

    sections = [
        ISSUE_MARKER,
        "## Summary",
        "",
        (
            f"Swift Package Index now builds all active Swift {format_version(min_swift)}+ Apple toolchains with "
            f"**Xcode >= {format_version(TARGET_XCODE_VERSION)}** (minimum observed: **Xcode {min_xcode_str}**), "
            f"which includes the OS 27.2 `FoundationModels` SDK (`_version: 2.1.14`)."
        ),
        "",
        (
            "The `#if canImport(FoundationModels, _version: 2.1.14)` compatibility guards originally added for "
            "SPI's Xcode 27.0 builders (`a36cb13`) can now be removed."
        ),
        "",
        tvos_note,
        "",
        "## SPI Evidence",
        "",
        *table_lines,
        "",
        (
            f"References: [Package SPI builds]({package_builds_url}) · "
            f"[SPI build-monitor]({SPI_BASE_URL}/build-monitor) · "
            f"[SPI `SwiftVersion+Build.swift`]({SPI_SERVER_SWIFT_VERSION_BLOB_URL})"
        ),
    ]
    if stale_package_notes:
        sections.extend(["", *stale_package_notes])

    sections.extend([
        "",
        f"## Remaining `#if canImport(FoundationModels, _version: 2.1.14)` Guards ({total_matches} in {total_files} files)",
        "",
        *guard_lines,
        "",
        "## Suggested Cleanup",
        "",
        "1. Remove `#if canImport(FoundationModels, _version: 2.1.14)` guards and Xcode 27.0 fallback branches in `Sources/` and `Tests/`.",
        "2. Update Xcode version notes in `README.md`, `README.zh-CN.md`, and DocC guides where applicable.",
        "3. Run `./scripts/check.sh` to verify formatting, static guardrails, offline tests, Release build, Apple platform test builds, and DocC (`--warnings-as-errors`).",
        "4. Delete `.github/workflows/spi-xcode-monitor.yml`, `scripts/spi-xcode-monitor.py`, and Suite 8 in `scripts/check.sh` once cleanup is complete.",
    ])
    return title, "\n".join(sections) + "\n"


def github_request_json(
    url: str,
    token: str,
    method: str = "GET",
    payload: dict | None = None,
) -> tuple[object, dict[str, str]]:
    headers = {
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {token}",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": USER_AGENT,
    }
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            body = resp.read().decode("utf-8")
            resp_headers = {k.lower(): v for k, v in resp.headers.items()}
            return json.loads(body), resp_headers
    except urllib.error.HTTPError as exc:
        err_detail = ""
        try:
            err_detail = exc.read().decode("utf-8", errors="replace").strip()
        except Exception:
            pass
        raise RuntimeError(f"GitHub API {method} {url} returned HTTP {exc.code}: {err_detail}") from None
    except urllib.error.URLError as exc:
        raise RuntimeError(f"GitHub API {method} {url} failed: {exc.reason}") from None


def find_existing_monitor_issue(
    repo: str,
    token: str,
    api_url: str,
    max_pages: int = MAX_ISSUE_PAGES,
) -> dict | None:
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
        raise ValueError(f"Invalid GITHUB_REPOSITORY value: {repo!r}")
    base_api = api_url.rstrip("/")
    next_url: str | None = f"{base_api}/repos/{repo}/issues?state=all&per_page=100"
    seen_urls: set[str] = set()
    for _ in range(max_pages):
        if not next_url:
            return None
        if next_url in seen_urls:
            raise RuntimeError(f"Cyclic pagination detected while scanning issues: {next_url}")
        seen_urls.add(next_url)
        items, resp_headers = github_request_json(next_url, token)
        if not isinstance(items, list):
            raise RuntimeError("GitHub issues API returned a non-list payload.")
        for item in items:
            if not isinstance(item, dict) or "pull_request" in item:
                continue
            if ISSUE_MARKER in (item.get("body") or ""):
                return item
        link_header = resp_headers.get("link", "")
        next_match = NEXT_LINK_RE.search(link_header)
        if not next_match:
            return None
        candidate = next_match.group(1)
        if not candidate.startswith(f"{base_api}/"):
            raise RuntimeError(f"Unexpected pagination Link target outside GitHub API base: {candidate}")
        next_url = candidate
    if next_url is not None:
        raise RuntimeError(
            f"Reached issue pagination cap ({max_pages} pages) before exhausting repository issues; "
            "refusing to create a potentially duplicate issue."
        )
    return None


def create_monitor_issue(repo: str, token: str, api_url: str, title: str, body: str) -> dict:
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
        raise ValueError(f"Invalid GITHUB_REPOSITORY value: {repo!r}")
    url = f"{api_url.rstrip('/')}/repos/{repo}/issues"
    created, _ = github_request_json(
        url,
        token,
        method="POST",
        payload={
            "title": title,
            "body": body,
            "labels": ISSUE_LABELS,
        },
    )
    if not isinstance(created, dict):
        raise RuntimeError("GitHub create issue API returned a non-object payload.")
    return created


def write_step_summary(lines: list[str]):
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY", "").strip()
    if not summary_path:
        return
    with open(summary_path, "a", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")


def main() -> int:
    repo_root = os.environ.get("REPO_ROOT", os.getcwd())
    repo = os.environ.get("GITHUB_REPOSITORY", "gaojian1123/RemoteFoundationModels")
    api_url = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    token = os.environ.get("GH_TOKEN", "").strip()
    dry_run = os.environ.get("DRY_RUN", "").strip().lower() in ("1", "true", "yes")

    guard_occurrences = find_guard_occurrences(repo_root)
    if not guard_occurrences:
        msg = (
            "No `#if canImport(FoundationModels, _version: 2.1.14)` guards remain in Sources/ or Tests/. "
            "Skipping SPI check (you can now delete `.github/workflows/spi-xcode-monitor.yml` and `scripts/spi-xcode-monitor.py`)."
        )
        print(msg)
        write_step_summary(["## SPI Xcode Monitor", "", msg])
        return 0

    package_swift_path = os.path.join(repo_root, "Package.swift")
    if os.path.isfile(package_swift_path):
        with open(package_swift_path, encoding="utf-8") as fh:
            min_swift = parse_swift_tools_version(fh.read())
    else:
        min_swift = DEFAULT_MIN_SWIFT_VERSION

    declared_active: list[tuple[int, int]] = []
    declared_xcode: dict[tuple[int, int], tuple[int, ...]] = {}
    try:
        spi_config_text = fetch_text(SPI_SERVER_SWIFT_VERSION_URL)
        declared_active, declared_xcode = parse_spi_swift_version_config(spi_config_text)
    except Exception as exc:
        print(f"::warning::Failed to read SPI SwiftVersion+Build.swift: {exc}", file=sys.stderr)

    package_builds: dict[tuple[int, int], list[dict]] = {}
    package_builds_url = f"{SPI_BASE_URL}/{repo}/builds"
    try:
        package_builds = parse_package_builds_html(fetch_text(package_builds_url))
    except Exception as exc:
        print(f"::warning::Failed to read {package_builds_url}: {exc}", file=sys.stderr)

    monitor_builds: dict[tuple[int, int], list[dict]] = {}
    monitor_url = f"{SPI_BASE_URL}/build-monitor"
    try:
        monitor_builds = parse_build_monitor_html(fetch_text(monitor_url))
    except Exception as exc:
        print(f"::warning::Failed to read {monitor_url}: {exc}", file=sys.stderr)

    active_list_confirmed = bool(declared_active)
    if active_list_confirmed:
        active_swift_versions = [
            sv for sv in declared_active if compare_versions(sv, min_swift) >= 0
        ]
    else:
        fallback_versions = sorted(set(package_builds.keys()) | set(monitor_builds.keys()))
        active_swift_versions = [
            sv for sv in fallback_versions if compare_versions(sv, min_swift) >= 0
        ]

    if not active_swift_versions:
        print(
            f"ERROR: Could not discover any active SPI Swift versions >= {format_version(min_swift)}.",
            file=sys.stderr,
        )
        return 1

    observations = collect_observations(
        active_swift_versions,
        monitor_builds,
        package_builds,
        fetch_text,
    )

    evaluation = evaluate_spi_readiness(
        active_swift_versions,
        observations,
        declared_xcode,
        active_list_confirmed=active_list_confirmed,
    )
    total_guards = sum(count for _, count in guard_occurrences)
    summary_lines = [
        "## SPI Xcode Monitor",
        "",
        f"- **Target Xcode threshold:** `>= {format_version(TARGET_XCODE_VERSION)}` (tvOS: `>= {format_version(TVOS_XCODE_VERSION)}`)",
        f"- **Remaining guards:** {total_guards} across {len(guard_occurrences)} files",
        f"- **Status:** {evaluation['reason']}",
        "",
    ]
    for row in evaluation["rows"]:
        sv_str = format_version(row["swift"])
        obs = row["observation"]
        decl = f"Xcode {format_version(row['declared_xcode'])}" if row["declared_xcode"] else "n/a"
        if obs is None:
            line = f"- Swift {sv_str}: unresolved (SPI-Server label: {decl})"
        else:
            sample = obs["sample"]
            prerelease_tag = " [prerelease]" if obs["is_prerelease"] else ""
            line = (
                f"- Swift {sv_str}: Xcode {format_version(obs['xcode_version'])}{prerelease_tag} "
                f"via {obs['origin']} ({sample['platform']}, {sample.get('built_at') or 'unknown date'}, "
                f"{sample['url']}; SPI-Server label: {decl})"
            )
        print(line)
        summary_lines.append(line)

    print(evaluation["reason"])
    if evaluation["all_unresolved"]:
        write_step_summary(summary_lines)
        print("ERROR: Failed to resolve any SPI Xcode build version.", file=sys.stderr)
        return 1

    if not active_list_confirmed:
        write_step_summary(summary_lines)
        print(
            "ERROR: Could not confirm complete active SPI Swift version list from SwiftVersion+Build.swift.",
            file=sys.stderr,
        )
        return 1

    if not evaluation["ready"]:
        write_step_summary(summary_lines)
        return 0

    title, body = render_issue_content(repo, min_swift, evaluation, guard_occurrences)

    if token:
        existing = find_existing_monitor_issue(repo, token, api_url)
        if existing is not None:
            msg = (
                f"Existing {existing.get('state', 'unknown')} issue #{existing.get('number')} "
                f"({existing.get('html_url', '')}) already tracks this cleanup; skipping creation."
            )
            print(msg)
            summary_lines.extend(["", msg])
            write_step_summary(summary_lines)
            return 0
    elif not dry_run:
        print("ERROR: GH_TOKEN is required to check existing issues and create a new issue.", file=sys.stderr)
        return 1

    if dry_run:
        print("\n--- DRY RUN: Issue Preview ---")
        print(f"Title: {title}")
        print(f"Labels: {', '.join(ISSUE_LABELS)}")
        print(body)
        summary_lines.extend(["", "Dry run enabled; issue was not created."])
        write_step_summary(summary_lines)
        return 0

    created = create_monitor_issue(repo, token, api_url, title, body)
    created_msg = f"Created issue #{created.get('number')}: {created.get('html_url', '')}"
    print(created_msg)
    summary_lines.extend(["", created_msg])
    write_step_summary(summary_lines)
    return 0


if __name__ == "__main__":
    sys.exit(main())
