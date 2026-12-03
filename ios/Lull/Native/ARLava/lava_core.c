// See lava_core.h. Physics: double-density relaxation (Clavet et al.) with a temperature per particle;
// surface: the particles are splatted into a density grid and meshed with surface nets.
#include "lava_core.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>

#define HW 0.08f            // interaction radius, lamp units (sim units: h = 1)
#define PR 0.35f            // collision radius, sim units
#define MAXNB 256

// tuned settings (match lab/sim.js)
static const float RHO0 = 3.0f, K = 0.06f, KNEAR = 0.22f, ATTRACT = 0.1f;
static const float SIGMA = 0.08f, BETA = 0.03f, DAMP = 0.985f;
static const float BUOY = 0.018f, NEUTRAL = 0.6f;
static const float HEAT = 0.06f, HEATH = 0.15f, HEATR = 0.4f;
static const float COOL = 0.001f, COOLTOP = 0.06f, COOLFROM = 0.7f, AMB = 0.12f, COND = 0.002f;

// surface grid
#define CS 0.022f           // cell size (lamp units): fine enough that even small blobs come out round
#define KR 0.085f           // splat radius
#define ISO 1.1f            // surface level (a lone particle stays below it, so stray beads don't show)

struct LavaCore {
  int n; float h, S, HS;
  float *x, *y, *z, *px, *py, *pz, *vx, *vy, *vz, *T, *Tn;
  int GX, GY, GZ, NC;
  int *cellStart, *cursor, *cellIdx, *ci, *cj, *ck;
  int nb[MAXNB]; float nq[MAXNB], nx[MAXNB], ny[MAXNB], nz[MAXNB];
  uint32_t seed; float heatScale;
  int stirOn; float sx, sy, sdx, sdy, sr;
  // mesher
  int MX, MY, MZ; float y0, half;
  float *prof; int np; float maxR;     // the glass's shape (radius from bottom to top), or the classic taper
  float *F, *FT; int *cellV;
};

static float rnd(LavaCore *c) { c->seed = (uint32_t)(((uint64_t)c->seed * 16807u) % 2147483647u); return c->seed / 2147483647.0f; }
static float radius(const LavaCore *c, float yw) {
  if (c->np > 1) {
    float t = yw / c->h; t = t < 0 ? 0 : t > 1 ? 1 : t;
    float f = t * (c->np - 1); int i = (int)f; if (i >= c->np - 1) return c->prof[c->np - 1];
    float k = f - i; return c->prof[i] * (1 - k) + c->prof[i + 1] * k;
  }
  float t = 1.0f - yw / c->h; if (t < 0) t = 0; return 0.30f + 0.20f * powf(t, 1.1f);
}

LavaCore *lava_create(int n, float h, uint32_t seed) { return lava_create_shaped(n, h, seed, 0, 0); }

