# Saddle

Saddle mounts SFTP servers as folders. On the Mac it is a menu bar app and each saved connection is a Finder volume. On iPhone the same connection is a location in the Files app. The Mac app (`saddle/`) and the iPhone app (`SaddleIOS/`) edit profiles, preferences, and host key verification. The File Provider extension (`SaddleFileProvider/`, shared with `SaddleFileProviderIOS`) enumerates, reads, and writes remote files. Shared code (`Shared/`) manages the SSH session, keychain access, and known-hosts store.

## Requirements

### Mac

- macOS 27.2 or later
- Xcode 27.2 or later
- A development team, so the app and the extension can share an App Group and the data-protection keychain

Open `saddle.xcodeproj` and run the `saddle` scheme. The extension is embedded in the app. Unit tests live in the `saddleTests` target:

```sh
xcodebuild test -project saddle.xcodeproj -scheme saddle -destination 'platform=macOS' -only-testing:saddleTests
```

### iPhone

- iOS 17.0 or later (iPhone and iPad). This matches Citadel 0.12, which already builds for iOS 17. The SSH library did not need a change.
- Xcode 27.2 or later
- The same development team (`642D33P2TL`)

Run the `SaddleIOS` scheme on a device. The iOS File Provider extension is embedded in that app. The Mac bundle IDs are unchanged:

- Mac app: `dev.fddl.saddle`
- Mac extension: `dev.fddl.saddle.SaddleFileProvider`

The iPhone targets use new IDs under that prefix, because the Mac targets stay macOS-only (menu bar, sandbox, and the `TEAMID.saddle.shared` App Group). An extension's bundle ID also has to begin with its app's bundle ID:

- iPhone app: `dev.fddl.saddle.ios`
- iPhone extension: `dev.fddl.saddle.ios.FileProvider`

iOS App Groups cannot use the Mac form `$(TeamIdentifierPrefix)saddle.shared`. Both iPhone targets use `group.dev.fddl.saddle.shared`. The shared Keychain group is `$(AppIdentifierPrefix)group.dev.fddl.saddle.shared`. Register these in the developer portal (or let automatic signing create them) before the first device build:

1. App ID `dev.fddl.saddle.ios` with App Groups and Keychain Sharing.
2. App ID `dev.fddl.saddle.ios.FileProvider` with the same two capabilities.
3. App Group `group.dev.fddl.saddle.shared`, enabled on both App IDs.
4. Keychain Sharing group `group.dev.fddl.saddle.shared` on both App IDs.

Do not change the existing Mac App IDs or the Mac group `TEAMID.saddle.shared`. A Mac and an iPhone do not share that container; connections are saved on each device.

## How a connection works

1. You save a host, a remote folder, and either a password or an OpenSSH private key (Ed25519 or RSA). Secrets go to the shared keychain, not `profiles.json`.
2. Connect verifies the server key. A new key must be accepted in the app. A changed key shows the old and new fingerprints and is not stored unless you replace it. On iPhone, replacing a changed key also requires typing the host identifier (`host`, or `[host]:port` when the port is not 22). The extension refuses both cases on its own, because it cannot show UI. If the saved pin list cannot be read, Saddle does not treat that as a first connection and does not ask you to trust a new key.
3. Finder, or the Files app, talks to the extension. Item identifiers are stable UUIDs mapped to remote paths. Remote changes are detected by re-listing directories that have already been opened.

Deletes are permanent. SFTP has no trash.

## iPhone

After you connect, the server's display name appears under **Files → Browse → Locations**. If it is missing, open the Locations menu (the ••• or Edit button) and turn Saddle on. Other apps open, edit, and save files there the same way they use iCloud Drive. "Show in Files" in Saddle opens that location.

