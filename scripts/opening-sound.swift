// Renders Loom's opening sound, in step with the light (Sources/Loom/Welcome/Weave.metal, Intro.swift):
//
//   swift scripts/opening-sound.swift /tmp/opening.wav
//   afconvert -f m4af -d aac -b 192000 /tmp/opening.wav Sources/Loom/Welcome/Opening.m4a
//
// Everything is synthesised here, nothing sampled: a low breath as the screen dims, airy strings as the warp
// unrolls, a rising harp pluck for each pair of weft rows (panned with the shuttle), a shimmer for the glint, and
// a warm chord that blooms as the window comes in, all through a small hall reverb. D major, pentatonic.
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

// Breath: soft filtered noise and a low D, swelling with the dimmer, giving way as the threads come.
var seed: UInt64 = 0x5EED
func noise() -> Double {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return Double(Int64(bitPattern: seed >> 1) % 2_000_000) / 1_000_000 - 1
}
var lp = 0.0
add(0, 2.2) { t, _ in
    lp += 0.02 * (noise() - lp)  // a gentle low-pass: wind, not hiss
    let env = smooth(0, 0.9, t) * (1 - smooth(1.0, 2.2, t))
    return env * (lp * 0.5 + 0.10 * sin(2 * .pi * hz(38) * t))
}

// The shuttle gathering: a quiet rising tone into the first thread.
add(0.2, 1.3) { t, u in
    let f = hz(74) * (1 + 0.5 * smooth(0, 0.9, u))
    return 0.04 * smooth(0.2, 0.7, t) * (1 - smooth(0.9, 1.3, t)) * sin(2 * .pi * f * u)
}

// Warp: airy strings, A4 and D5 with a slow vibrato, entering as the threads unroll.
for (n, pan) in [(69.0, -0.35), (74.0, 0.35), (78.0, 0)] {
    add(0.5, 4.2, pan: pan) { t, u in
        let vib = 1 + 0.003 * sin(2 * .pi * 5 * u)
        let env = smooth(0.5, 1.5, t) * (1 - smooth(2.6, 4.2, t))
        let f = hz(n) * vib
        return 0.035 * env * (sin(2 * .pi * f * u) + 0.3 * sin(4 * .pi * f * u))
    }
}

// Weft: a pluck per pair of rows, from the middle out (1.15-2.40 s, as the shader lays them), rising through the
// pentatonic, the shuttle flying left then right.
let scale = [62.0, 64, 66, 69, 71, 74, 76, 78, 81, 83, 86, 88]
for (k, note) in scale.enumerated() {
    let start = 1.15 + 1.25 * Double(k) / Double(scale.count)
    let f = hz(note)
    add(start, start + 1.6, pan: k % 2 == 0 ? -0.5 : 0.5) { _, u in
        let attack = min(1, u / 0.004)
        let body = exp(-u * 3.2) * (sin(2 * .pi * f * u) + 0.35 * sin(4 * .pi * f * u) * exp(-u * 4) + 0.12 * sin(6 * .pi * f * u) * exp(-u * 7))
        return 0.09 * attack * body
    }
}

// Glint: a high shimmer crossing left to right with the sweep (2.75-3.45 s).
for (n, d, pan) in [(98.0, 0.0, -0.6), (102.0, 0.07, 0.0), (105.0, 0.14, 0.6)] {
    add(2.7 + d, 3.9 + d, pan: pan) { t, u in
        let env = smooth(2.7 + d, 3.05 + d, t) * (1 - smooth(3.2 + d, 3.9 + d, t))
        return 0.018 * env * sin(2 * .pi * hz(n) * u) * (0.7 + 0.3 * sin(2 * .pi * 9 * u))
    }
}

// Bloom: D major add 9 swelling as the window comes in (2.5-3.7 s), then a long, soft decay.
for (n, pan) in [(50.0, 0), (57, -0.2), (62, 0.2), (64, -0.4), (66, 0.4), (69, 0)] {
    add(2.4, length, pan: pan) { t, u in
        let env = smooth(2.4, 3.4, t) * exp(-max(0, t - 3.4) * 0.9)
        let f = hz(n)
        return 0.05 * env * (sin(2 * .pi * f * u) + 0.25 * sin(4 * .pi * f * u + 0.3) + 0.08 * sin(6 * .pi * f * u))
    }
}

// A small hall: four combs and two all-passes per side (Schroeder), slightly different per side for width.
func hall(_ x: [Double], _ offsets: [Int]) -> [Double] {
    var out = [Double](repeating: 0, count: x.count)
    for (i, d) in [1557, 1617, 1491, 1422].enumerated() {
        let delay = d + offsets[i]
        var buf = [Double](repeating: 0, count: delay)
        var idx = 0, damp = 0.0
        for n in 0..<x.count {
            let y = buf[idx]
            damp = y * 0.7 + damp * 0.3
            buf[idx] = x[n] + damp * 0.84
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
    left[i] = left[i] * 0.75 + wetL[i] * 0.45
    right[i] = right[i] * 0.75 + wetR[i] * 0.45
}

// Fades at both ends, then a peak of -6 dBFS.
for i in 0..<count {
    let t = Double(i) / rate
    let g = min(1, t / 0.01) * (1 - smooth(length - 1.2, length, t))
    left[i] *= g
    right[i] *= g
}
let peak = max(left.map(abs).max()!, right.map(abs).max()!)
let gain = pow(10, -6.0 / 20) / peak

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
