import SwiftUI
import MirrorCore

/// First-run setup: what TVMirror does, the one permission it needs (Local Network),
/// choosing the TV, and how starting and stopping works.
struct OnboardingView: View {
    @EnvironmentObject private var model: AppModel
    /// Called when setup is done; `true` to start mirroring right away.
    let onFinish: (_ startNow: Bool) -> Void

    @State private var step = 0
    @State private var showAddTV = false
    @State private var address = ""
    private let steps = 4

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach(0..<steps, id: \.self) { i in
                    Capsule()
                        .fill(i <= step ? Color.accentColor : Color.secondary.opacity(0.25))
                        .frame(height: 4)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)

            Group {
                switch step {
                case 0: welcome
                case 1: network
                case 2: chooseTV
                default: howItWorks
                }
            }
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 24)
            .animation(.default, value: step)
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
        .interactiveDismissDisabled()
    }

    // MARK: Steps

    private var welcome: some View {
        StepPage(icon: "tv.and.mediabox", title: "Mirror to your TV",
                 text: "Show your iPhone or iPad screen, with sound, on a smart TV. No cables, no dongle, nothing to install on the TV.") {
            VStack(alignment: .leading, spacing: 12) {
                Bullet(icon: "wifi", text: "Your TV and this device need to be on the same Wi-Fi.")
                Bullet(icon: "tv", text: "Works with TVs that support DLNA or Google Cast (Chromecast built-in). Most Android, Google, LG, Samsung, Sony and TCL TVs do.")
                Bullet(icon: "power", text: "Turn the TV on now, so TVMirror can find it.")
            }
        } actions: {
            PrimaryButton("Get Started") { step = 1 }
        }
    }

    private var network: some View {
        StepPage(icon: networkIcon, iconColor: networkColor, title: "Allow Local Network",
                 text: "TVMirror needs to talk to your TV over Wi-Fi. iOS asks for permission once; tap **Allow**.") {
            VStack(spacing: 12) {
                switch model.networkAccess {
                case .allowed:
                    Label("Local Network is allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .denied:
                    Text("Local Network is turned off for TVMirror. Open Settings, turn on **Local Network**, then come back.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.orange)
                case .asking:
                    ProgressView("Waiting for your answer…")
                case .unknown:
                    EmptyView()
                }
            }
        } actions: {
            switch model.networkAccess {
            case .allowed:
                PrimaryButton("Continue") { step = 2 }
            case .denied:
                PrimaryButton("Open Settings") { model.openSettings() }
                Button("Check Again") { Task { await model.checkNetworkAccess() } }
            case .asking:
                PrimaryButton("Allow Access") {}.disabled(true)
            case .unknown:
                PrimaryButton("Allow Access") { Task { await model.checkNetworkAccess() } }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // Back from Settings: see whether it was turned on.
            if model.networkAccess == .denied { Task { await model.checkNetworkAccess() } }
        }
    }

    private var networkIcon: String {
        switch model.networkAccess {
        case .allowed: "checkmark.shield.fill"
        case .denied: "exclamationmark.shield.fill"
        default: "network"
        }
    }
    private var networkColor: Color {
        switch model.networkAccess {
        case .allowed: .green
        case .denied: .orange
        default: .accentColor
        }
    }

    private var chooseTV: some View {
        StepPage(icon: "tv.badge.wifi", title: "Choose your TV",
                 text: model.searching && model.tvs.isEmpty ? "Looking for TVs on your Wi-Fi…"
                    : model.tvs.isEmpty ? "No TV found yet." : "Tap the TV to mirror to.") {
            VStack(spacing: 10) {
                if !model.tvs.isEmpty { ScrollView {
                    VStack(spacing: 8) {
                        ForEach(model.tvs) { tv in
                            Button { model.choose(tv) } label: {
                                HStack {
                                    Image(systemName: tv.isCast ? "tv.badge.wifi" : "tv")
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(model.label(for: tv)).fontWeight(.medium)
                                        Text(tv.host).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: tv.id == model.selectedTV ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(tv.id == model.selectedTV ? Color.accentColor : .secondary)
                                }
                                .padding(12)
                                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 260) }

                if model.searching {
                    ProgressView()
                } else {
                    HStack(spacing: 20) {
                        Button { Task { await model.refreshTVs() } } label: { Label("Search Again", systemImage: "arrow.clockwise") }
                        Button { model.addTVError = nil; address = ""; showAddTV = true } label: { Label("Add by IP", systemImage: "plus") }
                    }
                    .font(.subheadline)
                }
                if model.addingTV { ProgressView("Checking…") }
                if let error = model.addTVError {
                    Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }
                if model.tvs.isEmpty && !model.searching {
                    notFoundHelp
                }
                if !model.airPlayOnlyDevices.isEmpty {
                    Text("\(model.airPlayOnlyDevices.joined(separator: ", ")) only supports AirPlay. Use Screen Mirroring in Control Center for it.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
        } actions: {
            PrimaryButton("Continue") { step = 3 }.disabled(model.currentTV == nil)
            Button("Skip for Now") { step = 3 }.font(.subheadline)
        }
        .task { if model.tvs.isEmpty { await model.refreshTVs() } }
    }

    private var notFoundHelp: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("TV not showing up?").font(.subheadline.weight(.semibold))
            Text("• Make sure the TV is on and on the same Wi-Fi.")
            Text("• On the TV, turn on **Chromecast built-in**, or **DLNA** / **media sharing** / **Screen Share** (the name differs by brand).")
            Text("• Still nothing? Tap **Add by IP** and enter the address from the TV's network settings.")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var howItWorks: some View {
        StepPage(icon: "record.circle", iconColor: .red, title: "Starting and stopping",
                 text: "iOS shares the screen through its Screen Broadcast feature.") {
            VStack(alignment: .leading, spacing: 12) {
                Bullet(icon: "1.circle.fill", text: "Tap **Start Mirroring**. iOS shows a sheet with TVMirror selected.")
                Bullet(icon: "2.circle.fill", text: "Tap **Start Broadcast**. After a 3-second countdown your screen appears on the TV.")
                Bullet(icon: "stop.circle.fill", text: "To stop, tap the red indicator at the top of the screen, or **Stop Mirroring** in this app.")
                Bullet(icon: "speaker.wave.2.fill", text: "Sound comes from apps (videos, music, games). Some video apps block screen sharing and show black.")
                if !model.sharingReady {
                    Bullet(icon: "exclamationmark.triangle.fill", text: "This build isn't signed with a team, so mirroring won't start. Choose your team under Signing & Capabilities in Xcode (see the README).")
                        .foregroundStyle(.orange)
                }
            }
        } actions: {
            if model.currentTV != nil {
                PrimaryButton("Start Mirroring Now") { finish(startNow: true) }
                Button("Done") { finish(startNow: false) }.font(.subheadline)
            } else {
                PrimaryButton("Done") { finish(startNow: false) }
            }
        }
    }

    private func finish(startNow: Bool) {
        model.finishOnboarding()
        onFinish(startNow)
    }
}

// MARK: - Building blocks

private struct StepPage<Content: View, Actions: View>: View {
    let icon: String
    var iconColor: Color = .accentColor
    let title: String
    let text: LocalizedStringKey
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    init(icon: String, iconColor: Color = .accentColor, title: String, text: String,
         @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        self.icon = icon
        self.iconColor = iconColor
        self.title = title
        self.text = LocalizedStringKey(text)
        self.content = content()
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 12)
            Image(systemName: icon)
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(iconColor)
                .contentTransition(.symbolEffect(.replace))
            Text(title).font(.title.bold()).multilineTextAlignment(.center)
            Text(text).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            content
            Spacer(minLength: 12)
            VStack(spacing: 12) { actions }
                .padding(.bottom, 24)
        }
    }
}

private struct Bullet: View {
    let icon: String
    let text: LocalizedStringKey
    init(icon: String, text: String) { self.icon = icon; self.text = LocalizedStringKey(text) }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 24)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct PrimaryButton: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }
    var body: some View {
        Button(action: action) {
            Text(title).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
}