LavaCore *lava_create_shaped(int n, float h, uint32_t seed, const float *radii, int nr) {
  LavaCore *c = calloc(1, sizeof(LavaCore));
  c->maxR = 0.5f;
  if (radii && nr > 1) {
    c->prof = calloc(nr, sizeof(float)); c->np = nr; c->maxR = 0;
    for (int i = 0; i < nr; i++) { c->prof[i] = radii[i] < 0.06f ? 0.06f : radii[i]; if (c->prof[i] > c->maxR) c->maxR = c->prof[i]; }
  }
  c->n = n; c->h = h; c->S = 1.0f / HW; c->HS = h * c->S; c->seed = seed ? seed : 7; c->heatScale = 1;
  float **arr[] = { &c->x, &c->y, &c->z, &c->px, &c->py, &c->pz, &c->vx, &c->vy, &c->vz, &c->T, &c->Tn };
  for (int i = 0; i < 11; i++) *arr[i] = calloc(n, sizeof(float));
  c->GX = (int)ceilf((2 * c->maxR + 0.1f) * c->S) + 3; c->GZ = c->GX; c->GY = (int)ceilf(c->HS) + 3; c->NC = c->GX * c->GY * c->GZ;
  c->cellStart = calloc(c->NC + 1, sizeof(int)); c->cursor = calloc(c->NC + 1, sizeof(int));
  c->cellIdx = calloc(n, sizeof(int)); c->ci = calloc(n, sizeof(int)); c->cj = calloc(n, sizeof(int)); c->ck = calloc(n, sizeof(int));
  // one warm blob just lifting off; the rest is the pool on the coil
  float S = c->S; int i = 0, cnt = (int)(n * 0.06f);
  for (; i < cnt; i++) {
    float a, b, d; do { a = rnd(c) * 2 - 1; b = rnd(c) * 2 - 1; d = rnd(c) * 2 - 1; } while (a * a + b * b + d * d > 1);
    c->x[i] = (0.04f + a * 0.12f) * S; c->y[i] = (0.55f + b * 0.12f) * S; c->z[i] = d * 0.12f * S; c->T[i] = 0.95f;
  }
  for (; i < n; i++) {
    float yy = 0.02f + rnd(c) * 0.3f, r = radius(c, yy) * 0.92f * sqrtf(rnd(c)), a = rnd(c) * 6.2831853f;
    c->x[i] = cosf(a) * r * S; c->z[i] = sinf(a) * r * S; c->y[i] = yy * S; c->T[i] = 0.25f + rnd(c) * 0.2f;
  }
  // mesher grid
  c->half = c->maxR + KR + 0.04f;
  c->MX = (int)ceilf(2 * c->half / CS); c->MZ = c->MX; c->y0 = -0.06f; c->MY = (int)ceilf((h + 0.12f) / CS);
  size_t pts = (size_t)(c->MX + 1) * (c->MY + 1) * (c->MZ + 1);
  c->F = calloc(pts, sizeof(float)); c->FT = calloc(pts, sizeof(float));
  c->cellV = calloc((size_t)c->MX * c->MY * c->MZ, sizeof(int));
  return c;
}

void lava_destroy(LavaCore *c) {
  if (!c) return;
  float *arr[] = { c->x, c->y, c->z, c->px, c->py, c->pz, c->vx, c->vy, c->vz, c->T, c->Tn };
  for (int i = 0; i < 11; i++) free(arr[i]);
  free(c->cellStart); free(c->cursor); free(c->cellIdx); free(c->ci); free(c->cj); free(c->ck);
  free(c->F); free(c->FT); free(c->cellV); free(c->prof); free(c);
}

void lava_stir(LavaCore *c, float x, float y, float dx, float dy, float r) { c->stirOn = 1; c->sx = x; c->sy = y; c->sdx = dx; c->sdy = dy; c->sr = r; }
void lava_set_heat(LavaCore *c, float k) { c->heatScale = k; }

static void build_grid(LavaCore *c) {
  memset(c->cellStart, 0, sizeof(int) * (c->NC + 1));
  for (int i = 0; i < c->n; i++) {
    int a = (int)floorf(c->x[i] + c->GX / 2), b = (int)floorf(c->y[i]) + 1, d = (int)floorf(c->z[i] + c->GZ / 2);
    a = a < 0 ? 0 : a >= c->GX ? c->GX - 1 : a; b = b < 0 ? 0 : b >= c->GY ? c->GY - 1 : b; d = d < 0 ? 0 : d >= c->GZ ? c->GZ - 1 : d;
    c->ci[i] = a; c->cj[i] = b; c->ck[i] = d;
    c->cellStart[(a * c->GY + b) * c->GZ + d + 1]++;
  }
  for (int k = 0; k < c->NC; k++) c->cellStart[k + 1] += c->cellStart[k];
  memcpy(c->cursor, c->cellStart, sizeof(int) * (c->NC + 1));
  for (int i = 0; i < c->n; i++) c->cellIdx[c->cursor[(c->ci[i] * c->GY + c->cj[i]) * c->GZ + c->ck[i]]++] = i;
}

