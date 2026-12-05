# Size discipline

A source file that is too long rarely got there in one pull request.
It grows a few dozen lines at a time, each landing reviewed on its own
merits, and none of them is the one that made it large -- so a reviewer
scoped to a diff cannot see the sum, and "this file was already huge"
is not a finding against the branch in front of them. The source size
ratchet closes that gap by making growth a decision somebody writes
down instead of a drift nobody sees.

It is inherited from shakenfist/development, which measures it across
the fleet as the
[source-size-ratchet](https://github.com/shakenfist/development/blob/main/docs/audits/source-size-ratchet.md)
consistency criterion.

## The source file ratchet

`tools/source-size-ratchet.py` lists every tracked source file longer
than 1,500 lines in `tools/source-size-baseline`, with its length. A
listed file may stay exactly that long for ever. It may not grow, and
no new file may cross the line, unless the pull request that does it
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

## When a file does cross the line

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

## What the ratchet does not do

It does not judge whether the code is well shaped, and it does not ask
anyone to split a baselined file. The policy half of that argument --
what a reviewer should ask of a long file, and why splitting at a line
number rather than a seam is worse than not splitting at all -- is
shakenfist/development's
[source-file-size shared block](https://github.com/shakenfist/development/blob/main/templates/shared-blocks/source-file-size.md).
