#!/usr/bin/env python3
"""Render the textured model from NOVEL camera poses and put it next to the ground truth. Prints PSNR."""
import sys
from pathlib import Path

import numpy as np
import open3d as o3d
import trimesh
from PIL import Image

sys.path.insert(0, str(Path(__file__).parent))
from make_synthetic import build_scene, color_fn, look_at_gl, F_GL2CV  # noqa: E402
from eval_synthetic import sample_tex  # noqa: E402


def main(out, save):
    out = Path(out)
    loaded = trimesh.load(out / "model.glb", process=False)
    m = loaded if isinstance(loaded, trimesh.Trimesh) else list(loaded.geometry.values())[0]
    img = np.asarray(m.visual.material.baseColorTexture, dtype=np.float32)[..., :3]
    uv_tri = m.visual.uv[m.faces]                                  # (F,3,2)

    rec = o3d.t.geometry.RaycastingScene()
    rec.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(
        o3d.geometry.TriangleMesh(o3d.utility.Vector3dVector(m.vertices), o3d.utility.Vector3iVector(m.faces))))
    gt = o3d.t.geometry.RaycastingScene()
    gt.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(build_scene()))

    W, H = 640, 480
    fx = fy = 0.78 * W
    K = o3d.core.Tensor(np.array([[fx, 0, W / 2], [0, fy, H / 2], [0, 0, 1.0]]))
    poses = [  # novel viewpoints (random training poses used other seeds / positions)
        (np.array([0.6, 1.5, 0.6]), np.array([3.0, 0.8, 3.0])),
        (np.array([3.6, 1.4, 0.5]), np.array([0.8, 0.7, 2.5])),
        (np.array([2.0, 1.6, 3.3]), np.array([1.2, 0.5, 0.8])),
    ]
    rows, psnrs = [], []
    for pos, tgt in poses:
        T = look_at_gl(pos, tgt)
        ext = o3d.core.Tensor(np.linalg.inv(T @ F_GL2CV))
        rays = rec.create_rays_pinhole(K, ext, W, H)
        ans = rec.cast_rays(rays)
        pid = ans["primitive_ids"].numpy().astype(np.int64)
        hit = pid < 2 ** 31
        buv = ans["primitive_uvs"].numpy()
        b1, b2 = buv[..., 0], buv[..., 1]; b0 = 1 - b1 - b2
        pidc = np.where(hit, pid, 0)
        uv = (b0[..., None] * uv_tri[pidc, 0] + b1[..., None] * uv_tri[pidc, 1] + b2[..., None] * uv_tri[pidc, 2])
        col = sample_tex(img, uv.reshape(-1, 2)).reshape(H, W, 3)
        col[~hit] = 0

        g = gt.cast_rays(rays)
        t = g["t_hit"].numpy(); gh = np.isfinite(t)
        d = rays.numpy()
        P = d[..., :3] + d[..., 3:] * np.where(gh, t, 0)[..., None]
        ref = np.zeros((H, W, 3), np.float32)
        ref[gh] = color_fn(P[gh])
        both = hit & gh
        mse = ((col[both] - ref[both]) ** 2).mean()
        psnrs.append(10 * np.log10(255 ** 2 / mse))
        rows.append(np.concatenate([ref, col], axis=1))
    print("novel-view PSNR (dB):", ", ".join(f"{p:.1f}" for p in psnrs))
    Image.fromarray(np.clip(np.concatenate(rows, axis=0), 0, 255).astype(np.uint8)).save(save)
    print("saved", save, "(left = ground truth, right = reconstructed model)")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
