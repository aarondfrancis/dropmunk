# OS Drop

A translucent macOS desktop drop zone for **Laravel OS**, built with native Swift, AppKit, and Metal.

Drag a file over the glass well on any display. It turns dark as you approach, shows upload progress around the rim, and ripples when the file reaches your Laravel OS **Inbox**.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="store/drops-dark.png">
    <img src="store/drops-light.png" width="400" alt="The Drops tab shows a PDF uploading and five completed uploads beside the desktop drop zone.">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="store/destination-dark.png">
    <img src="store/destination-light.png" width="400" alt="The Destination tab shows OS Drop connected to the Laravel OS Inbox.">
  </picture>
</p>

## Install

Download the latest universal macOS DMG (`OSDrop_<version>_universal.dmg`) from [GitHub Releases](https://github.com/aarondfrancis/os-drop/releases/latest), open it, and drag **OS Drop** into **Applications**. Releases are Developer ID signed and notarized for Apple Silicon and Intel Macs (macOS 14+).

OS Drop checks GitHub Releases (`latest.json`) automatically in the background, or you can check anytime by right-clicking OS Drop → **Updates**.

## Features

- **Glass** is the default. The desktop and windows show through the well as they change. Adjust **Depth** in **Appearance** to change the shading and highlights. OS Drop takes no screenshots, requires no Screen Recording permission, and never polls your window list.
- **Wallpaper** bends a static image from your desktop wallpaper file. The well switches to Glass while floating above windows, moving, or changing Spaces. If OS Drop can’t match the image to a display, that display uses Glass.
- **Idle power use** stays low because the well stops animating when it settles. With Reduce Motion enabled, it draws on demand without animations.
- **Laravel OS OAuth 2.1 + PKCE Sign-In**: Enter your Laravel OS URL and click **Sign in with Laravel OS** — uses RFC 7591 Dynamic Client Registration + RFC 8252 loopback callback (`127.0.0.1`), confirms Inbox access through `/api/me`, stores the revocable Bearer token in the **macOS login keychain**, and streams dropped files directly into your **Inbox** (with custom HMAC-SHA256 webhook mode also available under *Use custom webhook*).
- **Appearance** lets you position each well independently, choose when it floats (**Always**, **When dragging**, or **Never**), show a menu bar icon, and launch at login.
- **Signed Auto-Updater**: Checks `latest.json` on GitHub Releases, verifies SHA-256 checksum, macOS code signature (`codesign --verify --deep --strict`), bundle identifier (`com.aarondfrancis.osdrop`), version, and Apple Developer Team ID before atomically swapping the `.app` bundle. OS Drop waits for the new app to launch and restores the previous copy if startup fails. Use the DMG for manual updates from an ad-hoc build.

## Retrying a drop

Open **Drops** after a failed transfer or restart. Check whether the receiver already got an interrupted upload before clicking **Retry**. OS Drop never resends interrupted work automatically. A retry uses the original route and requires the original destination and account. To send somewhere else, drop the item again.

Some older Inbox drops saved the server endpoint without the account. If the endpoint still matches, **Retry** asks you to confirm the signed-in account before sending. Check the email, workspace, and server, then choose **Send to Inbox**. OS Drop remembers that account for future retries of that file.

Keep the original file or folder in place until the upload finishes. OS Drop makes a temporary copy or ZIP when it prepares the transfer. Image-only drops are saved in `~/Library/Application Support/com.aarondfrancis.osdrop/Pending Images/` until delivery or **Clear History**. The history retains the last 40 deliveries and all unresolved drops. Clearing history keeps active uploads and removes saved copies of failed images.

The app uses the Mac's login keychain for both the token and the optional webhook signing key. Existing items keep their access controls. If the saved key is unreadable, webhook uploads pause until the key is available again.

## Building from Source

Requires macOS 14+, Xcode / Swift 5.10+, and Node.js 22+ for builds and verification.

```sh
# Run the full verification suite (Swift tests, script tests, installer tests, release build)
bash scripts/verify.sh

# Build signed OS Drop.app (native arch)
bash scripts/build-app.sh

# Build universal (arm64 + x86_64) signed OS Drop.app and styled DMG
bash scripts/build-app.sh --universal
bash scripts/package-dmg.sh

# Build and atomically install to /Applications/OS Drop.app (and launch)
LAUNCH=1 sh scripts/install-app.sh
```

## Releases & Signing

Releases run through `.github/workflows/release.yml` (`workflow_dispatch` on `main` with a `vX.Y.Z` tag):

1. Preflights Apple notarization credentials (`xcrun notarytool history`).
2. Verifies a passing CI run on the release commit, creates an immutable annotated tag, and opens a draft GitHub Release.
3. Builds a universal (`arm64` + `x86_64`) Hardened Runtime `.app`, signs with Developer ID + timestamp, notarizes and staples `OS Drop.app`, builds + signs + notarizes + staples `OSDrop_<version>_universal.dmg`, archives `OSDrop_<version>_universal.app.tar.gz`, and publishes `latest.json`.
4. Checks the DMG layout, then extracts the update archive using the in-app installer. Verifies the manifest, digest, signatures, versions, architectures and notarization.
5. Downloads the draft assets again and checks the bytes and release notes before publishing. Only a newer stable version becomes `latest`.

Required GitHub Actions repository secrets (same set as [Fleet](https://github.com/aarondfrancis/fleet)):

| Secret | Description |
| --- | --- |
| `APPLE_CERTIFICATE` | Base64-encoded Developer ID Application `.p12` certificate |
| `APPLE_CERTIFICATE_PASSWORD` | Password for the `.p12` certificate |
| `APPLE_SIGNING_IDENTITY` | Exact signing identity string (e.g. `Developer ID Application: Name (TEAMID)`) |
| `APPLE_ID` | Apple ID email for `notarytool` |
| `APPLE_PASSWORD` | App-specific password for `notarytool` |
| `APPLE_TEAM_ID` | 10-character Apple Developer Team ID |

## Environment Variables

| Variable | Effect |
| --- | --- |
| `OS_DROP_UPDATE_URL` | Override the GitHub Releases `latest.json` manifest URL (allows `http://127.0.0.1` / `http://localhost` for testing). |
| `BUILD_DIR` | Set the output directory for builds, packaging and installation. Relative paths start at the repository root. |
| `REQUIRE_STYLED_DMG` | Set to `1` to fail packaging if Finder cannot apply the layout or the saved positions and artwork do not match. Releases always enable this. |
| `SIGN_IDENTITY` | Override code signing identity for local `build-app.sh` / `package-dmg.sh` runs (set `-` for ad-hoc). |

## Local Webhook Test Receiver

OS Drop uses Laravel OS's custom webhook format. It signs the UTF-8 prefix `{Webhook-Id}.{Webhook-Timestamp}.` followed by the raw body bytes, using the literal UTF-8 signing key. The `Webhook-Signature` header contains `v1,` followed by the lowercase hexadecimal HMAC-SHA256 digest.

Run the local receiver to verify signed Finder drops before connecting to Laravel OS.

```sh
DROP_SECRET=dev-secret node scripts/test-receiver.mjs
```

Then open **OS Drop → Destination → Use a Custom Webhook…**, enter `http://127.0.0.1:8787/drops` and `dev-secret`, click **Test Handshake**, and drop any file onto OS Drop.
