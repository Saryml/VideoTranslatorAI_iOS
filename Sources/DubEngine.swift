import AVFoundation
import CryptoKit
import Foundation
import Photos
import Speech
import UIKit

@MainActor
final class DubEngine: ObservableObject {
    @Published var progress: Double = 0
    @Published var statusText: String = "Ready."
    @Published var isBusy: Bool = false

    private var cancelled = false
    private var lastGoodModel: String? = nil
    private var modelCooldowns: [String: Date] = [:]
    private var modelPermSkip: Set<String> = []
    private let geminiModels: [String] = [
        "gemini-3.8-flash",
        "gemini-3.6-flash",
        "gemini-3.5-flash-lite",
        "gemini-3.1-flash-lite",
        "gemini-3-flash-preview",
        "gemini-2.5-flash-lite",
        "gemini-2.5-flash",
        "gemini-flash-latest",
    ]

    func cancel() {
        cancelled = true
        statusText = "Stopping..."
    }

    private func checkCancel() throws {
        if cancelled { throw NSError(domain: "DubEngine", code: -999, userInfo: [NSLocalizedDescriptionKey: "Cancelled."]) }
    }

    func reset() {
        cancelled = false
        progress = 0
    }

    // MARK: - 1. Transcribe (60s Gemini chunking OR Apple Speech)
    func transcribe(
        videoURL: URL,
        engine: TranscribeEngineOption,
        language: SpeechLangOption,
        apiKey: String,
        pStart: Double,
        pEnd: Double
    ) async throws -> [SubtitleSegment] {
        try checkCancel()
        let span = pEnd - pStart
        progress = pStart
        statusText = "Extracting audio..."

        let m4aURL = try await extractAudioM4A(from: videoURL, start: 0, duration: nil)
        defer { try? FileManager.default.removeItem(at: m4aURL) }

        let useApple = engine == .appleSpeech
        if !useApple && apiKey.trimmingCharacters(in: .whitespaces).isEmpty {
            throw NSError(domain: "DubEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Gemini API Key is required for Gemini AI Transcribe."])
        }

        statusText = "Finding speech timing..."
        let sourceDuration = try await AVURLAsset(url: m4aURL).load(.duration)
        let timeline = SpeechTimeline(url: m4aURL, fallbackDuration: CMTimeGetSeconds(sourceDuration))
        let chunks = timeline.chunks()
        var all: [SubtitleSegment] = []

        for (idx, chunk) in chunks.enumerated() {
            try checkCancel()
            progress = pStart + (Double(idx) / Double(chunks.count)) * span
            statusText = "Transcribing part \(idx + 1)/\(chunks.count)..."

            var clipURL = m4aURL
            if chunks.count > 1 {
                clipURL = try await extractAudioM4A(from: videoURL, start: chunk.start, duration: chunk.length)
            }
            defer { if clipURL != m4aURL { try? FileManager.default.removeItem(at: clipURL) } }

            var segs: [SubtitleSegment] = []
            if useApple {
                do {
                    segs = try await transcribeAppleSpeech(audioURL: clipURL, localeId: language.rawValue).map {
                        SubtitleSegment(start: $0.start + chunk.start, end: $0.end + chunk.start, speaker: $0.speaker, text: $0.text)
                    }
                } catch let error as NSError where error.domain == "kAFAssistantErrorDomain" && error.code == 1110 {
                    // "No speech detected": a silent or music-only part.
                }
            } else {
                segs = try await transcribeGeminiClip(audioURL: clipURL, apiKey: apiKey, offset: chunk.start)
            }
            // Drop or trim timestamps that fall outside this part.
            let limit = chunk.start + chunk.length
            for seg in segs where seg.start < limit {
                all.append(SubtitleSegment(start: seg.start, end: min(seg.end, limit), speaker: seg.speaker, text: seg.text))
            }
        }

