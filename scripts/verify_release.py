#!/usr/bin/env python3
"""Verify semantic version consistency and staged release artifacts."""

import os
import sys
from dataclasses import dataclass, field

MAX_MANIFEST_BYTES = 64 * 1024
MAX_DOCUMENT_BYTES = 1024 * 1024
ARCHIVE_MAGIC = b"!<arch>\n"
ARCHIVE_HEADER_LEN = 60
ARCHIVE_PREFIX_LEN = len(ARCHIVE_MAGIC) + ARCHIVE_HEADER_LEN
REQUIRED_PACKAGE_PATHS = (
    "build.zig",
    "build.zig.zon",
    "src",
    "CHANGELOG.md",
    "LICENSE",
    "README.md",
)
PACKAGE_FILES = ("build.zig.zon", "CHANGELOG.md", "LICENSE", "README.md")


class VerifyError(Exception):
    pass


@dataclass
class Options:
    prefix: str = "zig-out"
    tag: str = None
    library_name: str = None


@dataclass
class Manifest:
    name: str
    version: str
    fingerprint: int
    minimum_zig_version: str
    dependencies: tuple = field(default_factory=tuple)
    paths: list = field(default_factory=list)


def _read_bytes(path, limit):
    try:
        with open(path, "rb") as handle:
            data = handle.read(limit + 1)
    except OSError as exc:
        raise VerifyError(f"cannot read {path}: {exc.strerror or exc}") from exc
    if len(data) > limit:
        raise VerifyError(f"cannot read {path}: file too large")
    return data


def _read_text(path, limit):
    try:
        return _read_bytes(path, limit).decode("utf-8")
    except UnicodeDecodeError as exc:
        raise VerifyError(f"cannot read {path}: invalid UTF-8") from exc


def parse_options(args):
    options = Options()
    index = 0
    while index < len(args):
        arg = args[index]
        if arg.startswith("--prefix="):
            options.prefix = arg[len("--prefix="):]
        elif arg == "--prefix":
            index += 1
            if index >= len(args):
                raise VerifyError("missing value for --prefix")
            options.prefix = args[index]
        elif arg.startswith("--tag="):
            options.tag = arg[len("--tag="):]
        elif arg == "--tag":
            index += 1
            if index >= len(args):
                raise VerifyError("missing value for --tag")
            options.tag = args[index]
        elif arg.startswith("--library-name="):
            options.library_name = arg[len("--library-name="):]
        elif arg == "--library-name":
            index += 1
            if index >= len(args):
                raise VerifyError("missing value for --library-name")
            options.library_name = args[index]
        else:
            raise VerifyError(f"unknown argument {arg}")
        index += 1
    if not options.prefix:
        raise VerifyError("empty --prefix")
    if options.tag is not None and not options.tag:
        raise VerifyError("empty --tag")
    if options.library_name is not None and not options.library_name:
        raise VerifyError("empty --library-name")
    return options


def _tokenize(source):
    tokens = []
    index = 0
    while index < len(source):
        char = source[index]
        if char in " \t\r\n":
            index += 1
            continue
        if char == "/" and index + 1 < len(source) and source[index + 1] == "/":
            while index < len(source) and source[index] != "\n":
                index += 1
            continue
        if char == '"':
            index += 1
            chars = []
            while index < len(source):
                char = source[index]
                if char == '"':
                    index += 1
                    break
                if char == "\\":
                    index += 1
                    if index >= len(source):
                        raise VerifyError("build.zig.zon is invalid or declares dependencies")
                    escape = source[index]
                    simple = {
                        "n": "\n",
                        "r": "\r",
                        "t": "\t",
                        '"': '"',
                        "\\": "\\",
                    }
                    if escape in simple:
                        chars.append(simple[escape])
                        index += 1
                        continue
                    raise VerifyError("build.zig.zon is invalid or declares dependencies")
                if char == "\n":
                    raise VerifyError("build.zig.zon is invalid or declares dependencies")
                chars.append(char)
                index += 1
            else:
                raise VerifyError("build.zig.zon is invalid or declares dependencies")
            tokens.append(("string", "".join(chars)))
            continue
        if char in ".{}=":
            tokens.append((char, char))
            index += 1
            continue
        if char == ",":
            tokens.append((",", ","))
            index += 1
            continue
        if char == "-" or char.isdigit():
            start = index
            if char == "-":
                index += 1
            if index + 1 < len(source) and source[index] == "0" and source[index + 1] in "xX":
                index += 2
                digits_start = index
                while index < len(source) and source[index] in "0123456789abcdefABCDEF":
                    index += 1
                if index == digits_start:
                    raise VerifyError("build.zig.zon is invalid or declares dependencies")
            else:
                while index < len(source) and source[index].isdigit():
                    index += 1
            tokens.append(("number", source[start:index]))
            continue
        if char.isalpha() or char == "_":
            start = index
            while index < len(source) and (
                source[index].isalnum() or source[index] in "_-"
            ):
                index += 1
            tokens.append(("ident", source[start:index]))
            continue
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    return tokens


