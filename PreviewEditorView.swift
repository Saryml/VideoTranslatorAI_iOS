import AVFoundation
import PhotosUI
import SwiftUI

struct PreviewEditorView: View {
    let videoURL: URL
    @Binding var subStyle: SubStyle
    @Binding var logoConfig: LogoConfig
    @Binding var burnSubtitles: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var frameImage: UIImage? = nil
    @State private var logoPickerItem: PhotosPickerItem? = nil
    @State private var duration: Double = 10
    @State private var seekTime: Double = 1

    private let colors = [("Yellow", "#FFFF00"), ("White", "#FFFFFF"), ("Cyan", "#00FFFF"), ("Green", "#00FF00")]

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                GeometryReader { geo in
                    ZStack {
                        Color.black
                        if let img = frameImage {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .overlay(
                                    GeometryReader { vgeo in
                                        let w = vgeo.size.width
                                        let h = vgeo.size.height

                                        // Draggable Logo PNG
                                        if logoConfig.enabled, let lg = UIImage(contentsOfFile: logoConfig.path) {
                                            let lw = w * logoConfig.sizeFrac
                                            let lh = lw * (lg.size.height / max(1, lg.size.width))
                                            Image(uiImage: lg)
                                                .resizable()
                                                .scaledToFit()
                                                .frame(width: lw, height: lh)
                                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.yellow, lineWidth: 1))
                                                .position(x: logoConfig.posX * w, y: logoConfig.posY * h)
                                                .gesture(DragGesture().onChanged { val in
                                                    logoConfig.posX = min(0.98, max(0.02, val.location.x / max(1, w)))
                                                    logoConfig.posY = min(0.98, max(0.02, val.location.y / max(1, h)))
                                                })
                                        }

                                        // Draggable Khmer Subtitle Preview (native shaping!)
                                        Text("ឧទាហរណ៍អក្សររត់ខ្មែរ")
                                            .font(.system(size: max(10, subStyle.fontSize * (h / 720.0)), weight: .bold))
                                            .foregroundColor(Color(hex: subStyle.colorHex))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(Color.black.opacity(0.6))
                                            .cornerRadius(6)
                                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.cyan, lineWidth: 1))
                                            .position(x: subStyle.posX * w, y: subStyle.posY * h)
                                            .gesture(DragGesture().onChanged { val in
                                                subStyle.posX = min(0.95, max(0.05, val.location.x / max(1, w)))
                                                subStyle.posY = min(0.95, max(0.05, val.location.y / max(1, h)))
                                            })
                                    }
                                )
                        } else {
                            ProgressView()
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .frame(maxHeight: .infinity)
                .cornerRadius(10)

                Text("Sub: (\(Int(subStyle.posX*100))%, \(Int(subStyle.posY*100))%) • Logo: (\(Int(logoConfig.posX*100))%, \(Int(logoConfig.posY*100))%)")
                    .font(.caption)
                    .foregroundColor(.cyan)

                HStack {
                    Text("Frame").font(.caption)
                    Slider(value: $seekTime, in: 0...max(1, duration)) { editing in
                        if !editing { loadFrame() }
                    }
                }
                HStack {
                    Text("Size \(Int(subStyle.fontSize))").font(.caption).frame(width: 58, alignment: .leading)
                    Slider(value: $subStyle.fontSize, in: 12...48, step: 1)
                }
                HStack {
                    Text("Logo \(Int(logoConfig.sizeFrac * 100))%").font(.caption).frame(width: 68, alignment: .leading)
                    Slider(value: $logoConfig.sizeFrac, in: 0.06...0.45)
                    PhotosPicker(selection: $logoPickerItem, matching: .images) {
                        Text("Pick Logo").font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 6).background(Color.orange).foregroundColor(.white).cornerRadius(6)
                    }
                    Button("Clear") {
                        logoConfig.enabled = false
                        logoConfig.path = ""
                    }
                    .font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 6).background(Color.red).foregroundColor(.white).cornerRadius(6)
                }
                HStack(spacing: 8) {
                    ForEach(colors, id: \.1) { name, hex in
                        Button(name) { subStyle.colorHex = hex }
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color(hex: hex))
                            .foregroundColor(.black)
                            .cornerRadius(6)
                    }
                    Button("Center X") { subStyle.posX = 0.5 }
                        .font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(Color.gray.opacity(0.4)).foregroundColor(.white).cornerRadius(6)
                }
                HStack {
                    Button("Save & Enable Burn") {
                        burnSubtitles = true
                        dismiss()
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Color.green).foregroundColor(.white).bold().cornerRadius(8)
                    Button("Cancel") { dismiss() }
                        .padding(.horizontal, 18).padding(.vertical, 12)
                        .background(Color.gray.opacity(0.35)).foregroundColor(.white).cornerRadius(8)
                }
            }
            .padding()
            .navigationTitle("Preview Sub & Logo")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task {
            let asset = AVURLAsset(url: videoURL)
            if let d = try? await asset.load(.duration) {
                duration = max(1, CMTimeGetSeconds(d))
                seekTime = min(duration, duration * 0.2)
            }
            loadFrame()
        }
        .onChange(of: logoPickerItem) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("logo_selected.png")
                    try? data.write(to: url)
                    logoConfig.path = url.path
                    logoConfig.enabled = true
                }
            }
        }
    }

    private func loadFrame() {
        let asset = AVURLAsset(url: videoURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        let t = CMTime(seconds: seekTime, preferredTimescale: 600)
        if let cg = try? gen.copyCGImage(at: t, actualTime: nil) {
            frameImage = UIImage(cgImage: cg)
        }
    }
}