        let snapped = timeline.snap(all, tolerance: useApple ? 0.25 : 0.8)
        let finalSegs = KhmerNormalizer.dedupeRepeated(snapped)
        guard !finalSegs.isEmpty else {
            throw NSError(domain: "DubEngine", code: 19, userInfo: [NSLocalizedDescriptionKey: "Transcription returned 0 lines. Check API key, language, or audio volume."])
        }
        progress = pEnd
        return finalSegs
    }

    private func extractAudioM4A(from videoURL: URL, start: Double, duration: Double?) async throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("aud_\(UUID().uuidString).m4a")
        let asset = AVURLAsset(url: videoURL)
        guard let exp = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "DubEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot export audio."])
        }
        exp.outputURL = out
        exp.outputFileType = .m4a
        if let d = duration {
            let t0 = CMTime(seconds: start, preferredTimescale: 600)
            let td = CMTime(seconds: d, preferredTimescale: 600)
            exp.timeRange = CMTimeRange(start: t0, duration: td)
        }
        await exp.export()
        if exp.status != .completed {
            throw exp.error ?? NSError(domain: "DubEngine", code: 3, userInfo: [NSLocalizedDescriptionKey: "Audio extraction failed."])
        }
        return out
    }

    private func transcribeAppleSpeech(audioURL: URL, localeId: String) async throws -> [SubtitleSegment] {
        let auth: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
            let lock = NSLock()
            var resumed = false
            SFSpeechRecognizer.requestAuthorization { st in
                lock.lock()
                let go = !resumed
                resumed = true
                lock.unlock()
                if go { cont.resume(returning: st) }
            }
        }
        guard auth == .authorized else {
            throw NSError(domain: "DubEngine", code: 4, userInfo: [NSLocalizedDescriptionKey: "Speech Recognition permission denied."])
        }
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeId)), rec.isAvailable else {
            throw NSError(domain: "DubEngine", code: 5, userInfo: [NSLocalizedDescriptionKey: "Speech recognizer unavailable for \(localeId)."])
        }
        let req = SFSpeechURLRecognitionRequest(url: audioURL)
        req.shouldReportPartialResults = false
        if #available(iOS 13.0, *) {
            req.requiresOnDeviceRecognition = false
        }
        return try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            var didResume = false
            var task: SFSpeechRecognitionTask?
            func finish(_ res: Result<[SubtitleSegment], Error>) {
                lock.lock()
                let shouldResume = !didResume
                didResume = true
                lock.unlock()
                guard shouldResume else { return }
                task?.cancel()
                task = nil
                switch res {
                case .success(let v): cont.resume(returning: v)
                case .failure(let e): cont.resume(throwing: e)
                }
            }
            task = rec.recognitionTask(with: req) { result, error in
                if let error = error {
                    finish(.failure(error))
                    return
                }
                guard let result = result, result.isFinal else { return }
                var segs: [SubtitleSegment] = []
                var buf = ""
                var s0 = 0.0
                var e0 = 0.0
                for sf in result.bestTranscription.segments {
                    // A pause ends the line, so its end time doesn't stretch over silence.
                    if !buf.isEmpty && sf.timestamp - e0 > 0.35 {
                        segs.append(SubtitleSegment(start: s0, end: e0, speaker: nil, text: buf))
                        buf = ""
                    }
                    if buf.isEmpty { s0 = sf.timestamp }
                    buf += (buf.isEmpty ? "" : (localeId.hasPrefix("zh") ? "" : " ")) + sf.substring
                    e0 = sf.timestamp + max(0.2, sf.duration)
                    let lastChar = buf.last
                    let hitPunct = lastChar == "。" || lastChar == "！" || lastChar == "？" || lastChar == "." || lastChar == "!" || lastChar == "?"
                    if hitPunct || (e0 - s0) >= 3.8 || buf.count >= 30 {
                        segs.append(SubtitleSegment(start: s0, end: e0, speaker: nil, text: buf))
                        buf = ""
                    }
                }
                if !buf.isEmpty {
                    segs.append(SubtitleSegment(start: s0, end: max(s0 + 0.4, e0), speaker: nil, text: buf))
                }
                finish(.success(segs))
            }
        }
    }

    private func transcribeGeminiClip(audioURL: URL, apiKey: String, offset: Double) async throws -> [SubtitleSegment] {
        let data = try Data(contentsOf: audioURL)
        let b64 = data.base64EncodedString()
        let prompt = """
        Transcribe EVERY spoken dialogue line in this audio accurately with exact timestamps and speaker gender tags.
        Do NOT skip any short phrase, phone call, shopkeeper line, or lines near the end.
        Output STRICTLY one line per phrase:
        [0.00 - 2.50] [M] Spoken text
        [2.50 - 5.10] [F] Next spoken text
        Rules:
        - Listen STRICTLY to vocal pitch (do NOT guess from story context): [F] for EVERY female voice (women, girls, older women, mothers, maids, female doctors/nurses, female callers, female narrators/system voices), [M] for male voices.
        - Never merge two different speakers onto one line; split speaker changes into separate lines.
        - Do not skip short cries, calls, or replies near the start/end of the clip.
        - Timestamps must be exact seconds from 0.00s of THIS audio clip with 2 decimals.
        - No markdown, no numbering, no extra commentary.
        """
        let body: [String: Any] = [
            "contents": [[
                "role": "user",
                "parts": [
                    ["inlineData": ["mimeType": "audio/mp4", "data": b64]],
                    ["text": prompt]
                ]
            ]],
            "generationConfig": ["temperature": 0.15]
        ]
        let txt = try await callGeminiREST(apiKey: apiKey, body: body)
        return KhmerNormalizer.parseTimedLines(txt).map {
            SubtitleSegment(start: $0.start + offset, end: $0.end + offset, speaker: $0.speaker, text: $0.text)
        }
    }

    // MARK: - 2. Translate (Google Translate Free OR Gemini Auto with PC Rules)
    func translate(
        segments: [SubtitleSegment],
        engine: TranslateEngineOption,
        apiKey: String,
        sourceLang: String = "zh-CN",
        pStart: Double,
        pEnd: Double
    ) async throws -> [SubtitleSegment] {
        let span = pEnd - pStart
        var out: [SubtitleSegment] = []

        if engine == .googleFree {
            let chunk = 12
            var i = 0
            while i < segments.count {
                try checkCancel()
                let end = min(segments.count, i + chunk)
                let slice = Array(segments[i..<end])
                progress = pStart + (Double(i) / Double(max(1, segments.count))) * span
                statusText = "Translating (Free) \(i + 1)-\(end)/\(segments.count)..."
                let joined = slice.map { $0.text }.joined(separator: "\n")
                let tr = try await googleTranslateFree(joined, sourceLang: sourceLang)
                let parts = tr.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == slice.count {
                    for (seg, km) in zip(slice, parts) {
                        out.append(SubtitleSegment(start: seg.start, end: seg.end, speaker: seg.speaker, text: KhmerNormalizer.normalize(km)))
                    }
                } else {
                    for seg in slice {
                        try checkCancel()
                        let km = try await googleTranslateFree(seg.text, sourceLang: sourceLang)
                        out.append(SubtitleSegment(start: seg.start, end: seg.end, speaker: seg.speaker, text: KhmerNormalizer.normalize(km)))
                    }
                }
                i = end
            }
            progress = pEnd
            return KhmerNormalizer.dedupeRepeated(out)
        }

        // Gemini AI Translate with exact PC khmer_dub_studio.py v10.0 terminology rules
        guard !apiKey.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw NSError(domain: "DubEngine", code: 6, userInfo: [NSLocalizedDescriptionKey: "Gemini API Key required (or switch to Google Translate Free)."])
        }
        let batchSize = 40
        var i = 0
        while i < segments.count {
            try checkCancel()
            let end = min(segments.count, i + batchSize)
            let slice = Array(segments[i..<end])
            progress = pStart + (Double(i) / Double(max(1, segments.count))) * span
            statusText = "Translating (Gemini) \(i + 1)-\(end)/\(segments.count)..."
            let lines = slice.map { seg in
                let tag = seg.speaker.map { "[\($0)] " } ?? ""
                return "[\(String(format: "%.2f", seg.start)) - \(String(format: "%.2f", seg.end))] \(tag)\(seg.text)"
            }.joined(separator: "\n")

            let prompt = """
            Translate all \(slice.count) timed lines into natural spoken Khmer for Cambodian drama dubbing.
            STRICT RULES:
            - Preserve exact [start - end] timestamps and [M]/[F] tags.
            - Output ONLY pure Khmer script (no Chinese/Thai/English mixed in).
            - Game/monster boss (BOSS/大BOSS/领主/魔头) -> មេ / មេធំ.
            - Shopkeeper (老板/掌柜/店主/店家/老板娘) -> ថៅកែ / ថៅកែស្រី / ម្ចាស់ហាង.
            - System (系统/统子/老统/统哥) -> ប្រព័ន្ធ / លោកប្រព័ន្ធ (NEVER ថុង).
            - 母体 -> មេបិសាច/មេដើម; S卡 -> កាតអេស; S/SS/SSS -> អេស/អេសអេស/អេសអេសអេស.
            - 老 prefix: 老夫/老者/老头 -> តា/លោកតា/ព្រឹទ្ធាចារ្យ; 老祖 -> បុព្វបុរស; 老+surname -> បង/លោក; 老弟 -> ប្អូន; 老板/老师 -> ថៅកែ/លោកគ្រូ.
            - Always write សីល (not សិល្ប៍).
            - Output ONLY translated lines.

            \(lines)
            """
            let body: [String: Any] = [
                "contents": [["role": "user", "parts": [["text": prompt]]]],
                "generationConfig": ["temperature": 0.2]
            ]
            let resp = try await callGeminiREST(apiKey: apiKey, body: body)
            let parsed = KhmerNormalizer.parseTimedLines(resp)
            if parsed.count == slice.count {
                for (orig, trSeg) in zip(slice, parsed) {
                    let spk = trSeg.speaker ?? orig.speaker
                    out.append(SubtitleSegment(start: orig.start, end: orig.end, speaker: spk, text: trSeg.text))
                }
            } else if !parsed.isEmpty {
                // Pure Gemini only (no Google Translate Free backfill): keep matched lines and re-ask Gemini once for any missing lines.
                var matchedIdx = Set<Int>()
                var batchOut: [SubtitleSegment] = []
                for trSeg in parsed {
                    if let best = slice.indices.min(by: { abs(slice[$0].start - trSeg.start) < abs(slice[$1].start - trSeg.start) }),
                       abs(slice[best].start - trSeg.start) <= 1.5,
                       !matchedIdx.contains(best) {
                        matchedIdx.insert(best)
                        let orig = slice[best]
                        batchOut.append(SubtitleSegment(start: orig.start, end: orig.end, speaker: trSeg.speaker ?? orig.speaker, text: trSeg.text))
                    } else {
                        batchOut.append(trSeg)
                    }
                }
                let missing = slice.indices.filter { !matchedIdx.contains($0) }.map { slice[$0] }
                if !missing.isEmpty {
                    let mLines = missing.map { seg in
                        let tag = seg.speaker.map { "[\($0)] " } ?? ""
                        return "[\(String(format: "%.2f", seg.start)) - \(String(format: "%.2f", seg.end))] \(tag)\(seg.text)"
                    }.joined(separator: "\n")
                    let mPrompt = """
                    Translate ALL \(missing.count) lines below into natural spoken Khmer.
                    Keep exact [start - end] timestamps and [M]/[F] tags.
                    Output ONLY pure Khmer lines (no Chinese/English mixed in).
                    Always write សីល (not សិល្ប៍).

                    \(mLines)
                    """
                    let mBody: [String: Any] = [
                        "contents": [["role": "user", "parts": [["text": mPrompt]]]],
                        "generationConfig": ["temperature": 0.15]
                    ]
                    if let mResp = try? await callGeminiREST(apiKey: apiKey, body: mBody) {
                        let mParsed = KhmerNormalizer.parseTimedLines(mResp)
                        if mParsed.count == missing.count {
                            for (orig, trSeg) in zip(missing, mParsed) {
                                batchOut.append(SubtitleSegment(start: orig.start, end: orig.end, speaker: trSeg.speaker ?? orig.speaker, text: trSeg.text))
                            }
                        } else {
                            batchOut.append(contentsOf: mParsed)
                        }
                    }
                }
                out.append(contentsOf: batchOut.sorted { $0.start < $1.start })
            } else {
                // Fallback: map plain non-empty Gemini lines back onto original timestamps so nothing is lost
                let plain = resp.components(separatedBy: .newlines)
                    .map { KhmerNormalizer.normalize($0.replacingOccurrences(of: "**", with: "")) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("```") }
                if plain.count == slice.count {
                    for (seg, km) in zip(slice, plain) {
                        out.append(SubtitleSegment(start: seg.start, end: seg.end, speaker: seg.speaker, text: km))
                    }
                }
            }
            i = end
        }
        let finalOut = KhmerNormalizer.dedupeRepeated(out)
        if finalOut.isEmpty {
            throw NSError(domain: "DubEngine", code: 20, userInfo: [NSLocalizedDescriptionKey: "Translation returned empty Khmer text. Check API key or switch to Google Translate (Free)."])
        }
        progress = pEnd
        return finalOut
    }

    private func googleTranslateFree(_ text: String, sourceLang: String = "zh-CN") async throws -> String {
        let sl = sourceLang.isEmpty ? "zh-CN" : sourceLang
        for attempt in 0..<2 {
            for client in ["gtx", "dict-chrome-ex"] {
                var comps = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
                comps.queryItems = [
                    URLQueryItem(name: "client", value: client),
                    URLQueryItem(name: "sl", value: sl),
                    URLQueryItem(name: "tl", value: "km"),
                    URLQueryItem(name: "dt", value: "t"),
                    URLQueryItem(name: "q", value: text),
                ]
                guard let url = comps.url else { continue }
                var req = URLRequest(url: url, timeoutInterval: 35)
                req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                   let first = arr.first as? [Any] {
                    let joined = first.compactMap { ($0 as? [Any])?.first as? String }.joined()
                    if !joined.isEmpty { return joined }
                }
            }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
        }
        throw NSError(domain: "DubEngine", code: 7, userInfo: [NSLocalizedDescriptionKey: "Google Translate Free request failed."])
    }

    private func discoverGeminiModels(apiKey: String) async -> [String] {
        let cleanKey = apiKey.trimmingCharacters(in: CharacterSet(charactersIn: " \"\'\n\r"))
        guard !cleanKey.isEmpty,
              let encodedKey = cleanKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?key=\(encodedKey)")
        else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.httpMethod = "GET"
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]]
        else { return [] }

        var found: [String] = []
        for m in models {
            let methods = m["supportedGenerationMethods"] as? [String] ?? []
            guard methods.contains("generateContent") else { continue }
            var name = (m["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("models/") { name = String(name.dropFirst(7)) }
            let low = name.lowercased()
            if low.contains("gemini") && !low.contains("embedding") && !low.contains("tts") && !low.contains("image") {
                found.append(name)
            }
        }
        return found.sorted { a, b in
            let af = a.lowercased().contains("flash") ? 0 : 1
            let bf = b.lowercased().contains("flash") ? 0 : 1
            if af != bf { return af < bf }
            return a < b
        }
    }

    private func callGeminiREST(apiKey: String, body: [String: Any]) async throws -> String {
        let cleanKey = apiKey.trimmingCharacters(in: CharacterSet(charactersIn: " \"\'\n\r"))
        guard !cleanKey.isEmpty else {
            throw NSError(domain: "DubEngine", code: 8, userInfo: [NSLocalizedDescriptionKey: "Gemini API Key is required."])
        }
        let encodedKey = cleanKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cleanKey
        let now = Date()

        // Rank models: ready (not skipped/cooled down) -> lastGoodModel -> default order
        var modelsToTry = geminiModels.sorted { a, b in
            let aReady = !modelPermSkip.contains(a) && (modelCooldowns[a] ?? .distantPast) <= now
            let bReady = !modelPermSkip.contains(b) && (modelCooldowns[b] ?? .distantPast) <= now
            if aReady != bReady { return aReady && !bReady }
            let aLast = (a == lastGoodModel)
            let bLast = (b == lastGoodModel)
            if aLast != bLast { return aLast && !bLast }
            return (geminiModels.firstIndex(of: a) ?? 99) < (geminiModels.firstIndex(of: b) ?? 99)
        }

        var discoveredOnce = false
        var lastErr = "All Gemini models failed (404/429/timeout)."
        var idx = 0

        while idx < modelsToTry.count {
            let model = modelsToTry[idx]
            idx += 1
            if modelPermSkip.contains(model) { continue }

            guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(encodedKey)") else {
                continue
            }

            var payload = body
            var genCfg = (payload["generationConfig"] as? [String: Any]) ?? ["temperature": 0.15]
            if !model.lowercased().contains("pro") {
                genCfg["thinkingConfig"] = ["thinkingBudget": 0]
            }
            payload["generationConfig"] = genCfg

            for attempt in 0..<2 {
                try checkCancel()
                guard let encoded = try? JSONSerialization.data(withJSONObject: payload) else {
                    throw NSError(domain: "DubEngine", code: 8, userInfo: [NSLocalizedDescriptionKey: "Failed to encode Gemini request."])
                }
                var req = URLRequest(url: url, timeoutInterval: 120)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = encoded

                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    let rawTxt = String(data: data, encoding: .utf8) ?? ""

                    if code == 200,
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let cands = json["candidates"] as? [[String: Any]] {
                        lastGoodModel = model
                        modelCooldowns.removeValue(forKey: model)
                        var partsOut: [String] = []
                        for cand in cands {
                            let content = cand["content"] as? [String: Any]
                            for p in (content?["parts"] as? [[String: Any]] ?? []) {
                                if (p["thought"] as? Bool) != true, let t = p["text"] as? String {
                                    partsOut.append(t.trimmingCharacters(in: .whitespacesAndNewlines))
                                }
                            }
                            if !partsOut.isEmpty { break }
                        }
                        let joined = partsOut.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !joined.isEmpty { return joined }
                    }

                    lastErr = "Gemini HTTP \(code) (\(model)): \(String(rawTxt.prefix(220)))"

                    // Retry WITHOUT thinkingConfig on HTTP 400
                    if code == 400, var gc = payload["generationConfig"] as? [String: Any], gc["thinkingConfig"] != nil {
                        gc.removeValue(forKey: "thinkingConfig")
                        payload["generationConfig"] = gc
                        continue
                    }
                    if code == 400 && idx < modelsToTry.count {
                        break
                    }

                    // 404: permanently skip model + discover live models once
                    if code == 404 {
                        modelPermSkip.insert(model)
                        if !discoveredOnce {
                            discoveredOnce = true
                            let live = await discoverGeminiModels(apiKey: cleanKey)
                            for mLive in live where !modelsToTry.contains(mLive) && !modelPermSkip.contains(mLive) {
                                modelsToTry.append(mLive)
                            }
                        }
                        break
                    }

                    // 429 / 503: brief retry + cooldown + switch model
                    if code == 429 || code == 503 {
                        modelCooldowns[model] = Date().addingTimeInterval(code == 429 ? 20 : 10)
                        if attempt == 0 {
                            statusText = "Gemini \(code) (\(model)) — retrying..."
                            try await Task.sleep(nanoseconds: 3_000_000_000)
                            continue
                        }
                        break
                    }
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastErr = "Gemini network error (\(model)): \(error.localizedDescription)"
                    if attempt == 0 {
                        statusText = "Timeout (\(model)) — retrying..."
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                        continue
                    }
                    break
                }
            }
        }
        throw NSError(domain: "DubEngine", code: 8, userInfo: [NSLocalizedDescriptionKey: lastErr])
    }

    // MARK: - 3. Khmer TTS (Microsoft Edge: Piseth / Sreymom)
    func synthEdgeTTS(text: String, isFemale: Bool, ratePercent: Int) async throws -> URL {
        let cleaned = text
            .replacingOccurrences(of: "&", with: " ")
            .replacingOccurrences(of: "<", with: " ")
            .replacingOccurrences(of: ">", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw NSError(domain: "DubEngine", code: 9, userInfo: [NSLocalizedDescriptionKey: "Empty TTS text."])
        }

        let voice = isFemale ? "km-KH-SreymomNeural" : "km-KH-PisethNeural"
        var audio = Data()
        for chunk in splitForTTS(cleaned, maxLength: 600) {
            try checkCancel()
            audio.append(try await EdgeTTS.synthesize(text: chunk, voice: voice, ratePercent: ratePercent))
        }

        let out = FileManager.default.temporaryDirectory.appendingPathComponent("tts_\(UUID().uuidString).mp3")
        try audio.write(to: out)
        return out
    }

    private func audibleRange(_ url: URL) async -> (start: Double, duration: Double) {
        if let range = AutoFit.speechRange(of: url) { return range }
        let duration = try? await AVURLAsset(url: url).load(.duration)
        return (0, CMTimeGetSeconds(duration ?? .zero))
    }

    private func splitForTTS(_ text: String, maxLength: Int) -> [String] {
        guard text.count > maxLength else { return [text] }
        let separators = CharacterSet(charactersIn: "។៕!?.,;: \n")
        var result: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            let ch = String(scalar)
            current.append(ch)
            if current.count >= maxLength && separators.contains(scalar) {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                current = ""
            } else if current.count >= maxLength + 40 {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { result.append(tail) }
        return result.isEmpty ? [text] : result
    }

    // MARK: - 4. Render MP4 (40% Ducking ±1s + Native Khmer CATextLayer + Logo PNG)
    func render(
        videoURL: URL,
        segments: [SubtitleSegment],
        burnSubtitles: Bool,
        subStyle: SubStyle,
        logoConfig: LogoConfig,
        pStart: Double,
        pEnd: Double
    ) async throws -> URL {
        let span = pEnd - pStart
        let comp = AVMutableComposition()
        let asset = AVURLAsset(url: videoURL)
        let dur = try await asset.load(.duration)
        let vidTracks = try await asset.loadTracks(withMediaType: .video)
        guard let srcV = vidTracks.first,
              let dstV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "DubEngine", code: 10, userInfo: [NSLocalizedDescriptionKey: "No video track found."])
        }
        try dstV.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: srcV, at: .zero)
        let natSize = try await srcV.load(.naturalSize)
        let prefT = try await srcV.load(.preferredTransform)
        let renderSize = CGSize(
            width: abs(natSize.applying(prefT).width),
            height: abs(natSize.applying(prefT).height)
        )
        dstV.preferredTransform = prefT

        guard !segments.isEmpty else {
            throw NSError(domain: "DubEngine", code: 21, userInfo: [NSLocalizedDescriptionKey: "No dialogue segments found to dub (transcribe or translate returned empty)."])
        }

        // Synthesize TTS clips & collect spoken windows for 40% ±1s ducking
        var speechWindows: [(Double, Double)] = []
        var syncedSubs: [(start: Double, end: Double, text: String)] = []
        var ttsClips: [(url: URL, from: Double, length: Double, at: Double, fitted: Double)] = []
        var skippedTTS = 0
        var voiceEnd = 0.0
        let videoSeconds = CMTimeGetSeconds(dur)
        var lastTTSErr: String = ""
        defer { for clip in ttsClips { try? FileManager.default.removeItem(at: clip.url) } }

        for (i, seg) in segments.enumerated() {
            try checkCancel()
            let pct = pStart + (Double(i) / Double(max(1, segments.count))) * span * 0.65
            progress = pct
            let nextStart = (i + 1 < segments.count) ? segments[i + 1].start : 0
            let slotDur = nextStart > seg.start + 0.25 ? (nextStart - seg.start - 0.05) : max(0.3, seg.end - seg.start)
            let rate = KhmerNormalizer.smartRatePercent(text: seg.text, slotDuration: slotDur)
            statusText = "Khmer TTS (\(i + 1)/\(segments.count)) \(rate >= 0 ? "+\(rate)%" : "\(rate)%")..."

            var gotMP3: URL? = nil
            for attempt in 0..<3 {
                do {
                    let tryRate = (attempt == 0) ? rate : 0
                    gotMP3 = try await synthEdgeTTS(text: seg.text, isFemale: seg.speaker == "F", ratePercent: tryRate)
                    break
                } catch {
                    lastTTSErr = error.localizedDescription
                    if attempt < 2 {
                        try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 500_000_000)
                    }
                }
            }
            if gotMP3 == nil {
                skippedTTS += 1
            }
            if var mp3 = gotMP3 {
                var range = await audibleRange(mp3)
                var usedRate = rate
                // Auto fit: still too long, so ask for a faster reading (up to two tries).
                for _ in 0..<2 {
                    guard range.duration > slotDur, usedRate < AutoFit.maxRate else { break }
                    try checkCancel()
                    let faster = AutoFit.fittedRate(currentRate: usedRate, measured: range.duration, slot: slotDur)
                    guard faster > usedRate else { break }
                    statusText = "Auto fit (\(i + 1)/\(segments.count)) +\(faster)%..."
                    guard let retry = try? await synthEdgeTTS(text: seg.text, isFemale: seg.speaker == "F", ratePercent: faster) else { break }
                    try? FileManager.default.removeItem(at: mp3)
                    mp3 = retry
                    usedRate = faster
                    range = await audibleRange(mp3)
                }

                // Never overlap the previous line; squeeze whatever is still too long.
                let at = max(seg.start, voiceEnd)
                let room = max(0.3, seg.start + slotDur - at)
                let stretch = min(AutoFit.maxStretch, max(1.0, range.duration / room))
                let fitted = min(range.duration / stretch, videoSeconds - at)
                if range.duration > 0.05 && fitted > 0.05 {
                    ttsClips.append((mp3, range.start, min(range.duration, fitted * stretch), at, fitted))
                    speechWindows.append((at, at + fitted))
                    syncedSubs.append((start: at, end: min(videoSeconds, at + fitted + 0.08), text: seg.text))
                    voiceEnd = at + fitted + 0.02
                } else {
                    try? FileManager.default.removeItem(at: mp3)
                }
            }
        }

        guard !ttsClips.isEmpty else {
            throw NSError(domain: "DubEngine", code: 22, userInfo: [NSLocalizedDescriptionKey: "Khmer TTS failed for all \(segments.count) line(s): \(lastTTSErr)"])
        }

        statusText = "Mixing audio..."
        try await Task.sleep(nanoseconds: 100_000_000)

        // Mix original audio at 40% with ±1s mute ducking around every Khmer line
        var mixParams: [AVMutableAudioMixInputParameters] = []
        let audTracks = try await asset.loadTracks(withMediaType: .audio)
        if let srcA = audTracks.first,
           let dstA = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try dstA.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: srcA, at: .zero)
            let mp = AVMutableAudioMixInputParameters(track: dstA)
            let baseVol: Float = 0.40
            let pad: Double = 0.20
            let ramp: Double = 0.08
            mp.setVolume(baseVol, at: .zero)
            // Volume ramps must never overlap (iOS closes the app), so join windows that nearly touch.
            var merged: [(Double, Double)] = []
            for (a, b) in mergeWindows(speechWindows.map { (max(0, $0.0 - pad), $0.1 + pad) }) {
                if let last = merged.last, a - last.1 <= ramp * 4 {
                    merged[merged.count - 1].1 = max(last.1, b)
                } else {
                    merged.append((a, b))
                }
            }
            for (ms, me) in merged {
                let tFadeInStart = CMTime(seconds: max(0, ms - ramp), preferredTimescale: 600)
                let tMuteStart = CMTime(seconds: ms, preferredTimescale: 600)
                let tMuteEnd = CMTime(seconds: me, preferredTimescale: 600)
                let tFadeOutEnd = CMTime(seconds: me + ramp, preferredTimescale: 600)
                if tMuteStart > tFadeInStart {
                    mp.setVolumeRamp(fromStartVolume: baseVol, toEndVolume: 0.0, timeRange: CMTimeRange(start: tFadeInStart, end: tMuteStart))
                }
                mp.setVolume(0.0, at: tMuteStart)
                mp.setVolumeRamp(fromStartVolume: 0.0, toEndVolume: baseVol, timeRange: CMTimeRange(start: tMuteEnd, end: tFadeOutEnd))
            }
            mixParams.append(mp)
        }

        // Insert Khmer TTS voice track
        if let voiceTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            for clip in ttsClips {
                let ca = AVURLAsset(url: clip.url)
                if let tr = try? await ca.loadTracks(withMediaType: .audio).first {
                    let at = CMTime(seconds: clip.at, preferredTimescale: 48000)
                    let length = CMTime(seconds: clip.length, preferredTimescale: 48000)
                    let source = CMTimeRange(start: CMTime(seconds: clip.from, preferredTimescale: 48000), duration: length)
                    do {
                        try voiceTrack.insertTimeRange(source, of: tr, at: at)
                        voiceTrack.scaleTimeRange(
                            CMTimeRange(start: at, duration: length),
                            toDuration: CMTime(seconds: clip.fitted, preferredTimescale: 48000)
                        )
                    } catch {
                        lastTTSErr = error.localizedDescription
                    }
                }
            }
            // Keeps the voice pitch natural when a line is sped up.
            let voiceMix = AVMutableAudioMixInputParameters(track: voiceTrack)
            voiceMix.audioTimePitchAlgorithm = .spectral
            mixParams.append(voiceMix)
        }

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = mixParams

        statusText = "Preparing subtitles..."
        try await Task.sleep(nanoseconds: 100_000_000)

        // Overlay Khmer Subtitles + PNG Logo using CoreAnimation (native CoreText Khmer shaping!)
        let hasLogo = logoConfig.enabled && !logoConfig.path.isEmpty && FileManager.default.fileExists(atPath: logoConfig.path)
        var videoComp: AVMutableVideoComposition? = nil
        if burnSubtitles || hasLogo {
            let vc = AVMutableVideoComposition()
            vc.renderSize = renderSize
            vc.frameDuration = CMTime(value: 1, timescale: 30)
            let instr = AVMutableVideoCompositionInstruction()
            instr.timeRange = CMTimeRange(start: .zero, duration: dur)
            let li = AVMutableVideoCompositionLayerInstruction(assetTrack: dstV)
            li.setTransform(prefT, at: .zero)
            instr.layerInstructions = [li]
            vc.instructions = [instr]

            let parent = CALayer()
            let vLayer = CALayer()
            parent.frame = CGRect(origin: .zero, size: renderSize)
            vLayer.frame = parent.bounds
            parent.addSublayer(vLayer)

            if burnSubtitles {
                let scaledFS = max(16, CGFloat(subStyle.fontSize) * (renderSize.height / 720.0))
                let uiCol = UIColor(hex: subStyle.colorHex).cgColor
                let centerX = CGFloat(subStyle.posX) * renderSize.width
                let centerY = (1.0 - CGFloat(subStyle.posY)) * renderSize.height
                let maxW = renderSize.width * 0.90

                let khFont = UIFont.systemFont(ofSize: scaledFS, weight: .semibold)
                let activeSubs = syncedSubs.isEmpty ? segments.map { (start: $0.start, end: $0.end, text: $0.text) } : syncedSubs
                for sub in activeSubs {
                    let tl = CATextLayer()
                    tl.string = sub.text
                    tl.font = khFont
                    tl.fontSize = scaledFS
                    tl.foregroundColor = uiCol
                    tl.backgroundColor = UIColor.black.withAlphaComponent(0.65).cgColor
                    tl.cornerRadius = 8
                    tl.alignmentMode = .center
                    tl.isWrapped = true
                    tl.contentsScale = 1.0
                    let padX = scaledFS * 0.9
                    let padY = scaledFS * 0.75
                    let measureW = max(scaledFS * 2, maxW - padX)
                    let rect = (sub.text as NSString).boundingRect(
                        with: CGSize(width: measureW, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                        attributes: [.font: khFont],
                        context: nil
                    )
                    let w = min(maxW, ceil(rect.width) + padX)
                    let h = max(scaledFS * 2.0, ceil(rect.height) + padY)
                    let clampedX = max(w / 2 + 8, min(renderSize.width - w / 2 - 8, centerX))
                    let clampedY = max(h / 2 + 8, min(renderSize.height - h / 2 - 8, centerY))
                    tl.frame = CGRect(x: clampedX - w / 2, y: clampedY - h / 2, width: w, height: h)
                    tl.opacity = 0

                    let anim = CAKeyframeAnimation(keyPath: "opacity")
                    anim.values = [0, 1, 1, 0]
                    anim.keyTimes = [0, 0.01, 0.99, 1]
                    anim.beginTime = AVCoreAnimationBeginTimeAtZero + sub.start
                    anim.duration = max(0.25, min(8.0, sub.end - sub.start))
                    anim.isRemovedOnCompletion = false
                    tl.add(anim, forKey: "vis")
                    parent.addSublayer(tl)
                }
            }

            if hasLogo, let img = UIImage(contentsOfFile: logoConfig.path)?.cgImage {
                let ll = CALayer()
                ll.contents = img
                ll.contentsGravity = .resizeAspect
                let lw = renderSize.width * CGFloat(logoConfig.sizeFrac)
                let lh = lw * (CGFloat(img.height) / max(1, CGFloat(img.width)))
                let cx = CGFloat(logoConfig.posX) * renderSize.width
                let cy = (1.0 - CGFloat(logoConfig.posY)) * renderSize.height
                ll.frame = CGRect(x: cx - lw / 2, y: cy - lh / 2, width: lw, height: lh)
                parent.addSublayer(ll)
            }

            vc.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: vLayer, in: parent)
            videoComp = vc
        }

        progress = pStart + span * 0.85
        statusText = "Exporting MP4..."
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("dub_\(UUID().uuidString).mp4")
        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "DubEngine", code: 11, userInfo: [NSLocalizedDescriptionKey: "Cannot create MP4 exporter."])
        }
        exporter.outputURL = outURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        exporter.audioMix = audioMix
        if let vc = videoComp { exporter.videoComposition = vc }
        await exporter.export()
        if exporter.status != .completed {
            throw exporter.error ?? NSError(domain: "DubEngine", code: 12, userInfo: [NSLocalizedDescriptionKey: "MP4 export failed."])
        }
        progress = pEnd
        return outURL
    }

    // MARK: - 5. Split Video (1/3/5/10/15/20 min)
    func splitVideo(url: URL, minutes: Int) async throws -> [URL] {
        guard minutes > 0 else { return [url] }
        let asset = AVURLAsset(url: url)
        let dur = CMTimeGetSeconds(try await asset.load(.duration))
        let segSec = Double(minutes * 60)
        if dur <= segSec + 1 { return [url] }
        var out: [URL] = []
        var offset = 0.0
        var idx = 1
        while offset < dur {
            try checkCancel()
            statusText = "Splitting part \(idx)..."
            let len = min(segSec, dur - offset)
            let pURL = FileManager.default.temporaryDirectory.appendingPathComponent("part\(idx)_\(UUID().uuidString).mp4")
            guard let exp = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { break }
            exp.outputURL = pURL
            exp.outputFileType = .mp4
            exp.timeRange = CMTimeRange(
                start: CMTime(seconds: offset, preferredTimescale: 600),
                duration: CMTime(seconds: len, preferredTimescale: 600)
            )
            await exp.export()
            if exp.status == .completed { out.append(pURL) }
            offset += segSec
            idx += 1
        }
        return out.isEmpty ? [url] : out
    }

    // MARK: - 6. Save MP4 only to Photos Library
    func saveToPhotos(videoURL: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "DubEngine", code: 13, userInfo: [NSLocalizedDescriptionKey: "Photos permission denied."])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL)
        }
    }

    // MARK: - 7. Bilibili cookie-free downloader (NO SESSDATA)
    func downloadBilibili(rawURL: String) async throws -> URL {
        statusText = "Fetching Bilibili info..."
        progress = 0.10
        var resolved = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolved.lowercased().contains("b23.tv"), let u = URL(string: resolved) {
            let (_, resp) = try await URLSession.shared.data(from: u)
            if let finalU = resp.url?.absoluteString { resolved = finalU }
        }
        guard let rx = try? NSRegularExpression(pattern: "(BV[0-9A-Za-z]{10})"),
              let m = rx.firstMatch(in: resolved, range: NSRange(resolved.startIndex..., in: resolved)),
              let r = Range(m.range(at: 1), in: resolved) else {
            throw NSError(domain: "DubEngine", code: 14, userInfo: [NSLocalizedDescriptionKey: "Paste a valid bilibili.com/video/BV... or b23.tv link."])
        }
        let bvid = String(resolved[r])
        var cookie = ""
        if let spiURL = URL(string: "https://api.bilibili.com/x/frontend/finger/spi") {
            var sreq = URLRequest(url: spiURL)
            sreq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            if let (sd, _) = try? await URLSession.shared.data(for: sreq),
               let sj = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
               let d = sj["data"] as? [String: Any],
               let b3 = d["b_3"] as? String {
                cookie = "buvid3=\(b3)" + ((d["b_4"] as? String).map { "; buvid4=\($0)" } ?? "")
            }
        }
        func makeReq(_ urlStr: String) -> URLRequest {
            var req = URLRequest(url: URL(string: urlStr)!, timeoutInterval: 30)
            req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
            req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
            return req
        }
        let (vd, _) = try await URLSession.shared.data(for: makeReq("https://api.bilibili.com/x/web-interface/view?bvid=\(bvid)"))
        guard let vj = try JSONSerialization.jsonObject(with: vd) as? [String: Any],
              let data = vj["data"] as? [String: Any],
              let cid = data["cid"] as? Int else {
            throw NSError(domain: "DubEngine", code: 15, userInfo: [NSLocalizedDescriptionKey: "Bilibili video info unavailable."])
        }
        let playURL = "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&cid=\(cid)&qn=64&fnval=0&platform=html5&high_quality=1"
        let (pd, _) = try await URLSession.shared.data(for: makeReq(playURL))
        guard let pj = try JSONSerialization.jsonObject(with: pd) as? [String: Any],
              let pdata = pj["data"] as? [String: Any],
              let durl = pdata["durl"] as? [[String: Any]],
              let streamStr = durl.first?["url"] as? String else {
            throw NSError(domain: "DubEngine", code: 16, userInfo: [NSLocalizedDescriptionKey: "Could not get Bilibili MP4 stream."])
        }
        progress = 0.35
        statusText = "Downloading Bilibili MP4..."
        let (mp4Data, _) = try await URLSession.shared.data(for: makeReq(streamStr))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(bvid).mp4")
        try mp4Data.write(to: out)
        progress = 1.0
        statusText = "Bilibili download complete!"
        return out
    }

    private func mergeWindows(_ items: [(Double, Double)]) -> [(Double, Double)] {
        let sorted = items.sorted { $0.0 < $1.0 }
        var out: [(Double, Double)] = []
        for (a, b) in sorted where b > a {
            if let last = out.last, a <= last.1 {
                out[out.count - 1].1 = max(last.1, b)
            } else {
                out.append((a, b))
            }
        }
        return out
    }
}
