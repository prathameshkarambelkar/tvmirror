<p align="center"><img src="Resources/AppIcon.png" width="128" alt="TVMirror icon"></p>

# TVMirror

Mirror your Mac's screen, or a single window, to a smart TV over Wi-Fi, with sound. There's also an [iPhone and iPad app](#iphone-and-ipad).

Lots of TVs can't do AirPlay but do support **DLNA**, the "play media from the network" feature built into many TVs, or **Google Cast** (Chromecast, Android TV / Google TV). TVMirror uses either: it captures your screen, encodes it on the Mac's hardware video encoder, and streams it to the TV. No dongle, nothing to install on the TV, and no ffmpeg.

## Features

- **Finds TVs automatically** on your network (DLNA / UPnP media renderers and Google Cast devices), remembers them, and lets you **add a TV by IP address** when it doesn't show up.
- **Works with picky TVs.** Asks the TV which formats it accepts and retries the ways TVs differ (format name, metadata, a busy player). A **Compatibility mode** sends simpler video for older TVs.
- **Mirror the whole screen or one window.** To show a browser tab, pick the browser's window.
- **Sound on the TV.** Captures the Mac's own audio, no extra driver needed. Can be turned off.
- **Fills the TV.** Crops a 16:10 Mac screen to 16:9 so full-screen video has no extra bars (optional).
- **720p or 1080p, 30 or 60 fps**, three quality presets.
- **Low-latency mode.** Hardware H.264 in low-latency mode, no B-frames, short keyframe interval, and stream tricks that start playback in about 4 seconds instead of about 15.
- **Menu bar control.** Start and stop from the menu bar. Quitting tells the TV to stop.
- **Command-line tool** (`tvmirror-cli`) for scripts and power users.

## Requirements

- macOS 14 Sonoma or later
- A TV (or other device) on the same network with either:
  - DLNA / UPnP AV "media renderer" support. Many LG, Samsung, Sony, Philips, TCL and budget smart TVs have it.
  - Google Cast: a Chromecast, or a TV with Chromecast built in (Android TV / Google TV).

  AirPlay-only TVs (and Apple TV) aren't supported. Use Screen Mirroring in Control Center for those; TVMirror tells you when it sees one. Roku casting isn't supported either. If your TV shows up in TVMirror, it works.
- Apple Silicon or Intel Mac

## Download

1. Get **TVMirror-x.y.z.dmg** from the [latest release](https://github.com/prathameshkarambelkar/tvmirror/releases/latest), open it, and drag **TVMirror** onto **Applications**. (A `.zip` of the app is there too.)
2. Open it. The app isn't notarized by Apple, so the first time macOS says it "cannot verify" the developer. Click **Done**, then go to **System Settings › Privacy & Security**, scroll down, and click **Open Anyway** next to TVMirror.

   Or, in Terminal: `xattr -dr com.apple.quarantine /Applications/TVMirror.app`

The command-line tool is a separate download (`tvmirror-cli-x.y.z.zip`).

## Build from source

Needs Xcode command-line tools (`xcode-select --install`).

```bash
git clone https://github.com/prathameshkarambelkar/tvmirror.git
cd tvmirror
./scripts/build-app.sh
open dist/TVMirror.app
```

On first launch, macOS asks for two permissions:

1. **Local Network.** Click **Allow**, so the app can find your TV.
2. **Screen & System Audio Recording.** The app shows a 3-step guide: click **Open Settings**, drag the TVMirror icon from the guide into the list and switch it on, then click **Relaunch**.

The build script signs the app with a fixed identity, so the permission survives rebuilds. That identity is only the app's id, so another program on your Mac could claim it and use the same permission; if you have an Apple Developer certificate, build with `SIGN_IDENTITY="Developer ID Application: …" ./scripts/build-app.sh` instead. If you granted permission to an older build, remove that TVMirror entry with **–** and add it again.

## Using it

1. Pick your TV. Click ↻ if it isn't listed yet; some TVs answer slowly. Still missing? Click **+** and enter the TV's IP address (it's in the TV's network settings).
2. Choose **Screen** or **Window**.
3. Set sound and quality, then click **Start Mirroring**.

The TV shows the picture a couple of seconds after the Mac. Sound travels in the same stream, so picture and sound stay in sync on the TV.

### Command line

```bash
dist/tvmirror-cli --list                          # TVs, displays and windows
dist/tvmirror-cli                                 # mirror the main screen to the first TV
dist/tvmirror-cli --window Safari --no-audio      # one window, no sound
dist/tvmirror-cli --res 720p --mbps 6 --fit       # lighter stream, whole screen with bars
dist/tvmirror-cli --tv 192.168.1.20 --compat      # a TV by IP, in compatibility mode
dist/tvmirror-cli --stop                          # tell the TV to stop
```

Run `tvmirror-cli --help` for every option. The terminal app you run it from needs Screen Recording permission.

## iPhone and iPad

The `iOS/` folder has an iPhone and iPad app that mirrors the whole screen, with the sound of the app you're using, to the same TVs (DLNA or Google Cast).

The first time you open it, a short setup guide asks for the Local Network permission (and checks it's on), finds your TV, and shows how starting and stopping works. Tap **?** to see it again.

It works like this. iOS only lets apps capture the screen through a **Broadcast Upload Extension**. You pick a TV in the app and tap **Start Mirroring**; iOS asks you to confirm (**Start Broadcast**). The extension then gets the screen and app audio, and runs the same encoder, stream server and TV control as the Mac app. Rotation is handled: the picture is turned upright and centred with black bars.

There's no App Store build, so you install it from Xcode with your own Apple ID:

1. Install Xcode, and the iOS platform (Xcode › Settings › Components).
2. Open `iOS/TVMirrorMobile.xcodeproj`.
3. Select the project, then the **Build Settings** tab, and set **TVM_BUNDLE_PREFIX** to something unique to you, like `com.yourname.tvmirror`. App IDs must be unique across all Apple accounts.
4. For each of the two targets (**TVMirror** and **Broadcast**), open **Signing & Capabilities** and choose your team. A free Apple ID ("Personal Team") works.
5. Connect your iPhone or iPad, choose it as the run destination, and press Run. On the device, allow the developer profile in Settings › General › VPN & Device Management, and turn on Developer Mode if asked.

With a free Apple ID the app stops opening after 7 days; run it from Xcode again to renew it. A paid developer account lasts a year.

Notes:
- **Finding TVs:** iOS blocks the usual network-wide TV search (multicast) unless Apple grants a special entitlement. Instead, TVMirror asks every address on your Wi-Fi network directly, and finds Google Cast devices over Bonjour. If a TV still doesn't appear, tap **+** and enter its IP address.
- **Allow Local Network** when the setup guide asks, or TVMirror can't reach the TV. If you said no, the guide sends you to Settings and notices when you turn it on.
- **Sound** comes from apps (videos, music, games), not the microphone. Apps that block screen recording (Netflix, Prime Video and other DRM video) show black, as on the Mac.
- The phone has to stay on the same Wi-Fi. Locking the screen stops the broadcast.

## How it works

<p align="center"><img src="docs/how-it-works.svg" width="680" alt="How TVMirror works: the Mac grabs the screen and sound, shrinks them, packs them into one stream and serves it from a tiny web server; a remote-control part finds the TV and tells it to play that link."></p>

In short, the Mac turns your screen into a live video, hosts it like a tiny website, and tells the TV "play this link".

1. **Grab.** ScreenCaptureKit hands over the screen (or one window) 30 or 60 times a second, plus the Mac's sound.
2. **Shrink.** The Mac's hardware encoder compresses the picture (H.264, VideoToolbox) and sound (AAC, AudioToolbox).
3. **Pack.** Both go into one MPEG-TS stream, the format TV broadcasts use.
4. **Serve.** A small HTTP server on the Mac offers that stream at a link.
5. **Remote control.** SSDP finds the TV on the network, and a UPnP AVTransport call tells it to play the link. The TV's own player then pulls the video from the Mac.

For Google Cast devices, the stream is cut into 1-second HLS segments instead. TVMirror finds the device over Bonjour, opens Google's Default Media Receiver on it (Cast protocol over TLS), and has it play the HLS playlist.

- **Steady clock.** Video frames and audio packets come from one clock, so they can't drift apart. A still screen repeats its last frame, so the TV never runs dry.
- **"Endless file" trick.** Many TV players buffer a few MB, hang up, and expect to resume like a normal file. TVMirror presents the live stream as a huge seekable file: resume requests rejoin the live stream at the next keyframe, and checks at the "end of the file" get a valid tail so the player starts at once.
- **Only your TV can watch.** The link has a random token that changes every session, and the server refuses connections from any address but the TV's. The stream itself is plain HTTP (TVs don't support anything better), so someone able to intercept your network's traffic could still see it.
- **No backlog.** A slow viewer skips ahead to the next keyframe instead of falling further behind.

Code layout:

| Path | What's there |
| --- | --- |
| `Sources/MirrorCore/Discovery.swift` | SSDP search, device descriptions, Cast and AirPlay lookup |
| `Sources/MirrorCore/Bonjour.swift` | Bonjour browsing for Cast and AirPlay devices |
| `Sources/MirrorCore/RendererControl.swift` | UPnP AVTransport SOAP calls |
| `Sources/MirrorCore/CastControl.swift` | Google Cast protocol (TLS + protobuf) |
| `Sources/MirrorCore/ScreenCapture.swift` | ScreenCaptureKit capture, sources, audio ring buffer |
| `Sources/MirrorCore/VideoEncoder.swift` | VideoToolbox H.264 → Annex B |
| `Sources/MirrorCore/AudioEncoder.swift` | AudioToolbox AAC → ADTS |
| `Sources/MirrorCore/TSMuxer.swift` | MPEG-TS muxer |
| `Sources/MirrorCore/StreamServer.swift` | HTTP server: seekable-file stream for DLNA, HLS for Cast |
| `Sources/MirrorCore/MirrorSession.swift` | Ties it all together |
| `Sources/TVMirror/` | SwiftUI app |
| `Sources/tvmirror-cli/` | Command-line tool |
| `iOS/TVMirrorMobile/` | iPhone and iPad app: TV list, settings, Start button |
| `iOS/Broadcast/` | Broadcast Upload Extension: screen and app audio from ReplayKit to the stream |
| `iOS/Shared/` | Settings and status shared by the app and the extension (a shared keychain group, which free Apple IDs can use) |

## Limitations

- **Protected video shows black.** Streaming services such as Prime Video and Netflix block screen capture of their video on purpose (DRM). This affects every screen recorder. Use the TV's own app or an HDMI cable for those.
- **There's some delay**, usually 1–3 seconds over DLNA and 3–5 seconds over Google Cast, mostly from the TV's own buffering, which no sender can switch off. Fine for films and slides, not for games.
- **Miracast "screen mirroring" modes** on TVs need Wi-Fi Direct, which macOS doesn't offer. TVMirror uses DLNA instead.
- Tested mainly on an MStar-based "Smart TV" with a GStreamer player. Other DLNA TVs should work; reports are welcome.

## Troubleshooting

- **No TV found:** make sure the TV is on, isn't in a cast or screen-mirroring input mode, and is on the same network. If TVMirror says macOS is blocking it, turn on TVMirror in System Settings › Privacy & Security › Local Network. Some TVs don't answer the search while they're playing something, and some networks (guest Wi-Fi, some mesh systems) block it: click **+** and add the TV by its IP address. TVMirror remembers TVs it has used.
- **TV found but stays black, or says the format isn't supported:** turn on **Compatibility mode** (Quality section, or `--compat` in the CLI).
- **Black picture or no capture:** check Screen Recording permission, then reopen the app.
- **"Refused a connection from … it isn't the TV" in the log:** something other than the TV asked for the stream. If that address is the TV's too (one that uses Wi-Fi and Ethernet at once), turn one of them off.
- **Stutters:** choose a lower quality or 720p, or turn off Low latency.
- The log (the ☰ button in the window) shows what the TV is requesting.

## License

MIT. See [LICENSE](LICENSE).
