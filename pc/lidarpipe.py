#!/usr/bin/env python3
"""
lidarpipe — turn an iPhone "LiDAR Scan" dataset into a clean, textured 3D model on your PC.

  python lidarpipe.py run   <dataset_folder> --out <out_folder>
  python lidarpipe.py colmap <dataset_folder> --out <out_folder>     # export known poses for COLMAP / OpenMVS

Pipeline (run):
  1. Fuse every LiDAR depth map (known ARKit poses) into one TSDF volume -> averages out sensor noise
  2. Extract surface, drop floating junk, light Taubin smoothing, quadric decimation
  3. UV-unwrap (xatlas) and bake a REAL texture atlas from the full-resolution photos
     (per-texel view selection, occlusion test against the mesh, weighted blend, seam gutters)
  4. Export textured OBJ/MTL/PNG and GLB

Dataset layout (written by the phone app):
  transforms.json            nerfstudio-style; transform_matrix = camera->world, OpenGL camera (x right, y up, -z forward)
  images/frame_00001.jpg     full-res photos
  depth/frame_00001.bin      float32 LE, depth_h x depth_w, metres (z-depth), 0 = invalid
  conf/frame_00001.bin       uint8, same size, 0 low / 1 medium / 2 high
"""
import argparse
import json
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

import numpy as np

F_GL2CV = np.diag([1.0, -1.0, -1.0, 1.0])   # OpenGL camera axes -> OpenCV camera axes


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


# --------------------------------------------------------------------------- dataset

@dataclass
class View:
    idx: int
    image_path: Path
    depth_path: Optional[Path]
    conf_path: Optional[Path]
    W: int
    H: int
    fx: float
    fy: float
    cx: float
    cy: float
    cam_to_world_gl: np.ndarray

    @property
    def cam_to_world_cv(self):
        return self.cam_to_world_gl @ F_GL2CV

    @property
    def world_to_cam_cv(self):
        return np.linalg.inv(self.cam_to_world_cv)

    @property
    def position(self):
        return self.cam_to_world_gl[:3, 3]


def load_dataset(root: Path, require_depth=True):
    meta = json.loads((root / "transforms.json").read_text())
    if require_depth and "depth_w" not in meta:
        sys.exit("This dataset has no LiDAR depth maps. Use `lidarpipe.py colmap` for a photo-only reconstruction.")
    dw, dh = int(meta.get("depth_w", 0)), int(meta.get("depth_h", 0))
    views = []
    for i, fr in enumerate(meta["frames"]):
        if require_depth and not fr.get("depth_file_path"):
            continue
        views.append(View(
            idx=i,
            image_path=root / fr["file_path"],
            depth_path=root / fr["depth_file_path"] if fr.get("depth_file_path") else None,
            conf_path=root / fr["conf_file_path"] if fr.get("conf_file_path") else None,
            W=int(fr.get("w", meta["w"])), H=int(fr.get("h", meta["h"])),
            fx=float(fr.get("fl_x", meta["fl_x"])), fy=float(fr.get("fl_y", meta["fl_y"])),
            cx=float(fr.get("cx", meta["cx"])), cy=float(fr.get("cy", meta["cy"])),
            cam_to_world_gl=np.array(fr["transform_matrix"], dtype=np.float64),
        ))
    if not views:
        sys.exit("No usable frames for this operation.")
    return views, dw, dh


def read_depth(v: View, dw, dh):
    return np.fromfile(v.depth_path, dtype="<f4").reshape(dh, dw)


def read_conf(v: View, dw, dh):
    if v.conf_path and v.conf_path.is_file():
        return np.fromfile(v.conf_path, dtype=np.uint8).reshape(dh, dw)
    return np.full((dh, dw), 2, np.uint8)


# --------------------------------------------------------------------------- depth <-> photo registration

