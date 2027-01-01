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
- Release verification script that parses the manifest to require no
  dependencies and a complete package path set, checks semantic version
  alignment across the manifest, changelog, readme, and optional release tag,
  rejects empty or malformed static library archives, and verifies installed
  package metadata.
- Clean-source package verification tests that copy the manifest path subset
  into a temporary tree and build the package from it.
- Artifact verification in the native CI jobs and pre-commit checks in the lint
  workflow.
- Manual and `/bench` pull request comment benchmark workflow with permission
  checks, pinned revisions, read-only benchmark execution, and artifact results.

### Changed

- Package metadata now lists the changelog and release scripts in its source
  paths.
