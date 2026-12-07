# Builds the Loom app icon as Icon Composer packages: Loom.icon, Loom Preview.icon, Loom Dev.icon.
# Layers are flat 1024x1024 SVGs; Icon Composer adds the glass, light and shadow.
# Run: python3 build.py   (needs uv; uses the compose-app-icon skill to validate and pack)
import json, os, subprocess, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SKILL = os.path.expanduser('~/.claude/skills/compose-app-icon/scripts')
C, W, A, B = (342, 512, 682), 124, 222, 802          # thread centres, width, start, end (same as the canvas Weave)

def svg(body):
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">{body}</svg>'

def bar_v(c): return f'<rect x="{c-W/2}" y="{A}" width="{W}" height="{B-A}" rx="{W/2}"/>'
def bar_h(r): return f'<rect x="{A}" y="{r-W/2}" width="{B-A}" height="{W}" rx="{W/2}"/>'

LAYERS = {
    # front to back: where a warp passes over a weft, a piece of the warp sits on top
    'warp-over.svg': svg('<g fill="#CBD9FF">' + ''.join(
        f'<rect x="{c-W/2}" y="{r-W/2-1}" width="{W}" height="{W+2}"/>'
        for i, c in enumerate(C) for j, r in enumerate(C) if (i + j) % 2 == 0) + '</g>'),
    'weft-agent.svg': svg(f'<g fill="#FF7A2E">{bar_h(C[1])}</g>'),
    'wefts.svg': svg(f'<g fill="#fff">{bar_h(C[0])}{bar_h(C[2])}</g>'),
    'warps.svg': svg(f'<g fill="#CBD9FF">{"".join(bar_v(c) for c in C)}</g>'),
    # blueprint grid: 9 columns across the 1024 canvas (Icon Composer fills it edge to edge), so 8 full cells and a half cell cut by each edge.
    # Lines run the full canvas; Icon Composer clips them to the icon shape.
    'grid.svg': svg('<g stroke="#fff" stroke-width="3">' + ''.join(
        f'<path d="M{p:.1f} 0V1024"/><path d="M0 {p:.1f}H1024"/>'
        for p in (1024/9 * (k + .5) for k in range(9))) + '</g>'),
}

def rgb(h, a=1): return 'srgb:' + ','.join(f'{int(h[i:i+2], 16)/255:.5f}' for i in (1, 3, 5)) + f',{a:.5f}'

CHANNELS = {   # name: (light body, dark body, agent thread); solid bodies, like Zed's and Radian's
    'Loom':         ('#2A5EF5', '#101B3A', '#FF7A2E'),
    'Loom Preview': ('#F58A24', '#2E1B0B', '#2F5BFF'),
    'Loom Dev':     ('#2A2E37', '#0F1114', '#FF7A2E'),
}

def doc(body, dark, agent):
    layer = lambda n, **k: {'name': n.split('.')[0], 'image-name': n, **k}
    return {
        'fill-specializations': [{'value': {'solid': rgb(body)}}, {'appearance': 'dark', 'value': {'solid': rgb(dark)}}],
        'groups': [
            {'name': 'Threads', 'lighting': 'combined', 'specular': False,   # flat, lit as one piece: no per-piece edges
             'shadow': {'kind': 'neutral', 'opacity': 0.35}, 'translucency': {'enabled': False, 'value': 0},
             'position': {'scale': 1.18, 'translation-in-points': [0, 0]},
             'layers': [layer('warp-over.svg', glass=False),
                        layer('weft-agent.svg', glass=False, fill={'solid': rgb(agent)}),
                        layer('wefts.svg', glass=False),
                        layer('warps.svg', glass=False)]},
            {'name': 'Grid', 'shadow': {'kind': 'none', 'opacity': 0}, 'translucency': {'enabled': False, 'value': 0},
             'layers': [layer('grid.svg', glass=False, opacity=0.25)]},
        ],
        'supported-platforms': {'squares': 'shared'},
    }

if __name__ == '__main__':
    tmp = tempfile.mkdtemp()
    os.makedirs(os.path.join(HERE, 'layers'), exist_ok=True)
    for n, s in LAYERS.items():
        open(os.path.join(HERE, 'layers', n), 'w').write(s)
    for name, (body, dark, agent) in CHANNELS.items():
        j = os.path.join(tmp, name + '.json')
        json.dump(doc(body, dark, agent), open(j, 'w'))
        assets = sum((['--asset', f'{n}={os.path.join(HERE, "layers", n)}'] for n in LAYERS), [])
        subprocess.run(['uv', 'run', 'python', 'create_icon.py', '--output', os.path.join(HERE, name + '.icon'), '--icon', j, '--force', *assets], cwd=SKILL, check=True)
        subprocess.run(['uv', 'run', 'python', 'validate_icon.py', os.path.join(HERE, name + '.icon')], cwd=SKILL, check=True)
    # The app uses these copies (project.yml): Debug → LoomDev, Release → Loom, preview builds → LoomPreview.
    import shutil
    res = os.path.join(HERE, '..', '..', 'Resources')
    for name in CHANNELS:
        dst = os.path.join(res, name.replace(' ', '') + '.icon')
        shutil.rmtree(dst, ignore_errors=True)
        shutil.copytree(os.path.join(HERE, name + '.icon'), dst)
