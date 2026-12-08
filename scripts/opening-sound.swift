// Renders Loom's opening sound, in step with the light (Sources/Loom/Welcome/Weave.metal, Intro.swift):
//
//   swift scripts/opening-sound.swift /tmp/opening.wav
//   afconvert -f m4af -d aac -b 192000 /tmp/opening.wav Sources/Loom/Welcome/Opening.m4a
//
// Everything is synthesised here, nothing sampled, and kept soft: a warm low swell as the screen dims, a quiet pad
// as the warp unrolls, felt-mallet notes rising gently as the weft is laid (panned with the shuttle), and a warm
// low chord blooming as the window comes in, all rolled off above ~3 kHz and through a smooth hall. D major.
// Quiet on purpose: an interface sound, peak -14 dBFS.
import Foundation

let rate = 48_000.0
let length = 7.0
let count = Int(rate * length)
var left = [Double](repeating: 0, count: count)
var right = [Double](repeating: 0, count: count)

func hz(_ midi: Double) -> Double { 440 * pow(2, (midi - 69) / 12) }
func smooth(_ a: Double, _ b: Double, _ t: Double) -> Double {
    let x = min(1, max(0, (t - a) / (b - a)))
    return x * x * (3 - 2 * x)
}

/// Adds a voice from `start` to `end`: `sample(t, local)` gives its value, `pan` -1...1 (equal power).
func add(_ start: Double, _ end: Double, pan: Double = 0, _ sample: (Double, Double) -> Double) {
    let l = cos((pan + 1) * .pi / 4), r = sin((pan + 1) * .pi / 4)
    for i in max(0, Int(start * rate))..<min(count, Int(end * rate)) {
        let t = Double(i) / rate
        let v = sample(t, t - start)
        left[i] += v * l
        right[i] += v * r
    }
}

/// A soft tone: two slightly detuned sines (warmth, slow beating) and a touch of the octave.
func soft(_ f: Double, _ u: Double) -> Double {
    0.5 * (sin(2 * .pi * f * 0.9995 * u) + sin(2 * .pi * f * 1.0005 * u)) + 0.15 * sin(4 * .pi * f * u)
}

// Swell: a low D and A rising slowly out of nothing as the screen dims.
for (n, pan) in [(38.0, 0.0), (45, -0.2), (50, 0.2)] {
    add(0, 4.6, pan: pan) { t, u in
        let env = smooth(0, 1.8, t) * (1 - smooth(2.6, 4.6, t))
        return 0.05 * env * soft(hz(n), u)
    }
}

// Warp: a quiet pad (F#3, A3) joining as the threads unroll.
for (n, pan) in [(54.0, -0.3), (57, 0.3)] {
    add(0.5, 4.4, pan: pan) { t, u in
        let env = smooth(0.5, 1.8, t) * (1 - smooth(2.8, 4.4, t))
        return 0.025 * env * soft(hz(n), u)
    }
}

// Weft: a felt-mallet note per pair of rows, from the middle out (1.15-2.40 s, as the shader lays them), rising
// gently through the pentatonic, the shuttle flying left then right. Slow attack, almost no overtones.
let scale = [62.0, 64, 66, 69, 71, 74, 76, 78]
for (k, note) in scale.enumerated() {
    let start = 1.15 + 1.25 * Double(k) / Double(scale.count)
    let f = hz(note)
    add(start, start + 2.0, pan: k % 2 == 0 ? -0.35 : 0.35) { _, u in
        let attack = smooth(0, 0.025, u)
        let body = exp(-u * 2.2) * (sin(2 * .pi * f * u) + 0.08 * sin(4 * .pi * f * u) * exp(-u * 6))
        return 0.02 * attack * body
    }
}

// Bloom: D major add 9, low and warm, swelling as the window comes in (2.5-3.7 s), then a long, soft decay.
for (n, pan) in [(50.0, 0), (57, -0.25), (62, 0.25), (64, -0.15), (66, 0.15)] {
    add(2.4, length, pan: pan) { t, u in
        let env = smooth(2.4, 3.6, t) * exp(-max(0, t - 3.6) * 0.8)
        return 0.05 * env * soft(hz(n), u)
    }
}

// Rolled off above ~3 kHz (two one-pole low-passes): nothing bright, nothing sharp.
func lowpass(_ x: inout [Double]) {
    let a = 1 - exp(-2 * .pi * 3000 / rate)
    for _ in 0..<2 {
        var y = 0.0
        for i in 0..<x.count { y += a * (x[i] - y); x[i] = y }
    }
}
lowpass(&left)
lowpass(&right)

// A small hall: four combs and two all-passes per side (Schroeder), slightly different per side for width.
func hall(_ x: [Double], _ offsets: [Int]) -> [Double] {
    var out = [Double](repeating: 0, count: x.count)
    for (i, d) in [1557, 1617, 1491, 1422].enumerated() {
        let delay = d + offsets[i]
        var buf = [Double](repeating: 0, count: delay)
        var idx = 0, damp = 0.0
        for n in 0..<x.count {
            let y = buf[idx]
            damp = y * 0.45 + damp * 0.55
            buf[idx] = x[n] + damp * 0.8
            idx = (idx + 1) % delay
            out[n] += y * 0.25
        }
    }
    for d in [225, 556] {
        var buf = [Double](repeating: 0, count: d)
        var idx = 0
        for n in 0..<out.count {
            let b = buf[idx]
            let y = -out[n] + b
            buf[idx] = out[n] + b * 0.5
            idx = (idx + 1) % d
            out[n] = y
        }
    }
    return out
}
let wetL = hall(left, [0, 0, 0, 0]), wetR = hall(right, [23, 23, 23, 23])
for i in 0..<count {
    left[i] = left[i] * 0.8 + wetL[i] * 0.3
    right[i] = right[i] * 0.8 + wetR[i] * 0.3
}

// Fades at both ends, then a peak of -14 dBFS.
for i in 0..<count {
    let t = Double(i) / rate
    let g = min(1, t / 0.05) * (1 - smooth(length - 1.2, length, t))
    left[i] *= g
    right[i] *= g
}
let peak = max(left.map(abs).max()!, right.map(abs).max()!)
let gain = pow(10, -14.0 / 20) / peak

var data = Data()
func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + count * 4)); data.append(contentsOf: Array("WAVEfmt ".utf8))
put(UInt32(16)); put(UInt16(1)); put(UInt16(2)); put(UInt32(rate)); put(UInt32(rate * 4)); put(UInt16(4)); put(UInt16(16))
data.append(contentsOf: Array("data".utf8)); put(UInt32(count * 4))
for i in 0..<count {
    put(Int16(max(-1, min(1, left[i] * gain)) * 32767))
    put(Int16(max(-1, min(1, right[i] * gain)) * 32767))
}
try! data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print("peak before gain \(String(format: "%.3f", peak)), written \(CommandLine.arguments[1])")
