// SPDX-License-Identifier: Apache-2.0
// Draws the app icons (Resources/*.icon): a cloth kite with a twisting ribbon, above clouds at night.
//   node scripts/icon/build.mjs        (needs rsvg-convert: brew install librsvg)
// Each has three pictures (clouds, kite, sky) and a set per appearance: dark is a deeper night; tinted and clear go by
// brightness alone, so there the kite is the light and the sky falls away.
import fs from 'node:fs';
import { execFileSync } from 'node:child_process';
import { drawKite, drawRibbon } from './kite.mjs';

const root = new URL('../../', import.meta.url).pathname;
const K = { x: 600, y: 415, s: 1.2, a: .56, yaw: .34, pitch: -.15, puff: 1, flap: .35, t: .4 };
const TAIL = [[350, 760], [420, 900], [250, 850], [90, 800], [70, 620], [190, 600], [290, 585], [290, 720], [190, 720]];
const bezier = (p, n = 60) => { const o = []; for (let g = 0; g + 3 < p.length; g += 3) for (let i = g ? 1 : 0; i <= n; i++) { const t = i / n, u = 1 - t; o.push([0, 1].map((k) => u * u * u * p[g][k] + 3 * u * u * t * p[g + 1][k] + 3 * u * t * t * p[g + 2][k] + t * t * t * p[g + 3][k])); } return o; };
const svg = (b) => `<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">${b}</svg>`;
const STARS = [[150, 190, 9], [300, 110, 6], [880, 620, 7], [120, 470, 6], [905, 150, 8]];

const grey = (c) => { const m = c.match(/\d+/g).map(Number), v = Math.round(105 + .59 * (.3 * m[0] + .59 * m[1] + .11 * m[2])); return `rgb(${v},${v},${v})`; };
function kite(mono) {
  const d = drawKite(K, (p) => p), tint = mono ? grey : (c) => c;
  const r = drawRibbon(bezier([d.P.B, ...TAIL]), (u) => 36 * (1 - .45 * u) * Math.min(1, .3 + u * 9), (u) => .5 + u * 10.5);
  return svg(`<defs>${d.panels.map((p) => `<linearGradient id="p${p.id}" gradientUnits="userSpaceOnUse" x1="${p.x1}" y1="${p.y1}" x2="${p.x2}" y2="${p.y2}"><stop offset="0" stop-color="${tint(p.c0)}"/><stop offset=".55" stop-color="${tint(p.c1)}"/><stop offset="1" stop-color="${tint(p.c2)}"/></linearGradient>`).join('')}</defs>`
    + `<path d="${r.back}" fill="${mono ? '#9A9A9A' : '#C92C56'}"/><path d="${r.front}" fill="${mono ? '#E0E0E0' : '#FF8A3C'}"/>`
    + d.panels.map((p) => `<path d="${p.d}" fill="url(#p${p.id})" stroke="url(#p${p.id})" stroke-width="16" stroke-linejoin="round"/>`).join('')
    + `<path d="${d.spars}" fill="none" stroke="#FFF1C9" stroke-opacity=".5" stroke-width="6.4" stroke-linecap="round"/>`);
}
const puffs = (y, c, o, ph, amp = 1) => `<g fill="${c}" opacity="${o}">${Array.from({ length: 9 }, (_, i) => `<circle cx="${-80 + i * 150 + ph}" cy="${y + 30 * Math.sin(i * 1.7 + ph)}" r="${(95 + 45 * Math.sin(i * 2.3 + ph)) * amp}"/>`).join('')}<rect x="-50" y="${y}" width="1150" height="600"/></g>`;
const blur = '<defs><filter id="b" x="-10%" y="-30%" width="120%" height="160%"><feGaussianBlur stdDeviation="5"/></filter></defs>';
const clouds = (s) => svg(`${blur}<g filter="url(#b)">${puffs(985, s.near, 1, 70, .9)}</g>`);
const sky = (s) => svg(`${blur}<defs><linearGradient id="s" x1="0" y1="0" x2=".25" y2="1">${s.sky.map((c, i) => `<stop offset="${i / (s.sky.length - 1)}" stop-color="${c}"/>`).join('')}</linearGradient><radialGradient id="g"><stop offset="0" stop-color="${s.glow}" stop-opacity="${s.lit ?? .75}"/><stop offset="1" stop-color="${s.glow}" stop-opacity="0"/></radialGradient></defs><rect width="1024" height="1024" fill="url(#s)"/><circle cx="590" cy="415" r="560" fill="url(#g)"/>${STARS.map(([x, y, r]) => `<circle cx="${x}" cy="${y}" r="${r}" fill="#fff" opacity="${s.stars ?? .8}"/>`).join('')}<g filter="url(#b)">${puffs(905, s.far, .6, 0)}</g>`);

