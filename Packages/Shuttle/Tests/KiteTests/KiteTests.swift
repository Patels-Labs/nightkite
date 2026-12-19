// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import Kite

private func flight(_ x: Double, _ y: Double) -> Flight {
    Flight([.init(at: 0, x: 80, y: 1180, size: 0.3, pull: 4), .init(at: 0.7, x: 1000, y: 300, size: 0.8, pull: 4.5), .init(at: 2, x: x, y: y, size: 0.12, pull: 7)],
           until: 4, wind: .init(start: 0.9, rest: 0.56, gust: 1, calm: 1.8...2.6, x: -1300, y: 700, link: 19))
}

@Test func theKiteComesHomeInTheIconsPose() {
    let k = flight(700, 280).at(4)
    #expect(hypot(k.x - 700, k.y - 280) < 12 && abs(k.size - 0.12) < 0.002)
    #expect(abs(k.turn.remainder(dividingBy: 2 * .pi) - 0.56) < 0.06)
}

@Test func everyMomentCanBeDrawnAndIsTheSameEachTime() {
    let a = flight(700, 280), b = flight(700, 280)
    for i in 0...480 {
        let k = a.at(Double(i) / 120)
        #expect(k.x.isFinite && k.y.isFinite && k.turn.isFinite && k.tail.allSatisfy { $0.x.isFinite && $0.y.isFinite })
        #expect(k.tail == b.at(Double(i) / 120).tail)
        #expect(k.cloth().panels.count == 4)
    }
    #expect(a.at(-1).x == a.at(0).x && a.at(99).x == a.at(4).x, "before and after it's held")
}

@Test func theRibbonStaysTiedAndItsLength() {
    let f = flight(700, 280)
    for i in 1...480 {
        let k = f.at(Double(i) / 120)
        #expect(hypot(k.tail[0].x - k.foot.x, k.tail[0].y - k.foot.y) < 3)
        let length = zip(k.tail, k.tail.dropFirst()).reduce(0) { $0 + hypot($1.0.x - $1.1.x, $1.0.y - $1.1.y) }
        #expect(length < 29 * 19 * k.size * 1.6)
    }
}

@Test func itSettlesIntoTheIconExactly() {
    let icon = Kite.icon(at: CGPoint(x: 720, y: 290), unit: 0.1), k = flight(728, 280).at(4).eased(to: icon, by: 1)
    #expect(abs(k.x - 728.8) < 0.01 && abs(k.y - 280.3) < 0.01 && k.tail == icon.tail && k.tail.count == 30)
    #expect(hypot(k.foot.x - k.tail[0].x, k.foot.y - k.tail[0].y) < 0.01, "the ribbon is still tied on")
    #expect(abs((k.turn - icon.turn).remainder(dividingBy: 2 * .pi)) < 0.0001)
}

@Test func itNeverJumps() {
    // The Mac's landing: flown, then eased into the icon. No step of 1/120 s is far from the ones either side of it.
    let f = flight(728.8, 280.3), icon = Kite.icon(at: CGPoint(x: 720, y: 290), unit: 0.1)
    let path = (0...480).map { i in f.at(Double(i) / 120).eased(to: icon, by: smoothstep(2.4, 2.9, Double(i) / 120)) }
    let steps = zip(path, path.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
    for (a, b) in zip(steps, steps.dropFirst()) { #expect(abs(a - b) < 6) }
}
