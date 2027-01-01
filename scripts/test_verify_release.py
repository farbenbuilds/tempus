#!/usr/bin/env python3
"""Negative tests and clean-package checks for verify_release.py."""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
SCRIPT = SCRIPT_DIR / "verify_release.py"
PACKAGE_FILES = ("build.zig.zon", "CHANGELOG.md", "LICENSE", "README.md")
MANIFEST_PATHS_VALID = (
    '"build.zig", "build.zig.zon", "src", "CHANGELOG.md", '
    '"LICENSE", "README.md"'
)
ARCHIVE_PREFIX_LEN = 68
CLI_TIMEOUT_SECONDS = 30
BUILD_TIMEOUT_SECONDS = 300

sys.path.insert(0, str(SCRIPT_DIR))
import verify_release  # noqa: E402

_old_cwd = None


def setUpModule():
    global _old_cwd
    _old_cwd = os.getcwd()
    os.chdir(REPO_ROOT)


def tearDownModule():
    if _old_cwd is not None:
        os.chdir(_old_cwd)


def make_manifest(
    minimum_zig_version="0.17.1",
    dependencies=".{}",
    paths=MANIFEST_PATHS_VALID,
):
    return (
        ".{\n"
        "    .name = .tempus,\n"
        '    .version = "0.1.0",\n'
        "    .fingerprint = 0x765afcf2d6c49ec6,\n"
        f'    .minimum_zig_version = "{minimum_zig_version}",\n'
        f"    .dependencies = {dependencies},\n"
        f"    .paths = .{{ {paths} }},\n"
        "}\n"
    )


def archive_header(size_text=b"4", terminator=b"`\n"):
    header = bytearray(b" " * ARCHIVE_PREFIX_LEN)
    header[0:8] = b"!<arch>\n"
    header[56:56 + len(size_text)] = size_text
    header[66:66 + len(terminator)] = terminator
    return bytes(header)


