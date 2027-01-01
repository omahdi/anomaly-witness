# Witness quickstart

Use the fork’s `android-port` branch for these guides. `main` mirrors the iOS project. **There is no Witness Android APK or Gradle project yet.** The two checks below answer different questions; neither requires an iPhone.

- [Android: check the capture device](android.md) — run Google’s ARCore sample on a Galaxy S24 Ultra. This tests tracking, not Witness recording.
- [macOS: test Witness itself](macos.md) — exercise the Swift file-format tests in an iOS Simulator. This is not a native Mac app.

## Get the same source on each development machine

Install Git. For a fresh checkout:

```sh
git clone --branch android-port https://github.com/omahdi/anomaly-witness.git
cd anomaly-witness
```

For an existing checkout of the fork, first check `git status --short` and save any edits. Then:

```sh
git fetch origin
git switch android-port
git merge --ff-only origin/android-port
```

If the fast-forward fails, inspect the divergence; do not reset your work. From the repository root, run this source check with Python 3 before installing either SDK:

```sh
python3 - <<'PY'
from pathlib import Path
import xml.etree.ElementTree as ET
scheme = ET.parse('Witness.xcodeproj/xcshareddata/xcschemes/Witness.xcscheme')
assert any(x.get('BlueprintName') == 'WitnessTests' for x in scheme.findall('.//TestableReference/BuildableReference'))
assert 'func csvHeadersExact()' in Path('WitnessTests/SchemaAndDepthTests.swift').read_text()
spec = Path('docs/FORMAT.md').read_text()
assert 'recording format 2.2' in spec and 'take/path.csv' in spec and 'take/frames.csv' in spec
print('Found WitnessTests, CSV header test and Witness 2.2 format notes')
PY
```

This confirms the checkout, not runtime compatibility. Record `git rev-parse --short HEAD`, device or simulator, OS, tool versions and the first failure when reporting a test. Keep raw footage and device serials private.

## What the upstream sync changes for Android

Baseline `68d1701` → `de9646b`. See the [format](../../FORMAT.md), [design](../../android/README.md) and [implementation gates](../../android/PLAN.md).

- **Adopt now:** 2.2 preserves 2.1 CSV headers and adds optional metadata. Keep installed device capabilities separate from streams actually recorded. Never equate relative stereo disparity with metric depth (`fb99f0e`, `b589ab6`).
- **Test before adding features:** simulate interrupted saves and appends without damaging a good take (`712c9ad`, `30102f2`). Warn when depth lags video (`8282318`); surface heat-related camera downgrades (`a28e6bc`).
- **Next after tracking:** evaluate feature points and planes for aligning a Blender scene (`33bc45d`) and Previz survey markers for checking drift (`993b067`). Define Android coordinate labels rather than claiming ARKit provenance. Projects and monitor looks can wait. The iOS UI changes do not provide Android code.
