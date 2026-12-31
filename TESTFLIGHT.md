# Shipping Talehold to TestFlight (no Mac needed)

## One-time setup
1. Join the Apple Developer Program.
2. At developer.apple.com > Certificates, Identifiers & Profiles > Identifiers:
   - Add an App Group: `group.com.3pupperstudios.Talehold`
   - Add App ID `com.3pupperstudios.Talehold`, enable App Groups and pick that group. Also enable **iCloud** (with CloudKit support), add the iCloud Container `iCloud.com.3pupperstudios.Talehold` under Identifiers, and assign it to this App ID.
   - Add App ID `com.3pupperstudios.Talehold.widgets`, same capability and group.
3. At App Store Connect > Apps, add a new iOS app with bundle ID `com.3pupperstudios.Talehold`.
4. At App Store Connect > Users and Access > Integrations > App Store Connect API, create a team key with the **Admin** role. Download the `.p8` (offered only once). Never commit it.
5. On GitHub > Settings > Secrets and variables > Actions, add:
   - `ASC_KEY_ID`: the key's ID
   - `ASC_ISSUER_ID`: the issuer ID shown above the key list
   - `ASC_KEY_P8`: the whole contents of the `.p8` file
   - `APPLE_TEAM_ID`: from your developer account's Membership details

## Each release
Push, then run **Actions > TestFlight > Run workflow**. The build number comes from the run number.
Change `CFBundleShortVersionString` (both places in `project.yml`) for a new version.

## External testers (needs Beta App Review)
- Privacy policy URL: https://github.com/Fuzzinator/Talehold/blob/main/PRIVACY.md (the repo must be public)
- Feedback email: 3PupperStudiosSupport@proton.me
- **Reviewer access:** a reachable HTTPS test server (for example Audiobookshelf) with a few public-domain books and a test login that cannot delete anything. Put the address and login in the review notes.
- Beta description: "Talehold plays audiobooks from your own Plex, Audiobookshelf or Storyteller server."
- What to test: "Sign in, play a book, download it and play it offline, then try the lock screen controls, widgets and Siri."

Internal testers (people on your App Store Connect team) don't need review.
