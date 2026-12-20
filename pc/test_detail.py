#!/usr/bin/env python3
"""Off-device test of the photo-detail step (Sources/Fusion/detail.c): does matching the sharp photos around the
LiDAR surface recover relief the LiDAR cannot see, without making anything else worse?

Scene: the box / cylinder / ball / plate from test_fusion.py, plus ribs, bosses, grooves and slots 1.2-4 mm high.
LiDAR: 256x192 depth frames that only resolve ~2 cm (finer relief is blurred away, as on the phone), with noise,
smeared edges and camera-pose error. Photos: textured, noisy, JPEG-compressed, with their own pose error.
The ball is plain paint (nothing to match on) and the plate is weakly textured: there the step must leave the
LiDAR surface alone.

    python pc/test_detail.py                    # prints before / after error, exits 1 on regression
    python pc/test_detail.py --render out.png   # LiDAR only | + photo detail | true shape
"""
import argparse, ctypes, io, os, subprocess, sys, tempfile, time
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from test_fusion import LSMesh, look_at, degrade          # noqa: E402

FP, U8, IP = ctypes.POINTER(ctypes.c_float), ctypes.POINTER(ctypes.c_uint8), ctypes.POINTER(ctypes.c_int)
fp = lambda a: a.ctypes.data_as(FP)
u8 = lambda a: a.ctypes.data_as(U8)


def build(sanitize=False):
    tmp = tempfile.gettempdir()
    core, sim = os.path.join(tmp, "liblsdetail%s.so" % ("_asan" if sanitize else "")), os.path.join(tmp, "liblssim.so")
    src = [os.path.join(HERE, "..", "Sources", "Fusion", f) for f in ("fusion.c", "detail.c")]
    flags = ["-O1", "-g", "-fsanitize=address,undefined", "-fno-omit-frame-pointer"] if sanitize else ["-O3", "-march=native"]
    subprocess.check_call(["gcc", *flags, "-shared", "-fPIC", "-Wall", "-Wextra", "-std=c11", "-o", core, *src, "-lm"])
    subprocess.check_call(["gcc", "-O3", "-march=native", "-ffast-math", "-shared", "-fPIC", "-o", sim, os.path.join(HERE, "sim_scene.c"), "-lm"])
    L, S = ctypes.CDLL(core), ctypes.CDLL(sim)
    c_f, c_i, vp, MP = ctypes.c_float, ctypes.c_int, ctypes.c_void_p, ctypes.POINTER(LSMesh)
    L.lsf_create.restype = vp; L.lsf_create.argtypes = [c_f, c_f, c_f, c_i]
    L.lsf_set_bounds.argtypes = [vp] + [c_f] * 4
    L.lsf_integrate.argtypes = [vp, FP, c_i, c_i, c_i, U8, c_i, U8, c_i, c_i, c_i, U8, c_i, c_f, c_f, c_f, c_f, FP, c_i, c_f]
    L.lsf_extract.argtypes = [vp, c_f, MP]
    L.lsf_mesh_clean.argtypes = [MP] + [c_f] * 4 + [c_i] + [c_f] * 3
    L.lsf_mesh_free.argtypes = [MP]; L.lsf_destroy.argtypes = [vp]
    L.lsf_mesh_subdivide.argtypes = [MP, c_i, c_i]
    L.lsf_mesh_depth.argtypes = [MP, c_i, c_i, c_f, c_f, c_f, c_f, FP, FP]
    L.lsf_depth_median.restype = c_f; L.lsf_depth_median.argtypes = [FP, c_i]
    L.lsf_pick_neighbours.argtypes = [FP, c_i, c_i, c_f, c_f, c_f, IP, IP]
    L.lsf_stereo_detail.argtypes = [U8, c_i, c_i, c_i, c_f, c_f, c_f, c_f, FP, FP, c_i, c_i,
                                    U8, c_i, FP, FP, U8, c_i, FP, FP, c_f, c_f, FP, U8]
    L.lsf_refine_create.restype = vp; L.lsf_refine_create.argtypes = [c_i]
    L.lsf_refine_destroy.argtypes = [vp]
    L.lsf_refine_add.argtypes = [vp, MP, FP, FP, U8, c_i, c_i, c_f, c_f, c_f, c_f, FP]
    L.lsf_refine_apply.argtypes = [vp, MP, c_i, c_f, c_f, c_i]
    S.sim_sdf_many.argtypes = [FP, c_i, c_i, c_i, FP]
    S.sim_part_many.argtypes = [FP, c_i, U8]
    S.sim_render.argtypes = [FP, c_i, c_i, c_f, c_f, c_f, c_f, c_i, c_f, FP, U8]
    S.sim_lidar_blur.argtypes = [FP, c_i, c_i, c_f, c_f, FP]
    return L, S


