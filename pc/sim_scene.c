/* Test scene for pc/test_detail.py: exact shapes with fine relief (ribs, bosses, grooves) that a LiDAR cannot resolve,
   a renderer for depth frames and textured photos, and a model of what the phone's LiDAR depth map loses.
   Bench top is y = 0. Units: metres. Build: gcc -O3 -ffast-math -shared -fPIC sim_scene.c -lm */
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static inline float sd_box(float x, float y, float z, float cx, float cy, float cz, float hx, float hy, float hz) {
    float qx = fabsf(x - cx) - hx, qy = fabsf(y - cy) - hy, qz = fabsf(z - cz) - hz;
    float ox = qx > 0 ? qx : 0, oy = qy > 0 ? qy : 0, oz = qz > 0 ? qz : 0;
    float in = fmaxf(qx, fmaxf(qy, qz));
    return sqrtf(ox * ox + oy * oy + oz * oz) + (in < 0 ? in : 0);
}
/* cylinder along y */
static inline float sd_cyl_y(float x, float y, float z, float cx, float cy, float cz, float r, float hh) {
    float dr = sqrtf((x - cx) * (x - cx) + (z - cz) * (z - cz)) - r, dy = fabsf(y - cy) - hh;
    float o0 = dr > 0 ? dr : 0, o1 = dy > 0 ? dy : 0, in = fmaxf(dr, dy);
    return sqrtf(o0 * o0 + o1 * o1) + (in < 0 ? in : 0);
}
/* cylinder along z */
static inline float sd_cyl_z(float x, float y, float z, float cx, float cy, float cz, float r, float hh) {
    float dr = sqrtf((x - cx) * (x - cx) + (y - cy) * (y - cy)) - r, dz = fabsf(z - cz) - hh;
    float o0 = dr > 0 ? dr : 0, o1 = dz > 0 ? dz : 0, in = fmaxf(dr, dz);
    return sqrtf(o0 * o0 + o1 * o1) + (in < 0 ? in : 0);
}

/* which == 0 box, 1 cylinder, 2 ball, 3 plate */
static float sd_part(int which, float x, float y, float z, int relief) {
    float d;
    switch (which) {
    case 0:
        d = sd_box(x, y, z, 0, 0.05f, 0, 0.10f, 0.05f, 0.075f);
        if (relief) {
            for (int k = 0; k < 2; k++)                                        /* two ribs on top: 6 mm wide, 2 mm tall */
                d = fminf(d, sd_box(x, y, z, -0.06f, 0.101f, 0.045f + 0.017f * (float)k, 0.03f, 0.001f, 0.003f));
            d = fminf(d, sd_cyl_y(x, y, z, 0.05f, 0.102f, 0.03f, 0.008f, 0.002f));       /* bolt-head boss: 16 mm across, 4 mm tall */
            d = fmaxf(d, -sd_box(x, y, z, 0.05f, 0.10f, -0.04f, 0.03f, 0.0015f, 0.004f)); /* groove on top: 8 mm wide, 1.5 mm deep */
            d = fminf(d, sd_cyl_z(x, y, z, -0.045f, 0.055f, 0.0765f, 0.011f, 0.0015f));   /* round boss on the front: 3 mm tall */
            for (int k = 0; k < 3; k++)                                        /* raised bars on the front: 8 mm wide, 1.5 mm tall */
                d = fminf(d, sd_box(x, y, z, 0.01f + 0.02f * (float)k, 0.062f, 0.07575f, 0.004f, 0.014f, 0.00075f));
            d = fmaxf(d, -sd_box(x, y, z, 0.03f, 0.028f, 0.075f, 0.04f, 0.003f, 0.002f)); /* slot on the front: 6 mm wide, 2 mm deep */
        }
        return d;
    case 1:
        d = sd_cyl_y(x, y, z, 0.20f, 0.09f, 0.06f, 0.045f, 0.09f);
        if (relief) {
            d = fminf(d, sd_cyl_y(x, y, z, 0.20f, 0.125f, 0.06f, 0.047f, 0.004f));        /* raised band: 2 mm proud, 8 mm tall */
            float rad = sqrtf((x - 0.20f) * (x - 0.20f) + (z - 0.06f) * (z - 0.06f));
            float groove = fmaxf(fabsf(y - 0.06f) - 0.003f, 0.0435f - rad);               /* ring groove: 6 mm wide, 1.5 mm deep */
            d = fmaxf(d, -groove);
        }
        return d;
    case 2: {
        float dx = x + 0.02f, dy = y - 0.145f;
        return sqrtf(dx * dx + dy * dy + z * z) - 0.05f;
    }
    default:
        d = sd_box(x, y, z, -0.20f, 0.075f, -0.05f, 0.004f, 0.075f, 0.09f);
        if (relief)
            for (int k = 0; k < 3; k++)                                        /* engraved slots: 5 mm wide, 1.2 mm deep */
                d = fmaxf(d, -sd_box(x, y, z, -0.196f, 0.08f, -0.09f + 0.035f * (float)k, 0.0012f, 0.05f, 0.0025f));
        return d;
    }
}

