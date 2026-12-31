import SwiftUI
import UniformTypeIdentifiers

struct LUTDrawerView: View {
    @ObservedObject var lutManager: CubeLUTManager
    @Environment(\.dismiss) private var dismiss
    @State private var showFileImporter = false

    private var supportedCubeTypes: [UTType] {
        var types: [UTType] = [.data, .item]
        if let cube = UTType(filenameExtension: "cube") {
            types.insert(cube, at: 0)
        }
        return types
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Display Monitoring LUT") {
                    Picker("LUT Mode", selection: $lutManager.mode) {
                        ForEach(PreviewLUTMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.inline)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("LUT Intensity")
                            Spacer()
                            Text("\(Int(lutManager.intensity * 100))%")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $lutManager.intensity, in: 0.0...1.0)
                            .tint(.yellow)
                    }

                    Toggle(isOn: $lutManager.bakeIntoRecording) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Bake LUT into Recorded File")
                            Text(lutManager.bakeIntoRecording
                                 ? "Warning: Recorded video will have the LUT permanently baked in."
                                 : "Off (Recommended): Records pure flat 10-bit Apple Log for grading.")
                                .font(.caption)
                                .foregroundStyle(lutManager.bakeIntoRecording ? .orange : .secondary)
                        }
                    }
                }

                Section {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("Import 3D .cube LUT from Files", systemImage: "square.and.arrow.down.on.square")
                            .fontWeight(.semibold)
                            .foregroundStyle(.yellow)
                    }

                    if lutManager.savedLUTs.isEmpty {
                        Text("No custom .cube LUTs imported yet. Tap above or drop .cube files into Log Cam → LUTs via USB File Sharing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(lutManager.savedLUTs) { item in
                            Button {
                                lutManager.selectLUT(item)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .foregroundStyle(.primary)
                                        Text(item.fileURL.lastPathComponent)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if lutManager.selectedLUT?.id == item.id && lutManager.mode == .customCube {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.yellow)
                                    }
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    lutManager.deleteLUT(item)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    Text("Custom 3D .cube Library")
                }

                if let err = lutManager.lastErrorMessage {
                    Section("Notice") {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Apple Log & 3D LUTs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: supportedCubeTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let first = urls.first {
                        lutManager.importCubeFile(from: first)
                    }
                case .failure(let error):
                    lutManager.lastErrorMessage = error.localizedDescription
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
