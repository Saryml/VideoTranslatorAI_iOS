import Foundation

/// Microsoft Edge "Read Aloud" TTS over WebSocket (unofficial service, no API key).
/// Protocol and token follow rany2/edge-tts 7.3.1 (LGPL-3.0).
enum EdgeTTS {
    private static let token = "6A5AA1D4EAFF4E9FB37E23D68491D6F4"
    private static let chromium = "143.0.3650.75"
    private static var clockSkew: TimeInterval = 0

    private static func fail(_ message: String, code: Int = 9) -> NSError {
        NSError(domain: "EdgeTTS", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Returns MP3 data for one chunk of text.
    static func synthesize(text: String, voice: String, ratePercent: Int) async throws -> Data {
        var comps = URLComponents(string: "wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1")!
        comps.queryItems = [
            URLQueryItem(name: "TrustedClientToken", value: token),
            URLQueryItem(name: "ConnectionId", value: newID()),
            URLQueryItem(name: "Sec-MS-GEC", value: EdgeToken.make(unixSeconds: Date().timeIntervalSince1970 + clockSkew, token: token)),
            URLQueryItem(name: "Sec-MS-GEC-Version", value: "2-\(chromium)")
        ]
        var req = URLRequest(url: comps.url!, timeoutInterval: 30)
        req.httpShouldHandleCookies = false
        let major = chromium.prefix(while: { $0 != "." })
        req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(major).0.0.0 Safari/537.36 Edg/\(major).0.0.0", forHTTPHeaderField: "User-Agent")
        req.setValue("chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold", forHTTPHeaderField: "Origin")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("muid=\(newID().uppercased());", forHTTPHeaderField: "Cookie")

        let socket = URLSession.shared.webSocketTask(with: req)
        socket.resume()
        // Stop a silent connection from hanging the whole render.
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 45_000_000_000)
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer {
            watchdog.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
        }

        do {
            let stamp = timestamp()
            let config = "X-Timestamp:\(stamp)\r\nContent-Type:application/json; charset=utf-8\r\nPath:speech.config\r\n\r\n"
                + "{\"context\":{\"synthesis\":{\"audio\":{\"metadataoptions\":{\"sentenceBoundaryEnabled\":\"false\",\"wordBoundaryEnabled\":\"false\"},\"outputFormat\":\"audio-24khz-48kbitrate-mono-mp3\"}}}}\r\n"
            try await socket.send(.string(config))

            let rate = ratePercent >= 0 ? "+\(ratePercent)%" : "\(ratePercent)%"
            let ssml = "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='km-KH'>"
                + "<voice name='\(voice)'><prosody pitch='+0Hz' rate='\(rate)' volume='+0%'>\(escape(text))</prosody></voice></speak>"
            let message = "X-RequestId:\(newID())\r\nContent-Type:application/ssml+xml\r\nX-Timestamp:\(stamp)Z\r\nPath:ssml\r\n\r\n\(ssml)"
            try await socket.send(.string(message))

            var audio = Data()
            while true {
                try Task.checkCancellation()
                switch try await socket.receive() {
                case .string(let s):
                    if s.contains("Path:turn.end") {
                        guard audio.count > 200 else { throw fail("Edge TTS returned no audio.") }
                        return audio
                    }
                case .data(let d):
                    // 2-byte big-endian header length, header, then MP3 bytes.
                    let bytes = [UInt8](d)
                    guard bytes.count >= 2 else { continue }
                    let headerLength = Int(bytes[0]) << 8 | Int(bytes[1])
                    guard bytes.count >= 2 + headerLength else { continue }
                    let header = String(decoding: bytes[2..<(2 + headerLength)], as: UTF8.self)
                    if header.contains("Path:audio") {
                        audio.append(contentsOf: bytes[(2 + headerLength)...])
                    }
                @unknown default:
                    break
                }
            }
        } catch {
            if let http = socket.response as? HTTPURLResponse, http.statusCode == 403 {
                // A wrong device clock makes the token invalid; adopt the server's time for the retry.
                if let value = http.value(forHTTPHeaderField: "Date"), let server = httpDate(value) {
                    clockSkew = server.timeIntervalSince(Date())
                }
                throw fail("Edge TTS rejected the request (HTTP 403).", code: 403)
            }
            throw error
        }
    }

    private static func newID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = format
        return f
    }

    private static func timestamp() -> String {
        formatter("EEE MMM dd yyyy HH:mm:ss 'GMT+0000 (Coordinated Universal Time)'").string(from: Date())
    }

    private static func httpDate(_ s: String) -> Date? {
        formatter("EEE, dd MMM yyyy HH:mm:ss zzz").date(from: s)
    }
}
