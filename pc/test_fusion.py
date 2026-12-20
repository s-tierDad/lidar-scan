#!/usr/bin/env python3
"""Off-device test of the phone's fusion core (Sources/Fusion/fusion.c).

Simulates a LiDAR object scan: a box, a cylinder, a ball and a thin plate on a bench, seen by a
256x192 depth camera orbiting at ~0.55 m, with depth noise, smeared depth edges ("flying pixels"),
low confidence at edges and camera-pose jitter. Feeds the frames to the same C code the app runs,
then measures the mesh against the exact shapes.

    python pc/test_fusion.py            # prints accuracy / completeness, exits 1 on regression
    python pc/test_fusion.py --render out.png
"""
import argparse, ctypes, os, subprocess, sys, tempfile
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "Sources", "Fusion", "fusion.c")


def build():
    so = os.path.join(tempfile.gettempdir(), "liblsfusion.so")
    subprocess.check_call(["gcc", "-O3", "-march=native", "-shared", "-fPIC", "-Wall", "-Wextra", "-o", so, SRC, "-lm"])
    return ctypes.CDLL(so)


class LSMesh(ctypes.Structure):
    _fields_ = [("pos", ctypes.POINTER(ctypes.c_float)), ("nrm", ctypes.POINTER(ctypes.c_float)),
                ("rgb", ctypes.POINTER(ctypes.c_uint8)), ("idx", ctypes.POINTER(ctypes.c_uint32)),
                ("nv", ctypes.c_int32), ("nt", ctypes.c_int32),
                ("has_support", ctypes.c_int32), ("support_y", ctypes.c_float)]


# ---------- the scene (exact signed distance functions; bench top is y = 0) ----------
BOX_C, BOX_H = np.array([0.0, 0.05, 0.0]), np.array([0.10, 0.05, 0.075])
CYL_C, CYL_R, CYL_HH = np.array([0.20, 0.09, 0.06]), 0.045, 0.09
SPH_C, SPH_R = np.array([-0.02, 0.145, 0.0]), 0.05
PLT_C, PLT_H = np.array([-0.20, 0.075, -0.05]), np.array([0.004, 0.075, 0.09])     # 8 mm thick plate


def sd_box(p, c, h):
    q = np.abs(p - c) - h
    return np.linalg.norm(np.maximum(q, 0), axis=-1) + np.minimum(q.max(axis=-1), 0)


def sd_cyl(p, c, r, hh):
    q = p - c
    d = np.stack([np.hypot(q[..., 0], q[..., 2]) - r, np.abs(q[..., 1]) - hh], -1)
    return np.minimum(d.max(-1), 0) + np.linalg.norm(np.maximum(d, 0), axis=-1)


def sd_objects(p):
    return np.minimum.reduce([sd_box(p, BOX_C, BOX_H), sd_cyl(p, CYL_C, CYL_R, CYL_HH),
                              np.linalg.norm(p - SPH_C, axis=-1) - SPH_R, sd_box(p, PLT_C, PLT_H)])


def sd_scene(p):
    return np.minimum(sd_objects(p), p[..., 1])


def colour(p):
    """Procedural paint so colour fusion can be checked."""
    s = np.sin(p[..., 0] * 60) * np.sin(p[..., 1] * 60) * np.sin(p[..., 2] * 60)
    base = np.stack([0.55 + 0.35 * np.sin(p[..., 0] * 9), 0.5 + 0.3 * np.sin(p[..., 1] * 14 + 1), 0.5 + 0.35 * np.sin(p[..., 2] * 11 + 2)], -1)
    return np.clip(base * (0.8 + 0.2 * np.sign(s)[..., None]), 0, 1)


def look_at(cam, target):
    f = target - cam; f /= np.linalg.norm(f)
    z = -f
    x = np.cross([0, 1, 0], z); x /= np.linalg.norm(x)
    y = np.cross(z, x)
    m = np.eye(4, dtype=np.float32); m[:3, 0], m[:3, 1], m[:3, 2], m[:3, 3] = x, y, z, cam
    return m


def render(m, dw, dh, fx, fy, cx, cy):
    """Sphere-traced depth (z along the optical axis) + world hit points."""
    j, i = np.mgrid[0:dh, 0:dw]
    d = np.stack([(i + 0.5 - cx) / fx, -(j + 0.5 - cy) / fy, -np.ones_like(i, float)], -1)
    dn = np.linalg.norm(d, axis=-1, keepdims=True)
    dirs = (d / dn) @ m[:3, :3].T
    t = np.full((dh, dw), 0.05)
    for _ in range(56):
        p = m[:3, 3] + dirs * t[..., None]
        t = t + sd_scene(p)
    p = m[:3, 3] + dirs * t[..., None]
    hit = (np.abs(sd_scene(p)) < 2e-3) & (t < 6)
    z = np.where(hit, t / dn[..., 0], 0)
    return z.astype(np.float32), p


