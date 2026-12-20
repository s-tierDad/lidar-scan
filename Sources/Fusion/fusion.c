/* See fusion.h. */
#include "fusion.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "mc_table.h"

#define BS 8
#define BV 512

typedef struct { float sdf, w; uint16_t r, g, b, has; } Voxel;          /* colour is value * 64 */
typedef struct { int32_t bx, by, bz; uint32_t stamp; Voxel v[BV]; } Block;

struct LSFusion {
    float voxel, inv_voxel, trunc, back, zref;   /* back: how far behind a surface a frame may write */
    int max_blocks, nblocks;
    Block **blocks;
    int32_t *table; uint32_t mask;
    float cx, cy, cz, radius; int has_bounds;
    uint32_t frame;
    int32_t *touched; int ntouched, cap_touched;
    uint8_t *valid; int valid_cap;
    int frames;
};

/* ---------- block hash ---------- */

static inline uint32_t hash3(int32_t x, int32_t y, int32_t z) {
    return ((uint32_t)x * 73856093u) ^ ((uint32_t)y * 19349663u) ^ ((uint32_t)z * 83492791u);
}

static Block *find_block(const LSFusion *f, int32_t bx, int32_t by, int32_t bz) {
    uint32_t h = hash3(bx, by, bz) & f->mask;
    for (;;) {
        int32_t i = f->table[h];
        if (i < 0) return NULL;
        Block *b = f->blocks[i];
        if (b->bx == bx && b->by == by && b->bz == bz) return b;
        h = (h + 1) & f->mask;
    }
}

static int32_t find_or_alloc(LSFusion *f, int32_t bx, int32_t by, int32_t bz) {
    uint32_t h = hash3(bx, by, bz) & f->mask;
    for (;;) {
        int32_t i = f->table[h];
        if (i < 0) break;
        Block *b = f->blocks[i];
        if (b->bx == bx && b->by == by && b->bz == bz) return i;
        h = (h + 1) & f->mask;
    }
    if (f->nblocks >= f->max_blocks) return -1;
    Block *b = (Block *)malloc(sizeof(Block));
    if (!b) return -1;
    b->bx = bx; b->by = by; b->bz = bz; b->stamp = 0;
    for (int k = 0; k < BV; k++) { b->v[k].sdf = 1.0f; b->v[k].w = 0; b->v[k].r = b->v[k].g = b->v[k].b = 0; b->v[k].has = 0; }
    int32_t idx = f->nblocks++;
    f->blocks[idx] = b;
    f->table[h] = idx;
    return idx;
}

/* ---------- lifecycle ---------- */

LSFusion *lsf_create(float voxel_m, float trunc_voxels, float ref_dist_m, int max_blocks) {
    if (voxel_m <= 0 || max_blocks < 16) return NULL;
    LSFusion *f = (LSFusion *)calloc(1, sizeof(LSFusion));
    if (!f) return NULL;
    f->voxel = voxel_m; f->inv_voxel = 1.0f / voxel_m;
    f->trunc = voxel_m * (trunc_voxels > 1 ? trunc_voxels : 3.0f);
    f->back = voxel_m * 2.0f;                   /* short reach behind surfaces keeps both faces of thin parts (see lsf_set_back_trunc) */
    if (f->back > f->trunc) f->back = f->trunc;
    f->zref = ref_dist_m > 0.05f ? ref_dist_m : 0.5f;
    f->max_blocks = max_blocks;
    uint32_t size = 64; while (size < (uint32_t)max_blocks * 4u) size <<= 1;
    f->mask = size - 1;
    f->table = (int32_t *)malloc(sizeof(int32_t) * size);
    f->blocks = (Block **)calloc((size_t)max_blocks, sizeof(Block *));
    if (!f->table || !f->blocks) { free(f->table); free(f->blocks); free(f); return NULL; }
    memset(f->table, 0xff, sizeof(int32_t) * size);
    return f;
}

