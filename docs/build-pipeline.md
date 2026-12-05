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

The `uefi` dependency is pinned with `=`, not a caret. The crate
releases often and its API surface is the firmware's entire runtime, so
an unannounced minor bump moves everything at once; bumps are taken
deliberately, one at a time, through Renovate. `Cargo.toml` carries the
same note beside the dependency.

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