def degrade(z, rng, k=1.0):
    """What the phone delivers: interpolated across edges, noisy, low confidence near edges."""
    pad = np.pad(z, 1, mode="edge")
    nb = np.stack([pad[1 + a:pad.shape[0] - 1 + a, 1 + b:pad.shape[1] - 1 + b] for a in (-1, 0, 1) for b in (-1, 0, 1)], 0)
    spread = nb.max(0) - nb.min(0)
    edge = spread > 0.015 + 0.03 * z
    out = np.where(edge, nb.mean(0), z)                              # smeared "flying" depth
    wide = np.pad(edge, 1)
    near_edge = np.stack([wide[1 + a:wide.shape[0] - 1 + a, 1 + b:wide.shape[1] - 1 + b] for a in (-1, 0, 1) for b in (-1, 0, 1)], 0).any(0)
    out = out + rng.normal(0, 1, z.shape) * (0.0015 + 0.002 * z * z) * k  # range-dependent noise
    out = out + rng.normal(0, 0.0012) * k                                # per-frame bias
    conf = np.full(z.shape, 2, np.uint8)
    conf[near_edge] = 1
    conf[edge] = 0
    conf[rng.random(z.shape) < 0.02] = 1
    out[z <= 0] = 0
    return out.astype(np.float32), conf


