# Build the iPhone IPA on GitHub Actions

The [workflow](../.github/workflows/iphone-ipa.yml) builds the Appwright source tree for physical ARM64 iPhones with Xcode 27.2 (27B52). It leaves the app and extension identifiers from `host/project.yml` intact. The source baseline for Phase 1 is `6743bbf95c9794f7323b01ae25800eb9dfa8f435`, the upstream Checkpoint A commit.

## Reproduce the build

The CI branch is `iphone-ipa-ci` in the public `LHJ1086/appwright` fork. A push that changes the workflow or a toolchain input listed in its path filter queues a build. Once the workflow is present on the default branch, you can also use **Actions → iPhone IPA → Run workflow** or the following command.

```sh
gh workflow run iphone-ipa.yml -R LHJ1086/appwright --ref iphone-ipa-ci -f version_tag=v1.0+53
```

The default `v1.0+53` follows the source baseline. To choose the next installable version, pass a higher build number for the version already on your phone. On a successful run, download `appwright-iphone-arm64-<run-id>` under **Artifacts** or use the command below.

```sh
gh run download <run-id> -R LHJ1086/appwright -n appwright-iphone-arm64-<run-id>
shasum -a 256 -c SHA256SUMS
```

The artifact contains the IPA, its SHA-256 checksum, and a separate `.sha` file recording the Git commit and checkout state. It expires after 14 days. The archive and packaging stages use ad hoc signing. SideStore re-signs the IPA when you install it. CI requires no Apple account, provisioning profile, or signing key.

The following commands reproduce the build on an ARM64 Mac with Xcode 27.2, CMake, Ninja, XcodeGen and Python 3.

```sh
export DEVELOPER_DIR=/Applications/Xcode_27.2.app/Contents/Developer
export JOBS_N=2
scripts/fetch-toolchain-sources.sh
scripts/build-host.sh
scripts/build-ios.sh ios
scripts/package-toolchain.sh ios
scripts/make-resource-dir.sh ios
scripts/retag-plugins.sh ios
scripts/build-device-ipa.sh v1.0+53
scripts/verify-device-ipa.sh work/dist/Appwright-v1.0-53.ipa
```

## Runner and artifact boundaries