def sdf(S, p, relief=1, bench=0):
    p = np.ascontiguousarray(p, np.float32); out = np.empty(len(p), np.float32)
    S.sim_sdf_many(fp(p), len(p), relief, bench, fp(out))
    return out


def colmajor(m):
    return np.ascontiguousarray(m.T.astype(np.float32).ravel())


def jitter(m, rng, k):
    """Camera-tracking error: ~1 mm and ~0.03 degrees per pose."""
    m = m.copy()
    m[:3, 3] += rng.normal(0, 0.001, 3) * k
    w = rng.normal(0, 0.0005, 3) * k
    R = np.eye(3) + np.array([[0, -w[2], w[1]], [w[2], 0, -w[0]], [-w[1], w[0], 0]])
    m[:3, :3] = (R @ m[:3, :3]).astype(np.float32)
    return m


def orbit(k, n):
    lap = k / (n / 2)                                               # two laps: level, then high
    ang = lap * 2 * np.pi
    height, radius = (0.22, 0.56) if lap < 1 else (0.48, 0.42)
    return look_at(np.array([radius * np.sin(ang), height, radius * np.cos(ang)]), np.array([0.0, 0.06, 0.0]))


def mesh_arrays(mesh):
    nv, nt = mesh.nv, mesh.nt
    return (np.ctypeslib.as_array(mesh.pos, (nv * 3,)).reshape(-1, 3).copy(),
            np.ctypeslib.as_array(mesh.nrm, (nv * 3,)).reshape(-1, 3).copy(),
            np.ctypeslib.as_array(mesh.idx, (nt * 3,)).reshape(-1, 3).copy())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--frames", type=int, default=240, help="LiDAR depth frames")
    ap.add_argument("--photos", type=int, default=96, help="photos over the two laps")
    ap.add_argument("--img-w", type=int, default=1008, help="photo width used for matching (the phone uses 2016)")
    ap.add_argument("--noise-scale", type=float, default=1.0, help="multiply depth noise and all pose error")
    ap.add_argument("--texture", type=float, default=1.0, help="0 = every surface is plain paint")
    ap.add_argument("--lidar-blur", type=float, default=3.5, help="sigma in depth pixels (1 px = 2.7 mm at 0.56 m)")
    ap.add_argument("--window", type=float, default=0.10, help="patch size (m) over which stereo's slow drift is removed")
    ap.add_argument("--passes", type=int, default=2)
    ap.add_argument("--every", type=int, default=1, help="use every n-th photo as a reference")
    ap.add_argument("--smooth", type=int, default=3)
    ap.add_argument("--spread", type=float, default=0.0012)
    ap.add_argument("--cache", default="", help="folder to keep rendered photos between runs")
    ap.add_argument("--back", type=float, default=0.0, help="voxels a frame may write behind a surface (0 = library default)")
    ap.add_argument("--render", default="")
    ap.add_argument("--sanitize", action="store_true")
    a = ap.parse_args()

    L, S = build(a.sanitize)
    rng = np.random.default_rng(11)
    dw, dh, dfx = 256, 192, 205.0
    centre = np.array([0.0, 0.07, 0.0], np.float32)

    # ---- 1. LiDAR scan -> fused mesh (exactly what v4.0 ships) ----
    f = L.lsf_create(0.004, 3.5, 0.5, 20000)
    if a.back > 0:
        L.lsf_set_back_trunc.argtypes = [ctypes.c_void_p, ctypes.c_float]
        L.lsf_set_back_trunc(f, a.back)
    L.lsf_set_bounds(f, *[float(x) for x in centre], 0.6)
    z = np.empty((dh, dw), np.float32); zb = np.empty_like(z)
    for k in range(a.frames):
        m_true = orbit(k, a.frames)
        S.sim_render(fp(colmajor(m_true)), dw, dh, dfx, dfx, dw / 2, dh / 2, 1, 0.0, fp(z), None)
        S.sim_lidar_blur(fp(z), dw, dh, a.lidar_blur, 0.02, fp(zb))
        depth, conf = degrade(zb, rng, a.noise_scale)
        depth = np.ascontiguousarray(depth); conf = np.ascontiguousarray(conf)
        L.lsf_integrate(f, fp(depth), dw, dh, dw * 4, u8(conf), dw, None, 0, 0, 0, None, 0,
                        dfx, dfx, dw / 2, dh / 2, fp(colmajor(jitter(m_true, rng, a.noise_scale))), 1, 4.5)
    mesh = LSMesh()
    L.lsf_extract(f, 4.0, ctypes.byref(mesh))
    L.lsf_mesh_clean(ctypes.byref(mesh), *[float(x) for x in centre], 0.6, 1, 0.012, 0.03, 4e-4)
    L.lsf_destroy(f)
    base_tris = mesh.nt
    levels = L.lsf_mesh_subdivide(ctypes.byref(mesh), 2, 3_000_000)
    before, nrm0, idx = mesh_arrays(mesh)

    # ---- 2. photos ----
    w = a.img_w; h = w * 3 // 4; pfx = dfx * w / dw
    K = np.array([pfx, pfx, w / 2, h / 2], np.float32)
    photos, poses = [], []
    from PIL import Image
    zph = np.empty((h, w), np.float32)
    t0 = time.perf_counter()
    cache = os.path.join(a.cache, f"photos_{a.photos}_{w}_{a.texture}_{a.noise_scale}.npz") if a.cache else ""
    if cache and os.path.exists(cache):
        c = np.load(cache); photos = [np.ascontiguousarray(x) for x in c["photos"]]; poses = [np.ascontiguousarray(x) for x in c["poses"]]
    else:
        for k in range(a.photos):
            m_true = orbit(k, a.photos)
            g = np.empty((h, w), np.uint8)
            S.sim_render(fp(colmajor(m_true)), w, h, pfx, pfx, w / 2, h / 2, 1, a.texture, fp(zph), u8(g))
            g = np.clip(g + rng.normal(0, 1.5, g.shape), 0, 255).astype(np.uint8)          # sensor noise
            buf = io.BytesIO(); Image.fromarray(g).save(buf, "JPEG", quality=88)             # the app stores JPEGs
            photos.append(np.ascontiguousarray(np.array(Image.open(io.BytesIO(buf.getvalue())))))
            poses.append(colmajor(jitter(m_true, rng, a.noise_scale)))
        if cache:
            os.makedirs(a.cache, exist_ok=True); np.savez(cache, photos=np.stack(photos), poses=np.stack(poses))
    t_render = time.perf_counter() - t0
    P = np.ascontiguousarray(np.stack(poses))

    # ---- 3. photo detail ----
    ow, oh = w // 2, h // 2
    gfx, gcx, gcy = pfx * ow / w, ow / 2, oh / 2
    d0 = np.empty((oh, ow), np.float32); det = np.empty((oh, ow), np.float32); cf = np.empty((oh, ow), np.uint8)
    n1, n2 = ctypes.c_int(-1), ctypes.c_int(-1)
    max_shift = 0.006
    t0 = time.perf_counter(); used = 0; matched = 0; moved = 0
    for _ in range(a.passes):
        R = L.lsf_refine_create(mesh.nv)
        used = 0; matched = 0
        for r in range(0, a.photos, a.every):
            L.lsf_mesh_depth(ctypes.byref(mesh), ow, oh, gfx, gfx, gcx, gcy, fp(P[r]), fp(d0))
            zm = L.lsf_depth_median(fp(d0), ow * oh)                # the app does exactly this: aim point = what the photo looks at
            if zm < 0.1: continue
            aim = P[r][12:15] - P[r][8:11] * zm
            L.lsf_pick_neighbours(fp(P), a.photos, r, float(aim[0]), float(aim[1]), float(aim[2]), ctypes.byref(n1), ctypes.byref(n2))
            if n1.value < 0: continue
            i1, i2 = n1.value, n2.value
            n = L.lsf_stereo_detail(u8(photos[r]), w, h, w, pfx, pfx, w / 2, h / 2, fp(P[r]), fp(d0), ow, oh,
                                    u8(photos[i1]), w, fp(K), fp(P[i1]),
                                    u8(photos[i2]) if i2 >= 0 else None, w, fp(K) if i2 >= 0 else None, fp(P[i2]) if i2 >= 0 else None,
                                    max_shift, a.window, fp(det), u8(cf))
            if n > 0:
                L.lsf_refine_add(R, ctypes.byref(mesh), fp(d0), fp(det), u8(cf), ow, oh, gfx, gfx, gcx, gcy, fp(P[r]))
                used += 1; matched += n
        moved = L.lsf_refine_apply(R, ctypes.byref(mesh), 2, a.spread, max_shift, a.smooth)
        L.lsf_refine_destroy(R)
    t_detail = time.perf_counter() - t0
    after, nrm1, _ = mesh_arrays(mesh)
    L.lsf_mesh_free(ctypes.byref(mesh))

    # ---- 4. score against the exact shapes ----
    part = np.empty(len(before), np.uint8); pb = np.ascontiguousarray(before, np.float32)
    S.sim_part_many(fp(pb), len(pb), u8(part))
    near_relief = np.zeros(len(before), bool)                      # within ~3 mm of a rib / boss / groove
    for off in ([0, 0, 0], [3e-3, 0, 0], [-3e-3, 0, 0], [0, 3e-3, 0], [0, -3e-3, 0], [0, 0, 3e-3], [0, 0, -3e-3]):
        q = before + np.array(off, np.float32)
        near_relief |= np.abs(sdf(S, q, 1) - sdf(S, q, 0)) > 2.5e-4
    e0, e1 = np.abs(sdf(S, before)), np.abs(sdf(S, after))
    shift = np.linalg.norm(after - before, axis=1)
    step = sdf(S, after + nrm1 * 0.002) - sdf(S, after)
    outward = float((step > 0).mean())

    def row(name, mask):
        if mask.sum() == 0: return (0, 0, 0, 0)
        b, c = e0[mask], e1[mask]
        print(f"  {name:<34} {b.mean() * 1000:5.2f} -> {c.mean() * 1000:5.2f} mm average   "
              f"{np.percentile(b, 95) * 1000:5.2f} -> {np.percentile(c, 95) * 1000:5.2f} mm at 95%   "
              f"moved {np.mean(shift[mask] > 5e-5) * 100:3.0f}% of {mask.sum()}")
        return b.mean(), c.mean(), np.percentile(b, 95), np.percentile(c, 95)

    print(f"LiDAR mesh {base_tris} triangles -> {len(idx)} after {levels} splits ({len(before)} vertices)")
    print(f"photos {a.photos} at {w}x{h} (rendered in {t_render:.0f} s); {used} used as reference, "
          f"{matched / max(used, 1) / (ow * oh) * 100:.0f}% of their pixels matched; detail step {t_detail:.1f} s on this machine")
    print(f"vertices moved: {moved} ({moved / len(before) * 100:.0f}%), largest move {shift.max() * 1000:.1f} mm")
    print("distance from the true shape, LiDAR only -> with photo detail:")
    tex = (part == 0) | (part == 1)
    r_rel = row("ribs, bosses, grooves (textured)", near_relief & tex)
    r_flat = row("plain faces of box + cylinder", ~near_relief & tex)
    r_plate = row("plate (weak texture)", part == 3)
    r_ball = row("ball (no texture)", part == 2)
    r_all = row("everything", np.ones(len(before), bool))
    print(f"normals pointing outward: {outward * 100:.1f}%")

    if a.render:
        render(S, before, after, idx, a.render)

    ok = outward > 0.97
    if a.texture >= 1.0 and a.noise_scale <= 1.0:
        ok = ok and r_rel[1] < 0.75 * r_rel[0] and r_flat[1] < r_flat[0] * 1.05 and r_all[1] < r_all[0]
    ok = ok and r_ball[1] < r_ball[0] * 1.1 + 5e-5 and r_plate[3] < r_plate[2] * 1.1 + 1e-4          # never make untextured areas worse
    if a.texture <= 0.0:
        ok = ok and moved < 0.02 * len(before)                     # nothing to match on -> leave the LiDAR mesh alone
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