def depth_intrinsics(v: View, dw, dh, mode):
    """Pinhole intrinsics of the depth grid.
    mode 'scale': the depth map spans the WHOLE photo (per-axis scale) - what Apple's ARKit samples assume.
    mode 'crop' : the depth map is a centred 4:3 crop of a wider (e.g. 16:9 / 4K) photo, uniform scale."""
    if mode == "crop":
        s = dh / v.H
        x0 = (v.W - v.H * dw / dh) / 2.0
        return v.fx * s, v.fy * s, (v.cx - x0) * s, v.cy * s
    sx, sy = dw / v.W, dh / v.H
    return v.fx * sx, v.fy * sy, v.cx * sx, v.cy * sy


def depth_consistency(views, dw, dh, mode, n_pairs=40, n_pts=4000, seed=0):
    """Re-project depth from one view into a neighbouring view and see whether the two depth maps agree.
    Right registration -> high agreement; wrong one -> low. Returns mean fraction of consistent points."""
    rng = np.random.default_rng(seed)
    cams = np.array([v.position for v in views])
    fwd = np.array([-v.cam_to_world_gl[:3, 2] for v in views])
    fracs = []
    for i in rng.permutation(len(views)):
        if len(fracs) >= n_pairs:
            break
        d = np.linalg.norm(cams - cams[i], axis=1)
        cand = np.where((fwd @ fwd[i] > 0.92) & (d > 0.05) & (d < 0.7))[0]
        cand = cand[cand != i]
        if len(cand) == 0:
            continue
        j = int(rng.choice(cand))
        A, B = views[i], views[int(j)]
        dA = read_depth(A, dw, dh); cA = read_conf(A, dw, dh)
        dB = read_depth(B, dw, dh)
        ys, xs = np.nonzero((dA > 0.3) & (dA < 4.0) & (cA >= 1))
        if len(xs) < 200:
            continue
        sel = rng.choice(len(xs), min(n_pts, len(xs)), replace=False)
        xs, ys = xs[sel], ys[sel]
        fxa, fya, cxa, cya = depth_intrinsics(A, dw, dh, mode)
        fxb, fyb, cxb, cyb = depth_intrinsics(B, dw, dh, mode)
        z = dA[ys, xs].astype(np.float64)
        pc = np.stack([(xs + 0.5 - cxa) / fxa * z, (ys + 0.5 - cya) / fya * z, z, np.ones_like(z)], 1)
        pw = pc @ A.cam_to_world_cv.T
        pb = pw @ B.world_to_cam_cv.T
        zb = pb[:, 2]
        ok = zb > 0.3
        ub = np.floor(fxb * pb[:, 0] / np.where(ok, zb, 1) + cxb).astype(int)
        vb = np.floor(fyb * pb[:, 1] / np.where(ok, zb, 1) + cyb).astype(int)
        ok &= (ub >= 0) & (ub < dw) & (vb >= 0) & (vb < dh)
        if ok.sum() < 100:
            continue
        meas = dB[vb[ok], ub[ok]]
        good = meas > 0.2
        if good.sum() < 100:
            continue
        err = np.abs(zb[ok][good] - meas[good])
        fracs.append(float((err < 0.04 + 0.03 * zb[ok][good]).mean()))
    return float(np.mean(fracs)) if fracs else float("nan"), len(fracs)


def pick_depth_mode(views, dw, dh, verbose=True):
    ratio_img = views[0].W / views[0].H
    ratio_dep = dw / dh
    if abs(ratio_img - ratio_dep) < 0.02:       # same aspect -> both models are identical
        return "scale", {}
    res = {m: depth_consistency(views, dw, dh, m) for m in ("scale", "crop")}
    best = max(res, key=lambda m: (-1 if np.isnan(res[m][0]) else res[m][0]))
    if verbose:
        for m, (sc, n) in res.items():
            log(f"  depth/photo registration '{m}': {sc * 100:.1f}% of depth points agree across views ({n} pairs)")
        log(f"  -> using '{best}'")
    return best, res


# --------------------------------------------------------------------------- step 1-2: geometry