static int gather(LavaCore *c, int i) {
  int m = 0; float xi = c->x[i], yi = c->y[i], zi = c->z[i];
  int a0 = c->ci[i] > 0 ? c->ci[i] - 1 : 0, a1 = c->ci[i] < c->GX - 1 ? c->ci[i] + 1 : c->GX - 1;
  int b0 = c->cj[i] > 0 ? c->cj[i] - 1 : 0, b1 = c->cj[i] < c->GY - 1 ? c->cj[i] + 1 : c->GY - 1;
  int d0 = c->ck[i] > 0 ? c->ck[i] - 1 : 0, d1 = c->ck[i] < c->GZ - 1 ? c->ck[i] + 1 : c->GZ - 1;
  for (int a = a0; a <= a1; a++) for (int b = b0; b <= b1; b++) {
    int base = (a * c->GY + b) * c->GZ;
    for (int d = d0; d <= d1; d++) {
      int cc = base + d;
      for (int k = c->cellStart[cc], e = c->cellStart[cc + 1]; k < e; k++) {
        int j = c->cellIdx[k]; if (j == i) continue;
        float dx = c->x[j] - xi, dy = c->y[j] - yi, dz = c->z[j] - zi, d2 = dx * dx + dy * dy + dz * dz;
        if (d2 < 1 && d2 > 1e-9f && m < MAXNB) {
          float dd = sqrtf(d2);
          c->nb[m] = j; c->nq[m] = dd; c->nx[m] = dx / dd; c->ny[m] = dy / dd; c->nz[m] = dz / dd; m++;
        }
      }
    }
  }
  return m;
}

void lava_step(LavaCore *c) {
  int n = c->n; float S = c->S;
  for (int i = 0; i < n; i++) {
    c->vy[i] += BUOY * (c->T[i] - NEUTRAL);
    c->vx[i] *= DAMP; c->vy[i] *= DAMP; c->vz[i] *= DAMP;
  }
  if (c->stirOn) {
    float sx = c->sx * S, sy = c->sy * S, rr = c->sr * S, inv = 1 / (rr * rr);
    for (int i = 0; i < n; i++) {
      float dx = c->x[i] - sx, dy = c->y[i] - sy, d2 = dx * dx + dy * dy;
      if (d2 < rr * rr) { float f = 1 - d2 * inv; c->vx[i] += c->sdx * S * f * f; c->vy[i] += c->sdy * S * f * f; }
    }
    c->stirOn = 0;
  }
  build_grid(c);
  for (int i = 0; i < n; i++) {
    int m = gather(c, i);
    for (int k = 0; k < m; k++) {
      int j = c->nb[k]; if (j < i) continue;
      float u = (c->vx[i] - c->vx[j]) * c->nx[k] + (c->vy[i] - c->vy[j]) * c->ny[k] + (c->vz[i] - c->vz[j]) * c->nz[k];
      if (u > 0) {
        float I = 0.5f * (1 - c->nq[k]) * (SIGMA * u + BETA * u * u);
        c->vx[i] -= I * c->nx[k]; c->vy[i] -= I * c->ny[k]; c->vz[i] -= I * c->nz[k];
        c->vx[j] += I * c->nx[k]; c->vy[j] += I * c->ny[k]; c->vz[j] += I * c->nz[k];
      }
    }
  }
  for (int i = 0; i < n; i++) {
    c->px[i] = c->x[i]; c->py[i] = c->y[i]; c->pz[i] = c->z[i];
    c->x[i] += c->vx[i]; c->y[i] += c->vy[i]; c->z[i] += c->vz[i];
  }
  build_grid(c);
  for (int i = 0; i < n; i++) {
    int m = gather(c, i);
    float rho = 0, rhoN = 0, ts = 0, ws = 0;
    for (int k = 0; k < m; k++) { float q = 1 - c->nq[k]; rho += q * q; rhoN += q * q * q; ts += q * c->T[c->nb[k]]; ws += q; }
    float P = K * (rho - RHO0) * (rho < RHO0 ? ATTRACT : 1), PN = KNEAR * rhoN;
    float dx = 0, dy = 0, dz = 0;
    for (int k = 0; k < m; k++) {
      float q = 1 - c->nq[k], D = 0.5f * (P * q + PN * q * q); int j = c->nb[k];
      c->x[j] += D * c->nx[k]; c->y[j] += D * c->ny[k]; c->z[j] += D * c->nz[k];
      dx -= D * c->nx[k]; dy -= D * c->ny[k]; dz -= D * c->nz[k];
    }
    c->x[i] += dx; c->y[i] += dy; c->z[i] += dz;
    c->Tn[i] = ws > 0 ? c->T[i] + COND * (ts / ws - c->T[i]) : c->T[i];
  }
  float hz = HEATH * S, r0 = radius(c, 0) * S;
  for (int i = 0; i < n; i++) {
    float t = c->Tn[i];
    if (c->y[i] < hz) {
      float rr = sqrtf(c->x[i] * c->x[i] + c->z[i] * c->z[i]) / r0;
      float nearc = (1 - c->y[i] / hz) * fmaxf(0, 1 - rr / HEATR);
      t += HEAT * c->heatScale * nearc * (1.05f - t);
    }
    float up = c->y[i] / c->HS, tz = up < COOLFROM ? 0 : (up - COOLFROM) / (1 - COOLFROM);
    t -= (COOL + COOLTOP * tz * tz) * (t - AMB);
    c->T[i] = t < 0 ? 0 : t > 1 ? 1 : t;
  }
  for (int i = 0; i < n; i++) {
    if (c->y[i] < PR) c->y[i] = PR;
    if (c->y[i] > c->HS - PR) c->y[i] = c->HS - PR;
    float R = radius(c, c->y[i] / S) * S - PR, r2 = c->x[i] * c->x[i] + c->z[i] * c->z[i];
    if (r2 > R * R) { float s = R / sqrtf(r2); c->x[i] *= s; c->z[i] *= s; }
  }
  for (int i = 0; i < n; i++) { c->vx[i] = c->x[i] - c->px[i]; c->vy[i] = c->y[i] - c->py[i]; c->vz[i] = c->z[i] - c->pz[i]; }
}

