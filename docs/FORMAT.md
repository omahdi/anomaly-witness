# `.witness` recording format 2.2

A recording is a directory with the `.witness` extension. Paths below are relative to its root. A bundle can contain a take, a scan, or just one or more supporting captures. Inspect `info.json` and check which files exist before opening a stream.

## Identification and compatibility

The root `info.json` identifies the format. Version 2.2 uses an integer major version and a separate minor version:

```json
{
  "format": "witness",
  "version": 2,
  "schema_minor": 2,
  "app_version": "2.0"
}
```

`app_version` identifies the writer. Readers should accept unknown fields and missing optional sidecars. Writers must preserve existing JSON field types, omit absent optional values, and use finite numbers. The `main` field is `"phone front"`, `"phone back"`, `"other camera"`, or `""`. When present, `main_video` gives the relative movie path.

- `bundle_id` is a UUID. `date`, `mode`, `parts`, `seconds`, `take_seconds`, `scan` and `scan_shares_space` describe the recording and how its parts relate.
- `health` is `CLEAN`, `WARN` or `DROPS`. `health_issues`, `drops_by_stream` and `recovered` describe recording problems and recovery.
- `storage_kind` is `internal` or `external`. `is_simulated: true` identifies synthetic data. Optional `title` (user-assigned display name), `flagged`, `notes`, `sun`, `slate`, `script_id`, `script_title` and `script_take_number` carry library, production and script-project metadata.
- Presence flags include `has_hdri`, `has_ir`, `has_clean_plate`, `has_survey`, `has_object_scan`, `has_room_plan` and `has_face_scan`. Only earlier versions wrote `has_room_tone`.

`journal.jsonl` is an append-only recovery log. Its events include `begin`, `part_start`, `checkpoint`, `marker`, `drop`, `part_end`, `finalize_start` and `committed`. The optional `manifest.sha256.json` contains `schema: 1`, `created_at`, `total_bytes` and `files` entries with `path`, `bytes` and `sha256`. It excludes itself, `.DS_Store` and unfinished `.part` files.

### What changed in 2.2

All additions are optional. A 2.1 reader can ignore the new fields and files. Existing CSV headers and the major version are unchanged.

- Root metadata adds the project, monitor look and device capabilities.
- Camera records add lens measurements. Depth sidecars add source and capture quality.
- Tracked takes and scans can include feature points and plane anchors.
- Rear stereo capture can store **relative disparity** in a separate stream.
- A take filmed with Previz on carries its markers in `survey/`, and its `has_survey` flag is true.

### Project, monitor and device

`project_id` is the project identifier (a UUID string for new projects). `project_name` is its name when the recording was linked. These are separate from the script fields.

`monitor_look` describes the viewfinder at the start of a camera take. Sound-only captures omit it. `name` is the display name and `baked` is `false`: the movie retains the camera encoding.

| Example `monitor_look` | Selection |
| --- | --- |
| `{"kind":"builtin","id":"filmic","name":"Filmic","baked":false}` | `neutral`, `filmic`, `punch`, `soft`, `warm`, `cool`, `mono` or `bleach` |
| `{"kind":"shader","id":"rec709","name":"Rec.709","baked":false}` | `rec709`, `agx`, `agxPunchy` or `raw` |
| `{"kind":"custom","file":"Print-2.cube","name":"Print","baked":false}` | Imported `.cube` file name. The recording does not embed the file. |

Witness generates a 33 × 33 × 33 cube for a built-in look in each input encoding (including SDR Rec.709, HLG, Apple Log and Apple Log 2). Playback uses the recorded stream's encoding.

In a saved setup, both generated and imported looks use `screen.look: "customLUT"`. `screen.customLUT` holds `builtin:<id>` for a generated look or the file name for an import. Use `monitor_look` for the take's selection; a saved file name can remain in the setup while a shader is active.

`device_capabilities` records Boolean hardware capabilities, independent of which streams were enabled. Appending a capture preserves an existing snapshot. For example:

```json
{"lidar":false,"truedepth":true,"multicam":true,"stereo_depth":true,"apple_log":false,"apple_log_2":false,"variable_aperture":false}
```

