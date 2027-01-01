import Foundation
import SwiftUI

struct SubtitleSegment: Identifiable, Codable {
    var id = UUID()
    var start: Double
    var end: Double
    var speaker: String? // "M" or "F"
    var text: String
}

struct SubStyle: Codable, Equatable {
    var fontSize: Double = 24
    var posX: Double = 0.50 // 0...1 from left
    var posY: Double = 0.85 // 0...1 from top
    var colorHex: String = "#FFFF00"
}

struct LogoConfig: Codable, Equatable {
    var enabled: Bool = false
    var path: String = ""
    var posX: Double = 0.85
    var posY: Double = 0.10
    var sizeFrac: Double = 0.16
}

enum TranscribeEngineOption: String, CaseIterable, Identifiable {
    case appleSpeech = "Apple Speech (No API Key)"
    case geminiAI = "Google Gemini AI (API Key)"
    var id: String { rawValue }
}

enum TranslateEngineOption: String, CaseIterable, Identifiable {
    case googleFree = "Google Translate (Free - No Key)"
    case geminiAuto = "Google Gemini Auto"
    var id: String { rawValue }
}

enum SpeechLangOption: String, CaseIterable, Identifiable {
    case zh = "zh-CN"
    case en = "en-US"
    case ja = "ja-JP"
    case ko = "ko-KR"
    case th = "th-TH"
    var id: String { rawValue }
    var shortLabel: String {
        switch self {
        case .zh: return "zh"
        case .en: return "en"
        case .ja: return "ja"
        case .ko: return "ko"
        case .th: return "th"
        }
    }
}

enum SplitOption: Int, CaseIterable, Identifiable {
    case none = 0
    case m1 = 1
    case m3 = 3
    case m5 = 5
    case m10 = 10
    case m15 = 15
    case m20 = 20
    var id: Int { rawValue }
    var label: String {
        rawValue == 0 ? "No Split (Full Video)" : "Split: \(rawValue) min"
    }
}

enum KhmerNormalizer {
    static func normalize(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return t }
        t = t.replacingOccurrences(of: "S卡", with: "កាតអេស")
        t = t.replacingOccurrences(of: "យូหมิง", with: "យូមីង")
        t = t.replacingOccurrences(of: "ហ្វាងយាន", with: "ហ្វាងយូ")
        t = t.replacingOccurrences(of: "តាសើ", with: "តើ")
        t = t.replacingOccurrences(of: "មេមារ", with: "មេបីសាច")
        t = t.replacingOccurrences(of: "ក្បាច់មារ", with: "ក្បាច់បីសាច")
        t = t.replacingOccurrences(of: "លោកថុង", with: "លោកប្រព័ន្ធ")
        t = t.replacingOccurrences(of: "ថុង", with: "ប្រព័ន្ធ")
        t = t.replacingOccurrences(of: "ធ្វើតម្រាប់តាម", with: "ធ្វើត្រាប់តាម")
        t = t.replacingOccurrences(of: "ធ្វើដម្រាប់តាម", with: "ធ្វើត្រាប់តាម")
        t = t.replacingOccurrences(of: "មេដាធមនុស្ស", with: "មេបិសាច")
        t = t.replacingOccurrences(of: "សិល្ប៍", with: "សីល")
        t = t.replacingOccurrences(of: "SSS", with: "អេសអេសអេស")
        t = t.replacingOccurrences(of: "SS", with: "អេសអេស")
        // Strip inline [SKIP] / [SFX]
        if let rx = try? NSRegularExpression(pattern: "\\[\\s*(SKIP|NO_TRANSLATE|SFX)\\s*\\]", options: .caseInsensitive) {
            t = rx.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func dedupeRepeated(_ items: [SubtitleSegment]) -> [SubtitleSegment] {
        var out: [SubtitleSegment] = []
        var prevKey = ""
        for item in items {
            let key = item.text
                .lowercased()
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "។", with: "")
                .replacingOccurrences(of: ",", with: "")
                .replacingOccurrences(of: "?", with: "")
            if key.isEmpty || key == prevKey { continue }
            prevKey = key
            out.append(item)
        }
        return out
    }

    static func parseTimedLines(_ raw: String) -> [SubtitleSegment] {
        let pattern = #"\[\s*([0-9:.]+)\s*-\s*([0-9:.]+)\s*\]\s*(?:\[(M|F)\]\s*)?(.+)"#
        guard let rx = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var out: [SubtitleSegment] = []
        for line in raw.components(separatedBy: .newlines) {
            let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty,
                  let m = rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let r1 = Range(m.range(at: 1), in: s),
                  let r2 = Range(m.range(at: 2), in: s),
                  let r4 = Range(m.range(at: 4), in: s)
            else { continue }
            let start = parseSeconds(String(s[r1]))
            let end = max(start + 0.15, parseSeconds(String(s[r2])))
            var spk: String? = nil
            if let r3 = Range(m.range(at: 3), in: s) {
                spk = String(s[r3]).uppercased()
            }
            let body = normalize(String(s[r4]))
            if !body.isEmpty {
                out.append(SubtitleSegment(start: start, end: end, speaker: spk, text: body))
            }
        }
        return dedupeRepeated(out)
    }

    static func parseSeconds(_ str: String) -> Double {
        let parts = str.replacingOccurrences(of: ",", with: ".").split(separator: ":").compactMap { Double($0) }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        return max(0, parts.first ?? 0)
    }

    static func smartRatePercent(text: String, slotDuration: Double) -> Int {
        let chars = text.replacingOccurrences(of: " ", with: "").count
        if chars == 0 || slotDuration <= 0.25 { return 0 }
        let est = max(0.5, Double(chars) / 12.0)
        let ratio = est / slotDuration
        if ratio > 1.05 {
            return min(40, max(5, Int(((ratio - 1.0) * 100).rounded())))
        }
        if ratio < 0.65 && chars >= 12 {
            return -min(10, max(5, Int(((1.0 - ratio) * 30).rounded())))
        }
        return 0
    }
}

extension Color {
    init(hex: String) {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        var rgb: UInt64 = 0
        Scanner(string: clean).scanHexInt64(&rgb)
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

extension UIColor {
    convenience init(hex: String) {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        var rgb: UInt64 = 0
        Scanner(string: clean).scanHexInt64(&rgb)
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}
