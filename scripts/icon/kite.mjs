// SPDX-License-Identifier: Apache-2.0
// A cloth kite in 3D: four panels over a bowed frame, lit, with a twisting ribbon. Units: the icon's 1024.
const clamp = (x, a = 0, b = 1) => Math.max(a, Math.min(b, x));
const smooth = (a, b, t) => { const x = clamp((t - a) / (b - a)); return x * x * (3 - 2 * x); };
const lerp = (a, b, k) => a + (b - a) * k;
const hex = (h) => [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16));
const ramp = (stops, k) => { const f = clamp(k) * (stops.length - 1), i = Math.min(stops.length - 2, Math.floor(f)); const a = hex(stops[i]), b = hex(stops[i + 1]); return 'rgb(' + a.map((v, j) => Math.round(lerp(v, b[j], f - i))).join(',') + ')'; };
const WARM = ['#A81E5A', '#D93350', '#F5553A', '#FF7F32', '#FFB03E', '#FFDF7E'];
const V = { T: [0, -285, -10], R: [232, -80, -70], B: [0, 335, -30], L: [-232, -80, -70], O: [0, -80, 62] };
// k: x, y, s(cale), a (in-plane turn), yaw, pitch, puff (how full of wind), t (flutter clock), flap (its size)
function drawKite(k, view) {
  const cy = Math.cos(k.yaw), sy = Math.sin(k.yaw), cp = Math.cos(k.pitch), sp = Math.sin(k.pitch), ca = Math.cos(k.a), sa = Math.sin(k.a);
  const turn = ([x, y, z]) => { const x1 = x * cy + z * sy, z1 = -x * sy + z * cy; return [x1, y * cp - z1 * sp, y * sp + z1 * cp]; };
  const put = (p) => { const [x, y, z] = turn(p), f = 1500 / (1500 - z) * k.s; return view([k.x + (x * ca - y * sa) * f, k.y + (x * sa + y * ca) * f]); };
  const mid = (a, b, w = .5) => [0, 1, 2].map((i) => lerp(a[i], b[i], w));
  const fl = (ph, amp = 1) => Math.sin(k.t * 10 + ph) * k.flap * amp;
  const v = { ...V, O: [0, -80, 62 * k.puff] };
  v.L = [v.L[0], v.L[1] + fl(0, 8), v.L[2] + fl(0, 26)]; v.R = [v.R[0], v.R[1] + fl(1.4, 8), v.R[2] + fl(1.4, 26)]; v.B = [fl(2.2, 10), v.B[1], v.B[2] + fl(2.2, 20)];
  // Free edges bow in between the spars and ripple; spars and spine belly out with the wind.
  const edge = (a, b, pull, ph) => { const m = mid(a, b); return [lerp(m[0], v.O[0], pull), lerp(m[1], v.O[1], pull) + fl(ph, 9), m[2] + 40 * k.puff + fl(ph, 30)]; };
  const spar = (a, b, z) => { const m = mid(a, b); return [m[0], m[1], m[2] + z * k.puff]; };
  const C = { TR: edge(v.T, v.R, .13, .7), RB: edge(v.R, v.B, .17, 2), BL: edge(v.B, v.L, .17, 3.1), LT: edge(v.L, v.T, .13, 4), OT: spar(v.O, v.T, 18), OR: spar(v.O, v.R, 30), OB: spar(v.O, v.B, 46), OL: spar(v.O, v.L, 30) };
  const P = {}; for (const n in v) P[n] = put(v[n]); const Q = {}; for (const n in C) Q[n] = put(C[n]);
  const s = (p) => p[0].toFixed(1) + ' ' + p[1].toFixed(1);
  const light = (() => { const l = [-.45, -.62, .64], n = Math.hypot(...l); return l.map((x) => x / n); })();
  const shade = (a, b, c) => { const A = turn(a), B = turn(b), D = turn(c), e = [0, 1, 2].map((i) => B[i] - A[i]), f = [0, 1, 2].map((i) => D[i] - A[i]); let n = [e[1] * f[2] - e[2] * f[1], e[2] * f[0] - e[0] * f[2], e[0] * f[1] - e[1] * f[0]]; const m = Math.hypot(...n) || 1; n = n.map((x) => x / m); if (n[2] < 0) n = n.map((x) => -x); const r = [n[0] * ca - n[1] * sa, n[0] * sa + n[1] * ca, n[2]]; return r[0] * light[0] + r[1] * light[1] + r[2] * light[2]; };
  const panel = (id, a, b, ab, oa, ob, base) => {
    const l = base + (shade(v.O, v[a], v[b]) - .6) * .6, far = Q[ab];
    return { id, d: `M${s(P.O)}Q${s(Q[oa])} ${s(P[a])}Q${s(Q[ab])} ${s(P[b])}Q${s(Q[ob])} ${s(P.O)}Z`, x1: P.O[0], y1: P.O[1], x2: far[0], y2: far[1], c0: ramp(WARM, l + .2), c1: ramp(WARM, l), c2: ramp(WARM, l - .16) };
  };
  return { P, panels: [panel('a', 'L', 'T', 'LT', 'OL', 'OT', .92), panel('b', 'T', 'R', 'TR', 'OT', 'OR', .74), panel('c', 'R', 'B', 'RB', 'OR', 'OB', .34), panel('d', 'B', 'L', 'BL', 'OB', 'OL', .56)],
    spars: `M${s(P.T)}Q${s(Q.OT)} ${s(P.O)}Q${s(Q.OB)} ${s(P.B)}M${s(P.L)}Q${s(Q.OL)} ${s(P.O)}Q${s(Q.OR)} ${s(P.R)}` };
}
// The ribbon: pts in pixels, w(u) half-width, twist(u) its turn; front and back as two paths, back first.
function drawRibbon(pts, w, twist) {
  // Rounded between the points: Catmull-Rom, four steps each.
  if (pts.length < 40) { const q = []; for (let i = 0; i < pts.length - 1; i++) { const [A, B, C, D] = [pts[Math.max(0, i - 1)], pts[i], pts[i + 1], pts[Math.min(pts.length - 1, i + 2)]]; for (let j = 0; j < 4; j++) { const t = j / 4; q.push([0, 1].map((k) => .5 * (2 * B[k] + (C[k] - A[k]) * t + (2 * A[k] - 5 * B[k] + 4 * C[k] - D[k]) * t * t + (3 * B[k] - A[k] - 3 * C[k] + D[k]) * t * t * t))); } } q.push(pts[pts.length - 1]); pts = q; }
  const N = pts.length - 1, e = pts.map((p, i) => { const a = pts[Math.max(0, i - 1)], b = pts[Math.min(N, i + 1)], dx = b[0] - a[0], dy = b[1] - a[1], n = Math.hypot(dx, dy) || 1, c = Math.cos(twist(i / N)), h = w(i / N) * (Math.abs(c) * .86 + .14); return { f: c >= 0, l: [p[0] - dy / n * h, p[1] + dx / n * h], r: [p[0] + dy / n * h, p[1] - dx / n * h] }; });
  const out = ['', '']; const s = (p) => p[0].toFixed(1) + ' ' + p[1].toFixed(1);
  for (let i = 0; i < N;) { let j = i + 1; while (j < N && e[j].f === e[i].f) j++; const a = e.slice(i, j + 1); out[e[i].f ? 0 : 1] += 'M' + a.map((q) => s(q.l)).concat(a.map((q) => s(q.r)).reverse()).join('L') + 'Z'; i = j; }
  return { front: out[0], back: out[1] };
}
export { drawKite, drawRibbon, lerp };
