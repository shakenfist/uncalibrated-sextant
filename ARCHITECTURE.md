# Architecture

The crate `uncalibrated-sextant` targets `x86_64-unknown-uefi` and
depends on the `uefi` crate, pinned to an exact version in
`Cargo.toml` with its panic-handler, alloc and global-allocator
features enabled. The build runs entirely inside a
`rust:<channel>-slim` Docker image, where `<channel>` is the toolchain
`rust-toolchain.toml` pins and `scripts/rust-docker.sh` reads out of
it, orchestrated by `scripts/build.sh` and a minimal `Makefile`; the
compiled `.efi` binary lands in a named Docker volume
(`uncalibrated-sextant-target`). The entry point initialises the UEFI
helpers, writes a startup banner and the available GOP modes to
serial, constructs the GOP renderer (see below), and hands off to the
scene state machine, which owns every keypress from there on and ends
the run through `scene::shutdown`, which issues a `ResetType::SHUTDOWN`
reset so QEMU receives an ACPI shutdown signal and exits cleanly
without operator intervention.

Why that pipeline is shaped the way it is -- the Docker-only build,
the exact crate pin, the plain-FAT ESP image, unconditional KVM, and
the serial and screenshot paths -- is in
[docs/build-pipeline.md](docs/build-pipeline.md).

There is a host-native launch path beside the Docker build. `scripts/mkesp.sh` runs a
disposable Alpine container (no Dockerfile; `apk add mtools dosfstools`
on demand) to format a 33 MiB FAT32 image and install the binary as
`EFI/BOOT/BOOTX64.EFI`. `scripts/qemu.sh` launches `qemu-system-x86_64`
directly on the host with OVMF pflash firmware (two separate
`OVMF_CODE_4M.fd` / `OVMF_VARS_4M.fd` drives, VARS copied fresh each
run), KVM acceleration, a Q35 machine, a GTK display, and serial output
to `dist/serial.log`. The release path (`make release`) copies the ESP
image to `dist/uncalibrated-sextant.img` and converts it to
`dist/uncalibrated-sextant.qcow2` via `qemu-img convert`. The
`make release-verify` target boots both artifacts headless and polls
the serial log for the banner string within a 30-second timeout.

`src/renderer/` is a GOP-backed text renderer. The
`Renderer` struct owns a `ScopedProtocol<GraphicsOutput>`, attempts
to switch to 1024x768 on construction (falling back to the current
mode if unavailable), and clears the screen to solid black. Every
glyph is sent to the firmware as a separate `BltOp::BufferToVideo`
call, honouring principle 6 — no monolithic framebuffer memcpy.
Nothing writes the linear framebuffer directly: going through `Blt`
leaves pixel-format conversion to the firmware, so the renderer never
handles a mode's channel order.
`draw_telemetry_line` implements dot-leader layout: label from column
0, dots filling to column 40, status field following one space past
the leader; every dot is itself a separate `draw_glyph` call.
The palette is phosphor-green foreground `rgb(51, 150, 51)` on pure
black. Glyph bitmaps come from `src/renderer/font.rs`, which holds
the spleen 8x16 font (BSD-2-Clause; see `LICENSES/FONT_SPLEEN.txt`)
as a `[[u8; 16]; 128]` ASCII table generated once by
`scripts/vendor-font.py` and committed for reproducibility.

The scene state machine is `src/scene.rs`, with the event ring
buffer in `src/event.rs`, the cursor glitch module in `src/cursor.rs`,
and the logo pipeline in `src/logo.rs` and
`scripts/vendor-logo.py`. `Scene`
drives three phases — Awaiting, Booting, Parked — in sequence.
Awaiting and Parked blink a cursor and unblock on the first keypress.
Booting walks a `static BOOT_SCRIPT` of `SceneStep::Telemetry` and
`SceneStep::Line` entries, rendering each with `draw_telemetry_line`
or `draw_line` and pausing 200 ms between lines. The parking screen
appends its SYSTEM ONLINE prompt below the boot transcript; the
screen is not cleared between Booting and Parked, keeping the full
boot log visible. `Scene::draw_chrome` places the Shaken Fist logo in
the top-right corner by calling `Renderer::draw_text_bitmap`; the logo is
re-painted after every `renderer.clear()` call.

