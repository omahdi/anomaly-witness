# Witness for Android

**Status: proposal, not a build.** See the [platform quickstarts](../guides/quickstart/README.md) for available tests. First target: Samsung Galaxy S24 Ultra, rear main camera, landscape. The first useful result is a short video whose camera motion can drive a Blender camera without manually tracking the footage. See the [implementation plan](PLAN.md) for milestones and pass criteria.

## What to share

Share **recordings and tests**, not the iOS UI or Apple camera stack. Keep a separate Gradle build under `android/` alongside the Xcode project. Start with a native Kotlin app and a JVM-only bundle library. Keep the existing iOS build unchanged.

- `android/app`: Compose viewfinder controls, permissions and lifecycle. ARCore owns the camera. Draw the same clean camera texture to an encoder surface and a separate preview; draw guides only on the preview. Start with MediaCodec AVC and MediaMuxer MP4. Negotiate actual dimensions and frame rate on device.
- `android/bundle`: accept timestamped frame observations and encoded sample receipts, reconcile them by presentation time, then write the [Witness 2.2 format](../FORMAT.md). No Android dependencies here. Use bounded queues, record loss and never block capture on file export.
- Desktop: validate the raw folder first. A `.witness` directory is **not** a Blender pack. The [Swift exporter](../../Witness/Engine/Exporters/AppPackExporter.swift) creates that pack separately. Test its input assumptions; provide a small desktop adapter if needed so Android users do not need an iPhone.

## Compatibility boundaries

| Concern | Initial policy |
| --- | --- |
| Identity | Root `info.json`: `format: witness`, `version: 2`, `schema_minor: 2`, actual writer version, `main: phone back`, relative `main_video`. Verify MP4 discovery in readers, not just [file classification](../../Witness/Shared/BundleFiles.swift). |
| Timing | Keep original nanoseconds and media PTS. Map to a single monotonic timeline in seconds. Measure offsets and drift; do not assume camera, IMU and system clocks share an epoch. Never label Android time as Mach time. |
| Pose | Use physical camera-to-world pose, not the display view matrix. Metres, right-handed Y-up, camera looking down −Z, columns serialized first. Apply the Blender axis conversion once, at import. |
| Optics | Match texture intrinsics to the encoded pixel grid, including crop, rotation and scale. Do not copy CPU image calibration onto a different texture. |
| Missing data | Omit unavailable optional streams. Test how readers handle missing fixed-column values before defining a convention. Never invent ISO, exposure, white balance or poses. |
| Depth | Optional after tracking works. ARCore depth is not a promise of LiDAR or a person mask. Check support at runtime. Keep capture usable without it. |

Default to local app-private storage and explicit user export. Request camera access only for the silent first slice. Keep real footage and device identifiers out of source control. Defer audio, IMU export, HDRI, multi-camera, room scans, AI masks and live virtual sets until the camera round trip is proven.

## Platform references

[Supported devices](https://developers.google.com/ar/devices) · [ARCore Camera](https://developers.google.com/ar/reference/java/com/google/ar/core/Camera) · [Frame timestamps and depth](https://developers.google.com/ar/reference/java/com/google/ar/core/Frame) · [Raw depth](https://developers.google.com/ar/develop/java/depth/raw-depth) · [MediaCodec](https://developer.android.com/reference/android/media/MediaCodec)