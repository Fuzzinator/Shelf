<p align="center">
  <img src="docs/banner.png" alt="Shelf" width="100%">
</p>

<p align="center">
  An iPhone app for listening to the audiobooks on your Plex, Audiobookshelf or Storyteller server.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/iOS-17%2B-000000?style=for-the-badge&logo=apple&logoColor=white" alt="iOS 17+">
  <img src="https://img.shields.io/badge/Swift-SwiftUI-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift and SwiftUI">
  <img src="https://img.shields.io/badge/Plex-Media%20Server-E5A00D?style=for-the-badge&logo=plex&logoColor=white" alt="Plex Media Server">
  <img src="https://img.shields.io/badge/dependencies-none-6E3068?style=for-the-badge" alt="No dependencies">
</p>

<table align="center">
  <tr>
    <td align="center" width="25%"><img src="docs/screenshots/home.png" alt="Home" width="200"><br><sub><b>Home</b></sub></td>
    <td align="center" width="25%"><img src="docs/screenshots/library.png" alt="Library" width="200"><br><sub><b>Library</b></sub></td>
    <td align="center" width="25%"><img src="docs/screenshots/player.png" alt="Now Playing" width="200"><br><sub><b>Now Playing</b></sub></td>
    <td align="center" width="25%"><img src="docs/screenshots/collections.png" alt="Collections" width="200"><br><sub><b>Collections</b></sub></td>
  </tr>
</table>

## What this is

I keep my audiobooks on Plex, and Plex's apps treat them like music. Every book is an album, every file is a
song, and keeping track of where you are in a 20 hour book is mostly up to you. I wanted something that just
remembered my place, handled series properly, and still worked on a plane. So I made Shelf.

It talks to your Plex server directly. No Shelf account and no Shelf server are involved, so it's just your
phone and your server.

## Features

<table>
<tr>
<td width="50%" valign="top">

### Listening
- Remembers where you stopped in every book
- Speed from 0.8× to 2×, and you pick how far the skip buttons jump
- Sort by Author to browse authors and their books
- Bookmarks with notes: save a spot, write down why, and jump back to it
- Any book can have its own speed, skip times, rewind and sound settings
- Automatic rewind: backs up when you hit play after a pause (more the longer you were away, or to the start of the chapter if you were near it), and after calls, Siri or navigation prompts
- Show your progress through the whole book or through the chapter, in the player and on the lock screen, with optional time remaining
- Snap to Sentences: skips and rewinds land at the start of a sentence, using the book's transcript or live transcription
- Chapters inside M4B files, with a chapter list
- Sleep timer by minutes or end of chapter, with a fade out and shake to extend
- AirPlay, lock screen controls
- Live Activity on the lock screen and Dynamic Island, plus home screen and lock screen widgets
- Car mode: giant buttons, dark screen, screen stays on
- iPad layout: a sidebar, a full-screen two-column player, and a two-column book page
- A reading list: add books from any menu, see it on Home and as a Library filter, and manage it in Settings. Kept on the server as a playlist, on both Audiobookshelf and Plex
- Storyteller as a library: listen to its audiobooks (streamed or downloaded), with series, collections and chapters, and keep your place in step with Storyteller. Editing and the reading list stay on the phone or in Storyteller
- Read along: open an ebook linked to a book and follow the narration with the current sentence highlighted. Reads EPUB, PDF, Word (.docx), FB2, RTF, HTML and text. Ebooks come from Audiobookshelf, from Storyteller, or OPDS servers such as Kavita, Calibre-Web and Komga (found by title, optionally linked automatically), or from a file you choose
- If the audiobook opens with an introduction, set where the text starts (by ear, or by having Shelf listen for it) in the reader’s text settings
- Collections: books in a series are in series order, and can be dragged into your own order
- Read-along sync by listening: Shelf transcribes short clips of the audiobook on the phone and finds those words in the text, to correct the estimate. Runs on request, automatically every couple of minutes, or across a whole downloaded book
- Narrated EPUBs (Storyteller and others with EPUB 3 Media Overlays): the sentence timings in the book are used to follow the narration exactly, and the book's own audio is left out when it's added
- No ebook? Shelf can write out a downloaded audiobook as text on the phone with Apple's speech recognition (long audio on iOS 26, short clips before that), with each sentence timed so the text follows the narration exactly
- Live text: with no ebook and nothing downloaded, Shelf can write out the next few minutes of the stream as you listen, and follow along with it
- Listening stats: time per day, streaks, books finished this year and time left in each series
- A listening log, so if you skip somewhere by accident you can get back
- Up Next queue
- A log kept on the phone for tracking down problems, which you can read or export in Settings › Advanced, and a Report an issue button at the bottom of Settings that emails support with the log attached
- Siri and Shortcuts: "Resume Shelf", "Play Mistborn in Shelf", "Pause Shelf", sleep timer, skip back and forward

