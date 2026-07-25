import Foundation

/// Maps the settings slider onto a capture rate.
///
/// The useful range spans a factor of 150 — from one frame every ten seconds
/// up to the tablet's practical ceiling — so the slider is logarithmic. A
/// linear one would spend nine tenths of its travel between 13 and 15 fps and
/// cram everything interesting into the last millimetre.
enum CaptureRate {
    /// One frame every ten seconds. Barely costs the tablet anything.
    static let minimum = 0.1
    /// The rM2 is memory-bandwidth bound reading its own framebuffer and
    /// cannot sustain more than about 16 fps, so this is the top of the range.
    static let maximum = 15.0

    /// Slider position (0…1) to frames per second.
    static func fps(at position: Double) -> Double {
        let clamped = min(max(position, 0), 1)
        return minimum * pow(maximum / minimum, clamped)
    }

    /// Frames per second back to slider position.
    static func position(for fps: Double) -> Double {
        let clamped = min(max(fps, minimum), maximum)
        return log(clamped / minimum) / log(maximum / minimum)
    }

    /// How the rate reads to a person. Below one frame a second, an interval
    /// is much easier to picture than a fraction.
    static func describe(fps: Double) -> String {
        if fps >= 1 {
            return String(format: "%.0f frames per second", fps.rounded())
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
