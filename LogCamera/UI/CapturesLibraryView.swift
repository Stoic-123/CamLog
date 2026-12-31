import SwiftUI

struct CapturedClipItem: Identifiable {
    let id: String
    let url: URL
    let sizeBytes: Int64
    let createdAt: Date
}

struct CapturesLibraryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var clips: [CapturedClipItem] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(
                        "Clips are automatically saved to Photos AND stored here in uncompressed 10-bit Rec.2020 Apple Log. Connect your iPhone 17 to Windows (Apple Devices / iTunes → File Sharing → Log Cam → Captures) for full-speed USB transfers.",
                        systemImage: "cable.connector"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Section("Recorded 10-bit Apple Log Clips (\(clips.count))") {
                    if clips.isEmpty {
                        Text("No recorded clips yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(clips) { clip in
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(clip.url.lastPathComponent)
                                        .font(.system(.subheadline, design: .monospaced))
                                        .fontWeight(.medium)
                                    Text("\(Self.formatBytes(clip.sizeBytes)) • \(clip.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                ShareLink(item: clip.url) {
                                    Image(systemName: "square.and.arrow.up")
                                        .padding(6)
                                }
                                .buttonStyle(.borderless)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    deleteClip(clip)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Apple Log Captures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear(perform: reloadClips)
        }
        .preferredColorScheme(.dark)
    }

    private func reloadClips() {
        let dir = LogVideoRecorder.capturesDirectoryURL
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var loaded: [CapturedClipItem] = []
        for url in urls where url.pathExtension.lowercased() == "mov" {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let created = vals?.creationDate ?? Date.distantPast
            loaded.append(CapturedClipItem(id: url.lastPathComponent, url: url, sizeBytes: size, createdAt: created))
        }
        loaded.sort { $0.createdAt > $1.createdAt }
        self.clips = loaded
    }

    private func deleteClip(_ clip: CapturedClipItem) {
        try? FileManager.default.removeItem(at: clip.url)
        reloadClips()
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1024.0 {
            return String(format: "%.2f GB", mb / 1024.0)
        }
        return String(format: "%.1f MB", mb)
    }
}