</td>
<td width="50%" valign="top">

### Sound
- Volume boost for books that were recorded too quiet
- Even out volume, for narrators who whisper and then shout
- Spatial audio

</td>
</tr>
<tr>
<td valign="top">

### Downloads
- Grab the original file, or have Plex shrink it to a 128, 96 or 64 kbps MP3 on the way down
- Downloads keep going after you leave the app
- A dropped connection picks up where it left off instead of starting over
- Can grab the next book in a collection when you're getting close to the end
- Can delete books after you finish them, or clear finished ones on its own when the phone gets low on space
- A storage page shows how big each book is, so you can see what's eating your space and remove a few at once
- Follows your Wi‑Fi and mobile data settings

</td>
<td valign="top">

### Offline and low data
- Offline mode only shows what's downloaded and doesn't touch the network
- If your connection drops, Shelf asks if you want to switch to it
- While it's on there's a banner up top, and tapping it turns it back off
- Low data mode streams at a lower quality, loads smaller covers and saves downloads for Wi‑Fi
- If your iPhone's Low Data Mode is on, Shelf goes along with it

</td>
</tr>
<tr>
<td valign="top">

### Library
- Home, Library and Collections tabs, grid or list
- A–Z scrubber down the side of Library and Collections
- Search by title, author, collection or file name
- Continue listening, recently added, finished
- Works with more than one server or library, and keeps them separate

</td>
<td valign="top">

### Server tools (owners only)
- Suggested collections: Shelf spots series in your library and makes them into Plex collections in one tap
- Fix bad matches using Audible, Apple Books or Open Library
- Edit book details, browse folders, check file info
- Delete from the server, after showing you the exact files that'll be removed

</td>
</tr>
</table>

<p align="center">
  <img src="docs/screenshots/book.png" alt="Book" width="190">&nbsp;&nbsp;
  <img src="docs/screenshots/suggestions.png" alt="Suggested collections" width="190">&nbsp;&nbsp;
  <img src="docs/screenshots/downloads.png" alt="Downloads" width="190">&nbsp;&nbsp;
  <img src="docs/screenshots/settings.png" alt="Settings" width="190">
</p>

## How it works

### Plex does the heavy lifting

You sign in with your Plex account (same pop-up the Plex apps use), pick a server, and pick your audiobook
library. You can also type in a server address if you'd rather. After that Shelf just uses Plex's normal API.
Albums are books, tracks are the files in them, and collections are collections.

Your spot in each book is saved on the phone every few seconds and sent to Plex while you listen. Tracks you
finish get marked as played in Plex too, so the Plex apps and your other devices stay in sync with Shelf. If two
devices disagree, whichever one you listened on most recently wins.

### Series detection

Everybody names their audiobook files differently, so Shelf doesn't look for one specific pattern. It checks the
Plex title, the file name and the folder names for each book, and every number it finds is a possible book
number. Some examples:

| Named like this | Shelf reads it as |
| --- | --- |
| `Dragon Blood 01 The Raptor` | *Dragon Blood*, book 1, "The Raptor" |
| `The Way of Kings (The Stormlight Archive, Book 1)` | *The Stormlight Archive*, book 1 |
| `Terry Pratchett - Discworld 12 - Witches Abroad` | *Discworld*, book 12 |
| `Wheel of Time, Book Two: The Great Hunt` | *Wheel of Time*, book 2 |
| `The Expanse/03 - Abaddon's Gate.m4b` | the folder *The Expanse*, book 3 |
| `Mistborn/Book 1 - The Final Empire/CD1/01.mp3` | *Mistborn*, book 1 |
| `Dresden Files 01.5 - Restoration of Faith` | *Dresden Files*, book 1.5 |
| `Foundation_Series_02_Foundation_and_Empire` | *Foundation Series*, book 2 |

Then it groups books that share a series name or sit in the same folder. A group only gets suggested if the
numbers actually look like a series: mostly different from each other and not too spread out. That's how
*Catch-22*, *Fahrenheit 451* and *Ready Player One* stay out of it. If a book could go in two groups, the bigger
one gets it.

### Background downloads