def fuse_tsdf(views, dw, dh, voxel, trunc, conf_min, dmin, dmax, upscale, min_weight=2.0, depth_mode="scale"):
    """Fuse all LiDAR depth maps (known poses) into one signed-distance volume (Open3D VoxelBlockGrid)."""
    import open3d as o3d
    import open3d.core as o3c
    from scipy.ndimage import median_filter

    vbg = o3d.t.geometry.VoxelBlockGrid(
        attr_names=("tsdf", "weight"), attr_dtypes=(o3c.float32, o3c.float32),
        attr_channels=((1), (1)), voxel_size=voxel, block_resolution=16,
        block_count=20000, device=o3c.Device("CPU:0"))
    trunc_mult = max(2.0, trunc / voxel)

    for n, v in enumerate(views):
        d = read_depth(v, dw, dh).astype(np.float32)
        c = read_conf(v, dw, dh)
        d[~np.isfinite(d)] = 0
        d[(c < conf_min) | (d < dmin) | (d > dmax)] = 0
        # remove "flying pixels" at depth edges: depth that disagrees with its 3x3 median
        med = median_filter(d, size=3)
        bad = (d > 0) & (np.abs(d - med) > 0.03 + 0.04 * d)
        d[bad] = 0
        if upscale > 1:
            d = np.repeat(np.repeat(d, upscale, axis=0), upscale, axis=1)
        h, w = d.shape
        fxd, fyd, cxd, cyd = depth_intrinsics(v, dw, dh, depth_mode)
        up = max(upscale, 1)
        K = o3c.Tensor(np.array([[fxd * up, 0, cxd * up], [0, fyd * up, cyd * up], [0, 0, 1.0]]))
        ext = o3c.Tensor(np.ascontiguousarray(v.world_to_cam_cv))
        depth16 = np.clip(d * 1000.0, 0, 65000).astype(np.uint16)[..., None]
        depth = o3d.t.geometry.Image(o3c.Tensor(np.ascontiguousarray(depth16)))
        coords = vbg.compute_unique_block_coordinates(depth, K, ext, 1000.0, float(dmax), 1.0)
        vbg.integrate(coords, depth, K, ext, 1000.0, float(dmax), trunc_mult)
        if (n + 1) % 25 == 0 or n + 1 == len(views):
            log(f"  fused {n + 1}/{len(views)} depth maps")
    tmesh = vbg.extract_triangle_mesh(weight_threshold=min_weight)
    return tmesh.to_legacy()


def clean_mesh(mesh, min_island_area, smooth_iters, target_tris):
    import open3d as o3d
    mesh.remove_degenerate_triangles()
    mesh.remove_duplicated_vertices()
    mesh.remove_duplicated_triangles()
    mesh.remove_non_manifold_edges()

    # Drop floating junk by PHYSICAL size (a sphere or chair is a separate island too, and must survive).
    tri_clusters, cluster_n, cluster_area = mesh.cluster_connected_triangles()
    tri_clusters = np.asarray(tri_clusters)
    cluster_n = np.asarray(cluster_n)
    cluster_area = np.asarray(cluster_area)
    if len(cluster_n):
        keep_cluster = cluster_area >= min_island_area
        if not keep_cluster.any():                      # never delete everything
            keep_cluster[cluster_area.argmax()] = True
        mesh.remove_triangles_by_mask(~keep_cluster[tri_clusters])
        mesh.remove_unreferenced_vertices()
        log(f"  islands: {len(cluster_n)} -> kept {int(keep_cluster.sum())} (>= {min_island_area:g} m2)")

    if smooth_iters > 0:
        mesh = mesh.filter_smooth_taubin(number_of_iterations=smooth_iters)
    if target_tris and len(mesh.triangles) > target_tris:
        mesh = mesh.simplify_quadric_decimation(target_number_of_triangles=target_tris)
        mesh.remove_degenerate_triangles()
        mesh.remove_unreferenced_vertices()
    mesh.compute_vertex_normals()
    mesh.compute_triangle_normals()
    return mesh


# --------------------------------------------------------------------------- step 3: UV + texture

