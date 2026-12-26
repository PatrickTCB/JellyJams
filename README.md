# Jelly Jams

![Logo for Jelly Jams App. A cartoon cassette tape on a pink background](JellyJams/Resources/Assets.xcassets/macOS.appiconset/JellyJam-iOS-Default-128x128@2x.png)

A native **SwiftUI** music client for [Jellyfin](https://jellyfin.org), running on **macOS**, **iPadOS**, **iOS**, and **tvOS** from a single multiplatform app target, with Siri integration built in (AppIntents on iOS and iPadOS, in-app SiriKit Media handling on tvOS).

**macOS:** download the latest [release](https://github.com/PatrickTCB/JellyJams/releases) — the app updates itself via [Sparkle](https://sparkle-project.org).

**iOS:** 
If you live in one of the places where alternative iOS market places are a thing, you can get Jelly Jams on AltStore (check out their website for details and a list of countries https://altstore.io).

It's also available globally in the App Store.

<a href="altstore-pal://source?url=https://patrick.coffey.app/PALSource.json" target="_blank">
    <img src="./altstore.png"
    alt="Get it on AltStore"
    height="60"/>
</a>

<a href="https://apps.apple.com/us/app/jelly-jams-music/id6804514014" target="_blank">
    <img src="./AppStore.png"
    alt="Get it on the AppStore"
    height="60"/>
</a>

**tvOS:**

<a href="https://apps.apple.com/us/app/jelly-jams-music/id6804514014" target="_blank">
    <img src="./AppStore.png"
    alt="Get it on the AppStore"
    height="60"/>
</a>

Jelly Jams is a fully featured Jellyfin music app on Apple platforms. I try to lean into everything I can get by committing to Apple's platforms in a big way. The UI is done in SwiftUI, and for Jellyfin functions I rely entirely on the excellent official SDK [`jellyfin-sdk-swift`](https://github.com/jellyfin/jellyfin-sdk-swift).

There are a couple of features that require my [Jelly Jams Backend](https://github.com/PatrickTCB/JellyJamsBackend), but the app doesn't require anything beyond a Jellyfin server.

## What's in the app

It's a music player. You've got all the basics for library navigation, Quick Connect sign-in (with QR codes on Apple TV and multi-user tvOS profile support), synced lyrics, Instant Mix, pinned Home items, loudness normalization, and more. The list below highlights the features I think are the most fun.

### Queue and lyrics while browsing (macOS, iPadOS & iOS)

Open the inspector from the mini player, or choose **Queue** or **Lyrics** in Now Playing to open that tab directly. On Mac and in wide iPad windows, you can keep the queue open while adding songs from different albums, or follow along with the lyrics as you browse. In compact windows, the inspector opens as a sheet. **View Lyrics** in a song's context menu opens a separate sheet that stays on that song.

### Handover & Apple Handoff

Control or move playback across your devices on the local network — even across different Apple IDs, as long as they're signed into the same Jellyfin account. Pick another active device from the handover menu to see its live progress and queue, steer its playback remotely — play, skip, reorder, remove, or clear its queue — or move the session onto your current device at the exact playhead position. On iOS, iPadOS, and macOS, tapping the system Handoff icon also moves the live session over LAN. 

You can set a custom handover device name in Settings. The default will just be "iPhone", or "iPad", so I recommend doing this.

### Real Siri integration with or without Apple Intelligence (iOS, iPadOS & tvOS)

Once you give Siri permission to use your Jelly Jams data you can say "Hey Siri, play the song Night is Calling by Dominum using Jelly Jams" and it should work. Once you've asked for music "using Jelly Jams" a few times, you can even drop that part of the request and Siri will know what to do. I can't say how many times that will take, because Apple doesn't let users specify what they want their default music app to be. For me, it took a couple of days but my wife was able to stop saying "using Jelly Jams" after her 3rd request so your mileage may vary here.

You can ask for artists, albums, songs, playlists, or "Favourite Songs" (on iOS, iPadOS and Apple TV).

On iPhone and iPad you can also manage your library by voice: add a song, album, or artist to one of your playlists ("Add this song to my workout playlist"), love or ban what's playing ("Love this song", "I don't like this song", "Ban this song" — a love favourites it on Jellyfin, a ban keeps it out of backend-generated playlists), and ask for an album by its position in an artist's catalogue ("Play the fifth album by Bring Me The Horizon", newest first).

You can also set a default action in Settings for when you say "Hey Siri, play some music using Jelly Jams" — defaulting to Favourite Songs shuffle, or any song, album, artist, or playlist with your chosen shuffle and repeat settings. When connected to the optional Jelly Jams Backend, Siri can also find songs by remembered lyrics ("Play the song that goes…") or generate a queue from a description ("Play music that sounds like…"). A request that matches nothing in your library falls back to your default action instead.

This fallback can also happen when Siri misunderstands a request. This happens frequently, and there's not much I can do about it. 

#### Apple Intelligence / Siri AI

In theory, you can be more flexible in how you request. Check out [JellyJams/Siri/](JellyJams/Siri/) to see all the [AppIntents](https://developer.apple.com/documentation/appintents) I setup. In iOS 27.3, there's [even more options for Siri integration](https://developer.apple.com/documentation/appintents/siri-ai-developer-preview), but I am in the EU where these features don't exist so it'll take me a little bit to build them. However, I do intend to adopt literally everything I can. So expect Jelly Jams to increasingly expose more features via Siri commands.

For now, you can start, stop, skip, control AirPlay output, and get the name of the song currently playing. Those should all work on any device with any kind of Siri. As I adopt fancier Siri integrations, I'll add info here and/or on my website about any limitations that exist.

### CarPlay (iOS)

Full CarPlay support with Home (your pinned items), Favourites, Downloads (completely offline), and Library tabs, plus one-tap Shuffle rows and paged browsing. Should be enough screens that you can do what you want to while driving.

### Offline downloads (iOS, iPadOS & macOS)

Download songs, albums, artists, playlists, or genres with cached artwork for fully offline browsing and playback — the app switches to Downloads automatically when your server isn't
reachable. On iOS, downloads run on a background session so they continue while the app is suspended, with live throughput/progress, disk-usage totals, and a "Complete Albums Only" filter. (Downloads are intentionally omitted on tvOS, where the OS can purge local storage without warning.)

Search works offline too: when your server isn't reachable, Search answers from your downloads — artists, albums, songs, and playlists, with the same no-network promise as the Downloads section. On tvOS, which has no downloads, search stays online and shows a failure notice while the server is away.

### Spotlight (iOS, iPadOS & macOS)

Search Spotlight for your downloaded music, favourite albums, artists and playlists, and items pinned to Home. Open a song to play it, or a collection to browse it. Downloaded collections open in Downloads, so they work offline.

Jelly Jams uses the music and artwork already on your device and asks Jellyfin for the names and details of your favourite collections. Favouriting a collection doesn't download its tracks. Signing out clears your Jelly Jams results from Spotlight.

### Optional [Jelly Jams Backend](https://github.com/PatrickTCB/JellyJamsBackend) integration

Connect to the optional companion service via Quick Connect (without ever sharing your Jellyfin access token) to unlock:

* **Mixtapes** — a dedicated Mixtapes library section and Home quick links, a Mixtape Composer for creating and managing custom tape recipes, and per-album/per-artist repeat limits.
* **Text to Tunes** — describe what you want to hear from the Home screen sparkles button (or Siri) to generate and play a queue from your library.
* **Lyric Search** — find songs by remembered lyrics right in Search or through Siri.
* **Infinite Queue** — automatically extends your queue when it nears the end (toggleable in Now Playing and Settings, including on remotely controlled devices).
* **Server Playlist** — opt into a shared playlist blended across opted-in users on your server.
* **Bans** — ban songs, albums, or artists from generated playlists from any context menu or the player header, and manage or reset them in Settings.

### Context menus everywhere

Right-click on macOS, long-press on iOS, iPadOS, and tvOS — play, shuffle, play next, add to queue, Instant Mix, add to playlist, pin to Home, view lyrics, share (iOS/macOS), download (iOS/macOS), ban (when connected to the backend), and more!

### Swipe actions on iOS

You can swipe songs in basically any list where you see them on iOS to quickly favourite, play next, add to queue, or remove from a playlist.

### Copy, paste, and drag & drop (macOS, iPadOS & iOS)

Songs, albums, artists, and playlists can be dragged or copied from any list, and dropped or pasted into the queue or a playlist's track list — collections expand to their songs when they land, and a dropped song is ready to play without a refetch. Copying an item to another app pastes plain text ("Song by Artist on Album"); only Jelly Jams understands the full item.

### `jellyjams://` links

Open or play a library item from a link: `jellyjams://<serverId>/<itemId>`. Add `?startplayback=true` to play the item instead of opening it (songs play alone, albums and playlists play from the top, artists shuffle). Without the flag, the link navigates to the item — songs open their album. The server id must match the server you're signed in to, and items your account can't see (like another user's private playlist) report "Item not found, or you don't have access to it." Works on macOS, iOS, iPadOS, and tvOS.

Any item's context menu offers **Share…** (iOS/macOS): pick the Jellyfin web link, which opens in any browser signed in to the server, or the `jellyjams://` link — with an optional Start Playback toggle that adds the play flag — and send it through the system share sheet.

### Lock screen, Control Center, AirPlay, and media-key control via `MPRemoteCommandCenter`

Full Now Playing integration (including lock-screen favourite toggling, AirPlay on iOS, and background audio under the tvOS screen saver). This helps with Siri integration and lets you control speaker usage too — so if you're listening on your HomePod in your dungeon and want to also hear the music in the green house you can say "Hey Siri, play the music in the green house too" and it should work.

### Native **Controls** menu & keyboard shortcuts (macOS and iPadOS)

I'm a huge keyboard shortcut guy. These are on top of normal media key controls and are meant to make browsing your library with the keyboard a breeze.

| Shortcut | Action |
| --- | --- |
| ⌘↩ | Play / Pause |
| Space | Play / Pause (in Now Playing) |
| ⌘→ | Next track |
| ⌘← | Previous track |
| ⌘⇧S | Toggle shuffle |
| ⌘⇧R | Cycle repeat mode |
| ⌃⌘I | Show or hide the Queue and Lyrics inspector |
| ⌘N | New playlist (or new mixtape in Mixtapes) |
| ⌘F | Search your library (Edit → Find…) |
| ⌘R | Refresh current view |
| ⌘, | Open Settings |
| ⌘? | Open Jelly Jams Help (macOS) |
| ⇧↑ / ⇧↓ | Extend track selection (macOS) |
| Esc | Clear track selection (macOS) |

## Requirements

* **macOS** with **Xcode 27 or later**
* **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** — `brew install xcodegen`
* A **Jellyfin server**. The SDK (`jellyfin-sdk-swift` 3.3.1+) is generated from the
  **Jellyfin 12** API, so a Jellyfin 12 server is expected.
* Deployment targets are **macOS 27**, **iOS/iPadOS 27**, and **tvOS 27**

## Building

### 1. Generate the Xcode project

`JellyJams.xcodeproj` is generated from `project.yml` and is deliberately **not** committed, so you must generate it after cloning:

```bash
git clone https://github.com/PatrickTCB/JellyJams.git
cd JellyJams
xcodegen generate
```

You should only need to do this once. You manage your `.xcodeproj` file as normal once it's generated.

### 2. Set your signing team

The project uses an environment variable for the Apple Developer Team ID to keep it portable. Before generating the project, set your team ID in your shell (e.g., in `~/.zshrc`):

```bash
export DEVELOPMENT_TEAM=YOUR_TEAM_ID
```

Find your Team ID in Xcode under *Settings → Accounts*, or at [developer.apple.com](https://developer.apple.com/account) under *Membership*. After setting the variable, re-run `xcodegen generate`.

A free Apple ID gives you a personal team, which is enough to build and run locally.

### 3. Set the handover key (optional)

Handover — controlling or moving playback between your devices — needs a transport key baked into the build. If you want your build to do handover, set these before running `xcodegen generate`:

```bash
export HANDOVER_AUTH_KEY="$(openssl rand -hex 32)"
export HANDOVER_AUTH_KV=1
```

Leave them unset and everything still builds and runs — the app just quietly has no handover (no advertising, no browsing). The tests don't need the key; they install their own.

One catch: **every device you want talking handover must be built with the same key**. Generate it once and keep it around (e.g., in `~/.zshrc`) rather than minting a fresh one per build — devices built with different keys find each other but can't read each other's credentials. If you ever do rotate the key, bump `HANDOVER_AUTH_KV` so peers can tell the skew apart from garbage.

### 4. Build and run

```bash
open JellyJams.xcodeproj
```

Then just use the standard Xcode tools to build test versions of the app.

## Testing

I had different LLMs write me a huge number of tests. You can run them with ⌘U and while not perfect, they're reliable enough to catch mistakes that I make or have made.

## License

Mozilla Public License 2.0 — see [LICENSE](LICENSE).

## Finamp

Jelly Jams is obviously not a fork or clone of the [Finamp](https://github.com/finamp-app/finamp), but I have poured over their code extensively. It's a great app that I have consulted countless times to see real world examples of somebody working with the Jellyfin API as well as inspiration for layout and design.

## Icon

Icon based on [this stock photo](https://unsplash.com/photos/photo-of-black-and-brown-cassette-tape-FZWivbri0Xk) by [Namroud Gorguis](https://unsplash.com/@namroud).
