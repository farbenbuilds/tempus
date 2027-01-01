# Changelog

All notable changes to tempus are documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the package uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - Unreleased

### Added

- Fixed-seed cancellation and close stress coverage plus timer ordering and
  boundary cases.
- Native and Linux forced epoll/io_uring backend parity fixtures with a shared
  TCP session fixture.
- Pure benchmark measurement validation for every emitted record, rejecting
  workload failures, incomplete operations, unexpected bytes, allocations after
  initialization, leaked bytes, and batch overruns.
- Compile-only cross-target coverage for ARM32 (`arm-linux-musleabihf`) in the
  21-target matrix.
- Package build step that installs the static library with the manifest,
  license, readme, and changelog metadata.
- Python standard-library release verification script with negative tests for
  manifest dependency and path checks, semantic version alignment, optional
  release tags, static library archives, and installed package metadata.
- Clean-source package verification that copies the manifest path subset into
  a temporary tree and builds it without scripts or a Python runtime.
- Python release tests and clean package checks in CI with bounded subprocess
  timeouts, including Python verification on Linux, macOS, Windows, Nix, and
  FreeBSD jobs.
- Artifact verification in the native CI jobs and pre-commit checks in the lint
  workflow.
- Manual and `/bench` pull request comment benchmark workflow with permission
  checks, pinned revisions, read-only benchmark execution, and artifact results.

### Changed

- Timer scheduling now merges an O(1) intrusive immediate FIFO for eligible
  zero-delay arms with O(log n) deadline-heap operations under strict
  age-relative deadline/sequence ordering. A local `timer_churn` comparison
  measured 15,984,424 to 19,524,919 ops/s (backends io_uring), 16,231,104 to 17,755,618
  ops/s (backends epoll), and 18,103,446 to 19,770,152 ops/s (parity io_uring),
  all with zero failures and zero post-init allocations; these are local
  in-tree measurements, not an external parity pass.
- Release tooling now uses concise Python standard-library scripts under
  `scripts/`; library builds and Zig tests do not require Python.
- Package metadata now lists the changelog alongside the manifest, license, and
  readme; release scripts and Nix tooling stay out of fetched packages.
