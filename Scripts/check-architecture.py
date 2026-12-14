#!/usr/bin/env python3
"""Enforce Fila's mechanical architectural, packaging, and localization invariants.

Runs as part of `make check`. Every rule here replaces unstructured prose with
a zero-false-positive static check:

1. Daemon and helper link/import budget (`Filad`, `FilaArchive`, and the
   `FilaProtocol`/`FilaFileOps`/`FilaLog` package boundary; `swift-nio` confined
   to `FilaRemote`; `MachOKit`/`ArchiveKit` confined to `FilaFormats`).
2. Backend module product isolation (non-product backend modules in
   `Package.swift`, valid `FilaBackendModule.plist` under `Frameworks/`, and no
   concrete backend module imports in `Fila/`).
3. No hardcoded install prefixes (`/var/jb`, `/rootfs`, `/Applications/Fila.app`)
   outside their explicit bootstrap/wire allowlist.
4. No byte-transfer or arbitrary-execution cases in `FilaOperation`.
5. No system `.Trash` path in `FilaProtocol`/`FilaFileOps` (must use
   `FilaTrash.directoryName == ".fila-trash"`).
6. No XcodeGen/Tuist project generator manifests at repository root.
7. Dependency version policy (`from:` minimums, never `.exact(`/`exact:` pins).
8. `project.pbxproj` object ID uniqueness and `productRef` alignment.
9. No packaging/wrapper compilation flags (`#if SANDBOXED`, etc.) and
   `targetEnvironment(simulator)` confined to `LocalFileService.swift`.
10. No `mkdir -p` in Debian root maintainer scripts.
11. Complete `Localizable.xcstrings` registration in `check-extracted-strings.py`,
    12-locale translation completeness, and format-specifier parity.
12. No `MachOFile(` URL initializer in shipped Swift sources.
13. No `Process(`, `NSTask`, `popen(`, bare `system(`, or un-allowlisted
    `posix_spawn(` calls in shipped sources.

Usage: check-architecture.py [--root <repo-root>]

Exit 0 when clean, 65 on a finding, 64 on bad usage.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
from pathlib import Path
import plistlib
import re
import sys

DAEMON_ALLOWED_PRODUCTS = frozenset({"FilaProtocol", "FilaFileOps", "FilaLog"})
ARCHIVE_HELPER_ALLOWED_PRODUCTS = frozenset({"FilaProtocol", "FilaFileOps", "FilaFormats"})

DAEMON_ALLOWED_IMPORTS = frozenset({
    "Darwin",
    "Dispatch",
    "Foundation",
    "XPC",
    "os",
    "FilaProtocol",
    "FilaFileOps",
    "FilaLog",
})
ARCHIVE_HELPER_ALLOWED_IMPORTS = frozenset({
    "Darwin",
    "Dispatch",
    "Foundation",
    "os",
    "FilaProtocol",
    "FilaFileOps",
    "FilaFormats",
})

DAEMON_CORE_TARGET_DEPS = {
    "FilaProtocol": frozenset({"CFilaXPC"}),
    "FilaFileOps": frozenset({"FilaProtocol", "CRemoveFile", "CTerminalSession"}),
    "FilaLog": frozenset({"FilaProtocol"}),
}

DAEMON_FORBIDDEN_IMPORTS = frozenset({
    "FilaFormats",
    "FilaMedia",
    "FilaTerminal",
    "FilaRemote",
    "FilaClient",
    "FilaBackendKit",
    "FilaBackendUI",
    "UIKit",
    "SwiftUI",
    "SnapKit",
    "Then",
    "AlertController",
    "SPIndicator",
    "MachOKit",
    "ArchiveKit",
    "GhosttyTerminal",
    "NIOCore",
    "NIOHTTP1",
    "NIOTransportServices",
    "SMBClient",
})

NON_PRODUCT_BACKEND_MODULES = (
    "FilaLocal",
    "FilaPrivileged",
    "FilaApplications",
    "FilaMusicLibrary",
    "FilaSMB",
    "FilaWebDAV",
)

FORBIDDEN_RPC_CASE_NAMES = frozenset({
    "readfile",
    "writefile",
    "read",
    "write",
    "exec",
    "execute",
    "runcommand",
    "runshell",
    "shell",
    "spawn",
    "system",
    "popen",
})

PROJECT_GENERATOR_ENTRIES = (
    "project.yml",
    "project.yaml",
    "Project.swift",
    "Workspace.swift",
    "Tuist",
)

PREFIX_ALLOWLIST = frozenset({
    "Packages/FilaKit/Sources/FilaFileOps/BootstrapLayout.swift",
    "Filad/System/InstallRoot.swift",
})

APP_PATH_ALLOWLIST = frozenset({
    "Packages/FilaKit/Sources/FilaProtocol/Wire.swift",
    "Packages/FilaKit/Sources/FilaFileOps/BootstrapLayout.swift",
    "Filad/System/InstallRoot.swift",
})

POSIX_SPAWN_ALLOWLIST = frozenset({
    "Packages/FilaKit/Sources/FilaFileOps/Jobs/ArchiveHelperRun.swift",
    "Packages/FilaKit/Sources/FilaFileOps/Terminal/TerminalSpawn.swift",
    "Packages/FilaKit/Sources/CTerminalSession/TerminalSession.c",
})

SIMULATOR_ENV_ALLOWLIST = frozenset({
    "Packages/FilaKit/Sources/FilaClient/LocalFileService.swift",
})

WRAPPER_FLAG_TOKENS = (
    "SANDBOXED",
    "TIPA",
    "IPA",
    "DEB",
    "ROOTLESS",
    "ROOTHIDE",
    "TROLLSTORE",
    "JAILBREAK",
    "FULL_APP",
)

EXPECTED_TRANSLATION_LOCALES = frozenset({
    "ar",
    "de",
    "es",
    "fr",
    "it",
    "ja",
    "ko",
    "pt-BR",
    "ru",
    "vi",
    "zh-Hans",
    "zh-Hant",
})

SHIPPED_SOURCE_ROOTS = (
    "Fila",
    "FilaSaveAction",
    "Filad",
    "FilaArchive",
    "Frameworks",
    "Packages/FilaKit/Sources",
)

SOURCE_EXTENSIONS = frozenset({".swift", ".c", ".h", ".m", ".mm", ".cpp", ".cc"})

FORMAT_SPECIFIER_RE = re.compile(
    r"%(?:(\d+)\$)?[-+# 0]*(?:\*|\d+)?(?:\.(?:\*|\d+))?(?:hh|h|ll|l|q|L|z|t|j)?([@dDuUxXoOfeEgGcCsSpPaAf%])"
)


def strip_comments(text: str, *, blank_strings: bool = False) -> str:
    """Remove C/Swift comments while preserving line numbers.

    When `blank_strings` is True, string literal contents are also replaced with
    spaces/newlines so identifier scans never match prose inside string literals.
    """
    out: list[str] = []
    i, n, depth = 0, len(text), 0
    while i < n:
        if depth:
            if text.startswith("/*", i):
                depth += 1
                out.append("  ")
                i += 2
            elif text.startswith("*/", i):
                depth -= 1
                out.append("  ")
                i += 2
            else:
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
            continue
        if text.startswith("//", i):
            end = text.find("\n", i)
            end = n if end < 0 else end
            out.append(" " * (end - i))
            i = end
        elif text.startswith("/*", i):
            depth = 1
            out.append("  ")
            i += 2
        elif text.startswith('"""', i):
            end = text.find('"""', i + 3)
            end = n if end < 0 else end + 3
            chunk = text[i:end]
            if blank_strings:
                out.append("".join("\n" if c == "\n" else " " for c in chunk))
            else:
                out.append(chunk)
            i = end
        elif text[i] == '"':
            start = i
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    i += 2
                else:
                    i += 1
            if i < n:
                i += 1
            chunk = text[start:i]
            if blank_strings:
                out.append("".join("\n" if c == "\n" else " " for c in chunk))
            else:
                out.append(chunk)
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def find_balanced(text: str, open_index: int, open_ch: str, close_ch: str) -> int:
    """Return index just past the matching close delimiter, or len(text)."""
    depth = 0
    for i in range(open_index, len(text)):
        ch = text[i]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i + 1
    return len(text)