def surface_samples(rng, n=60000):
    """Points on the objects' visible surfaces (not the bench, not the faces sitting on it)."""
    pts = []
    for c, h in ((BOX_C, BOX_H), (PLT_C, PLT_H)):
        for ax in range(3):
            for sgn in (-1, 1):
                if ax == 1 and sgn < 0: continue
                p = c + (rng.random((n // 12, 3)) * 2 - 1) * h
                p[:, ax] = c[ax] + sgn * h[ax]
                pts.append(p)
    a = rng.random(n // 6) * 2 * np.pi
    pts.append(np.stack([CYL_C[0] + CYL_R * np.cos(a), CYL_C[1] + (rng.random(n // 6) * 2 - 1) * CYL_HH, CYL_C[2] + CYL_R * np.sin(a)], -1))
    r = np.sqrt(rng.random(n // 12)) * CYL_R; a = rng.random(n // 12) * 2 * np.pi
    pts.append(np.stack([CYL_C[0] + r * np.cos(a), np.full(r.shape, CYL_C[1] + CYL_HH), CYL_C[2] + r * np.sin(a)], -1))
    v = rng.normal(size=(n // 6, 3)); v /= np.linalg.norm(v, axis=1, keepdims=True)
    pts.append(SPH_C + SPH_R * v)
    p = np.concatenate(pts)
    eps = 1e-4
    others = np.abs(sd_scene(p)) < eps * 20                      # on the outer surface of the union
    return p[others & (p[:, 1] > 0.012)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--voxel", type=float, default=0.004)
    ap.add_argument("--trunc", type=float, default=3.5)
    ap.add_argument("--frames", type=int, default=240)
    ap.add_argument("--back", type=float, default=0.0, help="voxels a frame may write behind a surface (0 = library default)")
    ap.add_argument("--render", default="")
    ap.add_argument("--ply", default="")
    ap.add_argument("--no-noise", action="store_true")
    ap.add_argument("--noise-scale", type=float, default=1.0, help="multiply depth noise and pose jitter")
    a = ap.parse_args()

    lib = build()
    lib.lsf_create.restype = ctypes.c_void_p
    lib.lsf_create.argtypes = [ctypes.c_float, ctypes.c_float, ctypes.c_float, ctypes.c_int]
    lib.lsf_set_bounds.argtypes = [ctypes.c_void_p] + [ctypes.c_float] * 4
    FP, U8 = ctypes.POINTER(ctypes.c_float), ctypes.POINTER(ctypes.c_uint8)
    lib.lsf_integrate.argtypes = [ctypes.c_void_p, FP, ctypes.c_int, ctypes.c_int, ctypes.c_int, U8, ctypes.c_int,
                                  U8, ctypes.c_int, ctypes.c_int, ctypes.c_int, U8, ctypes.c_int,
                                  ctypes.c_float, ctypes.c_float, ctypes.c_float, ctypes.c_float, FP, ctypes.c_int, ctypes.c_float]
    lib.lsf_extract.argtypes = [ctypes.c_void_p, ctypes.c_float, ctypes.POINTER(LSMesh)]
    lib.lsf_mesh_clean.argtypes = [ctypes.POINTER(LSMesh)] + [ctypes.c_float] * 4 + [ctypes.c_int] + [ctypes.c_float] * 3
    lib.lsf_mesh_free.argtypes = [ctypes.POINTER(LSMesh)]
    lib.lsf_destroy.argtypes = [ctypes.c_void_p]
    lib.lsf_block_count.argtypes = [ctypes.c_void_p]

    rng = np.random.default_rng(7)
    dw, dh, fx, fy, cx, cy = 256, 192, 205.0, 205.0, 128.0, 96.0
    lw, lh = 640, 480
    centre = np.array([0.0, 0.07, 0.0], np.float32)
    f = lib.lsf_create(a.voxel, a.trunc, 0.5, 20000)
    if a.back > 0:
        lib.lsf_set_back_trunc.argtypes = [ctypes.c_void_p, ctypes.c_float]
        lib.lsf_set_back_trunc(f, a.back)
    lib.lsf_set_bounds(f, *[float(x) for x in centre], 0.6)

    import time
    t_int = 0.0
    for k in range(a.frames):
        lap = k / (a.frames / 2)                                    # two laps: level, then high
        ang = lap * 2 * np.pi
        height = 0.22 if lap < 1 else 0.48
        radius = 0.56 if lap < 1 else 0.42
        cam = np.array([radius * np.sin(ang), height, radius * np.cos(ang)])
        m_true = look_at(cam, np.array([0.0, 0.06, 0.0]))
        z, hitp = render(m_true, dw, dh, fx, fy, cx, cy)
        # camera picture (colour by world position), stored as luma + CbCr planes like ARKit's capturedImage
        jj, ii = np.mgrid[0:lh, 0:lw]
        rgb = colour(hitp[(jj * dh // lh), (ii * dw // lw)]) * 255
        Y = 0.299 * rgb[..., 0] + 0.587 * rgb[..., 1] + 0.114 * rgb[..., 2]
        cb = (rgb[..., 2] - Y) / 1.772 + 128; cr = (rgb[..., 0] - Y) / 1.402 + 128
        luma = np.ascontiguousarray(np.clip(Y, 0, 255).astype(np.uint8))
        cbcr = np.ascontiguousarray(np.clip(np.stack([cb[::2, ::2], cr[::2, ::2]], -1), 0, 255).astype(np.uint8))
        if a.no_noise:
            depth, conf, m = z, np.full(z.shape, 2, np.uint8), m_true
        else:
            depth, conf = degrade(z, rng, a.noise_scale)
            m = m_true.copy()                                       # tracking jitter: ~1 mm, ~0.03 deg
            m[:3, 3] += rng.normal(0, 0.001, 3) * a.noise_scale
            w = rng.normal(0, 0.0005, 3) * a.noise_scale
            R = np.eye(3) + np.array([[0, -w[2], w[1]], [w[2], 0, -w[0]], [-w[1], w[0], 0]])
            m[:3, :3] = (R @ m[:3, :3]).astype(np.float32)
        depth = np.ascontiguousarray(depth); conf = np.ascontiguousarray(conf)
        mm = np.ascontiguousarray(m.T.astype(np.float32).ravel())   # column-major
        t0 = time.perf_counter()
        lib.lsf_integrate(f, depth.ctypes.data_as(FP), dw, dh, dw * 4, conf.ctypes.data_as(U8), dw,
                          luma.ctypes.data_as(U8), lw, lh, lw, cbcr.ctypes.data_as(U8), lw,
                          fx, fy, cx, cy, mm.ctypes.data_as(FP), 1, 4.5)
        t_int += time.perf_counter() - t0

    mesh = LSMesh()
    t0 = time.perf_counter()
    lib.lsf_extract(f, 4.0, ctypes.byref(mesh))
    t_ext = time.perf_counter() - t0
    raw_tris = mesh.nt
    lib.lsf_mesh_clean(ctypes.byref(mesh), *[float(x) for x in centre], 0.6, 1, 0.012, 0.03, 4e-4)
    nv, nt = mesh.nv, mesh.nt
    pos = np.ctypeslib.as_array(mesh.pos, (nv * 3,)).reshape(-1, 3).copy()
    nrm = np.ctypeslib.as_array(mesh.nrm, (nv * 3,)).reshape(-1, 3).copy()
    rgb = np.ctypeslib.as_array(mesh.rgb, (nv * 3,)).reshape(-1, 3).copy()
    idx = np.ctypeslib.as_array(mesh.idx, (nt * 3,)).reshape(-1, 3).copy()
    blocks = lib.lsf_block_count(f)
    support = (mesh.has_support, mesh.support_y)
    lib.lsf_mesh_free(ctypes.byref(mesh)); lib.lsf_destroy(f)

    from scipy.spatial import cKDTree
    err = np.abs(sd_objects(pos.astype(float)))                     # distance of each mesh vertex from the true shapes
    gt = surface_samples(rng)
    dist, _ = cKDTree(pos).query(gt)
    # normals must point out of the objects (towards free space)
    step = sd_objects(pos + nrm * 0.003) - sd_objects(pos.astype(float))
    outward = float((step > 0).mean())
    col_err = np.abs(rgb.astype(float) - colour(pos.astype(float)) * 255).mean()

    print(f"voxel {a.voxel * 1000:.1f} mm, {a.frames} frames, {blocks} blocks ({blocks * 8.2 / 1024:.0f} MB)")
    print(f"integrate {t_int / a.frames * 1000:.1f} ms/frame, extract {t_ext * 1000:.0f} ms on this machine")
    print(f"mesh: {nv} vertices, {nt} triangles after clean-up (raw {raw_tris}); bench found={support[0]} at y={support[1] * 1000:.1f} mm")
    print(f"accuracy  (mesh -> true shape): mean {err.mean() * 1000:.2f} mm, 95% {np.percentile(err, 95) * 1000:.2f} mm, max {err.max() * 1000:.1f} mm")
    print(f"completeness (true shape -> mesh): within 3 mm {np.mean(dist < 0.003) * 100:.1f}%, within 6 mm {np.mean(dist < 0.006) * 100:.1f}%")
    print(f"normals pointing outward: {outward * 100:.1f}%   colour error: {col_err:.1f}/255")

    if a.ply:
        with open(a.ply, "wb") as fh:
            fh.write(f"ply\nformat binary_little_endian 1.0\nelement vertex {nv}\nproperty float x\nproperty float y\nproperty float z\nproperty uchar red\nproperty uchar green\nproperty uchar blue\nelement face {nt}\nproperty list uchar int vertex_indices\nend_header\n".encode())
            v = np.zeros(nv, dtype=[("p", "<f4", 3), ("c", "u1", 3)]); v["p"] = pos; v["c"] = rgb; fh.write(v.tobytes())
            fc = np.zeros(nt, dtype=[("n", "u1"), ("i", "<i4", 3)]); fc["n"] = 3; fc["i"] = idx; fh.write(fc.tobytes())
    if a.render:
        render_mesh(pos, nrm, rgb, idx, a.render)

    ok = (not support[0] or abs(support[1]) < 0.004) and outward > 0.97
    if not a.no_noise and a.noise_scale <= 1.0:
        ok = ok and err.mean() < 0.0025 and np.percentile(err, 95) < 0.007 and np.mean(dist < 0.006) > 0.93
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


def render_mesh(pos, nrm, rgb, idx, path):
    """Two shaded views (colour and plain grey) with Open3D's CPU ray caster."""
    import open3d as o3d
    from PIL import Image
    scene = o3d.t.geometry.RaycastingScene()
    scene.add_triangles(o3d.core.Tensor(pos.astype(np.float32)), o3d.core.Tensor(idx.astype(np.uint32)))
    W, H = 640, 480
    tiles = []
    for cam in (np.array([0.38, 0.30, 0.42]), np.array([-0.42, 0.22, 0.30])):
        m = look_at(cam, np.array([0.0, 0.07, 0.0]))
        j, i = np.mgrid[0:H, 0:W]
        d = np.stack([(i + 0.5 - W / 2) / 520.0, -(j + 0.5 - H / 2) / 520.0, -np.ones_like(i, float)], -1)
        d = (d / np.linalg.norm(d, axis=-1, keepdims=True)) @ m[:3, :3].T
        rays = np.concatenate([np.broadcast_to(cam, d.shape), d], -1).astype(np.float32)
        ans = scene.cast_rays(o3d.core.Tensor(rays))
        tid = ans["primitive_ids"].numpy(); hit = np.isfinite(ans["t_hit"].numpy())
        uv = ans["primitive_uvs"].numpy()
        tri = idx[np.where(hit, tid, 0)]
        w0 = 1 - uv[..., 0] - uv[..., 1]
        n = nrm[tri[..., 0]] * w0[..., None] + nrm[tri[..., 1]] * uv[..., :1] + nrm[tri[..., 2]] * uv[..., 1:]
        n /= np.linalg.norm(n, axis=-1, keepdims=True) + 1e-9
        c = rgb[tri[..., 0]] * w0[..., None] + rgb[tri[..., 1]] * uv[..., :1] + rgb[tri[..., 2]] * uv[..., 1:]
        light = np.clip((n * np.array([0.35, 0.8, 0.5])).sum(-1), 0, 1) * 0.75 + 0.25
        grey = np.where(hit[..., None], (light * 215)[..., None].repeat(3, -1), 28)
        col = np.where(hit[..., None], c * (0.55 + 0.45 * light[..., None]), 28)
        tiles += [grey, col]
    sheet = np.concatenate([np.concatenate(tiles[:2], 1), np.concatenate(tiles[2:], 1)], 0)
    Image.fromarray(np.clip(sheet, 0, 255).astype(np.uint8)).save(path)


if __name__ == "__main__":
    sys.exit(main())
