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

**NO-GO for both targets (release Xcode 27.2 and beta/RC): the blackpaw-fastlane Apple ID session cannot
authorize downloads from `download.developer.apple.com`.** Probe: `scripts/sdk-index/probe_xip_auth.rb`.

What was tried (Apple requests: 3 probe runs x 2, plus 2 spaceship logins):
1. **Stored session** (`FASTLANE_SESSION`, 5 days old, `dqsid` expired): mint call
   `developerservices2.apple.com/services/download?path=...` (the xcodes `ADCDownloadAuth` step) returned
   HTTP 403 with no `Set-Cookie`; a direct ranged GET of the .xip returned 302 to
   `developer.apple.com/unauthorized/`.
2. **After `refresh_session`** (SMS login 1, fresh session, `dqsid` valid to +30 min, `DES*` to +30 days):
   identical 403 / 302.
3. **Spaceship `Portal.login` with the same Twilio reader** (SMS login 2, session held in memory only):
   same 403 / 302. The jar it returns is still the App Store Connect one.

Cookies in the session, by name: `myacinfo` (domain `apple.com`, session cookie), `DES<hash>` (`idmsa.apple.com`,
30 days), `dqsid` (`appstoreconnect.apple.com`, ~30 min). Portal login adds `dslang`, `site`, `itctx`, `itcdq`,
`aasp`, `appleauth_shld_bt_m`. Only `myacinfo` is valid for the download hosts, and it does not carry
download entitlement: the session is an App Store Connect (iTunes Connect) login, not a Developer-portal
(Olympus/ADC) login. `--use-fastlane-auth` in xcodes imports this same jar, so it would fail identically.
It was not run: it does the same mint call.

Not tried: xcodes' own SRP sign-in (step 3 of the plan). It needs a third SMS login, over the
two-login cap for this spike. The beta target was not requested separately: the failure is at the session, before
the path matters.

Session lifetime: `myacinfo` is a session cookie, `dqsid` lasts ~30 min after login, the `DES` trusted-device
cookie 30 days. `refresh_session` works unattended (SMS read from Twilio in ~1 min).

Next: a Developer-portal sign-in that yields a download-authorized `myacinfo`/`ADCDownloadAuth`. Candidates:
(a) xcodes' own login (`XCODES_USERNAME`/`XCODES_PASSWORD` + SMS code fed from the Twilio reader), whose
cookie is minted for `developerservices2`; (b) keep the `DES` trusted-device cookie so the portal login can skip SMS.
Either needs a decision from Evan before any more SMS logins are spent.
