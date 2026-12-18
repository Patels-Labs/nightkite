// SPDX-License-Identifier: Apache-2.0
// Renders Loom's opening sound, in step with the threads (Sources/Loom/Welcome/Intro.swift):
//
//   swift scripts/opening-sound.swift /tmp/opening.wav
//   afconvert -f m4af -d aac -b 192000 /tmp/opening.wav Sources/Loom/Welcome/Opening.m4a
//
// Everything is synthesised here, nothing sampled: warm, bright and soft, never dark. A cue per thing on screen,
// at Intro's times: a warm major pad breathing in as the screen dims; a soft chime as each pale warp unrolls (0.6,
// 1.2, 1.8 s) and each weft flies across (2.4, 3.0, 3.6 s), climbing D major's pentatonic, the orange one highest;
// a gentle major chord, chimed together, as all six pull taut (5.0 s); and an airy D major 9 blooming as the window
// comes in, ringing out into the welcome. No drones, no noise, nothing bent. Quiet on purpose: peak -14 dBFS.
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

/// A soft chime: a round sine with a quiet octave and twelfth that fade first, a gentle attack and a long ring.
func chime(_ f: Double, _ u: Double, ring: Double = 1.6) -> Double {
    let attack = smooth(0, 0.02, u)
    return attack * exp(-u * ring) * (sin(2 * .pi * f * u) + 0.25 * sin(4 * .pi * f * u) * exp(-u * 3) + 0.08 * sin(6 * .pi * f * u) * exp(-u * 6))
}

// Pad: a warm D major (D4, F#4, A4) breathing in as the screen dims, under everything until the bloom takes over.
for (n, pan) in [(62.0, 0.0), (66, -0.3), (69, 0.3)] {
    add(0, cinch + 1.5, pan: at(pan)) { t, u in
        let env = smooth(0, 2.4, t) * (1 - smooth(cinch, cinch + 1.5, t))
        return 0.018 * env * soft(hz(n), u)
    }
}

// Threads: a chime each, climbing D major's pentatonic: warps D5, E5, F#5 (centre, left, right), panned where
// they fall; wefts A5, B5 and the orange D6, each drifting across with its shuttle.
let threads: [(Double, Double, (Double) -> Double, Double)] = [
    (0.6, 74, at(0), 0.030), (1.2, 76, at(-0.45), 0.030), (1.8, 78, at(0.45), 0.030),
    (2.4, 81, { u in -0.6 + 1.2 * min(1, u / 1.2) }, 0.026),
    (3.0, 83, { u in 0.6 - 1.2 * min(1, u / 1.2) }, 0.026),
    (3.6, 86, { u in -0.6 + 1.2 * min(1, u / 1.2) }, 0.028),
]
for (start, n, pan, gain) in threads {
    add(start, start + 3.5, pan: pan) { _, u in gain * chime(hz(n), u) }
}

// The cinch: the threads' notes struck together as one soft major chord, warm underneath (D3, A3), bright on top.
for (n, pan, gain) in [(50.0, 0.0, 0.05), (57, -0.2, 0.035), (66, 0.2, 0.03), (69, -0.35, 0.026), (74, 0.35, 0.024), (78, 0, 0.018)] {
    add(cinch, cinch + 4.5, pan: at(pan)) { _, u in gain * chime(hz(n), u, ring: 1.1) }
}

// Bloom: an airy D major 9 (D3, A3, E4, F#4, C#5) swelling in as the light spreads and the window comes in,
// then a long, slow fade into the welcome.
for (n, pan) in [(50.0, 0), (57, -0.25), (64, 0.25), (66, -0.15), (73, 0.15)] {
    add(cinch + 0.2, length, pan: at(pan)) { t, u in
        let env = smooth(cinch + 0.2, cinch + 1.6, t) * exp(-max(0, t - (cinch + 1.6)) * 0.6)
        return 0.03 * env * soft(hz(n), u)
    }
}

// Rolled off above ~4.5 kHz (two one-pole low-passes): nothing bright, nothing sharp.
func lowpass(_ x: inout [Double]) {
    let a = 1 - exp(-2 * .pi * 4500 / rate)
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