// ---------- surface ----------
static const int EDGES[12][2] = { {0,1},{2,3},{4,5},{6,7},{0,2},{1,3},{4,6},{5,7},{0,4},{1,5},{2,6},{3,7} };

static int polygonize(LavaCore *c, float iso, float *verts, int maxVerts, uint32_t *indices, int maxIndices, int *outIndexCount);

int lava_mesh(LavaCore *c, float *verts, int maxVerts, uint32_t *indices, int maxIndices, int *outIndexCount) {
  const int MX = c->MX, MY = c->MY, MZ = c->MZ, PX = MX + 1, PY = MY + 1, PZ = MZ + 1;
  const float x0 = -c->half, y0 = c->y0, z0 = -c->half, inv = 1.0f / CS, kr2 = KR * KR;
  size_t pts = (size_t)PX * PY * PZ;
  memset(c->F, 0, pts * sizeof(float)); memset(c->FT, 0, pts * sizeof(float));
  const int reach = (int)ceilf(KR / CS);
  for (int p = 0; p < c->n; p++) {
    float wx = c->x[p] / c->S, wy = c->y[p] / c->S, wz = c->z[p] / c->S, t = c->T[p];
    int gi = (int)floorf((wx - x0) * inv), gj = (int)floorf((wy - y0) * inv), gk = (int)floorf((wz - z0) * inv);
    for (int k = gk - reach + 1; k <= gk + reach; k++) { if (k < 1 || k >= PZ - 1) continue; float dz = z0 + k * CS - wz;
      for (int j = gj - reach + 1; j <= gj + reach; j++) { if (j < 1 || j >= PY - 1) continue; float dy = y0 + j * CS - wy;
        for (int i = gi - reach + 1; i <= gi + reach; i++) { if (i < 1 || i >= PX - 1) continue; float dx = x0 + i * CS - wx;
          float d2 = dx * dx + dy * dy + dz * dz; if (d2 >= kr2) continue;
          float q = 1 - d2 / kr2, w = q * q * q; size_t g = (size_t)i + PX * ((size_t)j + PY * k);
          c->F[g] += w; c->FT[g] += w * t; } } }
  }
  return polygonize(c, ISO, verts, maxVerts, indices, maxIndices, outIndexCount);
}

