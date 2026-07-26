import Foundation

/// Maps the sliders onto a capture rate.
///
/// The useful range spans a factor of 150 — from one frame every ten seconds
/// up to the tablet's practical ceiling. A continuous slider over that would
/// spend nine tenths of its travel between 13 and 15 fps, so instead there is
/// a fixed ladder of rates, roughly geometric: every notch is a change you can
/// actually see, and each one lands on a number that reads cleanly.
enum CaptureRate {
    /// The rates the slider can stop on, slowest first. Five is enough: the
    /// choice is really "how much do I want the tablet to work", and each of
    /// these is a visibly different answer.
    static let steps: [Double] = [0.1, 0.5, 2, 5, 15]

    /// One frame every ten seconds. Barely costs the tablet anything.
    static var minimum: Double { steps.first! }
    /// The rM2 is memory-bandwidth bound reading its own framebuffer and
    /// cannot sustain more than about 16 fps, so this is the top of the range.
    static var maximum: Double { steps.last! }

    /// The range a `Slider` over the ladder covers.
    static var stepRange: ClosedRange<Double> { 0...Double(steps.count - 1) }

    /// Slider index to frames per second.
    static func fps(atStep index: Int) -> Double {
        steps[min(max(index, 0), steps.count - 1)]
    }

    /// The step closest to a rate, so a value stored by an older build (or a
    /// future finer ladder) still lands somewhere sensible.
    static func step(for fps: Double) -> Int {
        let nearest = steps.enumerated().min {
            abs(log($0.element / fps)) < abs(log($1.element / fps))
        }
        return nearest?.offset ?? steps.count - 1
    }

    /// How the rate reads to a person. Below one frame a second, an interval
    /// is much easier to picture than a fraction.
    static func describe(fps: Double) -> String {
        // One frame a second is a step on the ladder, so the singular is
        // reachable and worth spelling correctly.
        if fps >= 1 {
            let whole = Int(fps.rounded())
            return whole == 1 ? "one frame per second" : "\(whole) frames per second"
        }
        let seconds = (1 / fps).rounded()
        return "one frame every \(Int(seconds)) seconds"
    }

    /// Rough share of one tablet core while you are actively drawing.
    ///
    /// Each look at the screen costs about 61 ms of CPU — 20 ms to read the
    /// 10.5 MB framebuffer and 41 ms to diff it — so cost is close to linear
    /// in the rate until it saturates. Measured at ~90% for 15 fps.
    static func estimatedTabletLoad(fps: Double) -> Double {
        min(fps * 0.061, 1.0)
    }
}
