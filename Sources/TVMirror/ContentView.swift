import SwiftUI
import MirrorCore

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showLog = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                tvSection
                sourceSection
                soundSection
                qualitySection
            }
            .formStyle(.grouped)
            .disabled(model.isActive)

            footer
        }
        .frame(minWidth: 420, minHeight: 560)
        .task { await model.refreshAll() }
        .sheet(isPresented: $showLog) { LogView().environmentObject(model) }
    }

    // MARK: Sections

    private var tvSection: some View {
        Section {
            HStack {
                Picker("TV", selection: $model.selectedTV) {
                    if model.tvs.isEmpty { Text(model.searching ? "Searching…" : "No TV found").tag(String?.none) }
                    ForEach(model.tvs) { tv in Text(tv.name).tag(Optional(tv.id)) }
                }
                Button {
                    Task { await model.refreshTVs() }
                } label: {
                    if model.searching { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(.borderless)
                .help("Search the network again")
            }
        } header: {
            Text("Cast to")
        } footer: {
            if let tv = model.currentTV { Text("\(tv.host) · DLNA").foregroundStyle(.secondary) }
        }
    }

    private var sourceSection: some View {
        Section("Mirror") {
            Picker("Source", selection: $model.sourceMode) {
                ForEach(SourceMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if !model.canCapture {
                VStack(alignment: .leading, spacing: 8) {
                    Label("TVMirror needs Screen & System Audio Recording permission. Turn it on in System Settings, then relaunch.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .font(.callout)
                    HStack {
                        Button("Open Settings") { model.openPrivacySettings() }
                        Button("Relaunch") { model.relaunch() }
                    }
                }
            } else if model.sourceMode == .screen {
                if model.displays.count > 1 {
                    Picker("Display", selection: $model.selectedDisplay) {
                        ForEach(model.displays) { Text("\($0.title) (\($0.detail))").tag(Optional($0.id)) }
                    }
                }
                Toggle("Fill the TV (crop to 16:9)", isOn: $model.fill)
                    .help("Best for full-screen video. Turn off to see the whole screen with black bars.")
            } else {
                HStack {
                    Picker("Window", selection: $model.selectedWindow) {
                        if model.windows.isEmpty { Text("No windows").tag(String?.none) }
                        ForEach(model.windows) { w in
                            Text(w.detail.isEmpty ? w.title : "\(w.detail) — \(w.title)")
                                .lineLimit(1).tag(Optional(w.id))
                        }
                    }
                    Button { Task { await model.refreshSources() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Refresh the window list")
                }
                Text("To mirror a browser tab, pick its window; the TV shows whichever tab is open.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Show mouse pointer", isOn: $model.showCursor)
        }
    }

    private var soundSection: some View {
        Section("Sound") {
            Toggle("Play sound on the TV", isOn: $model.audio)
            if model.audio {
                Text(model.sourceMode == .window
                     ? "Sends the sound of that window's app."
                     : "Sends everything the Mac plays. Turn the Mac's volume down if you hear it twice.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var qualitySection: some View {
        Section("Quality") {
            Picker("Resolution", selection: $model.resolution) {
                ForEach(Resolution.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Frame rate", selection: $model.fps) {
                Text("30 fps").tag(30)
                Text("60 fps").tag(60)
            }
            Picker("Picture quality", selection: $model.quality) {
                ForEach(Quality.allCases) { q in
                    Text("\(q.rawValue) · \(q.bitrate(for: model.resolution) / 1_000_000) Mbps").tag(q)
                }
            }
            Toggle("Low latency", isOn: $model.lowLatency)
                .help("Shorter keyframe interval and a steadier data rate so the TV shows the picture sooner. Turn off on weak Wi-Fi.")
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 10) {
            Divider()
            HStack(alignment: .center, spacing: 10) {
                Circle()
                    .fill(model.phase == .running ? .green : model.isActive ? .orange : .secondary)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.status).lineLimit(2).font(.callout)
                    if let s = model.stats {
                        Text(String(format: "%.0f fps · %.1f Mbps · %d viewer%@", s.framesPerSecond,
                                    s.megabitsPerSecond, s.viewers, s.viewers == 1 ? "" : "s"))
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                Spacer()
                Button { showLog = true } label: { Image(systemName: "text.alignleft") }
                    .buttonStyle(.borderless)
                    .help("Show log")
            }
            .padding(.horizontal)

            Button(action: model.toggle) {
                Text(buttonTitle).frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(model.phase == .running ? .red : .accentColor)
            .disabled(!(model.canStart || model.phase == .running))
            .keyboardShortcut(.defaultAction)
            .padding([.horizontal, .bottom])
        }
    }

    private var buttonTitle: String {
        switch model.phase {
        case .idle: "Start Mirroring"
        case .starting: "Connecting…"
        case .running: "Stop Mirroring"
        case .stopping: "Stopping…"
        }
    }
}

struct LogView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            ScrollView {
                Text(model.log.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
        }
        .frame(width: 520, height: 360)
    }
}