def _parse_container(tokens, position):
    position += 1
    fields = {}
    values = []
    while True:
        if position >= len(tokens):
            raise VerifyError("build.zig.zon is invalid or declares dependencies")
        if tokens[position][0] == "}":
            position += 1
            break
        if (
            tokens[position][0] == "."
            and position + 2 < len(tokens)
            and tokens[position + 1][0] == "ident"
            and tokens[position + 2][0] == "="
        ):
            if values:
                raise VerifyError("build.zig.zon is invalid or declares dependencies")
            key = tokens[position + 1][1]
            if key in fields:
                raise VerifyError("build.zig.zon is invalid or declares dependencies")
            value, position = _parse_value(tokens, position + 3)
            fields[key] = value
        else:
            if fields:
                raise VerifyError("build.zig.zon is invalid or declares dependencies")
            value, position = _parse_value(tokens, position)
            values.append(value)
        if position >= len(tokens):
            raise VerifyError("build.zig.zon is invalid or declares dependencies")
        if tokens[position][0] == ",":
            position += 1
            continue
        if tokens[position][0] == "}":
            position += 1
            break
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    return ("container", fields, values), position


def _parse_value(tokens, position):
    if position >= len(tokens):
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    kind, value = tokens[position]
    if kind == "string":
        return value, position + 1
    if kind == "number":
        try:
            return int(value, 0), position + 1
        except ValueError as exc:
            raise VerifyError("build.zig.zon is invalid or declares dependencies") from exc
    if kind == ".":
        if position + 1 >= len(tokens):
            raise VerifyError("build.zig.zon is invalid or declares dependencies")
        next_kind, next_value = tokens[position + 1]
        if next_kind == "{":
            return _parse_container(tokens, position + 1)
        if next_kind == "ident":
            return ("enum", next_value), position + 2
    raise VerifyError("build.zig.zon is invalid or declares dependencies")


def parse_manifest(source):
    try:
        tokens = _tokenize(source)
        value, position = _parse_value(tokens, 0)
        if position != len(tokens):
            raise VerifyError("build.zig.zon is invalid or declares dependencies")
    except VerifyError:
        raise
    if value[0] != "container" or value[2]:
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    fields = value[1]
    required = {
        "name",
        "version",
        "fingerprint",
        "minimum_zig_version",
        "dependencies",
        "paths",
    }
    if set(fields) != required:
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    if fields["name"] != ("enum", "tempus"):
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    version = fields["version"]
    if not isinstance(version, str):
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    fingerprint = fields["fingerprint"]
    if (
        not isinstance(fingerprint, int)
        or isinstance(fingerprint, bool)
        or not 0 <= fingerprint < 1 << 64
    ):
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    minimum_zig_version = fields["minimum_zig_version"]
    if not isinstance(minimum_zig_version, str):
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    dependencies = fields["dependencies"]
    if (
        dependencies[0] != "container"
        or dependencies[1]
        or dependencies[2]
    ):
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    paths_value = fields["paths"]
    if (
        paths_value[0] != "container"
        or paths_value[1]
        or any(not isinstance(path, str) for path in paths_value[2])
    ):
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    return Manifest(
        name="tempus",
        version=version,
        fingerprint=fingerprint,
        minimum_zig_version=minimum_zig_version,
        dependencies=(),
        paths=list(paths_value[2]),
    )


