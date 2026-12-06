#!/usr/bin/env bash
# Shared helpers for running cargo in the build container as the host user.
# Sourced by build.sh and check-rust.sh.
#
# Running as the host uid keeps files written into the bind-mounted repo
# (notably Cargo.lock) owned by us rather than root. Root-owned files block a
# later host-user run with "Permission denied" and cannot be removed without
# sudo. Build output and the cargo download cache live in named volumes so
# host file ownership stays clean and incremental state persists; Docker
# creates those volumes owned by root, so we make them writable up front.
#
# The sourcing script must set REPO_ROOT before calling these helpers.

# The toolchain version is read out of rust-toolchain.toml rather than
# written here, so that file is the single pin and a Renovate bump to
# it moves the image with it. Renovate has no built-in manager for
# rust-toolchain.toml, so that last clause rests on the customManagers
# entry in renovate.json, added with this script: without it, moving
# the version out of the Dockerfile's `FROM rust:1.88-slim` -- which
# Renovate's dockerfile manager did read -- would have left the pin
# watched by nothing.
#
# The tag has to move whenever the image's inputs do, because
# ensure_image builds only when the tag is missing: a tag that did not
# move would leave anyone who built the image before the change
# running the old one. rustup papers over a stale toolchain -- it
# downloads what the pin names inside every container and --rm
# discards it again -- so the symptom is a few hundred megabytes of
# download per cargo command rather than a build failure, which is how
# it went unnoticed. The inputs are the two files the build reads, the
# Dockerfile and rust-toolchain.toml, so the tag carries a hash of
# both: a component added to the pin or a change to the Dockerfile
# rebuilds exactly as a version bump does. The channel stays in the
# tag ahead of the hash so that `docker image ls` says which toolchain
# an image holds.
#
# The file is tested for before it is read so that the error below is
# the one a developer sees: this runs at source time under the callers'
# `set -euo pipefail`, where a failing command substitution would abort
# the script with the failing command's message, or with none. awk
# stops at the first `channel` line itself rather than being cut off
# by a `head` downstream, which under pipefail could kill it with
# SIGPIPE and abort the caller silently. Splitting on the quotes
# tolerates the spacing and the trailing comment that TOML allows.
if [ ! -f "$REPO_ROOT/rust-toolchain.toml" ]; then
    echo "rust-docker.sh: $REPO_ROOT/rust-toolchain.toml does not exist" >&2
    exit 1
fi
RUST_VERSION="$(awk -F'"' '/^[[:space:]]*channel[[:space:]]*=/ { print $2; exit }' \
    "$REPO_ROOT/rust-toolchain.toml")"
if [ -z "$RUST_VERSION" ]; then
    echo "rust-docker.sh: no channel found in $REPO_ROOT/rust-toolchain.toml" >&2
    exit 1
fi
IMAGE_INPUTS_HASH="$(cat "$REPO_ROOT/Dockerfile" "$REPO_ROOT/rust-toolchain.toml" \
    | sha256sum | cut -c1-12)"
IMAGE_TAG="uncalibrated-sextant-build:${RUST_VERSION}-${IMAGE_INPUTS_HASH}"
TARGET_VOLUME="uncalibrated-sextant-target"
CARGO_VOLUME="uncalibrated-sextant-cargo"
RUST_UID="$(id -u)"
RUST_GID="$(id -g)"

# Build the image if it is missing.
ensure_image() {
    if ! docker image inspect "$IMAGE_TAG" >/dev/null 2>&1; then
        docker build --build-arg "RUST_VERSION=$RUST_VERSION" \
            -t "$IMAGE_TAG" "$REPO_ROOT"
    fi
}

# Make a named volume writable by the host user. Probe as the host uid and
# chown the volume once if needed -- no sudo, and cheap on later runs.
#
# The probe reaches inside the volume rather than testing its root alone. A
# writable root says nothing about what is under it: scripts/test.sh ran cargo
# as root until the commit that added this comment, which left root-owned
# directories such as target/debug inside a volume whose root the host user
# could still write, and cargo failed on the first of them with "Permission
# denied" long after the run that caused it. find quits at the first path owned
# by somebody else, and a traversal error counts as a hit because a directory we
# cannot read needs the same repair.
#
# The walk is deliberately unbounded, and the healthy case is the one that pays
# for it: with nothing foreign to find, find visits every path in the volume
# before exiting. Measured on 2026-12-06 that is 12ms over the target volume
# (1,484 paths) and 7ms over the cargo volume (1,071), against roughly a second
# of container start either side of it, so bounding the depth would save about
# 1% of the probe and give up the only shapes that need the depth: a root-owned
# file under target/<triple>/<profile>/deps sits four levels down, and arrives
# whenever cargo runs as root into directories that already exist.
#
# The repair runs in the project's own image rather than pulling alpine: a root
# container with a project volume mounted is no place for an unpinned
# third-party image, which is exactly the kind of input [sources] in deny.toml
# exists to rule out. ensure_image has already built this one, so it also saves
# a pull on every fresh CI VM, where both volumes are new and therefore always
# root-owned. No -u, so it runs as root and can chown.
_ensure_volume_writable() {
    local vol="$1"
    if ! docker run --rm -u "$RUST_UID:$RUST_GID" -v "$vol":/probe "$IMAGE_TAG" \
            sh -c '[ -w /probe ] &&
                   [ -z "$(find /probe ! -user "$(id -u)" -print -quit 2>&1)" ]' \
            >/dev/null 2>&1; then
        echo "Fixing ownership of the $vol volume ..."
        docker run --rm -v "$vol":/probe "$IMAGE_TAG" \
            chown -R "$RUST_UID:$RUST_GID" /probe
    fi
}

# Prepare the named volumes and heal a Cargo.lock left root-owned by an older
# run, so cargo (and pre-commit's end-of-file-fixer) can write it.
rust_docker_prepare() {
    _ensure_volume_writable "$TARGET_VOLUME"
    _ensure_volume_writable "$CARGO_VOLUME"
    if [ -e "$REPO_ROOT/Cargo.lock" ] && [ ! -w "$REPO_ROOT/Cargo.lock" ]; then
        echo "Fixing ownership of Cargo.lock ..."
        docker run --rm -v "$REPO_ROOT/Cargo.lock":/fixme "$IMAGE_TAG" \
            chown "$RUST_UID:$RUST_GID" /fixme
    fi
}

# Run a cargo command in the build container as the host user. CARGO_HOME lives
# in its own volume (not under target/) so `cargo clean` cannot wipe the cache.
run_in_docker() {
    docker run --rm \
        -u "$RUST_UID:$RUST_GID" \
        -e HOME=/cargo \
        -e CARGO_HOME=/cargo \
        -v "$REPO_ROOT":/work \
        -v "$TARGET_VOLUME":/work/target \
        -v "$CARGO_VOLUME":/cargo \
        -w /work \
        "$IMAGE_TAG" \
        "$@"
}
