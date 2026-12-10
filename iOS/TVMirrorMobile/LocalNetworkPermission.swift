import Foundation
import Network

/// iOS has no API to ask for, or read, the Local Network permission. The usual way:
/// advertise a Bonjour service and browse for it. iOS shows the prompt; if we then see
/// our own service, access is allowed; if browsing fails with "policy denied", it isn't.
@MainActor
final class LocalNetworkPermission {
    enum State: Equatable { case unknown, asking, allowed, denied }

    static let serviceType = "_tvmirror._tcp"   // also listed in NSBonjourServices

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var continuation: CheckedContinuation<State, Never>?

    /// Shows the iOS prompt the first time; afterwards answers at once with the current setting.
    /// Gives up (`.unknown`) after `timeout` if the user leaves the prompt up.
    func check(timeout: TimeInterval = 60) async -> State {
        stop()
        return await withCheckedContinuation { cont in
            continuation = cont
            let name = "TVMirror-\(UUID().uuidString.prefix(8))"
            do {
                let l = try NWListener(using: .tcp)
                l.service = NWListener.Service(name: name, type: Self.serviceType)
                l.newConnectionHandler = { $0.cancel() }
                l.stateUpdateHandler = { _ in }
                l.start(queue: .main)
                listener = l
            } catch {
                return finish(.unknown)
            }
            let params = NWParameters()
            params.includePeerToPeer = false
            let b = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: params)
            b.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    if case .waiting(let error) = state, Self.isPolicyDenied(error) { self?.finish(.denied) }
                    if case .failed(let error) = state { self?.finish(Self.isPolicyDenied(error) ? .denied : .unknown) }
                }
            }
            b.browseResultsChangedHandler = { [weak self] results, _ in
                let found = results.contains {
                    if case let .service(n, _, _, _) = $0.endpoint { return n == name }
                    return false
                }
                Task { @MainActor in if found { self?.finish(.allowed) } }
            }
            b.start(queue: .main)
            browser = b
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
                self?.finish(.unknown)
            }
        }
    }

    private func finish(_ state: State) {
        guard let c = continuation else { return }
        continuation = nil
        stop()
        c.resume(returning: state)
    }

    private func stop() {
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
    }

    private static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return code == -65570 }   // kDNSServiceErr_PolicyDenied
        return false
    }
}
