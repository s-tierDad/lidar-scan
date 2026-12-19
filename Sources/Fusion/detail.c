/* Photo detail: fine surface shape from the sharp photos, guided by the LiDAR mesh.
 *
 * The LiDAR measures a real point only every ~2 cm at arm's length; everything finer in its depth map is
 * interpolation. The photos see ~0.2 mm per pixel. So:
 *   1. the LiDAR mesh says roughly where the surface is and which way it faces;
 *   2. around that, neighbouring photos are matched patch by patch (stereo), which gives depth to a fraction of a
 *      millimetre wherever the surface has visible texture;
 *   3. the LiDAR keeps the overall position and scale (stereo's slow drift from small camera-pose errors is removed);
 *   4. a vertex only moves when several photo pairs agree on the correction.
 * No texture, shiny, or disagreeing photos -> the vertex stays exactly where the LiDAR put it.
 */
#include "fusion.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

/* ---------- mesh subdivision (each triangle -> 4) ---------- */

typedef struct { uint64_t *keys; uint32_t *vals; size_t mask; } EdgeTab;

static inline size_t edge_hash(uint64_t k) { k ^= k >> 33; k *= 0xff51afd7ed558ccdULL; k ^= k >> 33; return (size_t)k; }

static int subdivide_once(LSMesh *m) {
    const size_t nv = (size_t)m->nv, nt = (size_t)m->nt;
    size_t cap = 64; while (cap < nt * 4 + 16) cap <<= 1;
    EdgeTab e = { (uint64_t *)calloc(cap, sizeof(uint64_t)), (uint32_t *)malloc(sizeof(uint32_t) * cap), cap - 1 };
    const size_t maxv = nv + 3 * nt;
    float *pos = (float *)malloc(sizeof(float) * 3 * maxv), *nrm = (float *)malloc(sizeof(float) * 3 * maxv);
    uint8_t *rgb = (uint8_t *)malloc(3 * maxv);
    uint32_t *idx = (uint32_t *)malloc(sizeof(uint32_t) * 12 * nt);
    if (!e.keys || !e.vals || !pos || !nrm || !rgb || !idx) { free(e.keys); free(e.vals); free(pos); free(nrm); free(rgb); free(idx); return 0; }
    memcpy(pos, m->pos, sizeof(float) * 3 * nv); memcpy(nrm, m->nrm, sizeof(float) * 3 * nv); memcpy(rgb, m->rgb, 3 * nv);
    size_t n = nv;
    for (size_t t = 0; t < nt; t++) {
        const uint32_t v[3] = { m->idx[3 * t], m->idx[3 * t + 1], m->idx[3 * t + 2] };
        uint32_t mid[3];
        for (int k = 0; k < 3; k++) {
            uint32_t a = v[k], b = v[(k + 1) % 3], lo = a < b ? a : b, hi = a < b ? b : a;
            uint64_t key = (((uint64_t)lo << 32) | hi) + 1;
            size_t h = edge_hash(key) & e.mask;
            while (e.keys[h] && e.keys[h] != key) h = (h + 1) & e.mask;
            if (!e.keys[h]) {
                e.keys[h] = key; e.vals[h] = (uint32_t)n;
                float nx = 0, ny = 0, nz = 0;
                for (int c = 0; c < 3; c++) {
                    pos[3 * n + c] = 0.5f * (pos[3 * a + c] + pos[3 * b + c]);
                    rgb[3 * n + c] = (uint8_t)(((unsigned)rgb[3 * a + c] + rgb[3 * b + c] + 1) / 2);
                }
                nx = nrm[3 * a] + nrm[3 * b]; ny = nrm[3 * a + 1] + nrm[3 * b + 1]; nz = nrm[3 * a + 2] + nrm[3 * b + 2];
                float l = sqrtf(nx * nx + ny * ny + nz * nz);
                if (l > 1e-6f) { nrm[3 * n] = nx / l; nrm[3 * n + 1] = ny / l; nrm[3 * n + 2] = nz / l; }
                else { nrm[3 * n] = nrm[3 * a]; nrm[3 * n + 1] = nrm[3 * a + 1]; nrm[3 * n + 2] = nrm[3 * a + 2]; }
                n++;
            }
            mid[k] = e.vals[h];
        }
        uint32_t *o = &idx[12 * t];
        o[0] = v[0]; o[1] = mid[0]; o[2] = mid[2];
        o[3] = mid[0]; o[4] = v[1]; o[5] = mid[1];
        o[6] = mid[2]; o[7] = mid[1]; o[8] = v[2];
        o[9] = mid[0]; o[10] = mid[1]; o[11] = mid[2];
    }
    free(e.keys); free(e.vals);
    free(m->pos); free(m->nrm); free(m->rgb); free(m->idx);
    m->pos = pos; m->nrm = nrm; m->rgb = rgb; m->idx = idx;
    m->nv = (int32_t)n; m->nt = (int32_t)(nt * 4);
    return 1;
}

