# Guest tests — Phase 1 plan

- **Spec:** `docs/specs/2026-12-12-guest-tests.md` (Phase 1). If this plan conflicts with the spec, the spec wins.
- **Spike:** `docs/history/SPIKE-guest-tests.md`. Verdict GO, judged against the absolute bar.
- **Branch:** `spike/guest-tests`. This builds on the spike plus its fix round (commits `55d9f85..8ba8ca0`).

## Facts this plan relies on (explored 2026-12-12)

- **Agent file tools can't reach `Tests/` yet.**
  - `ProjectStore.validateFileName` (`ProjectStore.swift:~385`) rejects any name containing `/`.
  - Share Source (`SourceArchive.swift:92-112`) and import (`ImportMapper.swift:46`, `ImportMapper+BestEffort.swift:63-67`) both drop `Tests/`.
  - Step 1d and step 4 fix this.
- **The SDK pin covers the whole index.**
  - The pin is `SDKCatalog.swift:19-20` plus `indexSHA256` in `.sdk-manifest.json`.
  - Adding entries to `iphoneos-27.2.json` would make every existing install refetch about 309 MB.
  - `SDKIndex.src` (`SDKIndex.swift:59-60`) already allows entries outside the prefix.
- **The guest install slot is fixed per bundle ID.**
  - `GuestInstaller.install` writes `<root>/Applications/<bundleId>.app`.
  - Signing is forced once per bundle ID per session (`GuestLauncher.swift:412`).
- **Threads freeze their prompt and tools.**
  - Each thread freezes its `AgentPrefix` (`AgentThread.swift:164`).
  - Tool calls are validated against the live `AgentTools.definitions`.
- **Tool limits.**
  - Strict tools: 12 used of 20 (`AgentTools.swift:244-247`).
  - `StrictSchemaBudget`: 24 optional parameters and 16 unions (`StrictSchemaBudget.swift:8-9`).
  - Log tail cap: 40 lines / 4096 B (`GuestCrashReport.swift:240-241`).

## Decisions (orchestrator, 2026-12-12)

- **D1: Evan's call, pending.** Building the Testing index needs `Xcode_27.2.xip`, which needs an Apple sign-in. Fallback: Checkpoint A ships the device Testing copy inside the IPA (about +9 MB), and step 1a moves it to the SDK fetch afterwards.
- **D2: existing installs top up automatically.** A missing Testing component is fetched under the existing SDK network policy. While it downloads, `test` returns "tests unavailable: test support is downloading".
- **D3: Testing is a separate SDK component** with its own pin and manifest, not a re-pinned base index. This avoids a 309 MB refetch for current users.
- **D4: the project file list gets a read-only "Tests" group.** No other test UI.
- **D5: eval correctness uses a hidden oracle.** Each eval prompt names a function signature. The eval runner adds a hidden oracle file under `Tests/` and runs it through `TestRun` after the agent finishes.

## Step 0: prerequisite (D1)

1. Run `df -h /System/Volumes/Data`.
2. Run `python3 -I scripts/spike/testing-xip-cost.py --xip <xip> --index scripts/sdk-index/iphoneos-27.2.json`.
3. Check that the baseline is 308,694,968 B.
4. Check that the separate component's real extra download is at most 60 MB.

## Step 1: on-device test path, end to end

**1a. Testing as a separate SDK component**, replacing the IPA staging.
- **Index builder.** `build_sdk_index.py --component testing` writes `scripts/sdk-index/testing-27.2.json`. Contents:
  - Testing.framework, `_Testing_*.framework/**` and `Developer/usr/lib/lib_TestingInterop.dylib`;
  - `src` entries that live outside the prefix;
  - a toolchain pin of Xcode 27.2 / Swift 6.4.2.
- **Fetching.** `SDKIndex` honours `src`.
  - `SDKCatalog` gets a `testing` component with its own pin, its own directory (`SDK/testing-27.2/`) and its own manifest.
  - `RangeFetcher`, `FetchPlan`, `SDKInstaller` and `StagingArea` become generic over the component.
- **Locating it.** A new injected `TestingLocator` returns one of:
  - `.installed(dir)`: on device the component, on the simulator the bundled copy;
  - `.missing`;
  - `.mismatch(found, want)`.
  - It replaces `ToolchainLayout.testingFrameworksPath`.
  - `BuildArgs` throws `testingUnavailable(reason)`.
- **Cleanup.** Delete the device branches of `stage-testing.sh` and `bundle-resources.sh`.
- **Top-up.** Implement the D2 top-up.
- **Tests first:**
  - `test_build_sdk_index.py`: a synthetic xip produces the out-of-prefix `src` entries.
  - `SDK/TestingComponentTests`:
    - a manifest mismatch gives `.mismatch`;
    - an existing base SDK stays `.installed`;
    - `FetchPlan` resolves `src`.
