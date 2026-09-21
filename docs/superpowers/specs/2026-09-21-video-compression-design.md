# Optional Video Compression (ecom-mobile) — Design

**Date:** 2026-09-21 · **Status:** Approved (approach and options chosen by user)

## Goal

Let the operator shrink recordings, opt-in only. Two entry points:

- **Automatic** — a Settings toggle compresses each recording as part of the
  existing post-save pass.
- **Manual** — a compress action per video in the Video Library, plus a
  "Compress all" bulk action for the existing backlog.

### Why now

Measured on the target device (Galaxy Z Fold5, `SM-F9460`, Android 16) on
2026-09-21:

| Metric | Value |
|---|---|
| Saved recordings | 47 |
| Total size | 5,373 MB |
| Total footage | 2.1 h |
| Bitrate (every file) | ~5.72 Mbit/s |
| Typical parcel video | 8–9 min, 350–390 MB |

Every file sits at the configured 6 Mbit/s recording cap. Worse, the public
Movies collection is **not writable** on this device — `storage_root.dart`
logs `Video root not writable (/storage/emulated/0/Movies/EcomTracker)` and
falls back to app-private storage — so all 5.4 GB lives inside the app
sandbox, where it also dies with an uninstall.

## User decisions

1. **Replace the original in place.** One file, one name, one DB row. The
   backup-swap from `watermark_service.dart` is retained, so a failed encode
   can never destroy a recording.
2. **Quality is a setting** with three named presets, defaulting to Balanced.
3. **Both manual scopes**: per-video action *and* "Compress all".

## Approach (A — one encode, two job kinds)

### The finding that drives the design

`WatermarkService` **already re-encodes every recording** with
`libx264 -preset veryfast -crf 20` (`buildFfmpegArgs`). Compression therefore
does not need a pass of its own for new recordings — it only needs to change
the CRF of the encode that already runs.

For a new recording, auto-compress costs **zero additional encode time**.

### Rejected alternatives

- **B — separate `CompressionService`.** Structurally closest to
  `ecom-py/video_compressor.py`, but two independent queues can run FFmpeg
  concurrently and thermally thrash the phone, so they would need
  cross-queue coordination anyway. New recordings would also be encoded
  twice (CRF 20, then CRF 28): double the CPU time and two generations of
  loss for no benefit.
- **C — chain a compress job after each watermark job.** Simplest to
  describe, still double-encodes everything.

## Components

### 1. `VideoProcessingService` (renamed from `WatermarkService`)

Same file, same serialized `_tail` queue, same `FfmpegRunner` seam. One
worker, never two concurrent FFmpeg sessions.

Two job kinds share a single `_runEncode` path; only the filtergraph and the
CRF differ:

| Job | Filters | CRF | Trigger |
|---|---|---|---|
| `PostSaveJob` | optional downscale + watermark | quality setting, else 20 | a recording finishes |
| `CompressJob` | none (watermark already burned in) | quality setting | library action |

`queueStatus` gains a job-kind label so the UI can report
"Compressing 3 of 47" rather than an unlabelled spinner.

Note the interaction matrix for a new recording:

| Watermark | Auto-compress | Result |
|---|---|---|
| on | off | one encode at CRF 20 (today's behaviour) |
| on | on | one encode at the chosen CRF — **no extra cost** |
| off | on | one encode, no drawtext filters |
| off | off | no encode at all (today's behaviour) |

### 2. Settings — Video tab

```
Compression
  [x] Compress videos automatically after recording
  Quality:  ( ) High quality  ~60% smaller
            (*) Balanced      ~80% smaller
            ( ) Small         ~90% smaller
```

Backed by `compression.enabled` (bool) and `compression.crf` (23 / 28 / 32).
Both keys were pruned from `SettingsManager.legacyDesktopKeys` earlier the
same day as dead desktop leftovers; they are re-introduced here as live keys
and removed from the prune list. Preset names are UI-only.

Projected outcomes for the measured 5,373 MB library:

| Preset | CRF | 430 MB / 10 min becomes | Library becomes |
|---|---|---|---|
| High quality | 23 | ~170 MB | ~2.2 GB |
| Balanced | 28 | ~85 MB | ~1.1 GB |
| Small | 32 | ~43 MB | ~550 MB |

### 3. Video Library UI (`search_screen.dart`)

- Per-tile compress icon next to the existing share icon. A compressed tile
  shows `✓ 85 MB` in place of the action.
- Toolbar action `⬇ Compress all (N)` where N counts uncompressed rows, with
  an N-of-M progress row while it runs.
- Both paths enqueue onto the same `VideoProcessingService` queue.
- "Compress all" warns before starting: the measured backlog is roughly
  **50 minutes of continuous encoding** for 2.1 h of footage, so the dialog
  advises keeping the phone on charge.

### 4. Schema — separating two overloaded concepts

`compression_status` currently tracks the **watermark** backlog:
`getPendingCompressions()` drives the main screen's "Watermark All" button,
and a finished watermark pass writes `'skipped'`. Adding real compression to
the same column would make both features unreadable.

Migration, via the existing ALTER-TABLE path in `database.dart`:

1. Add `watermark_status TEXT DEFAULT 'pending'`.
2. Backfill it from the current `compression_status` values.
3. Reset `compression_status` to `'pending'` for all rows — accurate, since
   no existing recording is compressed.

`compression_status` then returns to its original meaning, with the states
`pending` / `processing` / `completed` / `failed`. The already-present
`compressed_file_size_mb` and `compression_ratio` columns are populated on
success; `compressed_filename` stays unused because the file is replaced in
place.

`file_size_mb` is updated on success so the library caption and
`getTotalStorageUsed()` stay truthful.

## Failure policy

Unchanged from the watermark rule — **never lose the video**:

1. Encode to `<base>.cmp_tmp.mp4`.
2. Verify: non-zero length, and duration within a small tolerance of the
   original. A truncated or stalled encode fails here rather than replacing
   a good recording with a short one.
3. Swap: original → `.bak`, tmp → original, delete `.bak`.
4. Any failure at any step restores `.bak`, deletes the tmp, logs a warning,
   and marks the row `failed`. The original survives.

A row marked `failed` stays visible as uncompressed and can be retried.

## Testing

The `FfmpegRunner` seam already exists, so the following are unit-testable on
the host VM with no device:

- quality preset → CRF mapping, and the settings round-trip
- filtergraph and argument construction for both job kinds
- the interaction matrix above (which encode runs, at which CRF)
- swap-and-restore on every failure branch, including the duration check
- queue serialization — a compress job and a post-save job never overlap
- the schema migration: backfill correctness on a pre-migration database

## Open implementation question

Whether `ffmpeg_kit_flutter_new`'s Android build ships `h264_mediacodec`.
Hardware encoding would be substantially faster and cooler, but MediaCodec is
bitrate-based rather than CRF-based, so the presets would map to target
bitrates instead. To be probed during implementation, falling back to
`libx264` if absent. The preset names and the settings schema are unaffected
either way.

## Out of scope

- Audio settings — recordings are `enableAudio: false`.
- Resolution changes as part of compression; the existing post-save
  downscale already covers that.
- Re-compressing an already-compressed file.
- Scheduling compression for idle or charging time.
