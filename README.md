# Nook

A small, free notch app for MacBooks. Hover the notch to see and control what is playing,
get clean volume and brightness pop-ups, and see your music on the lock screen.

One Swift file, no dependencies.

## Features

- **Music in the notch.** Hover the notch to open a player with album art, title, artist,
  back / play-pause / next, and a progress bar you can click or drag to jump in the song.
- **Swipe to skip.** Two-finger swipe left for the next song, right for the previous one.
- **Smooth song changes.** The cover and title slide out and the new song slides in.
- **Volume and brightness pop-ups.** The notch widens to show the level; the macOS pop-ups are hidden.
- **Lock screen player.** A large album cover with controls and a progress bar between the
  clock and your user picture, like on an iPhone.
- **Out of the way.** With nothing playing, hovering only grows the notch a little.
- Works with **Apple Music** and **Spotify**.

New in v2, as pages you switch with the icons on each side of the camera:

- **Calendar and to-dos.** This week with the chosen day's events, and your Reminders,
  which you can add, tick off or delete.
- **Weather.** Current temperature, today's high and low, and the next 6 hours
  ([Open-Meteo](https://open-meteo.com), no account needed). No Location permission: it uses the
  city you type on the Weather page, or finds your city from your IP address
  ([ipinfo.io](https://ipinfo.io)), or falls back to Istanbul.
- **Focus timer.** 25 minutes of focus, 5 minutes of break, with a sound and a pop-up when each ends.
- **Notes.** A scratchpad that is kept between launches.
- **Drop menu.** Drag files to the notch and drop them on Shelf, iCloud Drive, AirDrop,
  Open (default app), Zip or Trash.
- **Shelf.** Files kept in the notch. Drag them back out when you need them.
- **Always-on notch.** While closed, the notch shows what is going on at its sides: the song
  playing, the focus timer, notifications, events starting in 10 minutes, and Bluetooth devices
  connecting. Hover it to open the matching page.
- **Lyrics.** The line being sung shows under the player and on the lock screen
  ([LRCLIB](https://lrclib.net), free; songs it doesn't know show no lyrics).
- **Bluetooth.** Battery levels of connected devices, with a pop-up when one connects or runs low.
- **System.** Live CPU, memory and disk use.
- **Window snap.** Drag any window to the top of the screen and let go over a layout:
  halves, thirds, quarters or full screen.

## Requirements

- A Mac with Apple silicon (M1 or later). It is made for MacBooks with a notch; on other Macs
  the island sits at the top center of the screen.
- macOS 15 (Sequoia) or later.

## Install

1. Download `Nook.zip` from the [latest release](../../releases/latest) and unzip it.
2. Move `Nook.app` to your Applications folder.
3. Open it. Nook is not signed with an Apple developer certificate, so macOS blocks it the
   first time. Go to **System Settings → Privacy & Security**, scroll down and click
   **Open Anyway** next to the Nook message.
4. Allow the permissions below when macOS asks.

To start Nook at login: **System Settings → General → Login Items → +** and pick Nook.

### Permissions

| Permission | Why | Without it |
|---|---|---|
| Accessibility | To catch the volume and brightness keys and hide the macOS pop-ups, and to move windows for window snap | Both pop-ups show (macOS's and Nook's) |
| Automation (Music, Spotify) | To read the song and send play / pause / skip | The player stays empty |
| Calendars, Reminders | To show events and to-dos | The Calendar page stays empty |

Only macOS's brightness or volume pop-up shows? Nook lost its Accessibility access. This happens
after you install a new version, because the app isn't signed with a paid Apple developer account.
Open **Privacy & Security → Accessibility**, remove the old Nook entry with **−**, then turn Nook on again.

Nook never launches Music or Spotify by itself; it only talks to them while they run.

## Use

- **Open the player:** move the pointer onto the notch. With nothing playing, click the grown notch.
- **Switch pages:** click the icons on each side of the camera.
- **Skip:** click the buttons, or swipe with two fingers on the open player.
- **Jump in a song:** click or drag the progress bar.
- **Quit:** right-click the notch area and choose **Quit Nook**.

## Build from source

You need the Xcode command line tools (`xcode-select --install`).

```sh
git clone https://github.com/hirquitik/nook.git
cd nook
./build.sh
```

`build.sh` compiles `Nook.swift`, runs a small self-test, signs the app for this Mac,
and copies it to `/Applications`.

Every build looks like a new app to macOS, so `build.sh` clears Nook's old Accessibility entry.
Turn Nook back on under **Privacy & Security → Accessibility** after each build.

## How it works

| Part | How |
|---|---|
| Song info and controls | AppleScript to Music and Spotify, on a background queue |
| Volume | CoreAudio |
| Volume / brightness keys | A keyboard event tap (needs Accessibility) |
| Brightness | `DisplayServices` (private framework) |
| Calendar and to-dos | EventKit |
| Weather | ipinfo.io or Open-Meteo's city search, then the Open-Meteo forecast |
| Notifications | Reads Notification Center's banner through Accessibility; macOS still shows and keeps it (best effort) |
| Lyrics | The LRCLIB API, sent the song title and artist |
| Bluetooth | `system_profiler SPBluetoothDataType` every 5 seconds |
| System | `host_statistics` (CPU, memory) and the volume's free space |
| Window snap | A mouse monitor and the Accessibility API to move the window |
| Lock screen | A window moved into a SkyLight space above the lock screen (private framework) |

**Private APIs:** brightness and the lock screen player use private macOS frameworks. A macOS
update can break them. If that happens, the brightness keys go back to normal and the lock
screen player simply doesn't appear; nothing else is affected.

## Uninstall

Quit Nook, delete it from Applications, and remove it from Login Items and from
**Privacy & Security → Accessibility**.

## Contributing

Issues and pull requests are welcome. Keep it small: one file, no dependencies.
Run `./build.sh` before you open a pull request; it fails if the self-test fails.

## License

[MIT](LICENSE)