def unwrap(vertices, faces, tex_size, padding=3):
    import xatlas
    atlas = xatlas.Atlas()
    atlas.add_mesh(vertices.astype(np.float32), faces.astype(np.uint32))
    co = xatlas.ChartOptions()
    po = xatlas.PackOptions()
    po.resolution = tex_size
    po.padding = padding
    po.bilinear = True
    atlas.generate(co, po, verbose=False)
    vmapping, indices, uvs = atlas[0]
    return vmapping, indices.astype(np.int64), uvs.astype(np.float64)


def rasterize_uv(tri_px, size, budget=2_000_000):
    """Vectorised triangle rasteriser in texel space. tri_px: (F,3,2) pixel coords.
    Returns pixel (x,y) per covered texel, owning face, barycentrics (n,3)."""
    mn = np.clip(np.floor(tri_px.min(axis=1)).astype(np.int64), 0, size - 1)
    mx = np.clip(np.ceil(tri_px.max(axis=1)).astype(np.int64), 0, size - 1)
    dim = np.maximum(mx - mn + 1, 1).max(axis=1)
    bucket = np.ceil(np.log2(np.maximum(dim, 1))).astype(np.int64)

    xs, ys, fs, bs = [], [], [], []
    for b in np.unique(bucket):
        B = 1 << int(b)
        ids = np.nonzero(bucket == b)[0]
        step = max(1, budget // (B * B))
        ar = np.arange(B)
        for s in range(0, len(ids), step):
            sel = ids[s:s + step]
            t = tri_px[sel]
            gx = mn[sel, 0][:, None, None] + ar[None, None, :]
            gy = mn[sel, 1][:, None, None] + ar[None, :, None]
            px, py = gx + 0.5, gy + 0.5
            ax, ay = t[:, 0, 0][:, None, None], t[:, 0, 1][:, None, None]
            bx, by = t[:, 1, 0][:, None, None], t[:, 1, 1][:, None, None]
            cx, cy = t[:, 2, 0][:, None, None], t[:, 2, 1][:, None, None]
            den = (by - cy) * (ax - cx) + (cx - bx) * (ay - cy)
            ok = np.abs(den) > 1e-12
            dsafe = np.where(ok, den, 1.0)
            l1 = ((by - cy) * (px - cx) + (cx - bx) * (py - cy)) / dsafe
            l2 = ((cy - ay) * (px - cx) + (ax - cx) * (py - cy)) / dsafe
            l3 = 1.0 - l1 - l2
            eps = -1e-6
            inside = ok & (l1 >= eps) & (l2 >= eps) & (l3 >= eps) & (gx < size) & (gy < size)
            k, yy, xx = np.nonzero(inside)
            if len(k) == 0:
                continue
            xs.append(mn[sel, 0][k] + xx)
            ys.append(mn[sel, 1][k] + yy)
            fs.append(sel[k])
            bs.append(np.stack([l1[k, yy, xx], l2[k, yy, xx], l3[k, yy, xx]], axis=1))
    x = np.concatenate(xs); y = np.concatenate(ys)
    f = np.concatenate(fs); bary = np.concatenate(bs)
    pid = y * size + x
    _, first = np.unique(pid, return_index=True)       # one owner per texel
    return x[first], y[first], f[first], bary[first]


def render_depth_maps(mesh_legacy, views, scale_w):
    """Per-view z-depth of the final mesh (for occlusion tests)."""
    import open3d as o3d
    scene = o3d.t.geometry.RaycastingScene()
    scene.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(mesh_legacy))
    maps = []
    for n, v in enumerate(views):
        s = scale_w / v.W
        rw, rh = int(round(v.W * s)), int(round(v.H * s))
        K = np.array([[v.fx * s, 0, v.cx * s], [0, v.fy * s, v.cy * s], [0, 0, 1]], dtype=np.float64)
        rays = scene.create_rays_pinhole(
            intrinsic_matrix=o3d.core.Tensor(K), extrinsic_matrix=o3d.core.Tensor(v.world_to_cam_cv),
            width_px=rw, height_px=rh)
        t = scene.cast_rays(rays)["t_hit"].numpy().astype(np.float32)
        t[~np.isfinite(t)] = 1e9
        maps.append(t)
        if (n + 1) % 50 == 0 or n + 1 == len(views):
            log(f"  occlusion maps {n + 1}/{len(views)}")
    return maps