void lsf_destroy(LSFusion *f) {
    if (!f) return;
    for (int i = 0; i < f->nblocks; i++) free(f->blocks[i]);
    free(f->blocks); free(f->table); free(f->touched); free(f->valid); free(f);
}

void lsf_set_bounds(LSFusion *f, float cx, float cy, float cz, float radius) {
    if (!f) return;
    f->cx = cx; f->cy = cy; f->cz = cz; f->radius = radius; f->has_bounds = radius > 0;
}

void lsf_set_back_trunc(LSFusion *f, float voxels) {
    if (!f) return;
    float b = f->voxel * voxels;
    f->back = b < f->voxel ? f->voxel : (b > f->trunc ? f->trunc : b);
}

int lsf_block_count(const LSFusion *f) { return f ? f->nblocks : 0; }
int lsf_frame_count(const LSFusion *f) { return f ? f->frames : 0; }

/* ---------- integration ---------- */

static inline float depth_at(const float *depth, int stride, int i, int j) {
    return *(const float *)((const uint8_t *)depth + (size_t)j * (size_t)stride + (size_t)i * 4);
}

int lsf_integrate(LSFusion *f,
                  const float *depth, int dw, int dh, int depth_stride,
                  const uint8_t *conf, int conf_stride,
                  const uint8_t *luma, int lw, int lh, int luma_stride,
                  const uint8_t *cbcr, int cbcr_stride,
                  float fx, float fy, float cx, float cy,
                  const float *m, int min_conf, float max_depth) {
    if (!f || !depth || !m || !f->has_bounds || dw < 4 || dh < 4 || fx <= 0 || fy <= 0) return 0;
    if (f->valid_cap < dw * dh) {
        free(f->valid);
        f->valid = (uint8_t *)malloc((size_t)dw * dh);
        f->valid_cap = f->valid ? dw * dh : 0;
        if (!f->valid) return 0;
    }
    uint8_t *valid = f->valid;
    const float voxel = f->voxel, inv = f->inv_voxel, trunc = f->trunc;

    /* 1. usable pixels: confident, in range, and not on a depth edge (LiDAR depth is interpolated
          across edges, which creates "flying" points that would smear surfaces together) */
    for (int j = 0; j < dh; j++) {
        for (int i = 0; i < dw; i++) {
            float d = depth_at(depth, depth_stride, i, j);
            int c = conf ? conf[(size_t)j * conf_stride + i] : 2;
            int ok = isfinite(d) && d > 0.1f && d < max_depth && c >= min_conf;
            if (ok) {
                float thr = 0.02f + 0.04f * d;
                if (i > 0 && fabsf(d - depth_at(depth, depth_stride, i - 1, j)) > thr) ok = 0;
                else if (i + 1 < dw && fabsf(d - depth_at(depth, depth_stride, i + 1, j)) > thr) ok = 0;
                else if (j > 0 && fabsf(d - depth_at(depth, depth_stride, i, j - 1)) > thr) ok = 0;
                else if (j + 1 < dh && fabsf(d - depth_at(depth, depth_stride, i, j + 1)) > thr) ok = 0;
            }
            valid[j * dw + i] = ok ? (uint8_t)(c + 1) : 0;
        }
    }

    /* camera -> world rotation columns and translation */
    const float r00 = m[0], r10 = m[1], r20 = m[2];
    const float r01 = m[4], r11 = m[5], r21 = m[6];
    const float r02 = m[8], r12 = m[9], r22 = m[10];
    const float tx = m[12], ty = m[13], tz = m[14];

    /* 2. make sure blocks exist along each ray around the measured surface */
    f->frame++;
    f->ntouched = 0;
    const float rb = f->radius + trunc;
    int32_t lbx = INT32_MIN, lby = 0, lbz = 0;
    for (int j = 0; j < dh; j++) {
        for (int i = 0; i < dw; i++) {
            if (!valid[j * dw + i]) continue;
            float d = depth_at(depth, depth_stride, i, j);
            float xc = (i + 0.5f - cx) / fx * d, yc = -(j + 0.5f - cy) / fy * d, zc = -d;
            float px = r00 * xc + r01 * yc + r02 * zc + tx;
            float py = r10 * xc + r11 * yc + r12 * zc + ty;
            float pz = r20 * xc + r21 * yc + r22 * zc + tz;
            float ddx = px - f->cx, ddy = py - f->cy, ddz = pz - f->cz;
            if (ddx * ddx + ddy * ddy + ddz * ddz > rb * rb) continue;
            float len = sqrtf(xc * xc + yc * yc + zc * zc);
            float ux = (px - tx) / len, uy = (py - ty) / len, uz = (pz - tz) / len;
            for (int s = -2; s <= 2; s++) {
                float o = trunc * 0.5f * (float)s;
                int32_t bx = ((int32_t)floorf((px + ux * o) * inv)) >> 3;
                int32_t by = ((int32_t)floorf((py + uy * o) * inv)) >> 3;
                int32_t bz = ((int32_t)floorf((pz + uz * o) * inv)) >> 3;
                if (bx == lbx && by == lby && bz == lbz) continue;
                lbx = bx; lby = by; lbz = bz;
                int32_t bi = find_or_alloc(f, bx, by, bz);
                if (bi < 0) continue;
                Block *b = f->blocks[bi];
                if (b->stamp != f->frame) {
                    b->stamp = f->frame;
                    if (f->ntouched == f->cap_touched) {
                        int nc = f->cap_touched ? f->cap_touched * 2 : 1024;
                        int32_t *nt = (int32_t *)realloc(f->touched, sizeof(int32_t) * (size_t)nc);
                        if (!nt) continue;
                        f->touched = nt; f->cap_touched = nc;
                    }
                    f->touched[f->ntouched++] = bi;
                }
            }
        }
    }

    /* 3. update every voxel of those blocks by projecting it into the depth map */
    int updated = 0;
    const float r2 = f->radius * f->radius;
    const float sxl = luma ? (float)lw / (float)dw : 0, syl = luma ? (float)lh / (float)dh : 0;
    for (int t = 0; t < f->ntouched; t++) {
        Block *b = f->blocks[f->touched[t]];
        for (int iz = 0; iz < BS; iz++) {
            float wz = (float)(b->bz * BS + iz) * voxel;
            for (int iy = 0; iy < BS; iy++) {
                float wy = (float)(b->by * BS + iy) * voxel;
                Voxel *row = &b->v[(iz * BS + iy) * BS];
                for (int ix = 0; ix < BS; ix++) {
                    float wx = (float)(b->bx * BS + ix) * voxel;
                    float ex = wx - f->cx, ey = wy - f->cy, ez = wz - f->cz;
                    if (ex * ex + ey * ey + ez * ez > r2) continue;
                    float qx = wx - tx, qy = wy - ty, qz = wz - tz;
                    float z = -(r02 * qx + r12 * qy + r22 * qz);
                    if (z < 0.1f) continue;
                    float xcam = r00 * qx + r10 * qy + r20 * qz;
                    float ycam = r01 * qx + r11 * qy + r21 * qz;
                    float u = fx * xcam / z + cx, v = cy - fy * ycam / z;
                    int iu = (int)floorf(u), iv = (int)floorf(v);
                    if (iu < 0 || iv < 0 || iu >= dw || iv >= dh) continue;
                    uint8_t vd = valid[iv * dw + iu];
                    if (!vd) continue;
                    float d;
                    float uf = u - 0.5f, vf = v - 0.5f;
                    int i0 = (int)floorf(uf), j0 = (int)floorf(vf);
                    if (i0 >= 0 && j0 >= 0 && i0 + 1 < dw && j0 + 1 < dh &&
                        valid[j0 * dw + i0] && valid[j0 * dw + i0 + 1] &&
                        valid[(j0 + 1) * dw + i0] && valid[(j0 + 1) * dw + i0 + 1]) {
                        float a = uf - (float)i0, c = vf - (float)j0;
                        d = (1 - c) * ((1 - a) * depth_at(depth, depth_stride, i0, j0) + a * depth_at(depth, depth_stride, i0 + 1, j0))
                          + c * ((1 - a) * depth_at(depth, depth_stride, i0, j0 + 1) + a * depth_at(depth, depth_stride, i0 + 1, j0 + 1));
                    } else {
                        d = depth_at(depth, depth_stride, iu, iv);
                    }
                    float sdf = d - z;
                    if (sdf < -f->back) continue;                     /* hidden behind the surface */
                    float tn = sdf >= trunc ? 1.0f : sdf / trunc;
                    float cf = vd >= 3 ? 1.0f : (vd == 2 ? 0.35f : 0.1f);
                    float zr = z / f->zref;
                    float wobs = cf * 2.0f / (1.0f + zr * zr);
                    Voxel *vx = &row[ix];
                    float wn = vx->w + wobs;
                    vx->sdf = (vx->sdf * vx->w + tn * wobs) / wn;
                    vx->w = wn > 64.0f ? 64.0f : wn;
                    updated++;
                    if (luma && fabsf(sdf) < 0.6f * trunc) {
                        int lx = (int)(u * sxl), ly = (int)(v * syl);
                        if (lx >= 0 && ly >= 0 && lx < lw && ly < lh) {
                            float Y = (float)luma[(size_t)ly * luma_stride + lx];
                            float cb = 0, cr = 0;
                            if (cbcr) {
                                const uint8_t *p = cbcr + (size_t)(ly / 2) * cbcr_stride + (size_t)(lx / 2) * 2;
                                cb = (float)p[0] - 128.0f; cr = (float)p[1] - 128.0f;
                            }
                            float R = Y + 1.402f * cr, G = Y - 0.344136f * cb - 0.714136f * cr, B = Y + 1.772f * cb;
                            R = R < 0 ? 0 : (R > 255 ? 255 : R); G = G < 0 ? 0 : (G > 255 ? 255 : G); B = B < 0 ? 0 : (B > 255 ? 255 : B);
                            if (!vx->has) {
                                vx->r = (uint16_t)(R * 64); vx->g = (uint16_t)(G * 64); vx->b = (uint16_t)(B * 64); vx->has = 1;
                            } else {
                                float al = wobs / wn; if (al < 1.0f / 48.0f) al = 1.0f / 48.0f;
                                vx->r = (uint16_t)((float)vx->r + al * (R * 64 - (float)vx->r));
                                vx->g = (uint16_t)((float)vx->g + al * (G * 64 - (float)vx->g));
                                vx->b = (uint16_t)((float)vx->b + al * (B * 64 - (float)vx->b));
                            }
                        }
                    }
                }
            }
        }
    }
    f->frames++;
    return updated;
}

