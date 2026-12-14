# SDK index automation

Status: approved 2026-12-13 (self-hosted runner variant)

## Problem

The app downloads the iOS SDK on device from Apple's Xcode .xip using a committed index
(`scripts/sdk-index/iphoneos-27.2.json`, pinned by sha256 in `SDKCatalog.swift`). Building
that index is manual: someone signs in to Apple, downloads the ~2 GB .xip, re-cuts the slice
with the matching Xcode, runs `build_sdk_index.py`, and pastes the hash. Every Xcode release
needs this again. Guest tests also need Swift Testing (Testing.framework, `_Testing_*`
overlays, `lib_TestingInterop.dylib`) indexed as a separate component, which is the same job.

## Goal

A scheduled job that notices a new Xcode release, builds the SDK and Testing indexes straight
from Apple's .xip with no one at the keyboard, and opens a PR. People review and merge the PR;
adopting a new index in a release stays a human decision.

## Non-goals

- Auto-merging, bumping the app's pin in a release, or publishing anything.
- Toolchain upgrades. A newer SDK may need a newer on-device compiler; the job reports that
  (see Verification) but does not fix it.
- Bundling any Apple binary in the IPA or the repo. Indexes hold only paths, offsets and hashes.

## Design

**Where it runs: a private companion repo on a self-hosted runner.** A private repo,
`blackpaw-studio/appwright-sdk-index`, holds only the workflow (weekly `schedule` +
`workflow_dispatch`). It runs on a self-hosted GitHub Actions runner on Dionysus (launchd
service), which checks out the public appwright repo and runs its scripts. Why:
- No secrets in GitHub. The 1Password service account token stays in the runner's host
  environment; the workflow uses `op run` with references only.
- Private repo: no fork PRs, no public logs. Self-hosted: no Actions minutes.
- Dionysus already has Xcode, `op`, Ruby/fastlane and disk; heavy steps run under `heavy`.
- Risk accepted: anyone with write access to the companion repo can run code on Dionysus with
  vault access. Today that is Evan and his agents only.

**Apple auth: reuse blackpaw-fastlane's session.** `FASTLANE_SESSION` (1Password item in
`blackpaw studio`) is kept fresh by `refresh_session` (SMS 2FA through Twilio, no prompts). The
session belongs to the paid team, so Xcode betas are in reach later. The job shares it with
new-ios-app CI; a refresh writes the new session back for both. The job turns it into a
download cookie (`ADCDownloadAuth`) for `download.developer.apple.com`.
Unproven: see Phase 0.

**Detect:** read `https://xcodereleases.com/data.json`; take the newest final release (RCs
optional via flag) whose version is newer than the pinned one and has no open PR.

**Build:** stream the .xip over HTTP range requests (new `HTTPRangeReader` for
`build_sdk_index.py`; nothing written to disk except the output JSON).
- Entry set without the matching Xcode installed: the previous index's paths, plus the Testing
  set (from `scripts/spike/testing-xip-cost.py`). Paths missing from the new archive are
  reported in the PR; new SDK files the compile needs are caught by Verification.
- `--component sdk|testing`: Testing files are rooted at `<platform>/Developer`, not the SDK.
  One JSON per component (`iphoneos-<ver>.json`, `iphoneos-<ver>-testing.json`).

**Verification before opening the PR:** assemble the SDK from the new index the same way the
device does, then run the existing host e2e compile (`scripts/sdk-e2e.sh`) and the guest-tests
sample against it. A failure still opens the PR, as a draft with the log, so a toolchain mismatch
is visible.

**PR:** opened on the public repo with a fine-grained PAT (contents + pull requests on
`blackpaw-studio/appwright` only), held in 1Password. Branch `sdk-index/<ver>`, adds the JSON files and updates the pinned hashes in
`SDKCatalog.swift`, body lists version, .xip URL/size, missing paths and verification result.
Then a Leo Chat post to Evan.

**Failure handling:** an auth failure, an unreachable .xip or a changed archive format posts once
to Leo Chat and stops; the job never retries in a loop.

## Phases

