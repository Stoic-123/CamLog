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
                    if clips.isEmpty {
                        ContentUnavailableView(
                            "No Recorded Clips",
                            systemImage: "film",
                            description: Text("Recorded 10-bit Apple Log videos appear here and save automatically to Photos.")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(clips) { clip in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(clip.url.lastPathComponent)
                                        .font(.system(.subheadline, design: .monospaced))
                                        .fontWeight(.medium)
                                        .foregroundStyle(.primary)
                                    Text("\(Self.formatBytes(clip.sizeBytes)) · \(clip.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                ShareLink(item: clip.url) {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .frame(width: 44, height: 44)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Share \(clip.url.lastPathComponent)")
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
                } header: {
                    if !clips.isEmpty {
                        Text("Clips (\(clips.count))")
                    }
                } footer: {
                    Text("For uncompressed USB transfer on Windows, open Apple Devices or iTunes → File Sharing → Log Cam → Captures.")
                }
            }
            .navigationTitle("Captures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear(perform: reloadClips)
        }
        .tint(.white)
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