/* ---------- marching cubes ---------- */

typedef struct { uint64_t *keys; uint32_t *vals; uint32_t cap, count; } EdgeMap;

static int edgemap_init(EdgeMap *e, uint32_t cap) {
    e->cap = cap; e->count = 0;
    e->keys = (uint64_t *)calloc(cap, sizeof(uint64_t));
    e->vals = (uint32_t *)malloc(sizeof(uint32_t) * cap);
    return e->keys && e->vals;
}
static inline uint32_t mix64(uint64_t k) { k ^= k >> 33; k *= 0xff51afd7ed558ccdULL; k ^= k >> 33; return (uint32_t)k; }
static int edgemap_grow(EdgeMap *e) {
    EdgeMap n;
    if (!edgemap_init(&n, e->cap * 2)) { free(n.keys); free(n.vals); return 0; }
    for (uint32_t i = 0; i < e->cap; i++) if (e->keys[i]) {
        uint32_t h = mix64(e->keys[i]) & (n.cap - 1);
        while (n.keys[h]) h = (h + 1) & (n.cap - 1);
        n.keys[h] = e->keys[i]; n.vals[h] = e->vals[i];
    }
    n.count = e->count;
    free(e->keys); free(e->vals); *e = n;
    return 1;
}
/* returns slot; *found tells whether key existed */
static uint32_t edgemap_slot(EdgeMap *e, uint64_t key, int *found) {
    uint32_t h = mix64(key) & (e->cap - 1);
    while (e->keys[h]) { if (e->keys[h] == key) { *found = 1; return h; } h = (h + 1) & (e->cap - 1); }
    *found = 0; return h;
}