- **Verify:**
  - `python3 -I -m unittest discover -s scripts/sdk-index`
  - `swift test --package-path host/EditRunKit --filter 'SDK|BuildArgs|TestingComponent'`

**1b. Embedding and a separate install slot.**
- **Transitive embedding.** `Build/TestingEmbed.swift` follows `LC_LOAD_DYLIB` from the executable and every embedded item until nothing new turns up. The load-command reader is injected.
- **Bundle ID clash.** Before signing, rewrite the embedded `_Testing_CoreTransferable` `CFBundleIdentifier` to a unique ID.
- **Separate slot.** The tests guest gets bundle ID `<appId>.appwright-tests` and its own data container, so it never replaces the user's app or touches its data.
- **Tests first:**
  - `TestingEmbedTests`:
    - an overlay that loads another overlay pulls in both;
    - no two embedded items share a bundle ID;
    - the tests bundle ID differs from the app's.
  - `GuestInstallerTests`: the tests slot leaves the app slot's bytes and container untouched.

**1c. Run engine and launch budget.**
- **`Testing/TestEventReport.swift`.** Parses JSONL into `{passed, failed, failures[name, file:line, expectation text with values], runningTest?}`. A truncated last line is tolerated.
- **`Testing/TestResultText.swift`.** Puts the counts first, then the failures.
  - Caps at 40 failures / 4096 B, cut on a UTF-8 boundary.
  - Ends with "+N more failures" when it cuts.
- **`Testing/TestRun.swift`.** The clock, builder and launcher are injected.
  - It builds the tests, launches them with `testRun`/`testFilter`, and enforces a 30 s budget.
  - On timeout it terminates the run and reports "timed out after 30 s in `<Suite/test>`".
  - On a crash it reuses `GuestCrashReport` and names the running test.
  - Exit code 2, or a locator result other than `.installed`, gives "tests unavailable: <reason>".
- **`GuestLauncher` test launch.** Adds the budget and termination, and records the install, sign and launch phase times in ms.
- **Tests first.** Spike fixture JSONL goes into the test fixtures. Cover:
  - parser counts and failure text (`[4, 3, 3]`);
  - the formatter caps;
  - a timeout names the running test (fake clock);
  - exit 2 gives "tests unavailable";
  - a missing SDK gives "tests unavailable" and never starts a build.

**1d. `Tests/` in ProjectStore and the file tools.**
- **Paths.** `validateFileName` accepts exactly `Tests/<name>.swift` through a `ProjectPath` value type.
  - One level only.
  - No `..`.
  - No other folders.
- **Tools.** `list_files`, `read_file`, `write_file`, `edit_file` and `delete_file` support `Tests/` (`ProjectToolExecutor.swift:203-220`).
- **Discovery.** Test files are found by reading the directory, so manifest v2 stays unchanged.
- **Rules:**
  - A `Tests/` file whose basename matches an app file is rejected, both at write and at build.
  - `@main` in `Tests/` is rejected at write, using a token scan that skips comments and strings.
  - A build error from top-level statements in `Tests/` is mapped to "Tests/ files can't contain top-level code".
- **D4.** The file list shows a read-only "Tests" group.
- **Tests first.** `ProjectStoreTestsPathTests` covers:
  - traversal attempts (`Tests/../x.swift`, `Tests/a/b.swift`, absolute paths, `Tests/x.txt`);
  - the basename clash;
  - `@main` inside a comment is accepted, and in code is rejected.

**1e. The `test` tool.** This is the release trigger.
- **Schema.** `test(filter?: String)`; the filter is 1–256 characters.
  - Add it last in `strictToolPriority`, making 13 strict tools.
- **Runner.** `AgentRunner.testTool` calls `TestRun`.
  - Its wall time is excluded from the agent budget, the same as `run`.
  - It needs no prior build and records no last-build state.
- **Wiring.** Wire it in `AgentKit.swift`, and add one bullet under "Tools:" in `AgentPrompt`.
- **Tests first:**
  - `AgentToolsTests`: the strict count stays ≤ 20 and within `StrictSchemaBudget`, and nothing gets demoted.
  - `ToolValidatorTests`
  - `AgentRunnerTestToolTests`, using a fake `TestRun`.
  - `AgentRunnerPrefixStabilityTests`: an old-prefix thread replays byte-identical and never offers `test`.

**1f. Verify, then cut the checkpoint IPA.**
- **e2e.** Extend `scripts/sim-tests-e2e.sh` to use the real `TestRun`; xcodebuild runs under `heavy` in the background. It asserts:
  - 6 passed / 1 failed;
  - the filter gives exactly 1 test;
  - the app slot is still installed afterwards.
