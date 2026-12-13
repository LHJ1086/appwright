# Spike: guest tests (Swift Testing in the guest)

Created 2026-12-12. Status: Phase 0 feasibility spike, done. Spec: `docs/specs/2026-12-12-guest-tests.md`. Plan: `docs/plans/2026-12-12-guest-tests-spike.md`. Branch: `spike/guest-tests`.

## Question

Can an Appwright tests build compile a project's `Tests/` folder (Swift Testing: `@Test`, `@Suite`, `#expect`, `#require`) into the app module with the on-device toolchain, and run those tests inside the guest without XCTest, writing a JSON event stream? What does it add to the SDK download and to build time?

## Approach

1. **Q1, SDK cost.** Price the Swift Testing files that sit outside the `iPhoneOS.sdk` prefix (`scripts/spike/testing-xip-cost.py`, tested against a synthetic .xip). The pinned .xip needs an Apple sign-in to download, and that was not available to the spike. So the real chunks were priced by a calibrated proxy instead (`scripts/spike/xip-proxy-cost.py`, see Results).
2. **Q2, macros.** `scripts/retag-plugins.sh` now also collects the toolchain's `plugins/testing/libTestingMacros.dylib`, flattened into the one `-plugin-path` folder. Then `scripts/macro-deps.py`, then the in-app frontend expands the sample's macros in-process.
3. **Build mode.** `BuildMode { app, tests(filter:) }` (`EditRunKit/Build/BuildMode.swift`) runs through `ProjectStore.snapshotSources`, `BuildArgs.frontend/link` and `BuildPipeline.run`.
   - A tests build adds `Tests/*.swift` and a generated `__AppwrightTestMain.swift`.
   - Frontend flags: `-F <Testing dir>` and `-entry-point-function-name __appwright_app_main`.
   - Link flags: `-F`, `-framework Testing` and `-rpath @executable_path/Frameworks`.
   - The guest embeds what it needs (`TestingEmbed`).
   - A tests build never reuses an executable and never keeps one for reuse.
4. **Q4.** Two checks:
   - A Mac smoke test: Apple's `swiftc`, the SDK slice, `-F` pointing only at the staged Testing copy, and `simctl spawn`.
   - A simulator e2e on the real in-app pipeline (`scripts/sim-tests-e2e.sh`, driven by the DEBUG `-tests-e2e` launch). Both are checked by `scripts/spike/check-test-events.py`.