const MONO = { sky: ['#000000', '#080808', '#181818'], glow: '#303030', far: '#3A3A3A', near: '#5C5C5C', stars: .45 };
const ICONS = {
  Nightkite: { light: { sky: ['#0A1250', '#1B3BC6', '#5B97FF'], glow: '#A9C8FF', far: '#7FA6FF', near: '#E3ECFF' },
    dark: { sky: ['#03061F', '#0B1A63', '#1E3F9E'], glow: '#5D86E8', lit: .5, far: '#3557B8', near: '#7C9BE6' } },
  NightkitePreview: { light: { sky: ['#150B4A', '#3A1FA0', '#7A3FD0'], glow: '#FF7BA8', far: '#8C6BE8', near: '#D2C2FF' },
    dark: { sky: ['#0A0426', '#22105F', '#4A2390'], glow: '#B4507E', lit: .5, far: '#5B40B0', near: '#8F78DB' } },
  NightkiteDev: { light: { sky: ['#101114', '#2A2D35', '#5A606E'], glow: '#A8AFBF', lit: .5, far: '#7C8392', near: '#D9DDE6' },
    dark: { sky: ['#050506', '#17191E', '#343842'], glow: '#6A7080', lit: .45, far: '#4A4F5B', near: '#868D9C' } },
};
for (const name in ICONS) {
  const dir = `${root}Resources/${name}.icon`;
  fs.rmSync(`${dir}/Assets`, { recursive: true, force: true }); fs.mkdirSync(`${dir}/Assets`, { recursive: true });
  const png = (file, s) => execFileSync('rsvg-convert', ['--unlimited', '-o', `${dir}/Assets/${file}.png`], { input: s });
  const { light, dark } = ICONS[name];
  png('kite', kite(false)); png('kite-mono', kite(true));
  for (const [suffix, s] of [['', light], ['-dark', dark], ['-mono', MONO]]) { png('clouds' + suffix, clouds(s)); png('sky' + suffix, sky(s)); }
  const layer = (n, hasDark) => ({ glass: false, 'image-name-specializations': [{ value: `${n}.png` }, ...(hasDark ? [{ appearance: 'dark', value: `${n}-dark.png` }] : []), { appearance: 'tinted', value: `${n}-mono.png` }], name: n });
  const group = (n, hasDark, shadow) => ({ layers: [layer(n, hasDark)], name: n, shadow: { kind: shadow ? 'neutral' : 'none', opacity: shadow }, specular: false, translucency: { enabled: false, value: 0 } });
  const rgb = (h) => 'srgb:' + [1, 3, 5].map((i) => (parseInt(h.slice(i, i + 2), 16) / 255).toFixed(5)).join(',') + ',1.00000';
  fs.writeFileSync(`${dir}/icon.json`, JSON.stringify({ fill: { solid: rgb(light.sky[1]) }, groups: [group('clouds', true, .2), group('kite', false, .5), group('sky', true, 0)], 'supported-platforms': { squares: 'shared' } }, null, 2) + '\n');
}
