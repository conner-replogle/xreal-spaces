# Debugging what you see in the glasses

A fixed procedure so a problem can be described exactly and matched to data.

## Set up (once per test, 1 minute)

1. Sit where a **real straight edge** is in front of you: a door frame, a window, a shelf, a monitor.
2. Glasses on, app running. Press **⌃⌥G**: the reference grid appears. It is fixed in the room.
   - Orange vertical line = straight ahead. Green ring = eye level.
   - Lines every 10° (every 5° within 20° of straight ahead). "One line" below means one grid step.
3. Press **⌃⌥R** (recenter) while looking at the real edge, so the orange line sits on or next to it.
4. Menu → Advanced → **Record Motion** (start). Do the tests. Same menu item to stop.
5. Press **⌃⌥M** the moment you see the problem. Each press is numbered in the menu bar ("MARK 3").

## The tests (do each for ~10 s, press ⌃⌥M whenever the problem shows)

| # | Do | Watch |
|---|---|---|
| T1 | Hold still | Does the grid move against the real edge at all? |
| T2 | Turn slowly left and right (±30°, ~2 s per side) | Grid vs real edge while turning and when you stop |
| T3 | Nod slowly up and down | Same |
| T4 | Tilt your head (ear to shoulder) | Same |
| T5 | Turn fast, then stop | Overshoot or settle? |
| T6 | Repeat T2 with **⌃⌥P** (frame prediction off), then ⌃⌥P again | Better / worse / same |
| T7 | Repeat T2 with **⌃⌥T** (raw gyro, filter frozen), then ⌃⌥T again | Better / worse / same |
| T8 | Repeat T2 with **⌃⌥F** (fit to the glasses' picture size), then ⌃⌥F again | Better / worse / same; size change? |

## How to describe it

For each test where something is wrong, give these four:

- **What moves:** whole grid / only the edges of the view / screens but not the grid / lines bend.
- **Which way, relative to the real edge:** slides left/right, up/down, tilts clockwise/anticlockwise, stretches.
- **How much:** in grid lines (e.g. "a quarter line", "two lines").
- **When:** while moving / at the start of a motion / when stopping / after stopping (settles back over N s) / always.

Example: "T2: whole grid slides left about a quarter line while I turn right, and comes back when I stop.
T6 same, T7 same."

Then tell me the recording's file name (menu → Advanced → Open Log shows it, or ~/Library/Logs). The
recording has every IMU sample, every pose we sent, and your marks, so the moments you marked can be
examined exactly.

## Debug keys

| Key | What |
|---|---|
| ⌃⌥G | Reference grid on/off |
| ⌃⌥R | Recenter (straight ahead = where you look) |
| ⌃⌥M | Mark "I see it now" (log + recording) |
| ⌃⌥P | Frame prediction on/off (default on) |
| ⌃⌥T | Raw gyro on/off: filter corrections frozen (default off) |
| ⌃⌥F | Draw for the picture size the glasses actually use (their status line) instead of the calibrated 42.3° |
| ⌃⌥D | The warp's stable plane: at infinity as XREAL's SDK sends it (default, rotation only) or 1.6 m (folds as you move) |
| ⌃⌥X | Emergency stop |
