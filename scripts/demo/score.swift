// SPDX-License-Identifier: Apache-2.0
// score <cursor.log> <out.wav> <start> <end> <endCard> <bedIn>: the walkthrough's bed, in the opening sound's key and voice.
// Times are source (take) seconds; the file starts at <start>. A warm D major pad taking over as the opening sound
// fades (Dmaj9, Bm11, Gmaj9, Asus), a soft chime on every click, and a bloom on the end card.
import Foundation

let a = CommandLine.arguments
let start = Double(a[3])!, end = Double(a[4])!, endCard = Double(a[5])!
let rate = 48_000.0
let length = end - start
let count = Int(rate * length)
var left = [Double](repeating: 0, count: count), right = [Double](repeating: 0, count: count)
let downs = try! String(contentsOfFile: a[1], encoding: .utf8).split(separator: "\n").compactMap { l -> Double? in
    // Only the bottom-right buttons (Get Started, Continue, Start Using Nightkite) chime.
    let f = l.split(separator: " "); return f[3] == "down" && Double(f[1])! > 1400 && Double(f[2])! > 900 ? Double(f[0])! : nil
}

func hz(_ m: Double) -> Double { 440 * pow(2, (m - 69) / 12) }
func smooth(_ a: Double, _ b: Double, _ t: Double) -> Double { let x = min(1, max(0, (t - a) / (b - a))); return x * x * (3 - 2 * x) }
/// Adds a voice from `s` to `e` (source seconds): `f(t, u)` with u the time since `s`; `pan` -1...1.
func add(_ s: Double, _ e: Double, pan: Double = 0, _ f: (Double, Double) -> Double) {
    for i in max(0, Int((s - start) * rate))..<min(count, Int((e - start) * rate)) {
        let t = start + Double(i) / rate, v = f(t, t - s)
        left[i] += v * cos((pan + 1) * .pi / 4); right[i] += v * sin((pan + 1) * .pi / 4)
    }
}
func soft(_ f: Double, _ u: Double) -> Double { 0.5 * (sin(2 * .pi * f * 0.9995 * u) + sin(2 * .pi * f * 1.0005 * u)) + 0.15 * sin(4 * .pi * f * u) }
func chime(_ f: Double, _ u: Double, ring: Double = 1.6) -> Double {
    smooth(0, 0.02, u) * exp(-u * ring) * (sin(2 * .pi * f * u) + 0.25 * sin(4 * .pi * f * u) * exp(-u * 3) + 0.08 * sin(6 * .pi * f * u) * exp(-u * 6))
}

// Pad: chords of 4 s each, crossfading, from as the opening's bloom thins until the end card.
let chords: [[Double]] = [[50, 57, 64, 66, 73], [47, 54, 62, 64, 69], [43, 50, 59, 66, 69], [45, 52, 62, 64, 66]]
let bedIn = Double(a[6])!, bedOut = endCard + 1.5
var c = 0, t0 = bedIn
while t0 < bedOut {
    let notes = chords[c % chords.count]
    for (j, n) in notes.enumerated() {
        let pan = [-0.3, 0.3, -0.15, 0.15, 0][j]
        add(t0 - 1, t0 + 5, pan: pan) { t, u in
            let env = smooth(0, 1.5, u) * (1 - smooth(4.0, 6.0, u)) * smooth(bedIn, bedIn + 3, t) * (1 - smooth(endCard - 0.5, bedOut, t))
            return 0.016 * env * soft(hz(n), u)
        }
    }
    c += 1; t0 += 4
}

// Clicks: a soft chime each, climbing the pentatonic, quiet under everything.
let notes: [Double] = [81, 83, 86, 88, 86, 83, 81, 86, 88, 90]
for (i, d) in downs.enumerated() {
    add(d, d + 2.2, pan: 0.2 * sin(Double(i))) { _, u in 0.022 * chime(hz(notes[i % notes.count]), u, ring: 2.4) }
}

// End card: Dmaj9 chimed and swelling, ringing out.
for (n, pan, g) in [(50.0, 0.0, 0.05), (57, -0.2, 0.035), (64, 0.2, 0.028), (66, -0.3, 0.026), (73, 0.3, 0.022), (78, 0, 0.016)] {
    add(endCard + 0.25, end, pan: pan) { _, u in g * chime(hz(n), u, ring: 0.7) }
    add(endCard, end, pan: pan) { t, u in 0.012 * smooth(endCard, endCard + 1.2, t) * exp(-u * 0.35) * soft(hz(n), u) }
}

// Rolled off above ~4.5 kHz; a small hall; fades at the ends; peak -16 dBFS (the take's own audio sits on top).
for i in [0, 1] {
    var x = i == 0 ? left : right
    let k = 1 - exp(-2 * .pi * 4500 / rate)
    for _ in 0..<2 { var y = 0.0; for n in 0..<x.count { y += k * (x[n] - y); x[n] = y } }
    var wet = [Double](repeating: 0, count: x.count)
    for (j, d0) in [1557, 1617, 1491, 1422].enumerated() {
        let d = d0 + (i == 1 ? 23 : 0) + j
        var buf = [Double](repeating: 0, count: d); var idx = 0, damp = 0.0
        for n in 0..<x.count { let y = buf[idx]; damp = y * 0.45 + damp * 0.55; buf[idx] = x[n] + damp * 0.8; idx = (idx + 1) % d; wet[n] += y * 0.25 }
    }
    for n in 0..<x.count { x[n] = x[n] * 0.8 + wet[n] * 0.3 }
    if i == 0 { left = x } else { right = x }
}
for i in 0..<count {
    let t = Double(i) / rate, g = min(1, t / 0.05) * (1 - smooth(length - 1.5, length, t))
    left[i] *= g; right[i] *= g
}
let peak = max(left.map(abs).max()!, right.map(abs).max()!)
let gain = pow(10, -16.0 / 20) / peak
var data = Data()
func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + count * 4)); data.append(contentsOf: Array("WAVEfmt ".utf8))
put(UInt32(16)); put(UInt16(1)); put(UInt16(2)); put(UInt32(rate)); put(UInt32(rate * 4)); put(UInt16(4)); put(UInt16(16))
data.append(contentsOf: Array("data".utf8)); put(UInt32(count * 4))
for i in 0..<count { put(Int16(max(-1, min(1, left[i] * gain)) * 32767)); put(Int16(max(-1, min(1, right[i] * gain)) * 32767)) }
try! data.write(to: URL(fileURLWithPath: a[2]))
print("score written, \(downs.count) clicks")
