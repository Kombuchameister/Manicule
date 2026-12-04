# Manicule (a fork of OwlLuna)

## iOS Simulator: one per branch, booted as rarely as possible

Several agent sessions (Claude Code and Codex) build and test this app on the same Mac at once. Two of them on one
simulator break each other's launches ("Invalid device state"). The cost of a simulator is its boot, not its staying
up: every boot, not only the first, starts some 220 iOS services (Mail, Health, Siri, Spotlight, Apple Intelligence)
that hold more than five of the Mac's ten cores for ten minutes and more. Once settled, a booted simulator is nearly
idle, though it keeps 1.5–2 GB of the Mac's 16 GB. On 2026-12-04 a rule to shut the simulator down after every turn
had one booted six times in 13 minutes, and the Mac sat at 100% CPU all evening; with it shut down, the load fell
from 50 to 10 in four minutes.

- **Use your own simulator.** Before booting one, see what is already up:
  `xcrun simctl list devices | grep Booted` and `pgrep -fl xcodebuild`. Never boot, shut down, reset or test on a
  simulator another session booted. Use the one named after your branch, and create it if it isn't there:
  `xcrun simctl create "Notes – <your branch>" com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4 com.apple.CoreSimulator.SimRuntime.iOS-27-0`
  (on main: "Notes – main"). Never use one named after another branch, even when it is shut down: its owner may boot
  it any moment. Keep yours for later runs. iOS 27.2's simulator runtime crashed here on 2026-12-04; 27.0 works.
- **Don't boot one unless the Mac can't show it.** Unit tests run on the Mac (see "Tests: run them on the Mac
  first"). A simulator is for UI tests, Pencil and touch behaviour, and iPad-only layout.
- **One heavy job at a time.** If another session's `xcodebuild` or test run is going, wait or build only; don't start
  a simulator test run on top of it. Say in your report that the tests were skipped and why.
- **Once booted, keep it booted while the work goes on.** Don't shut it down between turns or between runs of the
  same task: the next boot costs another ten minutes of the whole Mac. Shut it down (`xcrun simctl shutdown <udid>`)
  when the task is finished and no more simulator runs are coming, when the user is done for the day, or when the
  user asks. Say in your report that it is still booted, and its name.
- **At most two simulators booted on the Mac at once**, counting every session's. If two are up, use the Mac, or wait.
- **Terminate the app before running tests** on your simulator (`xcrun simctl terminate <udid> com.freyphilipp.Manicule`),
  or the test host fails to launch.
- Installing on the iPad (`~/AppDeploy/deploy.sh now notes`) needs no simulator. It does a full Release build in its
  own folder (a couple of minutes on a quiet Mac), so don't run it at the same time as a simulator test run. The
  scheduled `deploy.sh --if-needed` job builds from this folder as it is, uncommitted edits included.

## Tests: run them on the Mac first, no simulator

Unit tests run as a native Mac (Catalyst) app through the `ManiculeUnitTests` scheme, which leaves out the UI tests.
No simulator boots, so a targeted run takes under a minute, build included, and leaves nothing behind:

    xcodebuild test -project Manicule.xcodeproj -scheme ManiculeUnitTests \
      -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath build/mac -allowProvisioningUpdates \
      -parallel-testing-enabled NO -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 180 \
      -only-testing:ManiculeTests/<Class>

Use this for anything that isn't about touch, Pencil or iPad-only layout. Boot a simulator only for what the Mac
can't show, such as UI tests and Pencil behaviour. `-allowProvisioningUpdates` is needed because the AppDeploy job
deletes the cached signing profiles before each of its builds. Known Mac-only failure, 2026-12-04:
`TextBoxStyleTests.testATapTicksABoxThatIsntBeingTypedInAndUndoTakesItBack`.

On 2026-12-04 a single simulator test run took 15 minutes and kept the load above 50. The simulator's first boot
did most of it, and `simctl diagnose`, which xcodebuild runs after a failing test (up to 10 minutes), did the rest.
`diskimagesiod` at high CPU means simulators are busy: it serves their system disk images.

## Tests on a simulator: keep the loop fast

What went wrong on 2026-12-04, so it isn't repeated: test runs were wrapped in `timeout`, which kills `xcodebuild`
outright. A killed `xcodebuild` never shuts down the simulator clones it started for parallel testing, and their ~400
processes kept running unseen by `simctl` (they live in `~/Library/Developer/XCTestDevices`). The Mac's load average
reached 840, an iPad install that takes two minutes took over ninety, later test runs couldn't boot a simulator at
all, and the next runs hung and were killed in turn, which made it worse.

- **Check the Mac is quiet before any build or test.** Run `uptime` and
  `ps -Ao args | grep -c "CoreSimulator/Profiles/Runtimes"`. If the load average is above about 20, or simulator
  processes are running with no simulator booted (`xcrun simctl list devices | grep Booted`, and the same with
  `--set testing`), stop and tell the user before adding more work. A simulator booted in the last ten minutes
  counts as busy: wait for it to settle before starting a test run on it.
- **Never wrap `xcodebuild test` in `timeout`** or kill it. Let xcodebuild end a hanging test itself, so it cleans up:
  `-test-timeouts-enabled YES -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 180`.
- **Parallel testing off, every time** (`-parallel-testing-enabled NO`): no clones to leave behind.
- **Run only the test classes the change touches** (`-only-testing:ManiculeTests/<Class>`). Don't run the whole of
  ManiculeTests as a routine check. Some tests hang on a simulator:
  `StudyGuideTests.testTheModelOnThisMachineWritesAboutNotes` (waits on the on-device model),
  `ParityTests.testFitWidthAndFitPageEnlargeASmallerPage` (fails on its tool-tray check), and at times
  `InkRestyleCanvasTests.testATrialIsSettledWhenItsInkIsLetGoOrWorkedOn`. If you do run the whole suite, skip those
  with `-skip-testing:` and say which you skipped.
- **After every test run, check that it cleaned up:** nothing booted in `--set testing`, and in the default set
  only the simulators sessions are keeping on purpose. If clones were left, `xcrun simctl --set testing shutdown all`.
  If that hangs, tell the user right away; don't start anything else.
- **Reuse one simulator.** A newly created simulator spends ten minutes or more on its first boot setting up Siri,
  Spotlight and the like. Keep your own one and reuse it; don't make a fresh one for each run.
- **Say so when something takes far longer than usual.** An incremental build is about a minute, a targeted test run
  a few minutes, an iPad install a couple of minutes. Well past that, stop and look for the cause (`uptime`, `ps`)
  instead of waiting or retrying.
- To find a test that never finished, look in the `.xcresult`'s `Staging` folder for a test case that "started" but
  never "passed" or "failed".