def project(v: View, P, s=1.0):
    """World points -> pixel coords in the (scaled) image, plus camera-space depth and euclid distance."""
    M = v.world_to_cam_cv
    pc = P @ M[:3, :3].T + M[:3, 3]
    z = pc[:, 2]
    zs = np.where(z > 1e-6, z, 1e-6)
    u = (v.fx * pc[:, 0] / zs + v.cx) * s
    w = (v.fy * pc[:, 1] / zs + v.cy) * s
    return u, w, z, np.linalg.norm(pc, axis=1)


def visibility(v: View, P, N, depth_map, s, tol_abs=0.02, tol_rel=0.02):
    """Returns (visible mask, cos, dist, u, v) for world points P with normals N."""
    u, w, z, dist = project(v, P)           # full-res pixel coords
    rh, rw = depth_map.shape
    ui = np.floor(u * s).astype(np.int64)
    wi = np.floor(w * s).astype(np.int64)
    inb = (z > 0.1) & (ui >= 0) & (ui < rw) & (wi >= 0) & (wi < rh)
    ui = np.clip(ui, 0, rw - 1); wi = np.clip(wi, 0, rh - 1)
    hit = depth_map[wi, ui]
    cam = v.position
    to_cam = cam[None, :] - P
    d = np.maximum(np.linalg.norm(to_cam, axis=1), 1e-9)
    cos = (to_cam * N).sum(1) / d
    # Open3D's pinhole rays have unit z, so t_hit is camera-space z-depth: compare against z, not euclid distance.
    vis = inb & (cos > 0.15) & (z <= hit + tol_abs + tol_rel * z)
    return vis, cos, dist, u, w


def edge_weight(v: View, u, w):
    m = np.minimum(np.minimum(u, v.W - 1 - u), np.minimum(w, v.H - 1 - w))
    return np.clip(m / (0.08 * min(v.W, v.H)), 0.0, 1.0)