def _valid_package_path(path):
    if not path or path.startswith("/") or "\\" in path:
        return False
    if len(path) >= 2 and path[1] == ":":
        return False
    for part in path.split("/"):
        if part in ("", ".", ".."):
            return False
    return True


def verify_manifest(manifest):
    if manifest.dependencies:
        raise VerifyError("build.zig.zon is invalid or declares dependencies")
    if manifest.minimum_zig_version != "0.17.1":
        raise VerifyError(
            f"manifest minimum_zig_version is not 0.17.1: "
            f"{manifest.minimum_zig_version}"
        )
    if not manifest.paths:
        raise VerifyError("manifest declares no package paths")
    seen = set()
    for path in manifest.paths:
        if not _valid_package_path(path):
            raise VerifyError(f"manifest package path is invalid: {path}")
        if path in seen:
            raise VerifyError(f"manifest package path is duplicated: {path}")
        seen.add(path)
    for required in REQUIRED_PACKAGE_PATHS:
        if required not in seen:
            raise VerifyError(
                f"manifest package paths are missing required entry: {required}"
            )
    if "scripts" in seen:
        raise VerifyError("manifest package paths must not include scripts")


def verify_manifest_sources(paths):
    for path in paths:
        if not os.path.exists(path):
            raise VerifyError(
                f"manifest package path does not exist: {path}: FileNotFound"
            )


def _is_ascii_digit(char):
    return "0" <= char <= "9"


def _is_ascii_alnum(char):
    return _is_ascii_digit(char) or "a" <= char <= "z" or "A" <= char <= "Z"


def _valid_identifier(identifier, leading_zero_allowed):
    if not identifier:
        return False
    all_digits = True
    for char in identifier:
        if _is_ascii_digit(char):
            continue
        all_digits = False
        if _is_ascii_alnum(char) or char == "-":
            continue
        return False
    if (
        all_digits
        and not leading_zero_allowed
        and len(identifier) > 1
        and identifier[0] == "0"
    ):
        return False
    return True


def _valid_identifiers(value, leading_zero_allowed):
    if not value:
        return False
    return all(
        _valid_identifier(part, leading_zero_allowed) for part in value.split(".")
    )


def _valid_core_number(value):
    if not value or not all(_is_ascii_digit(char) for char in value):
        return False
    return not (len(value) > 1 and value[0] == "0")


def is_semver(version):
    if not version:
        return False
    remaining = version
    if "+" in remaining:
        plus = remaining.index("+")
        if not _valid_identifiers(remaining[plus + 1:], True):
            return False
        remaining = remaining[:plus]
    if "-" in remaining:
        dash = remaining.index("-")
        if not _valid_identifiers(remaining[dash + 1:], False):
            return False
        remaining = remaining[:dash]
    parts = remaining.split(".")
    return len(parts) == 3 and all(_valid_core_number(part) for part in parts)


def extract_changelog_version(changelog):
    for raw_line in changelog.split("\n"):
        line = raw_line.strip(" \t\r")
        if not line.startswith("## ["):
            continue
        start = len("## [")
        end = line.find("]", start)
        if end < 0:
            raise VerifyError(f"malformed changelog heading: {line}")
        version = line[start:end]
        if version == "Unreleased":
            continue
        if not is_semver(version):
            raise VerifyError(f"changelog heading is not semantic versioning: {version}")
        return version
    raise VerifyError("CHANGELOG.md has no semantic version heading")


def _semver_token_char(char):
    return _is_ascii_alnum(char) or char in ".+-"


def _version_after_boundary(text, end):
    if end >= len(text):
        return True
    char = text[end]
    if not _semver_token_char(char):
        return True
    if char != ".":
        return False
    next_index = end + 1
    return next_index >= len(text) or not _semver_token_char(text[next_index])


def _text_mentions_version(text, version):
    if not version:
        return False
    start = 0
    while True:
        index = text.find(version, start)
        if index < 0:
            return False
        before_index = index - 1 if index > 0 and text[index - 1] == "v" else index
        before_ok = before_index == 0 or not _semver_token_char(text[before_index - 1])
        if before_ok and _version_after_boundary(text, index + len(version)):
            return True
        start = index + 1