int lsf_mesh_subdivide(LSMesh *m, int levels, int max_triangles) {
    int done = 0;
    if (!m || !m->pos || !m->nrm || !m->rgb || !m->idx || m->nt <= 0) return 0;
    while (done < levels && (long long)m->nt * 4 <= (long long)max_triangles && subdivide_once(m)) done++;
    return done;
}

/* ---------- depth of the mesh as one camera sees it (z-buffer) ---------- */

void lsf_mesh_depth(const LSMesh *m, int ow, int oh, float fx, float fy, float cx, float cy,
                    const float *c2w, float *out) {
    if (!out || ow < 1 || oh < 1) return;
    for (int i = 0; i < ow * oh; i++) out[i] = 0;                       /* holds 1/z while drawing */
    if (!m || !c2w || m->nv <= 0 || m->nt <= 0) return;
    float *pv = (float *)malloc(sizeof(float) * 3 * (size_t)m->nv);
    if (!pv) return;
    const float tx = c2w[12], ty = c2w[13], tz = c2w[14];
    for (int i = 0; i < m->nv; i++) {
        float qx = m->pos[3 * i] - tx, qy = m->pos[3 * i + 1] - ty, qz = m->pos[3 * i + 2] - tz;
        float xc = c2w[0] * qx + c2w[1] * qy + c2w[2] * qz, yc = c2w[4] * qx + c2w[5] * qy + c2w[6] * qz;
        float z = -(c2w[8] * qx + c2w[9] * qy + c2w[10] * qz);
        if (z < 0.05f) { pv[3 * i + 2] = 0; continue; }
        pv[3 * i] = fx * xc / z + cx; pv[3 * i + 1] = cy - fy * yc / z; pv[3 * i + 2] = 1.0f / z;
    }
    for (int t = 0; t < m->nt; t++) {
        const float *a = &pv[3 * m->idx[3 * t]], *b = &pv[3 * m->idx[3 * t + 1]], *c = &pv[3 * m->idx[3 * t + 2]];
        if (a[2] <= 0 || b[2] <= 0 || c[2] <= 0) continue;
        float minx = fminf(a[0], fminf(b[0], c[0])), maxx = fmaxf(a[0], fmaxf(b[0], c[0]));
        float miny = fminf(a[1], fminf(b[1], c[1])), maxy = fmaxf(a[1], fmaxf(b[1], c[1]));
        if (maxx < 0 || maxy < 0 || minx > (float)ow || miny > (float)oh) continue;
        int x0 = (int)ceilf(minx - 0.5f), x1 = (int)floorf(maxx - 0.5f), y0 = (int)ceilf(miny - 0.5f), y1 = (int)floorf(maxy - 0.5f);
        if (x0 < 0) x0 = 0;
        if (y0 < 0) y0 = 0;
        if (x1 > ow - 1) x1 = ow - 1;
        if (y1 > oh - 1) y1 = oh - 1;
        if (x0 > x1 || y0 > y1) continue;
        float area = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
        if (fabsf(area) < 1e-10f) continue;
        float inv = 1.0f / area;
        for (int y = y0; y <= y1; y++) for (int x = x0; x <= x1; x++) {
            float px = (float)x + 0.5f, py = (float)y + 0.5f;
            float w0 = ((b[0] - px) * (c[1] - py) - (b[1] - py) * (c[0] - px)) * inv;
            float w1 = ((c[0] - px) * (a[1] - py) - (c[1] - py) * (a[0] - px)) * inv;
            float w2 = 1.0f - w0 - w1;
            if (w0 < -1e-4f || w1 < -1e-4f || w2 < -1e-4f) continue;
            float iz = w0 * a[2] + w1 * b[2] + w2 * c[2];
            if (iz > out[y * ow + x]) out[y * ow + x] = iz;
        }
    }
    for (int i = 0; i < ow * oh; i++) out[i] = out[i] > 0 ? 1.0f / out[i] : 0;
    free(pv);
}

