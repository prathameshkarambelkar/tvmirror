import Foundation

/// Minimal logging hook; the app and CLI each decide where lines go.
public enum Log {
    nonisolated(unsafe) public static var handler: (String) -> Void = { print($0) }
    nonisolated(unsafe) public static var verbose = false

    public static func write(_ line: String) { handler(line) }
    public static func debug(_ line: String) { if verbose { handler(line) } }
}
