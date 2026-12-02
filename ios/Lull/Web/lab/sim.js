/* Lull Lab: wax as a real fluid.
   ~1100 wax particles in a round, tapered bottle, simulated with double-density relaxation
   (Clavet et al., "Particle-based viscoelastic fluid simulation"): the wax holds together as blobs,
   necks, splits and merges on its own. Each particle carries a temperature: the coil heats the pool,
   heat spreads through touching wax, the top of the bottle cools it, and warm wax floats. */
(function (root) {
  function createSim(opt = {}) {
    const N = opt.n || 1100;
    const hW = opt.h || 0.08;               // interaction radius in world units (sim units: h = 1)
    const S = 1 / hW;
    const H = opt.H || 2.6;                 // bottle interior height (world)
    const HS = H * S;
    const radius = y => 0.30 + 0.20 * Math.pow(Math.max(0, 1 - y / H), 1.1);   // world radius at world height
    const P = Object.assign({
      rho0: 3.0, k: 0.06, kNear: 0.22,      // pressure: push apart above rho0
      attract: 0.1,                         // stickiness below rho0, as a share of k (lower = blobs pinch off sooner)
      sigma: 0.08, beta: 0.03,              // viscosity
      damp: 0.985,                          // drag from the surrounding liquid
      buoy: 0.018,                          // lift per unit of temperature above neutral
      neutral: 0.6,
      heat: 0.06, heatH: 0.15, heatR: 0.4,  // coil heating (rate, zone height in world, share of the floor radius it reaches)
      cool: 0.001, coolTop: 0.06, coolFrom: 0.7,  amb: 0.12,   // slow cooling everywhere + strong cooling above coolFrom (share of height)
      cond: 0.002,                          // heat sharing between touching wax
    }, opt.params || {});

    const x = new Float32Array(N), y = new Float32Array(N), z = new Float32Array(N);
    const px = new Float32Array(N), py = new Float32Array(N), pz = new Float32Array(N);
    const vx = new Float32Array(N), vy = new Float32Array(N), vz = new Float32Array(N);
    const T = new Float32Array(N), Tn = new Float32Array(N);
    const pr = 0.35;                        // collision radius (sim units)

    // spatial grid, cell = h
    const GX = Math.ceil(1.1 * S) + 3, GZ = GX, GY = Math.ceil(HS) + 3;
    const NC = GX * GY * GZ;
    const cellStart = new Int32Array(NC + 1), cursor = new Int32Array(NC + 1), cellIdx = new Int32Array(N);
    const ci = new Int32Array(N), cj = new Int32Array(N), ck = new Int32Array(N);
    const nb = new Int32Array(256), nq = new Float32Array(256), nx = new Float32Array(256), ny = new Float32Array(256), nz = new Float32Array(256);

    let seed = opt.seed || 7;
    const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;

    // start: a warm pool on the coil plus a few blobs already on their way
    function init() {
      const blobs = [
        { y: 0.55, x: 0.04, z: 0.0, r: 0.12, n: 0.06, t: 0.95 },  // one warm blob just lifting off; the rest settles in the pool
      ];
      let i = 0;
      for (const b of blobs) {
        const cnt = Math.round(N * b.n);
        for (let c = 0; c < cnt && i < N; c++, i++) {
          let a, bb, cc; do { a = rnd() * 2 - 1; bb = rnd() * 2 - 1; cc = rnd() * 2 - 1; } while (a * a + bb * bb + cc * cc > 1);
          x[i] = (b.x + a * b.r) * S; y[i] = (b.y + bb * b.r) * S; z[i] = (b.z + cc * b.r) * S; T[i] = b.t;
        }
      }
      for (; i < N; i++) {                   // pool
        const yy = 0.02 + rnd() * 0.3, r = radius(yy) * 0.92 * Math.sqrt(rnd()), a = rnd() * Math.PI * 2;
        x[i] = Math.cos(a) * r * S; z[i] = Math.sin(a) * r * S; y[i] = yy * S; T[i] = 0.25 + rnd() * 0.2;
      }
      vx.fill(0); vy.fill(0); vz.fill(0);
    }

    function buildGrid() {
      cellStart.fill(0);
      for (let i = 0; i < N; i++) {
        let a = Math.floor(x[i] + GX / 2), b = Math.floor(y[i]) + 1, c = Math.floor(z[i] + GZ / 2);
        a = a < 0 ? 0 : a >= GX ? GX - 1 : a; b = b < 0 ? 0 : b >= GY ? GY - 1 : b; c = c < 0 ? 0 : c >= GZ ? GZ - 1 : c;
        ci[i] = a; cj[i] = b; ck[i] = c;
        cellStart[(a * GY + b) * GZ + c + 1]++;
      }
      for (let c = 0; c < NC; c++) cellStart[c + 1] += cellStart[c];
      cursor.set(cellStart);
      for (let i = 0; i < N; i++) cellIdx[cursor[(ci[i] * GY + cj[i]) * GZ + ck[i]]++] = i;
    }

    // gather neighbours of i within h into nb/nq/n*, returns count
    function gather(i) {
      let m = 0; const xi = x[i], yi = y[i], zi = z[i];
      const a0 = Math.max(0, ci[i] - 1), a1 = Math.min(GX - 1, ci[i] + 1);
      const b0 = Math.max(0, cj[i] - 1), b1 = Math.min(GY - 1, cj[i] + 1);
      const c0 = Math.max(0, ck[i] - 1), c1 = Math.min(GZ - 1, ck[i] + 1);
      for (let a = a0; a <= a1; a++) for (let b = b0; b <= b1; b++) {
        const base = (a * GY + b) * GZ;
        for (let c = c0; c <= c1; c++) {
          const cc = base + c;
          for (let k = cellStart[cc], e = cellStart[cc + 1]; k < e; k++) {
            const j = cellIdx[k]; if (j === i) continue;
            const dx = x[j] - xi, dy = y[j] - yi, dz = z[j] - zi;
            const d2 = dx * dx + dy * dy + dz * dz;
            if (d2 < 1 && d2 > 1e-9 && m < 256) {
              const d = Math.sqrt(d2);
              nb[m] = j; nq[m] = d; nx[m] = dx / d; ny[m] = dy / d; nz[m] = dz / d; m++;
            }
          }
        }
      }
      return m;
    }

    let stir = null;                         // {x,y,dx,dy,r} in world units, applied once
    let heatScale = 1;

    function step() {
      // 1. forces: buoyancy from temperature, drag, touch
      for (let i = 0; i < N; i++) {
        vy[i] += P.buoy * (T[i] - P.neutral);
        vx[i] *= P.damp; vy[i] *= P.damp; vz[i] *= P.damp;
      }
      if (stir) {
        const sx = stir.x * S, sy = stir.y * S, rr = stir.r * S, inv = 1 / (rr * rr);
        for (let i = 0; i < N; i++) {
          const dx = x[i] - sx, dy = y[i] - sy, d2 = dx * dx + dy * dy;
          if (d2 < rr * rr) { const f = 1 - d2 * inv; vx[i] += stir.dx * S * f * f; vy[i] += stir.dy * S * f * f; }
        }
        stir = null;
      }
      // 2. viscosity (pairwise, approaching pairs only)
      buildGrid();
      for (let i = 0; i < N; i++) {
        const m = gather(i);
        for (let k = 0; k < m; k++) {
          const j = nb[k]; if (j < i) continue;
          const u = (vx[i] - vx[j]) * nx[k] + (vy[i] - vy[j]) * ny[k] + (vz[i] - vz[j]) * nz[k];
          if (u > 0) {
            const I = 0.5 * (1 - nq[k]) * (P.sigma * u + P.beta * u * u);
            vx[i] -= I * nx[k]; vy[i] -= I * ny[k]; vz[i] -= I * nz[k];
            vx[j] += I * nx[k]; vy[j] += I * ny[k]; vz[j] += I * nz[k];
          }
        }
      }
      // 3. advance
      for (let i = 0; i < N; i++) {
        px[i] = x[i]; py[i] = y[i]; pz[i] = z[i];
        x[i] += vx[i]; y[i] += vy[i]; z[i] += vz[i];
      }
      // 4. double density relaxation + heat sharing
      buildGrid();
      for (let i = 0; i < N; i++) {
        const m = gather(i);
        let rho = 0, rhoN = 0, ts = 0, ws = 0;
        for (let k = 0; k < m; k++) { const q = 1 - nq[k]; rho += q * q; rhoN += q * q * q; ts += q * T[nb[k]]; ws += q; }
        const Pp = P.k * (rho - P.rho0) * (rho < P.rho0 ? P.attract : 1), Pn = P.kNear * rhoN;
        let dx = 0, dy = 0, dz = 0;
        for (let k = 0; k < m; k++) {
          const q = 1 - nq[k], D = 0.5 * (Pp * q + Pn * q * q), j = nb[k];
          x[j] += D * nx[k]; y[j] += D * ny[k]; z[j] += D * nz[k];
          dx -= D * nx[k]; dy -= D * ny[k]; dz -= D * nz[k];
        }
        x[i] += dx; y[i] += dy; z[i] += dz;
        Tn[i] = ws > 0 ? T[i] + P.cond * (ts / ws - T[i]) : T[i];
      }
      // 5. heat: the coil warms the pool, the liquid cools everything, most of all near the top
      const hz = P.heatH * S;
      for (let i = 0; i < N; i++) {
        let t = Tn[i];
        if (y[i] < hz) {
          const rr = Math.sqrt(x[i] * x[i] + z[i] * z[i]) / (radius(0) * S);
          const near = (1 - y[i] / hz) * Math.max(0, 1 - rr / P.heatR);
          t += P.heat * heatScale * near * (1.05 - t);
        }
        const up = y[i] / HS, topZone = up < P.coolFrom ? 0 : (up - P.coolFrom) / (1 - P.coolFrom);
        t -= (P.cool + P.coolTop * topZone * topZone) * (t - P.amb);
        T[i] = t < 0 ? 0 : t > 1 ? 1 : t;
      }
      // 6. walls: round, tapered bottle
      for (let i = 0; i < N; i++) {
        if (y[i] < pr) y[i] = pr;
        if (y[i] > HS - pr) y[i] = HS - pr;
        const R = radius(y[i] / S) * S - pr, r2 = x[i] * x[i] + z[i] * z[i];
        if (r2 > R * R) { const s = R / Math.sqrt(r2); x[i] *= s; z[i] *= s; }
      }
      // 7. velocity from movement
      for (let i = 0; i < N; i++) {
        vx[i] = x[i] - px[i]; vy[i] = y[i] - py[i]; vz[i] = z[i] - pz[i];
      }
    }

    // world-space x, y, z, temperature for the renderer
    function pack(out) {
      for (let i = 0; i < N; i++) { out[i * 4] = x[i] / S; out[i * 4 + 1] = y[i] / S; out[i * 4 + 2] = z[i] / S; out[i * 4 + 3] = T[i]; }
      return out;
    }

    init();
    return {
      N, H, radius, step, pack, P,
      stir(wx, wy, dx, dy, r) { stir = { x: wx, y: wy, dx, dy, r }; },
      setHeat(v) { heatScale = v; },
      arrays: { x, y, z, vx, vy, vz, T, S },
    };
  }
  if (typeof module !== "undefined") module.exports = { createSim };
  else root.LullSim = { createSim };
})(this);