The iPhone app can import a private key from Files (including On My iPhone → Saddle, which file sharing exposes) or from the clipboard, and it can import an OpenSSH config file you pick in Files. There is no launch-at-login item and no Reveal in Finder. Settings that still apply: notifications, new-connection defaults, known hosts, prefetch limits, and an optional Face ID or device-passcode lock. The lock and the app-switcher cover follow the same idea as [CoffeeSSH](https://github.com/aviatorcards/CoffeeSSH) (GPL-3.0). Parts of the host-key sheet, key import sheet, and lock screen were adapted from that project; see the file headers. Saddle keeps its own SFTP session (Citadel) and does not embed CoffeeSSH.

### Limits on iPhone

- The extension is not a background daemon. Files launches it to list or transfer, then the system can suspend or jetsam it. Memory is far tighter than on the Mac, and Citadel buffers a whole directory name list, so a huge folder can fail. Transfers are chunked, but a killed upload stops; the previous file is kept until the new bytes are in place (see the backup note below).
- While Saddle is in the foreground it asks Files to refresh the root of each connection on that connection's interval. An open subfolder updates when you pull to refresh. After you leave Saddle, refresh waits until Files asks again.
- "Keep all files downloaded" and download-ahead can use a lot of that limited memory. Prefer the smaller defaults on a phone.
- The phone must have been unlocked once since boot before the extension can read the Keychain (`AfterFirstUnlock`).
- Local network servers need the Local Network permission, on the app and on the extension.
- There is no in-app file browser and no Secure Enclave identity. A hardware key that needs Face ID on every signature cannot be used by the extension, which has no UI. Ed25519 and RSA keys in the Keychain are what Files can use.
- The iOS Simulator's File Provider support is incomplete. Trust a device for the Files checks. Local Network privacy is not simulated.

### If Files says "Content Unavailable"

The location row in Files only means the domain was registered. A blue dot and "Waiting for Files to connect…" means the extension has not reported a session. After 20 seconds that row turns into an error instead of spinning.

The extension's Info.plist is used as-is (`GENERATE_INFOPLIST_FILE` is off for `SaddleFileProviderIOS`), so the built appex keeps `NSExtension` / `com.apple.fileprovider-nonui` / principal class `SaddleFileProviderIOS.FileProviderExtension`. Both targets' entitlements, for every configuration, are the files that list App Group `group.dev.fddl.saddle.shared` and keychain group `$(AppIdentifierPrefix)group.dev.fddl.saddle.shared`.

The extension writes `extension launched` to the console subsystem `dev.fddl.saddle.fileprovider` before any Keychain call. If the App Group container is available it also appends that line to the shared activity log and to `extension-heartbeat.txt`. If the container is nil, it writes `extension-launch.log` in its own Application Support folder instead, which this app cannot read. After Connect, Saddle asks `fileproviderd` for the folder URL and a directory listing, and puts that `NSError` (domain, code, and underlying error) in Recent Activity. If the shared container still has no heartbeat when the 20 second wait ends, Recent Activity says so.

1. Install this build. Connect Venus from the foreground. Allow Saddle under Settings → Privacy & Security → Local Network if asked.
2. On a Mac, open Console.app, select the iPhone, and filter subsystem `dev.fddl.saddle.fileprovider`. Open the Saddle location in Files.
3. Console should show `extension launched`. If it does not, the process never entered `init` (the appex did not load). If it shows `app group container nil`, the extension's signed entitlements do not include `group.dev.fddl.saddle.shared`.
4. In Saddle, Recent Activity should include a `getUserVisibleURL` or `domain root` line. Copy that line if the folder still fails. A missing heartbeat line means the extension did not write into the container this app is reading.
5. Settings → Advanced still shows whether this app's container is shared and which Keychain group it accepted.

## Settings & Preferences

Saddle includes a dedicated macOS Settings window (accessible via `⌘,`, from the menu bar popover header or footer, or within the Connections manager):

Saddle includes a dedicated macOS Settings window (accessible via `⌘,`, from the menu bar popover header or footer, or within the Connections manager):

- **General**:
  - **Launch at Login**: Enable or disable automatic background launch at user login via `SMAppService`.
  - **Finder Integration**: Automatically open and reveal the mounted directory in Finder upon connection.
  - **Notifications**: Granular toggles for connection failure alerts, successful mount notices, and disconnection alerts.
- **Connection Defaults**:
  - Configure initial values for newly created connections (default port, default username, remote directory, default parallel SFTP channels 1–8, remote refresh check interval, and hidden file visibility).
- **Known Hosts**:
  - Inspect all trusted SSH server host keys stored in Saddle's `known_hosts.json`.
  - Search and filter by hostname, port, or SHA-256 fingerprint.
  - Copy fingerprints to clipboard or forget individual/all host keys to prompt verification on subsequent connections.
- **Advanced**:
  - Inspect the App Group shared container directory with one-click "Reveal in Finder".
  - View logged event counts and clear the activity log.
  - App version and architecture overview.

## Limits worth knowing

- Versions are the remote size plus modification time in whole seconds. Two different edits in the same second with the same size look identical, and the later upload can replace the earlier one.
- Symbolic links that resolve inside the mounted folder appear as their targets, so a linked folder is browsable and a linked file opens and saves normally (saves go to the target). Links that point outside the mounted folder, or nowhere, are not shown. Deleting a link only removes the link, and a recursive delete never walks into a linked folder.
- Overwriting a file moves the previous version aside as `.saddle-<id>.<name>.bak` until the new bytes are in place. If an upload is interrupted and the original is missing, that backup stays visible so you can recover it.
- `~/.ssh/config` import follows OpenSSH's "first value wins" rule and skips `Match` and `Include`.
- Changing a password or key passphrase on a connection that is already mounted takes effect the next time that SSH session reconnects. Changing the host, user, port, remote folder, or key file drops the session immediately.