float sim_sdf(float x, float y, float z, int relief, int bench) {
    float d = fminf(fminf(sd_part(0, x, y, z, relief), sd_part(1, x, y, z, relief)), fminf(sd_part(2, x, y, z, relief), sd_part(3, x, y, z, relief)));
    return bench ? fminf(d, y) : d;
}

void sim_sdf_many(const float *p, int n, int relief, int bench, float *out) {
    for (int i = 0; i < n; i++) out[i] = sim_sdf(p[3 * i], p[3 * i + 1], p[3 * i + 2], relief, bench);
}

/* nearest part of each point: 0 box, 1 cylinder, 2 ball, 3 plate, 4 bench */
void sim_part_many(const float *p, int n, uint8_t *out) {
    for (int i = 0; i < n; i++) {
        float best = p[3 * i + 1]; int w = 4;
        for (int k = 0; k < 4; k++) { float d = sd_part(k, p[3 * i], p[3 * i + 1], p[3 * i + 2], 1); if (d < best) { best = d; w = k; } }
        out[i] = (uint8_t)w;
    }
}

/* ---- paint: smooth random speckle at two sizes ---- */
static inline float hash3(int x, int y, int z) {
    uint32_t h = (uint32_t)x * 374761393u + (uint32_t)y * 668265263u + (uint32_t)z * 2147483647u;
    h = (h ^ (h >> 13)) * 1274126177u; h ^= h >> 16;
    return (float)(h & 0xffffff) / 16777215.0f;
}
static float vnoise(float x, float y, float z) {
    float fx = floorf(x), fy = floorf(y), fz = floorf(z);
    int ix = (int)fx, iy = (int)fy, iz = (int)fz;
    float tx = x - fx, ty = y - fy, tz = z - fz;
    tx = tx * tx * (3 - 2 * tx); ty = ty * ty * (3 - 2 * ty); tz = tz * tz * (3 - 2 * tz);
    float acc = 0;
    for (int k = 0; k < 8; k++) {
        int dx = k & 1, dy = (k >> 1) & 1, dz = (k >> 2) & 1;
        acc += hash3(ix + dx, iy + dy, iz + dz) * (dx ? tx : 1 - tx) * (dy ? ty : 1 - ty) * (dz ? tz : 1 - tz);
    }
    return acc;
}

/* texture_amp scales the speckle on every part; the ball always has none (plain paint), the plate has a third */
static float albedo(float x, float y, float z, float texture_amp) {
    float best = y; int w = 4;
    for (int k = 0; k < 4; k++) { float d = sd_part(k, x, y, z, 1); if (d < best) { best = d; w = k; } }
    float amp = texture_amp * (w == 2 ? 0.0f : (w == 3 ? 0.33f : (w == 4 ? 0.6f : 1.0f)));
    float n = 0.6f * (vnoise(x / 0.0028f, y / 0.0028f, z / 0.0028f) - 0.5f) + 0.4f * (vnoise(x / 0.011f + 7, y / 0.011f + 3, z / 0.011f + 5) - 0.5f);
    return 0.52f + 0.5f * amp * n;
}

/* Camera: x right, y up, looks down -z; c2w column-major. Writes depth along the optical axis (0 = nothing) and,
   if gray != NULL, an 8-bit picture: paint x simple daylight shading. */