// surface nets over the density grid in c->F (temperature-weighted in c->FT) at level iso
static int polygonize(LavaCore *c, float iso, float *verts, int maxVerts, uint32_t *indices, int maxIndices, int *outIndexCount) {
  const int MX = c->MX, MY = c->MY, MZ = c->MZ, PX = MX + 1, PY = MY + 1;
  const float x0 = -c->half, y0 = c->y0, z0 = -c->half;
  int nv = 0, ni = 0;
  for (int k = 0; k < MZ; k++) for (int j = 0; j < MY; j++) for (int i = 0; i < MX; i++) {
    size_t cell = (size_t)i + MX * ((size_t)j + MY * k);
    float v[8], vt[8]; int mask = 0;
    for (int q = 0; q < 8; q++) {
      size_t g = (size_t)(i + (q & 1)) + PX * ((size_t)(j + ((q >> 1) & 1)) + PY * (k + ((q >> 2) & 1)));
      v[q] = c->F[g]; vt[q] = c->FT[g]; if (v[q] > iso) mask |= 1 << q;
    }
    if (mask == 0 || mask == 255 || nv >= maxVerts) { c->cellV[cell] = -1; continue; }
    float ax = 0, ay = 0, az = 0; int cnt = 0;
    for (int e = 0; e < 12; e++) {
      int a = EDGES[e][0], b = EDGES[e][1];
      if (((mask >> a) & 1) == ((mask >> b) & 1)) continue;
      float tt = (iso - v[a]) / (v[b] - v[a]);
      ax += (a & 1) + tt * ((b & 1) - (a & 1));
      ay += ((a >> 1) & 1) + tt * (((b >> 1) & 1) - ((a >> 1) & 1));
      az += ((a >> 2) & 1) + tt * (((b >> 2) & 1) - ((a >> 2) & 1));
      cnt++;
    }
    ax /= cnt; ay /= cnt; az /= cnt;
    float gx = (v[1] - v[0]) + (v[3] - v[2]) + (v[5] - v[4]) + (v[7] - v[6]);
    float gy = (v[2] - v[0]) + (v[3] - v[1]) + (v[6] - v[4]) + (v[7] - v[5]);
    float gz = (v[4] - v[0]) + (v[5] - v[1]) + (v[6] - v[2]) + (v[7] - v[3]);
    float gl = sqrtf(gx * gx + gy * gy + gz * gz); if (gl < 1e-6f) gl = 1;
    float fs = 0, ts = 0; for (int q = 0; q < 8; q++) { fs += v[q]; ts += vt[q]; }
    float *o = verts + (size_t)nv * 8;
    o[0] = x0 + (i + ax) * CS; o[1] = y0 + (j + ay) * CS; o[2] = z0 + (k + az) * CS;
    o[3] = -gx / gl; o[4] = -gy / gl; o[5] = -gz / gl;
    o[6] = fs > 0 ? ts / fs : 0; o[7] = 0;
    c->cellV[cell] = nv++;
  }
  // faces: a quad across every grid edge the surface crosses
  const int step[3] = { 1, MX, MX * MY };
  for (int k = 1; k < MZ; k++) for (int j = 1; j < MY; j++) for (int i = 1; i < MX; i++) {
    size_t cell = (size_t)i + MX * ((size_t)j + MY * k);
    if (c->cellV[cell] < 0) continue;
    size_t g0 = (size_t)i + PX * ((size_t)j + PY * k);
    int in0 = c->F[g0] > iso;
    const size_t gstep[3] = { 1, (size_t)PX, (size_t)PX * PY };
    for (int a = 0; a < 3; a++) {
      int in1 = c->F[g0 + gstep[a]] > iso;
      if (in0 == in1) continue;
      int u = (a + 1) % 3, w = (a + 2) % 3;
      int c0 = c->cellV[cell], c1 = c->cellV[cell - step[u]], c2 = c->cellV[cell - step[u] - step[w]], c3 = c->cellV[cell - step[w]];
      if (c1 < 0 || c2 < 0 || c3 < 0 || ni + 6 > maxIndices) continue;
      if (in0) { indices[ni++] = c0; indices[ni++] = c1; indices[ni++] = c2; indices[ni++] = c0; indices[ni++] = c2; indices[ni++] = c3; }
      else     { indices[ni++] = c0; indices[ni++] = c2; indices[ni++] = c1; indices[ni++] = c0; indices[ni++] = c3; indices[ni++] = c2; }
    }
  }
  *outIndexCount = ni;
  return nv;
}

