# Witness Android Port Implementation Plan

**Goal:** Record a ten-second sideways move on a Galaxy S24 Ultra, export a tracked take and check that a virtual object stays on a real mark in Blender.

**Architecture:** Keep capture in the Android app and serialization in a pure Kotlin module. Use a desktop test to check the boundary between the recording and Blender. See the [overview](README.md) for scope.

**Tech stack:** Kotlin, Gradle Kotlin DSL, Compose, ARCore, OpenGL ES, MediaCodec, MediaMuxer, Python and Blender.

All paths below are proposed relative to the repository root unless linked. Commands are acceptance checks for future commits, not tests already run. For each task, reproduce the failure with a test first, implement the smallest fix, rerun and commit independently.

## 1. Pin the contract before opening a camera

- [ ] Compare [FORMAT.md](../FORMAT.md), the [demo writer](../../Witness/Engine/Simulator/DemoBundleSeeder.swift), [library](../../Witness/Engine/Storage/BundleLibrary.swift) and [exporter](../../Witness/Engine/Exporters/AppPackExporter.swift). Record actual movie lookup, frame numbering, tracking codes and missing-value handling in `docs/android/compatibility.md`.
- [ ] Create `android/settings.gradle.kts`, Gradle wrapper, `android/bundle/build.gradle.kts` and `android/app/build.gradle.kts`. Pin compatible JDK, SDK, plugin and ARCore versions in the build documentation. Keep SDK paths local.
- [ ] Add `android/bundle/src/test/resources/minimal.witness/` with explicitly simulated inputs: identity, a one-metre translation and a dropped sample. In `android/bundle/src/test/kotlin/BundleWriterTest.kt`, assert exact CSV headers, final newlines, finite values, column order and relative paths. Reject a transposed matrix and a broken movie reference.
- [ ] Implement `android/bundle/src/main/kotlin/BundleWriter.kt`. Check `info.json`, `take/info.json`, `take/frames.csv`, `take/path.csv` and loss reporting against the fixture. Resolve Android clock labels and unavailable required fields with reader tests; propose an additive schema change if needed rather than silently changing 2.2.

**Gate:** `cd android && ./gradlew :bundle:test` passes without a phone. Record any incompatibility explicitly before claiming 2.2 support; retain a 2.1 reader fixture.

## 2. Prove capture on the S24 Ultra

- [ ] Add `android/app/src/main/AndroidManifest.xml` and `android/app/src/main/java/witness/MainActivity.kt`. Handle camera denial, AR services installation, pause/resume and unavailable tracking. Show selected configuration, tracking state and depth capability. Do not require depth.
- [ ] In `android/app/src/main/java/witness/TrackedSession.kt`, log distinct AR frames, physical poses, tracking quality and texture intrinsics. Lock orientation and avoid a second independent Camera2 session. Investigate shared camera only if metadata requires it.
- [ ] In `android/app/src/main/java/witness/VideoSink.kt`, render without UI to the encoder. Derive presentation timestamps from capture time relative to the first frame. Drain the encoder through end-of-stream. Exclude codec configuration buffers from frame counts.
- [ ] Add `android/bundle/src/test/kotlin/FrameLedgerTest.kt` and `android/bundle/src/main/kotlin/FrameLedger.kt`. Test repeated AR timestamps, reordered output, rounding to microseconds, a missing sample and tracking loss. Join by PTS, not callback order. Flag ambiguous matches and never slide subsequent poses into a gap.

**Gate:** `cd android && ./gradlew :bundle:test :app:assembleDebug :app:installDebug`. On hardware, record a stationary shot and a lateral move. Inspect exported media with `ffprobe -v error -select_streams v:0 -show_frames -show_entries frame=best_effort_timestamp_time -of csv=p take.mp4` from the directory containing the exported test movie named `take.mp4`. Every presented frame must map to a row or explicit diagnostic; no unexplained duplicates or accumulated timing shift.

## 3. Deliver a usable take

- [ ] Connect the ledger and writer in `android/app/src/main/java/witness/TakeRecorder.kt`. Write to staging, close media and sidecars before publishing, and offer a user-selected ZIP destination. Test low storage, interrupt, restart and two consecutive takes. Incomplete takes must not appear clean.
- [ ] Add `tools/android/check_take.py` for cross-file and media checks. Run it on both a known-good reference and Android output. Test the Swift export path where available; separately implement `tools/android/import_take.py` for direct desktop use if the existing path requires Apple hardware.
- [ ] In `docs/android/device-tests.md`, record device/software versions, actual resolution, frame timing, tracking gaps and reprojection error. Film textured near and far marks; place a virtual cube on one mark at the start. Inspect first, middle and last frames without re-keying. Repeat after deliberately obscuring the camera.

**Gate:** A desktop user can load the video and animated camera without an iPhone. The clean take has no unexplained frame gaps, flipped axes or visible sliding at the mark. Publish measured pixel drift and define a numeric regression threshold from repeated runs. The interrupted take reports degraded tracking.

## 4. Optional depth, then broader parity

- [ ] Probe raw depth availability and timestamps in `android/app/src/main/java/witness/DepthSource.kt`. Preserve confidence and invalid pixels; distinguish new observations from reprojected depth. Test near/far targets, missing depth and camera motion.
- [ ] Test millimetres to metres, row strides and sensor orientation in `android/bundle/src/test/kotlin/DepthWriterTest.kt`. For `take/room_depth.bin`, choose and verify a reader-compatible type (2.2 uses f32 for tracked ARKit and f16 for AVFoundation); test metric values and independent LZFSE blocks against the CSV offsets using a reference decoder. Review native dependency licensing and ABI support first. If unavailable, omit the stream rather than mislabel another encoding.
- [ ] Repeat the clean shot with depth disabled and enabled; compare frame loss, thermal behavior and storage. Only then prioritize audio sync, motion logs, lighting and additional devices. Keep segmentation a separate post-production experiment.