# SDK index runner (Ghast)

Weekly job that detects a new Xcode release, builds the SDK and Testing indexes, and opens a PR on this repo. It runs from a private companion repo, `blackpaw-studio/appwright-sdk-index`, on a [Ghast](https://github.com/blackpaw-studio) ephemeral runner. Spec: `docs/specs/2026-12-13-sdk-index-automation.md`.

## How it runs

- Label: `runs-on: blackpaw-macos-tahoe-xcode-27-2` (bare label, no `self-hosted`). Ghast clones a fresh Tart macOS VM per job, JIT-registers it, runs one job and deletes it.
- Hosts: Evan's laptop (Primary) and Dionysus (Standby). Whichever has a free slot takes the job.
- Nothing persists between jobs, and the VM can't reach the host. Internet egress works. There is no `heavy` queue, no `~/.cache`, no runner to maintain.
- The job's steps: checkout of this repo, `scripts/sdk-index/preflight.sh` (fails with one clear message if python3, ruby 3+, bundler, git, gh or Xcode is missing; Homebrew is not installed), `scripts/sdk-index/install-op.sh`, `fastlane_checkout.rb ensure`, then `run_update.sh`.
- `op` is pinned in `install-op.sh` (version and SHA-256 of the official universal pkg, unpacked to `$RUNNER_TEMP/op-bin`, no sudo). To bump: see the header of that script.
- Secrets: only the org secret `OP_SERVICE_ACCOUNT_TOKEN`, used through `op run` (never `op read`, `--reveal` or echo). The PR uses the PAT from the vault; the failure issue uses the job's `GITHUB_TOKEN` (`issues: write`).

## 1. Secrets (by hand, in the UI)

1. 1Password: vault `appwright-sdk-index` with items `Apple`, `Twilio` (restricted key) and `GitHub Personal Access Token` (fine-grained, scoped to `blackpaw-studio/appwright`: contents and pull requests read/write).
2. A service account scoped to that vault only; copy its token.
3. Org secret scoped to the one repo:

```sh
gh secret set OP_SERVICE_ACCOUNT_TOKEN --org blackpaw-studio --visibility selected --repos appwright-sdk-index
# paste the token at the prompt
```

## 2. Go live

1. Push the workflow to the private repo:

```sh
git clone git@github.com:blackpaw-studio/appwright-sdk-index.git /tmp/appwright-sdk-index
mkdir -p /tmp/appwright-sdk-index/.github/workflows
cp scripts/sdk-index/companion/sdk-index.yml /tmp/appwright-sdk-index/.github/workflows/sdk-index.yml
git -C /tmp/appwright-sdk-index add .github && git -C /tmp/appwright-sdk-index commit -m "Add SDK index workflow" && git -C /tmp/appwright-sdk-index push
rm -rf /tmp/appwright-sdk-index
```

2. Two manual dry runs. First force 27.2, which must report "reproduces":

```sh
gh workflow run sdk-index.yml -R blackpaw-studio/appwright-sdk-index -f version=27.2 -f dry_run=true
gh run watch -R blackpaw-studio/appwright-sdk-index
```

Then one with no version (expect "no new release" and no issue):

```sh
gh workflow run sdk-index.yml -R blackpaw-studio/appwright-sdk-index -f dry_run=true
```

3. Only after both pass, go live. Until `SDK_INDEX_LIVE` is `'true'`, scheduled runs are dry runs:

```sh
gh variable set SDK_INDEX_LIVE --body true --repo blackpaw-studio/appwright-sdk-index
```

Back to dry runs: `gh variable delete SDK_INDEX_LIVE --repo blackpaw-studio/appwright-sdk-index`.

Lint after any edit: `actionlint -config-file scripts/sdk-index/companion/actionlint.yaml scripts/sdk-index/companion/sdk-index.yml` (the config declares the Ghast label).

## Failure reporting

`run_update.sh` reports a failure once (job log plus an issue in the companion repo), including TERM/INT (the 120-minute job timeout, a cancel). A final `if: failure() || cancelled()` step files an issue for anything that bypassed the script (preflight, install, checkout), unless the script already left the `$RUNNER_TEMP/sdk-index-notified` marker. The marker is written before the issue is filed, so one run files at most one issue. It is per job: there is no state across runs, so a failure every week files an issue every week.

The Apple cookie exists only in the environment of the build step. It is never in argv, `run.log` (the scripts log cookie names only) or a temp file.

## Tradeoffs and accepted risks

- The Apple session cookie (and the `FASTLANE_SESSION` it comes from) lives in a VM on whichever host picks up the job: Evan's laptop or Dionysus. The VM is deleted afterwards and the host can't read it, but a host compromise exposes a running job.
- Anyone with write access to the companion repo can run code in that VM with the dedicated vault's access. Today that is Evan and his agents.
- `op`'s SHA-256 was computed from the official download (Apple-notarized, signed by AgileBits) when pinned, not from a published digest.
- Every run is a cold start: the Xcode .xip scan and builds repeat in full, and the blackpaw-fastlane clone and gems are fetched each time.