`CursorState` in `src/cursor.rs` implements a 1 Hz blink (500 ms on,
500 ms off). On every sixth blink-on transition a 16-bit Fibonacci
LFSR selects one of four broken-glyph variants — `GLYPH_MISSING_PIXEL`
(3x3 centre hole), `GLYPH_SMEARED_EDGE` (right two columns dark),
`GLYPH_SHIFTED_COLUMN` (whole block shifted two pixels right),
`GLYPH_PHOSPHOR_TRAIL` (top three rows dark) — substituted in place of
the canonical solid-block glyph. `CursorState` is shared between
Awaiting and Parked so the LFSR and blink counter carry across
phases.

`RingBuffer<256>` in `src/event.rs` records `Event::Keypress`,
`Event::LineRendered`, and `Event::SceneTransition` events as they
occur, overwriting the oldest entry on overflow. `RingBuffer::iter`
yields events in chronological order; `Phase::tag` returns stable
lowercase phase names for serialised output.

The wire-format types — `Event`, `Phase`, `BootloaderChoice` — and
the TLV encoder itself live in the
[`shakenfist-visual-digest`](https://github.com/shakenfist/visual-digest-rust)
crate, shared with the future Ryll decoder so that producer and
consumer cannot drift. `src/event.rs` re-exports the three event
types via `pub use shakenfist_visual_digest::{...}`, so existing
`crate::event::*` imports keep working unchanged. `RingBuffer<N>` is
Sextant-local: the encoder takes a `&[&Event]` slice that the caller
materialises from its container of choice. `Scene::refresh_digest`
collects `ring.iter()` into a short-lived `Vec<&Event>` (chronological
order; the encoder walks it newest-to-oldest internally) and hands
that slice to `shakenfist_visual_digest::encode`.

The logo pipeline: `scripts/vendor-logo.py` rasterises
`shakenfist-logo-small.svg` via ImageMagick at 300 DPI, resizes to
128x128, thresholds at 50% grey, then flips 2% of pixels using a PRNG
seeded to `0x5EAFED` for reproducibility, and emits `src/logo.rs` as
a row-major packed-bit `[u8; 2048]` const. The logo and the language
probes (below) share `Renderer::draw_text_bitmap`, which tiles a
packed 1-bit-per-pixel bitmap as an 8x16-cell grid (one
`BltOp::BufferToVideo` per cell, principle 6) and accepts widths and
heights that are not multiples of the cell size.

The boot sequence opens with four language-probe lines:
`检测中文支持 ........ 失败` and `हिन्दी समर्थन की जाँच ........ विफल`
are rendered as Unifont bitmaps via `SceneStep::Probe`;
`Detectando soporte para castellano ........ FALLO` and
`Probing for English support ........ OK` are pure ASCII and go
through the existing spleen `SceneStep::Telemetry` path so they
match the rest of the boot transcript visually. (`castellano` is
the formal name of the Spanish language and is the standard term
in Spanish constitutional and official usage; it has no diacritics
and so fits the ASCII-only spleen table without compromise.) The
opening establishes in worldbuilding terms that English is no
longer the default.

`scripts/vendor-language-probes.py` rasterises only the non-Latin
probe lines via ImageMagick + GNU Unifont (used under SIL OFL 1.1;
see `LICENSES/FONT_UNIFONT.txt`) at pointsize 16, packs them as
row-major MSB-leftmost bytes, and emits `src/probes.rs`.
`SceneStep::Probe` carries references to the bitmap pairs;
`Renderer::draw_probe_line` composes a hybrid layout — bitmap
label at column 0, ASCII space + dot leader ending at
`DOT_LEADER_COL = 40`, bitmap status starting at column 41 — so
column alignment with the rest of the boot transcript is preserved.

The AWAITING phase (`Scene::run_awaiting`) draws no text: just a
blinking cursor at the top-left corner with the logo in the
top-right. Diegetically, the system has not yet probed for language
support, so it cannot legitimately prompt in any specific language;
a lone cursor is the language-neutral "ready" signal. The first
keypress transitions to `run_booting`, where the language probes
establish which script the rest of the transcript may use.

`MARGIN_X = MARGIN_Y = 16` overscan margins are applied as a
renderer-level pixel offset added to every `draw_glyph` call, keeping
content clear of scan-line overshoot at the screen edges.

The narrator-leak parentheticals described in DESIGN.md's
`Voice: unreliable narration leaks` section are not present in the
default boot sequence. This is deliberate: they are deferred pending
a diagnostic-mode mechanism that will gate them in a future phase.

The locked-bootloader scene is `src/bootloader.rs`, a
self-contained sub-state-machine that runs
mid-`Scene::run_booting`. `BOOT_SCRIPT` is split
into `BOOT_SCRIPT_PRE` (language probes through `SENSORIUM: nominal`)
and `BOOT_SCRIPT_POST` (the `EMERGENCY SAFE BOOT COMPLETE` line).
`run_booting` walks `BOOT_SCRIPT_PRE`, then calls `bootloader::run`
with shared mutable references to the renderer, ring buffer, and the
scene clock counter (`clock_ms`), then assigns `row = next_row` from
the returned `BootloaderOutcome::Continue` and walks
`BOOT_SCRIPT_POST` starting on that row.

The bootloader's internal state machine runs in this order: (1)
telemetry preamble — two `draw_telemetry_line` calls emitting
`Advanced b64 cryptographic coprocessor: OFFLINE` and `NIST 800-53
SC-28(1) Secret hardening: DISABLED BY CONFIGURATION`, each paced at
`PACE_LINE_MS`; (2) R/I/A prompt loop — polls indefinitely for
`r`/`i`/`a` (case-insensitive), with no indecision timeout; (3) on
Retry, animated `Retrying decryption` dot leader (eight dots, 200 ms
each), clear-and-re-render the prompt in place with an attempt counter
`(attempt N)`, plus a sticky nudge after five retries; (4) on Abort,
cold-reset via `scene::reset_and_park(ResetType::COLD)` — that helper
is `-> !`; (5) on Ignore, blob screen rendering then paste
capture into a fixed `[u8; 64]` buffer; (6) on correct paste, clear
the scene region, render `Booting...`, stall `BOOT_PAUSE_MS`, return
`Continue { next_row }`; (7) on wrong-paste-cap-reached or
silent-wait-elapsed, visible 30 s countdown (in-place two-digit
update per tick) then `BOOTLOADER UNRECOVERABLE. SHUTTING DOWN.`
halt, then `scene::shutdown()`.

Every terminal path -- Abort, bootloader timeout, and the parking
screen's exit -- goes through `scene::reset_and_park(kind)`, which
issues the reset and then parks the CPU in a `hlt` loop if the
firmware returns instead of acting on it. `scene::shutdown()` is the
`ResetType::SHUTDOWN` wrapper the two normal exits use. The helper
exists because `uefi::runtime::reset` returns `()`, so divergence has
to come from the park rather than from the call's type; routing all
three sites through one `-> !` function is what keeps the compiler,
not a reader, responsible for the invariant.

Two independent counters live in the state struct:
`prompt_attempt` (1-indexed count of times the R/I/A prompt has
rendered — incremented on every retry) and `wrong_paste_count` (count
of wrong pastes received at the awaiting-payload prompt). They are
deliberately separate: conflating them would mislead both the operator
and Ryll's future parser, since a retry and a wrong paste mean
different things at different stages of the flow.

Three new `Event` variants were added to `src/event.rs` for the
bootloader scene, each with a stable lowercase tag in the serial
drain:

- `Event::BootloaderDecision { choice: BootloaderChoice, attempt: u32, timestamp_ms }` —
  emitted after each R/I/A keypress. `BootloaderChoice` is `Retry`,
  `Ignore`, or `Abort`, with `tag()` returning `"retry"`, `"ignore"`,
  `"abort"`. Serial format: `type=bootloader_decision choice=<tag>
  attempt=<n>`.
- `Event::PasteReceived { len: usize, correct: bool, timestamp_ms }` —
  emitted on Enter or buffer-fill at the awaiting-paste prompt.
  `correct` carries the validation result explicitly so a parser does
  not have to reconstruct it from the surrounding event sequence.
  Serial format: `type=paste len=<n> correct=<true|false>`.
- `Event::BootloaderTimeout { timestamp_ms }` — emitted when the
  silent-wait timer elapses (60 s idle with buffer empty) or when the
  wrong-paste cap is reached, just before the visible countdown begins.
  Serial format: `type=bootloader_timeout`.

The existing `Phase` enum (`Awaiting`, `Booting`, `Parked`) is
unchanged. The bootloader scene plays entirely within `Phase::Booting`
and emits the new variants for its diagnostic vocabulary.

Two renderer helpers were added alongside the bootloader module
(`src/renderer/mod.rs`): `clear_row`, which issues one
`BltOp::VideoFill` over the writable row (preserving the horizontal
overscan margins), and `draw_text_at`, which blits a string starting
at an arbitrary text-cell column one `draw_glyph` per character
(principle 6). Both are used heavily by the bootloader's in-place
update logic.

The canonical client for the locked-bootloader scene is ryll
(`make spice-ryll`), not remote-viewer — remote-viewer cannot deliver
clipboard paste as Inputs-channel keystrokes when no guest-side
vdagent is present. See the *Locked-bootloader scene* subsection in
README.md for the paste shortcut (`Ctrl+Alt+V`, not `Ctrl+Shift+V`)
and the four flow paths.

**Runtime mode switching.** `Renderer::set_mode(req_w, req_h)` is the
canonical mode-change entry point. It re-walks `gop.modes()`, picks the
nearest available mode via `nearest_mode`, calls `gop.set_mode`, and
always queries back the applied dimensions via `gop.current_mode_info()`
to update the cached `width` / `height` fields. The return value is the
applied (not requested) `(width, height)` pair; this is what the
`ModeSwitch` ring-buffer event carries so ryll-driven assertions see
ground truth, not a best-effort echo of the request. UEFI 2.10 §12.9
specifies that `set_mode` invalidates the framebuffer; honouring that
contract is `Scene::repaint`'s job — every mode switch is followed
immediately by `repaint`, which calls `renderer.clear()`, repaints
chrome, and replays the right prefix of the boot script using the
per-phase `RepaintState` snapshot. `RepaintState` is an enum private to
`src/scene.rs` tracking `Chrome`, `Awaiting`, `BootingPre { played }`,
`BootingBootloader { pre_played }`, `BootingPost { ... }`, and
`Parked { ... }`; each runner updates it at well-defined phase
transitions so `repaint` always has enough state to reconstruct the
screen. The locked-bootloader sub-state-machine is **carved out** from
the mode-key dispatcher: `try_handle_mode_key` is not called from
`src/bootloader.rs`. Mode keys received during the R/I/A or
paste-prompt loops are logged-and-ignored; the `BootingBootloader`
repaint variant is therefore unreachable in production but modelled for
totality with a documented PRE-only fallback.

`src/serial.rs` holds two Serial-protocol writers sharing a
`with_serial` helper that briefly opens
`uefi::proto::console::serial::Serial` via
`open_protocol_exclusive`, hands it to a closure, and drops the
handle on exit. `write_startup_banner` emits a single
`Hello from Uncalibrated Sextant` line at `main` entry; the
release-verify harness greps for this to confirm the binary reached
its entry point. `drain` walks the scene's ring buffer with
`RingBuffer::iter` and writes one CRLF-terminated line per event
(`t=<ms> type=<keypress|line|transition> ...`) with stable
lowercase tags so a future Ryll-side parser can match literally. The
drain is called immediately before `scene::shutdown`, so it
fires only after the operator has advanced past the parking screen.
If no Serial protocol is present (e.g. QEMU invoked without a
`-serial` backend), both writers are silent no-ops and the scene
still shuts down cleanly.

`scripts/screenshot.sh` backs the `make screenshot` target. The
script boots the ESP image with `-display none` and a
QMP Unix socket, waits for the startup banner in the serial log,
sends a synthetic space keypress via QMP `send-key` to advance
AWAITING into the boot sequence, waits for the parking screen to
settle, then issues QMP `screendump` with `format=png` directly to
`docs/images/boot-sequence.png`. A second synthetic keypress
releases the parking screen so the drain runs and the script can
confirm `type=` lines are present in the serial log — the script
fails if the drain produced nothing, making it a full end-to-end
smoke test.

The visual half of the two-channel test architecture is
implemented. `Renderer::draw_digest` renders a
QR Version 5 / ECC Low code into the bottom-right of the
framebuffer; `Scene::refresh_digest` rebuilds the payload from the
ring buffer (now via `shakenfist_visual_digest::encode`) and re-
encodes the QR. The refresh cadence is:
**per painted line** in the boot transcript (`play_script` calls
`refresh_digest` after every `SceneStep` render, covering both
`BOOT_SCRIPT_PRE` and `BOOT_SCRIPT_POST`); **on every cursor blink
transition** in `blink_until_key` (glyph-state comparison, firing
when `glyph != last_glyph`, which covers both AWAITING and PARKED);
**explicitly after drawing the `SYSTEM_ONLINE_TEXT` line** in
`run_parked`; and **inside `Scene::repaint`** after any
framebuffer-invalidating mode switch (unconditional: there is no
carve-out for the bootloader sub-state-machine, so the
`BootingBootloader` repaint variant refreshes like any other). The
locked-bootloader
sub-state-machine holds its own refresh points: `bootloader::run`
takes `&mut DigestRefresher` and `&mut ChannelHashes` so the
sub-state-machine (a `BootloaderScene` helper struct) can refresh at
every named visible-state-change site — 15+ calls covering preamble
lines, R/I/A prompt renders, nudge, retry-dot animation, blob and
input prompt draws, paste-echo per character, post-`PasteReceived` in
both Correct and Wrong branches, success path, and timeout-countdown
ticks — without holding a `&mut Scene` reference. The wire format
(10-byte header + TLV body + CRC32C trailer over the non-digest
framebuffer pixels) is documented in
[docs/visual-digest-format.md](docs/visual-digest-format.md);
`make digest-payload-smoke` is the headless decoder reference.

**Multi-channel rolling hashes.** A `ChannelHashes` struct (from `shakenfist-visual-digest`,
re-imported into `Scene`) carries eight `u32` CRC32C accumulators —
one per `Event` variant — updated on every `push_event` call in
`Scene` and `BootloaderScene`. The CRC chaining
uses `Crc::digest_with_initial` with `resume_initial(f) = (f ^
0xFFFF_FFFF).reverse_bits()` to correctly resume from a previously-
finalized CRC_32_ISCSI value. Schema version 2 adds eight TAG_HASH_*
records (0x11..=0x18, matching the raw tag numbers plus 0x10) to the
TLV payload immediately after the 10-byte header; each is 6 bytes
(tag + len=4 + CRC32C LE). The 48-byte hash block is deducted from
the raw-event budget before truncation, so hash records always survive.
`DIGEST_SCHEMA_VERSION` is 2, which is what tells a decoder to
expect the hash records. Capacity stays V5/L (106 bytes) rather than
V10/L, which does not fit at 640x480 without overlapping bootloader
content; that leaves 44 bytes for raw events, about three records per
frame.

**Refresh cost measurement.** Every
call to `Scene::refresh_digest` is bracketed by reads of the x86
TSC (`core::arch::x86_64::_rdtsc`, stable on Rust 1.88 / the
x86-64-unknown-uefi target). A `RefreshStats` struct on `Scene`
accumulates the per-call tick count into `count`, `total_ticks`,
`max_ticks`, and a 256-entry `sample_ring`. At `Scene::run` entry,
before any rendering, the TSC is calibrated against a single
`uefi::boot::stall(100 ms)` call to produce `ticks_per_ms` (stored
on `Scene`; zero until calibrated). At drain time, `serial::drain`
receives `&RefreshStats` and `ticks_per_ms`, sorts a stack copy of
the sample ring, and emits one final CRLF-terminated line:
`type=refresh_stats count=<n> total_ms=<n> mean_us=<n> max_us=<n>
p99_us=<n>`. This line is after all per-event lines and before ACPI
shutdown; it is not part of the QR TLV payload and does not affect
`make digest-payload-smoke`. It accounts for every refresh site in
the cadence above, which is how the per-line cadence was measured at
about 3% of scene wall-clock rather than assumed to be cheap.

The remaining components still to be built:

- **gRPC-over-serial transport** — structured Ryll-facing event
  channel (pattern from [instar](../instar/)). The current plain-text
  drain is groundwork; the real transport, inbound commands, and
  streaming transmission during the scene are all future work.
- **Simple Pointer Protocol** — mouse / pointer input collector
  pushing into the ring buffer. Deferred; the Booting handshake
  currently requires a keypress only.

Style enforcement is declared in `.pre-commit-config.yaml` and
executed by `scripts/check-rust.sh`, which reuses the Docker
build image so Rust checks never require a host toolchain. The image
tag carries the pinned toolchain version and a hash of the image's
two inputs, the Dockerfile and `rust-toolchain.toml`
(`uncalibrated-sextant-build:<channel>-<hash>`), so that a change to
either moves the tag and rebuilds the image, rather than leaving a
stale image whose toolchain rustup then re-downloads inside every
container.

The GitHub Actions workflows, all on self-hosted runners:

- `pre-commit.yml` is the CI gate. It runs every hook in
  `.pre-commit-config.yaml`, split across two runners by what each
  hook needs: the `pre-commit` job runs the tree-only hooks on a
  static runner, and the `rust-check` job runs `scripts/check-rust.sh`
  -- rustfmt and clippy inside the Docker build image -- on a
  `debian-13-docker` VM runner, which is the only lane here with a
  Docker daemon. A `check_paths` filter job keeps that VM off
  documentation-only pull requests, and a fork guard keeps a fork's
  code off it entirely. The workflow also carries the
  `automated_reviewer` job that calls the shared `pr-auto-review.yml`
  in [shakenfist/actions](https://github.com/shakenfist/actions) once
  the hook suite passes. It is still a lint gate: nothing in CI builds
  the firmware for its real target or boots it, so the QEMU oracles
  (`make digest-payload-smoke`, `scripts/test.sh`) run only on a
  developer's machine.
- `supply-chain.yml` runs `cargo-deny` over the dependency graph
  against the policy in `deny.toml` -- advisories, yanked crates,
  licence compatibility and crate provenance. On pull requests that
  touch `Cargo.toml`, `Cargo.lock`, `deny.toml` or the workflow
  itself, and on a weekly cron, which is the half that catches an
  advisory published against a tree that did not change.
- `secret-scan.yml` runs gitleaks over the branch's whole history, on
  pull requests and on pushes to `develop`, with no path filter.
- `codeql-analysis.yml` scans the Python scripts and the workflow
  definitions. It does not scan the firmware; the workflow explains
  why at length.
- `pr-re-review.yml` and `pr-retest.yml` are the comment-triggered
  developer workflows ("please re-review", "please retest").
  `pr-retest.yml` dispatches whatever the `RETEST_WORKFLOW`
  repository variable names, which here is `pre-commit.yml`.
- `export-repo-config.yml` exports the repository's own GitHub
  settings daily and opens a pull request when they have changed.

Dependency updates arrive from outside the repository. Renovate runs
from a single fleet runner in
[shakenfist/development](https://github.com/shakenfist/development)
which works over every managed repository in one pass, so there is no
Renovate workflow here -- a per-repository copy would race it.
`renovate.json` holds the fleet preset and one local entry. The
author, assignees, cadence, `minimumReleaseAge`, dependency dashboard
and the `pre-commit` manager all live in that preset, so a policy
change reaches the fleet once rather than per repository; the local
entry is a `customManagers` regex for the toolchain pin in
`rust-toolchain.toml`, which no built-in manager reads. See
[docs/build-pipeline.md](docs/build-pipeline.md).
