# Remote

Screen and window sharing with full control between your own devices: a whole display, one window or the iOS
Simulator, low latency for games and sharp text for code. Planning notes live in `../Ideas/Remote*.md`.

Every layer sits behind its own interface so it can be swapped while testing:

| Library | What |
|---|---|
| `RemoteCore` | Interfaces (capture, encode, decode, transport, input), the wire protocol, datagram packetizing and frame reassembly, HID key codes |
| `RemoteTransport` | QUIC on Network.framework (control stream + datagram flow, self-signed device identities, Bonjour), an in-process loopback |
| `RemoteCapture` | ScreenCaptureKit displays (macOS), a synthetic test pattern that needs no permission |
| `RemoteCodec` | VideoToolbox HEVC/H.264 in low-latency mode, and the decoder |
| `RemoteInput` | Display input on macOS (HID events), a recording injector for tests |
| `RemoteKit` | `RemoteHost` and `RemoteViewer` sessions: pairing, streaming, keyframe recovery, input |
| `RemoteUI` | SwiftUI: the video view with input capture, host and viewer screens |

The apps are in `Remote.xcodeproj`: `Remote` (macOS, host and viewer) and `Remote iOS` (viewer).

## Pairing

Each device makes a P-256 key and a self-signed certificate on first launch (keychain label
`dev.v57.remote.identity`). The first time a viewer connects, both screens show the same six-digit code, derived from
both certificates, and the host approves it; after that the host recognizes the viewer's fingerprint.

```bash
swift build
swift test
REMOTE_DEBUG=1 swift test --filter streamsOverQUIC   # logs the QUIC transport
```

MIT License.