// The main lamp's own wax: n lobes (x, y, z, r, heat; lamp units), blended exactly like the lamp's shader
// (each lobe adds 2.646 (1 - d^2 / (3.61 r^2))^3; the surface is where the sum reaches 1).
int lava_mesh_balls(LavaCore *c, const float *balls, int n, float *verts, int maxVerts, uint32_t *indices, int maxIndices, int *outIndexCount) {
  const int PX = c->MX + 1, PY = c->MY + 1, PZ = c->MZ + 1;
  const float x0 = -c->half, y0 = c->y0, z0 = -c->half, inv = 1.0f / CS;
  memset(c->F, 0, (size_t)PX * PY * PZ * sizeof(float)); memset(c->FT, 0, (size_t)PX * PY * PZ * sizeof(float));
  for (int b = 0; b < n; b++) {
    const float *B = balls + b * 5; float bx = B[0], by = B[1], bz = B[2], r = B[3], ht = B[4];
    if (r <= 0) continue;
    float R2 = r * r * 3.61f, R = sqrtf(R2); int reach = (int)ceilf(R * inv) + 1;
    int gi = (int)floorf((bx - x0) * inv), gj = (int)floorf((by - y0) * inv), gk = (int)floorf((bz - z0) * inv);
    for (int k = gk - reach; k <= gk + reach; k++) { if (k < 1 || k >= PZ - 1) continue; float dz = z0 + k * CS - bz;
      for (int j = gj - reach; j <= gj + reach; j++) { if (j < 1 || j >= PY - 1) continue; float dy = y0 + j * CS - by;
        for (int i = gi - reach; i <= gi + reach; i++) { if (i < 1 || i >= PX - 1) continue; float dx = x0 + i * CS - bx;
          float d2 = dx * dx + dy * dy + dz * dz; if (d2 >= R2) continue;
          float q = 1 - d2 / R2, w = q * q * q * 2.646f; size_t g = (size_t)i + PX * ((size_t)j + PY * k);
          c->F[g] += w; c->FT[g] += w * ht; } } }
  }
  int nv = polygonize(c, 1.0f, verts, maxVerts, indices, maxIndices, outIndexCount);
  // The grid only roughs the surface out (a small blob spans a few cells and would look faceted).
  // We know the exact field, so pull every vertex onto the true surface and take its true normal: round, smooth wax.
  for (int v = 0; v < nv; v++) {
    float *o = verts + (size_t)v * 8, px = o[0], py = o[1], pz = o[2], gx = 0, gy = 0, gz = 0;
    for (int it = 0; it < 3; it++) {
      float f = 0; gx = gy = gz = 0;
      for (int b = 0; b < n; b++) {
        const float *B = balls + b * 5; float r = B[3]; if (r <= 0) continue;
        float R2 = r * r * 3.61f, dx = px - B[0], dy = py - B[1], dz = pz - B[2], d2 = dx * dx + dy * dy + dz * dz;
        if (d2 >= R2) continue;
        float q = 1 - d2 / R2, k = 2.646f * 3 * q * q * (-2.0f / R2);
        f += 2.646f * q * q * q; gx += k * dx; gy += k * dy; gz += k * dz;
      }
      float g2 = gx * gx + gy * gy + gz * gz; if (g2 < 1e-10f) break;
      float s = (f - 1.0f) / g2, sx = s * gx, sy = s * gy, sz = s * gz, sl = sqrtf(sx * sx + sy * sy + sz * sz);
      if (sl > CS) { float m = CS / sl; sx *= m; sy *= m; sz *= m; }   // never further than a cell
      px -= sx; py -= sy; pz -= sz;
      if (sl < 1e-4f) break;
    }
    float gl = sqrtf(gx * gx + gy * gy + gz * gz);
    o[0] = px; o[1] = py; o[2] = pz;
    if (gl > 1e-6f) { o[3] = -gx / gl; o[4] = -gy / gl; o[5] = -gz / gl; }
  }
  return nv;
}
