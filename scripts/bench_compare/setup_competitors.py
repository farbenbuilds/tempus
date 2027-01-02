#!/usr/bin/env python3
"""Fetch pinned competitors and build ReleaseFast comparison harnesses."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from bench_compare import COMPETITORS, DEFAULT_LIBRARIES, resolve_cache_dir
else:
    from . import COMPETITORS, DEFAULT_LIBRARIES, resolve_cache_dir

HARNESS_DIR = Path(__file__).resolve().parent / "harnesses"
ZIO_OPTIONS_TEMPLATE = """pub const backend: ?[]const u8 = "io_uring";
pub const scheduling: []const u8 = "work_stealing";
pub const resolve_beneath_mode: []const u8 = "strict";
pub const no_hacks: bool = false;
pub const scheduler_metrics: bool = true;
pub const debug_cancel: bool = false;
"""
LIBUV_COMMON_SOURCES = (
    "src/alloc.c",
    "src/fs-common.c",
    "src/fs-poll.c",
    "src/idna.c",
    "src/inet.c",
    "src/net-common.c",
    "src/random.c",
    "src/strscpy.c",
    "src/strtok.c",
    "src/thread-common.c",
    "src/threadpool.c",
    "src/timer.c",
    "src/uv-common.c",
    "src/uv-data-getter-setters.c",
    "src/version.c",
)
LIBUV_POSIX_SOURCES = (
    "src/unix/async.c",
    "src/unix/core.c",
    "src/unix/dl.c",
    "src/unix/fs.c",
    "src/unix/getaddrinfo.c",
    "src/unix/getnameinfo.c",
    "src/unix/loop-watcher.c",
    "src/unix/loop.c",
    "src/unix/pipe.c",
    "src/unix/poll.c",
    "src/unix/process.c",
    "src/unix/random-devurandom.c",
    "src/unix/signal.c",
    "src/unix/stream.c",
    "src/unix/tcp.c",
    "src/unix/thread.c",
    "src/unix/tty.c",
    "src/unix/udp.c",
)
LIBUV_LINUX_SOURCES = (
    "src/unix/linux.c",
    "src/unix/procfs-exepath.c",
    "src/unix/random-getrandom.c",
    "src/unix/random-sysctl-linux.c",
    "src/unix/proctitle.c",
)
LIBUV_SOURCES = LIBUV_COMMON_SOURCES + LIBUV_POSIX_SOURCES + LIBUV_LINUX_SOURCES


class SetupError(RuntimeError):
    """Structured setup failure with a stable reason."""

    def __init__(self, reason, detail=""):
        super().__init__(reason if not detail else f"{reason}: {detail}")
        self.reason = reason
        self.detail = detail


class PinMismatchError(SetupError):
    """Pinned checkout revision does not match the expected commit."""


def _capture(command, run, cwd=None, env=None):
    try:
        return run(
            list(command),
            cwd=None if cwd is None else str(cwd),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError as exc:
        raise SetupError("command_failed", str(exc)) from exc


def _require_success(result, action):
    if getattr(result, "returncode", 1) == 0:
        return result
    detail = (getattr(result, "stderr", "") or getattr(result, "stdout", "") or "").strip()
    if len(detail) > 4000:
        detail = detail[-4000:]
    raise SetupError(action, detail)


def verify_checkout_pin(source_dir, expected_revision, run=None):
    """Run git rev-parse HEAD and require the pinned revision."""
    if run is None:
        run = subprocess.run
    result = _capture(["git", "rev-parse", "HEAD"], run, cwd=source_dir)
    _require_success(result, "git_rev_parse_failed")
    head = (result.stdout or "").strip()
    if head != expected_revision:
        raise PinMismatchError(
            "revision_mismatch",
            f"expected {expected_revision} but found {head or '<empty>'}",
        )
    return head


def materialize_checkout(
    name,
    cache_dir,
    skip_fetch=False,
    environ=None,
    run=None,
):
    if name not in COMPETITORS:
        raise SetupError("unknown_library", name)
    if run is None:
        run = subprocess.run
    env = os.environ if environ is None else environ
    info = COMPETITORS[name]
    override = env.get(info["source_env"], "")
    if override:
        source_dir = Path(override)
        if not source_dir.is_dir():
            raise SetupError("source_dir_missing", f"{info['source_env']}={source_dir}")
        verify_checkout_pin(source_dir, info["revision"], run)
        return source_dir
    source_dir = Path(cache_dir) / "sources" / name
    if (source_dir / ".git").exists():
        try:
            verify_checkout_pin(source_dir, info["revision"], run)
            return source_dir
        except PinMismatchError:
            if skip_fetch:
                raise
    if skip_fetch:
        raise SetupError("checkout_missing", str(source_dir))
    if source_dir.exists():
        shutil.rmtree(source_dir)
    source_dir.mkdir(parents=True, exist_ok=True)
    steps = (
        ["git", "init"],
        ["git", "fetch", "--depth", "1", info["repo"], info["revision"]],
        ["git", "checkout", "--detach", "FETCH_HEAD"],
    )
    for command in steps:
        _require_success(_capture(command, run, cwd=source_dir), "git_fetch_failed")
    verify_checkout_pin(source_dir, info["revision"], run)
    return source_dir


def zio_options_path(cache_dir):
    return Path(cache_dir) / "build" / "zio_build_options.zig"


def write_zio_options(cache_dir):
    path = zio_options_path(cache_dir)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(ZIO_OPTIONS_TEMPLATE, encoding="ascii")
    return path


def tempus_prefix(cache_dir):
    return Path(cache_dir) / "tempus-prefix"


def tempus_build_command(zig, cache_dir):
    return [
        zig,
        "build",
        "bench-install",
        "-Dbench-optimize=fast",
        "--prefix",
        str(tempus_prefix(cache_dir)),
        "--cache-dir",
        str(Path(cache_dir) / "zig-cache"),
    ]


def libuv_build_command(zig, source_dir, harness_dir, output, cache_dir):
    del cache_dir
    command = [
        zig,
        "cc",
        "-O3",
        "-DNDEBUG",
        "-D_GNU_SOURCE",
        "-D_POSIX_C_SOURCE=200112",
        "-D_FILE_OFFSET_BITS=64",
        "-D_LARGEFILE_SOURCE",
        "-I",
        str(Path(source_dir) / "include"),
        "-I",
        str(Path(source_dir) / "src"),
        "-I",
        str(harness_dir),
        "-o",
        str(output),
    ]
    for name in (
        "libuv_bench.c",
        "libuv_core.c",
        "libuv_tcp.c",
        "libuv_udp.c",
    ):
        command.append(str(Path(harness_dir) / name))
    for name in LIBUV_SOURCES:
        command.append(str(Path(source_dir) / name))
    command.extend(["-lpthread", "-ldl", "-lrt"])
    return command


def libxev_build_command(zig, source_dir, harness_dir, output, cache_dir):
    root = (Path(harness_dir) / "libxev_bench.zig").as_posix()
    xev = (Path(source_dir) / "src" / "main.zig").as_posix()
    cache = (Path(cache_dir) / "zig-cache").as_posix()
    binary = Path(output).as_posix()
    return [
        zig,
        "build-exe",
        "-O",
        "ReleaseFast",
        "--dep",
        "xev",
        f"-Mroot={root}",
        "-O",
        "ReleaseFast",
        f"-Mxev={xev}",
        "--cache-dir",
        cache,
        f"-femit-bin={binary}",
    ]


def zio_build_command(zig, source_dir, harness_dir, output, cache_dir):
    root = (Path(harness_dir) / "zio_bench.zig").as_posix()
    zio = (Path(source_dir) / "src" / "zio.zig").as_posix()
    options = zio_options_path(cache_dir).as_posix()
    cache = (Path(cache_dir) / "zig-cache").as_posix()
    binary = Path(output).as_posix()
    return [
        zig,
        "build-exe",
        "-lc",
        "-O",
        "ReleaseFast",
        "--dep",
        "zio",
        f"-Mroot={root}",
        "-O",
        "ReleaseFast",
        "--dep",
        "zio_build_options",
        f"-Mzio={zio}",
        "-O",
        "ReleaseFast",
        f"-Mzio_build_options={options}",
        "--cache-dir",
        cache,
        f"-femit-bin={binary}",
    ]


ZIX_OPTIONS_TEMPLATE = """pub const version = "{version}";
pub const user_agent = "{user_agent}";
"""


def zix_build_dir(cache_dir):
    return Path(cache_dir) / "build" / "zix"


def zix_options_path(cache_dir):
    return zix_build_dir(cache_dir) / "zon_options.zig"


def zix_dictionary_path(cache_dir):
    return zix_build_dir(cache_dir) / "brotli_dictionary.bin"


def read_zix_metadata(source_dir):
    zon_path = Path(source_dir) / "build.zig.zon"
    try:
        text = zon_path.read_text(encoding="utf-8")
    except OSError as exc:
        raise SetupError("missing_zix_metadata", str(zon_path)) from exc
    version = re.search(r'\.version\s*=\s*"([^"]+)"', text)
    user_agent = re.search(r'\.user_agent\s*=\s*"([^"]+)"', text)
    if version is None or user_agent is None:
        raise SetupError("invalid_zix_metadata", str(zon_path))
    return version.group(1), user_agent.group(1)


def write_zix_options(source_dir, cache_dir):
    version, user_agent = read_zix_metadata(source_dir)
    path = zix_options_path(cache_dir)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        ZIX_OPTIONS_TEMPLATE.format(version=version, user_agent=user_agent),
        encoding="ascii",
    )
    return path


def zix_dictionary_gen_command(zig, source_dir, cache_dir, output):
    generator = (
        Path(source_dir) / "src" / "utils" / "compression" / "brotli_dictionary.gen.zig"
    ).as_posix()
    return [
        zig,
        "build-exe",
        "-O",
        "ReleaseFast",
        f"-Mroot={generator}",
        "--cache-dir",
        (Path(cache_dir) / "zig-cache").as_posix(),
        f"-femit-bin={Path(output).as_posix()}",
    ]


def prepare_zix_build(source_dir, cache_dir, zig, run=None, env=None):
    if run is None:
        run = subprocess.run
    cache_dir = Path(cache_dir)
    write_zix_options(source_dir, cache_dir)
    output = zix_dictionary_path(cache_dir)
    output.parent.mkdir(parents=True, exist_ok=True)
    if output.is_file() and output.stat().st_size > 0:
        return output
    name = "brotli_dictionary_gen.exe" if os.name == "nt" else "brotli_dictionary_gen"
    generator_binary = zix_build_dir(cache_dir) / name
    _run_build(
        zix_dictionary_gen_command(zig, source_dir, cache_dir, generator_binary),
        None,
        run,
        env=env,
    )
    _run_build([str(generator_binary), str(output)], None, run, env=env)
    if not output.is_file():
        raise SetupError("missing_artifact", str(output))
    return output


def zix_build_command(zig, source_dir, harness_dir, output, cache_dir):
    root = (Path(harness_dir) / "zix_bench.zig").as_posix()
    zix = (Path(source_dir) / "src" / "lib.zig").as_posix()
    options = zix_options_path(cache_dir).as_posix()
    dictionary = zix_dictionary_path(cache_dir).as_posix()
    cache = (Path(cache_dir) / "zig-cache").as_posix()
    binary = Path(output).as_posix()
    return [
        zig,
        "build-exe",
        "-O",
        "ReleaseFast",
        "--dep",
        "zix",
        f"-Mroot={root}",
        "-O",
        "ReleaseFast",
        "--dep",
        "zon_options",
        "--dep",
        "brotli_dictionary.bin",
        f"-Mzix={zix}",
        "-O",
        "ReleaseFast",
        f"-Mzon_options={options}",
        "-O",
        "ReleaseFast",
        f"-Mbrotli_dictionary.bin={dictionary}",
        "--cache-dir",
        cache,
        f"-femit-bin={binary}",
    ]


def _run_build(command, cwd, run, env=None):
    result = _capture(command, run, cwd=cwd, env=env)
    _require_success(result, "build_failed")
    return result


def tempus_binary_name():
    return "tempus-bench.exe" if os.name == "nt" else "tempus-bench"


def build_tempus(zig, repo_root, cache_dir, run=None):
    if run is None:
        run = subprocess.run
    cache_dir = Path(cache_dir)
    output = cache_dir / "bin" / tempus_binary_name()
    output.parent.mkdir(parents=True, exist_ok=True)
    _run_build(tempus_build_command(zig, cache_dir), repo_root, run)
    installed = tempus_prefix(cache_dir) / "bin" / tempus_binary_name()
    if not installed.is_file():
        raise SetupError("missing_artifact", str(installed))
    shutil.copy2(installed, output)
    return output


def build_competitor(name, zig, source_dir, cache_dir, run=None, env=None):
    if run is None:
        run = subprocess.run
    cache_dir = Path(cache_dir)
    output = cache_dir / "bin" / COMPETITORS[name]["binary"]
    output.parent.mkdir(parents=True, exist_ok=True)
    if name == "libuv":
        command = libuv_build_command(zig, source_dir, HARNESS_DIR, output, cache_dir)
    elif name == "libxev":
        command = libxev_build_command(zig, source_dir, HARNESS_DIR, output, cache_dir)
    elif name == "zio":
        write_zio_options(cache_dir)
        command = zio_build_command(zig, source_dir, HARNESS_DIR, output, cache_dir)
    elif name == "zix":
        prepare_zix_build(source_dir, cache_dir, zig, run=run, env=env)
        command = zix_build_command(zig, source_dir, HARNESS_DIR, output, cache_dir)
    else:
        raise SetupError("unknown_library", name)
    _run_build(command, None, run, env=env)
    if not output.is_file():
        raise SetupError("missing_artifact", str(output))
    return output


def parse_libraries(text):
    names = [item.strip() for item in text.split(",") if item.strip()]
    if not names:
        raise SetupError("no_libraries", "")
    seen = set()
    result = []
    for name in names:
        if name in seen:
            continue
        if name != "tempus" and name not in COMPETITORS:
            raise SetupError("unknown_library", name)
        seen.add(name)
        result.append(name)
    return result


def build_library(name, zig, cache_dir, repo_root, skip_fetch=False, environ=None, run=None):
    if name == "tempus":
        return build_tempus(zig, repo_root, cache_dir, run=run)
    source_dir = materialize_checkout(
        name,
        cache_dir,
        skip_fetch=skip_fetch,
        environ=environ,
        run=run,
    )
    return build_competitor(name, zig, source_dir, cache_dir, run=run)


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", default=None)
    parser.add_argument("--libraries", default=",".join(DEFAULT_LIBRARIES))
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--skip-fetch", action="store_true")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    try:
        cache_dir = resolve_cache_dir(args.cache_dir)
        libraries = parse_libraries(args.libraries)
    except (SetupError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    cache_dir.mkdir(parents=True, exist_ok=True)
    repo_root = Path(__file__).resolve().parents[2]
    failures = []
    for name in libraries:
        try:
            binary = build_library(name, args.zig, cache_dir, repo_root, args.skip_fetch)
        except SetupError as exc:
            detail = f" ({exc.detail})" if exc.detail else ""
            print(f"error: {name}: {exc.reason}{detail}", file=sys.stderr)
            failures.append({"library": name, "reason": exc.reason, "detail": exc.detail})
            continue
        print(f"built {name}: {binary}")
    if failures:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
