// Renders Loom's opening sound, in step with the threads (Sources/Loom/Welcome/Intro.swift):
//
//   swift scripts/opening-sound.swift /tmp/opening.wav
//   afconvert -f m4af -d aac -b 192000 /tmp/opening.wav Sources/Loom/Welcome/Opening.m4a
//
// Everything is synthesised here, nothing sampled, and kept soft. A cue per thing on screen, at Intro's times:
// a low swell as the screen dims; a bowed tone as each pale warp unrolls (0.6, 1.2, 1.8 s); a felt mallet that
// flies across with each weft (2.4, 3.0, 3.6 s; the orange one a fifth higher); a breath of tension, then one soft,
// deep pluck as all six pull taut (5.0 s); and a warm chord blooming as the window comes in, ringing out into the
// welcome. D major, rolled off above ~3 kHz, through a smooth hall. Quiet on purpose: peak -14 dBFS.
import Foundation

let rate = 48_000.0
let length = 11.0
let count = Int(rate * length)
var left = [Double](repeating: 0, count: count)
var right = [Double](repeating: 0, count: count)

func hz(_ midi: Double) -> Double { 440 * pow(2, (midi - 69) / 12) }
func smooth(_ a: Double, _ b: Double, _ t: Double) -> Double {
    let x = min(1, max(0, (t - a) / (b - a)))
    return x * x * (3 - 2 * x)
}

/// Adds a voice from `start` to `end`: `sample(t, local)` gives its value, `pan(local)` -1...1 (equal power).
func add(_ start: Double, _ end: Double, pan: @escaping (Double) -> Double = { _ in 0 }, _ sample: (Double, Double) -> Double) {
    for i in max(0, Int(start * rate))..<min(count, Int(end * rate)) {
        let t = Double(i) / rate
        let p = pan(t - start)
        let v = sample(t, t - start)
        left[i] += v * cos((p + 1) * .pi / 4)
        right[i] += v * sin((p + 1) * .pi / 4)
    }
}
func at(_ p: Double) -> (Double) -> Double { { _ in p } }

/// A soft tone: two slightly detuned sines (warmth, slow beating) and a touch of the octave.
func soft(_ f: Double, _ u: Double) -> Double {
    0.5 * (sin(2 * .pi * f * 0.9995 * u) + sin(2 * .pi * f * 1.0005 * u)) + 0.15 * sin(4 * .pi * f * u)
}

let cinch = 5.0

// Swell: a low D and A rising slowly out of nothing as the screen dims, holding under the weaving.
for (n, pan) in [(38.0, 0.0), (45, -0.2), (50, 0.2)] {
    add(0, 7.0, pan: at(pan)) { t, u in
        let env = smooth(0, 2.0, t) * (1 - smooth(cinch + 0.2, 7.0, t))
        return 0.045 * env * soft(hz(n), u)
    }
}

// Warps: a bowed tone as each unrolls (centre, left, right), swelling in over its fall and holding, panned with it.
for (start, n, pan) in [(0.6, 57.0, 0.0), (1.2, 54, -0.45), (1.8, 62, 0.45)] {
    add(start, cinch + 0.6, pan: at(pan)) { t, u in
        let env = smooth(start, start + 1.2, t) * (1 - smooth(cinch - 0.3, cinch + 0.6, t))
        let vibrato = 1 + 0.002 * sin(2 * .pi * 4.5 * u) * smooth(0.6, 1.5, u)
        return 0.022 * env * soft(hz(n) * vibrato, u)
    }
}

// Wefts: a felt mallet that flies across with each shuttle (top from the left, bottom from the right, the orange
// from the left, a fifth up and a touch brighter), its echo trailing the thread.
for (start, n, dir, gain) in [(2.4, 66.0, 1.0, 0.016), (3.0, 69, -1.0, 0.016), (3.6, 76, 1.0, 0.022)] {
    let f = hz(n)
    add(start, start + 2.6, pan: { u in dir * (-0.7 + 1.4 * min(1, u / 1.2)) }) { _, u in
        let attack = smooth(0, 0.03, u)
        let body = exp(-u * 1.9) * (sin(2 * .pi * f * u) + 0.12 * sin(4 * .pi * f * u) * exp(-u * 5))
        return gain * attack * body
    }
}

// Tension: a quiet rising breath (filtered noise) into the cinch, cut as the threads pull taut.
var seed: UInt64 = 7
var noise = 0.0
add(cinch - 0.9, cinch + 0.05) { t, _ in
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    let white = Double(Int64(bitPattern: seed >> 1)) / Double(Int64.max) - 0.5
    noise += 0.06 * (white - noise)
    return 0.05 * smooth(cinch - 0.9, cinch - 0.05, t) * (1 - smooth(cinch - 0.02, cinch + 0.05, t)) * noise
}

// The cinch: one soft, deep pluck, its pitch settling as the threads do, with a quiet octave above.
add(cinch, cinch + 3.0) { _, u in
    let attack = smooth(0, 0.012, u)
    let f = hz(38) * (1 + 0.06 * exp(-u * 18))
    let body = exp(-u * 2.4) * (sin(2 * .pi * f * u) + 0.35 * sin(4 * .pi * f * u) * exp(-u * 4))
    return 0.17 * attack * body
}

// Bloom: D major add 9, low and warm, swelling as the light spreads and the window comes in, then a long decay
// into the welcome.
for (n, pan) in [(50.0, 0), (57, -0.25), (62, 0.25), (64, -0.15), (66, 0.15), (69, 0)] {
    add(cinch + 0.3, length, pan: at(pan)) { t, u in
        let env = smooth(cinch + 0.3, cinch + 1.5, t) * exp(-max(0, t - (cinch + 1.5)) * 0.75)
        return 0.042 * env * soft(hz(n), u)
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
