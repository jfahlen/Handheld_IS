import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                VStack(alignment: .leading) {
                    Text("Handheld IS").font(.headline)
                    Text(model.status).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let a = model.accuracyM { Text("±\(Int(a)) m").font(.caption).foregroundStyle(.secondary) }
                @Bindable var m = model
                if !model.scenes.isEmpty {
                    Menu {
                        Picker("Dataset", selection: $m.selectedScene) {
                            Text("Auto (newest at my location)").tag(String?.none)
                            ForEach(model.scenes) { sc in
                                let here = model.covering.contains(sc.id)
                                Label(sc.label + (here ? "" : " — not at my location"),
                                      systemImage: here ? "location.fill" : "location.slash")
                                    .tag(Optional(sc.id))
                            }
                        }
                    } label: { Image(systemName: "square.stack.3d.up") }
                }
                Menu {
                    Picker("Display", selection: $m.displayMode) {
                        ForEach(DisplayMode.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
                    }
                } label: { Image(systemName: model.displayMode.icon) }
                Button { model.recenter() } label: { Image(systemName: "location.fill") }
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
            .padding(.horizontal)
            if let p = model.download {
                ProgressView(value: Double(p.done), total: Double(max(p.total, 1))) {
                    Text("Downloading reflectance tile… \(p.done / 1_000_000) of \(p.total / 1_000_000) MB").font(.caption2)
                }
                .padding(.horizontal)
            }
            MapImageView().frame(maxHeight: .infinity).clipped()
            SpectrumView().frame(height: 240).padding(.horizontal)
        }
        .padding(.vertical, 8)
        .sheet(isPresented: $showSettings) { SettingsView() }
        .task {
            try? await Task.sleep(for: .milliseconds(500))
            if !model.signedIn { showSettings = true }
        }
        .onChange(of: scenePhase) { _, p in if p == .active { model.appBecameActive() } }
    }
}
