# check=skip=InvalidDefaultArgInFrom
# The check above is skipped on purpose. BuildKit warns that
# RUST_VERSION has no default, and no default is the point: see below.
#
# The toolchain version is deliberately not written here.
# scripts/rust-docker.sh reads it out of rust-toolchain.toml and passes
# it in, so the pin lives in exactly one file. There is no default: a
# `docker build` with no --build-arg fails on an empty image tag rather
# than silently producing an image for the wrong toolchain.
ARG RUST_VERSION
FROM rust:${RUST_VERSION}-slim

# The components and targets rust-toolchain.toml asks for, installed
# once at image build time. This list has to stay in step with that
# file. rustup honours rust-toolchain.toml on every cargo invocation,
# and anything it names that the image does not carry is downloaded
# then -- into the container's own writable layer, which `docker run
# --rm` throws away, so the next invocation downloads it again. That
# is a few hundred megabytes per cargo command, and it is why the
# version reaches this file as a build argument instead of being
# pinned here where it could drift.
RUN rustup component add rust-src rustfmt clippy \
 && rustup target add x86_64-unknown-uefi \
 && rustup target add x86_64-unknown-linux-gnu

WORKDIR /work