static const int8_t CORNER[8][3] = { {0,0,0},{1,0,0},{1,1,0},{0,1,0},{0,0,1},{1,0,1},{1,1,1},{0,1,1} };
/* each edge: lower corner, upper corner, axis (0 x, 1 y, 2 z) */
static const int8_t EDGE[12][3] = { {0,1,0},{1,2,1},{3,2,0},{0,3,1},{4,5,0},{5,6,1},{7,6,0},{4,7,1},{0,4,2},{1,5,2},{2,6,2},{3,7,2} };

typedef struct { float *pos; float *col; uint32_t *idx; uint32_t nv, capv, ni, capi; } Builder;

static int push_vertex(Builder *b, const float p[3], const float c[3]) {
    if (b->nv == b->capv) {
        uint32_t nc = b->capv ? b->capv * 2 : 16384;
        float *np = (float *)realloc(b->pos, sizeof(float) * 3 * nc);
        if (!np) return -1;
        b->pos = np;
        float *ncl = (float *)realloc(b->col, sizeof(float) * 3 * nc);
        if (!ncl) return -1;
        b->col = ncl; b->capv = nc;
    }
    memcpy(&b->pos[3 * b->nv], p, sizeof(float) * 3);
    memcpy(&b->col[3 * b->nv], c, sizeof(float) * 3);
    return (int)b->nv++;
}
static int push_index(Builder *b, uint32_t i) {
    if (b->ni == b->capi) {
        uint32_t nc = b->capi ? b->capi * 2 : 65536;
        uint32_t *ni = (uint32_t *)realloc(b->idx, sizeof(uint32_t) * nc);
        if (!ni) return 0;
        b->idx = ni; b->capi = nc;
    }
    b->idx[b->ni++] = i;
    return 1;
}

