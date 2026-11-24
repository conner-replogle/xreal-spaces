# XREAL Spaces roadmap

Goal: the best Mac productivity app for XREAL glasses (1S / One series first).

## Competitive position (Nov 2026)

Researched: VertoXR (vertoxr.com, cross-platform beta, Rust engine), VITURE SpaceWalker for Mac,
XREAL Nebula for Mac (One series unsupported), XRealDesk (Air series only), Breezy Desktop (Linux only).

| Feature | Us | VertoXR | SpaceWalker | XRealDesk |
|---|---|---|---|---|
| XREAL One / 1S without disabling glasses features | ✅ | stabilizer off | ✗ | ✗ |
| Glasses-chip anchoring mode | ✅ | ✗ | ✗ | ✗ |
| Car mode (MacBook IMU cancels car turns) | ✅ | ✗ | ✗ | ✗ |
| Cursor guard / window rescue | ✅ | ✗ | shake mouse | wear sensor + window memory |
| Simulator-tuned tracking (jitter/swim/drift regression tests) | ✅ | ✗ | ✗ | ✗ |
| Many screens, presets, saved layouts | planned | ✅ unlimited, named | 6 presets | 6 presets |
| Drag / resize screens in space | planned (grab handles) | ✅ drag/rotate | ✗ | ✗ |
| Look-to-focus cursor | planned | ✗ | ✗ | ✅ gaze cursor |
| See-through when looking down | planned | ✗ | ✅ | ✗ |
| Smooth follow | planned | ? | ✅ | ✅ |

Top user complaints across these apps: stuck cursor, jitter with several screens, drifting desktops,
windows not restored, reconnect failures. Our cursor guard, window rescue, drift fixes and simulator target these.

## Phase 1 — Simulator (in progress)

- [x] Scripted scenarios (stationary, desk, car, car+looking), sensor models, real HeadTracker, 120 Hz
      pipeline with late latching / prediction / display latency; jitter/swim/drift metrics; regression tests.
- [ ] Replay real recordings (desk, car drives) against an offline "truth" estimate.
- [ ] Visual simulator: watch what the glasses would show (screens vs a room-locked grid) for any setting.
- [ ] Realistic display model: panel refresh, scan-out, dropped frames, glasses processing delay.
- [ ] Calibrate the display-latency model from the user's ⌃⌥←/→ setting.

## Phase 2 — Core polish

- Settings window (instead of menu sprawl); first-run setup (permissions, calibration, latency).
- Reconnect / sleep / wake robustness; lid-closed use; pause when the glasses are taken off.

## Phase 3 — Productivity features (user priority: all of these)

1. **Space cursor + grab handles**: pushing the pointer past a screen's outer edge moves it into the
   3D space (drawn by us on the glasses display); handles around each screen move/resize it; moving
   back onto a screen hands the pointer to macOS.
2. **Layouts & presets**: 1–6 screens; Dual / Triple / Code (portrait-landscape-portrait) / Ultrawide;
   saved named layouts; per-screen resolution, size and distance.
3. **Place screens by hand** (drag, resize, tilt) — built on the space cursor.
4. **Look-to-focus**: pointer and keyboard focus jump to the screen you look at.
5. **See-through when looking down**: screens fade when you look at the keyboard/phone.
