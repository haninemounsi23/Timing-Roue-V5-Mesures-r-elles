import Foundation
for speed in [-45.0,-12.0,0.0,25.0,70.0] {
    var meter=RingSpeed(marks:8)
    for i in 0..<120 {
        let t=Double(i)/60
        let phase=speed*2*Double.pi*t/60+0.2
        let samples=(0..<240).map { j in 100+65*cos(8*(Double(j)*2*Double.pi/240-phase)) }
        meter.ingest(samples,at:t)
    }
    precondition(meter.stable && abs(meter.rpm-speed)<0.001)
    meter.ingest(Array(repeating:100,count:240),at:2.0)
    precondition(!meter.stable)
    print("OK: \(speed) tr/min et perte de signal")
}
precondition(median([120,140,600])==140)
precondition(median([100,200])==150)
precondition(median([])==nil)
print("OK: médiane")
