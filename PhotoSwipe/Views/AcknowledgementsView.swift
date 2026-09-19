import SwiftUI

/// Settings ▸ Acknowledgements: surfaces the third-party attribution the app
/// owes — the bundled and optional research models, plus the MIT notices for
/// the tokenizer files and DMScrollBar. Mirrors THIRD_PARTY_LICENSES.md.
struct AcknowledgementsView: View {
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text("AuraFace-v1")
                        .font(.headline)
                    Text("On-device face embedding model used by the People feature.")
                        .foregroundStyle(.secondary)

                    Link("huggingface.co/fal/AuraFace-v1",
                         destination: URL(string: "https://huggingface.co/fal/AuraFace-v1")!)
                        .font(.footnote)

                    Divider()

                    Group {
                        Text("License: ").bold() + Text("Apache License 2.0")
                        Text("Conversion: ").bold() + Text("glintr100.onnx → Core ML fp16")
                    }
                    .font(.footnote)
                }
                .padding(.vertical, 6)
            } header: {
                Text("Bundled model")
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("PE-Core-S16-384")
                        .font(.headline)
                    Text("Natural-language search model, converted locally to Core ML.")
                        .foregroundStyle(.secondary)
                    Link("github.com/facebookresearch/perception_models",
                         destination: URL(string: "https://github.com/facebookresearch/perception_models")!)
                        .font(.footnote)
                    Text("Apache License 2.0 · split image/text Core ML conversion at Float16 internal precision")
                        .font(.footnote)
                    Text("Tokenizer ported from OpenCLIP (mlfoundations/open_clip), MIT.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } header: {
                Text("Search model")
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("DMScrollBar")
                        .font(.headline)
                    Text("Interactive scrollbar used by the library grids.")
                        .foregroundStyle(.secondary)
                    Link("github.com/batanus/DMScrollBar",
                         destination: URL(string: "https://github.com/batanus/DMScrollBar")!)
                        .font(.footnote)
                    Text("MIT License · pinned to 52b6624")
                        .font(.footnote)
                }
                .padding(.vertical, 6)
            } header: {
                Text("Dependency")
            }

            Section("License text") {
                Text(modelLicenses)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

        }
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var modelLicenses: String {
        guard let url = Bundle.main.url(forResource: "ModelLicenses", withExtension: "txt") else {
            return "License text unavailable."
        }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? "License text unavailable."
    }
}

#Preview {
    NavigationStack {
        AcknowledgementsView()
    }
}