class OptionTests(unittest.TestCase):
    def test_option_parsing_accepts_explicit_and_inline_values(self):
        defaults = verify_release.parse_options([])
        self.assertEqual(defaults.prefix, "zig-out")
        self.assertIsNone(defaults.tag)
        self.assertIsNone(defaults.library_name)

        options = verify_release.parse_options(
            ["--prefix", "dist", "--tag=v0.1.0", "--library-name=libcustom.a"]
        )
        self.assertEqual(options.prefix, "dist")
        self.assertEqual(options.tag, "v0.1.0")
        self.assertEqual(options.library_name, "libcustom.a")

        inline = verify_release.parse_options(
            ["--prefix=out", "--tag", "0.1.0", "--library-name", "tempus.lib"]
        )
        self.assertEqual(inline.prefix, "out")
        self.assertEqual(inline.tag, "0.1.0")
        self.assertEqual(inline.library_name, "tempus.lib")

    def test_option_parsing_rejects_missing_and_invalid_values(self):
        cases = (
            ["--unknown"],
            ["--prefix"],
            ["--prefix", ""],
            ["--prefix="],
            ["--tag"],
            ["--tag", ""],
            ["--tag="],
            ["--library-name"],
            ["--library-name", ""],
            ["--library-name="],
        )
        for args in cases:
            with self.subTest(args=args):
                with self.assertRaises(verify_release.VerifyError):
                    verify_release.parse_options(args)

    def test_cli_missing_prefix_diagnostic(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--prefix"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            timeout=CLI_TIMEOUT_SECONDS,
            check=False,
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertEqual(
            result.stderr,
            "error: verify-release: missing value for --prefix\n",
        )


class ManifestTests(unittest.TestCase):
    def expect_manifest_failure(self, source):
        try:
            manifest = verify_release.parse_manifest(source)
            verify_release.verify_manifest(manifest)
        except verify_release.VerifyError:
            return
        self.fail(f"manifest unexpectedly accepted: {source}")

    def test_manifest_accepts_minimal_package_paths(self):
        manifest = verify_release.parse_manifest(make_manifest())
        verify_release.verify_manifest(manifest)
        self.assertEqual(manifest.version, "0.1.0")
        self.assertEqual(len(manifest.paths), 6)

    def test_manifest_rejects_dependencies_and_invalid_paths(self):
        cases = (
            make_manifest(dependencies='.{ .local = .{ .path = "deps/local" } }'),
            make_manifest(
                dependencies='.{ .remote = .{ .url = "https://example.invalid/dep.tar.gz", .hash = "x" } }'
            ),
            make_manifest(minimum_zig_version="0.17.0"),
            make_manifest(
                paths='"build.zig", "build.zig.zon", "src", "CHANGELOG.md", "LICENSE", "README.md", "scripts"'
            ),
            make_manifest(
                paths='"build.zig", "build.zig.zon", "src", "CHANGELOG.md", "LICENSE"'
            ),
            make_manifest(paths=MANIFEST_PATHS_VALID + ', "src"'),
            make_manifest(paths=MANIFEST_PATHS_VALID + ', "/absolute"'),
            make_manifest(paths=MANIFEST_PATHS_VALID + ', "../escape"'),
            make_manifest(paths=MANIFEST_PATHS_VALID + ', "src\\\\windows"'),
            make_manifest(paths=MANIFEST_PATHS_VALID + ', ""'),
            '.{ .name = .tempus, .version = "0.1.0" }',
        )
        for source in cases:
            with self.subTest(source=source):
                self.expect_manifest_failure(source)

    def test_manifest_sources_require_existing_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            missing = str(Path(tmp) / "missing")
            with self.assertRaises(verify_release.VerifyError):
                verify_release.verify_manifest_sources(["build.zig", missing])


class SemverTests(unittest.TestCase):
    def test_semver_accepts_valid_versions_and_rejects_malformed_ones(self):
        valid = (
            "0.1.0",
            "1.2.3",
            "1.2.3-alpha.1",
            "1.2.3+build.5",
            "1.2.3-rc.1+build.5",
            "10.20.30",
        )
        invalid = (
            "",
            "0.1",
            "0.1.0.0",
            "01.2.3",
            "0.02.3",
            "0.2.03",
            "1.2.3-",
            "1.2.3+",
            "1.2.3-01",
            "1.2.3+a..b",
            " 1.2.3",
            "1.2.3 ",
        )
        for version in valid:
            with self.subTest(version=version):
                self.assertTrue(verify_release.is_semver(version))
        for version in invalid:
            with self.subTest(version=version):
                self.assertFalse(verify_release.is_semver(version))


class VersionTests(unittest.TestCase):
    def test_version_aligns_manifest_changelog_readme_and_tag(self):
        changelog = "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - Unreleased\n"
        readme = "Package version `0.1.0` is unreleased.\n"
        verify_release.verify_version("0.1.0", changelog, readme, None)
        verify_release.verify_version("0.1.0", changelog, readme, "0.1.0")
        verify_release.verify_version("0.1.0", changelog, "See tag `v0.1.0`.\n", "v0.1.0")
        verify_release.verify_version("0.1.0", changelog, "Version 0.1.0.\n", None)

    def test_version_rejects_mismatched_tags_changelogs_and_readmes(self):
        changelog = "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - Unreleased\n"
        readme = "Package version `0.1.0` is unreleased.\n"
        for tag in ("v0.1.1", "0.1.1", "v0.1.0-rc.1", "vv0.1.0", "0.1", ""):
            with self.subTest(tag=tag):
                with self.assertRaises(verify_release.VerifyError):
                    verify_release.verify_version("0.1.0", changelog, readme, tag)

        bad_changelogs = (
            "# Changelog\n",
            "## [0.1.0\n",
            "## [Unreleased]\n",
            "## [0.2.0] - Unreleased\n",
            "## [0.2.0] - Unreleased\n## [0.1.0] - Unreleased\n",
        )
        for bad in bad_changelogs:
            with self.subTest(changelog=bad):
                with self.assertRaises(verify_release.VerifyError):
                    verify_release.verify_version("0.1.0", bad, readme, None)

        bad_readmes = (
            "No version here.\n",
            "Version 10.1.0 only.\n",
            "Version 0.1.0-rc.1 only.\n",
            "Version 0.1.0.1 only.\n",
            "Version 0.2.0 only.\n",
        )
        for bad in bad_readmes:
            with self.subTest(readme=bad):
                with self.assertRaises(verify_release.VerifyError):
                    verify_release.verify_version("0.1.0", changelog, bad, None)

        with self.assertRaises(verify_release.VerifyError):
            verify_release.verify_version("0.1", changelog, readme, None)


class ArchiveTests(unittest.TestCase):
    def test_archive_prefix_rejects_empty_and_malformed_headers(self):
        self.assertFalse(verify_release.valid_archive_prefix(b"", 0))
        self.assertFalse(verify_release.valid_archive_prefix(b"!<arch>\n", 8))
        valid = archive_header()
        self.assertTrue(verify_release.valid_archive_prefix(valid, 72))
        self.assertTrue(verify_release.valid_archive_prefix(valid, 4096))
        self.assertFalse(verify_release.valid_archive_prefix(valid[:67], 72))
        self.assertFalse(verify_release.valid_archive_prefix(valid, 71))

        bad_magic = bytearray(valid)
        bad_magic[0] = ord("?")
        self.assertFalse(verify_release.valid_archive_prefix(bytes(bad_magic), 72))

        for size_text, terminator in (
            (b"0", b"`\n"),
            (b"  ", b"`\n"),
            (b"4x", b"`\n"),
            (b"-4", b"`\n"),
            (b"5", b"`\n"),
            (b"4", b"xx"),
        ):
            with self.subTest(size_text=size_text, terminator=terminator):
                header = archive_header(size_text, terminator)
                self.assertFalse(verify_release.valid_archive_prefix(header, 72))

    def test_library_verification_rejects_empty_and_missing_archives(self):
        with tempfile.TemporaryDirectory() as tmp:
            prefix = Path(tmp)
            (prefix / "lib").mkdir()
            with self.assertRaises(verify_release.VerifyError):
                verify_release.verify_library(str(prefix), "tempus-test.a")

            library = prefix / "lib" / "tempus-test.a"
            library.write_bytes(b"!<arch>\n")
            with self.assertRaises(verify_release.VerifyError):
                verify_release.verify_library(str(prefix), "tempus-test.a")

            library.write_bytes(archive_header() + b"xxxx")
            verify_release.verify_library(str(prefix), "tempus-test.a")
            with self.assertRaises(verify_release.VerifyError):
                verify_release.verify_library(str(prefix), "missing.a")


class PackageFileTests(unittest.TestCase):
    def test_installed_package_metadata_must_match_sources(self):
        with tempfile.TemporaryDirectory() as tmp:
            prefix = Path(tmp)
            metadata = prefix / "share" / "tempus"
            metadata.mkdir(parents=True)
            for name in PACKAGE_FILES:
                shutil.copy2(REPO_ROOT / name, metadata / name)
            verify_release.verify_package_files(str(prefix))

            (metadata / "CHANGELOG.md").write_text("changed\n", encoding="utf-8")
            with self.assertRaises(verify_release.VerifyError):
                verify_release.verify_package_files(str(prefix))


class SourcePackageTests(unittest.TestCase):
    def test_clean_source_package_builds_without_scripts(self):
        manifest_source = (REPO_ROOT / "build.zig.zon").read_text(encoding="utf-8")
        manifest = verify_release.parse_manifest(manifest_source)
        verify_release.verify_manifest(manifest)
        self.assertNotIn("scripts", manifest.paths)

        zig = shutil.which("zig")
        self.assertIsNotNone(zig, "zig must be available to build the package subset")
        with tempfile.TemporaryDirectory() as tmp:
            subset = Path(tmp)
            for rel in manifest.paths:
                source = REPO_ROOT / rel
                target = subset / rel
                if source.is_dir():
                    shutil.copytree(source, target)
                else:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(source, target)
            self.assertFalse((subset / "scripts").exists())

            env = os.environ.copy()
            if os.name != "nt":
                shim = subset / ".no-python"
                shim.mkdir()
                for name in ("python", "python3"):
                    path = shim / name
                    path.write_text("#!/bin/sh\nexit 99\n", encoding="utf-8")
                    path.chmod(0o755)
                env["PATH"] = f"{shim}{os.pathsep}{env.get('PATH', '')}"

            for step in ("", "package"):
                argv = [zig, "build", "--cache-dir", ".zig-cache"]
                if step:
                    argv.append(step)
                with self.subTest(step=step or "build"):
                    result = subprocess.run(
                        argv,
                        cwd=subset,
                        env=env,
                        capture_output=True,
                        text=True,
                        timeout=BUILD_TIMEOUT_SECONDS,
                        check=False,
                    )
                    if result.returncode != 0:
                        self.fail(
                            f"{' '.join(argv)} failed:\n{result.stdout}\n{result.stderr}"
                        )

            library_name = "tempus.lib" if os.name == "nt" else "libtempus.a"
            library = subset / "zig-out" / "lib" / library_name
            self.assertTrue(library.is_file())
            with library.open("rb") as handle:
                prefix = handle.read(ARCHIVE_PREFIX_LEN)
            self.assertTrue(
                verify_release.valid_archive_prefix(prefix, library.stat().st_size)
            )
            for name in PACKAGE_FILES:
                installed = subset / "zig-out" / "share" / "tempus" / name
                self.assertEqual(installed.read_bytes(), (REPO_ROOT / name).read_bytes())


if __name__ == "__main__":
    unittest.main()