/* Typical depth in a depth map (middle value of the pixels that hit something; 0 if almost nothing did). */
float lsf_depth_median(const float *d, int n) {
    if (!d || n <= 0) return 0;
    int step = n / 4000 + 1, cap = n / step + 1, k = 0;
    float *v = (float *)malloc(sizeof(float) * (size_t)cap);
    if (!v) return 0;
    for (int i = 0; i < n && k < cap; i += step) if (d[i] > 0.05f) v[k++] = d[i];
    float out = 0;
    if (k >= 20) {
        for (int a = 1; a < k; a++) { float x = v[a]; int b = a - 1; while (b >= 0 && v[b] > x) { v[b + 1] = v[b]; b--; } v[b + 1] = x; }
        out = v[k / 2];
    }
    free(v);
    return out;
}

/* ---------- which photos to match a photo against ---------- */

void lsf_pick_neighbours(const float *poses, int n, int ref, float cx, float cy, float cz, int *n1, int *n2) {
    if (n1) *n1 = -1;
    if (n2) *n2 = -1;
    if (!poses || !n1 || !n2 || ref < 0 || ref >= n) return;
    const float *r = &poses[16 * ref];
    float fwd[3] = { -r[8], -r[9], -r[10] };
    float dx = cx - r[12], dy = cy - r[13], dz = cz - r[14];
    float depth = sqrtf(dx * dx + dy * dy + dz * dz);
    if (depth < 0.15f) depth = 0.15f;
    float best = 1e9f, d1[3] = { 0, 0, 0 };
    for (int pass = 0; pass < 2; pass++) {
        float bs = 1e9f; int bi = -1; float bd[3] = { 0, 0, 0 };
        for (int j = 0; j < n; j++) {
            if (j == ref || j == *n1) continue;
            const float *p = &poses[16 * j];
            float dot = fwd[0] * -p[8] + fwd[1] * -p[9] + fwd[2] * -p[10];
            if (dot < 0.85f) continue;                                   /* looking more than ~30 degrees apart */
            float b[3] = { p[12] - r[12], p[13] - r[13], p[14] - r[14] };
            float along = b[0] * fwd[0] + b[1] * fwd[1] + b[2] * fwd[2];
            float s[3] = { b[0] - along * fwd[0], b[1] - along * fwd[1], b[2] - along * fwd[2] };
            float side = sqrtf(s[0] * s[0] + s[1] * s[1] + s[2] * s[2]);
            float ratio = side / depth;
            if (ratio < 0.08f || ratio > 0.45f) continue;               /* too close = no depth signal, too far = looks different */
            if (pass == 1 && (s[0] * d1[0] + s[1] * d1[1] + s[2] * d1[2]) / side > 0.3f) continue;   /* second one from another side */
            float score = fabsf(ratio - 0.22f);
            if (score < bs) { bs = score; bi = j; bd[0] = s[0] / side; bd[1] = s[1] / side; bd[2] = s[2] / side; }
        }
        if (pass == 0) { *n1 = bi; best = bs; d1[0] = bd[0]; d1[1] = bd[1]; d1[2] = bd[2]; if (bi < 0) return; }
        else *n2 = bi;
    }
    (void)best;
}

/* ---------- LiDAR-guided stereo ---------- */

#ifdef LSF_DEBUG_COUNTS
int lsf_dbg[12];
#define DBG(i) lsf_dbg[i]++
#else
#define DBG(i) ((void)0)
#endif

#define NH 8                    /* depth steps tried each side of the LiDAR surface */
#define NT 25                   /* 5 x 5 samples, 2 px apart */

typedef struct { float M[9], t[3], fx, fy, cx, cy, side, du, dv; const uint8_t *img; int stride; } Nb;

static void nb_setup(Nb *n, const float *rm, const float *nm, const float *k, const uint8_t *img, int stride) {
    /* M = Rn^T Rr, t = Rn^T (tr - tn): a point in the reference camera -> the same point in the neighbour camera */
    for (int r = 0; r < 3; r++) for (int c = 0; c < 3; c++)
        n->M[r * 3 + c] = nm[r * 4 + 0] * rm[c * 4 + 0] + nm[r * 4 + 1] * rm[c * 4 + 1] + nm[r * 4 + 2] * rm[c * 4 + 2];
    float d[3] = { rm[12] - nm[12], rm[13] - nm[13], rm[14] - nm[14] };
    for (int r = 0; r < 3; r++) n->t[r] = nm[r * 4 + 0] * d[0] + nm[r * 4 + 1] * d[1] + nm[r * 4 + 2] * d[2];
    /* sideways distance between the cameras (what creates parallax) */
    float along = d[0] * rm[8] + d[1] * rm[9] + d[2] * rm[10];
    float s2 = d[0] * d[0] + d[1] * d[1] + d[2] * d[2] - along * along;
    n->side = sqrtf(s2 > 0 ? s2 : 0);
    n->fx = k[0]; n->fy = k[1]; n->cx = k[2]; n->cy = k[3]; n->img = img; n->stride = stride; n->du = 0; n->dv = 0;
}

