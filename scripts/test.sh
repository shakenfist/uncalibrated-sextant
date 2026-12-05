#!/usr/bin/env bash
# Run host-side unit tests for uncalibrated-sextant inside Docker.
#
# The default cargo target is `x86_64-unknown-uefi` (see
# `.cargo/config.toml`), which has no test harness. This script
# overrides the target to `x86_64-unknown-linux-gnu` so the test
# profile picks up `std` and libtest. Only the pure modules
# (`digest`, `event`) compile under the test profile; the
# UEFI-dependent modules in `main.rs` are gated behind
# `#[cfg(not(test))]`.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The image tag, the build argument that carries the toolchain pin and
# the uid and named-volume mechanics all live there, so this script
# cannot drift from build.sh and check-rust.sh the way its own copy of
# them did -- that copy named a toolchain version rust-toolchain.toml
# had already moved past, and ran cargo as root, leaving a root-owned
# target volume for the next host-user build to trip over.
# shellcheck source=scripts/rust-docker.sh
source "$REPO_ROOT/scripts/rust-docker.sh"

ensure_image
rust_docker_prepare

run_in_docker cargo test --target x86_64-unknown-linux-gnu "$@"
