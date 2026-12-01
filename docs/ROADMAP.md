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

## Host render (the only display mode, Dec 2026)

The glasses' X1 late-warps what we draw (method from pablo-collantes/xreal-spatial-desk, proven there on a 1S
with firmware 2.1.0). We render every screen in 3D from our head pose into a 1920x1200@60 frame, write that
pose into the frame's top two rows (`HostRender.recordRow`), and stream our head pose per IMU sample to the
glasses' remote tracker (0x2AF8). Scene mode 1 (0x2829) turns it on. Screens can be anywhere: no single
canvas and no recentering, and our render latency drops out. Encoders match the reference byte for byte
(`Fixtures/hostrender-golden.txt`). The renderer reads the stamp back every 600 frames and logs whether it
decodes. The glasses' own log (0x2828 → 169.254.2.10:51989) tells us whether they are holding the picture.

- [x] Encoders, pose stream, scene mode on/off, crash recovery, 60 Hz 1920x1200, factory FOV (0x271F)
- [x] Engages on the 1S with firmware 2.1.0 (2026-12-01): scene 1 with the remote tracker, 1000 poses/s.
- Removed: the glasses-anchored canvas, Mac-tracked mode, every kind of glasses recentering, the car
  slide/re-anchor code and its simulator, latency tuning and smoothing. Older firmware is refused with a
  message (`--force-host-render` overrides the check).

## Phase 1 — Simulator (in progress)

- [x] Scripted scenarios (stationary, desk, car, car+looking), sensor models, real HeadTracker, 120 Hz
      pipeline with late latching / prediction / display latency; jitter/swim/drift metrics; regression tests.
- [x] Replay real recordings (desk, car drives) against an offline "truth" estimate (+ real-data regression tests).
- [x] Visual simulator: Virtual Glasses viewer (stabilised camera, room grid = truth, Error ×5).
- [ ] Realistic display model: panel refresh, scan-out, dropped frames, glasses processing delay.
- [ ] Calibrate the display-latency model from the user's ⌃⌥←/→ setting.

## Phase 2 — Core polish

- [x] Settings window (SwiftUI): display/layouts, tracking, interaction, glasses brightness, permissions.
- [ ] First-run setup walkthrough (permissions, calibration, latency).
- [ ] Split AppController (glasses session / safety / menu) — it is ~1,100 lines.
- [ ] Reconnect / sleep / wake robustness; lid-closed use; pause when the glasses are taken off.

## Phase 3 — Productivity features (user priority: all of these)

1. [x] **Space cursor + grab handles** (viewer: done and testable; glasses: built, needs hardware test): pushing the pointer past a screen's outer edge moves it into the
   3D space (drawn by us on the glasses display); handles around each screen move/resize it; moving
   back onto a screen hands the pointer to macOS.
2. [x] **Layouts & presets**: 1–6 screens; Dual / Triple / Code (portrait-landscape-portrait) / Ultrawide;
   saved named layouts; per-screen resolution, size and distance.
3. [x] **Place screens by hand** (move, resize, scroll = distance; tilt not yet).
4. [x] **Look-to-focus** (needs hardware test): pointer and keyboard focus jump to the screen you look at.
5. [x] **See-through when looking down** (needs hardware test): screens fade when you look at the keyboard/phone.
