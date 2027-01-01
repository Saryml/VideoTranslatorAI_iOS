import PhotosUI
import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var engine = DubEngine()
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var videoQueue: [URL] = []
    @State private var transcribeEngine: TranscribeEngineOption = .appleSpeech
    @State private var speechLang: SpeechLangOption = .zh
    @State private var translateEngine: TranslateEngineOption = .googleFree
    @State private var splitOption: SplitOption = .none
    @State private var burnSubtitles: Bool = false
    @State private var apiKey: String = UserDefaults.standard.string(forKey: "gemini_api_key") ?? ""
    @State private var azureKey: String = UserDefaults.standard.string(forKey: "azure_speech_key") ?? ""
    @AppStorage("azure_speech_region") private var azureRegion: String = "southeastasia"
    @State private var biliURL: String = ""
    @State private var subStyle = SubStyle()
    @State private var logoConfig = LogoConfig()
    @State private var showPreview = false
    @State private var alertMsg: String? = nil

    var body: some View {
        ZStack {
            Color(hex: "#090d16").ignoresSafeArea()
            VStack(spacing: 10) {
                Text("Video Translator AI by SARY")
                    .font(.headline.bold())
                    .foregroundColor(.white)
                    .padding(.top, 8)

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        // 1. Video Queue
                        Text("1. Video Files Queue").font(.caption.bold()).foregroundColor(.gray)
                        HStack {
                            PhotosPicker(selection: $pickerItems, matching: .videos) {
                                Label("Add Videos", systemImage: "plus.circle.fill")
                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                    .background(Color(hex: "#10b981")).foregroundColor(.white).bold().cornerRadius(8)
                            }
                            Button("Clear") {
                                videoQueue.removeAll()
                                pickerItems.removeAll()
                            }
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(Color(hex: "#b91c1c")).foregroundColor(.white).bold().cornerRadius(8)
                        }
                        if !videoQueue.isEmpty {
                            Text("Queue: \(videoQueue.count) video(s)\n" + videoQueue.enumerated().map { "\($0.offset + 1). \($0.element.lastPathComponent)" }.joined(separator: "\n"))
                                .font(.caption2)
                                .foregroundColor(.green)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(hex: "#0f172a"))
                                .cornerRadius(8)
                        }

                        // 2. Transcribe Engine + Paste API Key
                        Text("2. Transcribe Engine").font(.caption.bold()).foregroundColor(.gray)
                        Picker("Transcribe", selection: $transcribeEngine) {
                            ForEach(TranscribeEngineOption.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: .infinity).padding(6)
                        .background(Color(hex: "#0f766e")).cornerRadius(8).tint(.white)

                        HStack {
                            Picker("Lang", selection: $speechLang) {
                                ForEach(SpeechLangOption.allCases) { Text($0.shortLabel).tag($0) }
                            }
                            .pickerStyle(.menu)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color(hex: "#1e293b")).cornerRadius(8).tint(.white)

                            SecureField("Tap Paste + Save", text: .constant(apiKey))
                                .disabled(true)
                                .padding(8).background(Color(hex: "#0b1120")).cornerRadius(8)

                            Button("Paste + Save") {
                                if let s = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                                    apiKey = s
                                    UserDefaults.standard.set(s, forKey: "gemini_api_key")
                                    engine.statusText = "API Key pasted & saved!"
                                }
                            }
                            .font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 9)
                            .background(Color(hex: "#0284c7")).foregroundColor(.white).cornerRadius(8)
                        }

                        Text("Khmer Voice (Azure Speech)").font(.caption.bold()).foregroundColor(.gray)
                        HStack {
                            TextField("Region", text: $azureRegion)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .frame(width: 120)
                                .padding(8).background(Color(hex: "#0b1120")).cornerRadius(8)
                            SecureField("Azure key", text: $azureKey)
                                .padding(8).background(Color(hex: "#0b1120")).cornerRadius(8)
                                .onChange(of: azureKey) { v in
                                    UserDefaults.standard.set(v.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "azure_speech_key")
                                }
                        }

                        // 3. Translate & Split
                        Text("3. Translate & Split Options").font(.caption.bold()).foregroundColor(.gray)
                        Picker("Translate", selection: $translateEngine) {
                            ForEach(TranslateEngineOption.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: .infinity).padding(6)
                        .background(Color(hex: "#1e293b")).cornerRadius(8).tint(.white)

                        HStack {
                            Picker("Split", selection: $splitOption) {
                                ForEach(SplitOption.allCases) { Text($0.label).tag($0) }
                            }
                            .pickerStyle(.menu)
                            .frame(maxWidth: .infinity).padding(6)
                            .background(Color(hex: "#1e293b")).cornerRadius(8).tint(.white)

                            Button("Split Now") { runSplitOnly() }
                                .disabled(engine.isBusy || videoQueue.isEmpty || splitOption == .none)
                                .font(.caption.bold()).padding(.horizontal, 12).padding(.vertical, 10)
                                .background(Color.orange).foregroundColor(.white).cornerRadius(8)
                        }

                        HStack {
                            Toggle("Burn Khmer Subtitles", isOn: $burnSubtitles)
                                .font(.caption).foregroundColor(.white)
                            Button("Preview Sub/Logo") { showPreview = true }
                                .disabled(videoQueue.isEmpty)
                                .font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 8)
                                .background(Color.purple).foregroundColor(.white).cornerRadius(8)
                        }

                        // Main Action Bar
                        HStack {
                            Button("START (all video)") { runBatch() }
                                .disabled(engine.isBusy || videoQueue.isEmpty)
                                .frame(maxWidth: .infinity).padding(.vertical, 12)
                                .background(Color(hex: "#0d9488")).foregroundColor(.white).bold().cornerRadius(8)

                            Button("Stop") { engine.cancel() }
                                .disabled(!engine.isBusy)
                                .padding(.horizontal, 16).padding(.vertical, 12)
                                .background(Color(hex: "#b91c1c")).foregroundColor(.white).bold().cornerRadius(8)
                        }

                        // Bilibili Downloader (cookie-free, NO SESSDATA)
                        Text("Download Video Bilibili (No SESSDATA)").font(.caption.bold()).foregroundColor(.gray)
                        HStack {
                            TextField("Tap Paste for Bilibili URL", text: .constant(biliURL))
                                .disabled(true)
                                .font(.caption).padding(8)
                                .background(Color(hex: "#0b1120")).cornerRadius(8)
                            Button("Paste") {
                                if let s = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                                    biliURL = s
                                }
                            }
                            .font(.caption.bold()).padding(.horizontal, 12).padding(.vertical, 9)
                            .background(Color(hex: "#0284c7")).foregroundColor(.white).cornerRadius(8)
                        }
                        Button("Download") { runBilibiliDownload() }
                            .disabled(engine.isBusy || biliURL.isEmpty)
                            .frame(maxWidth: .infinity).padding(.vertical, 10)
                            .background(Color(hex: "#059669")).foregroundColor(.white).bold().cornerRadius(8)
                    }
                    .padding(.horizontal, 12)
                }

                // Bottom progress bar
                VStack(spacing: 4) {
                    HStack {
                        ProgressView(value: engine.progress, total: 1.0)
                            .tint(.green)
                        Text("\(Int(engine.progress * 100))%")
                            .font(.caption.bold()).foregroundColor(.green).frame(width: 40, alignment: .trailing)
                    }
                    Text(engine.statusText)
                        .font(.caption)
                        .foregroundColor(.cyan)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
        }
        .onChange(of: pickerItems) { items in
            guard !items.isEmpty else { return }
            Task {
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        let out = FileManager.default.temporaryDirectory.appendingPathComponent("vid_\(UUID().uuidString.prefix(8)).mp4")
                        try? data.write(to: out)
                        if !videoQueue.contains(out) { videoQueue.append(out) }
                    }
                }
                pickerItems = []
                engine.statusText = "Added \(videoQueue.count) video(s)."
            }
        }
        .sheet(isPresented: $showPreview) {
            if let first = videoQueue.first {
                PreviewEditorView(videoURL: first, subStyle: $subStyle, logoConfig: $logoConfig, burnSubtitles: $burnSubtitles)
            }
        }
        .alert("Status", isPresented: Binding(get: { alertMsg != nil }, set: { if !$0 { alertMsg = nil } })) {
            Button("OK") {}
        } message: {
            Text(alertMsg ?? "")
        }
    }

    private func runBilibiliDownload() {
        engine.reset()
        engine.isBusy = true
        Task {
            defer { engine.isBusy = false }
            do {
                let mp4 = try await engine.downloadBilibili(rawURL: biliURL)
                videoQueue.append(mp4)
                try await engine.saveToPhotos(videoURL: mp4)
                alertMsg = "Downloaded & added to queue! Saved to Photos."
            } catch {
                alertMsg = "Download Error: \(error.localizedDescription)"
            }
        }
    }

    private func runSplitOnly() {
        let queue = videoQueue
        let mins = splitOption.rawValue
        engine.reset()
        engine.isBusy = true
        Task {
            defer { engine.isBusy = false }
            do {
                var count = 0
                for v in queue {
                    let parts = try await engine.splitVideo(url: v, minutes: mins)
                    for p in parts where p != v {
                        try await engine.saveToPhotos(videoURL: p)
                        count += 1
                    }
                }
                engine.progress = 1.0
                engine.statusText = "Split done! Saved \(count) part(s)."
                alertMsg = "Split complete! Saved \(count) MP4 part(s) to Photos."
            } catch {
                alertMsg = "Split Error: \(error.localizedDescription)"
            }
        }
    }

    private func runBatch() {
        let key = azureKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            alertMsg = "Enter your Azure Speech key first (needed for the Khmer voice)."
            return
        }
        engine.azureKey = key
        engine.azureRegion = azureRegion
        UIApplication.shared.isIdleTimerDisabled = true // Keep Alive always on
        var runQueue = videoQueue
        let mins = splitOption.rawValue
        engine.reset()
        engine.isBusy = true
        Task {
            defer {
                engine.isBusy = false
                UIApplication.shared.isIdleTimerDisabled = false
            }
            do {
                if mins > 0 {
                    var expanded: [URL] = []
                    for v in runQueue {
                        let parts = try await engine.splitVideo(url: v, minutes: mins)
                        expanded.append(contentsOf: parts)
                    }
                    runQueue = expanded
                }
                let total = max(1, runQueue.count)
                for (idx, vid) in runQueue.enumerated() {
                    let base = Double(idx) / Double(total)
                    let span = 1.0 / Double(total)
                    let segs = try await engine.transcribe(
                        videoURL: vid, engine: transcribeEngine, language: speechLang, apiKey: apiKey,
                        pStart: base, pEnd: base + span * 0.30
                    )
                    let km = try await engine.translate(
                        segments: segs, engine: translateEngine, apiKey: apiKey,
                        pStart: base + span * 0.30, pEnd: base + span * 0.55
                    )
                    let mp4 = try await engine.render(
                        videoURL: vid, segments: km, burnSubtitles: burnSubtitles,
                        subStyle: subStyle, logoConfig: logoConfig,
                        pStart: base + span * 0.55, pEnd: base + span * 0.96
                    )
                    try await engine.saveToPhotos(videoURL: mp4)
                }
                engine.progress = 1.0
                engine.statusText = "Done! (\(runQueue.count)/\(runQueue.count)) — 100%"
                alertMsg = "Completed \(runQueue.count) video(s)! Saved MP4 only to Photos."
            } catch {
                engine.statusText = "Error: \(error.localizedDescription)"
                alertMsg = "Auto Batch Error: \(error.localizedDescription)"
            }
        }
    }
}
