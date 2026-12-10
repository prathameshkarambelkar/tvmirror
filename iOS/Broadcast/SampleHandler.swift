import ReplayKit
import MirrorCore

/// The screen-broadcast extension. iOS starts it when you tap "Start Broadcast" and
/// hands it the screen and app sound; it encodes them and plays them on the TV chosen
/// in the app.
final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    private let store = SharedStore()
    private var session: MirrorSession?
    private var frames: ReplayFrameSource?
    private var audio: AppAudioConverter?
    private var timer: DispatchSourceTimer?
    private var startedAt = Date()
    private let lock = NSLock()
    private var ended = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        startedAt = Date()
        store.clearLog()
        Log.handler = { [store] line in store.appendLog(line) }
        // The extension may use at most ~50 MB: keep fewer HLS segments in memory.
        StreamServer.maxSegments = 8

        guard store.isShared else {
            return fail("TVMirror's App Group isn't set up, so the broadcast can't see which TV you chose. "
                        + "See the iOS section of the README.")
        }
        guard let tv = store.selectedTV else {
            return fail("Open TVMirror and choose a TV first.")
        }
        let options = store.mirrorOptions()
        let frames = ReplayFrameSource(width: options.width, height: options.height, fps: options.fps)
        let ring = options.audio ? AudioRing() : nil
        self.frames = frames
        audio = ring.map(AppAudioConverter.init)

        let session = MirrorSession(lowLatency: options.lowLatency, compatibility: options.compatibility)
        session.onError = { [weak self] e in self?.fail(e.localizedDescription) }
        self.session = session
        store.update {
            $0 = SharedStore.Status()
            $0.state = .starting
            $0.tvName = tv.name
            $0.message = "Connecting to \(tv.name)…"
        }
        startStatusTimer()

        Task {
            do {
                try await session.start(on: tv, options: options, source: frames, audioRing: ring)
                store.update {
                    $0.state = .mirroring
                    $0.message = "Mirroring to \(tv.name)"
                }
            } catch is CancellationError {
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    override func processSampleBuffer(_ sample: CMSampleBuffer, with type: RPSampleBufferType) {
        switch type {
        case .video: frames?.push(sample)
        case .audioApp: audio?.push(sample)
        case .audioMic: break
        @unknown default: break
        }
    }

    override func broadcastFinished() {
        shutDown(message: "Stopped")
    }

    /// End the broadcast and show `message` (iOS shows it in an alert).
    private func fail(_ message: String) {
        Log.write(message)
        store.update {
            $0.state = .failed
            $0.message = message
        }
        shutDown(message: nil)
        finishBroadcastWithError(NSError(domain: "TVMirror", code: 1,
                                         userInfo: [NSLocalizedDescriptionKey: message]))
    }

    /// Stop the TV and the stream. Waits briefly so the TV hears "stop" before iOS ends us.
    private func shutDown(message: String?) {
        lock.lock()
        let first = !ended
        ended = true
        lock.unlock()
        guard first else { return }
        timer?.cancel(); timer = nil
        if let session {
            let done = DispatchSemaphore(value: 0)
            Task { await session.stop(); done.signal() }
            _ = done.wait(timeout: .now() + 3)
        }
        session = nil
        if let message {
            store.update {
                $0.state = .idle
                $0.message = message
                $0.viewers = 0
            }
        }
    }

    private func startStatusTimer() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self, let session = self.session else { return }
            if self.store.stopRequestedAt > self.startedAt {
                // Stopped from the app: not an error, but ending the broadcast needs one.
                self.shutDown(message: "Stopped")
                return self.finishBroadcastWithError(NSError(
                    domain: "TVMirror", code: 0, userInfo: [NSLocalizedDescriptionKey: "Mirroring stopped."]))
            }
            let s = session.stats()
            self.store.update {
                $0.viewers = s.viewers
                $0.megabitsPerSecond = s.megabitsPerSecond
                if $0.state == .mirroring {
                    $0.message = s.viewers > 0 ? "Mirroring to \($0.tvName)"
                        : s.tvEverConnected ? "\($0.tvName) stopped watching. Is it on the right input?"
                        : "Waiting for \($0.tvName) to start playing…"
                }
            }
        }
        t.resume()
        timer = t
    }
}
