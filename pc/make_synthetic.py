#!/usr/bin/env python3
"""Make a fake 'phone scan' of a known room so the pipeline can be tested against ground truth.
Writes the exact dataset format the iPhone app writes (transforms.json, images/, depth/, conf/)
plus gt.ply (the true geometry)."""
import argparse
import json
from pathlib import Path

import numpy as np
import open3d as o3d
from PIL import Image

F_GL2CV = np.diag([1.0, -1.0, -1.0, 1.0])


def color_fn(P):
    """Ground-truth surface colour as a function of 3D position (smooth gradient + 12 cm checker)."""
    base = 0.55 + 0.35 * np.sin(P * np.array([2.1, 3.3, 1.7]) + np.array([0.0, 1.0, 2.0]))
    chk = (np.floor(P[:, 0] / 0.12) + np.floor(P[:, 1] / 0.12) + np.floor(P[:, 2] / 0.12)) % 2
    c = base * (0.70 + 0.30 * chk[:, None])
    return np.clip(c * 255, 0, 255)


def build_scene():
    room = o3d.geometry.TriangleMesh.create_box(4.0, 2.6, 3.5)
    sphere = o3d.geometry.TriangleMesh.create_sphere(0.45, resolution=48)
    sphere.translate((1.2, 0.45, 1.0))
    crate = o3d.geometry.TriangleMesh.create_box(0.7, 0.5, 0.5)
    crate.translate((2.6, 0.0, 2.4))
    table = o3d.geometry.TriangleMesh.create_box(1.0, 0.05, 0.6)
    table.translate((0.5, 0.7, 2.6))
    leg = o3d.geometry.TriangleMesh.create_box(0.06, 0.7, 0.06)
    leg.translate((0.55, 0.0, 2.65))
    gt = room + sphere + crate + table + leg
    return gt


def look_at_gl(pos, target, up=np.array([0, 1.0, 0])):
    f = target - pos
    f = f / np.linalg.norm(f)
    r = np.cross(f, up); r /= np.linalg.norm(r)
    u = np.cross(r, f)
    T = np.eye(4)
    T[:3, 0], T[:3, 1], T[:3, 2], T[:3, 3] = r, u, -f, pos
    return T


def render(scene, T_gl, W, H, fx, fy, cx, cy):
    K = np.array([[fx, 0, cx], [0, fy, cy], [0, 0, 1.0]])
    ext = np.linalg.inv(T_gl @ F_GL2CV)
    rays = scene.create_rays_pinhole(o3d.core.Tensor(K), o3d.core.Tensor(ext), W, H)
    t = scene.cast_rays(rays)["t_hit"].numpy()
    return t, rays.numpy()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--views", type=int, default=90)
    ap.add_argument("--w", type=int, default=800)
    ap.add_argument("--h", type=int, default=600)
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--depth-mode", choices=["scale", "crop"], default="scale",
                    help="how the 256x192 depth maps onto a wider photo: whole-FOV (scale) or centred 4:3 crop")
    a = ap.parse_args()
    rng = np.random.default_rng(a.seed)
    out = Path(a.out)
    for d in ("images", "depth", "conf"):
        (out / d).mkdir(parents=True, exist_ok=True)

    gt = build_scene()
    o3d.io.write_triangle_mesh(str(out / "gt.ply"), gt)
    scene = o3d.t.geometry.RaycastingScene()
    scene.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(gt))

    W, H = a.w, a.h
    fx = fy = 0.78 * W                      # ~64 deg horizontal FOV like an iPhone main camera
    cx, cy = W / 2, H / 2
    dw, dh = 256, 192
    if a.depth_mode == "crop":
        sd = dh / H
        x0 = (W - H * dw / dh) / 2.0
        dfx, dfy, dcx, dcy = fx * sd, fy * sd, (cx - x0) * sd, cy * sd
    else:
        dfx, dfy, dcx, dcy = fx * dw / W, fy * dh / H, cx * dw / W, cy * dh / H

    frames = []
    for i in range(a.views):
        # walk around the room at hand height, looking at random points on the walls / objects
        while True:
            pos = np.array([rng.uniform(0.5, 3.5), rng.uniform(1.1, 1.8), rng.uniform(0.5, 3.0)])
            # keep the camera outside the sphere/crate/table volumes
            if np.linalg.norm(pos - np.array([1.2, 0.45, 1.0])) > 0.9 and not (2.4 < pos[0] < 3.4 and 2.2 < pos[2] < 3.2 and pos[1] < 0.8):
                break
        tgt = np.array([rng.uniform(0.2, 3.8), rng.uniform(0.2, 2.4), rng.uniform(0.2, 3.3)])
        T = look_at_gl(pos, tgt)

        # colour image
        t, rays = render(scene, T, W, H, fx, fy, cx, cy)
        dirs = rays[..., 3:]
        orig = rays[..., :3]
        hit = np.isfinite(t)
        P = orig + dirs * np.where(hit, t, 0)[..., None]
        img = np.zeros((H, W, 3), np.float32)
        img[hit] = color_fn(P[hit])
        # photo-ish: slight per-view exposure change + sensor noise
        img = img * rng.uniform(0.93, 1.07) + rng.normal(0, 2.0, img.shape)
        Image.fromarray(np.clip(img, 0, 255).astype(np.uint8)).save(out / "images" / f"frame_{i + 1:05d}.jpg", quality=92)

        # LiDAR depth at 256x192 with realistic-ish noise
        td, _ = render(scene, T, dw, dh, dfx, dfy, dcx, dcy)
        td = np.where(np.isfinite(td), td, 0).astype(np.float32)
        noise = rng.normal(0, 0.004 + 0.004 * td)
        d = td + noise.astype(np.float32)
        drop = rng.random(d.shape) < 0.03
        d[drop] = 0
        d[(td <= 0) | (td > 5.0)] = 0
        conf = np.full(d.shape, 2, np.uint8)
        conf[rng.random(d.shape) < 0.05] = 0
        d.astype("<f4").tofile(out / "depth" / f"frame_{i + 1:05d}.bin")
        conf.tofile(out / "conf" / f"frame_{i + 1:05d}.bin")

        frames.append({
            "file_path": f"images/frame_{i + 1:05d}.jpg",
            "depth_file_path": f"depth/frame_{i + 1:05d}.bin",
            "conf_file_path": f"conf/frame_{i + 1:05d}.bin",
            "transform_matrix": T.tolist(),
        })

    meta = {"camera_model": "OPENCV", "w": W, "h": H, "fl_x": fx, "fl_y": fy, "cx": cx, "cy": cy,
            "k1": 0, "k2": 0, "p1": 0, "p2": 0, "depth_w": dw, "depth_h": dh,
            "depth_unit": "metres_z", "frames": frames}
    (out / "transforms.json").write_text(json.dumps(meta))
    print("wrote", out, len(frames), "views")


if __name__ == "__main__":
    main()
