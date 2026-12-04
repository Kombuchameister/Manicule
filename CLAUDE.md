# Notes (OwlLuna fork)

## iOS Simulator: one per session, shut down when done

Several agent sessions (Claude Code and Codex) build and test this app on the same Mac at once. Two of them on one
simulator break each other's launches ("Invalid device state"). A simulator left booted keeps the Mac at 100% CPU for
ten minutes and more while its own system services start up, and it stays booted after the session is finished.

- **Use your own simulator.** Before booting one, see what is already up:
  `xcrun simctl list devices | grep Booted` and `pgrep -fl xcodebuild`. Never boot, shut down, reset or test on a
  simulator another session booted. If none is free for you, create one
  (`xcrun simctl create "Notes – <your session>" com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4 com.apple.CoreSimulator.SimRuntime.iOS-27-2`)
  and keep it, shut down, for later runs. Its first boot is slow; later ones are quick.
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

- **Run only the test classes the change touches**, with parallel testing off and a short timeout:
  `timeout 400 xcodebuild … test -parallel-testing-enabled NO -only-testing:OwlLunaTests/<Class> …`
  Parallel testing clones the simulator, and every clone has to boot.
- **Don't run the whole of OwlLunaTests as a routine check.** Some tests hang on a simulator and stall the run until
  it times out: `StudyGuideTests.testTheModelOnThisMachineWritesAboutNotes` (waits on the on-device model),
  `ParityTests.testFitWidthAndFitPageEnlargeASmallerPage` (fails on its tool-tray check and can stall the run), and at
  times `InkRestyleCanvasTests.testATrialIsSettledWhenItsInkIsLetGoOrWorkedOn`. If you do run the whole suite, skip
  those with `-skip-testing:` and say which you skipped.
- **Reuse one simulator.** A newly created simulator spends ten minutes or more on its first boot setting up Siri,
  Spotlight and the like. Keep your own one and reuse it; don't make a fresh one for each run.
- A hang shows as "(ipc/mig) server died" or "Invalid device state" right as `timeout` kills `xcodebuild`. To find
  the test that never finished, look in the `.xcresult`'s `Staging` folder for a test case that "started" but never
  "passed" or "failed".