iOS has a background download service, but it can't always reach a Plex server on your home network. So Shelf
uses both. While the app's open it downloads the normal way. When you leave, whatever's downloading gets handed
off to the background service, and iOS wakes Shelf up when a file finishes so it can start the next one.

```mermaid
flowchart LR
    A[Tap Download] --> B{Shelf open?}
    B -- yes --> C[Normal download]
    B -- no --> D[iOS background download]
    C -- you leave the app --> D
    D -- file done --> E[iOS wakes Shelf<br/>to start the next one]
    E --> D
    D -- can't reach server --> F[Waits until you<br/>open Shelf again]
    F --> C
```

Unfinished downloads are saved to a list, so they'll keep going after the app gets closed or the phone
restarts. The one exception is swiping Shelf away in the app switcher. iOS kills downloads for any app when you
do that, but they'll start back up next time you open it.

If you pick a smaller download size, your Plex server converts the file as it sends it. At 64 kbps a 10 hour book
comes out around 290 MB.

### Auto-downloading the next book

Turn on **Download next in collection** and pick when it should kick in: halfway, 75% or 90% through. Once you
get there, Shelf looks for a collection the book is in and downloads whatever comes next. It goes by series
number if it found one, and otherwise it goes by the order of the collection. Books you've already finished get
skipped. It'll wait for Wi‑Fi unless you've said downloads on mobile data are OK.

### Siri and Shortcuts

Shelf shows up in the Shortcuts app and answers to a few phrases out loud: "Resume Shelf", "Play (book) in Shelf",
"Pause Shelf", "Set a sleep timer in Shelf", "Skip back in Shelf", "What's playing in Shelf". Starting a book opens the
app, since iOS only lets an app begin playing from the foreground. Pausing, skipping and the sleep timer don't need to.

For Siri to find a book by name before the app has loaded your library, Shelf keeps a short list of titles and authors
on the phone. It's refreshed each time the library loads.

### Storage

Downloads can add up, so there's a storage page under Settings › Downloads. It shows how much Shelf uses compared to
what else is on the phone, lists every download by size, and lets you remove one or a bunch. With "Free up space
automatically" on, Shelf clears finished books when free space drops below the amount you pick: whichever you
listened to longest ago goes first, and never the book that's playing. It also checks before starting a download, and
tells you if there isn't room.

### Offline mode

With offline mode on, Shelf doesn't make any network requests at all. You only see what's downloaded, your
progress gets saved on the phone, and it all syncs back to Plex when you turn offline mode off. If you lose your
connection, or your server stops answering, Shelf asks once if you want to switch over. If you said yes, it'll
ask again when you're back online.

## The code

It's all SwiftUI, with no third-party packages.

| File | What's in it |
| --- | --- |
| `BookServer.swift` | What the app needs from any audiobook server, and how to add a new kind |
| `PlexServer.swift` | Plex: sign in, servers, libraries and API calls |
| `AudiobookshelfServer.swift`, `AudiobookshelfViews.swift` | Audiobookshelf: sign in and API calls |
| `LibraryStore.swift` | The library in use, and which server type answers for it |
| `Models.swift`, `LocalEdits.swift` | Books and files as the app sees them, and changes kept only on the phone |
| `Player.swift` | Playback, saved positions, sleep timer, auto-downloading |
| `Chapters.swift`, `Sleep.swift` | Chapters and the sleep timer |
| `SettingsPages.swift` | Siri & Shortcuts and Lock Screen & Widgets settings |
| `ReadingList.swift` | The reading list and its settings page |
| `Reader/` | EPUB reader and the read-along |
| `Reader/Transcribe.swift`, `Reader/ModernSpeech.swift` | Writing an audiobook out as a timed, readable text |
| `Reader/LiveText.swift` | Text written out a few minutes ahead of the listener |
| `StorytellerServer.swift`, `StorytellerViews.swift` | Storyteller as a library: audiobooks, progress, collections and sign-in |
| `Reader/Storyteller.swift` | Signing in to Storyteller and fetching its read-along books |
| `Reader/SpeechSync.swift` | On-device speech recognition used to line the text up with the audio |
| `Stats.swift` | Listening time, streaks and series progress |
| `Sound.swift` | Volume boost and leveling |
| `Notes.swift` | Bookmarks, notes and per-book playback settings |
| `Sync.swift` | Keeping progress in sync with Plex |
| `WidgetSync.swift`, `Shared/`, `Widgets/` | Live Activity and widgets |
| `Intents.swift` | Siri and Shortcuts: the actions, the book list Siri searches, and the phrases |
| `Storage.swift` | Download sizes, free space, and clearing finished books |
| `Downloads.swift` | The download queue, plus the foreground and background download code |
| `Series.swift` | Series detection |
| `Views.swift` | App setup, tabs, the book page, Now Playing, offline prompts |
| `Home.swift` | Home and Library tabs, grids, lists, the A–Z scrubber |
| `Browse.swift` | Collections and folders |
| `Settings.swift` | Settings, offline and low data modes, connection checks |
| `Actions.swift`, `Organize.swift`, `Manage.swift` | Book menus, collections, matching, deleting |
| `Match.swift`, `Extras.swift`, `Info.swift` | Catalog lookups, editing, listening log, car mode, file info |
| `Log.swift` | The log: what gets written, how it's kept small and private, and crash reports from iOS |
| `Advanced.swift` | Settings › Advanced, the log viewer and export, and the Report an issue row |
| `Report.swift` | The report email, and the "Encountered Critical Error" prompt that offers to send it |