def bake_texture(mesh_legacy, vertices, faces, uvs, views, tex_size, topk, occ_width, power):
    from PIL import Image
    from scipy.ndimage import distance_transform_edt

    V = vertices
    Fc = faces
    tri_v = V[Fc]                                   # (F,3,3)
    face_n = np.cross(tri_v[:, 1] - tri_v[:, 0], tri_v[:, 2] - tri_v[:, 0])
    ln = np.linalg.norm(face_n, axis=1, keepdims=True)
    face_n = face_n / np.maximum(ln, 1e-12)
    centroid = tri_v.mean(axis=1)

    log("  rasterising UV charts…")
    tri_px = np.stack([uvs[Fc][:, :, 0] * tex_size, (1.0 - uvs[Fc][:, :, 1]) * tex_size], axis=2)
    tx, ty, tface, bary = rasterize_uv(tri_px, tex_size)
    T = len(tx)
    log(f"  {T:,} texels cover the model ({T / (tex_size ** 2) * 100:.0f}% of atlas)")
    texP = np.einsum("tj,tjk->tk", bary, tri_v[tface])
    texN = face_n[tface]

    log("  rendering occlusion maps…")
    occ = render_depth_maps(mesh_legacy, views, occ_width)
    s_occ = occ_width / views[0].W

    log("  choosing best photos per triangle…")
    nF = len(Fc)
    best_s = np.full((nF, topk), -1.0, np.float32)
    best_v = np.full((nF, topk), -1, np.int32)
    rows = np.arange(nF)
    for vi, v in enumerate(views):
        s_ = occ_width / v.W
        vis, cos, dist, u, w = visibility(v, centroid, face_n, occ[vi], s_)
        sc = np.where(vis, (cos ** 2) / np.maximum(dist, 0.2) ** 2 * edge_weight(v, u, w), 0).astype(np.float32)
        mi = best_s.argmin(axis=1)
        mv = best_s[rows, mi]
        better = sc > mv
        best_s[rows[better], mi[better]] = sc[better]
        best_v[rows[better], mi[better]] = vi

    covered = (best_v >= 0).any(axis=1).mean()
    log(f"  {covered * 100:.1f}% of triangles seen by at least one photo")

    # per-texel samples: (texel, k) grouped by view so every JPEG is decoded once
    tv = best_v[tface]                              # (T,K)
    tw = best_s[tface]                              # (T,K) face-level scores
    flat_v = tv.ravel()
    ok = flat_v >= 0
    flat_t = np.repeat(np.arange(T), topk)[ok]
    flat_k = np.tile(np.arange(topk), T)[ok]
    flat_v = flat_v[ok]
    order = np.argsort(flat_v, kind="stable")
    flat_t, flat_k, flat_v = flat_t[order], flat_k[order], flat_v[order]
    uniq, starts = np.unique(flat_v, return_index=True)
    ends = np.append(starts[1:], len(flat_v))

    acc = np.zeros((T, 3), np.float32)
    wsum = np.zeros(T, np.float32)
    log(f"  projecting photos onto texture ({len(uniq)} photos)…")
    for n, (vi, a, b) in enumerate(zip(uniq, starts, ends)):
        v = views[int(vi)]
        t_idx = flat_t[a:b]
        k_idx = flat_k[a:b]
        P = texP[t_idx]; N = texN[t_idx]
        vis, cos, dist, u, w = visibility(v, P, N, occ[int(vi)], s_occ)
        if not vis.any():
            continue
        wt = (tw[t_idx, k_idx].astype(np.float64) ** power) * edge_weight(v, u, w)
        wt = np.where(vis, wt, 0.0)
        use = wt > 0
        if not use.any():
            continue
        img = np.asarray(Image.open(v.image_path).convert("RGB"), dtype=np.float32)
        ih, iw = img.shape[:2]
        sxi, syi = iw / v.W, ih / v.H
        uu = np.clip(u[use] * sxi - 0.5, 0, iw - 1.001)
        ww = np.clip(w[use] * syi - 0.5, 0, ih - 1.001)
        x0 = uu.astype(np.int64); y0 = ww.astype(np.int64)
        fx_ = (uu - x0)[:, None]; fy_ = (ww - y0)[:, None]
        c = (img[y0, x0] * (1 - fx_) * (1 - fy_) + img[y0, x0 + 1] * fx_ * (1 - fy_) +
             img[y0 + 1, x0] * (1 - fx_) * fy_ + img[y0 + 1, x0 + 1] * fx_ * fy_)
        ti = t_idx[use]
        acc[ti] += c * wt[use][:, None].astype(np.float32)
        wsum[ti] += wt[use].astype(np.float32)
        if (n + 1) % 25 == 0 or n + 1 == len(uniq):
            log(f"    photo {n + 1}/{len(uniq)}")

    colored = wsum > 0
    tex = np.zeros((tex_size, tex_size, 3), np.float32)
    mask = np.zeros((tex_size, tex_size), bool)
    tex[ty[colored], tx[colored]] = acc[colored] / wsum[colored][:, None]
    mask[ty[colored], tx[colored]] = True
    log(f"  {colored.mean() * 100:.1f}% of texels received photo colour")

    log("  filling seam gutters + unseen texels…")
    dist_img, (iy, ix) = distance_transform_edt(~mask, return_indices=True)
    fill = (~mask) & (dist_img <= 12)
    tex[fill] = tex[iy[fill], ix[fill]]
    # anything farther than the gutter and never seen: neutral grey
    rest = (~mask) & (~fill)
    tex[rest] = 128
    return Image.fromarray(np.clip(tex, 0, 255).astype(np.uint8), "RGB"), colored.mean()


# --------------------------------------------------------------------------- export

def export_textured(vertices, faces, uvs, image, out: Path):
    import trimesh
    from trimesh.visual import TextureVisuals
    m = trimesh.Trimesh(vertices=vertices, faces=faces, process=False,
                        visual=TextureVisuals(uv=uvs, image=image))
    out.mkdir(parents=True, exist_ok=True)
    m.export(out / "model.obj")
    m.export(out / "model.glb")
    image.save(out / "texture.png")
    return m