def render(S, before, after, idx, path):
    """Close-ups, plain grey so only shape shows: LiDAR only | + photo detail | true shape."""
    import open3d as o3d
    from PIL import Image, ImageDraw
    W, H, F = 620, 465, 1150.0
    views = [(np.array([0.16, 0.33, 0.33]), np.array([0.0, 0.07, 0.03])), (np.array([0.36, 0.20, 0.34]), np.array([0.14, 0.08, 0.05]))]
    light = np.array([0.35, 0.8, 0.5]); light /= np.linalg.norm(light)
    rows = []
    for cam, target in views:
        m = look_at(cam, target)
        tiles = []
        for pos in (before, after):
            scene = o3d.t.geometry.RaycastingScene()
            scene.add_triangles(o3d.core.Tensor(pos.astype(np.float32)), o3d.core.Tensor(idx.astype(np.uint32)))
            j, i = np.mgrid[0:H, 0:W]
            d = np.stack([(i + 0.5 - W / 2) / F, -(j + 0.5 - H / 2) / F, -np.ones_like(i, float)], -1)
            d = (d / np.linalg.norm(d, axis=-1, keepdims=True)) @ m[:3, :3].T
            ans = scene.cast_rays(o3d.core.Tensor(np.concatenate([np.broadcast_to(cam, d.shape), d], -1).astype(np.float32)))
            hit = np.isfinite(ans["t_hit"].numpy()); n = ans["primitive_normals"].numpy()
            n = np.where((n * d).sum(-1, keepdims=True) > 0, -n, n)
            lam = np.clip((n * light).sum(-1), 0, 1)
            tiles.append(np.where(hit, 255 * 0.52 * (0.42 + 0.58 * lam) * 1.25, 20))
        zt = np.empty((H, W), np.float32); g = np.empty((H, W), np.uint8)
        S.sim_render(fp(colmajor(m)), W, H, F, F, W / 2, H / 2, 1, 0.0, fp(zt), u8(g))
        tiles.append(g.astype(float))
        rows.append(np.concatenate(tiles, 1))
    sheet = Image.fromarray(np.clip(np.concatenate(rows, 0), 0, 255).astype(np.uint8)).convert("RGB")
    dr = ImageDraw.Draw(sheet)
    for k, label in enumerate(("LiDAR only (v4.0)", "LiDAR + photo detail (v4.1)", "True shape")):
        dr.rectangle([k * W + 8, 8, k * W + 250, 34], fill=(0, 0, 0)); dr.text((k * W + 14, 14), label, fill=(255, 255, 255))
    sheet.save(path)


if __name__ == "__main__":
    sys.exit(main())
