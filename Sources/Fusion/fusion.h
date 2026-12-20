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

/* How far behind a seen surface (in voxels, 1 .. trunc) a frame may write. The full truncation distance makes thin
   parts (sheet metal, plates, guards) eat into their own far side; a short reach keeps both faces. */
void lsf_set_back_trunc(LSFusion *f, float voxels);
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

/* ---- photo detail (detail.c): fine surface shape from the sharp photos, guided by the LiDAR mesh ----
   The LiDAR measures a real point only every ~2 cm at arm's length. Photos resolve a fraction of a millimetre, but
   only where the surface has visible texture, and their absolute position drifts with small camera-pose errors.
   So the LiDAR mesh gives position and scale, photo matching adds the fine relief on top, and a vertex moves only
   where several photo pairs agree.

   Use, after lsf_extract + lsf_mesh_clean:
     lsf_mesh_subdivide(&mesh, 2, budget);              finer vertices to carry the detail
     r = lsf_refine_create(mesh.nv);
     for each reference photo (lsf_pick_neighbours chooses what to match it against):
         lsf_mesh_depth(...)      -> d0      where the LiDAR mesh is, seen from that photo (ow x oh grid)
         lsf_stereo_detail(...)   -> detail  depth correction per grid pixel, conf 1 where trusted
         lsf_refine_add(r, ...)              (one thread at a time)
     lsf_refine_apply(r, &mesh, ...);  lsf_refine_destroy(r);

   Images are 8-bit grey, all w x h, sensor orientation. k = {fx, fy, cx, cy} for those images.
   Poses are camera-to-world, 16 floats column-major, like lsf_integrate. */
typedef struct LSRefine LSRefine;

/* Splits every triangle in four, `levels` times, while the result stays within max_triangles. Returns levels done. */
int lsf_mesh_subdivide(LSMesh *m, int levels, int max_triangles);

/* Depth (metres along the optical axis, 0 = nothing) of the mesh seen by a camera, on an ow x oh grid with the
   given intrinsics for that grid. */
void lsf_mesh_depth(const LSMesh *m, int ow, int oh, float fx, float fy, float cx, float cy,
                    const float *cam_to_world, float *out);

/* Middle depth of a depth map from lsf_mesh_depth (0 if it shows almost nothing): how far the photo is from what it sees. */
float lsf_depth_median(const float *depth, int n);

/* For photo `ref` of n (poses = n * 16 floats), picks up to two photos to match against: similar view direction,
   sideways distance about a fifth of the distance to the point (cx, cy, cz) the photo looks at, from different
   sides. -1 = none. */
void lsf_pick_neighbours(const float *poses, int n, int ref, float cx, float cy, float cz, int *n1, int *n2);

/* Matches the reference photo against one or two neighbours around the depth d0 (ow x oh). Writes the depth
   correction in metres (+ = farther from the camera) with the slow drift removed over patches of about
   bias_window_m, and conf = 1 where the match is clear. Corrections beyond max_shift are not trusted.
   The second neighbour may be NULL. Returns how many grid pixels got a correction. */
int lsf_stereo_detail(const uint8_t *ref, int w, int h, int ref_stride,
                      float fx, float fy, float cx, float cy, const float *ref_cam_to_world,
                      const float *d0, int ow, int oh,
                      const uint8_t *n1, int n1_stride, const float *k1, const float *n1_cam_to_world,
                      const uint8_t *n2, int n2_stride, const float *k2, const float *n2_cam_to_world,
                      float max_shift, float bias_window_m, float *detail, uint8_t *conf);

LSRefine *lsf_refine_create(int nv);
void lsf_refine_destroy(LSRefine *r);
/* Adds one reference photo's corrections to the vertices it sees (grid intrinsics as for lsf_mesh_depth). */
int lsf_refine_add(LSRefine *r, const LSMesh *m, const float *d0, const float *detail, const uint8_t *conf,
                   int ow, int oh, float fx, float fy, float cx, float cy, const float *cam_to_world);
/* Moves each vertex along its normal by the average correction, if at least min_views photos saw it and they agree
   to within max_spread (metres). Returns how many vertices moved. */
int lsf_refine_apply(LSRefine *r, LSMesh *m, int min_views, float max_spread, float max_shift, int smooth_iters);

#ifdef __cplusplus
}
#endif
#endif