## Time and coordinates

Capture times `t` and `t_host` are in seconds on the host clock unless a stream specifies otherwise. `clock_sync.json` describes the mapping from `canonical_clock: "mach_absolute_time_cmclock_host"` to wall time. For a host time `t`, the corresponding Unix time is approximately `wall_clock_unix_start_s + (t - wall_clock_host_start_s)`. `wall_clock_bracket_s` describes the sampling interval. The report can include `mach_continuous_minus_absolute_s`, `ar_minus_host_s`, timecode, `ntp` (`server`, `offset_s`, `rtt_s`, `stratum`) and synchronization anchors (`t_host`, `t_sync`, `offset_s`, `relative_rate`).

AR poses, survey points and room meshes use a right-handed, Y-up frame in metres. The camera looks along local −Z with +Y up. Pose matrices map camera to world; `mRC` denotes row R, column C, serialized by column. Motion sensor axes point right (+X), toward the top of the phone (+Y) and out of the screen (+Z). `attitude.csv` stores the phone-to-world quaternion, scalar first, with a vertical Z axis and arbitrary initial heading.

## CSV streams

Each file starts with its header. Every row has exactly the header's field count and ends in a newline, including the last row. Fields cannot contain commas or line breaks; writers replace embedded commas with semicolons. Quoting does not escape separators. Numeric values must be finite. The following column orders are fixed.

| Path | Header |
| --- | --- |
| `attitude.csv` | `t,qw,qx,qy,qz,gravity_x,gravity_y,gravity_z,user_x,user_y,user_z,rate_x,rate_y,rate_z` |
| `imu.csv` | `t,sensor,x,y,z` |
| `height.csv` | `t,relative_m,pressure_kpa` |
| `take/frames.csv` | `camera,frame,t,exposure,iso,lens,fx,fy,cx,cy,iso_exact,wb_red,wb_green,wb_blue` |
| `take/face_depth.csv`, `take/room_depth*.csv`, `scan/room_depth*.csv`, `take/room_disparity.csv` | `frame,t,offset,bytes,width,height,type` |
| `take/ride.csv` | `t,travel_m,speed_mps,doors,level,headroom` |
| `scan/path.csv`, `take/path.csv` | `frame,t,m00,m10,m20,m30,m01,m11,m21,m31,m02,m12,m22,m32,m03,m13,m23,m33,fx,fy,cx,cy,exposure,exposure_offset,tracking,light_lumen,light_kelvin,iso` |

`attitude.csv` is nominally 100 Hz. In `imu.csv`, `g` denotes angular velocity in rad/s, `a` acceleration in G and `m` magnetic field in µT. `height.csv` preserves the cumulative relative height offset when a scan follows a take. `camera` is `face`, `room` or `back`.

`scan/face.csv` and `scan/face/face.csv` have 73 columns: `face,t`, the 16 matrix elements in `path.csv` order, `look_x,look_y,look_z`, then the 52 blendshape coefficients in header order.

### Additional streams in 2.1

`take/frames_v2.csv` preserves raw presentation timestamps, timing, intrinsics, exposure and color information without extending `frames.csv`:

```text
camera,written_frame,seq,t_host,t_raw_pts,pts_value,pts_timescale,duration_s,t_callback_host,exposure_s,iso_exact,aperture,lens_pos,focus_dist_m,focus_dist_src,wb_r,wb_g,wb_b,cct_k,tint,ev_offset,fx,fy,cx,cy,stab_mode,ae_locked,awb_locked,af_locked,exp_shifted,readout_s,readout_axis,readout_sign,color_space,range,timecode
```

