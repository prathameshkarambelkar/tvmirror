import Foundation
import MirrorCore

let usage = """
tvmirror-cli — mirror your Mac to a smart TV (DLNA or Google Cast)

  tvmirror-cli [options]
    --tv <ip|name>        TV to use (default: first one found). An IP also works for
                          TVs that don't show up in the search.
    --cast | --dlna       when a TV supports both, use Google Cast or DLNA (default DLNA)
    --window <text>       mirror the first window whose title/app contains <text>
    --display <n>         mirror display n (default 1)
    --res 720p|1080p      output resolution (default 1080p)
    --fps 30|60           frame rate (default 30)
    --mbps <n>            video bitrate in Mbps (default 10)
    --no-audio            don't send the Mac's sound
    --fit                 show the whole screen with bars instead of filling the TV
    --crop                window mode: crop the window to 16:9 to fill the TV
    --no-low-latency      larger buffers; smoother on weak Wi-Fi
    --no-cursor           hide the mouse pointer
    --compat              compatibility mode for TVs that show nothing or stutter
    --list                list TVs, displays and windows, then exit
    --stop                tell the TV to stop, then exit
    -v                    verbose logging
"""

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
func flag(_ f: String) -> Bool {
    if let i = args.firstIndex(of: f) { args.remove(at: i); return true }
    return false
}
func value(_ f: String) -> String? {
    guard let i = args.firstIndex(of: f), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func fail(_ msg: String) -> Never { FileHandle.standardError.write(Data((msg + "\n").utf8)); exit(1) }

if flag("-h") || flag("--help") { print(usage); exit(0) }
Log.verbose = flag("-v")
let tvArg = value("--tv"), windowArg = value("--window"), displayArg = value("--display")
let res = value("--res") ?? "1080p"
guard let fps = Int(value("--fps") ?? "30"), (1...60).contains(fps) else { fail("--fps must be a number from 1 to 60.") }
guard let mbps = Double(value("--mbps") ?? "10"), (0.5...100).contains(mbps) else { fail("--mbps must be a number from 0.5 to 100.") }
let noAudio = flag("--no-audio"), fit = flag("--fit"), noLL = flag("--no-low-latency")
let noCursor = flag("--no-cursor"), list = flag("--list"), stopOnly = flag("--stop")
let compat = flag("--compat"), cropWindow = flag("--crop")
let onlyCast = flag("--cast"), onlyDLNA = flag("--dlna")
let serveOnly = flag("--serve-only")   // testing: stream without telling the TV
if !args.isEmpty { fail("Unknown option: \(args[0])\n\n\(usage)") }

print("Looking for TVs…")
// An IP given with --tv is also probed directly, for TVs that don't answer the search.
var tvs = await Discovery.find(timeout: 4, alsoTry: tvArg.map { [$0] } ?? [])
if let tvArg, Discovery.hostOnly(tvArg) != nil, !tvs.contains(where: { $0.host == tvArg && $0.isCast }),
   await CastControl.probe(host: tvArg) {
    tvs.append(Discovery.castRenderer(host: tvArg, port: 8009, name: "Cast device at \(tvArg)"))
}
if onlyCast { tvs = tvs.filter(\.isCast) } else if onlyDLNA { tvs = tvs.filter { !$0.isCast } }
else { tvs = tvs.filter { tv in !tv.isCast || !tvs.contains { !$0.isCast && $0.host == tv.host } } + tvs.filter { tv in tv.isCast && tvs.contains { !$0.isCast && $0.host == tv.host } } }
let sources = try? await CaptureSource.available()

if list {
    print("\nTVs:"); tvs.forEach { print("  \($0.name)  (\($0.host), \($0.protocolName))") }
    if tvs.isEmpty {
        print(Discovery.localNetworkBlocked ? "  none (Local Network access is blocked for this app)" : "  none found")
    }
    for name in Discovery.airPlayOnlyDevices { print("  (\(name) only supports AirPlay: use Screen Mirroring in Control Center)") }
    if let sources {
        print("\nDisplays:"); sources.displays.enumerated().forEach { print("  \($0 + 1). \($1.title) \($1.detail)") }
        print("\nWindows:"); sources.windows.forEach { print("  \($0.label)") }
    } else {
        print("\n(Can't list screens: grant Screen Recording permission.)")
    }
    exit(0)
}

let tv: Renderer
if let tvArg {
    guard let t = tvs.first(where: { $0.host == tvArg || $0.name.localizedCaseInsensitiveContains(tvArg) })
    else { fail("No TV matching \"\(tvArg)\". Found: \(tvs.map(\.name).joined(separator: ", "))") }
    tv = t
} else {
    guard let t = tvs.first else { fail("No TV found. Is it on, and on the same Wi-Fi?") }
    tv = t
}
print("TV: \(tv.name) (\(tv.host), \(tv.protocolName))")

if stopOnly {
    if tv.isCast { await CastControl(host: tv.host, port: UInt16(tv.controlURL.port ?? 8009)).stop() }
    else { await RendererControl(tv).stop() }
    print("Stopped."); exit(0)
}

guard let sources else { fail("Screen capture isn't allowed. Grant Screen Recording permission to this terminal app.") }
var source: CaptureSource.Kind
if let w = windowArg {
    guard let s = sources.windows.first(where: {
        $0.title.localizedCaseInsensitiveContains(w) || $0.detail.localizedCaseInsensitiveContains(w)
    }) else { fail("No window matching \"\(w)\". Try --list.") }
    source = s.kind
    print("Mirroring window: \(s.title)")
} else {
    let n = Int(displayArg ?? "1") ?? 1
    guard n >= 1, n <= sources.displays.count else { fail("No display \(n).") }
    source = sources.displays[n - 1].kind
}

var opts = MirrorOptions(source: source)
(opts.width, opts.height) = res == "720p" ? (1280, 720) : (1920, 1080)
opts.fps = fps
opts.videoBitrate = Int(mbps * 1_000_000)
opts.audio = !noAudio
if case .window = source { opts.fillScreen = cropWindow } else { opts.fillScreen = !fit }
opts.lowLatency = !noLL
opts.showCursor = !noCursor
opts.compatibility = compat

let session = MirrorSession(lowLatency: opts.lowLatency, compatibility: opts.compatibility)
session.onError = { e in fail("Capture stopped: \(e.localizedDescription)") }
do { try await session.start(on: tv, options: opts, tellTV: !serveOnly) } catch { fail(error.localizedDescription) }
print("Mirroring. Press Ctrl+C to stop.")

signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
for sig in [SIGINT, SIGTERM] {
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { Task { await session.stop(); exit(0) } }
    src.resume()
    _ = Unmanaged.passRetained(src)
}
while true {
    try? await Task.sleep(nanoseconds: 5_000_000_000)
    let s = session.stats()
    Log.debug(String(format: "viewers %d · %.1f Mbps · %.0f fps", s.viewers, s.megabitsPerSecond, s.framesPerSecond))
}