/* The 25 neighbour samples for reference pixel (uc, vc) if the surface there is at depth z and tilted by (gu, gv)
   metres of depth per reference pixel. 0 if any sample falls outside the neighbour photo. */
static inline int nb_patch(const Nb *n, int w, int h, float fx, float fy, float cx, float cy,
                           int uc, int vc, float z, float gu, float gv, float *out) {
    int q = 0;
    for (int b = -2; b <= 2; b++) for (int a = -2; a <= 2; a++, q++) {
        float zt = z + 2.0f * ((float)a * gu + (float)b * gv);
        float px = ((float)(uc + 2 * a) + 0.5f - cx) / fx * zt, py = -((float)(vc + 2 * b) + 0.5f - cy) / fy * zt, pz = -zt;
        float X = n->M[0] * px + n->M[1] * py + n->M[2] * pz + n->t[0];
        float Y = n->M[3] * px + n->M[4] * py + n->M[5] * pz + n->t[1];
        float Z = -(n->M[6] * px + n->M[7] * py + n->M[8] * pz + n->t[2]);
        if (Z < 0.05f) return 0;
        float un = n->fx * X / Z + n->cx - 0.5f + n->du, vn = n->cy - n->fy * Y / Z - 0.5f + n->dv;
        int iu = (int)floorf(un), iv = (int)floorf(vn);
        if (iu < 0 || iv < 0 || iu >= w - 1 || iv >= h - 1) return 0;
        float fu = un - (float)iu, fv = vn - (float)iv;
        const uint8_t *p = n->img + (size_t)iv * (size_t)n->stride + (size_t)iu;
        out[q] = (1 - fv) * ((1 - fu) * (float)p[0] + fu * (float)p[1]) + fv * ((1 - fu) * (float)p[n->stride] + fu * (float)p[n->stride + 1]);
    }
    return 1;
}

/* how alike two patches are, ignoring brightness and contrast: 1 = identical, 0 = unrelated */
static inline float zncc(const float *rt, float rnorm, const float *nt) {
    float mean = 0;
    for (int t = 0; t < NT; t++) mean += nt[t];
    mean /= NT;
    float cov = 0, var = 0;
    for (int t = 0; t < NT; t++) { float d = nt[t] - mean; cov += d * rt[t]; var += d * d; }
    return var > 1e-3f ? cov / (rnorm * sqrtf(var)) : 0;
}

/* reference patch, mean removed; returns its norm (0 = not enough texture to match on) */
static inline float ref_patch(const uint8_t *ref, int stride, int uc, int vc, float min_contrast, float *rt) {
    float mean = 0; int q = 0;
    for (int b = -2; b <= 2; b++) for (int a = -2; a <= 2; a++, q++) {
        rt[q] = (float)ref[(size_t)(vc + 2 * b) * (size_t)stride + (size_t)(uc + 2 * a)]; mean += rt[q];
    }
    mean /= NT;
    float var = 0;
    for (q = 0; q < NT; q++) { rt[q] -= mean; var += rt[q] * rt[q]; }
    return var < NT * min_contrast * min_contrast ? 0 : sqrtf(var);
}

static int cmp_float(const void *a, const void *b) { float x = *(const float *)a, y = *(const float *)b; return (x > y) - (x < y); }