| Path | Header |
| --- | --- |
| `events.csv` | `t_host,kind,label,value` |
| `take/drops.csv`, `scan/drops.csv` | `stream,t_host,t_raw_pts,expected_seq,kind,reason,reason_info,gap_frames` |
| `scan/lighting.csv` | `t_host,ambient_lm,cct_k,grain_intensity,dir_x,dir_y,dir_z,dir_intensity` |
| `survey/points.csv` | `id,label,kind,x,y,z,t_host,confidence` |
| `slate/events.csv` | `t_host_scheduled,t_host_flash_presented,t_host_audio_peak,output_latency_s,kind,timecode,scene,shot,take` |
| `sensors/telemetry.csv` | `t_host,thermal,pressure,battery,charging,free_bytes,write_mbps,buffer_pressure,drops_total,hw_cost,pressure_cost` |
| `sensors/attitude_heading.csv` | `t_host,true_heading_deg,magnetic_heading_deg,accuracy_deg,lat,lon,alt_m,horiz_acc_m` |
| `sensors/altitude_abs.csv` | `t_host,altitude_m,accuracy_m,precision_m` |

`free_bytes` matches the value the app displays and may be an estimate between exact readings taken at least every 10 seconds.

## Video and depth

Movies are named for their streams: `take/face.mov`, `take/room.mov` and `take/back.mov`. Match each movie's samples in order to the rows for its camera in `take/frames.csv`. Movies use a single format description, two-second fragments and a timescale of 1,000,000 for movie and video media. HEVC frame reordering is disabled. Pixels retain sensor orientation; use the track's preferred transform or `rotation_in_file` for display. A live-tracked rear take can include `take/path.csv` and `take/room.obj`.

`take/info.json` uses `clock_domain: "host_mach_absolute"` and `camera_clock_shift: [0.0, 0.0]` because frame and depth times are already converted. `raw_camera_clock_shift` retains the original start and end offsets. Other fields include `stream_stats`, `drops_by_stream`, `drop_summary`, `exposure_shifts` and `timecode_start`.

For each camera in `cameras`, `log` is `true` for **both** Apple Log and Apple Log 2. Use `color_space` to distinguish `apple_log`, `apple_log_2`, `hlg_bt2020`, `p3_d65` and `rec709`. HLG uses the `arib-std-b67` transfer tag. Camera metadata can also specify primaries, transfer, YCbCr matrix, range, pixel format, chroma subsampling, bit depth, stabilization, exposure locks, lens and rolling-shutter readout, first and last timestamps, and written, expected and dropped frame counts.

Each camera entry can include `focal_35mm` (35 mm equivalent focal length in millimetres), `fov_deg` (field of view in degrees adjusted for zoom), `min_focus_mm` (minimum focus distance in millimetres) and `aperture_min` and `aperture_max` (f-number bounds, equal for a fixed aperture).

Each depth CSV indexes a matching `.bin`. Read `bytes` bytes starting at byte `offset` and decode **one independent LZFSE stream** including its `bvx$` trailer. The result is `width × height` tightly packed samples in unrotated sensor order, without row padding.

- AVFoundation `take/face_depth.bin` and `take/room_depth.bin`: `f16`, two bytes per pixel, metres.
- ARKit `take/room_depth.bin` and `scan/room_depth.bin`: `f32`, four bytes per pixel, metres.
- `take/room_depth_confidence.bin` and `scan/room_depth_confidence.bin`: `u8`, one byte per pixel, values 0, 1 or 2.

`lenses.json` and `*_depth_camera.json` carry calibration data: `fx`, `fy`, `cx`, `cy`, `reference`, `pixel_mm`, distortion and undistortion tables, distortion center, `extrinsic_columns` (four columns of three values, translation in millimetres) and readout information.

AVFoundation `*_depth_camera.json` can include `source` (`lidar` or `truedepth`), `accuracy` (`absolute` or `relative`), `quality` (`high` or `low`) and `filtered` (Boolean) from the first delivered frame. These fields can appear without calibration if the camera supplies none.

### Rear stereo disparity

**Disparity is relative. Never read it as metres or use its reciprocal as metric depth.** On supported phones without LiDAR, `stereoDepth: true` in the setup requests rear dual-wide capture. Check for the files: the session can fall back to video alone.

- `take/room_disparity.csv` uses `frame,t,offset,bytes,width,height,type`. `frame` starts at zero, `t` is host time and `type` is `disparity_f16`. `take/info.json` counts these frames in `room_disparity_frames`, separately from `room_depth_frames`.
- `take/room_disparity.bin` uses the same independent LZFSE blocks and byte offsets as depth. Each decoded frame contains `width × height` unfiltered, tightly packed little-endian Float16 samples in sensor order, two bytes per sample. The writer preserves the original sample bits.
- `take/room_disparity_camera.json` uses the calibration fields above when available, plus `source: "stereo_dual_wide"`, `unit: "1/m"`, `filtered: false` and the reported `accuracy` and `quality` when known. For example, `accuracy: "relative"` describes the scale even though the unit is inverse metres. Treat the stream as relative regardless of the calibration fields.

