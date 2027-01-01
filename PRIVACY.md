# Privacy policy

Witness: VFX & CGI Camera, published by Anomaly Innovations, Inc. Effective December 30, 2026.

Anomaly collects no data through Witness. The app has no accounts, analytics, advertising or third-party SDKs, and it sends us nothing. What you record stays on your iPhone, or on a drive you choose, until you share, back up or delete it.

“Anomaly”, “we” and “us” mean Anomaly Innovations, Inc. This policy covers the Witness iOS app.

## TrueDepth camera and face data

Witness can use the TrueDepth camera and Apple’s ARKit face tracking. This section covers all face data in the app.

### What is captured

- **Face scan.** When you record a Face scan, Witness saves the 3D face mesh for each frame, a neutral face model, the position and rotation of the head, the look-at point and ARKit’s 52 blendshape coefficients, which describe facial expression.
- **3D Scan.** On supported iPhones, the front camera can track the face of the person holding the phone during a 3D Scan (a LiDAR mesh scan) and save the same mesh, pose, look-at point and blendshapes. This is off by default. To turn it on or off, open Settings, choose Advanced and change Capture My Expressions While Scanning.
- **Front camera recording.** When you record with the front camera, including when Record Both Cameras is on (the default on supported iPhones), Witness saves video and, when supported by the camera, a series of TrueDepth depth maps. Both can show a face.
- **Focus and stillness.** While the front camera is in use, Witness finds where a face is in the picture and whether it is still. The position is processed in memory and is not saved.

### What it is used for

Face data is used for the visual effects, CGI and 3D recordings you make. Face position is also used on the device to set focus and exposure, warn you when a face is too close, and start a take once the person is still after a scan. Face data has no other use.

### Where it is stored

Face data is stored in the `.witness` recording on your iPhone, or in a folder you choose on an external drive.

### Who it is shared with

No one. Witness never sends face data to Anomaly or any third party, and we never sell, share or disclose it. It leaves your device only when you export, share, copy or offload a recording yourself, for example with Files, AirDrop, a USB-C drive or the Wi-Fi offload server, or when it is part of a [device backup](#backups-logs-and-testflight) you have set up.

### What it is never used for

Face data is never used to identify or authenticate anyone, to build a profile, for tracking or for advertising.

### How long it is kept

Face data is kept until you delete it. Delete the recording in the Witness Library or in the Files app, or delete Witness to remove every recording stored in the app. Delete recordings on an external drive, and any copies you made, separately. When you export, Witness can keep a temporary copy of the export on your iPhone; Witness or iOS clears these later, and deleting Witness removes them. Anomaly has no copies.

## Other data in your recordings

Witness asks for each permission before using it, and you can change your choices in iOS Settings. This data is saved only in your recordings.

### Camera, depth and 3D scans

Video, photos, LiDAR depth, stereo depth from the rear cameras if you turn it on, camera position, the points and flat surfaces ARKit finds while it tracks the camera, markers you place, room meshes, RoomPlan models and Object Capture photos and models. These can show people, your surroundings and the layout of a room.

### Projects

The name you give a project is saved on your iPhone and inside each recording you add to it. Each recording also notes which capture features your iPhone supports, such as LiDAR.

### Microphone

Sound recorded with video, plus wild tracks and impulse responses you choose to record. Witness also listens for its own sync tone to line up audio and video.

### Motion and pressure

Accelerometer, gyroscope, magnetometer, attitude, air pressure and altitude readings, used to describe how the camera moved.

### Location

Location is optional and used only while you are using the app, to work out the sun’s position and compass heading. If you allow it, your recordings include latitude, longitude and altitude. Exports from the Export sheet leave out coordinates (and round sun angles) unless you turn on Include Location; Send to Mac, Copy to Drive and the original recording on your device keep them.

### Speech and scripts

Saved scripts stay on your iPhone in Witness’s `Scripts` folder in the Files app, and a copy of the script you read is saved inside each linked `.witness` recording (`slate/script.json`).

If you use the voice-following teleprompter, Apple’s speech recognition runs on your iPhone to match your words to the script. The recognized words are saved in the recording. Audio and transcripts are not sent to Anomaly or Apple for recognition. If the on-device speech language is not installed yet and you tap Download, iOS downloads that language asset from Apple; no audio or script text is sent.

### Photos

Witness can add an exported video to your photo library when you ask it to, or after each take when Save a Copy to Photos is on. It has add-only access and cannot see your existing photos.

## Network connections

### Wi-Fi offload

You can start a local web server in Send to Mac to copy recordings to, and list, add or remove saved scripts from, a computer on the same network. It stays off until you tap Start, stops when you close Send to Mac, and pauses while Witness is in the background. While it runs, the iPhone announces itself on the local network with Bonjour.

The server uses HTTP, which is not encrypted. A 6-digit PIN is required by default (you can change this in Settings, under Advanced); without a PIN, anyone on the network can download your recordings or change your saved scripts. Use a network you trust and stop the server when you finish.

### Clock check

When you start a recording, Witness asks Apple’s time server, `time.apple.com`, for the current time so that timecode is accurate. The request contains a timestamp and no recordings or identifiers. As with any connection, the server sees your IP address. To stop these requests, open Settings, choose Advanced and switch off Use Internet Time.

### Feedback and support

Send Feedback, in Settings, opens the Witness page on GitHub in your browser, where you can read and post issues. Witness itself sends nothing. What you post on GitHub is public and is covered by GitHub’s privacy statement.

Witness makes no other internet connections (aside from iOS downloading an on-device speech language from Apple if you tap Download in the teleprompter).

## Backups, logs and TestFlight

- **Backups.** If you back up your iPhone to iCloud or a computer, the backup can include recordings stored in Witness. Apple’s terms and your backup settings apply.
- **Diagnostic log.** Witness keeps a small technical log in its folder in the Files app. It stays on your device unless you send it to someone.
- **TestFlight and crash reports.** Witness has no crash-reporting service. If you test it through TestFlight, or choose to share analytics with app developers in iOS Settings, Apple may give us crash reports, usage information and feedback you submit, under Apple’s privacy policy.

## Children

Witness is not directed at children under 13, and we do not knowingly collect personal data from them. We receive no data through the app. If you film a child, get permission from their parent or guardian.

## Changes

If this policy changes, we will post the new version here and update the effective date. If Witness ever starts to collect data, we will update this policy first and say so in the app.

## Contact

Email [ryan@anoma.ly](mailto:ryan@anoma.ly) with questions or requests about privacy. If you write to us, we receive your email address and anything you attach, and use them only to reply and fix the problem. Ask us to delete the conversation at any time.

Anomaly Innovations, Inc.