int lsf_stereo_detail(const uint8_t *ref, int w, int h, int ref_stride,
                      float fx, float fy, float cx, float cy, const float *rm,
                      const float *d0, int ow, int oh,
                      const uint8_t *n1, int n1_stride, const float *k1, const float *m1,
                      const uint8_t *n2, int n2_stride, const float *k2, const float *m2,
                      float max_shift, float bias_window_m, float *detail, uint8_t *conf) {
    if (!ref || !d0 || !detail || !conf || !rm || ow < 16 || oh < 16 || w < 64 || h < 64 || !(max_shift > 0)) return 0;
    memset(conf, 0, (size_t)ow * oh);
    for (int i = 0; i < ow * oh; i++) detail[i] = 0;
    Nb nb[2]; int nn = 0;
    if (n1 && k1 && m1) nb_setup(&nb[nn++], rm, m1, k1, n1, n1_stride);
    if (n2 && k2 && m2) nb_setup(&nb[nn++], rm, m2, k2, n2, n2_stride);
    if (nn == 0) return 0;
    const float sxo = (float)w / (float)ow, syo = (float)h / (float)oh;
    const float min_contrast = 2.5f;                                        /* grey levels (of 255) of patch contrast needed */

    /* --- 1. line each neighbour photo up with the reference at the LiDAR depth: a small camera-rotation error is a
              sideways shift of the whole picture, found here and taken out --- */
    {
        int step = (int)sqrtf((float)ow * (float)oh / 700.0f); if (step < 2) step = 2;
        for (int q = 0; q < nn; q++) {
            float score[7][7]; int used = 0;
            memset(score, 0, sizeof(score));
            for (int j = step; j < oh - step; j += step) for (int i = step; i < ow - step; i += step) {
                float z0 = d0[j * ow + i], zl = d0[j * ow + i - 1], zr = d0[j * ow + i + 1], zu = d0[(j - 1) * ow + i], zd = d0[(j + 1) * ow + i];
                if (!(z0 > 0.1f) || !(zl > 0.1f) || !(zr > 0.1f) || !(zu > 0.1f) || !(zd > 0.1f)) continue;
                int uc = (int)(((float)i + 0.5f) * sxo), vc = (int)(((float)j + 0.5f) * syo);
                if (uc < 5 || vc < 5 || uc >= w - 5 || vc >= h - 5) continue;
                float rt[NT], rnorm = ref_patch(ref, ref_stride, uc, vc, min_contrast * 2, rt);
                if (rnorm <= 0) continue;
                float gu = 0.5f * (zr - zl) / sxo, gv = 0.5f * (zd - zu) / syo, nt[NT];
                float keep_du = nb[q].du, keep_dv = nb[q].dv; int all = 1; float s[7][7];
                for (int b = -3; b <= 3 && all; b++) for (int a = -3; a <= 3; a++) {
                    nb[q].du = (float)a; nb[q].dv = (float)b;
                    if (!nb_patch(&nb[q], w, h, fx, fy, cx, cy, uc, vc, z0, gu, gv, nt)) { all = 0; break; }
                    s[b + 3][a + 3] = zncc(rt, rnorm, nt);
                }
                nb[q].du = keep_du; nb[q].dv = keep_dv;
                if (!all) continue;
                for (int b = 0; b < 7; b++) for (int a = 0; a < 7; a++) score[b][a] += s[b][a];
                used++;
            }
            if (used < 40) { nb[q].side = 0; continue; }                    /* too little to line up on: don't use this photo */
            int ba = 0, bb = 0;
            for (int b = 0; b < 7; b++) for (int a = 0; a < 7; a++) if (score[b][a] > score[bb][ba]) { bb = b; ba = a; }
            if (score[bb][ba] / (float)used < 0.35f) { nb[q].side = 0; continue; }
            float su = 0, sv = 0;
            if (ba > 0 && ba < 6) { float den = score[bb][ba - 1] - 2 * score[bb][ba] + score[bb][ba + 1]; if (den < -1e-6f) su = 0.5f * (score[bb][ba - 1] - score[bb][ba + 1]) / den; }
            if (bb > 0 && bb < 6) { float den = score[bb - 1][ba] - 2 * score[bb][ba] + score[bb + 1][ba]; if (den < -1e-6f) sv = 0.5f * (score[bb - 1][ba] - score[bb + 1][ba]) / den; }
            nb[q].du = (float)(ba - 3) + (su < -0.5f ? -0.5f : (su > 0.5f ? 0.5f : su));
            nb[q].dv = (float)(bb - 3) + (sv < -0.5f ? -0.5f : (sv > 0.5f ? 0.5f : sv));
        }
        if (nn == 2 && nb[0].side <= 0) { nb[0] = nb[1]; nn = 1; }
        if (nn == 2 && nb[1].side <= 0) nn = 1;
        if (nn == 1 && nb[0].side <= 0) return 0;
    }
    float side = 0; for (int q = 0; q < nn; q++) side += nb[q].side; side /= (float)nn;
    if (side < 0.004f) return 0;

    float *err = (float *)calloc((size_t)ow * oh, sizeof(float));
    uint8_t *ok = (uint8_t *)calloc((size_t)ow * oh, 1);
    if (!err || !ok) { free(err); free(ok); return 0; }
    double zsum = 0; int zn = 0;

    /* --- 2. per pixel: slide the surface a little towards / away from the camera and keep the depth where the
              photos agree best --- */
    for (int j = 1; j < oh - 1; j++) for (int i = 1; i < ow - 1; i++) {
        float z0 = d0[j * ow + i], zl = d0[j * ow + i - 1], zr = d0[j * ow + i + 1], zu = d0[(j - 1) * ow + i], zd = d0[(j + 1) * ow + i];
        if (!(z0 > 0.1f) || !(zl > 0.1f) || !(zr > 0.1f) || !(zu > 0.1f) || !(zd > 0.1f)) continue;
        DBG(0);
        float gu = 0.5f * (zr - zl) / sxo, gv = 0.5f * (zd - zu) / syo;      /* depth change per reference pixel */
        float foot = z0 / fx;                                               /* metres per reference pixel */
        if (gu * gu + gv * gv > 7.2f * foot * foot) { DBG(1); continue; }   /* surface seen more than ~70 degrees edge-on */
        if (fabsf(zr - z0 - (z0 - zl)) > 6.0f * foot * sxo || fabsf(zd - z0 - (z0 - zu)) > 6.0f * foot * syo) { DBG(2); continue; }   /* a jump in depth, not a surface */
        int uc = (int)(((float)i + 0.5f) * sxo), vc = (int)(((float)j + 0.5f) * syo);
        if (uc < 5 || vc < 5 || uc >= w - 5 || vc >= h - 5) continue;
        float rt[NT], rnorm = ref_patch(ref, ref_stride, uc, vc, min_contrast, rt);
        if (rnorm <= 0) { DBG(3); continue; }                                /* nothing to match on here: leave it to the LiDAR */
        float dz = 0.5f * z0 * z0 / (fx * side);                             /* half a pixel of parallax */
        if (dz > max_shift) continue;                                        /* cameras too close together to say anything */
        if (dz < max_shift / 40.0f) dz = max_shift / 40.0f;
        float sc[2 * NH + 1], s1[2 * NH + 1], nt[NT];
        int valid = 1;
        for (int k = -NH; k <= NH && valid; k++) {
            float z = z0 + (float)k * dz, tot = 0;
            for (int q = 0; q < nn; q++) {
                if (!nb_patch(&nb[q], w, h, fx, fy, cx, cy, uc, vc, z, gu, gv, nt)) { valid = 0; break; }
                float c = zncc(rt, rnorm, nt);
                if (q == 0) s1[k + NH] = c;
                tot += c;
            }
            sc[k + NH] = tot / (float)nn;
        }
        if (!valid) { DBG(4); continue; }
        int kb = 0; for (int k = 1; k <= 2 * NH; k++) if (sc[k] > sc[kb]) kb = k;
        if (kb == 0 || kb == 2 * NH) { DBG(5); continue; }                   /* best fit is at the edge of the search */
        if (sc[kb] < 0.75f) { DBG(6); continue; }                            /* weak match */
        float second = -1; for (int k = 0; k <= 2 * NH; k++) if (abs(k - kb) > 2 && sc[k] > second) second = sc[k];
        if (second > sc[kb] - 0.03f) { DBG(7); continue; }                   /* two depths fit about equally: don't guess */
        if (nn == 2) { float other = 2 * sc[kb] - s1[kb]; if (s1[kb] < 0.55f || other < 0.55f) { DBG(8); continue; } }   /* both photos must agree */
        float den = sc[kb - 1] - 2 * sc[kb] + sc[kb + 1];
        float sub = den < -1e-6f ? 0.5f * (sc[kb - 1] - sc[kb + 1]) / den : 0;
        sub = sub < -0.5f ? -0.5f : (sub > 0.5f ? 0.5f : sub);
        err[j * ow + i] = ((float)(kb - NH) + sub) * dz;
        ok[j * ow + i] = 1;
        DBG(9);
        zsum += z0; zn++;
    }

    /* --- 3. keep the LiDAR's overall position: remove the slow part of (stereo - LiDAR), which is mostly camera-pose
              error, using the middle value over patches of the picture --- */
    int count = 0;
    if (zn > 200) {
        float fo = fx / sxo, zmed = (float)(zsum / zn);
        int T = (int)(0.5f * bias_window_m * fo / zmed + 0.5f); if (T < 6) T = 6; if (T > 96) T = 96;
        int tw = (ow + T - 1) / T, th = (oh + T - 1) / T;
        float *med = (float *)malloc(sizeof(float) * (size_t)tw * th);
        uint8_t *mok = (uint8_t *)calloc((size_t)tw * th, 1);
        float *buf = (float *)malloc(sizeof(float) * (size_t)T * T);
        if (med && mok && buf) {
            for (int ty = 0; ty < th; ty++) for (int tx = 0; tx < tw; tx++) {
                int n = 0;
                for (int j = ty * T; j < (ty + 1) * T && j < oh; j++) for (int i = tx * T; i < (tx + 1) * T && i < ow; i++)
                    if (ok[j * ow + i]) buf[n++] = err[j * ow + i];
                if (n < 12 || n * 8 < T * T) continue;
                qsort(buf, (size_t)n, sizeof(float), cmp_float);
                med[ty * tw + tx] = buf[n / 2]; mok[ty * tw + tx] = 1;
            }
            for (int j = 0; j < oh; j++) for (int i = 0; i < ow; i++) {
                if (!ok[j * ow + i]) continue;
                float gx = ((float)i + 0.5f) / (float)T - 0.5f, gy = ((float)j + 0.5f) / (float)T - 0.5f;
                int x0 = (int)floorf(gx), y0 = (int)floorf(gy);
                float ax = gx - (float)x0, ay = gy - (float)y0, acc = 0, wsum = 0;
                for (int b = 0; b < 2; b++) for (int a = 0; a < 2; a++) {
                    int xx = x0 + a, yy = y0 + b;
                    xx = xx < 0 ? 0 : (xx > tw - 1 ? tw - 1 : xx); yy = yy < 0 ? 0 : (yy > th - 1 ? th - 1 : yy);
                    if (!mok[yy * tw + xx]) continue;
                    float wt = (a ? ax : 1 - ax) * (b ? ay : 1 - ay);
                    acc += wt * med[yy * tw + xx]; wsum += wt;
                }
                if (wsum < 0.3f) continue;
                float d = err[j * ow + i] - acc / wsum;
                if (fabsf(d) > max_shift) continue;                          /* too big to be fine detail: not trusted */
                detail[j * ow + i] = d; conf[j * ow + i] = 1; count++;
            }
        }
        free(med); free(mok); free(buf);
    }
    free(err); free(ok);
    return count;
}

