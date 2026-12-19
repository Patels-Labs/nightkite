// SPDX-License-Identifier: Apache-2.0
// Draws the disk image's window: the icon's kite flies out of Nightkite to Applications, its ribbon trailing back.
//   node scripts/icon/dmg.mjs → Resources/dmg/background.tiff (1x and 2x; needs rsvg-convert)
// The icons' places are in Resources/dmg/DS_Store, which scripts/dmg-layout.sh writes: keep the two in step.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { drawKite, drawRibbon } from './kite.mjs';

const out = new URL('../../Resources/dmg/background.tiff', import.meta.url).pathname;
const W = 660, H = 420, app = [170, 190], folder = [490, 190];  // the icons' centres, 128 pt, from the top left
// Pale, whatever the Mac's appearance: Finder writes the icons' names in black over a picture.
const d = drawKite({ x: 362, y: 176, s: .145, a: 1.12, yaw: .3, pitch: -.12, puff: 1, flap: .3, t: .4 }, (p) => p), foot = d.P.B;
const curve = (p, n = 50) => Array.from({ length: n + 1 }, (_, i) => { const t = i / n, u = 1 - t; return [0, 1].map((k) => u * u * u * p[0][k] + 3 * u * u * t * p[1][k] + 3 * u * t * t * p[2][k] + t * t * t * p[3][k]); });
const r = drawRibbon(curve([foot, [foot[0] - 26, foot[1] + 22], [app[0] + 92, app[1] - 26], app]), (u) => 6.5 * Math.min(1, .35 + u * 8), (u) => .5 + u * 11);
const puffs = (y, rad, c, o, ph) => `<g fill="${c}" opacity="${o}">${Array.from({ length: 10 }, (_, i) => `<circle cx="${-40 + i * 82}" cy="${y + 12 * Math.sin(i * 1.7 + ph)}" r="${rad * (1 + .4 * Math.sin(i * 2.3 + ph))}"/>`).join('')}<rect y="${y}" width="${W}" height="${H}"/></g>`;
const svg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${W} ${H}" width="${W}" height="${H}"><defs><linearGradient id="s" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#D5E1FF"/><stop offset="1" stop-color="#F3F7FF"/></linearGradient>
<filter id="h" x="-30%" y="-30%" width="160%" height="170%"><feDropShadow dx="0" dy="4" stdDeviation="4" flood-color="#0D1F66" flood-opacity=".28"/></filter>
${d.panels.map((p) => `<linearGradient id="p${p.id}" gradientUnits="userSpaceOnUse" x1="${p.x1}" y1="${p.y1}" x2="${p.x2}" y2="${p.y2}"><stop offset="0" stop-color="${p.c0}"/><stop offset=".55" stop-color="${p.c1}"/><stop offset="1" stop-color="${p.c2}"/></linearGradient>`).join('')}</defs>
<rect width="${W}" height="${H}" fill="url(#s)"/>${puffs(338, 44, '#E6EEFF', 1, 0)}${puffs(388, 42, '#FFFFFF', .9, 2)}
<g filter="url(#h)"><path d="${r.back}" fill="#C92C56"/><path d="${r.front}" fill="#FF8A3C"/>${d.panels.map((p) => `<path d="${p.d}" fill="url(#p${p.id})" stroke="url(#p${p.id})" stroke-width="2" stroke-linejoin="round"/>`).join('')}<path d="${d.spars}" fill="none" stroke="#FFF1C9" stroke-opacity=".5" stroke-width=".9" stroke-linecap="round"/></g>
<text x="${W / 2}" y="362" text-anchor="middle" font-family="SF Pro Text, Helvetica Neue, sans-serif" font-weight="600" font-size="15" fill="#1A2B61">Drag Nightkite to Applications</text></svg>`;
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dmg-'));
for (const k of [1, 2]) execFileSync('rsvg-convert', ['-z', String(k), '-d', String(72 * k), '-p', String(72 * k), '-o', `${dir}/${k}.png`], { input: svg });
for (const k of [1, 2]) {
  execFileSync('sips', ['-s', 'format', 'tiff', '-s', 'formatOptions', 'lzw', `${dir}/${k}.png`, '--out', `${dir}/${k}.tiff`], { stdio: 'ignore' });
  execFileSync('sips', ['-s', 'dpiWidth', String(72 * k), '-s', 'dpiHeight', String(72 * k), `${dir}/${k}.tiff`], { stdio: 'ignore' });  // 2x is marked so
}
execFileSync('tiffutil', ['-cat', `${dir}/1.tiff`, `${dir}/2.tiff`, '-out', out], { stdio: 'ignore' });
fs.rmSync(dir, { recursive: true });
