# LiDAR Scan v3 — iPhone 17 Pro Max capture, vision modes, one-tap PC

## Downloads: https://github.com/s-tierDad/lidar-scan/releases/latest
Every release has two files with the version in the name:
- **LiDAR-Scan-iPhone-vX.Y.Z.ipa**: the iPhone app. Drag it into Sideloader with the phone plugged in.
- **LiDAR-Scan-PC-Setup-vX.Y.Z.exe**: the PC app. Double-click to install (no admin needed). It adds the
  **LiDAR Scan Receiver** and **Build Model (drop scan here)** desktop icons.

## How the scanner builds its mesh (v4)
Up to v3 the app showed and saved **ARKit's built-in mesh**. That mesh is made for occlusion and physics: it is coarse and
heavily smoothed, so parts and machinery came out rounded and sagging, as if the surfaces were collapsing.

v4 fuses the **raw LiDAR depth frames** itself (`Sources/Fusion/fusion.c`, called from `FusionEngine.swift`):
- about 10 depth frames a second go into a sparse voxel grid (4 mm for objects, 2 cm for big equipment);
- low-confidence pixels and pixels on depth edges are skipped, so edges aren't smeared together;
- marching cubes turns the grid into the mesh you see painted while scanning and the coloured model at the end;
- the bench or ground the subject stands on and loose fragments are removed automatically.

`python pc/test_fusion.py` runs the same C code on a simulated noisy scan (box, cylinder, ball, 8 mm plate on a bench):
about 0.4 mm average error and 99% of the surface within 6 mm. Real LiDAR is rougher than the simulation, so expect a few
millimetres on a real part. The photo set for RealityScan on the PC is still captured alongside and stays the highest-detail route.

## Thin parts keep both faces (v4.2)
A depth frame used to write up to 14 mm *behind* every surface it saw. On a plate, flange or guard thinner than that, the
front view overwrote the space in front of the back face, so thin parts came out eaten away or bulged. A frame now reaches
only two voxels (8 mm on parts) behind a surface. On the simulated 8 mm plate the error dropped from 1.5 mm to 0.5 mm, and
the whole LiDAR-only model from 0.69 mm to 0.53 mm average.

## Photo detail: the camera sharpens what the LiDAR can't resolve (v4.1)
The LiDAR only measures a real point about every 2 cm at arm's length; everything finer in its depth map is filled in.
The photos see far finer than that. So when a scan is finished (`Sources/Fusion/detail.c`, called from `PhotoDetail.swift`):
- the LiDAR mesh is split finer (about 1 mm between points on a part);
- each photo is matched patch by patch against two neighbouring photos, searching a few millimetres either side of the
  LiDAR surface, which pins the surface down to a fraction of a millimetre **where it has visible texture**;
- the LiDAR keeps the overall position and scale (the slow drift stereo gets from small camera-tracking errors is removed);
- a point only moves if several photo pairs agree; plain paint, bare shiny metal or blurry photos leave the LiDAR surface alone;
- the model is then painted from the full-resolution photos instead of the video frames.

On the result screen, **Shape** shows the bare surface, and the **Photo detail** switch flips between LiDAR-only and
LiDAR + photos so you can see exactly what the camera added.

`python pc/test_detail.py` runs the same C code on a simulated scan with ribs, bosses and grooves 1.2-4 mm high and a LiDAR
that only resolves ~2 cm: error on the relief drops from 0.65 to 0.44 mm, on plain faces and edges from 0.48 to 0.28 mm,
and untextured parts are left untouched. Real surfaces and real tracking are harder than the simulation.

## Measure
Tape measure on the LiDAR. Each point is the median of about 12 frames of depth at the reticle, with outliers dropped.
Chain as many points as you like. Each segment shows its length **± its measured spread**, and the total is shown at the top.
Switch between metric and feet/inches. It's reliable within the LiDAR's ~5 m range. Expect about ±1 cm close up and more further away.

## Vision (live, GPU)
HEAT·MAP, HUNTER, NIGHT, SONAR and LIDAR-X are rendered by one Metal pass over the camera and LiDAR at display rate.
The heat-style modes colour by **distance** (near = hot). The iPhone has no thermal sensor, so they don't show
temperature. NIGHT amplifies the camera and blends in LiDAR relief as light drops. SONAR and LIDAR-X use only the laser,
so they work in total darkness out to about 5 m. The reticle shows range, and the phone pulses faster as obstacles get
closer than 2 m.

