# CableCheck

A signal tester for macOS. CableCheck shows what arrives on the cables and the network of a show or studio setup, and sends test signals of its own.

![CableCheck, audio tab](Docs/screenshot.png)

| Tab | What it does |
|---|---|
| **Audio** | Input meters, monitoring, sine, pink and white noise to any output |
| **Timecode** | Reads and generates LTC, MTC and Art-Net timecode |
| **OSC** | Sends and receives over UDP and TCP, with faders and buttons |
| **MIDI** | Input monitor, notes, controllers, program changes, clock, MSC, MMC, virtual ports |
| **DMX** | Shows Art-Net and sACN universes, sends one universe |
| **NET** | Raw text and hex data over UDP and TCP |
| **PTP** | Shows the network clock of Dante, AES67, ST 2110 and Milan (listens only) |

A log at the bottom of the window lists everything that comes in and goes out.

## Download

Get the DMG from the [latest release](https://github.com/StefanStr95/CableCheck/releases/latest) and drag CableCheck to the Applications folder. The app is notarized by Apple. It needs macOS 14 or later and runs on Apple silicon and Intel Macs.

DMX, MIDI and OSC output can move or start real equipment, and test signals can be loud. Check the target and the level before you send.

Reading PTP beside the traffic needs capture permission, which the installer of Wireshark sets up. gPTP (Milan and AVB) can only be read this way.

Questions and problems: [scaenalabs.com/cablecheck](https://scaenalabs.com/cablecheck/)

## Build

You need Xcode 16 or later. There are no other dependencies.

```sh
git clone https://github.com/StefanStr95/CableCheck.git
cd CableCheck
xcodebuild -project CableCheck.xcodeproj -scheme CableCheck -configuration Debug -derivedDataPath build
open build/Build/Products/Debug/CableCheck.app
```

Run the tests of the core library:

```sh
swift test --package-path Packages/CableCheckCore
```

The Release configuration and `Tools/release.sh` sign with the author's Developer ID. To use them, set your own team and notarytool profile.

## License

Copyright © 2026 Stefan Strasser, [ScaenaLabs](https://scaenalabs.com)

CableCheck is free software under the [GNU General Public License, version 3](LICENSE). It comes without any warranty.

Art-Net™ Designed by and Copyright Artistic Licence Engineering Ltd. Other names of products and protocols belong to their owners.
