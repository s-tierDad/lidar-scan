# LiDAR Scan (iPhone)

Native SwiftUI + ARKit + RealityKit + SceneKit + ModelIO. No third-party dependencies.

**Needs:** iPhone 12 Pro / 13 Pro / 14 Pro / 15 Pro / 16 Pro / 17 Pro (any model with LiDAR), iOS 16+.

## Set up for iPhone 17 Pro Max
Confirmed from Apple's spec page: LiDAR Scanner, A19 Pro, 48 MP Main / Ultra Wide / Telephoto. What that means here:
- ARKit's world tracking uses the **Main** camera + LiDAR. The app asks the phone for its **highest-resolution camera mode** (4K on current Pro iPhones) in Ultra/Pro, and shows the real capture resolution in the HUD so you can see what you got.
- Budgets scale with the phone's actual RAM (read at runtime): a 12 GB-class phone gets ~1.4x the triangle and photo budget of an 8 GB phone.
- Thermal guard: if iOS reports the phone is hot, photo capture pauses and the HUD says so.
- **Photo format switch (Ultra/Pro): "Max res (4K)" vs "4:3 (full depth)".** 4K video is 16:9 but LiDAR depth is 4:3, and I could not verify from here how ARKit lines them up. The PC tool measures this automatically (see below). If the check says the depth is a centre-crop, 4K photos get *less LiDAR coverage* than the 4:3 mode; then use "4:3" when you care about complete geometry and "4K" when you care about texture sharpness.
- Not used yet: the 48 MP sensor. ARKit can grab 12 MP stills (`captureHighResolutionFrame`) but depth registration for those is unverified, so it is a future upgrade, not a guess shipped blind.

## First real scan — do this order
1. Pick **Pro**, scan a room slowly (~3-5 min), tap Stop, **Prepare dataset for PC**, share it to your PC, unzip.
2. `python lidarpipe.py check <scan_folder>` (30 s). You want **GOOD**. It also prints which depth mapping it detected.
3. Drag the folder onto `run_windows.bat`.
If step 2 says POOR: the poses drifted (scan slower, loop back to the start, better light) or the depth mapping is off. Send me the printout.

## Two ways to use it
- **On-phone (Standard / High / Ultra):** builds a photo-coloured model right on the iPhone. Fast, good, but limited by the phone.
- **Pro + PC pipeline (best quality):** the phone saves a dataset (4K photos, ARKit poses, LiDAR depth + confidence, raw LiDAR mesh). Your PC fuses all depth maps into one clean surface and bakes a *real texture atlas* from the photos. See `pc/README.md`. This is what beats typical phone-only apps.

