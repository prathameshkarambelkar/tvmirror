import SwiftUI
import MirrorCore

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showLog = false
    @State private var showAddTV = false
    @State private var tvAddress = ""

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
                    else if model.selectedTV == nil { Text("Choose a TV").tag(String?.none) }
                    ForEach(model.tvs) { tv in Text(model.label(for: tv)).tag(Optional(tv.id)) }
                }
                Button {
                    Task { await model.refreshTVs() }
                } label: {
                    if model.searching { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(.borderless)
                .help("Search the network again")
                Button { model.addTVError = nil; showAddTV = true } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("Add a TV by its IP address")
                    .popover(isPresented: $showAddTV, arrowEdge: .bottom) { addTVPopover }
            }
        } header: {
            Text("Cast to")
        } footer: {
            if model.localNetworkBlocked {
                VStack(alignment: .leading, spacing: 6) {
                    Label("macOS is blocking TVMirror from finding TVs. Turn on TVMirror under Local Network, then click ↻.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Button("Open Local Network Settings") { model.openLocalNetworkSettings() }
                }
            } else if let tv = model.currentTV {
                Text([tv.host, tv.manufacturer, tv.model].filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
            } else if !model.airPlayOnlyDevices.isEmpty {
                Text("\(model.airPlayOnlyDevices.joined(separator: ", ")) only supports AirPlay. To use it, "
                     + "click Screen Mirroring in Control Center instead. If your TV isn't listed, click + and enter its IP address.")
                    .foregroundStyle(.secondary)
            } else if model.tvs.isEmpty && !model.searching {
                Text("Not listed? Click + and enter the TV's IP address (in the TV's network settings).")
                    .foregroundStyle(.secondary)
            }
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
                PermissionHelp()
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
                            Text(w.label).lineLimit(1).tag(Optional(w.id))
                        }
                    }
                    Button { Task { await model.refreshSources() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Refresh the window list")
                }
                Toggle("Fill the TV (crop to 16:9)", isOn: $model.fillWindow)
                    .help("Crops the middle of the window to the TV's shape, so there are no black bars. "
                          + "Turn off to see the whole window.")
                if model.currentSource?.visibility == .hidden {
                    Text("This window is minimized. The TV shows black until you restore it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("To mirror a browser tab, pick its window; the TV shows whichever tab is open. If the app opens a new window (e.g. full-screen video), the mirror follows it.")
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
                .disabled(model.compatibility)
            Toggle("Compatibility mode", isOn: $model.compatibility)
                .help("For TVs that show nothing, a black screen or stutter: a simpler video format, at most 30 fps, a bit more delay.")
            if model.compatibility {
                Text("Simpler video for older TVs: at most 30 fps and 8 Mbps, slightly more delay.")
                    .font(.caption).foregroundStyle(.secondary)
            }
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
                if model.tvNotWatching {
                    Button("Send to TV Again") { model.resendToTV() }
                        .controlSize(.small)
                }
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
            .disabled(!(model.canStart || model.phase == .running || model.phase == .starting))
            .keyboardShortcut(.defaultAction)
            .padding([.horizontal, .bottom])
        }
    }

    private var addTVPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add a TV by IP address").font(.headline)
            Text("Find it in the TV's network settings.").font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField("192.168.1.20", text: $tvAddress)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 160)
                    .onSubmit { addTV() }
                Button("Add") { addTV() }
                    .disabled(tvAddress.isEmpty || model.addingTV)
                if model.addingTV { ProgressView().controlSize(.small) }
            }
            if let err = model.addTVError {
                Text(err).font(.caption).foregroundStyle(.orange).frame(width: 240, alignment: .leading)
            }
        }
        .padding()
    }

    private func addTV() {
        Task {
            await model.addTV(address: tvAddress)
            if model.addTVError == nil { showAddTV = false; tvAddress = "" }
        }
    }

    private var buttonTitle: String {
        switch model.phase {
        case .idle: "Start Mirroring"
        case .starting: "Cancel"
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

/// Shown when screen capture isn't allowed: a 3-step guide with an app icon
/// the user can drag straight into System Settings' Screen Recording list.
struct PermissionHelp: View {
    @EnvironmentObject var model: AppModel
    private let appURL = Bundle.main.bundleURL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("TVMirror needs permission to record the screen.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.callout.weight(.semibold))

            step(1) {
                HStack {
                    Text("Open Screen & System Audio Recording settings")
                    Spacer()
                    Button("Open Settings") { model.openPrivacySettings() }
                }
            }
            step(2) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Drag this icon into the list, then switch it on:")
                    HStack(spacing: 10) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                            .resizable()
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("TVMirror").font(.headline)
                            Text("Drag me").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "hand.draw").foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                        .foregroundStyle(.secondary))
                    .contentShape(Rectangle())
                    .onDrag { NSItemProvider(object: appURL as NSURL) }
                    .help("Drag into System Settings › Privacy & Security › Screen & System Audio Recording")
                    if appURL.pathExtension != "app" {
                        Text("Running outside an app bundle: build with scripts/build-app.sh first.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            step(3) {
                HStack {
                    Text("Relaunch TVMirror so the permission takes effect")
                    Spacer()
                    Button("Relaunch") { model.relaunch() }
                }
            }
            if let err = model.captureError {
                Text("Details: \(err)").font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(.vertical, 4)
    }

    private func step<C: View>(_ n: Int, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(n)")
                .font(.caption.weight(.bold))
                .frame(width: 18, height: 18)
                .background(Circle().fill(.tint.opacity(0.2)))
            content().font(.callout)
        }
    }
}
