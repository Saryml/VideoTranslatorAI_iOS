import AVFoundation

/// Finds where speech (or any clearly audible sound) starts and stops, to correct line timestamps.
struct SpeechTimeline {
    let duration: Double
    let regions: [(start: Double, end: Double)]

    /// Never throws: if the audio can't be analysed, timestamps are simply left as they are.
    init(url: URL, fallbackDuration: Double) {
        guard let file = try? AVAudioFile(forReading: url) else {
            duration = fallbackDuration
            regions = []
            return
        }
        let rate = file.processingFormat.sampleRate
        let frame = Int(rate * 0.02)
        duration = Double(file.length) / rate

        var levels: [Float] = []
        var sum: Float = 0
        var n = 0
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32768) else {
            regions = []
            return
        }
        while file.framePosition < file.length {
            // AAC length is approximate: reading at the very end can fail with no real error.
            do { try file.read(into: buffer) } catch { break }
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { break }
            for i in 0..<Int(buffer.frameLength) {
                sum += samples[i] * samples[i]
                n += 1
                if n == frame {
                    levels.append((sum / Float(n)).squareRoot())
                    sum = 0
                    n = 0
                }
            }
        }
        guard !levels.isEmpty else {
            regions = []
            return
        }

        // Threshold adapts to the video's own background noise and loudness.
        let sorted = levels.sorted()
        let floor = sorted[sorted.count / 10]
        let loud = sorted[sorted.count * 95 / 100]
        let threshold = max(0.006, min(floor * 3, loud * 0.5), loud * 0.08)

        var found: [(start: Double, end: Double)] = []
        for (i, level) in levels.enumerated() where level > threshold {
            let start = Double(i) * 0.02
            let end = start + 0.02
            if let last = found.last, start - last.end < 0.2 {
                found[found.count - 1].end = end
            } else {
                found.append((start, end))
            }
        }
        regions = found.filter { $0.end - $0.start >= 0.1 }
    }

    /// Pieces of at most 55 s, cut in the longest pause so no word is split.
    func chunks() -> [(start: Double, length: Double)] {
        var out: [(start: Double, length: Double)] = []
        var t = 0.0
        while duration - t > 55 {
            var cut = t + 55
            var longest = 0.0
            if regions.count > 1 {
                for i in 1..<regions.count {
                    let a = regions[i - 1].end
                    let b = regions[i].start
                    let middle = (a + b) / 2
                    if middle > t + 35, middle < t + 55, b - a > longest {
                        longest = b - a
                        cut = middle
                    }
                }
            }
            out.append((t, cut - t))
            t = cut
        }
        out.append((t, duration - t))
        return out
    }

    /// Moves each start and end to the nearest real speech edge within `tolerance` seconds.
    func snap(_ segments: [SubtitleSegment], tolerance: Double) -> [SubtitleSegment] {
        let starts = regions.map { $0.start }
        let ends = regions.map { $0.end }
        func nearest(_ t: Double, _ edges: [Double]) -> Double {
            guard let best = edges.min(by: { abs($0 - t) < abs($1 - t) }), abs(best - t) <= tolerance else { return t }
            return best
        }
        var previousEnd = 0.0
        return segments.sorted { $0.start < $1.start }.map { seg in
            var start = nearest(seg.start, starts)
            if start < previousEnd { start = max(seg.start, previousEnd) }
            var end = nearest(seg.end, ends)
            if end < start + 0.2 { end = max(seg.end, start + 0.2) }
            // Prevent one subtitle from freezing across long music/crying gaps.
            let maxLineDur = max(6.0, (seg.end - seg.start) + 1.5)
            end = min(end, start + maxLineDur, duration)
            previousEnd = end
            return SubtitleSegment(start: start, end: end, speaker: seg.speaker, text: seg.text)
        }
    }
}