def extract_top_level_package_array(package_swift: str, label: str) -> str:
    """Return the inside of a top-level `Package(..., <label>: [ ... ])` array."""
    cleaned = strip_comments(package_swift)
    pkg = re.search(r"\bPackage\s*\(", cleaned)
    if not pkg:
        return ""
    start = pkg.end()
    end = find_balanced(cleaned, start - 1, "(", ")") - 1
    depth_paren = 0
    depth_bracket = 0
    depth_brace = 0
    i = start
    label_re = re.compile(rf"\b{re.escape(label)}\s*:\s*\[")
    while i < end:
        ch = cleaned[i]
        if ch == '"':
            i += 1
            while i < end and cleaned[i] != '"':
                i += 2 if cleaned[i] == "\\" else 1
            i += 1
            continue
        if depth_paren == 0 and depth_bracket == 0 and depth_brace == 0:
            m = label_re.match(cleaned, i)
            if m:
                arr_start = m.end() - 1
                arr_end = find_balanced(cleaned, arr_start, "[", "]")
                return cleaned[arr_start + 1 : arr_end - 1]
        if ch == "(":
            depth_paren += 1
        elif ch == ")":
            depth_paren -= 1
        elif ch == "[":
            depth_bracket += 1
        elif ch == "]":
            depth_bracket -= 1
        elif ch == "{":
            depth_brace += 1
        elif ch == "}":
            depth_brace -= 1
        i += 1
    return ""


def extract_package_products(package_swift: str) -> list[str]:
    """Extract `.library(name: "...")` names from `Package(..., products: [ ... ])`."""
    block = extract_top_level_package_array(package_swift, "products")
    if not block:
        return []
    return re.findall(r'\.library\s*\([^)]*\bname\s*:\s*"([^"]+)"', block, re.S)