0. **Auth spike (gate).** On Dionysus, under `op run`: can the fastlane session (after
   `refresh_session`) fetch `Range: bytes=0-0` of the Xcode 27.2 .xip? Try xcodes'
   `--use-fastlane-auth` path, then the `developerservices2` download-path call. If neither
   works, try xcodes' own Developer-portal sign-in with the same Twilio SMS reader. If none
   works, stop and bring it back.
1. `HTTPRangeReader` + `--component` + Testing index for 27.2 (unblocks guest tests Step 1a).
2. Detect/build/verify/PR script, run by hand once.
3. Companion repo, self-hosted runner, PAT, weekly workflow. Each setup step (repo creation,
   runner install, PAT) is shown to Evan before it runs.

## Success criteria

- One manual run produces a PR for Xcode 27.2 whose SDK index is byte-identical to the
  committed one, plus a Testing index that the guest-tests sample builds and runs against.
- After the schedule is on, a new Xcode release produces a PR (or one Leo Chat failure post)
  within a week, with no human steps except reviewing it.
- No secret appears in argv on shared machines, logs, the repo, or the PR.

## Phase 0 result (2026-12-13)

**GO for both targets, with the existing `FASTLANE_SESSION` and no extra SMS login.** Probe:
`scripts/sdk-index/probe_xip_auth.rb` (run under `op run` with the session as an `op://` reference).

| Target | Result |
|---|---|
| (a) Xcode 27.2 .xip | `Range: bytes=0-1023` returns 206, bytes start `xar!`, Content-Range total 2,045,843,072 (matches) |
| (b) newest RC, Xcode 27.3 RC (from xcodereleases `data.json`) | 206, `xar!`, total 2,072,504,600 |

**Method (xcodes' own, read from XcodesKit/XcodesLoginKit source).** POST
`https://developer.apple.com/services-account/QH65B2/downloadws/listDownloads.action` with the session
cookies. The 200 response (~1.8 MB JSON, the download list) sets `ADCDownloadAuth` and `DSESSIONID`;
sending those plus `myacinfo` to `download.developer.apple.com` authorizes the .xip. Nothing else is needed.

**Why the first spike failed.** It used `developerservices2.apple.com/services/download?path=...` (the "mint").
xcodes itself notes that call returns 403 for Xcode versions since Nov 2022 (it works for runtimes) and
replaced it with the listDownloads POST. The session was never the problem, so the xcodes SRP login and
the extra SMS login were not needed and were not spent. (Earlier in this spike, two SMS logins went to
`refresh_session` and a spaceship `Portal.login`; the 1Password session is fresh as of 00:26 UTC.)

**Cookies, by name.**
- From `FASTLANE_SESSION`; only `myacinfo` (domain `apple.com`, session cookie) is sent to the download
  hosts. `DES<hash>` (`idmsa.apple.com`, 30 days) and `dqsid` (`appstoreconnect.apple.com`, ~30 min) are not
  used by this path.
- Minted per run: `ADCDownloadAuth` (`apple.com`, expires ~30 h after issue), `DSESSIONID`
  (`developer.apple.com`, session). Mint them fresh at the start of each job run (one POST); never persist them.

**Session lifetime and SMS.** `myacinfo` is a session cookie: its server-side lifetime is not documented
and was not measured here (the first spike's 5-day-old session was not retried with listDownloads). The `DES`
cookie is the trusted-device token (30 days) but spaceship's login does not present it back, so each
`refresh_session` costs one SMS. Treat the session as valid until listDownloads returns non-200.

**Persistence for the job.** Nothing new to store: keep reading `FASTLANE_SESSION` from the existing
1Password item, and when listDownloads is not 200 run `refresh_session` once (it writes the new session
back via `op item edit`, as blackpaw-fastlane's `op_secret_store` does) and retry once; a second failure is
the "post once to Leo Chat and stop" case. Phase 1 `HTTPRangeReader` should send the three cookies above as one
`Cookie` header and re-run listDownloads if a range request returns 302/401 mid-run. The .xip URL stays
`links.download.url` from xcodereleases.com.