def verify_version(manifest_version, changelog, readme, tag):
    if not is_semver(manifest_version):
        raise VerifyError(
            f"manifest version is not semantic versioning: {manifest_version}"
        )
    changelog_version = extract_changelog_version(changelog)
    if manifest_version != changelog_version:
        raise VerifyError(
            f"manifest version {manifest_version} does not match latest "
            f"changelog version {changelog_version}"
        )
    if not _text_mentions_version(readme, manifest_version):
        raise VerifyError(f"README.md does not mention manifest version {manifest_version}")
    if tag is not None:
        if tag != manifest_version and tag != "v" + manifest_version:
            raise VerifyError(
                f"release tag {tag} does not match manifest version {manifest_version}"
            )


def valid_archive_prefix(prefix, file_size):
    if len(prefix) < ARCHIVE_PREFIX_LEN:
        return False
    if prefix[:len(ARCHIVE_MAGIC)] != ARCHIVE_MAGIC:
        return False
    header = prefix[len(ARCHIVE_MAGIC):ARCHIVE_PREFIX_LEN]
    if header[58:60] != b"`\n":
        return False
    size_text = header[48:58].strip(b" ")
    if not size_text or any(not 48 <= byte <= 57 for byte in size_text):
        return False
    member_size = int(size_text)
    if member_size == 0:
        return False
    if file_size < ARCHIVE_PREFIX_LEN:
        return False
    return member_size <= file_size - ARCHIVE_PREFIX_LEN


def verify_library(prefix, library_name_override=None):
    library_name = library_name_override or (
        "tempus.lib" if os.name == "nt" else "libtempus.a"
    )
    library_path = os.path.join(prefix, "lib", library_name)
    try:
        stat = os.stat(library_path)
    except OSError as exc:
        raise VerifyError(
            f"missing static library artifact {library_path}: "
            f"{exc.strerror or exc}"
        ) from exc
    if not os.path.isfile(library_path):
        raise VerifyError(f"static library artifact is not a file: {library_path}")
    if stat.st_size < ARCHIVE_PREFIX_LEN:
        raise VerifyError(
            f"static library artifact is empty or too small: {library_path}"
        )
    try:
        with open(library_path, "rb") as handle:
            prefix_bytes = handle.read(ARCHIVE_PREFIX_LEN)
    except OSError as exc:
        raise VerifyError(
            f"cannot open static library artifact {library_path}: "
            f"{exc.strerror or exc}"
        ) from exc
    if len(prefix_bytes) != ARCHIVE_PREFIX_LEN or not valid_archive_prefix(
        prefix_bytes, stat.st_size
    ):
        raise VerifyError(
            f"static library artifact has invalid or empty archive header: "
            f"{library_path}"
        )


def verify_package_files(prefix):
    for name in PACKAGE_FILES:
        source = _read_bytes(name, MAX_DOCUMENT_BYTES)
        if not source:
            raise VerifyError(f"source package file is empty: {name}")
        installed_path = os.path.join(prefix, "share", "tempus", name)
        installed = _read_bytes(installed_path, MAX_DOCUMENT_BYTES)
        if source != installed:
            raise VerifyError(f"installed package file differs from source: {name}")


def verify(options):
    manifest_source = _read_text("build.zig.zon", MAX_MANIFEST_BYTES)
    manifest = parse_manifest(manifest_source)
    verify_manifest(manifest)
    verify_manifest_sources(manifest.paths)
    changelog = _read_text("CHANGELOG.md", MAX_DOCUMENT_BYTES)
    readme = _read_text("README.md", MAX_DOCUMENT_BYTES)
    verify_version(manifest.version, changelog, readme, options.tag)
    verify_library(options.prefix, options.library_name)
    verify_package_files(options.prefix)
    return manifest.version


def main(argv=None):
    if argv is None:
        argv = sys.argv[1:]
    try:
        options = parse_options(list(argv))
        version = verify(options)
    except VerifyError as exc:
        print(f"error: verify-release: {exc}", file=sys.stderr)
        return 1
    print(f"verify-release: version {version} and artifacts in {options.prefix} verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
