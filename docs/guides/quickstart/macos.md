# macOS: run a Witness test without an iPhone

Complete the [shared checkout](README.md). Use a Mac with full **Xcode 27 or later** per the [project requirements](../../../README.md), not just Command Line Tools. Open Xcode once to finish setup. Install an iOS 26 or newer simulator runtime in Xcode Settings and create an iPhone simulator if needed. No signing team or XcodeGen step is normally needed for the checked-in simulator project.

## Run one test in Xcode

From the repository root run `open Witness.xcodeproj`. Select the **Witness** scheme and an iPhone simulator, not “My Mac” or a physical device. Open [SchemaAndDepthTests.swift](../../../WitnessTests/SchemaAndDepthTests.swift) in Xcode and click the test diamond next to `csvHeadersExact()`. A green check means the frozen CSV headers passed. The older 2.1 suite title is expected: 2.2 kept those headers. This does not test the Android writer.

## Repeat from Terminal

```sh
xcode-select -p
xcodebuild -version
xcodebuild -project Witness.xcodeproj -scheme Witness -showdestinations
```

Choose an available **iOS Simulator** iPhone entry. Copy its `id` (not the placeholder for any simulator). In the same terminal:

```sh
printf 'Simulator UUID: '
read -r SIM_ID
xcodebuild test -project Witness.xcodeproj -scheme Witness \
  -destination "platform=iOS Simulator,id=$SIM_ID" \
  -only-testing:WitnessTests/SchemaAndDepthTests
```

Check for `TEST SUCCEEDED` **and** named tests actually running, including the CSV header check. Zero tests is not a pass. If filtering selects nothing, use the test diamond or run the entire suite:

```sh
xcodebuild test -project Witness.xcodeproj -scheme Witness \
  -destination "platform=iOS Simulator,id=$SIM_ID"
```

If the developer path ends in `CommandLineTools`, select full Xcode under **Xcode → Settings → Locations**. If the destination is missing, check the installed runtime and rerun `-showdestinations`. For a visual smoke test use **Product → Run** on the simulator. The scene and sensors are synthetic; use hardware for tracking quality, depth and thermal behavior.
