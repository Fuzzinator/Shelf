# Shelf: install from a Windows PC, no Mac

## Build (GitHub does it)
1. Make a free account at github.com and create a new private repository.
2. Unzip, then "uploading an existing file": drag in everything inside the Shelf folder.
3. Check that .github/workflows/build.yml is there. If not: Add file > Create new file, type that path, paste the contents.
4. Actions tab > Build IPA. When it turns green, download the "Shelf" artifact and unzip it to get Shelf.ipa.

## Install
1. Install Sideloadly (sideloadly.io) plus the web (not Microsoft Store) versions of iTunes and iCloud.
2. Plug in the iPhone, drag Shelf.ipa into Sideloadly, enter your Apple ID, press Start.
3. On the iPhone: Settings > Privacy & Security > Developer Mode (on), then Settings > General > VPN & Device Management > trust your Apple ID.

A free Apple ID signature lasts 7 days. Turn on auto-refresh in Sideloadly, or reinstall over the top (downloads are kept).

## Downloads
Open a book, tap Download. Keep the app open until it finishes.
Settings › Downloads sets the quality: the original file, or a smaller MP3 (128, 96 or 64 kbps) that your Plex server converts while downloading.
