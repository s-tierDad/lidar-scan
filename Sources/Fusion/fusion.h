/* LiDAR depth fusion core for LiDAR Scan.
   Sparse truncated-signed-distance volume (8x8x8 voxel blocks in a hash table), fed with raw
   ARKit sceneDepth frames; marching cubes turns it into a mesh. Plain C so it can be built and
   tested off-device (pc/test_fusion.py) and called from Swift through the bridging header.
   All calls for one LSFusion must come from one thread/queue. */
#ifndef LS_FUSION_H
#define LS_FUSION_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct LSFusion LSFusion;

typedef struct {
    float *pos;        /* 3 * nv, metres, world space */
    float *nrm;        /* 3 * nv, unit, pointing out of the surface */
    uint8_t *rgb;      /* 3 * nv */
    uint32_t *idx;     /* 3 * nt */
    int32_t nv, nt;
    int32_t has_support;   /* 1 if a bench / ground plane was found and removed by lsf_mesh_clean */
    float support_y;
} LSMesh;

/* voxel_m: voxel edge (e.g. 0.004). trunc_voxels: truncation in voxels (3-4).
   ref_dist_m: distance at which one observation has weight 1. max_blocks: memory cap (8.2 KB each). */
LSFusion *lsf_create(float voxel_m, float trunc_voxels, float ref_dist_m, int max_blocks);
void lsf_destroy(LSFusion *f);

/* Only space within `radius` of the centre is reconstructed. Must be set before integrating. */
void lsf_set_bounds(LSFusion *f, float cx, float cy, float cz, float radius);

/* One depth frame.
   depth: float32 metres, dw x dh, row stride in bytes. conf: ARKit confidence 0/1/2 or NULL.
   luma / cbcr: camera image planes (full-range 4:2:0 bi-planar) or NULL for no colour.
   fx, fy, cx, cy: intrinsics scaled to the depth map's pixel grid.
   cam_to_world: 16 floats, column-major, ARKit camera space (x right, y up, looking down -z).
   Returns the number of voxels updated. */
int lsf_integrate(LSFusion *f,
                  const float *depth, int dw, int dh, int depth_stride,
                  const uint8_t *conf, int conf_stride,
                  const uint8_t *luma, int lw, int lh, int luma_stride,
                  const uint8_t *cbcr, int cbcr_stride,
                  float fx, float fy, float cx, float cy,
                  const float *cam_to_world, int min_conf, float max_depth);

int lsf_block_count(const LSFusion *f);
int lsf_frame_count(const LSFusion *f);

/* Marching cubes over every cell whose 8 corners have weight >= min_weight. Returns triangle count. */
int lsf_extract(LSFusion *f, float min_weight, LSMesh *out);

/* Keeps triangles within `radius` of the centre; optionally removes the flat surface the subject
   stands on (largest horizontal, upward-facing area below the centre) and everything under it;
   drops loose fragments smaller than min_island_area (m^2). */
void lsf_mesh_clean(LSMesh *m, float cx, float cy, float cz, float radius,
                    int remove_support, float support_tol, float min_support_area,
                    float min_island_area);

void lsf_mesh_free(LSMesh *m);

#ifdef __cplusplus
}
#endif
#endif