static void compute_normals(LSMesh *m) {
    memset(m->nrm, 0, sizeof(float) * 3 * (size_t)m->nv);
    for (int t = 0; t < m->nt; t++) {
        uint32_t a = m->idx[3 * t], b = m->idx[3 * t + 1], c = m->idx[3 * t + 2];
        const float *pa = &m->pos[3 * a], *pb = &m->pos[3 * b], *pc = &m->pos[3 * c];
        float e1[3] = { pb[0] - pa[0], pb[1] - pa[1], pb[2] - pa[2] };
        float e2[3] = { pc[0] - pa[0], pc[1] - pa[1], pc[2] - pa[2] };
        float n[3] = { e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0] };
        for (int k = 0; k < 3; k++) { m->nrm[3 * a + k] += n[k]; m->nrm[3 * b + k] += n[k]; m->nrm[3 * c + k] += n[k]; }
    }
    for (int v = 0; v < m->nv; v++) {
        float *n = &m->nrm[3 * v];
        float l = sqrtf(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        if (l > 1e-12f) { n[0] /= l; n[1] /= l; n[2] /= l; } else { n[0] = 0; n[1] = 1; n[2] = 0; }
    }
}

int lsf_extract(LSFusion *f, float min_weight, LSMesh *out) {
    if (!out) return 0;
    memset(out, 0, sizeof(*out));
    if (!f || f->nblocks == 0) return 0;
    Builder B; memset(&B, 0, sizeof(B));
    EdgeMap E;
    if (!edgemap_init(&E, 1u << 17)) { free(E.keys); free(E.vals); return 0; }
    const int32_t OFF = 1 << 19;
    int fail = 0;

    for (int bi = 0; bi < f->nblocks && !fail; bi++) {
        Block *b0 = f->blocks[bi];
        Block *nb[8];
        for (int k = 0; k < 8; k++)
            nb[k] = k == 0 ? b0 : find_block(f, b0->bx + (k & 1), b0->by + ((k >> 1) & 1), b0->bz + ((k >> 2) & 1));
        for (int iz = 0; iz < BS && !fail; iz++) for (int iy = 0; iy < BS && !fail; iy++) for (int ix = 0; ix < BS; ix++) {
            const Voxel *cv[8];
            int ci = 0, ok = 1;
            for (int k = 0; k < 8; k++) {
                int x = ix + CORNER[k][0], y = iy + CORNER[k][1], z = iz + CORNER[k][2];
                Block *bb = nb[(x >> 3) | ((y >> 3) << 1) | ((z >> 3) << 2)];
                if (!bb) { ok = 0; break; }
                const Voxel *vx = &bb->v[((z & 7) * BS + (y & 7)) * BS + (x & 7)];
                if (vx->w < min_weight) { ok = 0; break; }
                cv[k] = vx;
                if (vx->sdf <= 0) ci |= 1 << k;
            }
            if (!ok || ci == 0 || ci == 255) continue;
            const int8_t *tt = LS_TRI_TABLE[ci];
            int32_t gx = b0->bx * BS + ix, gy = b0->by * BS + iy, gz = b0->bz * BS + iz;
            for (int t = 0; tt[t] >= 0; t += 3) {
                uint32_t tri[3];
                for (int k = 0; k < 3; k++) {
                    int e = tt[t + k];
                    int ca = EDGE[e][0], cb = EDGE[e][1], ax = EDGE[e][2];
                    int32_t ax0 = gx + CORNER[ca][0], ay0 = gy + CORNER[ca][1], az0 = gz + CORNER[ca][2];
                    uint64_t key = ((uint64_t)(uint32_t)(ax0 + OFF) << 42) | ((uint64_t)(uint32_t)(ay0 + OFF) << 22)
                                 | ((uint64_t)(uint32_t)(az0 + OFF) << 2) | (uint64_t)ax;
                    int found;
                    uint32_t slot = edgemap_slot(&E, key, &found);
                    if (!found) {
                        float sa = cv[ca]->sdf, sb = cv[cb]->sdf;
                        float den = sa - sb;
                        float tpar = fabsf(den) > 1e-9f ? sa / den : 0.5f;
                        tpar = tpar < 0 ? 0 : (tpar > 1 ? 1 : tpar);
                        float p[3] = { (float)ax0, (float)ay0, (float)az0 };
                        p[ax] += tpar;
                        p[0] *= f->voxel; p[1] *= f->voxel; p[2] *= f->voxel;
                        float c[3] = { 128, 128, 128 };
                        const Voxel *va = cv[ca], *vb = cv[cb];
                        if (va->has && vb->has) {
                            c[0] = ((float)va->r + tpar * ((float)vb->r - (float)va->r)) / 64.0f;
                            c[1] = ((float)va->g + tpar * ((float)vb->g - (float)va->g)) / 64.0f;
                            c[2] = ((float)va->b + tpar * ((float)vb->b - (float)va->b)) / 64.0f;
                        } else if (va->has || vb->has) {
                            const Voxel *vv = va->has ? va : vb;
                            c[0] = (float)vv->r / 64.0f; c[1] = (float)vv->g / 64.0f; c[2] = (float)vv->b / 64.0f;
                        }
                        int vi = push_vertex(&B, p, c);
                        if (vi < 0) { fail = 1; break; }
                        E.keys[slot] = key; E.vals[slot] = (uint32_t)vi; E.count++;
                        tri[k] = (uint32_t)vi;
                        if (E.count * 2 > E.cap && !edgemap_grow(&E)) { fail = 1; break; }
                    } else {
                        tri[k] = E.vals[slot];
                    }
                }
                if (fail) break;
                if (tri[0] == tri[1] || tri[1] == tri[2] || tri[0] == tri[2]) continue;
                /* table winding faces the inside; flip so normals point out into free space */
                if (!push_index(&B, tri[0]) || !push_index(&B, tri[2]) || !push_index(&B, tri[1])) { fail = 1; break; }
            }
        }
    }
    free(E.keys); free(E.vals);
    if (fail || B.nv == 0 || B.ni < 3) { free(B.pos); free(B.col); free(B.idx); return 0; }

    out->nv = (int32_t)B.nv; out->nt = (int32_t)(B.ni / 3);
    out->pos = B.pos; out->idx = B.idx;
    out->rgb = (uint8_t *)malloc((size_t)B.nv * 3);
    out->nrm = (float *)malloc(sizeof(float) * 3 * (size_t)B.nv);
    if (!out->rgb || !out->nrm) { free(B.col); lsf_mesh_free(out); return 0; }
    for (uint32_t i = 0; i < B.nv * 3; i++) {
        float c = B.col[i]; out->rgb[i] = (uint8_t)(c < 0 ? 0 : (c > 255 ? 255 : c + 0.5f));
    }
    free(B.col);
    compute_normals(out);
    return out->nt;
}