def extract_package_targets(package_swift: str) -> dict[str, tuple[str, list[str]]]:
    """Return mapping of target name -> (kind, dependency names) from Package.swift."""
    block = extract_top_level_package_array(package_swift, "targets")
    if not block:
        return {}

    targets: dict[str, tuple[str, list[str]]] = {}
    for tm in re.finditer(r"\.(target|testTarget|executableTarget|systemLibrary)\s*\(", block):
        kind = tm.group(1)
        call_end = find_balanced(block, tm.end() - 1, "(", ")")
        body = block[tm.end() : call_end - 1]
        nm = re.search(r'\bname\s*:\s*"([^"]+)"', body)
        if not nm:
            continue
        name = nm.group(1)
        deps: list[str] = []
        dm = re.search(r"\bdependencies\s*:\s*\[", body)
        if dm:
            dep_end = find_balanced(body, dm.end() - 1, "[", "]")
            dep_block = body[dm.end() : dep_end - 1]
            # Extract both plain string deps `"Foo"` and `.product(name: "Foo", ...)`
            for entry in re.finditer(
                r'\.product\s*\([^)]*\bname\s*:\s*"([^"]+)"[^)]*\)|\.target\s*\([^)]*\bname\s*:\s*"([^"]+)"[^)]*\)|"([^"]+)"',
                dep_block,
                re.S,
            ):
                dep_name = entry.group(1) or entry.group(2) or entry.group(3)
                if dep_name:
                    deps.append(dep_name)
        targets[name] = (kind, deps)
    return targets


def parse_pbxproj_targets(pbx_text: str) -> dict[str, dict[str, object]]:
    """Parse PBXNativeTarget packageProductDependencies and Frameworks build phases."""
    # Map XCSwiftPackageProductDependency id -> productName
    pkg_products: dict[str, str] = {}
    m_pkg_sec = re.search(
        r"/\* Begin XCSwiftPackageProductDependency section \*/(.*?)/\* End XCSwiftPackageProductDependency section \*/",
        pbx_text,
        re.S,
    )
    if m_pkg_sec:
        for m in re.finditer(r"^\t\t([0-9A-F]{24})\b[^{]*\{(.*?)\n\t\t\};", m_pkg_sec.group(1), re.M | re.S):
            pname = re.search(r'productName\s*=\s*"?([^";]+)"?;', m.group(2))
            if pname:
                pkg_products[m.group(1)] = pname.group(1).strip()

    # Map PBXBuildFile id -> linked product/file name
    build_files: dict[str, str] = {}
    m_bf_sec = re.search(
        r"/\* Begin PBXBuildFile section \*/(.*?)/\* End PBXBuildFile section \*/",
        pbx_text,
        re.S,
    )
    if m_bf_sec:
        for m in re.finditer(r"^\t\t([0-9A-F]{24})\s*/\* ([^*]+) \*/\s*=\s*\{([^}]+)\};", m_bf_sec.group(1), re.M):
            oid, comment, body = m.group(1), m.group(2).strip(), m.group(3)
            pr = re.search(r"productRef\s*=\s*([0-9A-F]{24})", body)
            if pr and pr.group(1) in pkg_products:
                build_files[oid] = pkg_products[pr.group(1)]
            else:
                # Fallback to comment prefix before " in Frameworks"
                build_files[oid] = re.sub(r"\s+in\s+\w+$", "", comment).strip()

    # Map PBXFrameworksBuildPhase id -> list of linked item names
    fw_phases: dict[str, list[str]] = {}
    m_fw_sec = re.search(
        r"/\* Begin PBXFrameworksBuildPhase section \*/(.*?)/\* End PBXFrameworksBuildPhase section \*/",
        pbx_text,
        re.S,
    )
    if m_fw_sec:
        for m in re.finditer(r"^\t\t([0-9A-F]{24})\b[^{]*\{(.*?)\n\t\t\};", m_fw_sec.group(1), re.M | re.S):
            files_m = re.search(r"files\s*=\s*\((.*?)\);", m.group(2), re.S)
            linked: list[str] = []
            if files_m:
                for fm in re.finditer(r"([0-9A-F]{24})\s*/\* ([^*]+) \*/", files_m.group(1)):
                    linked.append(build_files.get(fm.group(1), fm.group(2).strip()))
            fw_phases[m.group(1)] = linked

    # Parse PBXNativeTarget entries
    targets: dict[str, dict[str, object]] = {}
    m_nt_sec = re.search(
        r"/\* Begin PBXNativeTarget section \*/(.*?)/\* End PBXNativeTarget section \*/",
        pbx_text,
        re.S,
    )
    if m_nt_sec:
        for m in re.finditer(r"^\t\t([0-9A-F]{24})\b[^{]*\{(.*?)\n\t\t\};", m_nt_sec.group(1), re.M | re.S):
            body = m.group(2)
            nm = re.search(r'name\s*=\s*"?([^";]+)"?;', body)
            if not nm:
                continue
            name = nm.group(1).strip()
            pkg_deps: list[str] = []
            pd_m = re.search(r"packageProductDependencies\s*=\s*\((.*?)\);", body, re.S)
            if pd_m:
                for pm in re.finditer(r"([0-9A-F]{24})\s*/\* ([^*]+) \*/", pd_m.group(1)):
                    pkg_deps.append(pkg_products.get(pm.group(1), pm.group(2).strip()))
            fw_items: list[str] = []
            bp_m = re.search(r"buildPhases\s*=\s*\((.*?)\);", body, re.S)
            if bp_m:
                for bm in re.finditer(r"([0-9A-F]{24})\s*/\* ([^*]+) \*/", bp_m.group(1)):
                    if bm.group(1) in fw_phases:
                        fw_items.extend(fw_phases[bm.group(1)])
            targets[name] = {
                "packageProductDependencies": pkg_deps,
                "frameworks": fw_items,
            }
    return targets


