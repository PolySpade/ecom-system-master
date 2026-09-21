# External Monitor Preview (ecom-mobile) — Design

**Date:** 2026-09-21 · **Status:** Approach validated on hardware; implementation not started

## Goal

Let the packing station drive an external monitor over USB-C: the **monitor
shows the camera feed full-screen**, while the **phone screen becomes a
button panel** with no live preview. Optional, enabled from Settings.

## Hardware validation (2026-09-21)

Measured on a Galaxy S21 FE (`SM-G990E`, Android 14 / SDK 34) with an
ARZOPA portable monitor over USB-C. Every claim below was verified live,
not assumed.

| Question | Result |
|---|---|
| Is the monitor a real independent display? | **Yes** — `type EXTERNAL`, 1920x1080, its own layer stack |
| Does it support the `Presentation` API? | **Yes** — `FLAG_PRESENTATION` set |
| Is the logical display id stable? | **No** — observed `6 → 7 → 8 → 9` across four reconnects |
| Why does it show a portrait image when idle? | It **mirrors** display 0 (`mDisplayIdToMirror=0`) whenever nothing owns it |
| Can an activity own it? | **Yes** — `am start --display N` works for the app's own activities |
| Does the portrait lock follow onto it? | **Yes** — a portrait activity rotated the display to `cur=1080x1920` |
| Can phone and monitor hold different orientations? | **Yes** — verified simultaneously, see below |
| Can the monitor be captured remotely? | **No** — `FLAG_SECURE`; `screencap`/`screenrecord` return 0 bytes |

### The decisive test

With a throwaway landscape activity installed, both displays were driven at
once:

```
Display 0  cur=1080x2340   MainActivity     ← phone, portrait
Display 9  cur=1920x1080   PreviewActivity  ← monitor, landscape, full-screen
letterboxReason count: 0
```

No letterboxing, no mirroring, each display in its own orientation.

### Things that do NOT work

External overrides were tried and all failed to make portrait content fill a
landscape monitor — this cannot be solved with device settings:

- `settings put global force_resizable_activities 1` — no effect
- `cmd window set-ignore-orientation-request -d N true` — silently refused, still reports `false`
- `am start --display N` with the portrait activity — display rotates to portrait
- `cmd window fixed-to-user-rotation -d N enabled` + `user-rotation lock 0` — keeps the *display* landscape, but the portrait app is then letterboxed into a ~607px centre column (`letterboxReason=FIXED_ORIENTATION`)

The content itself must be landscape. That makes this an app change.

## Approach (A — a second landscape activity)

`android:screenOrientation` is **per-activity**, not per-app. That single
fact is what makes the whole feature simple:

```xml
<activity android:name=".MainActivity"    android:screenOrientation="portrait"/>
<activity android:name=".PreviewActivity" android:screenOrientation="landscape"
          android:exported="false"/>
```

`PreviewActivity` is a **plain Android activity — no Flutter engine**. It
hosts a `SurfaceView` which becomes a second camera preview target. The
phone keeps the existing Flutter UI.

### Rejected alternatives

- **B — `Presentation` API.** Also viable (`FLAG_PRESENTATION` is present)
  and avoids task/back-stack concerns, but a `Presentation` is a `Dialog`
  tied to an activity's lifecycle, adding its own teardown edge cases.
  Approach A was proven on hardware first, so it wins on evidence.
- **C — Flutter multi-view / second `FlutterEngine` on the display.** Two
  Dart isolates cannot share the camera without a native bridge anyway, and
  Android secondary-display embedding is not a stable public Flutter API.
- **D — Samsung DeX.** DeX presents its own virtual desktop (display 2) and
  takes over the monitor output. The feature requires **DeX off**.

## Components

### 1. `PreviewActivity` (Kotlin, exists as scaffolding)

Landscape, full-screen, hosts a `SurfaceView`. Already written and verified
to fill 1920x1080. Remaining work: receive the camera surface, and show a
"waiting for camera" state while the session rebinds.

`android:exported` **must stay `false`** — the app launches it itself. It
was flipped to `true` only so `adb` could drive the validation test, and has
been reverted.

### 2. Second camera preview target (the hard part)

`camera_android` owns the Camera2 capture session and exposes a single
preview target. It must be **vendored and patched** to accept an additional
output `Surface`, so one session feeds both the Flutter texture and the
monitor's `SurfaceView`.

This project has done exactly this before: the 2026-07-19 camera-barcode-scan
spec describes an "ECOM PATCH" to `camera_windows` adding a private
`MethodChannel` for a frame tap. The same shape applies here — a private
channel with `attachPreviewSurface(cameraId, surface)` /
`detachPreviewSurface(cameraId)`, with Pigeon left untouched.

Constraint to respect: adding an output to a Camera2 session requires
recreating the capture session. That must **not** interrupt an in-progress
recording, so attach/detach is only permitted while idle, or must be
deferred to the next idle moment.

### 3. Display lifecycle

The display id changed four times in one session, so:

- Resolve via `DisplayManager.getDisplays(DISPLAY_CATEGORY_PRESENTATION)` at
  use time. **Never cache an id.**
- Register a `DisplayListener` for added/removed/changed, and launch or tear
  down `PreviewActivity` accordingly via
  `ActivityOptions.makeBasic().setLaunchDisplayId(id)`.
- On disconnect, detach the surface and restore the phone preview.

### 4. Phone UI when the monitor is active

The main screen swaps its full-screen preview for a button panel: Video
Label, barcode entry, Scan, Stop, status. Everything already exists in
`_buildControlPanel`; the change is to render it as the whole screen rather
than an overlay, and drop `_buildPreviewArea`.

### 5. Settings

```
External monitor
  [x] Use an external monitor for the camera feed
      When a monitor is connected, the feed moves to it and this screen
      becomes buttons only.
```

New key `display.external_preview` (bool, default false).

## Power

The original motivation was battery. That reasoning is weak and should not
drive the design:

- The dominant draw is the camera sensor, ISP and hardware encoder, not the
  preview.
- Driving DisplayPort Alt Mode **costs** power.
- The USB-C port is occupied, so the phone cannot charge on that port.

**Use a USB-C dock with PD passthrough** — monitor out, charger in — and the
battery question disappears. The real justification is ergonomic: a large
view of the feed while both hands are busy packing.

## Risks

| Risk | Mitigation |
|---|---|
| Patched `camera_android` drifts from upstream | Vendor at a pinned version, keep the patch minimal and clearly marked, as with `camera_windows` |
| Session recreation interrupts a recording | Only attach/detach while idle; defer otherwise |
| DeX hijacks the monitor | Detect the DeX desktop display and tell the operator to turn DeX off |
| Monitor unplugged mid-recording | Recording continues on the phone; detach the surface and restore the phone preview |
| Cannot verify visually from CI or adb | `FLAG_SECURE` blocks capture — on-device checks must assert via `dumpsys window` geometry and `letterboxReason`, as this validation did |

## Testing

Host-testable without a device: the display-selection logic (picking a
presentation display, handling none/several), the settings round-trip, and
the phone-UI swap.

Device-only, asserted through `dumpsys` rather than pixels: display geometry
`cur=1920x1080`, `letterboxReason` count of 0, and the monitor holding its
own layer stack rather than `mDisplayIdToMirror=0`.

## Out of scope

- Showing Flutter UI on the monitor — it gets the camera surface only.
- Multiple external monitors.
- DeX-mode support.
- Touch input on the monitor.
