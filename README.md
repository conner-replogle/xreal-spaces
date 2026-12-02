# XREAL Spaces

A macOS menu bar app that turns XREAL 1S glasses into a world-locked multi-monitor setup: your Mac's screen
straight ahead and eight more screens around it in a 3×3 grid, held still in space as you turn your head.

- **Head tracking:** the glasses' own IMU (~1000 Hz) through an error-state Kalman filter that uses the factory
  calibration (gyro bias vs temperature, display mount).
- **Host render (late warp):** frames carry the pose they were drawn from and the glasses re-project them to
  the latest head pose (firmware 2.1.0+), so screens stay put without lag.
- **Screens:** eight virtual displays the size of the Mac's, arranged in macOS exactly as they sit in the
  space, so the ordinary Mac pointer crosses between them natively. The screens around the Mac's show only
  their windows (no desktop or menu bar); empty ones aren't shown and the pointer hops across them.
- **Windows:** windows on the surrounding screens always fill them, tiled in columns. The layout is
  remembered and put back after a restart.

## Requirements

- XREAL 1S on firmware 2.1.0 or later, connected over USB-C.
- macOS 26+ on Apple silicon. Permissions: Screen Recording, Accessibility, Local Network.

## Build and run

```sh
swift build
swift test
scripts/bundle.sh                       # builds build/XrealSpaces.app and signs it
open build/XrealSpaces.app --args --glasses
```

Sign with an Apple Development identity (set `SIGN_IDENTITY`, or the first one in your keychain is used);
ad-hoc signing works, but macOS then asks for the permissions again after every build.

## Keys

| Key | What |
|---|---|
| ⌃⌥1 … ⌃⌥9 | Send the front window to that screen (1 top left, 5 the Mac's, 9 bottom right) |
| ⌃⌥R | Recenter |
| ⌃⌥X | Emergency stop |
| ⌃⌥G, ⌃⌥M, ⌃⌥P, ⌃⌥T, ⌃⌥F, ⌃⌥D | Debugging (see `docs/DEBUGGING.md`) |

## Notes

- Virtual displays use the private `CGVirtualDisplay` API (header after [DeskPad](https://github.com/Stengo/DeskPad)).
- The glasses' protocol details come from open-source drivers and our own measurements; see
  `docs/research/xreal-sdk-tracking.md`. Not affiliated with XREAL.