# --------------------------------------------------------------------------- colmap export

def export_colmap(views, out: Path, dataset: Path):
    """Write cameras/images in COLMAP text format with KNOWN poses so you can run
    point_triangulator -> patch_match_stereo -> stereo_fusion -> poisson_mesher (dense photogrammetry)."""
    from scipy.spatial.transform import Rotation
    sp = out / "sparse" / "0"
    sp.mkdir(parents=True, exist_ok=True)
    v0 = views[0]
    (sp / "cameras.txt").write_text(
        "# CAMERA_ID MODEL WIDTH HEIGHT PARAMS[]\n"
        f"1 PINHOLE {v0.W} {v0.H} {v0.fx} {v0.fy} {v0.cx} {v0.cy}\n")
    lines = ["# IMAGE_ID QW QX QY QZ TX TY TZ CAMERA_ID NAME\n"]
    for i, v in enumerate(views, start=1):
        M = v.world_to_cam_cv
        q = Rotation.from_matrix(M[:3, :3]).as_quat()      # x y z w
        t = M[:3, 3]
        lines.append(f"{i} {q[3]} {q[0]} {q[1]} {q[2]} {t[0]} {t[1]} {t[2]} 1 {v.image_path.name}\n\n")
    (sp / "images.txt").write_text("".join(lines))
    (sp / "points3D.txt").write_text("")
    (out / "images").mkdir(exist_ok=True)
    cmds = f"""# COLMAP with ARKit poses (run from this folder). Needs COLMAP with CUDA for patch_match_stereo.
IMG="{(dataset / 'images').resolve()}"
colmap feature_extractor --database_path db.db --image_path "$IMG" --ImageReader.camera_model PINHOLE --ImageReader.single_camera 1
colmap sequential_matcher --database_path db.db   # or exhaustive_matcher for < 300 photos
colmap point_triangulator --database_path db.db --image_path "$IMG" --input_path sparse/0 --output_path sparse/tri
colmap image_undistorter --image_path "$IMG" --input_path sparse/tri --output_path dense --max_image_size 2400
colmap patch_match_stereo --workspace_path dense
colmap stereo_fusion --workspace_path dense --output_path dense/fused.ply
colmap poisson_mesher --input_path dense/fused.ply --output_path dense/mesh.ply
"""
    (out / "run_colmap.sh").write_text(cmds)
    log(f"COLMAP project written to {out} (see run_colmap.sh)")


# --------------------------------------------------------------------------- main

def cmd_run(a):
    import open3d as o3d
    root = Path(a.dataset)
    out = Path(a.out)
    photos, dw, dh = load_dataset(root, require_depth=False)
    depth_views = [view for view in photos if view.depth_path is not None]
    if not depth_views or min(dw, dh) <= 0:
        sys.exit("No usable LiDAR depth. Use the colmap command to export the photos and camera poses.")
    def limited(views):
        if a.max_views <= 0 or len(views) <= a.max_views:
            return views
        keep = np.linspace(0, len(views) - 1, a.max_views).round().astype(int)
        return [views[i] for i in keep]
    views = limited(depth_views)
    photos = limited(photos)
    log(f"{len(photos)} photos for texturing, {len(views)} depth maps for geometry ({dw}x{dh})")

    t0 = time.time()
    log("0/4 checking depth/photo registration…")
    if a.depth_mode == "auto":
        mode, _ = pick_depth_mode(views, dw, dh)
    else:
        mode = a.depth_mode
    sc, n = depth_consistency(views, dw, dh, mode)
    log(f"  depth maps agree across views: {sc * 100:.0f}% ({n} pairs)" + ("  <-- LOW: poses/depth look inconsistent (tracking drift or bad registration)" if sc < 0.5 else ""))
    log("1/4 fusing LiDAR depth into TSDF…")
    mesh = fuse_tsdf(views, dw, dh, a.voxel, a.trunc or a.voxel * 4, a.conf_min, a.dmin, a.dmax, a.depth_upscale, depth_mode=mode)
    log(f"  raw surface: {len(mesh.triangles):,} triangles")

    log("2/4 cleaning mesh…")
    mesh = clean_mesh(mesh, a.min_island, a.smooth, a.tris)
    V = np.asarray(mesh.vertices); Fc = np.asarray(mesh.triangles)
    log(f"  final geometry: {len(Fc):,} triangles")
    out.mkdir(parents=True, exist_ok=True)
    o3d.io.write_triangle_mesh(str(out / "geometry_only.ply"), mesh)

    log("3/4 UV unwrapping…")
    vmap, idx, uvs = unwrap(V, Fc, a.tex)
    V2 = V[vmap]; F2 = idx.reshape(-1, 3)
    mesh2 = o3d.geometry.TriangleMesh(o3d.utility.Vector3dVector(V2), o3d.utility.Vector3iVector(F2))
    log(f"  atlas: {len(V2):,} vertices")

    log("4/4 baking texture from photos…")
    img, frac = bake_texture(mesh2, V2, F2, uvs, photos, a.tex, a.topk, a.occ_width, a.power)

    log("exporting…")
    export_textured(V2, F2, uvs, img, out)
    log(f"done in {time.time() - t0:.0f}s -> {out}/model.glb , model.obj , texture.png")


