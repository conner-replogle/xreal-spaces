# XREAL SDK 3.1.0: how XREAL tracks the head (findings, 2026-12-01)

Read from XREAL's public downloads (ControlGlasses-3.1.0 APK server libraries, com.xreal.xr 3.1.0 Unity
package) with Ghidra. Confidence: **H** read in code/disassembly, **M** inferred from strings/structure, **L** guess.
Addresses are Ghidra addresses in `libnr_service.so` (base 0x100000).

## Scope
One / One Pro / 1S do 3DoF on the glasses' X1, not in the SDK (M). The SDK's own filter only has parameter
sets for tracking types 1–6 (Light, Air family); the numbers below are that filter, the closest readable
one. Firmware fragments show an online, temperature-aware bias estimator on the X1 gated on static and
not-worn states (`IMUPose<T>::UpdateGyroBias`, `STATIC/SMALL_MOVING`, bias sources FACTORY/ONBOARD/ONLINE/
EXTERNAL, `gyro_bias_drift`, `temp_diff`, `NonWearing`) (M).

## The filter (H)
EKF on attitude error + gyro bias (+6 states for magnetometer bias and field when `UseMagnetic`).
Defaults in `FUN_017054e4`, overridable with `{"SensorFusion":{…}}`:
- 400-sample sliding mean/variance windows on gyro and accel; 50 Hz low-pass.
- Bias covariance at start/reset 1e-5 (rad/s)²; bias random walk 1e-8 per step; rate noise 1e-5.
- **Rest (bias) update** (`FUN_0171b14c`, strategy 5) only when: both windows full, gyro variance < 3e-5,
  accel variance < 0.003, and the horizontal (pitch/roll-axis) part of (mean gyro − bias) < 0.001 rad/s.
  R = 0.03 + window variance (rad/s)², every sample (gain ~3e-4/sample: settles over seconds).
- **Gravity update when quiet** (strategy 7): gyro var < 0.003, accel var < 0.01.
- **Gravity update while moving** (strategy 1): gyro var < 0.1, accel var < 1.0, and the **yaw part of the
  correction is stripped** (yaw saved, correction applied, yaw restored).
- **Otherwise no gravity update at all.**
- Accel noise σ = 0.2 + 5·√(accel window std) m/s², clamped 0.2–20.
- Magnetometer: Mahalanobis gate 3.0, outlier count 300, re-acquire after 4000, R multiplier 5000;
  switchable off on the glasses.
- Temperature: λ 0 on Air (0.01 Light/Ultra); the SDK reads the factory `gyro_bias_temp_data` and fits
  bias = k·T + b (M for how it's used).
- `ResetGyroBias` (`FUN_01716918`) rebuilds P with **zero attitude–bias cross-covariance** (pitch/roll 0.04,
  yaw 0, bias 1e-5·I): a bias reset never moves the view.
- `libNRBiasService_jni.so` is for the phone's own gyro: 200-sample window, variance ≤ 5e-6 → bias per
  integer °C, saved as JSON for a temperature fit.

## Host render from an XREAL app (partial)
Exists (H) / use (M): `FrameEmbeddedInfo`, `FrameMetaInfo` (buffer_mode, submit_type, submit_line_count),
`UpdateHmdInfo`, `NotifyHMDInfo(Ext)`, `SetEmbeddedDataMode`, `SetGlassesSceneMode`, perception DevicePose
(transform, times, tracking_reason, velocities, acc_bias, gyro_bias). Unity renders each eye from head pose
(predicted to present time) ∘ `GetDevicePoseFromHead`. Focus plane valid only if |n·p̂| ≥ 0.05, else the
default plane (1.4 m, per XREAL's "Display Stability" doc). Not traced: exact record pose, stream rate,
pose_timestamp_offset (FrameEmbeddedInfo class around 0xf4e000–0xf5e000).

## Official doc: "Display Stability" (docs.xreal.com/Rendering/Warping)
"Swim: virtual objects appear to sway with the user's head movement … mainly caused by calibration
issues." Planar reprojection: content is most stable on the stable plane (default 1.4 m ahead).
