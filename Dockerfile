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

# The components, targets and profile come from rust-toolchain.toml
# itself rather than from a list written here, so the pin file is the
# one place they are named. rustup honours that file on every cargo
# invocation, and anything it names that the image does not carry is
# downloaded then -- into the container's own writable layer, which
# `docker run --rm` throws away, so the next invocation downloads it
# again. That is a few hundred megabytes per cargo command. A copy of
# the list here could drift from the file and reproduce exactly that,
# with nothing to notice, which is why the image installs from the
# file and why the version reaches this file as a build argument
# instead of being pinned here.
#
# `rustup toolchain install` with no argument installs the toolchain
# the file in the current directory names, components and targets
# included; `rustup show` stopped doing that in rustup 1.28. The file
# goes outside /work because the repository is bind-mounted over /work
# at run time, where the checkout's own copy is the one rustup reads.
WORKDIR /toolchain
COPY rust-toolchain.toml .
RUN rustup toolchain install --no-self-update

WORKDIR /work