def cmd_check(a):
    views, dw, dh = load_dataset(Path(a.dataset))
    log(f"{len(views)} photos, depth {dw}x{dh}, image {views[0].W}x{views[0].H}")
    mode, res = pick_depth_mode(views, dw, dh)
    sc, n = depth_consistency(views, dw, dh, mode)
    verdict = "GOOD" if sc >= 0.7 else ("OK" if sc >= 0.5 else "POOR")
    log(f"mode '{mode}': {sc * 100:.0f}% of depth points agree between neighbouring views -> {verdict}")


def cmd_colmap(a):
    views, _, _ = load_dataset(Path(a.dataset), require_depth=False)
    export_colmap(views, Path(a.out), Path(a.dataset))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    r = sub.add_parser("run", help="build a textured model")
    r.add_argument("dataset"); r.add_argument("--out", required=True)
    r.add_argument("--voxel", type=float, default=0.01, help="TSDF voxel size, metres (0.01 = 1 cm)")
    r.add_argument("--trunc", type=float, default=0.0, help="TSDF truncation (default 4x voxel)")
    r.add_argument("--conf-min", type=int, default=1, help="min LiDAR confidence 0/1/2")
    r.add_argument("--dmin", type=float, default=0.2); r.add_argument("--dmax", type=float, default=5.0)
    r.add_argument("--depth-upscale", type=int, default=2)
    r.add_argument("--depth-mode", choices=["auto", "scale", "crop"], default="auto", help="how the 256x192 depth map maps onto the photo (auto detects)")
    r.add_argument("--min-island", type=float, default=0.08, help="drop floating islands smaller than this many m2 of surface")
    r.add_argument("--smooth", type=int, default=5, help="Taubin smoothing iterations (0 = off)")
    r.add_argument("--tris", type=int, default=250_000, help="decimate to about this many triangles (UV unwrap time grows with this: ~3 min per 150k)")
    r.add_argument("--tex", type=int, default=4096, help="texture atlas size (4096 / 8192)")
    r.add_argument("--topk", type=int, default=3, help="photos blended per texel")
    r.add_argument("--power", type=float, default=2.0, help="view-weight exponent (higher = sharper, more seams)")
    r.add_argument("--occ-width", type=int, default=640, help="occlusion map width")
    r.add_argument("--max-views", type=int, default=0)
    r.set_defaults(fn=cmd_run)

    k = sub.add_parser("check", help="30-second sanity check of a dataset (depth/photo registration + pose consistency)")
    k.add_argument("dataset"); k.set_defaults(fn=cmd_check)

    c = sub.add_parser("colmap", help="export known poses for COLMAP dense photogrammetry")
    c.add_argument("dataset"); c.add_argument("--out", required=True)
    c.set_defaults(fn=cmd_colmap)

    a = ap.parse_args(argv)
    a.fn(a)


if __name__ == "__main__":
    main()