def check_daemon_budget(root: Path) -> list[str]:
    """Enforce link and import budgets for Filad, FilaArchive, and core FilaKit targets."""
    errors: list[str] = []

    pbx_path = root / "Fila.xcodeproj/project.pbxproj"
    if pbx_path.is_file():
        targets = parse_pbxproj_targets(pbx_path.read_text(encoding="utf-8"))
        for target_name, allowed in (
            ("Filad", DAEMON_ALLOWED_PRODUCTS),
            ("FilaArchive", ARCHIVE_HELPER_ALLOWED_PRODUCTS),
        ):
            if target_name not in targets:
                errors.append(f"project.pbxproj: missing expected native target {target_name}")
                continue
            info = targets[target_name]
            for field in ("packageProductDependencies", "frameworks"):
                actual = set(info[field])
                disallowed = sorted(actual - allowed)
                if disallowed:
                    errors.append(
                        f"project.pbxproj: {target_name} {field} exceeds budget; "
                        f"disallowed={disallowed}, allowed={sorted(allowed)}"
                    )

    pkg_path = root / "Packages/FilaKit/Package.swift"
    if pkg_path.is_file():
        pkg_targets = extract_package_targets(pkg_path.read_text(encoding="utf-8"))
        for core_target, allowed_deps in DAEMON_CORE_TARGET_DEPS.items():
            if core_target not in pkg_targets:
                continue
            _, deps = pkg_targets[core_target]
            extra = sorted(set(deps) - allowed_deps)
            if extra:
                errors.append(
                    f"Packages/FilaKit/Package.swift: daemon-linked target {core_target} "
                    f"has disallowed dependencies {extra} (allowed: {sorted(allowed_deps)})"
                )
        for tname, (kind, deps) in pkg_targets.items():
            if kind == "testTarget":
                continue
            nio_deps = [d for d in deps if d.startswith("NIO")]
            if nio_deps and tname != "FilaRemote":
                errors.append(
                    f"Packages/FilaKit/Package.swift: target {tname} depends on swift-nio ({nio_deps}); "
                    f"NIO is confined to FilaRemote"
                )
            for heavy in ("MachOKit", "ArchiveKit"):
                if heavy in deps and tname != "FilaFormats":
                    errors.append(
                        f"Packages/FilaKit/Package.swift: target {tname} depends on {heavy}; "
                        f"{heavy} is confined to FilaFormats"
                    )

    import_re = re.compile(r"^\s*(?:@[\w()]+(?:\s+|$))*(?:public\s+|internal\s+|private\s+|package\s+)?import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?([A-Za-z_]\w*)", re.M)

    for rel_dir, allowed_imports in (
        ("Filad", DAEMON_ALLOWED_IMPORTS),
        ("FilaArchive", ARCHIVE_HELPER_ALLOWED_IMPORTS),
    ):
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            cleaned = strip_comments(swift_file.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
            for m in import_re.finditer(cleaned):
                mod = m.group(1)
                if mod not in allowed_imports:
                    line = cleaned.count("\n", 0, m.start()) + 1
                    errors.append(
                        f"{swift_file.relative_to(root)}:{line}: {rel_dir} must not import {mod} "
                        f"(allowed: {sorted(allowed_imports)})"
                    )

    for core_mod in ("FilaProtocol", "FilaFileOps", "FilaLog"):
        base = root / "Packages/FilaKit/Sources" / core_mod
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            cleaned = strip_comments(swift_file.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
            for m in import_re.finditer(cleaned):
                mod = m.group(1)
                if mod in DAEMON_FORBIDDEN_IMPORTS:
                    line = cleaned.count("\n", 0, m.start()) + 1
                    errors.append(
                        f"{swift_file.relative_to(root)}:{line}: daemon-linked {core_mod} must not import {mod}"
                    )

    return errors


def check_backend_modules(root: Path) -> list[str]:
    """Enforce backend module non-product isolation, manifests, and shell decoupling."""
    errors: list[str] = []

    pkg_path = root / "Packages/FilaKit/Package.swift"
    if pkg_path.is_file():
        products = set(extract_package_products(pkg_path.read_text(encoding="utf-8")))
        leaked = sorted(products & set(NON_PRODUCT_BACKEND_MODULES))
        if leaked:
            errors.append(
                f"Packages/FilaKit/Package.swift: backend modules {leaked} must NOT be declared as "
                f".library products (duplicates FilaKit closures beside FilaCore)"
            )

    frameworks_dir = root / "Frameworks"
    if frameworks_dir.is_dir():
        for entry in sorted(frameworks_dir.iterdir()):
            if not entry.is_dir() or entry.name == "FilaCore" or entry.name.startswith("."):
                continue
            manifest = entry / "FilaBackendModule.plist"
            if not manifest.is_file():
                errors.append(
                    f"Frameworks/{entry.name}: missing FilaBackendModule.plist manifest"
                )
                continue
            try:
                with manifest.open("rb") as fh:
                    parsed = plistlib.load(fh)
            except Exception as exc:
                errors.append(f"Frameworks/{entry.name}/FilaBackendModule.plist: invalid plist ({exc})")
                continue
            if not isinstance(parsed, dict) or not parsed:
                errors.append(f"Frameworks/{entry.name}/FilaBackendModule.plist: manifest must be a non-empty dictionary")

    fila_dir = root / "Fila"
    if fila_dir.is_dir():
        backend_import_re = re.compile(
            r"^\s*(?:@[\w()]+(?:\s+|$))*import\s+(" + "|".join(NON_PRODUCT_BACKEND_MODULES) + r")\b",
            re.M,
        )
        for swift_file in sorted(fila_dir.rglob("*.swift")):
            cleaned = strip_comments(swift_file.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
            for m in backend_import_re.finditer(cleaned):
                line = cleaned.count("\n", 0, m.start()) + 1
                errors.append(
                    f"{swift_file.relative_to(root)}:{line}: Fila/ shell must not import concrete backend module {m.group(1)}"
                )

    return errors


def check_no_hardcoded_prefixes(root: Path) -> list[str]:
    """Reject hardcoded jailbreak prefixes or fixed app paths in Swift sources."""
    errors: list[str] = []
    prefix_re = re.compile(r'"/(?:var/jb|rootfs)(?:/|"|\b)')
    app_path_re = re.compile(r'"/Applications/Fila\.app(?:/|"|\b)')

    for rel_root in SHIPPED_SOURCE_ROOTS:
        base = root / rel_root
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = swift_file.relative_to(root).as_posix()
            cleaned = strip_comments(swift_file.read_text(encoding="utf-8", errors="replace"), blank_strings=False)
            if rel not in PREFIX_ALLOWLIST:
                for m in prefix_re.finditer(cleaned):
                    line = cleaned.count("\n", 0, m.start()) + 1
                    errors.append(
                        f"{rel}:{line}: hardcoded install prefix {m.group(0)} is forbidden; derive via InstallRoot/BootstrapLayout"
                    )
            if rel.startswith(("Filad/", "FilaArchive/", "Packages/FilaKit/Sources/FilaProtocol/", "Packages/FilaKit/Sources/FilaFileOps/")):
                if rel not in APP_PATH_ALLOWLIST:
                    for m in app_path_re.finditer(cleaned):
                        line = cleaned.count("\n", 0, m.start()) + 1
                        errors.append(
                            f"{rel}:{line}: hardcoded {m.group(0)} is forbidden outside FilaProtocol.clientPaths / InstallRoot"
                        )
    return errors


def check_fila_operation_surface(root: Path) -> list[str]:
    """Ensure FilaOperation never exposes file-byte transfer or generic command execution."""
    errors: list[str] = []
    wire_path = root / "Packages/FilaKit/Sources/FilaProtocol/Wire.swift"
    if not wire_path.is_file():
        return errors

    cleaned = strip_comments(wire_path.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
    m = re.search(r"\benum\s+FilaOperation\b[^{]*\{", cleaned)
    if not m:
        errors.append("Packages/FilaKit/Sources/FilaProtocol/Wire.swift: enum FilaOperation not found")
        return errors
    end = find_balanced(cleaned, m.end() - 1, "{", "}")
    body = cleaned[m.end() : end - 1]
    for cm in re.finditer(r"\bcase\s+([A-Za-z_]\w*)", body):
        case_name = cm.group(1)
        if case_name.lower() in FORBIDDEN_RPC_CASE_NAMES:
            line = cleaned.count("\n", 0, m.end() + cm.start()) + 1
            errors.append(
                f"Packages/FilaKit/Sources/FilaProtocol/Wire.swift:{line}: "
                f"FilaOperation must never expose forbidden RPC case `{case_name}`"
            )
    return errors


def check_no_system_trash(root: Path) -> list[str]:
    """Ensure trash layout uses `.fila-trash`, never the system `.Trash` directory."""
    errors: list[str] = []
    trash_re = re.compile(r'"[^"]*\.Trash(?:/|"|\b)')

    for rel_dir in (
        "Packages/FilaKit/Sources/FilaProtocol",
        "Packages/FilaKit/Sources/FilaFileOps",
    ):
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = swift_file.relative_to(root).as_posix()
            cleaned = strip_comments(swift_file.read_text(encoding="utf-8", errors="replace"), blank_strings=False)
            for m in trash_re.finditer(cleaned):
                line = cleaned.count("\n", 0, m.start()) + 1
                errors.append(
                    f"{rel}:{line}: system `.Trash` path is forbidden; use FilaTrash.directoryName (\".fila-trash\")"
                )

    trash_swift = root / "Packages/FilaKit/Sources/FilaProtocol/FilaTrash.swift"
    if trash_swift.is_file():
        cleaned = strip_comments(trash_swift.read_text(encoding="utf-8", errors="replace"), blank_strings=False)
        if not re.search(r'directoryName\s*=\s*"\.fila-trash"', cleaned):
            errors.append('Packages/FilaKit/Sources/FilaProtocol/FilaTrash.swift: directoryName must stay ".fila-trash"')
        if not re.search(r'originAttribute\s*=\s*"wiki\.qaq\.fila\.origin"', cleaned):
            errors.append('Packages/FilaKit/Sources/FilaProtocol/FilaTrash.swift: originAttribute must stay "wiki.qaq.fila.origin"')

    return errors


def check_no_project_generators(root: Path) -> list[str]:
    """Reject XcodeGen or Tuist manifests at repository root."""
    errors: list[str] = []
    for name in PROJECT_GENERATOR_ENTRIES:
        candidate = root / name
        if candidate.exists():
            errors.append(f"{name}: XcodeGen/Tuist project generators are forbidden; maintain Fila.xcodeproj by hand")
    return errors


def check_dependency_versions(root: Path) -> list[str]:
    """Ensure Package.swift declares `from:` minimum versions instead of exact pins."""
    errors: list[str] = []
    pkg_path = root / "Packages/FilaKit/Package.swift"
    if not pkg_path.is_file():
        return errors

    cleaned = strip_comments(pkg_path.read_text(encoding="utf-8", errors="replace"), blank_strings=False)
    for m in re.finditer(r"(?:\.exact\s*\(|\bexact\s*:)", cleaned):
        line = cleaned.count("\n", 0, m.start()) + 1
        errors.append(
            f"Packages/FilaKit/Package.swift:{line}: exact version pin (`{m.group(0).strip()}`) is forbidden; use `from:`"
        )
    return errors


def check_pbxproj_integrity(root: Path) -> list[str]:
    """Verify unique object IDs and matching `productRef` target names in project.pbxproj."""
    errors: list[str] = []
    pbx_path = root / "Fila.xcodeproj/project.pbxproj"
    if not pbx_path.is_file():
        return errors

    text = pbx_path.read_text(encoding="utf-8")

    # 1. Object ID uniqueness
    seen_lines: dict[str, int] = {}
    for m in re.finditer(r"^\t\t([0-9A-F]{24})\b(?:\s*/\*[^*]*\*/)?\s*=\s*\{", text, re.M):
        oid = m.group(1)
        line = text.count("\n", 0, m.start()) + 1
        if oid in seen_lines:
            errors.append(
                f"Fila.xcodeproj/project.pbxproj:{line}: duplicate object ID {oid} (first defined at line {seen_lines[oid]})"
            )
        else:
            seen_lines[oid] = line

    # 2. Every productRef comment matches the referenced object's productName/name/path/comment
    id_names: dict[str, set[str]] = {}
    for m in re.finditer(r"^\t\t([0-9A-F]{24})\s*(?:/\* ([^*]+) \*/)?\s*=\s*\{", text, re.M):
        oid = m.group(1)
        comment = m.group(2).strip() if m.group(2) else ""
        end = find_balanced(text, m.end() - 1, "{", "}")
        body = text[m.end() : end - 1]
        names: set[str] = set()
        if comment:
            names.add(comment)
        for field in ("productName", "name", "path"):
            fm = re.search(rf'\b{field}\s*=\s*"?([^";]+)"?;', body)
            if fm:
                names.add(fm.group(1).strip())
        id_names[oid] = names

    for m in re.finditer(r"\bproductRef\s*=\s*([0-9A-F]{24})\s*/\* ([^*]+) \*/;", text):
        oid, expected = m.group(1), m.group(2).strip()
        line = text.count("\n", 0, m.start()) + 1
        actual = id_names.get(oid)
        if actual is None:
            errors.append(
                f"Fila.xcodeproj/project.pbxproj:{line}: productRef {oid} /* {expected} */ points to undefined object"
            )
        elif expected not in actual:
            errors.append(
                f"Fila.xcodeproj/project.pbxproj:{line}: productRef {oid} comment says `{expected}`, "
                f"but object defines {sorted(actual)}"
            )

    return errors


def check_no_wrapper_build_flags(root: Path) -> list[str]:
    """Reject packaging/wrapper `#if` flags and confine simulator checks to LocalFileService."""
    errors: list[str] = []
    wrapper_re = re.compile(r"\b(?:" + "|".join(WRAPPER_FLAG_TOKENS) + r")\b")

    for rel_dir in ("Fila", "Packages/FilaKit/Sources"):
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = swift_file.relative_to(root).as_posix()
            cleaned = strip_comments(swift_file.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
            for idx, raw_line in enumerate(cleaned.splitlines(), 1):
                stripped = raw_line.strip()
                if not (stripped.startswith("#if ") or stripped.startswith("#elseif ")):
                    continue
                wm = wrapper_re.search(stripped)
                if wm:
                    errors.append(
                        f"{rel}:{idx}: wrapper/packaging build flag `{wm.group(0)}` is forbidden (`{stripped}`)"
                    )
                if "targetEnvironment(simulator)" in stripped and rel not in SIMULATOR_ENV_ALLOWLIST:
                    errors.append(
                        f"{rel}:{idx}: `targetEnvironment(simulator)` is only allowed in {sorted(SIMULATOR_ENV_ALLOWLIST)}"
                    )
    return errors


def check_debian_maintainer_scripts(root: Path) -> list[str]:
    """Forbid `mkdir -p` in root-run Debian maintainer scripts."""
    errors: list[str] = []
    debian_dir = root / "Packaging/DEBIAN"
    if not debian_dir.is_dir():
        return errors

    mkdir_p_re = re.compile(r"\bmkdir\b[^\n;|&]*\s-[A-Za-z]*p\b")
    for hook in ("postinst", "prerm", "postrm"):
        script = debian_dir / hook
        if not script.is_file():
            continue
        for idx, line in enumerate(script.read_text(encoding="utf-8").splitlines(), 1):
            code = line.split("#", 1)[0]
            if mkdir_p_re.search(code):
                errors.append(
                    f"Packaging/DEBIAN/{hook}:{idx}: `mkdir -p` is forbidden in root maintainer scripts; "
                    f"create each level with symlink checks and `chown -h 501:501`"
                )
    return errors


def extract_format_specifiers(text: str) -> list[tuple[int, str]]:
    """Return sorted list of (1-based argument position, specifier char) pairs."""
    specs: list[tuple[int, str]] = []
    next_pos = 1
    for m in FORMAT_SPECIFIER_RE.finditer(text):
        conv = m.group(2)
        if conv == "%":
            continue
        if m.group(1):
            pos = int(m.group(1))
        else:
            pos = next_pos
            next_pos += 1
        specs.append((pos, conv))
    return sorted(specs)


def check_localization_catalogues(root: Path) -> list[str]:
    """Verify every Localizable.xcstrings is registered, complete across 12 locales, and format-safe."""
    errors: list[str] = []

    catalogues = sorted(
        p.relative_to(root).as_posix()
        for p in root.rglob("Localizable.xcstrings")
        if ".build" not in p.parts
    )

    # 1. Verify every Localizable.xcstrings is covered by check-extracted-strings.py TARGETS
    extractor_path = root / "Scripts/check-extracted-strings.py"
    if extractor_path.is_file() and catalogues:
        spec = importlib.util.spec_from_file_location("_fila_extracted_strings", extractor_path)
        if spec and spec.loader:
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            registered = {entry[2] for entry in getattr(module, "TARGETS", [])}
            unregistered = sorted(set(catalogues) - registered)
            for rel in unregistered:
                errors.append(
                    f"{rel}: Localizable.xcstrings is not registered in Scripts/check-extracted-strings.py TARGETS"
                )

    # 2. Verify 12-locale completeness and format-specifier parity
    for rel in catalogues:
        cat_path = root / rel
        try:
            data = json.loads(cat_path.read_text(encoding="utf-8"))
        except Exception as exc:
            errors.append(f"{rel}: invalid JSON ({exc})")
            continue
        strings = data.get("strings", {})
        for key, entry in strings.items():
            if entry.get("shouldTranslate") is False:
                continue
            locs = entry.get("localizations", {})
            missing_locales = sorted(EXPECTED_TRANSLATION_LOCALES - set(locs.keys()))
            if missing_locales:
                errors.append(
                    f"{rel}: key {key!r} is missing translation(s) for {', '.join(missing_locales)}"
                )
            en_specs = extract_format_specifiers(key)
            for lang, ldata in locs.items():
                units: list[tuple[str, str]] = []
                if "stringUnit" in ldata:
                    units.append((lang, ldata["stringUnit"].get("value", "")))
                if "variations" in ldata:
                    for vtype, vdict in ldata["variations"].items():
                        for vkey, vval in vdict.items():
                            if isinstance(vval, dict) and "stringUnit" in vval:
                                units.append((f"{lang}.{vtype}.{vkey}", vval["stringUnit"].get("value", "")))
                for label, value in units:
                    if value == "":
                        errors.append(f"{rel}: key {key!r} has an empty translation for {label}")
                        continue
                    tr_specs = extract_format_specifiers(value)
                    if tr_specs != en_specs:
                        errors.append(
                            f"{rel}: key {key!r} format specifiers {en_specs} do not match {label} "
                            f"translation {value!r} ({tr_specs})"
                        )

    return errors


def check_macho_adapter(root: Path) -> list[str]:
    """Ensure MachOKit inspection never opens URLs directly via `MachOFile(`."""
    errors: list[str] = []
    macho_file_re = re.compile(r"\bMachOFile\s*\(")
    for rel_dir in ("Fila", "Packages/FilaKit/Sources"):
        base = root / rel_dir
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = swift_file.relative_to(root).as_posix()
            cleaned = strip_comments(swift_file.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
            for m in macho_file_re.finditer(cleaned):
                line = cleaned.count("\n", 0, m.start()) + 1
                errors.append(
                    f"{rel}:{line}: `MachOFile(` URL initializer is forbidden; inspect bounded descriptor slices via MachOImage"
                )
    return errors


def check_process_spawning(root: Path) -> list[str]:
    """Forbid shell/subprocess helpers (`Process(`, `NSTask`, `popen(`, bare `system(`) and un-allowlisted `posix_spawn(`."""
    errors: list[str] = []
    forbidden_re = re.compile(r"(?<![.\w])(Process|popen)\s*\(|\bNSTask\b")
    bare_system_re = re.compile(r"(?<!\bcase\s)(?<!\bfunc\s)(?<![.\w])system\s*\(")
    posix_spawn_re = re.compile(r"(?<![.\w])posix_spawn\s*\(")

    for rel_root in SHIPPED_SOURCE_ROOTS:
        base = root / rel_root
        if not base.is_dir():
            continue
        for src in sorted(base.rglob("*")):
            if src.suffix not in SOURCE_EXTENSIONS or not src.is_file():
                continue
            rel = src.relative_to(root).as_posix()
            cleaned = strip_comments(src.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
            for m in forbidden_re.finditer(cleaned):
                line = cleaned.count("\n", 0, m.start()) + 1
                errors.append(
                    f"{rel}:{line}: subprocess/shell API `{m.group(0).strip()}` is forbidden in shipped code"
                )
            for m in bare_system_re.finditer(cleaned):
                line = cleaned.count("\n", 0, m.start()) + 1
                errors.append(
                    f"{rel}:{line}: `system(` shell execution is forbidden in shipped code"
                )
            if rel not in POSIX_SPAWN_ALLOWLIST:
                for m in posix_spawn_re.finditer(cleaned):
                    line = cleaned.count("\n", 0, m.start()) + 1
                    errors.append(
                        f"{rel}:{line}: `posix_spawn(` is only allowed in {sorted(POSIX_SPAWN_ALLOWLIST)}"
                    )
    return errors


ALERT_GLOBAL_CONFIG_ALLOWLIST = frozenset({
    "Fila/Application/AppDelegate.swift",
    "Fila/Interface/Feedback/PermanentDeleteConfirmation.swift",
})


def check_alert_global_config(root: Path) -> list[str]:
    """Forbid mutating global AlertControllerConfiguration outside app startup / PermanentDeleteConfirmation."""
    errors: list[str] = []
    assign_re = re.compile(r"\bAlertControllerConfiguration\.[A-Za-z_]\w*\s*=(?!=)")
    for rel_root in SHIPPED_SOURCE_ROOTS:
        base = root / rel_root
        if not base.is_dir():
            continue
        for swift_file in sorted(base.rglob("*.swift")):
            rel = swift_file.relative_to(root).as_posix()
            if rel in ALERT_GLOBAL_CONFIG_ALLOWLIST:
                continue
            cleaned = strip_comments(swift_file.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
            for m in assign_re.finditer(cleaned):
                line = cleaned.count("\n", 0, m.start()) + 1
                errors.append(
                    f"{rel}:{line}: mutating global AlertControllerConfiguration is forbidden here; "
                    f"use PermanentDeleteConfirmation.present for destructive alerts"
                )
    return errors


ALL_CHECKS = (
    ("daemon-budget", check_daemon_budget),
    ("backend-modules", check_backend_modules),
    ("hardcoded-prefixes", check_no_hardcoded_prefixes),
    ("fila-operation-surface", check_fila_operation_surface),
    ("no-system-trash", check_no_system_trash),
    ("no-project-generators", check_no_project_generators),
    ("dependency-versions", check_dependency_versions),
    ("pbxproj-integrity", check_pbxproj_integrity),
    ("no-wrapper-build-flags", check_no_wrapper_build_flags),
    ("debian-maintainer-scripts", check_debian_maintainer_scripts),
    ("localization-catalogues", check_localization_catalogues),
    ("macho-adapter", check_macho_adapter),
    ("process-spawning", check_process_spawning),
    ("alert-global-config", check_alert_global_config),
)


def run_all_checks(root: Path) -> list[str]:
    errors: list[str] = []
    for _, check_fn in ALL_CHECKS:
        errors.extend(check_fn(root))
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify Fila's architectural invariants.")
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root directory (defaults to parent of Scripts/)",
    )
    args = parser.parse_args(argv)
    root = args.root.resolve()
    if not root.is_dir():
        print(f"error: repository root does not exist: {root}", file=sys.stderr)
        return 64

    errors = run_all_checks(root)
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 65

    print(f"ok: architecture checks passed ({len(ALL_CHECKS)} invariants)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
