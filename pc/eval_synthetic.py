#!/usr/bin/env python3
"""Score a pipeline result against the synthetic ground truth (geometry error + texture colour error)."""
import sys
from pathlib import Path

import numpy as np
import open3d as o3d
import trimesh

sys.path.insert(0, str(Path(__file__).parent))
from make_synthetic import color_fn  # noqa: E402


def dist_to(mesh_legacy, pts):
    sc = o3d.t.geometry.RaycastingScene()
    sc.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(mesh_legacy))
    return sc.compute_distance(o3d.core.Tensor(pts.astype(np.float32))).numpy()


def sample_tex(img, uv):
    h, w = img.shape[:2]
    x = np.clip(uv[:, 0] * w - 0.5, 0, w - 1.001)
    y = np.clip((1 - uv[:, 1]) * h - 0.5, 0, h - 1.001)
    x0, y0 = x.astype(int), y.astype(int)
    fx, fy = (x - x0)[:, None], (y - y0)[:, None]
    return (img[y0, x0] * (1 - fx) * (1 - fy) + img[y0, x0 + 1] * fx * (1 - fy) +
            img[y0 + 1, x0] * (1 - fx) * fy + img[y0 + 1, x0 + 1] * fx * fy)


def main(ds, out):
    ds, out = Path(ds), Path(out)
    gt = o3d.io.read_triangle_mesh(str(ds / "gt.ply"))
    geo = o3d.io.read_triangle_mesh(str(out / "geometry_only.ply"))

    # --- geometry
    acc_pts = np.asarray(geo.sample_points_uniformly(200_000).points)
    comp_pts = np.asarray(gt.sample_points_uniformly(200_000).points)
    d_acc = dist_to(gt, acc_pts)            # recon -> GT   (accuracy)
    d_comp = dist_to(geo, comp_pts)         # GT -> recon   (completeness)
    print("GEOMETRY  (metres)")
    print(f"  accuracy     mean {d_acc.mean() * 1000:.1f} mm   median {np.median(d_acc) * 1000:.1f} mm   p95 {np.percentile(d_acc, 95) * 1000:.1f} mm")
    print(f"  completeness mean {d_comp.mean() * 1000:.1f} mm   p95 {np.percentile(d_comp, 95) * 1000:.1f} mm   within 3cm: {(d_comp < 0.03).mean() * 100:.1f}%")
    print(f"  triangles {len(geo.triangles):,}")

    # --- texture, for each export format
    sc = o3d.t.geometry.RaycastingScene()
    sc.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(gt))
    rng = np.random.default_rng(1)
    for name in ("model.glb", "model.obj"):
        loaded = trimesh.load(out / name, process=False)
        m = loaded if isinstance(loaded, trimesh.Trimesh) else list(loaded.geometry.values())[0]
        pts, fidx = trimesh.sample.sample_surface(m, 150_000, seed=3)
        tri = m.triangles[fidx]
        bary = trimesh.triangles.points_to_barycentric(tri, pts)
        uv = np.einsum("nj,njk->nk", bary, m.visual.uv[m.faces[fidx]])
        img = np.asarray(m.visual.material.baseColorTexture if hasattr(m.visual.material, "baseColorTexture") and m.visual.material.baseColorTexture is not None else m.visual.material.image, dtype=np.float32)[..., :3]
        got = sample_tex(img, uv)
        cp = sc.compute_closest_points(o3d.core.Tensor(pts.astype(np.float32)))["points"].numpy()
        want = color_fn(cp.astype(np.float64))
        err = np.abs(got - want).mean(axis=1)
        print(f"TEXTURE {name:10s} mean abs error {err.mean():.1f}/255   median {np.median(err):.1f}   p90 {np.percentile(err, 90):.1f}   (texture {img.shape[1]}x{img.shape[0]})")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