| Item | Published specification or observed value |
| --- | --- |
| Standard runner | `xcode-27`, Apple Silicon M1, 3 CPUs, 7 GB RAM, 14 GB SSD in the [standard runner table](https://docs.github.com/en/actions/reference/runners/github-hosted-runners) |
| Observed runner | ARM64, macOS 27.0.1, 3 CPUs, 7 GiB RAM, 45 GiB free on the workspace volume at the start of [the probe](https://github.com/LHJ1086/appwright/actions/runs/49473135523) |
| Xcode | Explicitly selects `/Applications/Xcode_27.2.app`. The probe verified build `27B52` and iPhoneOS SDK 27.2. See the [official image inventory](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md). |
| Build tools | The probe reported CMake 4.5.1 and Ninja 1.13.2. The app job installs XcodeGen with Homebrew when needed. |
| Execution limit | 6 hours per hosted job. See [Actions limits](https://docs.github.com/en/actions/reference/limits). |
| Billing | GitHub documents free standard-runner usage for public repositories. The workflow gates the macOS build on the repository remaining public. See [Actions billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions). |

## Parallel build graph

```mermaid
flowchart LR
    P[Verify Xcode and look up caches] --> N[macOS Swift bootstrap]
    P --> T[macOS TableGen]
    P --> C[iPhone cmark]
    T --> L[iPhone LLVM]
    N --> S[iPhone Swift and ToolchainKit]
    L --> S
    C --> S
    S --> A[Archive and verify iPhone IPA]
    D[OpenSSL and SwiftPM with concurrent macro staging] --> A
```

The iPhone LLVM build uses two executables built for macOS from the same pinned LLVM revision and patches. Its Ninja graph runs `llvm-tblgen` and `clang-tblgen` while compiling iPhoneOS archives. The macOS Swift build uses a separate runner and output tree. iPhone Swift joins the native Swift, iPhone LLVM and cmark outputs. Swift's `localization/CMakeLists.txt` invokes `swift-def-to-strings-converter` and `swift-serialize-diagnostics`, and `tools/swift-compatibility-symbols/CMakeLists.txt` invokes `swift-compatibility-symbols`. `BOOTSTRAPPING_MODE=HOSTTOOLS` selects Xcode's `swiftc` to compile Swift sources. The workflow retains the existing native build as the producer of the three helper executables.

The [Ninja probe](https://github.com/LHJ1086/appwright/actions/runs/49482466752) found 269 object-file outputs in the closure of `llvm-tblgen` and 217 for `clang-tblgen`, with 194 shared outputs. One native TableGen job lets Ninja compile those shared objects once. Both generators were ARM64 macOS executables with a 27.0 deployment target, SDK 27.2, and only system dynamic libraries. They were executed successfully for `clang-resource-headers`, `LLVMTargetParser`, and `clangBasic` on the same free runner image. The cross-build Ninja graph contains the two native generator paths and uses `-target arm64-apple-ios17.0`. It contains no macOS Swift compiler path.

cmark configures and builds with the iPhoneOS SDK on a clean runner without LLVM or macOS Swift build outputs. Macro plug-ins come from Xcode and are staged while OpenSSL is fetched and Xcode resolves and downloads the Swift packages. The archive runner consumes the prepared SwiftPM checkouts with `-skipPackageUpdates` and assembles the final clang resource directory once it has the generated clang headers. The workflow admits at most four build jobs from its cold graph at once. GitHub Free permits five concurrent standard macOS jobs and limits each job to six hours. [GitHub Actions limits](https://docs.github.com/en/actions/reference/limits)

The cache keys for the legacy native build and final device-only ToolchainKit are unchanged on the same CI ref. A final hit skips all compiler producers. On a cold build, TableGen can use the native cache or compile the two targets independently. The TableGen executables, device LLVM CMake build tree, cmark, and app inputs have separate exact-key caches. The Swift job restores the device build trees at their original workspace paths and fetches the same source revisions. It checks both CMake source paths before consuming them. Native and device LLVM outputs are saved before artifact upload, so a transfer failure after compilation can reuse the cache on the next run. Completed producers also upload artifacts for same-run transfer. Intermediate artifacts expire after one day. Cache availability remains subject to [GitHub's cache limits and eviction rules](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching).

The `iphone-ipa-ci` deployment uses a skip marker for the deployment push while the original runs finish. The original in-flight and pending executions retain their workflow snapshots. A subsequent qualifying build on this ref can use the existing cache keys. Cache access is scoped to the branch, its default branch, and any eligible base branch. [Cache access restrictions](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching#restrictions-for-accessing-a-cache) · [Skipping workflow runs](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/skip-workflow-runs)

### Ninja concurrency measurements

Two clean standard runners completed one build each at `-j2` and `-j3`. Times start after CMake configuration. Memory is summed descendant RSS sampled at roughly one-second intervals, which can count shared pages more than once and miss peaks between samples. Swap was zero before and after both iPhone LLVM samples. The [probe artifacts](https://github.com/LHJ1086/appwright/actions/runs/49482466752#artifacts) contain the generated graphs, commands, binary load information, and raw measurements.

| Build | `-j2` elapsed | `-j2` peak RSS | `-j3` elapsed | `-j3` peak RSS |
| --- | ---: | ---: | ---: | ---: |
| macOS `llvm-tblgen` and `clang-tblgen` | 146.19 s | 648.0 MiB | 159.22 s | 974.3 MiB |
| iPhone clang headers, `LLVMTargetParser`, and `clangBasic` | 731.69 s | 699.5 MiB | 704.38 s | 910.5 MiB |

The iPhone LLVM sample ran 3.7% faster at `-j3` with 30.2% higher sampled RSS. TableGen ran 8.9% slower with 50.4% higher sampled RSS. The production default remains `JOBS_N=2`. Full Swift and LLVM peak memory and the complete IPA duration are still unmeasured under the parallel workflow.

### Critical-path estimate

The upstream [build measurements](../notes/sizes-and-builds.md) report about 75 minutes for the macOS build, 53 minutes for iPhone LLVM, and 23 minutes for iPhone Swift on a contended development machine. These give 151 minutes of serial compiler work before asset packaging. With roughly 4–5 minutes for the observed source fetch, configuration, and native TableGen build, the parallel compiler path is `max(75, 5 + 53) + 23 ≈ 98 minutes`, or about **53 minutes (35%) less** under those assumptions. Cmark and app input preparation sit off that path in the measured probes. The estimate excludes runner queueing, cache transfer, and the final archive and packaging. Actual GitHub end-to-end savings depend on all of those times.

The [independent cmark run](https://github.com/LHJ1086/appwright/actions/runs/49483167694/job/152331409725) completed in 89 seconds including setup and source fetching. The [app input handoff](https://github.com/LHJ1086/appwright/actions/runs/49483579132) prepared its inputs in 86 seconds and consumed the artifact on a fresh runner in 71 seconds. The consumer checked that all four downloaded SwiftPM checkouts retained their revisions after resolution, verified OpenSSL's pinned stamp, and checked the iPhone plug-in. Xcode did not write a project lock at the originally assumed path when using a custom package checkout directory, so the workflow carries the verified checkouts.

### Resume using the existing macOS bootstrap

[Run 49489584911](https://github.com/LHJ1086/appwright/actions/runs/49489584911) uses the separate concurrency group defined for the bootstrap handoff. It leaves the native build in [iPhone IPA #3](https://github.com/LHJ1086/appwright/actions/runs/49473714127) running. [The pending iPhone IPA #5](https://github.com/LHJ1086/appwright/actions/runs/49475058558) was cancelled.

The resumed run builds TableGen and iPhone LLVM in sequence on standard macOS runners while #3, iPhone cmark, app input preparation, and the minimal native Swift check can run alongside them. A public standard Linux runner waits for #3's native artifact, leaving the five macOS slots available for builds. iPhone Swift consumes that same-repository artifact, or uses the regular cached native producer if #3 completes without an artifact. The minimal Swift check independently builds and runs the three macOS diagnostic and compatibility tools. Its output stays outside the IPA producer. The run uses `JOBS_N=2`, the existing cache keys and default cache quota, and job timeouts of at most 360 minutes.

The resumed run uploaded the app inputs after 1m 36s, cmark after 2m 16s, and TableGen after 5m 39s of job time. Its iPhone LLVM runner started at 16:43:37 KST. The first isolated minimal check exposed an RTTI mismatch with LLVM. The [isolated retry](https://github.com/LHJ1086/appwright/actions/runs/49490321687) matched LLVM's setting and produced `en.strings`, `en.db`, and the compatibility-symbol list in 4m 45s. The resumed IPA run continues to use the canonical bootstrap handoff from #3.

### Recover from hosted runner allocation failures

Both Swift attempts in run `49489584911` ended during hosted runner allocation, before any Swift build step. The completed Bootstrap, iPhone LLVM, cmark, TableGen, and app input artifacts remain from the original runs. Their original ZIPs and extracted tarballs are backed up on the N100 at `/mnt/external/Pi/appwright-artifact-backups/20261215`. The local `manifest.json` records artifact IDs, run IDs, expiry times, and hashes. Run `sha256sum -c SHA256SUMS` from that folder to verify both copies.

The [recovery workflow](../.github/workflows/iphone-swift-resume.yml) downloads the immutable artifacts by ID and checks their GitHub digests. It compares the two TableGen binaries with the copies in the LLVM archive, then builds iPhone Swift and packages ToolchainKit and the IPA on one Xcode runner. An uploaded ToolchainKit checkpoint can also serve an IPA-only retry. [Recovery run 49518503729](https://github.com/LHJ1086/appwright/actions/runs/49518503729) acquired `xcode-27`, verified ARM64, Xcode build 27B52 and iPhoneOS 27.2, and restored the compiler inputs.

The [`xcode-27` probe](https://github.com/LHJ1086/appwright/actions/runs/49518122708/job/152450086003) passed after allocation and confirmed Apple Swift 6.4.2 (`swiftlang-6.4.2.1.9`). The [`macos-26` probe](https://github.com/LHJ1086/appwright/actions/runs/49518122708/job/152450085332) was stopped by GitHub at allocation after 15 minutes. The archived ARM64 TableGen executables specify macOS 27.0 as their minimum OS. The standard macOS 26 image lists Xcode 26 releases and iPhoneOS 26 SDKs, which also rule it out for this set of compiler inputs. [macOS 26 ARM64 image inventory](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md)

## Source and dependency coverage

The file inventory covered all 1,654 tracked paths at the baseline. The dependency review focused on the device build graph and its manifests, scripts and release notes.

| Baseline paths | Files | Role reviewed |
| --- | ---: | --- |
| `host/` | 1,151 | XcodeGen targets, SwiftPM manifests and locks, SwiftUI host, EditRunKit, compiler bridge, app and extension resources, and runtime integration |
| `scripts/` | 165 | Toolchain compilation and packaging, Xcode resource staging, SDK index automation, distribution scripts, and identification of simulator-only entry points |
| `docs/` and `notes/` | 207 | Build recipe, build measurements, release requirements, SDK workflow, and historical checks |
| `vendor/` and `patches/` | 85 | LiveContainer source and pins, ZSign and litehook integration, plus the Swift and LLVM patches |
| `samples/`, `sideload/`, `site/`, `third-party-licenses/` | 39 | Compiler smoke inputs, distribution metadata and site, and bundled license notices |
| Root files | 7 | Build overview, privacy and copyright notices, and workspace metadata |

The device build uses the following inputs.

- The [source fetch script](../scripts/fetch-toolchain-sources.sh) pins Swift, LLVM, cmark, SwiftSyntax, swift-corelibs-libdispatch, and swift-experimental-string-processing to the six upstream revisions documented in [the source recipe](building.md). It avoids pulling unrelated repositories from the umbrella checkout.
- [XcodeGen configuration](../host/project.yml) builds the app, LiveProcess and AppwrightActivity extensions, the LiveContainerShared framework, and ZSign. SwiftPM resolves Runestone 0.5.2, TreeSitterLanguages 0.1.10, tree-sitter 0.20.9, and SwiftSoup 2.14.5. The local package is EditRunKit.
- The existing [OpenSSL download](../scripts/fetch-lc-deps.sh) uses a prebuilt 3.6.5000 XCFramework and verifies its SHA-256. The published asset digest and the script's pin match.
- The upstream [v1.0+52 release](https://github.com/blackpaw-studio/appwright/releases/tag/v1.0%2B52) supplies an IPA with the statically linked Swift frontend and lld. Its verified archive is a structure reference. It supplies no linkable iPhone toolchain archive. The SDK-index workflow's separately pinned [frontend kit](sdk-index-runner.md) targets macOS and serves SDK validation.
- The device IPA carries SDK indexes for iOS 27.2 and 27.3 and the 27.3 Swift Testing index as declared by `SDKCatalog.swift`. The phone downloads its iOS SDK from Apple during setup. The CI verification rejects bundled SDK directories and simulator code.

## Verification record

| Check | Status |
| --- | --- |
| GitHub standard ARM64 runner, Xcode, iPhone SDK | Passed in [run 49473135523](https://github.com/LHJ1086/appwright/actions/runs/49473135523) |
| iPhone build inputs | [Run 49474233257](https://github.com/LHJ1086/appwright/actions/runs/49474233257) verified OpenSSL, re-tagged the Xcode macro plugins, tested the ARM64 resource assembly with Xcode's own clang headers, generated the Xcode project, and resolved all four remote Swift packages. |
| Upstream release archive | SHA-256 matched GitHub. ZIP integrity passed and all 35 Mach-O files were thin ARM64 iOS device binaries. This is the maintainer's v1.0+52 IPA. |
| Local checks | Bash syntax, actionlint with the official runner label registered, patch apply checks against the pinned source files, existing tag-version tests, and 273 Python tests, of which 9 were skipped by the suite |
| Fork build | [Swift-only recovery run](https://github.com/LHJ1086/appwright/actions/runs/49518503729) continues from the preserved Bootstrap and iPhone LLVM artifacts. |
| iPhone install and execution | Pending a physical iPhone. |

On an iPhone, verify SideStore can re-sign the IPA with both extensions enabled, first launch succeeds, the Apple SDK downloads, and the guest signing certificate imports. Build and launch a SwiftUI template with a macro, deliberately introduce and correct a compiler error, and run a Swift Testing sample. Then verify the installed app works with the N100 powered off. The CI archive check only establishes bundle structure, ARM64 iOS Mach-O platform, resources, and ad hoc signature integrity.

## ChatGPT plan build and device verification

The [recovery workflow](../.github/workflows/iphone-swift-resume.yml) targets `Appwright-v1.0-54.ipa` on the standard `xcode-27` runner at `JOBS_N=2`. Pushes that change this workflow on `iphone-ipa-ci` reuse ToolchainKit from run `49518503729` and the app inputs from run `49489584911`. GitHub verifies the download digests. The workflow runs the ChatGPT backend, OpenAI API-key, and model selection tests before packaging and uploads the ARM64 IPA and its SHA-256. The N100 backup contains the input tarballs if GitHub expires the archives. To reproduce on a matching Mac, extract those two tarballs at the repository root and run the resource, archive, and verification commands in the workflow.

On 15 December 2026 the N100 passed 25 focused ChatGPT backend and existing OpenAI tests using a Linux test package with an injected transport. Offline checks also passed for the authorization URL, PKCE and callback state, client ID, and consent handling. Both IPA attempts and an independent `xcode-27` probe ended during hosted-runner allocation, before Xcode ran. The N100 still has the SHA-256-verified compiler and app input archives. [First IPA attempt](https://github.com/LHJ1086/appwright/actions/runs/49547208717) · [Updated IPA attempt](https://github.com/LHJ1086/appwright/actions/runs/49548234965) · [Runner probe](https://github.com/LHJ1086/appwright/actions/runs/49518122708/attempts/2)

Run the following checks on a SideStore-signed iPhone with a ChatGPT account that offers plan use.

1. In **Settings → Providers → ChatGPT**, tap **Continue with ChatGPT**. Sign in at OpenAI, approve plan use, and confirm the Safari callback closes and the plan and account are shown.
2. Select an account-listed model and one of its reported reasoning levels. Ask the agent to generate and run a SwiftUI project, introduce a compile error, and have the agent correct it. Confirm that output streams and the resulting app launches, with the N100 off.
3. Relaunch Appwright after access-token expiry. Verify that the saved session refreshes and inference resumes. Connect another account if available and check that the model list follows that account. Sign out, confirm it persists across relaunch, and try signing in again.
4. Confirm the host Keychain works after SideStore re-signing with both extensions present. Confirm LiveProcess does not have the host credential access group and test a guest Keychain read against the host service on the signed install. While streaming, switch away from Appwright and confirm inference stops.
5. Run a short turn with an existing API-key provider to check that the app continues to support it.

The OAuth endpoints and model/inference route are described in [OpenAI’s open-source Sign in with ChatGPT documentation](https://developers.openai.com/siwc/token-sharing-open-source). The iPhone callback uses the documented loopback URL with a Safari view. GitHub's archive step cannot verify account access, callback delivery, or the keychain entitlements applied by SideStore.