void sim_render(const float *m, int w, int h, float fx, float fy, float cx, float cy, int relief,
                float texture_amp, float *depth, uint8_t *gray) {
    const int cw = (w + 3) / 4, ch = (h + 3) / 4;
    float *ct = (float *)malloc(sizeof(float) * (size_t)cw * ch);
    const float ox = m[12], oy = m[13], oz = m[14];
    for (int pass = 0; pass < 2; pass++) {
        int pw = pass ? w : cw, ph = pass ? h : ch;
        float sx = (float)w / (float)pw, sy = (float)h / (float)ph;
        for (int j = 0; j < ph; j++) for (int i = 0; i < pw; i++) {
            float dxc = (((float)i + 0.5f) * sx - cx) / fx, dyc = -(((float)j + 0.5f) * sy - cy) / fy, dzc = -1;
            float len = sqrtf(dxc * dxc + dyc * dyc + 1);
            float dx = (m[0] * dxc + m[4] * dyc + m[8] * dzc) / len, dy = (m[1] * dxc + m[5] * dyc + m[9] * dzc) / len, dz = (m[2] * dxc + m[6] * dyc + m[10] * dzc) / len;
            float t = 0.05f; int steps = 80;
            if (pass) {
                int ci = i / 4, cj = j / 4; float tmin = 1e9f;
                for (int b = -1; b <= 1; b++) for (int a = -1; a <= 1; a++) {
                    int xx = ci + a, yy = cj + b;
                    if (xx < 0 || yy < 0 || xx >= cw || yy >= ch) continue;
                    if (ct[yy * cw + xx] < tmin) tmin = ct[yy * cw + xx];
                }
                t = tmin - 0.004f; if (t < 0.05f) t = 0.05f;
                steps = 48;
            }
            float d = 0;
            for (int s = 0; s < steps; s++) {
                d = sim_sdf(ox + dx * t, oy + dy * t, oz + dz * t, relief, 1);
                t += d;
                if (fabsf(d) < 2e-5f || t > 6) break;
            }
            if (!pass) { ct[j * cw + i] = t > 6 ? 6 : t; continue; }
            int hit = fabsf(d) < 5e-4f && t < 6;
            depth[j * w + i] = hit ? t / len : 0;
            if (!gray) continue;
            if (!hit) { gray[j * w + i] = 20; continue; }
            float px = ox + dx * t, py = oy + dy * t, pz = oz + dz * t, e = 2e-4f;
            float nx = sim_sdf(px + e, py, pz, relief, 1) - sim_sdf(px - e, py, pz, relief, 1);
            float ny = sim_sdf(px, py + e, pz, relief, 1) - sim_sdf(px, py - e, pz, relief, 1);
            float nz = sim_sdf(px, py, pz + e, relief, 1) - sim_sdf(px, py, pz - e, relief, 1);
            float nl = sqrtf(nx * nx + ny * ny + nz * nz) + 1e-12f;
            float lam = (nx * 0.35f + ny * 0.8f + nz * 0.5f) / nl / 1.0062f;
            float shade = 0.42f + 0.58f * (lam > 0 ? lam : 0);
            float v = 255.0f * albedo(px, py, pz, texture_amp) * shade * 1.25f;
            gray[j * w + i] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v + 0.5f));
        }
    }
    free(ct);
}

/* What the phone's depth map loses: the laser dots are ~2 cm apart at arm's length and the rest is filled in, so
   relief smaller than that is smoothed away. Blur each pixel with its neighbours (sigma in pixels) unless they are
   across a real depth step (more than `gate` metres away). */
void sim_lidar_blur(const float *z, int w, int h, float sigma, float gate, float *out) {
    int r = (int)(sigma * 2.5f + 0.5f);
    float *k = (float *)malloc(sizeof(float) * (size_t)(2 * r + 1) * (2 * r + 1));
    for (int b = -r; b <= r; b++) for (int a = -r; a <= r; a++) k[(b + r) * (2 * r + 1) + a + r] = expf(-(float)(a * a + b * b) / (2 * sigma * sigma));
    for (int j = 0; j < h; j++) for (int i = 0; i < w; i++) {
        float c = z[j * w + i];
        if (!(c > 0)) { out[j * w + i] = 0; continue; }
        float acc = 0, ws = 0;
        for (int b = -r; b <= r; b++) for (int a = -r; a <= r; a++) {
            int x = i + a, y = j + b;
            if (x < 0 || y < 0 || x >= w || y >= h) continue;
            float v = z[y * w + x];
            if (!(v > 0) || fabsf(v - c) > gate) continue;
            float wt = k[(b + r) * (2 * r + 1) + a + r];
            acc += wt * v; ws += wt;
        }
        out[j * w + i] = acc / ws;
    }
    free(k);
}
