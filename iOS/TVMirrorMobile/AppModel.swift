import Foundation
import SwiftUI
import MirrorCore

@MainActor
final class AppModel: ObservableObject {
    let store = SharedStore()

    @Published var tvs: [Renderer] = []
    @Published var selectedTV: String? {
        didSet { store.selectedTV = tvs.first { $0.id == selectedTV } }
    }
    @Published var searching = false
    @Published var localNetworkBlocked = false
    @Published var airPlayOnlyDevices: [String] = []
    @Published var addingTV = false
    @Published var addTVError: String?

    @Published var quality: SharedStore.Quality { didSet { store.quality = quality } }
    @Published var audio: Bool { didSet { store.audio = audio } }
    @Published var compatibility: Bool { didSet { store.compatibility = compatibility } }

    /// First-run setup finished.
    @Published var onboarded = UserDefaults.standard.bool(forKey: "onboarded")
    @Published var networkAccess: LocalNetworkPermission.State = .unknown
    private let permission = LocalNetworkPermission()

    @Published var status = SharedStore.Status()
    @Published var log: [String] = []

    private var poll: Timer?

    init() {
        quality = store.quality
        audio = store.audio
        compatibility = store.compatibility
        if let tv = store.selectedTV {
            tvs = [tv]
            selectedTV = tv.id
        }
    }

    var currentTV: Renderer? { tvs.first { $0.id == selectedTV } }
    /// The app and the broadcast extension can share settings (needs the keychain group in signing).
    var sharingReady: Bool { store.isShared }

    // MARK: Setup

    /// Ask for (or re-read) the Local Network permission; finds TVs once it's allowed.
    func checkNetworkAccess() async {
        networkAccess = .asking
        let state = await permission.check()
        networkAccess = state
        if state != .denied { localNetworkBlocked = false }
        if state == .allowed && tvs.isEmpty { await refreshTVs() }
    }

    func finishOnboarding() {
        onboarded = true
        UserDefaults.standard.set(true, forKey: "onboarded")
    }

    func showSetupAgain() {
        onboarded = false
    }

    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
    var isMirroring: Bool { status.isLive }

    /// The TV's name, plus how it's reached when the same TV is listed twice (DLNA and
    /// Google Cast), and its address when two TVs share a name.
    func label(for tv: Renderer) -> String {
        var label = tv.name
        if tv.isCast || tvs.contains(where: { $0.id != tv.id && $0.host == tv.host }) { label += " — \(tv.protocolName)" }
        if tvs.contains(where: { $0.name == tv.name && $0.host != tv.host }) { label += " (\(tv.host))" }
        return label
    }

    // MARK: Discovery

    func refreshTVs() async {
        guard !searching else { return }
        searching = true
        let found = await Discovery.find(timeout: 3, alsoTry: store.knownTVs)
        searching = false
        localNetworkBlocked = found.isEmpty && (Discovery.localNetworkBlocked || networkAccess == .denied)
        airPlayOnlyDevices = Discovery.airPlayOnlyDevices
        // Keep the chosen TV listed even if it didn't answer this time (it may be busy playing).
        var list = found
        if let chosen = store.selectedTV, !list.contains(where: { $0.id == chosen.id }) { list.append(chosen) }
        tvs = list
        if selectedTV == nil || !tvs.contains(where: { $0.id == selectedTV }) {
            selectedTV = found.first?.id
        }
    }

    func choose(_ tv: Renderer) {
        selectedTV = tv.id
        remember(tv)
    }

    private func remember(_ tv: Renderer) {
        var list = store.knownTVs.filter { entry in
            let url = URL(string: entry)
            return !((url?.scheme == "cast") == tv.isCast && url?.host == tv.host) && entry != tv.host
        }
        list.append(tv.location.absoluteString)
        if !tv.isCast { list.append(tv.host) }
        store.knownTVs = list
    }

    func addTV(address raw: String) async {
        let host = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "http://", with: "").split(separator: "/").first
            .map { String($0.split(separator: ":").first ?? "") } ?? ""
        guard !host.isEmpty, Discovery.hostOnly(host) != nil else {
            addTVError = "Enter the TV's IP address, like 192.168.1.20."
            return
        }
        addingTV = true
        addTVError = nil
        // A full description URL (http://IP:port/path) is checked directly.
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        var found: Renderer?
        if trimmed.hasPrefix("http"), let url = URL(string: trimmed), url.port != nil {
            found = await Discovery.describe(url: url)
        }
        if found == nil { found = await Discovery.probe(host: host) }
        addingTV = false
        guard let found else {
            addTVError = "No TV answered at \(host) (DLNA or Google Cast). Check the address, and that the TV is on."
            return
        }
        if !tvs.contains(where: { $0.id == found.id }) { tvs.append(found) }
        choose(found)
    }

    // MARK: Mirroring status (written by the broadcast extension)

    func startPolling() {
        poll?.invalidate()
        readStatus()
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.readStatus() }
        }
    }

    func stopPolling() {
        poll?.invalidate()
        poll = nil
    }

    private func readStatus() {
        status = store.status
        log = store.log
    }

    func requestStop() {
        store.stopRequestedAt = Date()
    }
}
