import SwiftUI

/// Credentials for every transcription model, plus the language hint.
/// Values are written to ~/Library/Application Support/Murmur/secrets.env (0600).
struct SettingsView: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section {
                Picker("Model", selection: $settings.providerID) {
                    ForEach(ProviderRegistry.all, id: \.id) { Text($0.displayName).tag($0.id) }
                }
                TextField("Language", text: $settings.languageCode, prompt: Text("Auto-detect (e.g. en)"))
            } header: {
                Text("Transcription")
            }

            // One section per credential set (all Vercel models share one key).
            ForEach(credentialSets, id: \.id) { descriptor in
                ProviderSection(descriptor: descriptor, secrets: settings.secrets)
            }

            Section {
                Text("Stored locally in \(settings.secrets.fileURL.path)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 560)
    }

    private var credentialSets: [ProviderDescriptor] {
        var seen = Set<String>()
        return ProviderRegistry.all.filter { d in
            seen.insert(d.fields.map(\.key).joined(separator: ",")).inserted
        }
    }
}

private struct ProviderSection: View {
    let descriptor: ProviderDescriptor
    let secrets: SecretsStore
    @State private var values: [String: String] = [:]
    @State private var saved = false
    @State private var configured = false

    var body: some View {
        Section {
            ForEach(descriptor.fields, id: \.key) { field in
                if field.isSecret {
                    SecureField(field.label, text: binding(field.key), prompt: Text(field.placeholder))
                } else {
                    TextField(field.label, text: binding(field.key), prompt: Text(field.placeholder))
                }
            }
            HStack {
                if configured {
                    Label("Set up", systemImage: "checkmark.circle.fill").foregroundColor(.green)
                } else {
                    Label("Not set up", systemImage: "exclamationmark.circle").foregroundColor(.secondary)
                }
                Spacer()
                Button(saved ? "Saved" : "Save") {
                    for f in descriptor.fields { secrets.set(values[f.key] ?? "", for: f.key) }
                    configured = descriptor.isConfigured(secrets)
                    saved = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { saved = false }
                }
            }
            .font(.callout)
        } header: {
            Text(descriptor.group ?? descriptor.displayName)
        } footer: {
            if descriptor.group == "Vercel AI Gateway" {
                Text("One key for Gemini Live, Grok STT, GPT Live / Realtime Whisper, MAI-Transcribe-2 and Scribe Realtime.")
                    .font(.caption).foregroundColor(.secondary)
            } else if descriptor.id == "azure-mai" {
                Text("Needs a Microsoft Foundry resource with a MAI-Transcribe-2-Streaming deployment (public preview).")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .onAppear {
            values = descriptor.config(from: secrets)
            configured = descriptor.isConfigured(secrets)
        }
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0; saved = false })
    }
}