/* ---------- mesh clean-up ---------- */

static uint32_t uf_find(uint32_t *p, uint32_t x) {
    while (p[x] != x) { p[x] = p[p[x]]; x = p[x]; }
    return x;
}

void lsf_mesh_clean(LSMesh *m, float cx, float cy, float cz, float radius,
                    int remove_support, float support_tol, float min_support_area,
                    float min_island_area) {
    if (!m || m->nt <= 0 || m->nv <= 0) return;
    int nt = m->nt, nv = m->nv;
    uint8_t *keep = (uint8_t *)malloc((size_t)nt);
    float *area = (float *)malloc(sizeof(float) * (size_t)nt);
    float *fny = (float *)malloc(sizeof(float) * (size_t)nt);
    float *fcy = (float *)malloc(sizeof(float) * (size_t)nt);
    uint32_t *parent = (uint32_t *)malloc(sizeof(uint32_t) * (size_t)nv);
    float *carea = (float *)calloc((size_t)nv, sizeof(float));
    int32_t *remap = (int32_t *)malloc(sizeof(int32_t) * (size_t)nv);
    if (!keep || !area || !fny || !fcy || !parent || !carea || !remap) goto done;

    float ymin = 1e30f, ymax = -1e30f;
    for (int t = 0; t < nt; t++) {
        const float *a = &m->pos[3 * m->idx[3 * t]], *b = &m->pos[3 * m->idx[3 * t + 1]], *c = &m->pos[3 * m->idx[3 * t + 2]];
        float e1[3] = { b[0] - a[0], b[1] - a[1], b[2] - a[2] }, e2[3] = { c[0] - a[0], c[1] - a[1], c[2] - a[2] };
        float n[3] = { e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0] };
        float l = sqrtf(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        area[t] = 0.5f * l;
        fny[t] = l > 1e-12f ? n[1] / l : 0;
        float gx = (a[0] + b[0] + c[0]) / 3, gy = (a[1] + b[1] + c[1]) / 3, gz = (a[2] + b[2] + c[2]) / 3;
        fcy[t] = gy;
        float dx = gx - cx, dy = gy - cy, dz = gz - cz;
        keep[t] = (radius <= 0 || dx * dx + dy * dy + dz * dz <= radius * radius) ? 1 : 0;
        if (keep[t]) { if (gy < ymin) ymin = gy; if (gy > ymax) ymax = gy; }
    }

    /* the surface the subject stands on: the height with the most flat, upward-facing area below the centre */
    m->has_support = 0;
    if (remove_support && ymax > ymin && support_tol > 0) {
        float bin = support_tol * 0.5f;
        int nb = (int)((ymax - ymin) / bin) + 3;
        if (nb > 200000) nb = 200000;
        float *hist = (float *)calloc((size_t)nb, sizeof(float));
        if (hist) {
            for (int t = 0; t < nt; t++) if (keep[t] && fny[t] > 0.9f) {
                int k = (int)((fcy[t] - ymin) / bin) + 1;
                if (k >= 1 && k < nb - 1) hist[k] += area[t];
            }
            float best = 0; int bk = -1;
            for (int k = 1; k < nb - 1; k++) {
                float yk = ymin + ((float)(k - 1) + 0.5f) * bin;
                if (yk > cy) break;
                float s = hist[k - 1] + hist[k] + hist[k + 1];
                if (s > best) { best = s; bk = k; }
            }
            if (bk >= 0 && best >= min_support_area) {
                float wsum = 0, ysum = 0;
                for (int k = bk - 1; k <= bk + 1; k++) { float yk = ymin + ((float)(k - 1) + 0.5f) * bin; wsum += hist[k]; ysum += hist[k] * yk; }
                float ys = ysum / wsum;
                m->has_support = 1; m->support_y = ys;
                for (int t = 0; t < nt; t++) if (keep[t]) {
                    if (fcy[t] < ys + support_tol * 0.4f) keep[t] = 0;                       /* at or under the support */
                    else if (fny[t] > 0.7f && fcy[t] < ys + support_tol) keep[t] = 0;         /* its slightly raised rim */
                }
            }
            free(hist);
        }
    }

    /* loose fragments */
    for (int v = 0; v < nv; v++) parent[v] = (uint32_t)v;
    for (int t = 0; t < nt; t++) if (keep[t]) {
        uint32_t a = uf_find(parent, m->idx[3 * t]), b = uf_find(parent, m->idx[3 * t + 1]), c = uf_find(parent, m->idx[3 * t + 2]);
        if (b != a) parent[b] = a;
        c = uf_find(parent, c);
        if (c != a) parent[c] = a;
    }
    for (int t = 0; t < nt; t++) if (keep[t]) carea[uf_find(parent, m->idx[3 * t])] += area[t];
    if (min_island_area > 0)
        for (int t = 0; t < nt; t++) if (keep[t] && carea[uf_find(parent, m->idx[3 * t])] < min_island_area) keep[t] = 0;

    /* compact */
    for (int v = 0; v < nv; v++) remap[v] = -1;
    int nnv = 0, nnt = 0;
    for (int t = 0; t < nt; t++) if (keep[t]) {
        for (int k = 0; k < 3; k++) {
            uint32_t v = m->idx[3 * t + k];
            if (remap[v] < 0) remap[v] = nnv++;
        }
    }
    {
        float *np = (float *)malloc(sizeof(float) * 3 * (size_t)(nnv ? nnv : 1));
        float *nn = (float *)malloc(sizeof(float) * 3 * (size_t)(nnv ? nnv : 1));
        uint8_t *nc = (uint8_t *)malloc(3 * (size_t)(nnv ? nnv : 1));
        if (!np || !nn || !nc) { free(np); free(nn); free(nc); goto done; }
        for (int v = 0; v < nv; v++) if (remap[v] >= 0) {
            memcpy(&np[3 * remap[v]], &m->pos[3 * v], sizeof(float) * 3);
            memcpy(&nn[3 * remap[v]], &m->nrm[3 * v], sizeof(float) * 3);
            memcpy(&nc[3 * remap[v]], &m->rgb[3 * v], 3);
        }
        for (int t = 0; t < nt; t++) if (keep[t]) {
            for (int k = 0; k < 3; k++) m->idx[3 * nnt + k] = (uint32_t)remap[m->idx[3 * t + k]];
            nnt++;
        }
        free(m->pos); free(m->nrm); free(m->rgb);
        m->pos = np; m->nrm = nn; m->rgb = nc; m->nv = nnv; m->nt = nnt;
        if (nnt > 0) compute_normals(m);
    }
done:
    free(keep); free(area); free(fny); free(fcy); free(parent); free(carea); free(remap);
}

void lsf_mesh_free(LSMesh *m) {
    if (!m) return;
    free(m->pos); free(m->nrm); free(m->rgb); free(m->idx);
    memset(m, 0, sizeof(*m));
}