A few things worth knowing if you dig in:

- **Each server is kept separate.** Plex IDs are only unique on a single server, so positions, finished books,
  listening logs and downloads are all stored per server.
- **Anything that deletes stuff asks first.** Deleting from the server lists the exact files, and Fix matches
  goes through books one at a time and doesn't save anything until you tap.
- **Assume the server might not be there.** Every screen needs to do something sensible when it isn't.

## Privacy

No analytics, no tracking, and no Shelf server. Shelf keeps a log of what it's doing on the phone, to help find
problems. It stays there unless you export it or tap **Report an issue**, which opens an email you can read and
change before sending. Passwords, sign-in tokens and server addresses are removed from it, and books are noted by
number rather than title. Each day starts a fresh log, and you can clear it any time in Settings › Advanced.

The app only connects to:

- **Your Plex server**, for books, covers and progress
- **plex.tv**, to sign in and find your servers
- **Audible, Apple Books and Open Library**, but only when you use *Find match*

## Building it

<details>
<summary><b>With a Mac and Xcode</b></summary>

<br>

The project file is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
xcodegen generate
open Shelf.xcodeproj
```

Set your own team and bundle ID under *Signing & Capabilities* and run it on your phone.

</details>

<details>
<summary><b>Without a Mac (GitHub Actions and Sideloadly)</b></summary>

<br>

1. Fork this repo. The workflow in `.github/workflows/build.yml` builds an unsigned `Shelf.ipa`.
2. Go to the **Actions** tab, run **Build IPA**, and download the *Shelf* artifact once it's green.
3. Install [Sideloadly](https://sideloadly.io), plug in your iPhone, drag `Shelf.ipa` in, and sign in with your Apple ID.
4. On the phone, turn on **Settings › Privacy & Security › Developer Mode**, then trust your Apple ID under
   **Settings › General › VPN & Device Management**.

Leave Sideloadly's option to remove app extensions turned off, or the widgets won't be installed. Sharing book
details with the widgets needs an App Group, which a free Apple ID may not get; Settings › Widgets says whether
it worked.

With a free Apple ID the app expires after 7 days. Sideloadly can refresh it for you, and reinstalling doesn't
wipe your downloads.

</details>

## Logging

Use `Log` anywhere in the app:

```swift
Log.info(.playback, "Started book \(book.id)")
Log.warn(.network, "Request failed: \(Log.describe(error))")
Log.error(.download, "Download failed: \(Log.describe(error))")
Log.debug(.network, "…")   // only kept while Settings › Advanced › Detailed logging is on
```

Log book ids, not titles, and never log tokens or passwords (anything that looks like one is stripped anyway).
The log is two files of up to 768 KB each in Application Support/Logs. Each day starts a fresh one; yesterday's
is kept until the next day.

For something the app can't recover from, use `Log.critical`. It's logged like an error and pops up "Encountered
Critical Error. Send report to developer?", which opens the same email as Report an issue. It asks at most once
every six hours, and people can turn it off in Settings › Advanced.

## Contributing

Issues and pull requests are welcome. If one of your series doesn't get picked up, open an issue with the book's
title and its file path. The folder names matter, and that's the easiest way for me to add support for new naming
styles.

<!-- ## License
Add a LICENSE file and describe it here. -->

<p align="center">
  <sub>Shelf isn't affiliated with or endorsed by Plex, Inc. Plex is a trademark of Plex, Inc.</sub>
</p>
