# Notes (OwlLuna fork)

## iOS Simulator: one per session, shut down when done

Several agent sessions (Claude Code and Codex) build and test this app on the same Mac at once. Two of them on one
simulator break each other's launches ("Invalid device state"). A simulator left booted keeps the Mac at 100% CPU for
ten minutes and more while its own system services start up, and it stays booted after the session is finished.

- **Use your own simulator.** Before booting one, see what is already up:
  `xcrun simctl list devices | grep Booted` and `pgrep -fl xcodebuild`. Never boot, shut down, reset or test on a
  simulator another session booted. Use the one named after your branch, and create it if it isn't there:
  `xcrun simctl create "Notes – <your branch>" com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4 com.apple.CoreSimulator.SimRuntime.iOS-27-0`
  (on main: "Notes – main"). Never use one named after another branch, even when it is shut down: its owner may boot
  it any moment. Keep yours, shut down, for later runs; its first boot is slow, later ones are quick. iOS 27.2's
  simulator runtime crashed here on 2026-12-04; 27.0 works.
- **One heavy job at a time.** If another session's `xcodebuild` or test run is going, wait or build only; don't start
  a simulator test run on top of it. Say in your report that the tests were skipped and why.
- **Shut down what you booted, in the same turn.** When your simulator work is done (screenshots taken, tests run),
  run `xcrun simctl shutdown <udid>` before you end the turn. Don't leave a simulator running between tasks.
- **Terminate the app before running tests** on your simulator (`xcrun simctl terminate <udid> com.freyphilipp.OwlLuna`),
  or the test host fails to launch.
- Installing on the iPad (`~/AppDeploy/deploy.sh now notes`) needs no simulator. It does a full Release build in its
  own folder (a couple of minutes on a quiet Mac), so don't run it at the same time as a simulator test run. The
  scheduled `deploy.sh --if-needed` job builds from this folder as it is, uncommitted edits included.

## Tests: keep the loop fast

What went wrong on 2026-12-04, so it isn't repeated: test runs were wrapped in `timeout`, which kills `xcodebuild`
outright. A killed `xcodebuild` never shuts down the simulator clones it started for parallel testing, and their ~400
processes kept running unseen by `simctl` (they live in `~/Library/Developer/XCTestDevices`). The Mac's load average
reached 840, an iPad install that takes two minutes took over ninety, later test runs couldn't boot a simulator at
all, and the next runs hung and were killed in turn, which made it worse.

- **Check the Mac is quiet before any build or test.** Run `uptime` and
  `ps -Ao args | grep -c "CoreSimulator/Profiles/Runtimes"`. If the load average is above about 20, or simulator
  processes are running with no simulator booted (`xcrun simctl list devices | grep Booted`, and the same with
  `--set testing`), stop and tell the user before adding more work.
- **Never wrap `xcodebuild test` in `timeout`** or kill it. Let xcodebuild end a hanging test itself, so it cleans up:
  `-test-timeouts-enabled YES -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 180`.
- **Parallel testing off, every time** (`-parallel-testing-enabled NO`): no clones to leave behind.
- **Run only the test classes the change touches** (`-only-testing:OwlLunaTests/<Class>`). Don't run the whole of
  OwlLunaTests as a routine check. Some tests hang on a simulator:
  `StudyGuideTests.testTheModelOnThisMachineWritesAboutNotes` (waits on the on-device model),
  `ParityTests.testFitWidthAndFitPageEnlargeASmallerPage` (fails on its tool-tray check), and at times
  `InkRestyleCanvasTests.testATrialIsSettledWhenItsInkIsLetGoOrWorkedOn`. If you do run the whole suite, skip those
  with `-skip-testing:` and say which you skipped.
- **After every test run, check that it cleaned up:** nothing booted, in the default set or `--set testing`, and the
  simulator process count back near zero. If clones were left, `xcrun simctl --set testing shutdown all`. If that
  hangs, tell the user right away; don't start anything else.
- **Reuse one simulator.** A newly created simulator spends ten minutes or more on its first boot setting up Siri,
  Spotlight and the like. Keep your own one and reuse it; don't make a fresh one for each run.
- **Say so when something takes far longer than usual.** An incremental build is about a minute, a targeted test run
  a few minutes, an iPad install a couple of minutes. Well past that, stop and look for the cause (`uptime`, `ps`)
  instead of waiting or retrying.
- To find a test that never finished, look in the `.xcresult`'s `Staging` folder for a test case that "started" but
  never "passed" or "failed".