/* ---------- combining all photos per vertex ---------- */

#define RK 12                   /* corrections remembered per vertex */
struct LSRefine { int nv; float *samples; uint8_t *count; };

LSRefine *lsf_refine_create(int nv) {
    if (nv <= 0) return NULL;
    LSRefine *r = (LSRefine *)calloc(1, sizeof(LSRefine));
    if (!r) return NULL;
    r->nv = nv;
    r->samples = (float *)malloc(sizeof(float) * (size_t)nv * RK);
    r->count = (uint8_t *)calloc((size_t)nv, 1);
    if (!r->samples || !r->count) { lsf_refine_destroy(r); return NULL; }
    return r;
}

void lsf_refine_destroy(LSRefine *r) {
    if (!r) return;
    free(r->samples); free(r->count); free(r);
}

int lsf_refine_add(LSRefine *r, const LSMesh *m, const float *d0, const float *detail, const uint8_t *conf,
                   int ow, int oh, float fx, float fy, float cx, float cy, const float *c2w) {
    if (!r || !m || !d0 || !detail || !conf || !c2w || m->nv != r->nv) return 0;
    const float tx = c2w[12], ty = c2w[13], tz = c2w[14];
    int n = 0;
    for (int i = 0; i < m->nv; i++) {
        if (r->count[i] >= RK) continue;
        float qx = m->pos[3 * i] - tx, qy = m->pos[3 * i + 1] - ty, qz = m->pos[3 * i + 2] - tz;
        float z = -(c2w[8] * qx + c2w[9] * qy + c2w[10] * qz);
        if (z < 0.1f) continue;
        float u = fx * (c2w[0] * qx + c2w[1] * qy + c2w[2] * qz) / z + cx - 0.5f;
        float v = cy - fy * (c2w[4] * qx + c2w[5] * qy + c2w[6] * qz) / z - 0.5f;
        int iu = (int)floorf(u), iv = (int)floorf(v);
        if (iu < 0 || iv < 0 || iu >= ow - 1 || iv >= oh - 1) continue;
        const int o = iv * ow + iu;
        if (!conf[o] || !conf[o + 1] || !conf[o + ow] || !conf[o + ow + 1]) continue;
        float au = u - (float)iu, av = v - (float)iv;
        float dvis = d0[(av < 0.5f ? iv : iv + 1) * ow + (au < 0.5f ? iu : iu + 1)];
        if (!(dvis > 0.1f) || fabsf(dvis - z) > 2.0f * z / fx + 0.001f) continue;       /* hidden behind something from here */
        float dist = sqrtf(qx * qx + qy * qy + qz * qz);
        float facing = -(m->nrm[3 * i] * qx + m->nrm[3 * i + 1] * qy + m->nrm[3 * i + 2] * qz) / dist;
        if (facing < 0.35f) continue;
        float dzv = (1 - av) * ((1 - au) * detail[o] + au * detail[o + 1]) + av * ((1 - au) * detail[o + ow] + au * detail[o + ow + 1]);
        r->samples[(size_t)i * RK + r->count[i]++] = -dzv * facing * dist / z;          /* depth change -> movement along the surface normal */
        n++;
    }
    return n;
}

