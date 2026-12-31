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
                Section("Display Transform") {
                    Picker("Monitoring Mode", selection: $lutManager.mode) {
                        ForEach(PreviewLUTMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.inline)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Intensity")
                            Spacer()
                            Text("\(Int(lutManager.intensity * 100))%")
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $lutManager.intensity, in: 0.0...1.0)
                            .tint(.white)
                    }
                    .padding(.vertical, 4)

                    Toggle(isOn: $lutManager.bakeIntoRecording) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Bake LUT into Recorded Video")
                            Text(lutManager.bakeIntoRecording
                                 ? "Active LUT will be permanently encoded into the video file."
                                 : "Records pure flat 10-bit Apple Log for post-production grading.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(Color(UIColor.systemGray))
                }

                Section("3D .cube Library") {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("Import .cube LUT…", systemImage: "plus")
                            .foregroundStyle(.primary)
                            .fontWeight(.medium)
                    }

                    if lutManager.savedLUTs.isEmpty {
                        Text("No custom 3D LUTs imported yet.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(lutManager.savedLUTs) { item in
                            Button {
                                lutManager.selectLUT(item)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name)
                                            .foregroundStyle(.primary)
                                        Text(item.fileURL.lastPathComponent)
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if lutManager.selectedLUT?.id == item.id && lutManager.mode == .customCube {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(.primary)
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
                }

                if let err = lutManager.lastErrorMessage {
                    Section("Error") {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Color & LUTs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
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
        .tint(.white)
        .preferredColorScheme(.dark)
    }
}
