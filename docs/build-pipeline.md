# The build and run pipeline

[ARCHITECTURE.md](https://github.com/shakenfist/uncalibrated-sextant/blob/develop/ARCHITECTURE.md)
describes what the build, launch and packaging path *is*: the Docker
build image, the ESP assembly step, the QEMU launchers, the release
artifacts and the screenshot capture. This page records why each of
those is shaped the way it is, so that a change to one of them starts
from the constraints rather than from scratch.

## The build runs in Docker, and only in Docker

No host Rust toolchain is required, and none is wanted. The host this
project is developed on carries several Rust projects pinned to
different toolchain versions, and keeping a toolchain out of the host
entirely is what stops them fighting; `ryll`, `instar` and `imago` use
the same pattern. Docker and `pre-commit` are the whole contributor-side
dependency list for building and linting.

The consequence is that every step that needs `cargo` goes through
`scripts/rust-docker.sh`, including the `rust-check` pre-commit hook. A
step that shells out to a host `cargo` will work on the machine it was
written on and nowhere else. The uid, named-volume and file-ownership
mechanics that make the container write host-owned files are documented
in that script, beside the code they constrain.

## The toolchain and the crate pin

`rust-toolchain.toml` is the only place the toolchain is written:
its version, components, targets and profile. The Dockerfile takes
the version as a `RUST_VERSION` build argument with no default, for
its `FROM rust:<channel>-slim` line, and installs the rest by copying
the file in and running `rustup toolchain install` against it.
`scripts/rust-docker.sh` reads the `channel` line out of the file to
form the build argument, and hashes the Dockerfile and the file
together to form the image tag. Two things depend on that
arrangement, and both were broken while the toolchain was also
written in the Dockerfile and the script:

- **The image has to carry the toolchain it will be asked for.** rustup
  honours `rust-toolchain.toml` on every `cargo` invocation. Anything
  it names that the image does not have -- a different channel, or a
  missing component or target -- is downloaded at that point, into the
  container's own writable layer, which `docker run --rm` discards.
  With an image built from a different channel than the pin, every
  `cargo` command re-downloaded the whole toolchain: two of them per
  `scripts/check-rust.sh` run, one per build. Installing from the file
  rather than from a copy of its lists is what keeps a component added
  to the pin from reopening the same gap.
- **The image tag has to move when the image's inputs do.**
  `ensure_image` builds only when the tag is missing, so a tag that
  stays put is never rebuilt. The tag is
  `uncalibrated-sextant-build:<channel>-<hash>`, where the hash covers
  the Dockerfile and `rust-toolchain.toml` -- the only two files the
  build reads -- so a version bump, a component added to the pin and
  an edit to the Dockerfile all rebuild, and nothing else does. The
  channel is there for `docker image ls` to read, not for the
  rebuild. A Renovate bump reaches this only because `renovate.json`
  carries a `customManagers` entry for `rust-toolchain.toml`. There is
  no built-in manager for that file, where the literal
  `FROM rust:1.88-slim` this replaced was read by the dockerfile
  manager for nothing; consolidating the pin without that entry would
  have left it watched by no-one, which is the stale-pin failure mode
  above arriving by a different route. The entry asks the `rust`
  Docker tags rather than the Rust release list, because the value is
  interpolated into `rust:<channel>-slim` and a version with no image
  would fail the build.

The failure mode was invisible, which is why both matter. Because
rustup silently repaired the mismatch at run time, nothing failed; the
cost showed up only as slow commands and a few hundred megabytes of
traffic each time. That is the argument for one pin rather than three
agreeing copies, and for a build argument with no default: a
`docker build` that is not told the version fails on an empty image
name instead of guessing.

Every change to the image's inputs leaves the previous image behind,
around 1.5 GB of it, and `make clean` removes only the two named
volumes and `target`/`dist`. Reclaiming one is a manual
`docker image rm uncalibrated-sextant-build:<old-tag>`; nothing prunes
by repository name, because a parallel checkout on an older pin or
an older Dockerfile would be using that image. CI is unaffected
either way, because its VMs start with no images at all.

The toolchain is also what the `msrv` in `clippy.toml` is *not*. That
value states the oldest Rust the crate's source is allowed to require,
and it is deliberately older than the pinned channel.

The `uefi` dependency is pinned with `=`, not a caret. The crate
releases often and its API surface is the firmware's entire runtime, so
an unannounced minor bump moves everything at once; bumps are taken
deliberately, one at a time, through Renovate. `Cargo.toml` carries the
same note beside the dependency.

0.42 is the worked example of why that matters. It changed
`uefi::runtime::reset` from returning `!` to returning `()`, which the
compiler reports only at call sites that used the call as a tail
expression -- two of the firmware's three terminal paths. The third,
the bootloader's Abort cold reset, called it as a statement and so
compiled unchanged while quietly losing its divergence. The fix was
`scene::reset_and_park(kind) -> !`, which all three sites now share;
see [ARCHITECTURE.md](../ARCHITECTURE.md). The lesson for the next
bump is that a type change in a `!`-returning firmware primitive is
not fully reported by the build, and the call sites have to be
enumerated by hand.

Three features are enabled, and `global_allocator` is not decoration.
`alloc` brings only the crate's heap-aware API surface; it is
`global_allocator` that installs an allocator backed by UEFI boot
services, and without it `Box`, `Vec` and `String` compile and then
fail at run time. A feature trim here is not a compile error, it is a
firmware that hangs.

`x86_64-unknown-uefi` is a Tier 2 target without host tools, and it
builds on stable Rust: `rustup target add` is the whole requirement,
with no nightly channel and no `-Z build-std`. A proposal that needs
nightly for this binary should be read as a reason not to do the thing,
not as a reason to move the pin.

The entry point is the crate's globals-based form -- an argumentless
`#[entry] fn main() -> Status`, `uefi::helpers::init()` first, and
services reached through `uefi::boot`, `uefi::system` and
`uefi::runtime`. Tutorials and answers showing a two-argument
`SystemTable<Boot>` signature predate that change and do not compile.

## The ESP image is plain FAT32, not a partitioned disk

OVMF's removable-media fallback boots `\EFI\BOOT\BOOTX64.EFI` out of a
bare FAT filesystem handed to QEMU as a `-drive`, so the image needs no
partition table and no bootloader install step. `uefi-latency-guest`
wraps its image in GPT, which is the right shape for a disk image
distributed to arbitrary consumers; here the same bare image serves
`make qemu` and both `make release` artifacts, and `make release-verify`
boots each of them. A consumer that needs a partitioned disk would need
the GPT wrapper added, and none has asked for one.

## QEMU runs on the host, with KVM, unconditionally

`scripts/qemu.sh` passes `-enable-kvm` without probing for `/dev/kvm`
and without a software-emulation fallback. The behaviour this harness
exists to observe -- SPICE channel traffic, and later the latency and
throughput of it under load -- is only meaningful at hardware
virtualisation timing. A silent fall back to TCG would still produce
numbers, and they would look like data. A host without `/dev/kvm`
should fail loudly instead.

## Release artifacts are raw and qcow2, and nothing else

`qemu-img convert` would emit VHD and VMDK for one more line each. They
are left out because nothing consumes them: an artifact that is
published is an artifact that has to be verified every release, and
these two are already both verified by `make release-verify`. Add a
format when something asks for it.

## Serial output must go through the Serial protocol

`uefi::helpers::init()` installs a logger, but `log::info!` after it
writes to Simple Text Output -- the GOP console -- not to COM1. Routing
the event drain through the logger therefore paints it on screen and
leaves `dist/serial.log` empty, which is the failure mode to expect if
the drain ever stops appearing there. `src/serial.rs` opens
`uefi::proto::console::serial::Serial` directly for exactly this
reason.

Each drained line is CRLF-terminated. That is what a real serial
terminal expects, and the log file is read by host-side tooling that
does not uniformly normalise a lone LF.

## The screenshot is captured by QMP, and deliberately not a CI gate

`scripts/screenshot.sh` drives a headless QEMU through QMP and issues
`screendump` with `format=png` straight to the output path. QMP is the
most reproducible of the options: no window manager, no VNC scraping,
no `DISPLAY`, and -- since native PNG output -- no ImageMagick
conversion step. VNC plus `vncdotool`, and a GTK window plus `import`,
were both rejected for needing a live display session, which is the
thing the headless path exists to avoid.

The committed PNG is a reference for human eyes, regenerated on demand,
and no pull request is gated on it. The scene is still under aesthetic
iteration, so a pixel diff would fail on every deliberate change and
tell a reviewer nothing. The machine-checkable half of the same frame
is the QR digest in its bottom-right corner, which
`make digest-payload-smoke` decodes and asserts; see
[visual-digest-format.md](visual-digest-format.md).

## What CI checks, and what it still cannot

`pre-commit.yml` runs the whole `.pre-commit-config.yaml` suite, but
not in one job. The `rust-check` hook shells out to
`scripts/check-rust.sh`, which needs a Docker daemon for the build
image, and the static runners have none; so the suite is split by
capability. The `pre-commit` job runs everything that needs only the
tree on a static runner, and the `rust-check` job runs that one hook's
script on a `debian-13-docker` VM runner.

The split is between runners, not between what is and is not checked,
and three details are what make it that:

- **CI runs the script, not its own clippy invocation.**
  `scripts/check-rust.sh` passes `-D warnings`, and `Cargo.toml` sets
  `unwrap_used` and `too_many_lines` to `warn` *because* `-D warnings`
  promotes them. A hand-written `cargo clippy` step in the workflow
  would enforce neither and would still look like a clippy gate.
- **The VM lane is path-filtered.** An ephemeral VM is the expensive
  pool, so a `check_paths` job keeps documentation-only pull requests
  off it. The filter is deliberately written as "everything except
  prose" rather than as a list of the Rust lane's inputs: rustfmt and
  clippy read the toolchain pin, `clippy.toml`, the `Dockerfile`, the
  scripts that run them and `.pre-commit-config.yaml`, and a list of
  inputs is a list to forget to extend.
- **The VM lane is closed to forks.** It executes the pull request's
  Dockerfile, build scripts and every build script and proc macro in
  its lockfile, on a runner inside the CI mesh. A fork pull request
  therefore arrives with its Rust unchecked; push the branch to this
  repository to check it.

What CI still does not do is build the firmware for `x86_64-unknown-uefi`
and boot it. `make digest-payload-smoke`, `scripts/test.sh`,
`scripts/screenshot-modes.sh` and `scripts/verify-release.sh` all run
only on a developer's machine, and the `PUSH-AUDIT.md` runbook is a
developer's too. A green check run means the hooks passed, which is
style, lints, secrets and the agent context -- not that the firmware
works.

## The dependency graph has a policy, and it is not ryll's

`deny.toml` is the policy and `cargo-deny` enforces it, from
`.github/workflows/supply-chain.yml`. Four direct dependencies, 21
crates in the resolved graph -- and it is the 21 that cargo-deny
polices -- is small enough that the question "why is this crate here,
and under what licence" has an answer, and writing the answer down is
what keeps it answerable at eight.

The fleet's reference copy is ryll's, and this one differs in three
places that are worth knowing before editing it:

- **Two targets, not three.** ryll lists three host triples; this
  crate builds the firmware for `x86_64-unknown-uefi` and its unit
  tests for `x86_64-unknown-linux-gnu`, so those two are the graph. A
  dev-dependency or a host-gated dependency is compiled and run here,
  and its advisories and licence are policed like any other; a crate
  only some other platform would pull in is outside the graph.
- **A git source is allowed by name.** `shakenfist-visual-digest` is
  pinned by `rev` to `visual-digest-rust`, because the wire format is
  shared with ryll and cannot live here. `[sources]` is where that
  becomes a decision: a git dependency bypasses crates.io's
  publication record, and naming the one that is meant to be here
  makes a second one an error rather than something that arrives
  unremarked. This is most of what the file buys.
- **MPL-2.0 is allowed for one crate, not in general.** `ucs2` is
  MPL-2.0 and arrives through `uefi`, which uses it for UCS-2 string
  conversion. It is the only MPL-2.0 crate in the graph, and the
  inference that it is one of several is the trap: `ucs2` is part of
  the rust-osdev uefi-rs family, but `uefi`, `uefi-raw` and
  `uefi-macros` are all `MIT OR Apache-2.0`, so the exception covers a
  leaf rather than the firmware's runtime API. It sits in the
  `exceptions` list inside `[licenses]` rather than in the
  allowlist because the reasoning does not generalise: MPL-2.0's
  copyleft is per file, nothing here modifies `ucs2`, and its source
  is published, so linking it into the Apache-2.0 image neither
  relicenses the image nor leaves an obligation unmet. A second
  MPL-2.0 dependency should have to be read the same way instead of
  inheriting this one's answer.

What `cargo-deny` cannot see is the vendored fonts. spleen
(BSD-2-Clause) and GNU Unifont (SIL OFL 1.1) reach the firmware as
generated Rust source, not as crates, so neither licence is in the
allowlist and adding them would read as enforcement of something
nothing enforces. Their terms are in `LICENSES/`, and
[DESIGN.md](https://github.com/shakenfist/uncalibrated-sextant/blob/develop/DESIGN.md)'s
*Aesthetic direction* records why the kernel's GPL console fonts were
ruled out. A new vendored asset is a licence decision that a human
has to make and record there.

It runs on pull requests that touch `Cargo.toml`, `Cargo.lock`,
`deny.toml` or the workflow itself, and on a weekly cron. The cron is
the half that catches what no pull request would: an advisory
published, or a crate yanked, against a tree that did not change.
