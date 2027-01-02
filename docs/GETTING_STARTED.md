# Install and start reading

Download KMReader from [GitHub Releases](https://github.com/LeValue/KMReader-Porting/releases).

- **Android 7 or later** — choose the APK for your architecture (`arm64`,
  `armv7` or `x64`), open it and confirm installation. Most current phones use
  `arm64`. KMReader selects the matching APK for in-app updates.
- **Windows 10 or 11 x64** — if the release includes a setup executable, run it
  and choose the install location, install scope, Start menu shortcut and optional desktop shortcut.
  For portable use, extract the full ZIP into a writable folder and run
  `KMReader/kmreader.exe`. EPUB reading uses the
  [WebView2 Runtime](https://developer.microsoft.com/en-us/microsoft-edge/webview2/).
  Windows packages include the MSVC runtime and are distributed without an
  Authenticode signature.

Each release includes `SHA256SUMS.txt`. On Windows, use `Get-FileHash` to
check a download.

## Update

Open **Settings → About → App updates**. Android asks for confirmation in the
system installer. Windows backs up the application files, applies the update
and reopens the app.

To upgrade manually, install the official APK or Windows setup over the
existing app. For a portable Windows install, close KMReader and extract the
complete ZIP. Use the setup executable to update an all-users installation in
a protected directory. The Android release
keeps the package ID and signing certificate of KMReader Preview, so Android
can update it in place. The Windows app stores library data separately from
the installation folder.

## Read with Komga

Add your Komga URL under **Settings → Servers**. Include any reverse-proxy
prefix and sign in with your Komga credentials or API key. Use HTTPS when
connecting outside a trusted network. Browse a library and download a volume
to read offline. KMReader synchronizes progress when the server is available.

### Server DNS

Keep the HTTPS hostname, port and any path prefix in the URL. Edit the
existing profile to keep offline books. **Server DNS** applies to this
profile, including background downloads. Existing profiles keep their
previous DNS setting. To replace a manual address, choose **Automatic**
or a provider and save. No IP is required for these choices.

- **Automatic** is the default for new profiles. It tries the device
  resolver first. For HTTPS hostnames, if lookup fails, times out or returns
  only unusable addresses, it queries Google over HTTPS. IP literals,
  HTTP, single-label hosts, common local suffixes such as `.local` and
  `.ts.net`, and connections using a system proxy stay on the system path.
- **System DNS** uses the device resolver without an external fallback.
- **Google**, **Cloudflare** and **Custom DNS over HTTPS** send the server
  hostname directly to the chosen resolver. For a custom provider enter an
  HTTPS endpoint supporting RFC 8484 POST, without credentials, query or
  fragment. The device must be able to resolve the provider itself.
- **Manual IPv4** connects to a private IPv4 address without a DNS lookup
  for Komga. Enter the port only in the server URL.

A DNS provider receives the hostname, not Komga credentials or book paths.
KMReader checks TLS against the original hostname and stops on certificate
errors. DoH answers are cached in memory for up to their remaining TTL,
capped at five minutes. To reach a private address away from home, connect
a VPN that routes traffic to the same address and port.

See [Komga library management](KOMGA_LIBRARY_MANAGEMENT.md) for administration
and batch uploads.

## Read without an account

Open **Local Books → Import Files** to import EPUB, PDF or comic archives.
KMReader keeps a copy and remembers reading progress. Removing an imported
copy preserves the original file.

PDFs open in the comics reader with page turns, search and a table of contents.
The native PDF view is available under reader settings for text selection.

## Read with Kindle

Add an Amazon.it account under **Settings → Servers**. The Kindle integration
offers supported reading positions in the EPUB reader and can send personal
documents. See [Kindle](KINDLE_IMPORT.md) for setup, sync and limitations.

## Protect books, series and libraries

Open a book, series or library and select the lock in the top bar. For a local
book, use its menu. Confirm with the device screen lock or Windows Hello.
Under **Settings → Protected content**, choose whether to blur covers, hide
titles, hide entries entirely or keep them visible and require authentication
to open them. Turn off **Default** to customize one lock. A book
override takes precedence over its series, then its library, then the app default.

Open **Protected content** to find hidden entries, change or remove a lock, or
lock everything again. Opening a protected book unlocks its enclosing library
and series for the session. Separately locked siblings still require authentication.
Returning from the background while content is unlocked requires authentication.

With the updated companion, personal Komga locks and visibility preferences
sync across devices on the same account. Unlocks stay on the device. Offline
changes are sent when connected. Local files and Kindle keep device settings.

Under **Settings → Server Management**, use **Manage accounts** for roles
and libraries. Use **Server protection** for book, series and library rules.
Choose **Require unlock**, **Hide completely** or **Free access** and set
exceptions per reader. Original clients need the nginx filter to hide locked
items. An explicit free-access exception lets the original client see that item
within the reader’s Komga permissions. Device authentication is checked by the
port. It is not remotely attested. Cached data and earlier downloads may remain.
See [Komga account setup](KOMGA_LIBRARY_MANAGEMENT.md#account-e-protezione-sul-server)
for installation, supported routes and security limits.

## Get help

Use the version from **Settings → About** when reporting a problem. Include
the OS, file format and steps to reproduce. Remove credentials, private URLs
and personal content before sharing a log or screenshot.
[Report a problem](https://github.com/LeValue/KMReader-Porting/issues)
