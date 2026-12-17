# UNICORN VR Player 0.4 for macOS and PSVR2

Development fork of [GAV PSVR2 Player](https://github.com/GAVProject/gav-psvr2-player-mac) by Andrey Gerasimov, based on commit `2dea230c5b300bc24e34d47ed50c731ff51f04da`. Original headset tracking, projection, stereo rendering and controls are retained.

## What's new in 0.4

- Native, in-process FFmpeg/libav software video decoding (no raw-video subprocess or temporary audio extraction); dav1d preferred for AV1.
- Automatic selection for AV1 and H.264 with either dimension above 4096 pixels, when an AVFoundation-readable audio track can be composed. Other files use the original AVFoundation path. `--libav` requests software decoding for other codecs too, subject to that audio requirement.
- A six-frame, timestamp-driven queue with asynchronous decode and seek handling, using AVPlayer's audio clock. Metal-compatible CoreVideo buffers at the original frame dimensions (NV12 for 8-bit, P010 for greater bit depths). No intentional spatial downscale or re-encoding in the native playback path.
- Smooth pacing is enabled by default: it disables the upstream periodic deliberate queue-drain frame drop. Use `--normal-pacing` to restore the upstream policy. Deep presentation queues can increase latency; this is a trade-off, not a guarantee of zero dropped frames.
- Additional timing diagnostics (`[libav]`, `[stat]` and `[pacing]`), separate bundle identifier `local.unicorn.vrplayer`, and separate log.
- Finder/Dock launch and Open With support. The bundle is locally ad-hoc signed, not notarized or self-contained: it uses the installed Homebrew libraries.

### Tested and known limitations

Local development tests: Apple M2 Pro (19-core GPU, 16 GB unified memory), macOS 26.6.2, PSVR2 at 4000×2040 / 120 Hz, Homebrew FFmpeg 9.1_1 and libusb 1.0.30. A 4320×2160 60 fps H.264 sample and 60 fps AV1 videos were played with the native backend. A 60-second AV1 development benchmark (before the final smooth-pacing configuration, including seeks) reported 59.42 average video fps, minimum queue depth 5, no empty queue samples, 117.58 average headset fps and 139 renderer misses. Later smooth-mode playback was reported as substantially smooth, with occasional minor judder. These are local observations, not a reproducible CI benchmark or performance guarantee.

This is experimental source code. Silent clips and audio formats AVFoundation cannot read do not currently activate the libav path. Only the first audio track is used in that path; duration and seeking are tied to the audio composition. MKV currently retains the upstream remux workflow. Advanced HDR/color metadata, unusual timestamps, audio/video length mismatch, corrupt files, multitrack selection and MV-HEVC on the forced software path have not been comprehensively tested. The decoder preserves nominal frame dimensions and packed stereo layout but does not establish pixel-identical rendering for every format. Other Apple Silicon models and macOS versions are not validated by these tests.

![Platform](https://img.shields.io/badge/platform-macOS%20Apple%20Silicon-blue)
![Swift](https://img.shields.io/badge/Swift%20%2B%20Metal-orange?logo=swift&logoColor=white)
![License](https://img.shields.io/badge/license-MIT-green)
[![Donate](https://img.shields.io/badge/donate-DonationAlerts-ff6b35)](https://www.donationalerts.com/r/andreygav90)

Native 180°/360° video player for a PlayStation VR2 connected to a Mac
(Apple Silicon) through Sony's official PC adapter (CFI-ZAA1) — ordinary
2D and 3D movies play on a virtual screen too. No kexts, no Sony software:
macOS sees the headset as a regular 4000×2040@120 display, and head pose is
read over USB via libusb.

Upstream tested on: MacBook Air M4, macOS 15+, PSVR2 + PC adapter (DP cable + USB).

The adapter is mandatory. Plugging the headset cable straight into a Mac
Thunderbolt port doesn't even power it up (no standby LED, nothing appears
on USB). The headset's USB-C plug follows the VirtualLink spec — its own
pin-out and 12 V power delivery, distinct from regular USB-C PD / DP Alt
Mode — which a Thunderbolt port doesn't speak. The adapter (with its power
brick) bridges that gap. No software can work around it.

The adapter's USB cable needs a USB 3 port on the Mac (or a USB 3 hub). The
headset has no USB 2 high-speed mode: behind a USB 2 hub, adapter or cable
it falls back to 12 Mbit/s without the IMU stream, head tracking can't work,
and the player says so in the headset. Blue connectors prove nothing — check
`Link Speed` in `system_profiler SPUSBHostDataType`. Unplugging and
replugging the USB cable while the player runs is fine: it reconnects by
itself (the DisplayPort cable is another matter — restart the player).

## Features

- Side-by-side stereo rendering with lens-distortion and chromatic-aberration
  correction using the factory calibration of your specific headset (protocol
  from the [Monado](https://gitlab.freedesktop.org/monado/monado) driver,
  BSL-1.0)
- Head tracking: the headset's on-board SLAM (~60 Hz) plus IMU integration
  (2000 Hz) with extrapolation — honest 120 fps with no ghosting
- Per-scanline rolling-shutter compensation driven by the gyro
- Projections: equirect 360°, half-equirect 180°, fisheye (adjustable FOV),
  and a flat virtual screen for ordinary 2D/3D movies (adjustable size,
  half/full SBS and top-bottom); SBS / top-bottom / mono stereo;
  auto-detected from the file name (`_180`, `_360`, `_SBS`/`_LR`/`_3DH`/`HSBS`,
  `_TB`/`_OU`/`_3DV`/`HOU`, `_MONO`, `FISHEYE190`, `MKX200`…), track metadata
  and the frame shape (VR frames are 2:1 or 1:1, anything else is a flat
  movie); a format you pick by hand is remembered per file
- AVFoundation hardware decoding for supported files, plus the experimental native libav software path described above; playback speed 0.5–2× with pitch-corrected audio
- MP4 / MOV / M4V play directly. MKV (which macOS can't open) is remuxed on
  first open into `<name>.mp4` next to it — video copied as is, DTS/TrueHD
  and other unsupported audio converted to AAC, subtitles dropped — with a
  progress readout in the headset; after that the MP4 is played and listed
  instead. Needs `brew install ffmpeg`
- Audio routes to the headset's headphones automatically. Recenter with the
  Fn button — the small button on the underside of the visor, bottom right
  when the headset is on your head
- Control panel and file picker rendered inside the headset (appears on
  mouse move, anchored in space); timeline with click and drag seeking
- File list with thumbnails, duration and resolution; the player remembers
  where you stopped in every file and resumes from there
- A "Format" submenu for explicit projection / stereo layout / speed /
  fisheye-FOV or screen-size selection
- Stop button closes the file and returns to the picker; when no file is
  open the picker stays on screen, floating in a black space environment
  with a nebula and stars (procedurally generated, pure-black background —
  OLED-friendly; regenerate your own with `tools/nebula.swift`)
- Proximity-sensor integration: video auto-pauses when you take the headset
  off and resumes when you put it back on; the mouse is captured only while
  the headset is worn — take it off and your Mac is usable as usual, no
  alt-tabbing; on the first wear after launch the scene and panel recenter
  to your gaze
- Passthrough: view from the headset's front cameras (double-press Fn
  or `B`) to look around without removing the headset; video pauses and the
  player UI hides. The cameras sit wider than your eyes, so converge the
  images with `,`/`.`; `M` toggles stereo/mono, `+`/`-` sets the lens angle
- A remote/status window on the monitor: shows current state and hotkeys,
  keeps keyboard focus so macOS permission prompts never open invisibly on
  the headset display; its close button quits the player. If a permission
  dialog does appear, the headset shows a hint and releases the mouse so you
  can click it. Stray windows that land on the headset display are moved
  back to the monitor automatically (needs the Accessibility permission,
  otherwise the player warns you)

## Screenshots

What the headset display receives — the raw SBS frame with lens-distortion
and chromatic correction; the control panel is anchored in space over the
video:

![In-headset control panel](docs/headset-panel.jpg)

The file picker floating in the space environment (procedurally generated,
pure-black background for the OLED panels):

![In-headset file picker](docs/headset-picker.jpg)

The remote/status window on the monitor:

<img src="docs/remote.png" width="550" alt="Remote window">

## Building and installing

Requires an Apple Silicon Mac, a compatible macOS SDK (Xcode Command Line Tools), Homebrew, FFmpeg with libavformat/libavcodec/libavutil/libswscale, libusb, a PSVR2 and its powered PC adapter. Homebrew FFmpeg with libdav1d is recommended. The exact local test versions are listed above; older SDKs or FFmpeg versions are not verified.

```sh
xcode-select --install # only if command line tools are not already installed
brew install ffmpeg libusb
git clone https://github.com/IAMRICHUNICORN/gav-psvr2-player-mac.git
cd gav-psvr2-player-mac/player
make -j4
mkdir -p "$HOME/Applications"
ditto PSVR2Player.app "$HOME/Applications/UNICORN VR Player.app"
open "$HOME/Applications/UNICORN VR Player.app"
```

Run the first command separately if needed and complete Apple's installer before building. If updating a previous build, quit the player and run `make clean` before `make -j4`. Homebrew libraries must remain installed at runtime. A Finder launch does not require Terminal after installation. Connect the headset, set it to an extended (not mirrored) 4000×2040 display at 120 Hz, and grant requested file permissions and optional Accessibility permission for automatic window relocation. Do not disable macOS security protections.

## Running

```sh
player/play        # or ./play from the player/ directory
```

This is the normal way to use the player: it starts with the file picker
right in the headset — browse folders (thumbnails, durations, resume
positions) and click a video with the virtual cursor. You can also launch
`player/PSVR2Player.app` from Finder/Dock instead, or drop a video on its Dock
icon / use "Open With".

To open a specific file right away, pass it as an argument:

```sh
player/play "video_180_SBS.mp4"
```

The log is written to `~/Library/Logs/UNICORN-VR.log`; `play` streams it to
your terminal, and after a Finder/Dock launch you can watch it with `tail -f`
or Console.app.

In macOS Settings, set the "PS VR2" display to 120 Hz. Optional diagnostics:

```sh
player/play "video_180_SBS.mp4" --libav
player/play "video_180_SBS.mp4" --normal-pacing
tail -f "$HOME/Library/Logs/UNICORN-VR.log"
```

Look for `[video] UNICORN native libav backend`, `[libav] opened ...`, and `[libav] videoFPS=... queue=...`. `[stat] fps=...` is display rendering FPS, not source video FPS. A full decode queue and zero video FPS while the headset is off can be normal (auto-pause).

Keys: `Space` pause · `R`/Fn button on the headset — recenter (long-press Fn
centers the video on your gaze, handy when lying down; double-press — camera
view) · `B` camera view (`M` stereo/mono, `,`/`.` convergence) ·
`F` projection · `G` stereo · `V` vertical flip · `,`/`.` stereo depth (pushes
an uncomfortably close scene away; separate from camera convergence) ·
`←/→` ±15 s · `↑/↓` volume · `9`/`0` headset brightness ·
`+/-` fisheye FOV, flat screen size or camera lens angle · `Q` quit.
Mouse: move — panel · click — select · right-drag — tilt scene ·
wheel — scroll list. Trackpad: two-finger scroll — list, two-finger
press-drag — tilt scene.
Debug: `P` pose prediction · `[`/`]` look-ahead bias · `T` measured/fixed look-ahead · `S` scanline correction ·
`C` chromatic correction · `D` vsync.

## Layout

- `player/unicorn_decode.c`, `unicorn_decode.h`, `unicorn_video.swift`, `unicorn_bridge.h` — native decoder, CoreVideo conversion, frame queue and Swift/C bridge.
- `player/` — the player itself: `main.swift` (AppKit + Metal +
  AVFoundation + the shader), `overlay.swift` (in-headset panel and file
  picker), `meta.swift` (thumbnail/metadata cache), `remux.swift` (MKV →
  MP4 via ffmpeg), `sweeper.swift` (moves
  stray windows off the headset display), `passthrough.swift` (camera frames
  to BC4 textures), `cpsvr2.c` (SLAM/IMU/status/camera streams over libusb),
  `lut.c` (distortion table from Monado), `environment.jpg` (the space
  panorama shown when nothing is playing)
- `tools/nebula.swift` — generator of the space environment
  (`swift -O tools/nebula.swift 8192 player/environment.jpg <variant>`)
- `tools/fix-hev1`, `tools/tag-hvc1` — fix HEVC files tagged `hev1`, which
  AVFoundation refuses to decode: `tag-hvc1` retags the 4 bytes in place when
  the codec parameters are already in the track header; `fix-hev1` remuxes
  via ffmpeg when they are not
- `tools/psvr2_probe.c` — USB protocol diagnostics

## License and acknowledgements

Original project and fork source: MIT — see [LICENSE](LICENSE). FFmpeg and dav1d are separate dependencies with their own licenses. FFmpeg licensing depends on its build options; the tested Homebrew build enabled GPL components. No linked application binaries or FFmpeg libraries are distributed in this source-only fork. Review the applicable licenses and redistribution obligations before distributing a linked app or bundled libraries. See [FFmpeg legal information](https://ffmpeg.org/legal.html).

The PSVR2 protocol was reverse-engineered by the Monado driver authors
(Jan Schmidt, Joel Valenciano, Beyley Cardellio and others); distortion
formulas and protocol are ported from [Monado](https://gitlab.freedesktop.org/monado/monado)
(BSL-1.0). Eye-tracking protocol and camera commands come from
[PSVR2Toolkit](https://github.com/BnuuySolutions/PSVR2Toolkit) (MIT).
Full third-party license texts: [THIRD-PARTY.md](THIRD-PARTY.md).

## ☕ Support

The following donation links belong to the original GAV author; they are retained to support upstream development:

- [DonationAlerts](https://www.donationalerts.com/r/andreygav90) — card / SBP
- Crypto:

| Coin | Network | Address |
|------|---------|---------|
| BTC | Bitcoin | `bc1qmzh0mzrev4mx7aww57w5akt72c8gcxnsw96t9g` |
| ETH — also USDT/USDC (ERC-20) and L2 (Arbitrum, Base) | Ethereum | `0xf036DE380BC42BabF07D89E69F7345824d20ea79` |
| USDT (TRC-20) — also TRX | Tron | `TFNHZmXZu7CyMevFDmNWzJ8gdUXsXX3TWY` |

## What else the headset can do (exploration)

Through the PC adapter the headset exposes more than the player uses.
Recon tools (`tools/`, require the player to be closed — the interfaces are
claimed exclusively):

- `psvr2_scan` — map of all USB interfaces and endpoints with live
  sniffing; shows where active streams exist
- `psvr2_gaze` — eye tracking: the `GS` stream (interface 5, EP 0x85) is
  enabled by vendor command `0x0C`. **Works**: packets flow and the
  structure matches byte for byte (0x148). But the validity fields stay
  zero — a per-user calibration blob is needed (that part of PSVR2Toolkit
  is closed)
- `psvr2_camera` — passthrough (already built into the player). The cameras
  are enabled by vendor command `0x0B` (payload `01 00 00 00 10 00 00 00`),
  frames arrive on interface 6, EP 0x87 with a `VI` signature: a 256-byte
  header plus two 1024×1016 BC4 textures (left and right cameras, 8-bit
  grayscale, wide angle). Important: send the command **after** claiming
  the interface, otherwise the stream stays silent

Also visible in the streams: `LD` (interface 8) — 508×508 eye cameras,
60 Hz; `ST` (interface 11) — ~23 MB/s of SLAM telemetry; `RP` (interface
9) — periodic ~800 KB dumps.
