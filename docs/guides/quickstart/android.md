# Android: check the phone before porting Witness

Start with the [shared checkout](README.md). Today you can validate AR tracking on a physical phone using a **separate Google sample**. It will not produce `.witness` files. If you only want to install Witness, stop here: there is no Android release on this branch.

## Prepare a Galaxy S24 Ultra

1. On the computer, install [Android Studio](https://developer.android.com/studio). In SDK Manager install Android SDK Platform 37 (the sample’s compile SDK, not a phone OS requirement) and Android SDK Platform-Tools. Use the bundled Gradle JDK. Make the SDK’s `platform-tools` directory available on `PATH` for the terminal checks.
2. On the phone, update Google Play Services for AR. In **Settings → About phone → Software information**, tap **Build number** seven times, then enable **USB debugging** in Developer options. Connect with a data cable and authorize only your own computer.
3. Run `adb devices -l`. Expect `device`, not `unauthorized`. If missing, unlock the phone, check the cable and accept the prompt. If USB debugging is blocked by device policy, use a permitted test device.

## Run the reference sample

From the Witness checkout, put the sample **beside** it, not inside it:

```sh
cd ..
git clone https://github.com/google-ar/arcore-android-sdk.git
cd arcore-android-sdk
git switch --detach a56a896df693ff71080fb7e27469cdc0569da613
cd samples/hello_ar_kotlin
```

Open **that final directory** in Android Studio, let Gradle sync, select the connected phone and run `app`. Grant camera access. If Studio requests an SDK component, install it via SDK Manager. Once configured, `./gradlew :app:assembleDebug` from the sample directory is a build-only check.

## Pass criteria

Aim at a textured, well-lit table. Move slowly until a plane appears. Tap to place an object, move sideways for ten seconds and return. The object should stay near the original point. Record visible drift, tracking interruptions and whether tracking resumes after leaving and reopening the app. If offered, enable depth occlusion and move a real object in front. Report that separately: a working plane test is not a depth measurement.

Disable USB debugging when finished. Do not copy the sample into Witness. See [Google’s quickstart](https://developers.google.com/ar/develop/java/quickstart) for troubleshooting.

## What is still missing

The [port plan](../../android/PLAN.md) proposes a separate `android/` build. Only after its wrapper and modules land will `cd android && ./gradlew :bundle:test :app:installDebug` apply to Witness. The real acceptance test is a clean video plus matching poses, verified in Blender. Google’s sample cannot validate timing, file compatibility or export.