5. **Timing.** `sim-tests-e2e.sh --timing` (the plan's method, with a fresh host process per build) and `--timing-in-process` (alternating builds in one host process, the way an editing user works).
6. **Device prep.** LiveContainer patch P-13, plus the launcher skipping the first-scene timeout for test runs. Code only.

The sample is `samples/tests/`:
- The app: a `TipModel` (`@Observable`), `split(_:_:)` and a SwiftUI form.
- `Tests/TipTests.swift`:
  - `@Suite`, `@Test`, a parameterized `@Test(arguments:)`, `#expect` and `#require`;
  - a `@MainActor` test that builds a `UILabel` from the model;
  - one test that fails on purpose: `#expect(split(10, 3) == [3,3,3])`, which is `[4, 3, 3]`.

## Measure

- Extra SDK download, in decimal MB.
- Tests build vs app build, compile + link from `result.json`, as the median of 5 rounds after a `Model.swift` touch, with a warm module cache.
- The first tests build after a cold module cache.
- The guest size change.

## Kill criteria (from the spec and plan)

- Extra download over 60 MB.
- The plugin won't load in-process, or a swift-syntax skew breaks expansion.
- `Testing.swiftinterface` won't compile, or the link fails.
- The entry point won't run or emits no events.
- GO also needs the tests build to take at most 1.5× the app build.

## Results

| # | Question | Result | Evidence |
|---|---|---|---|
| 1 | SDK: Testing for iphoneos in the .xip, and the extra download | **Pass (proxy; the exact run is deferred)** | Testing set: 50 files, 9,079,558 B installed. Proxy extra download: **12,314,324 B (12.3 MB)** in 5 new chunks (39, 268, 322, 361, 485). Worst case if two high-drift files fall in an adjacent unindexed chunk: about 18 MB. XCTest fallback set: 117 files, 13.6 MB installed, proxy extra 28.9 MB (13 chunks). |
| 2 | Macros: `TestingMacros` in-process | **Pass** | `macro-deps.py` on the re-tagged dylib: "All imports resolve against the iOS SDK + bundled host dylibs". The in-app frontend (open-source 6.4.2, in-process plugin server) expanded `@Suite`, `@Test`, `@Test(arguments:)`, `#expect` and `#require` with no plugin or expansion diagnostics. |
| 3 | Compile and link against Testing.framework | **Pass** | The in-app tests build in the simulator: status `succeeded`. The guest's `Frameworks/` holds `Testing.framework` and `lib_TestingInterop.dylib`. `-entry-point-function-name` is accepted (`swift-frontend -help-hidden`). The Mac smoke also passes with `-wmo` and Swift 6 mode. |
| 4 | Run in the guest via the ABI v0 entry, JSON events to a file | **Pass (simulator); device open** | `work/dist/sim-guests/tests/check-full.txt`: passed 4 (including `@MainActor` `modelDrivesAView`), failed 1, `roundingBugOnPurpose` at line 21, text `split(10, 3) → [4, 3, 3]`. Filtered run (`OSW_TEST_FILTER=evenSplit`): exactly 1 test, exit 0. Without the env var the same guest launches as the app (`tests-build-app-mode.png`). |
| — | App build stays clean | **Pass** | App-mode guest of the same project: 0 Testing references (`otool -L` and `nm -m`), no `Frameworks/`. |
| — | Timing bar: tests ≤ 1.5× app | **Fail (marginal)** | In-process: tests median **659 ms**, app **439 ms**, ratio **1.50** (1.501). Fresh process per build (the plan's literal method): 1,302 ms vs 814 ms, ratio **1.60**. Link adds about 25 ms; the rest is the frontend. |

Other numbers:
- **Cold first tests build:** 39.9 s (frontend 39.8 s), right after `ModuleCache-sim` was wiped. A comparable cold app build in the in-process warm-up was 38.5 s, so Testing's own cold cost is small next to the SDK modules.
- **Guest size:** 140 KB as an app, 8,032 KB as a tests build. That is about +7.9 MB, almost all of it the fat arm64+arm64e `Testing` binary.

### Q1 method: the calibrated proxy

- The .xip's cpio is sorted by file basename (byte order, then full path). Across the index's 3,255 files in header order there are 0 inversions.
- So `xip-proxy-cost.py` rebuilds the stream from the installed `/Applications/Xcode-27.2.0.app` with lstat sizes. That gives 10.39 GB against the real stream's ~10.4 GB, and every indexed file is found.
- It anchors each position on the index's exact header offsets. Over the whole stream the rebuilt offsets are within 0.2–5.8 MB of the real ones.
- It rebuilds each chunk's bytes and compresses them with xz preset 6.
- Calibration on 6 indexed chunks:

  | Chunk | Real `clen` | Proxy | Ratio |
  |---|---|---|---|
  | 263 | 675,812 | 675,412 | 0.999 |
  | 270 | 1,240,588 | 1,238,328 | 0.998 |
  | 167 | 1,123,544 | 1,120,368 | 0.997 |
  | 469 | 1,220,288 | 1,220,676 | 1.000 |
  | 36 | 1,426,788 | 1,562,548 | 1.095 |
  | 314 | 1,696,004 | 1,533,832 | 0.904 |

- Of the Testing files, 7 of 15 basenames land in chunks the index already fetches. The rest add 5 chunks.
- Two files have high anchor drift (13.5 MB) and could fall into a neighbouring unindexed chunk, adding at most about 5 MB. Even 3× the worst case stays under 60 MB, so Q1 passes with margin.
- **Deferred:** run `python3 -I scripts/spike/testing-xip-cost.py --xip <Xcode_27.2.xip> --index scripts/sdk-index/iphoneos-27.2.json` when the .xip is on disk. It checks the baseline 308,694,968 first.

### Surprises (all handled in the prototype)

1. **The plan's Testing set was incomplete.**
   - `Testing.swiftcrossimport` declares an overlay for Foundation, UIKit, CoreGraphics, CoreImage and CoreTransferable.
   - A test that imports UIKit fails with `no such module '_Testing_UIKit'` unless all `_Testing_*.framework`s are available at compile time.
   - The set is now `_Testing_*.framework/**`. It is priced: same 5 chunks, no extra download.
2. **installd rejects a guest that embeds every overlay.**
   - Apple ships `_Testing_CoreGraphics` and `_Testing_CoreTransferable` with one bundle ID (`com.apple.dt.swift-testing.overlay.CoreGraphics`).
   - `TestingEmbed` embeds only Testing, `lib_TestingInterop` and the overlays the executable actually loads (LC_LOAD_DYLIB scan). In the sample that is none.
3. **WMO clash on the app entry point.**
   - Under the in-app whole-module compile, a `@_silgen_name("__appwright_app_main")` declaration clashes with the compiler-generated renamed entry ("function type mismatch"). Apple's per-file Mac build hid this.
   - The generated main now finds both the app entry and `swt_abiv0_getEntryPoint` with `dlsym(RTLD_DEFAULT, …)`.
   - It is RTLD_DEFAULT, not `dlopen(nil)`, because LiveContainer `dlopen`s the guest, so the main image is LiveProcess.
4. **The ABI v0 getter returns the function itself**, bit-cast to a pointer (`ABIEntryPoint.swift` in swift-testing 6.4.2), not a pointer to it.
5. **The generated `main` must be `public`.** `@_cdecl` on an internal function produced a local `_main`. Apple's ld accepted it; lld resolves the entry point among global symbols only.
6. **Records come back tagged `"version": "6.4.0"`** although the config asks for schema `"0"`. The config is read (the filter works); the checker doesn't depend on the tag.
7. **`@MainActor` works without UIApplication.** The generated main parks the main thread in `dispatchMain()`, and the UILabel test passed.

## Decisions

- **Testing set = Testing.framework + all `_Testing_*` overlays + `lib_TestingInterop.dylib`** for the SDK fetch (the compiler needs the overlays). Guests embed only what they load.
- **Filter at launch only** (`OSW_TEST_FILTER`), so a filtered run needs no rebuild and every filter shares one build. The filter names a test or suite and is never a regex: the generated main escapes it and anchors it to whole ID components (`GuestTestMain.filterPattern(for:)`).
- **Exit codes of a tests run:** 0 all passed, 1 a test failed, 2 the runner failed (message on stderr and an `appwrightRunnerError` record in the event stream). The main parks on `CFRunLoopRun()`, so tests can use Timers and `RunLoop.main`.
- **A tests build doesn't record LastBuild**, so the app's last build and its "Built #N" line stay as they were.
- **P-13** (`vendor/LiveContainer/PATCHES.md`): the request carries `oswTestEvents` and `oswTestFilter`. The bootstrap sets `OSW_TEST_EVENTS=<capture dir>/tests-events.jsonl`; the path never comes from the request. Written and compiled in the sim build, not run on a device.
- **Phase 1 rules surfaced:**
  - A `Tests/` file with the same basename as an app file is a frontend error ("filename used twice").
  - A `Tests/` file that defines `@main` or top-level code conflicts with the generated main.
  - Consider thinning the guest's `Testing` binary to arm64 (about −50%).

## GO / NO-GO

**Decision 2026-12-12 (Evan): GO.** The timing bar is now absolute: a warm test rebuild may take at most 1 s longer than a warm app rebuild. Measured: +220 ms (659 vs 439 ms). The assessment below is kept as the original record.

**By the letter of the spec: NO-GO, on the timing bar only.** Q1–Q4 all pass. Q1 is a calibrated proxy; Q4 is proven on the simulator.

- The tests build is **1.50×** the app build when measured in one process, the way a user edits (659 vs 439 ms, +220 ms). It is **1.60×** with a fresh host process per build (1,302 vs 814 ms).
- **Why the bar fails:** the sample is a worst case for a ratio. It is a ~40-line app with ~30 lines of macro-heavy tests, so a fixed cost dominates: loading the Testing module from the cache, plus macro expansion. The fixed cost runs from about 220 ms (in one process) to 490 ms (fresh process).
- **Whether that blocks Phase 1** is a call for the orchestrator or Evan. One option is to restate the bar in absolute terms, for example "+≤ 0.5 s warm".
- **Priced alternatives if the bar stands:**
  - Measure a realistic-size app: a few runs, no code. The ratio falls as app code grows.
  - Prebuild a per-project test-support module: large; it breaks the "tests in the app module" design.
  - The XCTest fallback doesn't help timing. It needs its own runner and has no assertion macros, and its download is about 29 MB vs about 12 MB.
- **Open device risks** (the retest entry checks them on Phase 1's first IPA):
  - **Q4 never ran under LiveContainer.** The simulator e2e installs the guest as a standalone app and starts it with `simctl launch`, so it is the guest's own main image. On a device LiveContainer `dlopen`s it inside LiveProcess. That path is unverified: LiveContainer signing and loading `Testing.framework` from the guest's `Frameworks/`, the ABI entry point running in the extension, and the `dlsym(RTLD_DEFAULT, "__appwright_app_main")` lookup that a normal (non-test) launch of a tests build depends on.
  - **Install and signing cost per run is unmeasured.** Every tests build embeds the ~8 MB `Testing` binary, which LiveContainer must copy and sign in-process on each install.
