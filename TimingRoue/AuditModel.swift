import Foundation

func median(_ values: [Double]) -> Double? {
    let v = values.filter { $0.isFinite }.sorted()
    guard !v.isEmpty else { return nil }
    let m = v.count / 2
    return v.count % 2 == 0 ? (v[m-1]+v[m])/2 : v[m]
}

// A repeating ring of N identical marks has an N-fold phase ambiguity.
// This measures angular velocity, not absolute sector identity.
struct RingSpeed {
    let marks: Int
    init(marks: Int) { self.marks = marks }
    private var lastPhase: Double?
    private var lastTime: Double?
    private var count = 0
    private var rate = 0.0
    private var error = 0.0
    var stable: Bool { count >= 12 && error < 0.25 }
    var rpm: Double { rate * 60 / (2 * .pi * Double(marks)) }
    mutating func reset() { self = RingSpeed(marks: marks) }
    mutating func ingest(_ samples: [Double], at time: Double) {
        guard marks >= 1, samples.count >= 32, time.isFinite else { reset(); return }
        let avg = samples.reduce(0,+)/Double(samples.count)
        var a = 0.0, b = 0.0, energy = 0.0
        for i in samples.indices {
            let x = samples[i] - avg
            let angle = Double(i)*Double(marks)*2*Double.pi/Double(samples.count)
            a += x*cos(angle); b += x*sin(angle); energy += abs(x)
        }
        guard energy/Double(samples.count) >= 5, hypot(a,b)/energy >= 0.23 else { reset(); return }
        let phase = atan2(b,a)
        defer { lastTime = time; lastPhase = phase }
        guard let t = lastTime, let p = lastPhase else { return }
        let dt = time - t
        let delta = atan2(sin(phase-p),cos(phase-p))
        guard dt > 0.001, dt < 0.12, abs(delta) < 2.4 else { reset(); return }
        let instant = delta/dt
        if count == 0 { rate = instant }
        else {
            let residual = abs(delta-rate*dt)
            if residual > 1.0 { reset(); return }
            error = 0.85*error + 0.15*residual
            rate = 0.82*rate + 0.18*instant
        }
        count += 1
    }
}
