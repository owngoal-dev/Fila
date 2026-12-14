"""Unit tests for Scripts/check-architecture.py (passing cases and synthetic regressions)."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "check-architecture.py"
REPO_ROOT = SCRIPT.parent.parent

spec = importlib.util.spec_from_file_location("check_architecture", SCRIPT)
assert spec and spec.loader
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


def write_text(root: Path, rel: str, content: str) -> Path:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    return path


def minimal_pbxproj(
    *,
    filad_deps: list[tuple[str, str]] | None = None,
    archive_deps: list[tuple[str, str]] | None = None,
    duplicate_id: bool = False,
    bad_product_ref: bool = False,
) -> str:
    filad_deps = filad_deps or [
        ("FA2000000000000000000014", "FilaProtocol"),
        ("FA2000000000000000000015", "FilaFileOps"),
        ("FA200000000000000000001A", "FilaLog"),
    ]
    archive_deps = archive_deps or [
        ("FA7000000000000000000041", "FilaProtocol"),
        ("FA7000000000000000000042", "FilaFileOps"),
        ("FA7000000000000000000043", "FilaFormats"),
    ]

    build_files = []
    filad_fw_refs = []
    archive_fw_refs = []
    pkg_defs = []

    for idx, (oid, name) in enumerate(filad_deps, 1):
        bf_id = f"FA20000000000000000001{idx:02X}"
        ref_comment = "WrongProduct" if (bad_product_ref and idx == 1) else name
        build_files.append(
            f"\t\t{bf_id} /* {name} in Frameworks */ = {{isa = PBXBuildFile; productRef = {oid} /* {ref_comment} */; }};"
        )
        filad_fw_refs.append(f"\t\t\t\t{bf_id} /* {name} in Frameworks */,")
        pkg_defs.append(
            f"\t\t{oid} /* {name} */ = {{\n\t\t\tisa = XCSwiftPackageProductDependency;\n\t\t\tproductName = {name};\n\t\t}};"
        )

    for idx, (oid, name) in enumerate(archive_deps, 1):
        bf_id = f"FA70000000000000000001{idx:02X}"
        build_files.append(
            f"\t\t{bf_id} /* {name} in Frameworks */ = {{isa = PBXBuildFile; productRef = {oid} /* {name} */; }};"
        )
        archive_fw_refs.append(f"\t\t\t\t{bf_id} /* {name} in Frameworks */,")
        pkg_defs.append(
            f"\t\t{oid} /* {name} */ = {{\n\t\t\tisa = XCSwiftPackageProductDependency;\n\t\t\tproductName = {name};\n\t\t}};"
        )

    if duplicate_id:
        pkg_defs.append(
            "\t\tFA2000000000000000000014 /* Duplicate */ = {\n\t\t\tisa = XCSwiftPackageProductDependency;\n\t\t\tproductName = FilaProtocol;\n\t\t};"
        )

    filad_pkg_list = "\n".join(f"\t\t\t\t{oid} /* {name} */," for oid, name in filad_deps)
    archive_pkg_list = "\n".join(f"\t\t\t\t{oid} /* {name} */," for oid, name in archive_deps)

    return "\n".join([
        "// !$*UTF8*$!",
        "{",
        "\tobjects = {",
        "/* Begin PBXBuildFile section */",
        *build_files,
        "/* End PBXBuildFile section */",
        "/* Begin PBXFrameworksBuildPhase section */",
        "\t\tFA1000000000000000000012 /* Frameworks */ = {",
        "\t\t\tisa = PBXFrameworksBuildPhase;",
        "\t\t\tfiles = (",
        *filad_fw_refs,
        "\t\t\t);",
        "\t\t};",
        "\t\tFA7000000000000000000012 /* Frameworks */ = {",
        "\t\t\tisa = PBXFrameworksBuildPhase;",
        "\t\t\tfiles = (",
        *archive_fw_refs,
        "\t\t\t);",
        "\t\t};",
        "/* End PBXFrameworksBuildPhase section */",
        "/* Begin PBXNativeTarget section */",
        "\t\tFA1000000000000000000010 /* Filad */ = {",
        "\t\t\tisa = PBXNativeTarget;",
        "\t\t\tbuildPhases = (",
        "\t\t\t\tFA1000000000000000000012 /* Frameworks */,",
        "\t\t\t);",
        "\t\t\tname = Filad;",
        "\t\t\tpackageProductDependencies = (",
        filad_pkg_list,
        "\t\t\t);",
        "\t\t};",
        "\t\tFA7000000000000000000010 /* FilaArchive */ = {",
        "\t\t\tisa = PBXNativeTarget;",
        "\t\t\tbuildPhases = (",
        "\t\t\t\tFA7000000000000000000012 /* Frameworks */,",
        "\t\t\t);",
        "\t\t\tname = FilaArchive;",
        "\t\t\tpackageProductDependencies = (",
        archive_pkg_list,
        "\t\t\t);",
        "\t\t};",
        "/* End PBXNativeTarget section */",
        "/* Begin XCSwiftPackageProductDependency section */",
        *pkg_defs,
        "/* End XCSwiftPackageProductDependency section */",
        "\t};",
        "}",
    ])


def minimal_package_swift(
    *,
    extra_products: str = "",
    deps_block: str = '.package(url: "https://example.com/Dep.git", from: "1.0.0"),',
    fileops_deps: str = '"FilaProtocol", "CRemoveFile", "CTerminalSession"',
    client_deps: str = '"FilaProtocol", "FilaLog", "FilaFileOps"',
) -> str:
    return f"""// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FilaKit",
    products: [
        .library(name: "FilaProtocol", targets: ["FilaProtocol"]),
        .library(name: "FilaFileOps", type: .static, targets: ["FilaFileOps"]),
        .library(name: "FilaLog", targets: ["FilaLog"]),
        {extra_products}
    ],
    dependencies: [
        {deps_block}
    ],
    targets: [
        .target(name: "FilaProtocol", dependencies: ["CFilaXPC"]),
        .target(name: "FilaLog", dependencies: ["FilaProtocol"]),
        .target(name: "FilaFileOps", dependencies: [{fileops_deps}]),
        .target(name: "FilaClient", dependencies: [{client_deps}]),
        .target(name: "FilaFormats", dependencies: [
            "FilaProtocol",
            .product(name: "MachOKit", package: "MachOKit"),
            .product(name: "ArchiveKit", package: "libarchive.xcframework"),
        ]),
        .target(name: "FilaRemote", dependencies: [
            "FilaProtocol",
            .product(name: "NIOHTTP1", package: "swift-nio"),
        ]),
    ]
)
"""


def complete_xcstrings(entries: dict[str, dict[str, str]]) -> str:
    strings = {}
    for key, overrides in entries.items():
        locs = {}
        for lang in sorted(checker.EXPECTED_TRANSLATION_LOCALES):
            val = overrides.get(lang, key)
            if val is not None:
                locs[lang] = {"stringUnit": {"state": "translated", "value": val}}
        strings[key] = {"localizations": locs}
    return json.dumps({"sourceLanguage": "en", "strings": strings, "version": "1.0"})


class ArchitectureChecksTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def test_real_repository_passes_cli(self):
        res = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(REPO_ROOT)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("architecture checks passed", res.stdout)

    def test_daemon_budget_passes_clean_layout(self):
        write_text(self.root, "Fila.xcodeproj/project.pbxproj", minimal_pbxproj())
        write_text(self.root, "Packages/FilaKit/Package.swift", minimal_package_swift())
        write_text(self.root, "Filad/main.swift", "import Foundation\nimport FilaProtocol\nimport FilaFileOps\nimport FilaLog\n")
        write_text(self.root, "FilaArchive/main.swift", "import Foundation\nimport FilaFormats\n")
        write_text(self.root, "Packages/FilaKit/Sources/FilaProtocol/Wire.swift", "import Foundation\n")
        self.assertEqual(checker.check_daemon_budget(self.root), [])

    def test_daemon_budget_rejects_extra_pbxproj_product(self):
        pbx = minimal_pbxproj(
            filad_deps=[
                ("FA2000000000000000000014", "FilaProtocol"),
                ("FA2000000000000000000015", "FilaFileOps"),
                ("FA200000000000000000001A", "FilaLog"),
                ("FA2000000000000000000099", "SnapKit"),
            ]
        )
        write_text(self.root, "Fila.xcodeproj/project.pbxproj", pbx)
        errors = checker.check_daemon_budget(self.root)
        self.assertTrue(any("Filad" in e and "SnapKit" in e for e in errors), errors)

    def test_daemon_budget_rejects_archive_helper_ui_dep(self):
        pbx = minimal_pbxproj(
            archive_deps=[
                ("FA7000000000000000000041", "FilaProtocol"),
                ("FA7000000000000000000042", "FilaFileOps"),
                ("FA7000000000000000000043", "FilaFormats"),
                ("FA7000000000000000000099", "Then"),
            ]
        )
        write_text(self.root, "Fila.xcodeproj/project.pbxproj", pbx)
        errors = checker.check_daemon_budget(self.root)
        self.assertTrue(any("FilaArchive" in e and "Then" in e for e in errors), errors)

    def test_daemon_budget_rejects_package_target_leak_and_imports(self):
        pkg = minimal_package_swift(
            fileops_deps='"FilaProtocol", "CRemoveFile", "CTerminalSession", .product(name: "MachOKit", package: "MachOKit")',
            client_deps='"FilaProtocol", .product(name: "NIOHTTP1", package: "swift-nio")',
        )
        write_text(self.root, "Packages/FilaKit/Package.swift", pkg)
        write_text(self.root, "Filad/Server/Bad.swift", "import FilaFormats\n")
        write_text(self.root, "Packages/FilaKit/Sources/FilaLog/Bad.swift", "import UIKit\n")
        errors = checker.check_daemon_budget(self.root)
        self.assertTrue(any("FilaFileOps" in e and "MachOKit" in e for e in errors), errors)
        self.assertTrue(any("FilaClient" in e and "NIOHTTP1" in e for e in errors), errors)
        self.assertTrue(any("Filad/Server/Bad.swift" in e and "FilaFormats" in e for e in errors), errors)
        self.assertTrue(any("FilaLog/Bad.swift" in e and "UIKit" in e for e in errors), errors)

    def test_backend_modules_pass_and_fail(self):
        write_text(self.root, "Packages/FilaKit/Package.swift", minimal_package_swift())
        (self.root / "Frameworks/FilaCore").mkdir(parents=True)
        plist_path = self.root / "Frameworks/FilaSMB/FilaBackendModule.plist"
        plist_path.parent.mkdir(parents=True)
        plist_path.write_bytes(plistlib.dumps({"FilaBackendPrincipalClass": "FilaSMB.SMBBackendModule"}))
        write_text(self.root, "Fila/App.swift", "import FilaCore\n")
        self.assertEqual(checker.check_backend_modules(self.root), [])

        # Inject all three violations: exported product, missing manifest, shell import
        write_text(
            self.root,
            "Packages/FilaKit/Package.swift",
            minimal_package_swift(extra_products='.library(name: "FilaPrivileged", targets: ["FilaPrivileged"]),'),
        )
        (self.root / "Frameworks/FilaWebDAV").mkdir(parents=True)
        write_text(self.root, "Fila/BadImport.swift", "import FilaSMB\n")
        errors = checker.check_backend_modules(self.root)
        self.assertTrue(any("FilaPrivileged" in e for e in errors), errors)
        self.assertTrue(any("Frameworks/FilaWebDAV" in e for e in errors), errors)
        self.assertTrue(any("Fila/BadImport.swift" in e and "FilaSMB" in e for e in errors), errors)

    def test_hardcoded_prefixes_pass_and_fail(self):
        write_text(self.root, "Packages/FilaKit/Sources/FilaFileOps/BootstrapLayout.swift", 'let p = "/var/jb"\nlet r = "/rootfs"\n')
        write_text(self.root, "Packages/FilaKit/Sources/FilaProtocol/Wire.swift", 'let c = ["/Applications/Fila.app/Fila"]\n')
        write_text(self.root, "Filad/Clean.swift", '// comment mentioning "/var/jb" is fine\nlet ok = "hello"\n')
        self.assertEqual(checker.check_no_hardcoded_prefixes(self.root), [])

        write_text(self.root, "Filad/Bad1.swift", 'let p = "/var/jb/usr/bin"\n')
        write_text(self.root, "Fila/Bad2.swift", 'let p = "/rootfs/etc/hosts"\n')
        write_text(self.root, "Filad/Bad3.swift", 'let app = "/Applications/Fila.app/Fila"\n')
        errors = checker.check_no_hardcoded_prefixes(self.root)
        self.assertEqual(len(errors), 3, errors)

    def test_fila_operation_surface_pass_and_fail(self):
        write_text(
            self.root,
            "Packages/FilaKit/Sources/FilaProtocol/Wire.swift",
            "public enum FilaOperation: UInt64 {\n    case hello = 1\n    case openPath = 4\n}\n",
        )
        self.assertEqual(checker.check_fila_operation_surface(self.root), [])

        write_text(
            self.root,
            "Packages/FilaKit/Sources/FilaProtocol/Wire.swift",
            "public enum FilaOperation: UInt64 {\n    case readFile = 1\n    case writeFile = 2\n    case exec = 3\n    case runCommand = 4\n}\n",
        )
        errors = checker.check_fila_operation_surface(self.root)
        self.assertEqual(len(errors), 4, errors)

    def test_no_system_trash_pass_and_fail(self):
        write_text(
            self.root,
            "Packages/FilaKit/Sources/FilaProtocol/FilaTrash.swift",
            '// Never use ".Trash"\npublic enum FilaTrash {\n    public static let directoryName = ".fila-trash"\n    public static let originAttribute = "wiki.qaq.fila.origin"\n}\n',
        )
        self.assertEqual(checker.check_no_system_trash(self.root), [])

        write_text(self.root, "Packages/FilaKit/Sources/FilaFileOps/BadTrash.swift", 'let path = "/var/mobile/.Trash/501"\n')
        errors = checker.check_no_system_trash(self.root)
        self.assertTrue(any("BadTrash.swift" in e and ".Trash" in e for e in errors), errors)

    def test_no_project_generators_pass_and_fail(self):
        self.assertEqual(checker.check_no_project_generators(self.root), [])
        write_text(self.root, "project.yml", "name: Fila\n")
        (self.root / "Tuist").mkdir()
        errors = checker.check_no_project_generators(self.root)
        self.assertEqual(len(errors), 2, errors)

    def test_dependency_versions_pass_and_fail(self):
        write_text(
            self.root,
            "Packages/FilaKit/Package.swift",
            minimal_package_swift(deps_block='// never use .exact("1.0.0")\n.package(url: "https://example.com/A.git", from: "1.0.0"),'),
        )
        self.assertEqual(checker.check_dependency_versions(self.root), [])

        write_text(
            self.root,
            "Packages/FilaKit/Package.swift",
            minimal_package_swift(deps_block='.package(url: "https://example.com/A.git", exact: "1.0.0"),'),
        )
        errors = checker.check_dependency_versions(self.root)
        self.assertEqual(len(errors), 1, errors)

    def test_pbxproj_integrity_pass_and_fail(self):
        write_text(self.root, "Fila.xcodeproj/project.pbxproj", minimal_pbxproj())
        self.assertEqual(checker.check_pbxproj_integrity(self.root), [])

        write_text(self.root, "Fila.xcodeproj/project.pbxproj", minimal_pbxproj(duplicate_id=True, bad_product_ref=True))
        errors = checker.check_pbxproj_integrity(self.root)
        self.assertTrue(any("duplicate object ID" in e for e in errors), errors)
        self.assertTrue(any("productRef" in e and "WrongProduct" in e for e in errors), errors)

    def test_no_wrapper_build_flags_pass_and_fail(self):
        write_text(self.root, "Packages/FilaKit/Sources/FilaClient/LocalFileService.swift", "#if targetEnvironment(simulator)\n#endif\n")
        write_text(self.root, "Fila/Shell.swift", "#if canImport(UIKit)\n#endif\n")
        self.assertEqual(checker.check_no_wrapper_build_flags(self.root), [])

        write_text(self.root, "Fila/BadFlag.swift", "#if SANDBOXED\n#elseif targetEnvironment(simulator)\n#endif\n")
        errors = checker.check_no_wrapper_build_flags(self.root)
        self.assertEqual(len(errors), 2, errors)

    def test_debian_maintainer_scripts_pass_and_fail(self):
        write_text(self.root, "Packaging/DEBIAN/postinst", "#!/bin/sh\n# avoid mkdir -p\nmkdir -m 0755 /var/mobile/Documents\n")
        self.assertEqual(checker.check_debian_maintainer_scripts(self.root), [])

        write_text(self.root, "Packaging/DEBIAN/postinst", "#!/bin/sh\nmkdir -p /var/mobile/Documents/wiki.qaq.fila\n")
        errors = checker.check_debian_maintainer_scripts(self.root)
        self.assertEqual(len(errors), 1, errors)

    def test_localization_catalogues_pass_and_fail(self):
        write_text(
            self.root,
            "Scripts/check-extracted-strings.py",
            'TARGETS = [("Fila", "Fila.build", "Fila/Resources/Localizable.xcstrings")]\n',
        )
        write_text(
            self.root,
            "Fila/Resources/Localizable.xcstrings",
            complete_xcstrings({
                "%lld files in %@": {"ja": "%2$@ に %1$lld 件のファイル"},
                "Done": {},
            }),
        )
        self.assertEqual(checker.check_localization_catalogues(self.root), [])

        # Add unregistered catalogue, missing locale, and format mismatch
        write_text(
            self.root,
            "Fila/Resources/Localizable.xcstrings",
            complete_xcstrings({
                "%lld files in %@": {"ja": None, "de": "%@ Dateien"},
            }),
        )
        write_text(self.root, "Frameworks/NewMod/Localizable.xcstrings", complete_xcstrings({"Hi": {}}))
        errors = checker.check_localization_catalogues(self.root)
        self.assertTrue(any("not registered" in e and "NewMod" in e for e in errors), errors)
        self.assertTrue(any("missing translation" in e and "ja" in e for e in errors), errors)
        self.assertTrue(any("format specifiers" in e and "de" in e for e in errors), errors)

    def test_macho_adapter_pass_and_fail(self):
        write_text(self.root, "Packages/FilaKit/Sources/FilaFormats/Ok.swift", "// Never call MachOFile(url:)\nlet x = 1\n")
        self.assertEqual(checker.check_macho_adapter(self.root), [])

        write_text(self.root, "Packages/FilaKit/Sources/FilaFormats/Bad.swift", "let f = try MachOFile(url: url)\n")
        errors = checker.check_macho_adapter(self.root)
        self.assertEqual(len(errors), 1, errors)

    def test_process_spawning_pass_and_fail(self):
        write_text(
            self.root,
            "Packages/FilaKit/Sources/FilaFileOps/Jobs/ArchiveHelperRun.swift",
            "let r = posix_spawn(&pid, helper, nil, nil, argv, envp)\n",
        )
        write_text(
            self.root,
            "Packages/FilaKit/Sources/FilaFormats/FormatFailure.swift",
            "enum FormatFailure { case system(errno: Int32) }\nlet f = FormatFailure.system(errno: 1)\n",
        )
        self.assertEqual(checker.check_process_spawning(self.root), [])

        write_text(
            self.root,
            "Packages/FilaKit/Sources/FilaFileOps/BadSpawn.swift",
            'let p = Process()\nlet t: NSTask? = nil\n_ = popen("ls", "r")\n_ = system("ls")\n_ = posix_spawn(nil, nil, nil, nil, nil, nil)\n',
        )
        errors = checker.check_process_spawning(self.root)
        self.assertEqual(len(errors), 5, errors)

    def test_alert_global_config_pass_and_fail(self):
        write_text(
            self.root,
            "Fila/Application/AppDelegate.swift",
            "AlertControllerConfiguration.accentColor = .systemBlue\n",
        )
        write_text(
            self.root,
            "Fila/Interface/Feedback/PermanentDeleteConfirmation.swift",
            "AlertControllerConfiguration.accentColor = .systemRed\n",
        )
        write_text(
            self.root,
            "Fila/Interface/Settings/SettingsViewController.swift",
            "let c = AlertControllerConfiguration.accentColor\nlet eq = AlertControllerConfiguration.accentColor == .systemRed\n",
        )
        self.assertEqual(checker.check_alert_global_config(self.root), [])

        write_text(
            self.root,
            "Fila/Interface/Settings/SettingsViewController.swift",
            "AlertControllerConfiguration.accentColor = .systemRed\n",
        )
        errors = checker.check_alert_global_config(self.root)
        self.assertEqual(len(errors), 1, errors)


if __name__ == "__main__":
    unittest.main()
