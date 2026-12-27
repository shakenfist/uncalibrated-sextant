# Size discipline

Three checks in this repository measure growth rather than any single
change: a ratchet on source file length, a ratchet on comment block
length, and clippy's `too_many_lines` on function length. All exist
because of the same blind spot. A file or a function that is too long
rarely got there in one pull request. It grows a few dozen lines at a
time, each landing reviewed on its own merits, and none of them is the
one that made it large -- so a reviewer scoped to a diff cannot see
the sum, and "this was already huge" is not a finding against the
branch in front of them.

They are inherited from shakenfist/development, which measures them
across the fleet as the
[source-size-ratchet](https://github.com/shakenfist/development/blob/main/docs/audits/source-size-ratchet.md)
(both ratchets) and
[rust-function-length-lint](https://github.com/shakenfist/development/blob/main/docs/audits/rust-function-length-lint.md)
consistency criteria.

## The source file ratchet

`tools/source-size-ratchet.py` lists every tracked source file longer
than 1,500 lines in `tools/source-size-baseline`, with its length. A
listed file may stay that long for ever. It may not grow more than 5%
past its entry (truncated; the check names files inside that headroom
on every run), and no new file may cross the line, unless the pull request that does it
also edits the baseline -- a one-line diff a reviewer cannot scroll
past.

The script is copied byte for byte from
[templates/source-size-ratchet/](https://github.com/shakenfist/development/tree/main/templates/source-size-ratchet)
in shakenfist/development, and its threshold is a constant rather
than a flag so that one review of the template is a review of every
copy in the fleet. **Do not edit the local copy.** A change belongs in
the template, which is then re-synced here; a copy differing by a byte
is a blob that has to be reviewed again everywhere it is carried.

It runs as the `source-size-ratchet` pre-commit hook, and
`.github/workflows/pre-commit.yml` runs every hook with
`pre-commit run --all-files`, so a branch pushed with `--no-verify`
is still measured on the pull request.

The baseline here is currently empty: the longest source file is
`src/scene.rs` at about 1,150 lines, and nothing has crossed the
threshold. That is the point at which the ratchet costs nothing and is
worth adopting, rather than after a file has already grown past it.

### When a file does cross the line

Raise or add its entry in `tools/source-size-baseline` by hand, in the
same pull request, and say in the description why the file should grow
rather than split. There is no command for this, deliberately: the
hand edit is the question, asked where a reviewer cannot miss it.
`tools/source-size-ratchet.py --update` only ever lowers entries and
drops files that fell back under the threshold, and `--init` is for
adoption only -- run later it silently accepts whatever has grown
since, which is the drift the tool exists to stop.

Shrinking a file by deleting its comments is not one of the honest
fixes. The baseline exists so that a long file's length is visible
without anyone having to delete rationale to get under a line.

### The comment block pass

The same script runs a second ratchet over runs of consecutive line
comments longer than 15 lines, measured per file as a (total, longest)
pair. Its scope is wider than the length pass: `.yaml`, `.yml`, `.toml`,
`.cfg` and `.bash` are read as well as source files. Its baseline is
`tools/comment-block-baseline` and its exclusions are
`tools/comment-block-exclude`; `--report` lists every oversize block
without enforcing anything, and `--init [both|comments|length]` writes
the named baseline.

**This repository enforces the comment pass.**
`tools/comment-block-baseline` was written with `--init comments`
from the tree as it stood on adoption, a starting point rather than an
endorsement. Lengthening one of those blocks, or adding a new one over
15 lines, fails the `source-size-ratchet` hook until its entry is
raised by hand, with the reason in the pull request description.

Two things merge blocks, so a diff that looks small can fail. A blank
line does not separate blocks: comment paragraphs with only blank
lines between them are measured as one, which is why `src/event.rs`
is baselined at 21 though no paragraph in it exceeds 16 lines. And a
diff that adds no comment line can still fail, because deleting the
code between two blocks merges them. The fix is the same hand edit,
or re-separating the blocks with code. Shrinking needs no edit:
`--update` lowers the entries.

`tools/comment-block-exclude` holds the byte-identical copies of
shakenfist/development templates, whose comments can only change in
the template. Every other oversize block is hand-written today. The
generated headers in `src/probes.rs` and `src/logo.rs` are well under
15 lines; if a vendor script ever emits a longer one, the fix is a
pattern in `tools/comment-block-exclude`, not a baseline entry.

## The function length lint

`too_many_lines = "warn"` sits in `[lints.clippy]` in `Cargo.toml`,
and `clippy.toml` sets `too-many-lines-threshold = 75`.
`scripts/check-rust.sh` passes `-D warnings`, so the warning fails the
gate; `warn` rather than `deny` in the manifest keeps a refactor from
being blocked mid-edit, which is the same arrangement `unwrap_used`
uses.

### Where 75 came from

Measured on 2026-12-06 with `cargo clippy --bins` over the single
binary target, counting lines the way clippy does:

| Longer than | Functions |
|-------------|-----------|
| 20 lines | 20 |
| 25 lines | 15 |
| 30 lines | 11 |
| 40 lines | 9 |
| 50 lines | 3 |
| 75 lines | 2 |
| 100 lines | 1 |

The distribution has a wide gap: nothing at all sits between 53 and 98
lines. 75 is inside that gap, which makes it a stable choice in both
directions. Two functions are above it, so the exemption inventory is
something a reviewer reads in one sitting, and the longest function
below it has 23 lines of headroom before it trips -- enough that
ordinary work on it does not keep hitting the lint.

Clippy's own default of 100 would have exempted only one of the two
and left the other, at 99 lines, a single line short of the limit.
A lint that is about to fire on the next edit to an unannotated
function is worse than one with a stated exemption.

The number is this repository's to choose, and re-choosing it means
re-measuring. The comment beside it in `clippy.toml` records what it
was chosen against so that the next person to change it can see.

### Exemptions are `#[expect]`, never `#[allow]`

An exemption is written as:

```rust
#[expect(clippy::too_many_lines, reason = "...")]
```

`#[expect]` is checked by the compiler. Once the function is shortened
back under the threshold the attribute is unfulfilled and rustc warns,
so the exemption is removed when it stops being true. An `#[allow]`
stays for ever and goes stale silently, and a stale exemption is a
licence for the function to grow back.

The reason says why *this* function is long and what splitting it
would cost. It never restates the lint. The two in the tree are:

| Function | Lines | Why |
|----------|-------|-----|
| `serial::drain` | 101 | One match arm per `Event` variant, each a single `writeln!` whose field order is the serial wire format Ryll parses. Per-variant helpers would scatter one format across eight functions and hand each the serial handle that `with_serial` opens exactly once. |
| `Bootloader::run_blob_and_paste` | 99 | Sequential screen layout followed by the paste loop that reads it. The row numbers computed at the top are used throughout and both loop branches re-render the same rows, so a split would thread the layout and the attempt counter through helpers that can only run in this order. |

Note that the exemption reasons themselves lengthen the files they sit
in, which is the one place the two checks pull against each other: an
adopter taking both at once should expect to raise baseline entries
for the prose. Here the two files are far enough under 1,500 lines
that nothing needed raising.

## What none of these checks do

None of them judges whether the code is well shaped. The ratchet
does not ask anyone to split a baselined file. The lint does not ask
anyone to split an exempted function. The comment ratchet does not
ask anyone to cut a baselined block; the fix for an oversize block is
a raised entry with a reason, never deleted rationale. The policy
half of that argument -- what a reviewer should ask of a long file,
and why splitting at a line number rather than a seam is worse than
not splitting at all -- is shakenfist/development's
[source-file-size shared block](https://github.com/shakenfist/development/blob/main/templates/shared-blocks/source-file-size.md).
These checks only make growth a decision somebody writes down
instead of a drift nobody sees.
