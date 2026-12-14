# SDK index runner

Weekly job that detects a new Xcode release, builds the SDK and Testing indexes, and opens a PR on this repo. It runs from a private companion repo, `blackpaw-studio/appwright-sdk-index`, on a self-hosted runner on Dionysus. Spec: `docs/specs/2026-12-13-sdk-index-automation.md`.

Facts this setup relies on:

- Runner user is `evan` (has `heavy` at `~/.local/bin/heavy`, `op`, Xcode, `gh`). Labels: `self-hosted, macOS, ARM64, sdk-index`.
- The runner holds **no** 1Password token. The workflow passes the org secret `OP_SERVICE_ACCOUNT_TOKEN` (dedicated vault `appwright-sdk-index`, restricted to the companion repo) to the one step that runs `op run`.
- Only the `notify` path uses the companion repo's `GITHUB_TOKEN` (`issues: write` on the one job). The PR uses the PAT from the vault (`GitHub Personal Access Token`).
- The runner installs in `~/sdk-index-runner` (the data volume, `/System/Volumes/Data`).
- `blackpaw-fastlane` is private. The job's first step runs `ruby scripts/sdk-index/fastlane_checkout.rb ensure`, which clones/fetches it into `~/.cache/appwright-sdk-index/blackpaw-fastlane` and checks out the SHA in `scripts/sdk-index/blackpaw-fastlane.ref`. It authenticates with `evan`'s git credentials (the `osxkeychain` helper holding the `gh` login), so the runner must run as a **LaunchAgent in evan's logged-in GUI session**, where the login keychain is unlocked. A LaunchDaemon can't read it. Verified from this account: `git ls-remote` on the repo succeeds.

## 1. Prerequisites (by hand, in the UI)

The API can't create these. Do them first:

1. 1Password: vault `appwright-sdk-index` with items `Apple`, `Twilio` (restricted key) and `GitHub Personal Access Token` (fine-grained, scoped to `blackpaw-studio/appwright`: contents and pull requests read/write).
2. A service account scoped to that vault only; copy its token.
3. Org secret from that token, restricted to the companion repo:

```sh
gh secret set OP_SERVICE_ACCOUNT_TOKEN --org blackpaw-studio --visibility selected --repos appwright-sdk-index
# paste the token at the prompt
```

## 2. Register and install the runner

Mint a one-hour registration token and pass it by environment (not argv):

```sh
RUNNER_REG_TOKEN="$(gh api -X POST repos/blackpaw-studio/appwright-sdk-index/actions/runners/registration-token --jq .token)" \
  scripts/sdk-index/companion/setup-runner.sh
```

Preview first, with no changes: `scripts/sdk-index/companion/setup-runner.sh --dry-run`.

The script checks free space (50 GB minimum), downloads the pinned runner, verifies its SHA-256 against the release digest, runs `config.sh --unattended --labels sdk-index --work _work`, then `svc.sh install` (a LaunchAgent under `~/Library/LaunchAgents`), `start` and `status`. Confirm:

```sh
gh api repos/blackpaw-studio/appwright-sdk-index/actions/runners --jq '.runners[]|{name,status,labels:[.labels[].name]}'
```

If `evan` has no GUI session after a reboot, the agent doesn't start: enable automatic login for `evan`, or start it by hand with `~/sdk-index-runner/svc.sh start` after logging in.

## 3. Install the workflow

```sh
git clone git@github.com:blackpaw-studio/appwright-sdk-index.git /tmp/appwright-sdk-index
mkdir -p /tmp/appwright-sdk-index/.github/workflows
cp scripts/sdk-index/companion/sdk-index.yml /tmp/appwright-sdk-index/.github/workflows/sdk-index.yml
git -C /tmp/appwright-sdk-index add .github && git -C /tmp/appwright-sdk-index commit -m "Add SDK index workflow" && git -C /tmp/appwright-sdk-index push
rm -rf /tmp/appwright-sdk-index
```

Lint after any edit: `actionlint -config-file scripts/sdk-index/companion/actionlint.yaml scripts/sdk-index/companion/sdk-index.yml`.

## 4. First run

Dry run, forcing 27.2, which must report "reproduces":

```sh
gh workflow run sdk-index.yml -R blackpaw-studio/appwright-sdk-index -f version=27.2 -f dry_run=true
gh run watch -R blackpaw-studio/appwright-sdk-index
```

Then a dry run with no version (expect "no new release" and no issue):

```sh
gh workflow run sdk-index.yml -R blackpaw-studio/appwright-sdk-index -f dry_run=true
```

Until the repo variable `SDK_INDEX_LIVE` is `'true'`, a scheduled run is a dry run (it prints the PR instead of opening one). Manual dispatches follow their `dry_run` input. No `gh workflow disable` is needed.

## 5. Go live (last step, only after both dry runs above)

```sh
gh variable set SDK_INDEX_LIVE --body true --repo blackpaw-studio/appwright-sdk-index
```

To go back to dry runs: `gh variable delete SDK_INDEX_LIVE --repo blackpaw-studio/appwright-sdk-index`.

## Failure reporting

`run_update.sh` reports a failure once (job log plus an issue in the companion repo), including TERM/INT (the job's 120-minute timeout, a cancel). A final `if: failure() || cancelled()` step files an issue if the runner kills the script itself. Only the CPU-heavy build/verify step is wrapped in `heavy`, so the Apple login, SMS wait and the PR don't hold a queue slot. `heavy`'s wall cap (`HEAVY_MAX_MIN`, 100) ends before the job timeout, and its idle cap is 20 minutes (`HEAVY_IDLE_MIN`); either kill is reported as a build failure.

The Apple cookie exists only in the environment of the build step. It is never in argv, `run.log` (the scripts log cookie names only) or a temp file.

## Accepted risks

- Runner auto-update stays on: GitHub stops sending jobs to stale runners, and its releases are signed.
- The job runs as `evan`, so code on `main` can read that user's files. Merges to `main` are Evan-controlled.
- The runner archive's SHA-256 comes from the same release as the archive.
- The registration token is briefly visible in `ps` during `config.sh`.
- Anyone with write access to the companion repo can trigger runs.

## Disk hygiene

- `run_update.sh` makes its work dir with `mktemp` and removes it on exit (`KEEP=1` keeps it). The Actions `_work` checkout is replaced each run.
- Before a job, check free space (the scan reads about 2 GB and builds need more); the setup script refuses to install under 50 GB free.
- Periodic check and cleanup of anything a killed run left:

```sh
df -h /System/Volumes/Data
ls -d "${TMPDIR:-/tmp}"/sdk-index-run.* 2>/dev/null
du -sh ~/sdk-index-runner/_work ~/.cache/appwright-sdk-index
```

Delete a leftover `sdk-index-run.*` only after confirming no job is running (`heavy --status`).

## Removal

```sh
cd ~/sdk-index-runner
./svc.sh stop && ./svc.sh uninstall
./config.sh remove --token "$(gh api -X POST repos/blackpaw-studio/appwright-sdk-index/actions/runners/remove-token --jq .token)"
cd ~ && rm -rf ~/sdk-index-runner ~/.cache/appwright-sdk-index
gh secret delete OP_SERVICE_ACCOUNT_TOKEN --org blackpaw-studio
```

Then revoke the service account and delete the vault and PAT in the UI.
