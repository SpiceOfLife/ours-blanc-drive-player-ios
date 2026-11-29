# Drive Player for iOS

An iPod nano–style music player for iPhone that plays the music in your **Google Drive**.
Companion to [Drive Player for Android 2.3](https://github.com/SpiceOfLife/ours-blanc-drive-player) — by ours blanc.

- **Click wheel only** — turn to scroll (with clicker sound and haptics), press MENU / ⏮ / ⏭ / ▶❚❚ and the centre button. The screen ignores taps, like the real thing.
- **Whole library from Drive** — Artists, Albums (with artwork), Songs, Genres, Folders, Recently Added, On-The-Go.
- **Tags and artwork** read straight from the files (MP3 ID3v2 incl. Shift_JIS, M4A/AAC, FLAC), or `cover.jpg`/`folder.jpg` in the album folder.
- **Offline** — hold the centre button on an album, artist, folder or song → *Download*. Downloaded songs play without a connection and show a green dot.
- **Lock screen & Control Center** controls with artwork, AirPods/headphone buttons, background playback.
- Now Playing: turn for volume, click the centre to scrub.

## Controls

| Action | Wheel |
|---|---|
| Move | Turn the ring (clockwise = down) |
| Open / choose | Centre button |
| Options (Play, Shuffle, On-The-Go, Download, Remove) | Hold centre |
| Back / Home | MENU / hold MENU |
| Play/Pause, Next, Previous | ▶❚❚, ⏭, ⏮ (hold ⏭ ⏮ to seek) |
| Now Playing | Turn = volume, centre = scrubbing |

## Build and install

Requires Xcode 16+ and an iPhone on iOS 17+.

1. `git clone https://github.com/SpiceOfLife/ours-blanc-drive-player-ios && open ours-blanc-drive-player-ios/DrivePlayer.xcodeproj`
2. Select the **DrivePlayer** target → *Signing & Capabilities* → choose your Team.
3. Connect the iPhone, pick it as the run destination and press **Run** (⌘R).

The project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen); CI regenerates and commits it.

## Google sign-in

Uses an OAuth client of type **iOS** (no secret, PKCE) with the read-only Drive scope.
Its ID is set in `project.yml` (`GOOGLE_CLIENT_ID` and `GOOGLE_REVERSED_CLIENT_ID`).

See [PRIVACY.md](PRIVACY.md).
