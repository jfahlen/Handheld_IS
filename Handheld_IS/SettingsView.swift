import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var user = ""
    @State private var password = ""
    @State private var token = ""
    @State private var busy = false
    @State private var error: String?
    @State private var cacheBytes: Int64?

    var body: some View {
        @Bindable var m = model
        NavigationStack {
            Form {
                Section {
                    if model.signedIn {
                        Label("Signed in", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                        Button("Sign out", role: .destructive) { Task { await model.signOut() } }
                    } else {
                        TextField("Username", text: $user).textContentType(.username)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password", text: $password).textContentType(.password)
                        Button(busy ? "Signing in…" : "Sign in") {
                            busy = true; error = nil
                            Task {
                                do { try await model.signIn(user: user, password: password); password = "" }
                                catch { self.error = error.localizedDescription }
                                busy = false
                            }
                        }.disabled(busy || user.isEmpty || password.isEmpty)
                        DisclosureGroup("Or paste a token") {
                            TextField("Bearer token", text: $token, axis: .vertical).lineLimit(3)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().font(.caption.monospaced())
                            Button("Use token") { Task { await model.setToken(token); token = "" } }.disabled(token.isEmpty)
                        }
                    }
                    if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                } header: { Text("NASA Earthdata Login") } footer: {
                    Text("AVIRIS-3/-5 reflectance is read directly from the ORNL DAAC cloud. The app keeps only a token (in the Keychain), never your password. Free account: urs.earthdata.nasa.gov")
                }
                Section("Window half-width") {
                    Picker("Half-width", selection: $m.halfM) {
                        ForEach([50.0, 100, 250, 500, 1000, 2000], id: \.self) { Text("\(Int($0)) m").tag($0) }
                    }.pickerStyle(.segmented)
                }
                Section {
                    HStack {
                        Text("Downloaded data")
                        Spacer()
                        Text(cacheBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…")
                            .foregroundStyle(.secondary)
                    }
                    Button("Clear cache", role: .destructive) {
                        Task { await model.data.clearDisk(); cacheBytes = await model.data.diskUsage() }
                    }
                } header: { Text("Offline cache") } footer: {
                    Text("Each 256 × 256-pixel area you visit is kept on the phone (≈ 20–60 MB), so it works again without a connection.")
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .task { cacheBytes = await model.data.diskUsage() }
        }
    }
}
