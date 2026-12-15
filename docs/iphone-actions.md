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

A cold build uses separate virtual machines for the macOS bootstrap, iPhoneOS LLVM and cmark, iPhoneOS Swift and ToolchainKit packaging, and the IPA. The native build and the two cross-build jobs use two Ninja jobs each. The LLVM handoff includes its CMake build tree and source checkout, because CMake generated files refer to the full workspace paths. The Swift job checks the workspace path before consuming the LLVM build. Intermediate artifacts expire after one day.

The native cache is keyed by the Xcode build, CMake and Ninja versions, the pinned checkout script, the patches, and the native build script. The final cache additionally keys on the iPhone build and packaging scripts and the toolchain shim. It contains the device-only ToolchainKit and generated clang headers. A final cache hit skips rebuilding Swift and LLVM, and the app job rebuilds the Xcode-derived resources. A cache miss on a cold build can also use the same-run packaged toolchain artifact. See [GitHub cache limits and eviction](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching).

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
| Fork build | [Run 49473714127](https://github.com/LHJ1086/appwright/actions/runs/49473714127) started the cold build. [Run 49474503117](https://github.com/LHJ1086/appwright/actions/runs/49474503117), which includes the corrected IPA verifier, is queued behind it on the same branch. |
| iPhone install and execution | Pending a physical iPhone. |

On an iPhone, verify SideStore can re-sign the IPA with both extensions enabled, first launch succeeds, the Apple SDK downloads, and the guest signing certificate imports. Build and launch a SwiftUI template with a macro, deliberately introduce and correct a compiler error, and run a Swift Testing sample. Then verify the installed app works with the N100 powered off. The CI archive check only establishes bundle structure, ARM64 iOS Mach-O platform, resources, and ad hoc signature integrity.
