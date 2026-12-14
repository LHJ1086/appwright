# SDK index runner (Ghast)

Weekly job that detects a new Xcode release, builds the SDK and Testing indexes, and opens a PR on this repo. It runs from a private companion repo, `blackpaw-studio/appwright-sdk-index`, on a Ghast ephemeral runner. Spec: `docs/specs/2026-12-13-sdk-index-automation.md`.

## How it runs

- Label: `runs-on: blackpaw-macos-tahoe-xcode-27-2` (bare label, no `self-hosted`). Ghast clones a fresh Tart macOS VM per job, JIT-registers it, runs one job and deletes it.
- Hosts: Evan's laptop (Primary) and Dionysus (Standby). Whichever has a free slot takes the job.
- Release candidates: scheduled runs pick up Xcode RCs as well as finals (betas never). A manual run has an `include_rc` input, default on. An RC's PR is titled "…release candidate N…" and its body opens with a banner. A newer RC or the final of that version opens a new PR, and the job then closes the older open `sdk-index/<version>[-rc<N>]` PR with a link and deletes its branch, so only the latest is open. If the RC PR was already merged, the final's PR replaces its index (same file names) and pin.
- Nothing persists between jobs, and the VM can't reach the host. Internet egress works. There is no `heavy` queue, no `~/.cache`, no runner to maintain.
- The image's system Ruby is 2.6, so `scripts/sdk-index/setup-ruby.sh` installs Homebrew `ruby@3.4` on each run (plain `ruby` is 4.x, too new for the lockfile's Bundler 2.5.16) and puts it and its bundler first on PATH.
- The job's steps: checkout of this repo, `scripts/sdk-index/setup-ruby.sh`, `scripts/sdk-index/preflight.sh` (fails with one clear message if python3, ruby 3+, bundler, git, gh or Xcode is missing; Homebrew is used only by setup-ruby.sh), `scripts/sdk-index/install-op.sh`, `scripts/sdk-index/fastlane_fetch.sh` (deploy-key clone of blackpaw-fastlane at the pinned SHA, then `bundle install`), then `run_update.sh`; an `always()` step removes the key file.
- `op` is pinned in `install-op.sh` (version and SHA-256 of the official universal pkg, unpacked to `$RUNNER_TEMP/op-bin`, no sudo). To bump: see the header of that script.
- blackpaw-fastlane is private. `fastlane_fetch.sh` reads a read-only deploy key from the vault (`op://appwright-sdk-index/blackpaw-fastlane deploy key/private key`) with `op run`, writes it to a mode-600 file in `$RUNNER_TEMP` (deleted right after the clone and again in the cleanup step), and clones over SSH with `IdentitiesOnly=yes` and the pinned github.com host key in `scripts/sdk-index/github_known_hosts` (from `api.github.com/meta`). `fastlane_checkout.rb` still verifies HEAD is the pinned SHA. If the item is missing the step fails with a message naming it.
- Gems install frozen from the clone's `Gemfile.lock` into `$RUNNER_TEMP/gems` (`BUNDLE_PATH`, `BUNDLE_FROZEN`, no sudo); `with-apple-cookie`'s `bundle exec` inherits them.
- Secrets: only the org secret `OP_SERVICE_ACCOUNT_TOKEN`, used through `op run` (never `op read`, `--reveal` or echo). The PR uses the PAT from the vault; the failure issue uses the job's `GITHUB_TOKEN` (`issues: write`).

## 1. Secrets (by hand, in the UI)

1. 1Password: vault `appwright-sdk-index` with items `Apple`, `Twilio` (restricted key) and `GitHub Personal Access Token` (fine-grained, scoped to `blackpaw-studio/appwright`: contents and pull requests read/write).
2. A service account scoped to that vault only; copy its token.
3. Deploy key for blackpaw-fastlane (read-only), then store it and destroy the local copy:

```sh
ssh-keygen -t ed25519 -N '' -C 'appwright-sdk-index deploy key' -f /tmp/bp-fastlane-deploy
gh repo deploy-key add /tmp/bp-fastlane-deploy.pub --repo blackpaw-studio/blackpaw-fastlane --title 'appwright-sdk-index (read-only)'
# 1Password: vault appwright-sdk-index, new SSH Key item "blackpaw-fastlane deploy key", import /tmp/bp-fastlane-deploy
# (the CLI reference reads field "private key"; `deploy-key add` is read-only unless --allow-write is passed)
shred -u /tmp/bp-fastlane-deploy /tmp/bp-fastlane-deploy.pub   # no shred on macOS: `rm -P`
```

4. Org secret scoped to the one repo:

```sh
gh secret set OP_SERVICE_ACCOUNT_TOKEN --org blackpaw-studio --visibility selected --repos appwright-sdk-index
# paste the token at the prompt
```

## 2. Go live