## ARKit scene geometry

At stop, a tracked take or scan can write two files beside its `path.csv`. Each file is omitted if its collection is empty.

`take/feature_points.ply` and `scan/feature_points.ply` store the latest finite position for each sampled ARKit feature identifier, up to 200,000 identifiers. The UTF-8 header below uses `N` for the decimal vertex count:

```text
ply
format binary_little_endian 1.0
comment metres, same ARKit world space as path.csv
element vertex N
property float x
property float y
property float z
end_header
```

Immediately after the newline following `end_header` are `N` vertices. Each is three little-endian Float32 values (`x`, `y`, `z`), 12 bytes with no padding or identifier.

`take/planes.json` and `scan/planes.json` describe the plane anchors at stop:

```json
{
  "space": "arkit_world_y_up_m",
  "planes": [{
    "id": "093B59B9-2177-4572-A63A-041772179FE1",
    "alignment": "horizontal",
    "classification": "floor",
    "transform": [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,-1.5,0,1],
    "center": [0,0,0],
    "width": 4.5,
    "height": 3,
    "rotation_y": 0
  }]
}
```

`id` is the anchor UUID. `alignment` is `horizontal` or `vertical`. Optional `classification` is `floor`, `wall`, `ceiling`, `table`, `seat`, `window`, `door` or `none`. `transform` maps anchor coordinates to world coordinates (16 numbers, column-major). `center` is local `[x,y,z]` in metres. `width` and `height` are the plane extent in metres; `rotation_y` is its rotation in radians about the anchor's Y axis.

## Optional captures

- **Audio:** The lead movie's first audio stream carries 48 kHz, 24-bit LPCM when recorded. For `other camera`, look in `take/room.mov`. The sync sweep runs linearly from 1 to 6 kHz over 0.35 seconds with 10 ms fades. `audio/info.json` describes the route, channel roles, levels, timing, distinctness and sync events. Audio files include `front.wav`, `back.wav`, `stereo.wav`, `external.wav` or multichannel CAF, and `foa_4ch.caf` (four channels, ACN/SN3D). Wild tracks use `wild_<nn>_<slug>.wav` with `wild_tracks.json`, and impulse responses use `ir_clap_<nn>.*`. Only earlier versions wrote `audio/room_tone.wav` and `audio/room_tone.json`.
- **Scan:** `scan/room.obj` and `take/room.obj` use the same space as the corresponding path and end with a newline. Other representations include `room_colored.ply` (binary little-endian with normals, RGB, confidence and class), `room.glb` and `room.usdz`. `scan/keyframes/` contains images and `keyframes.json`. `scan/world.arexperience` stores an AR world map. `scan/roomplan/` holds room models and JSON, `scan/object/` holds source images and reconstruction, and `scan/face/` can include `face_topology.json`, `face_vertices.f32` (three floats per vertex), `neutral.obj` and `info.json`.
- **Lighting:** `hdri/env.exr` is a linear half-float, 2:1 equirectangular OpenEXR image. `env.hdr` uses Radiance RGBE. Other files include `env_preview.png`, `probe.exr` or `probe.hdr`, `coverage.json`, `sh_lighting.json`, and source exposures with `brackets.json` under `brackets/`. `plates/` contains numbered clean plates, charts and metadata.
- **Production metadata:** `survey/points.json` carries survey points and optional `camera_height_m`. `slate/slate.json` describes the slate, and optional `slate/script.json` stores a snapshot of the linked script as read (see [SCRIPTS.md](SCRIPTS.md)). `metadata/` can contain `acam.json`, `sun.json`, `flicker.json` and `calibration_v2.json`. `take/practical_light.json` describes practical lighting. `take/said.json` is optional for scripted or transcribed dialogue.
