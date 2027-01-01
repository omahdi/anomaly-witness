# Witness

A VFX and CGI camera app for iPhone.

Witness records video along with lens values for every frame, depth, camera path, lighting and sound. Each recording is an open `.witness` folder.

[Join the TestFlight beta](https://testflight.apple.com/join/9UccZ4G3) · [Privacy Policy](PRIVACY.md) · [Support](https://github.com/anomalyco/witness/issues)

## Features

- **Camera:** HEVC and ProRes in Apple Log 2, Apple Log, HLG BT.2020 or Rec.709. Dual mode records the front and rear cameras at once. Intrinsics, exposure, ISO, lens position and white balance are logged for every frame, and dropped frames are listed with a reason.
- **Projects:** Every recording goes into a project. An optional checklist suggests what else the shot could use (lighting, a 3D scan, a clean plate, markers, lens calibration), each with a short animated explainer, and the whole project exports as one archive.
- **Depth and 3D:** LiDAR depth and room mesh, live ARKit camera tracking with its feature points and planes, RoomPlan, Object Capture, and TrueDepth face scans with 52 blendshapes. A 3D scan also captures the room's light. Phones with two rear cameras and no LiDAR can record relative stereo disparity (experimental, off by default).
- **Sensors:** 100 Hz attitude, gyroscope, accelerometer, magnetometer, barometric height, compass heading and sun position.
- **Sound:** First-order ambisonics on supported iPhones, 48 kHz 24-bit stems, wild tracks and impulse responses.
- **Light and plates:** Guided 14-position bracketed HDRI to OpenEXR and Radiance HDR, clean plates, chart and ball stills, and a flicker analyzer.
- **Set tools:** Timecode slate with an audio sync tone, on-screen tracking markers, AR ruler, Previz markers that stay pinned in the room and are saved with the take, lens calibration, A-Cam report, voice-following teleprompter and practical light.
- **Monitoring:** Metal histogram, waveform and RGB parade, false color, zebras, focus peaking, eight built-in looks and your own `.cube` LUTs. Looks change the monitor only; the recording stays clean.
- **Files:** Record to a USB-C drive, browse bundle files in-app, or send to a Mac over local Wi-Fi (PIN-protected by default). Export raw ZIP64 archives, packs for Blender, After Effects, Premiere Pro, DaVinci Resolve, Final Cut Pro, Houdini, OpenUSD and Nuke, 2D floor plans (PDF/SVG), VFX set reports (PDF/CSV), Live Link Face CSV, USDZ, GLB, PLY, OBJ, COLMAP/3DGS, OpenEXR, Radiance HDR and audio.

## Requirements

- iPhone running iOS 26 or later. Rear LiDAR depth and Room, Object and Mesh scans need a LiDAR scanner, Face scans need a TrueDepth camera, and dual-camera recording needs multi-camera support.
- Xcode 27 or later to build.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen), only if you change `project.yml`.

## Build

```sh
git clone https://github.com/anomalyco/witness.git
cd witness
open Witness.xcodeproj
```

To run on an iPhone, choose your own team and a unique bundle identifier under Signing & Capabilities. The iOS Simulator uses a synthetic scene and simulated sensors.

`Witness.xcodeproj` is generated from `project.yml`. After changing `project.yml`, or adding or removing files, run:

```sh
xcodegen generate
```

Run the tests with a simulator you have installed:

```sh
xcodebuild test -project Witness.xcodeproj -scheme Witness \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```

## The `.witness` bundle

A recording holds only the parts you captured:

```text
2026-12-28 14.22.08.witness/
├── info.json               setup, device and take health
├── clock_sync.json         clock offsets and timecode
├── events.csv              markers, claps and exposure changes
├── attitude.csv, imu.csv, height.csv
├── lenses.json             intrinsics and distortion
├── take/                   video, per-frame data, depth and drops
├── scan/                   mesh, depth, camera path, room, object and face
├── audio/                  stems, ambisonics, wild tracks and impulse responses
├── hdri/                   env.exr and env.hdr
├── plates/                 clean plates and chart stills
├── slate/
└── manifest.sha256.json    a checksum for each file
```

All streams use one clock, so frames, depth and poses line up by timestamp. See [docs/FORMAT.md](docs/FORMAT.md) for every file and column.

To load saved teleprompter scripts locally (file drop, Send to Mac HTTP API, `witness://script` links, or Shortcuts) and read linked multi-take bundles, see [docs/SCRIPTS.md](docs/SCRIPTS.md).

## Privacy

Witness has no accounts, analytics or third-party SDKs, and the app sends nothing to its developer. Recordings stay on your device or a drive you choose until you share them. The only internet connections are an optional clock check with `time.apple.com` and an optional iOS download of Apple's on-device speech language if you tap Download in the teleprompter. Recordings can contain faces, rooms and location, so check them before attaching one to an issue. Read [PRIVACY.md](PRIVACY.md).

## Support

Open an issue at [github.com/anomalyco/witness/issues](https://github.com/anomalyco/witness/issues) or email [ryan@anoma.ly](mailto:ryan@anoma.ly).

## Security

Report vulnerabilities privately. See [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
