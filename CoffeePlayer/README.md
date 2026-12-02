# CoffeePlayer

A minimal macOS audio, video, and image player: one window, a playlist you pass on the
command line, and the usual transport. C++ owns the playlist and formatting; Swift owns the
AppKit window and AVFoundation playback.

## Run

```sh
npm run run:coffeeplayer                       # from the repository root
open CoffeePlayer/build/CoffeePlayer.app --args /path/a.mp3 /path/b.mp4 /path/c.png
```

Files passed as arguments queue up and the first one plays. **Open…** adds more. Files already
in the playlist are not added twice. Playback advances to the next file at the end and stops
after the last one.

Videos and images show above the transport and the window grows to reveal them; audio-only
files keep the compact window. Images have no duration: they stay on screen until you step to
another track with Previous/Next. Double-clicking a media file opens it in CoffeePlayer: the
bundle declares MP3, M4A, WAV, AIFF, FLAC, MP4 and image document types, handles the AppKit
open-files event (including the launch-time one), and this Mac's defaults for those types point
at CoffeePlayer. Change that back in Finder's Get Info if needed.

| Control | Action |
| --- | --- |
| Play/Pause | toggle playback (space bar) |
| Previous / Next | previous/next track, wrapping (`[` / `]`) |
| Slider | seek |
| Open… | add audio, video, or image files (`o`) |

Accepts anything AVFoundation can decode, filtered to `UTType.audio` plus `UTType.movie` /
`UTType.video` (mp3, wav, m4a, aiff, flac, mp4…), and any image `NSImage` reads (`UTType.image`:
png, jpeg, gif, webp…) shown in the media pane.

## Local control

The app listens on a Unix socket at `~/Library/Application Support/CoffeePlayer/control.sock`
(mode `0600`; `COFFEEPLAYER_SOCK` overrides the path). Protocol is newline-delimited JSON, one
request per connection, so any local process can poll it without a port or extra service.

```sh
CP=CoffeePlayer/build/CoffeePlayer.app/Contents/MacOS/CoffeePlayer
"$CP" --ctl state      # {"ok":true,"state":{"file":"…","index":0,"count":2,"playing":true,"position":12.3,"duration":49.5}}
"$CP" --ctl toggle
"$CP" --ctl seek 30
"$CP" --ctl open /path/a.wav /path/b.mp3
```

| Command | Effect |
| --- | --- |
| `state` | current file, index, count, playing, position, duration |
| `play` | play, loading the current track if needed |
| `pause` | pause |
| `toggle` | play/pause |
| `next`, `previous` | playlist navigation (wraps) |
| `seek <seconds>` | clamp and seek |
| `open <paths…>` | append files and play the first |

Every command returns the new state; failures return `{"ok":false,"error":"…"}` and exit 1.
Polling is `state` every 200–500 ms. The socket file survives a crash; the next launch removes a
stale socket only after a refused connection, and refuses a non-socket path or a live instance.

## Build

```sh
sh CoffeePlayer/build.sh
```

Builds a universal (arm64 + x86_64) bundle at `CoffeePlayer/build/CoffeePlayer.app`. Requires the
Xcode Command Line Tools, macOS 13 or later, no third-party dependencies. Set `CODESIGN_ID` to sign
with a real identity; the default is ad hoc.

## Layout

```text
src/core.hpp, core.cpp   # playlist order, time formatting, seek clamping (C++)
src/bridge.h, bridge.cpp # plain-C bridge for Swift
src/app.swift            # window, transport controls, AVPlayer + video/image display
Assets/CoffeePlayer.icns # app icon
Info.plist, build.sh
```
