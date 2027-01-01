import AVFoundation

/// Smart Rate Auto Fit: measure each spoken line and re-time it to fit its subtitle slot.
enum AutoFit {
    static let maxRate = 40          // fastest Edge TTS rate, percent
    static let maxStretch = 1.25     // extra speed-up applied while mixing

    /// Edge TTS rate needed to fit, given the length measured at `currentRate`.
    static func fittedRate(currentRate: Int, measured: Double, slot: Double) -> Int {
        let needed = (1.0 + Double(currentRate) / 100.0) * measured / max(0.3, slot)
        return min(maxRate, Int(((needed - 1.0) * 100.0).rounded(.up)) + 2)
    }

    /// Audible part of a clip, so leading and trailing silence don't count against the slot.
    static func speechRange(of url: URL) -> (start: Double, duration: Double)? {
        guard let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil,
              let samples = buffer.floatChannelData?[0] else { return nil }
        let count = Int(buffer.frameLength)
        let threshold: Float = 0.01
        var first = 0
        while first < count && abs(samples[first]) < threshold { first += 1 }
        guard first < count else { return nil }
        var last = count - 1
        while last > first && abs(samples[last]) < threshold { last -= 1 }
        let sampleRate = file.processingFormat.sampleRate
        let start = max(0, Double(first) / sampleRate - 0.03)
        let end = min(Double(count) / sampleRate, Double(last) / sampleRate + 0.08)
        return (start, end - start)
    }
}
