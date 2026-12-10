import SwiftUI
import ReplayKit

/// iOS only lets the system's own picker start a screen broadcast. This keeps an
/// invisible one in the view tree so our own button can open it.
final class BroadcastPicker {
    let view: RPSystemBroadcastPickerView = {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        v.preferredExtension = (Bundle.main.bundleIdentifier ?? "") + ".broadcast"
        v.showsMicrophoneButton = false
        return v
    }()

    /// Opens the "Screen Broadcast" sheet with TVMirror already selected.
    func open() {
        for case let button as UIButton in view.subviews {
            button.sendActions(for: .allTouchEvents)
        }
    }
}

struct BroadcastPickerHost: UIViewRepresentable {
    let picker: BroadcastPicker
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView { picker.view }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
