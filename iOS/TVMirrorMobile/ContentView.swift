import SwiftUI
import MirrorCore

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @State private var picker = BroadcastPicker()
    @State private var showAddTV = false
    @State private var address = ""

    var body: some View {
        NavigationStack {
            Form {
                statusSection
                tvSection
                settingsSection
                if !model.log.isEmpty { logSection }
            }
            .frame(maxWidth: 700)                       // readable on iPad
            .frame(maxWidth: .infinity)
            .navigationTitle("TVMirror")
            .refreshable { await model.refreshTVs() }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { model.addTVError = nil; address = ""; showAddTV = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add a TV by IP address")
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button { model.showSetupAgain() } label: { Image(systemName: "questionmark.circle") }
                        .accessibilityLabel("Setup guide")
                        .disabled(model.isMirroring)
                }
            }
            .alert("Add a TV", isPresented: $showAddTV) {
                TextField("192.168.1.20", text: $address)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add") { Task { await model.addTV(address: address) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter the TV's IP address. You'll find it in the TV's network settings.")
            }
            .fullScreenCover(isPresented: Binding(get: { !model.onboarded }, set: { _ in })) {
                OnboardingView { startNow in
                    guard startNow else { return }
                    // Let the setup screen close before iOS shows its broadcast sheet.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { picker.open() }
                }
                .environmentObject(model)
            }
            .overlay(alignment: .topLeading) {
                // The system broadcast picker, invisible; our Start button opens it.
                BroadcastPickerHost(picker: picker).frame(width: 1, height: 1).opacity(0.02).allowsHitTesting(false)
            }
        }
    }

    // MARK: Sections

    private var statusSection: some View {
        Section {
            if !model.sharingReady {
                Label("Mirroring can't start: this build isn't signed with a team. Choose your team under Signing & Capabilities in Xcode (see the README).",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
            }
            VStack(spacing: 14) {
                Image(systemName: model.isMirroring ? "tv.inset.filled" : "tv")
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(model.isMirroring ? Color.accentColor : .secondary)
                    .symbolEffect(.pulse, isActive: model.status.state == .starting)
                Text(statusText)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if model.isMirroring && model.status.viewers > 0 {
                    Text(String(format: "%.1f Mbps", model.status.megabitsPerSecond))
                        .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
                if model.isMirroring {
                    Button(role: .destructive) { model.requestStop() } label: {
                        Label("Stop Mirroring", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    Button { picker.open() } label: {
                        Label("Start Mirroring", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.currentTV == nil)
                    Text("iOS then asks you to confirm: tap **Start Broadcast**. To stop, tap the red indicator at the top of the screen or come back here.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    private var statusText: String {
        if model.isMirroring || model.status.state == .failed, !model.status.message.isEmpty {
            return model.status.message
        }
        if let tv = model.currentTV { return "Ready to mirror to \(tv.name)" }
        return model.searching ? "Looking for TVs…" : "Choose a TV"
    }

    private var tvSection: some View {
        Section {
            if model.tvs.isEmpty {
                HStack {
                    Text(model.searching ? "Searching…" : "No TV found").foregroundStyle(.secondary)
                    Spacer()
                    if model.searching { ProgressView() }
                }
            }
            ForEach(model.tvs) { tv in
                Button { model.choose(tv) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.label(for: tv)).foregroundStyle(.primary)
                            Text([tv.host, tv.manufacturer, tv.model].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if tv.id == model.selectedTV { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                }
                .disabled(model.isMirroring)
            }
            if model.addingTV { HStack { Text("Checking…"); Spacer(); ProgressView() } }
        } header: {
            HStack {
                Text("TV")
                Spacer()
                Button { Task { await model.refreshTVs() } } label: {
                    if model.searching { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.clockwise") }
                }
                .disabled(model.isMirroring)
                .accessibilityLabel("Search again")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let error = model.addTVError {
                    Text(error).foregroundStyle(.red)
                }
                if model.localNetworkBlocked {
                    Text("iOS is blocking TVMirror from finding TVs. Turn on Local Network for TVMirror in Settings, then search again.")
                        .foregroundStyle(.orange)
                    Button("Open Settings") { model.openSettings() }
                } else if !model.airPlayOnlyDevices.isEmpty {
                    Text("\(model.airPlayOnlyDevices.joined(separator: ", ")) only supports AirPlay. Use Screen Mirroring in Control Center for it.")
                }
                Text("Works with TVs that support DLNA or Google Cast (Chromecast built-in). Not listed? Tap + and enter the TV's IP address.")
            }
        }
    }

    private var settingsSection: some View {
        Section {
            Picker("Quality", selection: $model.quality) {
                ForEach(SharedStore.Quality.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("Send sound", isOn: $model.audio)
            Toggle("Compatibility mode", isOn: $model.compatibility)
        } header: {
            Text("Settings")
        } footer: {
            Text("Sound comes from the app on screen (music, videos), not the microphone. Turn on Compatibility mode if the TV shows nothing or stutters. Changes apply the next time you start.")
        }
        .disabled(model.isMirroring)
    }

    private var logSection: some View {
        Section {
            DisclosureGroup("Details") {
                ForEach(Array(model.log.suffix(30).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
    }
}
