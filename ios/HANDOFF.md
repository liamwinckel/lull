# Lull iOS: handoff for Claude Code (local)

You're picking this up from a cloud session that couldn't run macOS tools. You can, so build, install and inspect files directly.

## Project
- This folder (`~/Documents/Apps/lull-ios`) is the iOS app: a SwiftUI WKWebView wrapper around the web lamp (`Lull/Web/index.html`) plus native code in `Lull/Native/`.
- Generated with XcodeGen: `bash setup.sh` after adding or removing files or changing `project.yml`.
- The source of truth is the GitHub repo `liamwinckel/lull` (branch `main`, push straight to main). The web lamp lives at the repo root as `index.html` and is copied to `ios/Lull/Web/index.html`. This folder holds only the `ios/` part.
  - To update from GitHub: `curl -fsSL https://codeload.github.com/liamwinckel/lull/tar.gz/main | tar -xz --strip-components=2 -C ~/Documents/Apps/lull-ios lull-main/ios`
  - Better now: clone the repo, work there, and build from `ios/`.
- Team TMXB3PHSKJ, bundle `com.liamwinckel.lull`, app version 1.1 (build 2). Liam's iPhone is the run destination.
- Liam's preferences: everything smooth and zen, no jerks; push to main; keep his involvement minimal.

## Where things stand
- **Metal renderer (done, smooth):**
  - `Native/LavaRenderer.swift` + `LavaRenderer.metal`.
  - The page sends each frame (`mf` message); Metal draws it under a transparent page.
  - Two passes: soft terms at 1/5 resolution, then the wax at full resolution.
  - Smooth playback clock, adaptive resolution, HDR highlights.
  - A DEBUG-only readout bar sits at the top.
  - Light-card switches: "HDR glow" and "Sharp 120 Hz lamp".
- **Live Photo wallpaper ("Save as wallpaper"): not yet accepted by iOS as moving.** Code is in `Native/LiveWall.swift`.
  - What it makes:
    - HEVC video, 1080×1920, 1.0 s at 60 fps, filmed as a ~3× time-lapse.
    - Silent stereo AAC audio track.
    - Metadata tracks copied from `Native/LiveTemplate.mov`.
    - HEIC key photo at 0.5 s, with Apple maker notes from `Native/LiveTemplatePhoto.jpg`.
    - Content identifier on both halves.
  - `LiveTemplate.mov` is the live-photo-info and still-image-time tracks stripped from a Live Photo made by the intoLive app (the shared public template: 60 samples, 1 s).
  - A Live Photo made by intoLive **does** work as a moving wallpaper on Liam's phone (iOS 27.2.1). Its MOV is the reference.
  - **Update 2026-12-01:** the metadata tracks are no longer written by AVAssetWriter. The movie is written with video (track 1) and silent audio (track 2) only. `Native/LiveMux.swift` then splices the template's two `trak` boxes and their `mdat` in byte for byte, as tracks 3 and 4, like the camera. Edit lists are rescaled to our movie timescale and chunk offsets are moved. Tested on the Mac: AVFoundation reads the still marker at 0.5 s, the same as the template. `placeStillMarker` and the retiming were removed. Built and installed on Liam's iPhone; waiting on his test.
  - Earlier bug (superseded): AVAssetWriter wrote the still-image-time sample at 0 s, spanning the whole clip. intoLive's file has an empty edit to 0.5 s, then a 1/600 s sample.
    - `placeStillMarker(in:at:)` now rewrites that track's `elst` and `stts` after writing. This is untested on device.
    - A hand-patched test pair is in `~/Downloads/lull-test/` (IMG_8344.HEIC + .MOV). Ask Liam whether it animated when AirDropped to the phone.
- **Live wallpaper library (2026-12-01):** "Live wallpaper" opens a picker (`#lw` / `LW` in index.html) with looping previews: My lamp, Island pour, Rising, Pop-in, Side drift.
  - A preset is a scripted take: `__lullChoreo(name, cropY, cropH)` sets up its first frame, `__lullChoreoGo(seconds)` starts it, `__lullChoreoEnd()` restores the user's lamp exactly (blobs, droplets, bubbles, clock) under a fade.
  - Scripted blobs carry `cs`: the director springs them along the script on real time; the single-blob physics skips them, blob-to-blob pressing still applies.
  - The clip stays 1 s / 60 fps (filmed over 3 s). Scripted takes use the last frame as the key photo; "My lamp" keeps the frame at 0.5 s.
  - Debug builds: launch with `LULL_WALL=<preset>` in the environment to save that take a few seconds in (simulator or `devicectl --environment-variables`).
- **First-save freeze (fixed):** `LiveWall.warmUp()` sets up HEVC, AAC, Core Image and the template in the background 6 s after launch and when the picker opens. The page also draws a few hidden WebGL frames, and draws with WebGL while the picker is open, so the renderer switch for the take is already warm.

## Suggested next steps
1. `brew install exiftool` (and `ffmpeg` if missing). Compare the newest Lull export against the intoLive reference.
   - Reference: `~/Downloads/IMB_zYAF2W/IMG_8340.{MOV,HEIC}`.
   - Latest Lull export: `~/Downloads/lull-C4212870-…`.
   - Compare with `exiftool -a -G1 -ee` and box-level (`elst`, `stts`, track order, timescales). Close every difference.
2. Consider building the Live Photo with a Swift CLI or script on the Mac first, then AirDropping it to test, before wiring it into the app. It's a faster loop.
3. Build and install without Xcode's UI:
   ```
   xcodebuild -project Lull.xcodeproj -scheme Lull -destination 'platform=iOS,name=<Liam's iPhone>' -allowProvisioningUpdates build
   xcrun devicectl device install app --device <id> <path to Lull.app>
   ```
4. App Store tasks waiting on Apple's review of 1.0:
   - Create the monthly product `com.liamwinckel.lull.premium.monthly` at $3.99.
   - Set yearly to $19.99 with a 7-day trial; set lifetime to $29.99 at launch, then $49.99.
   - Create the LAVA100 code.
   - Make the 1.1 description price-free.
