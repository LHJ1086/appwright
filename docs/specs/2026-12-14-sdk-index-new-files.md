# SDK index: pick up files new in each Xcode release

Status: draft, 2026-12-14. Amends docs/specs/2026-12-13-sdk-index-automation.md (Build).

## Problem

The automation builds each new SDK index from the previous index's paths (`build_sdk_index.py`
`--from-index`). Files Apple adds in a new SDK are never indexed. The Xcode 27.3 RC1 dry run
failed on one: `Darwin.modulemap:128` needs `os/recursive_lock.h`, which 27.2 didn't have.
The first index came from a traced slice (`build-slice.sh`, `make-sdk-slice.py`), not from
rules that could be re-applied.

## Design

Entry set = previous paths ∪ **additions**. An addition is a regular file or symlink under the
new archive's SDK root (`pick_sdk_root`) that is not in the previous index and whose parent
directory already holds at least one indexed file. Example: `usr/include/os/recursive_lock.h`
is added because `usr/include/os/` already has indexed headers.

- Nested new directories are not added. A whole new framework is out (`Frameworks/New.framework/…`
  has no indexed parent), but new files inside an existing framework's `Headers/` or
  `Modules/` are in.
- The Testing component keeps its globs. This rule applies only to the SDK component.
- Additions are deterministic (sorted) so a rerun reproduces the same index.

**Report.** `--report` and the PR body get an "Added files" section: the count, the total
installed bytes, and the list. If there are more than 50 entries, it shows the first 50 plus
"and N more".

**Cap.** If additions exceed 500 files or 20 MB installed, the PR is a draft titled
"… (large SDK addition)" and the body explains why. The index is still built in full, so a
person can decide whether to merge.

**Verification** is unchanged. The compile check still catches anything the rule misses,
e.g. a header in a brand-new directory.

## Out of scope

- Re-tracing compiles against the new SDK.
- Pruning files a new SDK no longer needs.

## Testing

Unit tests in `test_build_sdk_index.py`. Use a fake archive listing with a new file in a known
directory (added), one in a new directory (not added), and an existing path (unchanged).
Also test the report section, the 50-entry truncation, and the cap.

Acceptance: a dry run on Xcode 27.3 RC1 lists `usr/include/os/recursive_lock.h` under
Added files, and the compile no longer reports "header 'os/recursive_lock.h' not found".
The toolchain-bump failure is still expected until spec C.
