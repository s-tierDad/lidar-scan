# PC pipeline — phone scan → clean textured model

The phone is the sensor (4K photos, ARKit poses, LiDAR depth). Your PC does the heavy lifting.

## Windows setup (once)
1. Install **Python 3.10–3.12** from python.org (tick "Add to PATH").
2. Copy this `pc` folder to your PC.

## Every scan
1. On the iPhone choose **Pro**, scan, tap **Stop**, then **Prepare dataset for PC → Share** (AirDrop / iCloud Drive / USB / Files).
2. Unzip it on your PC.
3. **Drag the unzipped scan folder onto `run_windows.bat`.** First run installs packages (few minutes).
4. Get `<scan>_model\model.glb`, `model.obj` (+`texture.png`), `geometry_only.ply`.

Command line: `python lidarpipe.py run <scan_folder> --out <out_folder> [--tex 8192] [--voxel 0.005] [--tris 400000]`

## First: check the dataset (30 seconds)
    python lidarpipe.py check <scan_folder>
It re-projects LiDAR depth from one photo position into neighbouring ones and measures whether they agree. It also **auto-detects how the 4:3 depth map lines up with a 16:9 4K photo** (whole field of view vs centre crop) and uses the right one. GOOD ≥ 70%, OK ≥ 50%, POOR below that (usually tracking drift or a scan that was too fast).

## What it does
1. **TSDF fusion** of every LiDAR depth map using the known ARKit poses — hundreds of noisy 256×192 depth maps averaged into one smooth surface (confidence-filtered, flying-pixel filtered).
2. Cleans it: removes floating junk by physical size, Taubin smoothing, quadric decimation.
3. **UV-unwraps** (xatlas) and **bakes a real texture atlas** from the full-resolution photos: per-texel best-view selection, occlusion test against the mesh, weighted blend of the 3 best photos, seam gutters.
4. Exports textured GLB + OBJ/MTL/PNG.

## Knobs
| flag | default | meaning |
|---|---|---|
| `--voxel` | 0.01 | fusion resolution in metres. 0.005 = sharper but needs dense, close scanning |
| `--tex` | 4096 | texture size; 8192 for big rooms / hero objects |
| `--tris` | 250000 | mesh size. **UV unwrap time grows with it (~3 min per 150k tris)** |
| `--power` | 2 | higher = sharper texture, more visible seams |
| `--min-island` | 0.08 | drop floating bits smaller than this many m² |
| `--conf-min` | 1 | LiDAR confidence floor (0/1/2) |
| `--depth-mode` | auto | `scale` / `crop` / auto-detect how depth maps onto the photo |

## Even more detail: photogrammetry with known poses
LiDAR depth is only 256×192. For maximum fine detail (small objects, text, foliage) run dense multi-view stereo on the 4K photos using the exact ARKit poses:

    python lidarpipe.py colmap <scan_folder> --out colmap_project
    cd colmap_project && bash run_colmap.sh        # needs COLMAP with CUDA (your GPU)

Result: `dense/mesh.ply`. (This export is generated from the same pose maths the tested pipeline uses, but COLMAP itself was not run in the test environment.)

The dataset is also in nerfstudio format (`transforms.json`), so you can train **Gaussian splats / NeRF** from it: `ns-train splatfacto --data <scan_folder>` for photoreal viewing (not a clean mesh).

## Verify your install
`python selftest.py` — fakes a scan of a known room, reconstructs it, and scores it against the truth (~2 min).

Reference result (synthetic room, 90 photos): geometry error 1.4 mm mean / 3.9 mm p95; where ≥3 photos saw a surface, 99.2% was reconstructed within 3 cm; texture median colour error 4.8/255; novel-view PSNR 22–26 dB.
Honest caveat: synthetic data has perfect poses and no motion blur, real scans will score worse. Areas no photo saw stay empty (no hole-filling yet).