int lsf_refine_apply(LSRefine *r, LSMesh *m, int min_views, float max_spread, float max_shift, int smooth_iters) {
    if (!r || !m || m->nv != r->nv || m->nt <= 0) return 0;
    const int nv = m->nv, nt = m->nt;
    float *d = (float *)calloc((size_t)nv, sizeof(float)), *acc = (float *)malloc(sizeof(float) * (size_t)nv);
    float *nn = (float *)calloc((size_t)nv * 3, sizeof(float));
    uint16_t *cnt = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)nv);
    if (!d || !acc || !nn || !cnt) { free(d); free(acc); free(nn); free(cnt); return 0; }
    int moved = 0;
    for (int i = 0; i < nv; i++) {
        int n = r->count[i];
        if (n < min_views || n < 1) continue;
        float v[RK];
        memcpy(v, &r->samples[(size_t)i * RK], sizeof(float) * (size_t)n);
        for (int a = 1; a < n; a++) { float x = v[a]; int b = a - 1; while (b >= 0 && v[b] > x) { v[b + 1] = v[b]; b--; } v[b + 1] = x; }
        int cut = n >= 8 ? 2 : (n >= 5 ? 1 : 0);                             /* drop the most extreme photos, average the rest */
        if (v[n - 1 - cut] - v[cut] > 2.0f * max_spread) continue;           /* the photos disagree here: keep the LiDAR surface */
        float mean = 0;
        for (int a = cut; a < n - cut; a++) mean += v[a];
        mean /= (float)(n - 2 * cut);
        d[i] = mean < -max_shift ? -max_shift : (mean > max_shift ? max_shift : mean);
        moved++;
    }
    for (int it = 0; it < smooth_iters; it++) {                              /* light smoothing; also tapers the edges of corrected areas */
        memset(acc, 0, sizeof(float) * (size_t)nv); memset(cnt, 0, sizeof(uint16_t) * (size_t)nv);
        for (int t = 0; t < nt; t++) {
            uint32_t a = m->idx[3 * t], b = m->idx[3 * t + 1], c = m->idx[3 * t + 2];
            acc[a] += d[b] + d[c]; acc[b] += d[a] + d[c]; acc[c] += d[a] + d[b];
            if (cnt[a] < 65000) cnt[a] += 2;
            if (cnt[b] < 65000) cnt[b] += 2;
            if (cnt[c] < 65000) cnt[c] += 2;
        }
        for (int i = 0; i < nv; i++) if (cnt[i]) d[i] = 0.5f * d[i] + 0.5f * acc[i] / (float)cnt[i];
    }
    for (int i = 0; i < nv; i++) for (int c = 0; c < 3; c++) m->pos[3 * i + c] += m->nrm[3 * i + c] * d[i];
    /* normals of the corrected surface */
    for (int t = 0; t < nt; t++) {
        uint32_t ia = m->idx[3 * t], ib = m->idx[3 * t + 1], ic = m->idx[3 * t + 2];
        const float *a = &m->pos[3 * ia], *b = &m->pos[3 * ib], *c = &m->pos[3 * ic];
        float e1[3] = { b[0] - a[0], b[1] - a[1], b[2] - a[2] }, e2[3] = { c[0] - a[0], c[1] - a[1], c[2] - a[2] };
        float fn[3] = { e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0] };
        for (int k = 0; k < 3; k++) { nn[3 * ia + k] += fn[k]; nn[3 * ib + k] += fn[k]; nn[3 * ic + k] += fn[k]; }
    }
    for (int i = 0; i < nv; i++) {
        float *n = &nn[3 * i], *o = &m->nrm[3 * i];
        float l = sqrtf(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        if (l < 1e-12f) continue;
        float s = (n[0] * o[0] + n[1] * o[1] + n[2] * o[2]) < 0 ? -1.0f / l : 1.0f / l;   /* keep pointing the way it did */
        o[0] = n[0] * s; o[1] = n[1] * s; o[2] = n[2] * s;
    }
    free(d); free(acc); free(nn); free(cnt);
    return moved;
}
