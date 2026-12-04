# Notes (OwlLuna fork)

## iOS Simulator: one per session, shut down when done

Several agent sessions (Claude Code and Codex) build and test this app on the same Mac at once. Two of them on one
simulator break each other's launches ("Invalid device state"). A simulator left booted keeps the Mac at 100% CPU for
ten minutes and more while its own system services start up, and it stays booted after the session is finished.

- **Use your own simulator.** Before booting one, see what is already up:
  `xcrun simctl list devices | grep Booted` and `pgrep -fl xcodebuild`. Never boot, shut down, reset or test on a
  simulator another session booted. If none is free for you, create one
  (`xcrun simctl create "Notes – <your session>" com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4 com.apple.CoreSimulator.SimRuntime.iOS-27-2`)
  and delete it again when your work is finished (`xcrun simctl delete <udid>`).
- **One heavy job at a time.** If another session's `xcodebuild` or test run is going, wait or build only; don't start
  a simulator test run on top of it. Say in your report that the tests were skipped and why.
- **Shut down what you booted, in the same turn.** When your simulator work is done (screenshots taken, tests run),
  run `xcrun simctl shutdown <udid>` before you end the turn. Don't leave a simulator running between tasks.
- **Terminate the app before running tests** on your simulator (`xcrun simctl terminate <udid> com.freyphilipp.OwlLuna`),
  or the test host fails to launch.
- Installing on the iPad (`~/AppDeploy/deploy.sh now notes`) needs no simulator.