- **IPA.** Run `scripts/build-device-ipa.sh v1.0+50` with no outer `heavy`. Publishing needs Evan's approval.
- **Retest list.** Rewrite the `work/dist/s15-retest.md` guest-tests entry as these steps:
  1. Start a new chat.
  2. Paste the spike's `TipTests.swift`, then call `test`.
  3. Expect the counts and the `[4, 3, 3]` text.
  4. Run `test` with filter `evenSplit` and expect exactly 1 test.
  5. Confirm the app still launches and its data is intact.
  6. Note the install/sign ms and the build time.

**▶ CHECKPOINT A: the GO-on-device gate (v1.0+50).** Work continues while Evan batch-tests. On a NO-GO, stop Phase 1 and revisit: either an XCTest fallback or bundling Testing in the IPA.

## Step 2: `main.swift` entry variant

- First, check how app builds handle `main.swift` today.
- If they support it, tests builds rename the top-level entry to `__appwright_app_main`.
- If they don't, fail closed with "tests unavailable: main.swift projects aren't supported".
- **Tests:** a failing `BuildArgsTests` case, plus a `samples/tests-main/` case in the simulator e2e.

## Step 3: Testing binary cost

- Thin the roughly 8 MB fat binary to the host's architecture, read at runtime, once per component version. Cache the thinned copy next to the component.
- Add a signed-copy cache keyed by the component SHA only if Checkpoint A measures signing above 1 s.
- **Tests:** `MachOThinTests`, in which a synthetic fat binary yields one valid slice and an unknown architecture fails closed.

## Step 4: `Tests/` in Share Source and import; kept out of runs and exports

- `SourceArchive` adds `Tests/*.swift`.
- `ImportMapper`, both the flat and best-effort paths, keeps `Tests/*.swift` through `ProjectPath`.
- `IPAExporter` and app runs keep building in `.app` mode.
- **Tests:**
  - a Share Source → import round trip keeps `Tests/`;
  - an exported IPA contains no Testing frameworks;
  - `Tests/../evil.swift` is rejected on import.

## Step 5: AgentPrompt guidance

- Add a "Testing" section:
  - test logic, not pure layout;
  - put tests in `Tests/<Name>Tests.swift`, with no `@main`;
  - run `test` before saying the logic works.
- **Tests:** `AgentPromptTests`. The prefix-stability test stays green.

## Step 6: chat-feed test card

- Add `AgentLogEntry.ranTests(passed, failed, outcome, runningTest?)`.
- `AgentLogPresentation` shows a row such as "Ran tests: 4 passed, 1 failed", styled like the run card.
- **Tests:** `AgentLogPresentationTests` covers counts, timeout and unavailable, and an old log fixture still decodes.
- Take one simulator screenshot and check it against the HIG before posting it.

## Step 7: eval

- Append two prompts to `EvalPrompts.all`, each naming a function signature (D5):
  - a tip splitter with rounding rules;
  - a recurring-date calculator.
- `EvalResult` gains:
  - `wroteTests`: `Tests/` is non-empty and `test` was called;
  - `correct`: the hidden oracle passes.
- **Tests:** `EvalAggregationTests`. No live eval without Evan's OK.

## Step 8: integration gate

- Run `swift test --package-path host/EditRunKit`, under `heavy` if it takes longer than about 2 minutes.
- Run the full `sim-tests-e2e.sh` with `--timing-in-process`. Tests must take at most the app time + 1 s.
- Run the app-mode "no Testing" check.
- Build the second IPA, `v1.0+51`, and update the retest list.
- Clean up simulator UDIDs, the xip and scratch DerivedData.

## Reviews

The bar: fix P0/P1 issues and anything a user can hit; log the rest as accepted risks.

| Review | Steps |
|---|---|
| review.security | 1a, 1d, 4 (binary pin/hash integrity, path traversal) |
| review.concurrency | 1b, 1c, 3 (launch budget and terminate races, separate slot, top-up vs base install, thin cache) |
| review | 1e, 2, 5, 6, 7 |

Steps 1a–1f get one combined round before the checkpoint IPA.

## Risks

- **Device loading (gate A).** LiveContainer signs and dlopens Testing from the guest's `Frameworks/`, and the ABI entry point has to run inside the LiveProcess extension.
- **Single scene.** A test run may tear down the user's running app, since LiveContainer has a single scene. The card says so if the app needs a relaunch.
- **Duplicate downloads.** Chunks shared with the base SDK get fetched twice, so step 0 has to give the real number.
- **Wrong slice.** Thinning to the wrong architecture breaks loading, so the code reads the architecture at runtime and fails closed.
- **Missed `@main`.** The token scan won't catch macro-generated or `#if` `@main`; the compiler error backstops it.
