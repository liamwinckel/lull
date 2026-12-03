// Lava for the AR lamp: wax as a particle fluid (the same physics as lab/sim.js) and a smooth 3D surface built from it.
// Written in C so it stays fast in debug builds too (see GCC_OPTIMIZATION_LEVEL in project.yml).
#ifndef LAVA_CORE_H
#define LAVA_CORE_H
#include <stdint.h>

typedef struct LavaCore LavaCore;

/// n wax particles in a bottle of height h (lamp units; the bottle's radius tapers from 0.5 at the bottom to 0.3 at the top).
LavaCore *lava_create(int n, float h, uint32_t seed);
/// Same, in a glass of any shape: nr radii (lamp units) evenly from the bottom (y = 0) to the top (y = h).
LavaCore *lava_create_shaped(int n, float h, uint32_t seed, const float *radii, int nr);
void lava_destroy(LavaCore *c);
/// one physics step (the physics were tuned at 120 steps per second; fewer per second is calm slow motion)
void lava_step(LavaCore *c);
/// push wax near (x, y) by (dx, dy), lamp units, within radius r; applied on the next step
void lava_stir(LavaCore *c, float x, float y, float dx, float dy, float r);
/// how strongly the coil heats (1 = normal)
void lava_set_heat(LavaCore *c, float k);

/// Builds the wax surface. Writes interleaved vertices (position xyz, normal xyz, temperature, pad = 8 floats)
/// and triangle indices in bottle space (y = 0 at the bottom of the glass).
/// Returns the vertex count; *outIndexCount gets the index count. Stops cleanly if the buffers fill.
int lava_mesh(LavaCore *c, float *verts, int maxVerts, uint32_t *indices, int maxIndices, int *outIndexCount);

/// The wax from explicit lobes: n × (x, y, z, r, heat) in lamp units. Same output as lava_mesh.
int lava_mesh_balls(LavaCore *c, const float *balls, int n, float *verts, int maxVerts, uint32_t *indices, int maxIndices, int *outIndexCount);

#endif