**Why v2 changed direction:** the iPhone's LiDAR is only 256×192 points with a range of about 5 m. Meshes built from it
are lumpy, blotchy and full of holes on anything big. That was the problem with v1, and it's the same reason Scaniverse's
meshes look bad. Good models come from **photogrammetry on sharp, full-resolution photos with complete coverage**. v2
makes the phone a precision capture tool and leaves the heavy reconstruction to RealityScan on the PC's RTX 4080.

## The app (2 buttons)
- **Object / Part**: pump parts, tools, anything you can walk around within arm's reach.
- **Big Equipment**: trucks, rig components, machinery outdoors.

While you scan:
1. Aim at the middle of the subject and tap **Set Center** (a pink dot marks it).
2. Walk slowly around it. The app **takes full-resolution stills automatically** when you've moved enough and the phone is
   steady. Blurry shots are measured and thrown away.
3. The **coverage ring** fills in: grey = not shot, yellow = 1 photo, green = enough. It has 3 rings: level pass (middle),
   high pass (inner) and low pass (outer). The guidance line tells you which way to walk next.
4. When it says *Coverage done*, add close-ups of small details, then tap **Done**.

After a scan:
- **Prepare for PC**: packs the photos into a zip. Send it to the PC with AirDrop, iCloud, Google Drive or a cable.
- **Build quick model** (iOS 17+): Apple's on-phone builder. It's a preview only, capped at about 50k triangles, and is
  known to fail on some iPhone 17 Pro units. The photos are still fine for the PC build.

Each scan folder holds `images/*.jpg` (stills with EXIF focal length), `depth/` and `conf/` (LiDAR depth for each photo),
`transforms.json` (ARKit pose and intrinsics for each photo) and `info.json`.

## Send to PC (one tap)
1. On the PC, open **LiDAR Scan Receiver** (installed by the PC setup) and leave the window open. If Windows Firewall asks, allow
   it on **Private networks**.
2. On the phone, open a scan and tap **Send to PC**. It finds the PC by itself. The first time, tap **Scan pairing code on PC**
   and point the phone at the QR picture the receiver opens. You can type the 6-digit PIN instead.
3. The scan lands in `Documents\LiDAR Scans\` and RealityScan starts building it (switch this off in the send screen if you
   don't want that).
The phone and PC must be on the same Wi-Fi. On site, connect the PC to the phone's hotspot. If discovery is blocked, type the
Address the receiver shows.

## On the PC
1. Install **RealityScan** (free under $1M revenue): Epic Games Launcher → Unreal Engine → RealityScan. It needs an NVIDIA GPU.
2. Drag the scan **zip or folder** onto `pc/Build_Model.bat`.
3. RealityScan opens and runs align → mesh → simplify (1.5M tris) → texture → export. You get `<scan>_model/model.obj`
   plus textures, and `project.rsproj`.

No RealityScan? `pc/run_windows.bat` still builds a model from the LiDAR depth plus photos (lower quality).
`transforms.json` also works for Gaussian splats (nerfstudio / Postshot).

## Scanning tips that matter more than any setting
- Light: overcast or full shade. Harsh sun and hard shadows get baked into the texture.
- Shiny or plain-painted metal has no texture for the matcher to lock onto. Put pieces of masking tape or chalk marks on big
  plain panels.
- Keep the subject still, and don't move it between passes.
- Big equipment: one lap at chest height, one lap with the phone over your head, and one crouched lap aimed underneath.
  Overlap is what makes alignment work.

## Building the app (no Mac needed)
GitHub Actions builds an unsigned IPA on a cloud Mac and posts it under **Releases**. Install it with the included
Sideloader (needs Apple Devices from the Microsoft Store) or Sideloadly.
On a **private** repo, Mac minutes count 10× against the free allowance. Builds only run when `Sources/` or `project.yml`
change. If the allowance runs out, either wait for the monthly reset, make the repo public (free unlimited minutes), or add
a spending limit in GitHub billing.

## Layout
```
Sources/   iPhone app (SwiftUI + ARKit + RealityKit)
  HomeView.swift              mode picker + scan list
  CaptureScreen.swift         camera, coverage ring, controls
  PhotoCaptureController.swift auto-shutter, hi-res stills, blur rejection, saving
  CoverageMap.swift           24 directions × 3 heights coverage + guidance
  ScanDetailView.swift        send to PC / quick phone model / delete
  PhotoModelBuilder.swift     Apple PhotogrammetrySession wrapper
  KeyframeRecorder.swift      transforms.json writer (shared)
Legacy/    v1 LiDAR-mesh screens (not compiled; kept for reference)
pc/        Build_Model.bat (RealityScan), lidarpipe.py (LiDAR fusion fallback), tests
```
