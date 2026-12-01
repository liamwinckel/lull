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
  - Last bug found: AVAssetWriter wrote the still-image-time sample at 0 s, spanning the whole clip. intoLive's file has an empty edit to 0.5 s, then a 1/600 s sample.
    - `placeStillMarker(in:at:)` now rewrites that track's `elst` and `stts` after writing. This is untested on device.
    - A hand-patched test pair is in `~/Downloads/lull-test/` (IMG_8344.HEIC + .MOV). Ask Liam whether it animated when AirDropped to the phone.
- **Known bug:** the first "Save as wallpaper" after launch can freeze the app for a moment and distort the sound. It's probably one-time setup all at once: switching the lamp back to the WebGL renderer, warming up the HEVC encoder, loading the template. Pre-warm these, or move the work off the main thread.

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