1. Confirm the repo isn't live yet: `gh variable list -R blackpaw-studio/appwright-sdk-index` must show no `SDK_INDEX_LIVE`, or one that isn't `true`. A scheduled run before the dry runs pass would open real PRs.
2. Push the workflow to the private repo:

```sh
git clone git@github.com:blackpaw-studio/appwright-sdk-index.git /tmp/appwright-sdk-index
mkdir -p /tmp/appwright-sdk-index/.github/workflows
cp scripts/sdk-index/companion/sdk-index.yml /tmp/appwright-sdk-index/.github/workflows/sdk-index.yml
git -C /tmp/appwright-sdk-index add .github && git -C /tmp/appwright-sdk-index commit -m "Add SDK index workflow" && git -C /tmp/appwright-sdk-index push
rm -rf /tmp/appwright-sdk-index
```

3. Two manual dry runs. First force 27.2, which must report "reproduces":

```sh
gh workflow run sdk-index.yml -R blackpaw-studio/appwright-sdk-index -f version=27.2 -f dry_run=true
gh run watch -R blackpaw-studio/appwright-sdk-index
```

Then one with no version (expect "no new release" and no issue):

```sh
gh workflow run sdk-index.yml -R blackpaw-studio/appwright-sdk-index -f dry_run=true
```

4. Only after both dry runs pass, set `SDK_INDEX_LIVE` to go live. Until `SDK_INDEX_LIVE` is `'true'`, scheduled runs are dry runs:

```sh
gh variable set SDK_INDEX_LIVE --body true --repo blackpaw-studio/appwright-sdk-index
```

Back to dry runs: `gh variable delete SDK_INDEX_LIVE --repo blackpaw-studio/appwright-sdk-index`.

Lint after any edit: `actionlint -config-file scripts/sdk-index/companion/actionlint.yaml scripts/sdk-index/companion/sdk-index.yml` (the config declares the Ghast label).

## Verification output and the toolchain check

When a sample compile fails, `sdk-e2e.sh` prints the compile log's `error:` lines (plus their `note:`/context lines, capped at 40) before a short tail, and `open_pr.py` puts the same diagnostics ahead of the tail in the PR's log block. `/usr/bin/time -l` stats are dropped from both; the full logs stay in the run's work dir (`KEEP=1`). Logic: `diagnostics.py`.

`sdk-e2e.sh` also runs `toolchain_check.py` on the installed SDK (when `TOOLCHAIN_REPORT` is set, as `build_verify.sh` does) and writes `toolchain.json`. It compares the `swift-compiler-version` header of the SDK's swiftinterfaces with `ToolchainInfo.swiftVersion` in `BuildArgs.swift` (parsed, not copied). If the SDK's compiler is newer, the PR is a draft titled "... (needs toolchain bump)" and its body starts with "Built by swiftlang-A; the app's compiler is swiftlang-B. Moving to this SDK needs an app release with a rebuilt toolchain." This holds even when verify passed, because verify uses the runner's Xcode. If it can't be determined, the body gets a warning line and the PR is a draft (fail closed).

## Failure reporting

`run_update.sh` reports a failure once (job log plus an issue in the companion repo), including TERM/INT (the 120-minute job timeout, a cancel). A final `if: failure() || cancelled()` step files an issue for anything that bypassed the script (preflight, install, checkout), unless the script already left the `$RUNNER_TEMP/sdk-index-notified` marker. The marker is written before the issue is filed, so one run files at most one issue. It is per job: there is no state across runs, so a failure every week files an issue every week.

The Apple cookie exists only in the environment of the build step. It is never in argv, `run.log` (the scripts log cookie names only) or a temp file.

## Tradeoffs and accepted risks

- The Apple session cookie (and the `FASTLANE_SESSION` it comes from) lives in a VM on whichever host picks up the job: Evan's laptop or Dionysus. The VM is deleted afterwards and the host can't read it, but a host compromise exposes a running job.
- Anyone with write access to the companion repo can run code in that VM with the dedicated vault's access. Today that is Evan and his agents.
- `op`'s SHA-256 was computed from the official download (Apple-notarized, signed by AgileBits) when pinned, not from a published digest.
- Every run is a cold start (accepted): the Xcode .xip scan and builds repeat in full, and the blackpaw-fastlane clone and gems are fetched each time.
- Dismissed as not worth changing: lockfile CHECKSUMS in blackpaw-fastlane (gems run with the token later via `bundle exec` anyway; follow-up in that repo), the failure issue depending on gh and the checkout (GitHub emails failed scheduled runs, and dry runs show a missing gh), trusting a preinstalled `op` by version, whitespace in paths, and a failed marker write.
- A failing week files one issue per failing run (accepted): there is no cross-run dedupe.
- The frozen install needs the clone's `Gemfile.lock` to be committed, and the lockfile's bundler version to work with the image's ruby.