## What it does
- **Live view:** camera feed with the LiDAR mesh drawn over it as you scan, plus triangle count, photo count and tracking hints ("Slow down", "More light")
- **Photo-colour model:** while you scan it quietly takes sharp, well-spaced photos (skips blurry moments) together with LiDAR depth maps
- **Stop & Build Model:** merges all mesh chunks, refines the mesh (Standard ×1 / High ×4 / Ultra ×16 triangles, within a memory budget) so colour has fine detail, then paints every vertex from the photos. A photo only paints a vertex that is in frame, faces the camera, and is **not hidden behind something closer** (checked against that photo's depth map). Gaps are filled from neighbours.
- **Result viewer:** orbit/pinch/pan the finished coloured model. Toggle **Photo** (true colour) / **Surface** (wall, floor, ceiling…, shaded) / **Wire**. Shows size W×H×D in metres and surface area.
- **Export for 3D work:** **GLB** (glTF, vertex colours: Blender, Unreal, Unity, Sketchfab), **PLY** (binary, colours + normals: MeshLab, CloudCompare, Blender), **OBJ** (+vertex colours), **USDZ** (Quick Look; colour support depends on viewer). Saved to `Files > On My iPhone > LiDAR Scan > Scans`, plus a share sheet.

Units are metres, Y-up (ARKit gravity-aligned).

---

## Path A — you have a Mac
```
brew install xcodegen
cd LidarScan
xcodegen generate
open LidarScan.xcodeproj
```
Xcode ▸ target LidarScan ▸ Signing & Capabilities ▸ pick your (free) Apple ID team ▸ plug in iPhone ▸ Run.

## Path B — Windows only (no Mac): build in GitHub's cloud, sideload from your PC
1. Create a **private** GitHub repo, push this folder to `main`.
2. Repo ▸ Actions ▸ "Build unsigned IPA" runs automatically (or press *Run workflow*). ~5 min.
3. Open the finished run ▸ download artifact **LidarScan-unsigned-ipa** ▸ unzip ▸ `LidarScan-unsigned.ipa`.
4. On Windows install **iTunes and iCloud from apple.com** (not the Microsoft Store versions), then install **Sideloadly**.
5. iPhone: Settings ▸ Privacy & Security ▸ **Developer Mode** ON (restarts phone).
6. Plug in iPhone ▸ open Sideloadly ▸ drag in the .ipa ▸ enter your Apple ID ▸ Start.
7. iPhone: Settings ▸ General ▸ VPN & Device Management ▸ trust your Apple ID ▸ open the app.

Free Apple ID limits: the app expires after **7 days** (just re-run Sideloadly), max 3 sideloaded apps.
A paid Apple Developer account ($99/yr) removes that and enables TestFlight.

If the Actions build fails, the `build-log` artifact has the full xcodebuild output — send it back and it gets fixed.

---

## Scanning tips (physics of the sensor)
- LiDAR range is ~0.5–5 m; best accuracy 0.5–3 m.
- Move slowly, overlap passes, circle objects rather than just panning.
- Dark glossy, glass and mirrors return bad depth. Direct sun degrades it.
- Do a loop and come back to the start so tracking can close drift.
- Big rooms: 1–2 million triangles is normal; export takes a few seconds.

## Known limits of v0.3
- The PC pipeline is tested on synthetic scans only (no real iPhone data was available). It should transfer, but real-world pose drift, motion blur and auto-exposure will cost quality; the first real scan is the real test.
- Colour is **per-vertex** (not a UV texture atlas). At High/Ultra the vertices are ~1–2.5 cm apart, so it looks photographic from normal viewing distance, but very close zoom is softer than a real texture.
- Auto-exposure changes between photos can leave faint brightness seams.
- ARKit's mesh itself is the geometry ceiling: small objects (<10 cm) and thin things are rounded off. It's a LiDAR sensor limit, not a code one.
- No mesh decimation / hole-filling of *geometry* yet (only colour holes are filled).
- Never compiled in the environment that wrote it (no Mac/Xcode there). Syntax-checked only — the first build may need small fixes.
- Ultra uses 4K video + the densest mesh: slower to build and the phone warms up. Use High for rooms, Ultra for single objects/small spaces.

## Roadmap (in priority order)
1. True UV texture atlas (so close-ups are as sharp as the photos) + exposure normalisation
2. Mesh simplification (quadric) + geometry hole filling before export
3. Scan library (thumbnails, rename, delete)
4. Room-plan measurements (RoomPlan framework, iOS 16+) → floor plan + dimensions
5. Point-cloud mode (sceneDepth) for dense small objects
6. Object-capture mode via `ObjectCaptureSession` (iOS 17, textured models)

## Layout
```
Sources/
  LidarScanApp.swift      app entry
  ContentView.swift       HUD, controls, export UI
  ScannerViewModel.swift  capture state machine + export orchestration
  ARScannerView.swift     ARView wrapper, ARSession delegate (live stats)
  ScanMesh.swift          ARMeshAnchor -> merged world-space mesh, 1->4 refinement
  KeyframeRecorder.swift  sharp, spaced photos + LiDAR depth during the scan
  ColorBaker.swift        depth-tested photo projection -> vertex colour, gap fill
  ScanQuality.swift       Standard / High / Ultra settings
  MeshExporter.swift      GLB / PLY / OBJ / USDZ writers
pc/                       PC reconstruction pipeline (Python) + synthetic self-test
  ScanPreviewView.swift   SceneKit orbit preview (Photo / Surface / Wire)
  ScanStore.swift         Documents/Scans/<timestamp>/
project.yml               XcodeGen spec (generates the .xcodeproj + Info.plist)
.github/workflows/build-ipa.yml
```
