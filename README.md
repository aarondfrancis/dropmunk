# Dropmunk

[Dropmunk](https://dropmunk.com) is a free, open-source Mac app by [Aaron Francis](https://aaronfrancis.com). It puts a little glass chipmunk on each of your displays. Drop a file on him and he'll send it to Laravel OS, a webhook or an S3 bucket.

He'll eat it, too. Four bites!

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="store/choose-dark.png">
    <source media="(prefers-reduced-motion: reduce)" srcset="store/choose-light.png">
    <img src="store/dropmunk.gif" width="480" alt="The chipmunk watches a PDF approach. Option-dropping it opens a picker. Receipts gets the file and Inbox stays checked as the default.">
  </picture>
</p>

## Send your first file

[Download Dropmunk for Mac](../../releases/latest). Open the universal DMG, drag **Dropmunk** into **Applications** and open it. You'll need macOS 14 or later on an Apple silicon or Intel Mac.

On the [welcome screen](store/welcome.png), pick where your files should go.

- **Connect a Server** to use Laravel OS or another server that supports [OAuth drop destinations](docs/oauth-destinations.md). Enter your server URL, click **Sign In…** and approve the destinations in your browser.
- **Add a Webhook** to send files straight to a URL. Give it a name, paste the URL and add a signing key if your server expects one. Click **Save**. You can [try this locally](#local-webhook-test-receiver) without a Laravel OS account.
- **Add S3 Storage** to [upload to a bucket and copy a link](#drop-a-file-and-paste-a-link).

Now drag a file, folder or image toward the chipmunk. He'll pop up above your windows and show you where the file will go. Drop it on him. The orange ring tracks the upload, and his cheeks fill up as it goes.

Right-click the chipmunk and open **Drops** to see what went where. Click any row to see the filename, size, destination, drop time and status.

## Send this one somewhere else

Say you send just about everything to **Inbox**. Every once in a while you have a PDF you want to send straight to **Receipts**.

Hold **⌥ Option** as you drop the PDF. Click **Receipts** in the list under the chipmunk. That's it! The next file still goes to **Inbox**.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="store/destination-dark.png">
    <img src="store/destination-light.png" width="365" alt="Inbox is the default. Receipts is on the same HomeOS account. Photo archive and Project files use webhooks.">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="store/drops-dark.png">
    <img src="store/drops-light.png" width="365" alt="Drops shows Coffee shop.pdf delivered to Receipts and Interview.mov uploading to Project files.">
  </picture>
</p>

To change the default, right-click the chipmunk, open **Destinations** and click a destination. That choice applies to every display. Use **Add** to connect more destinations.

Laravel OS can offer Inbox and destinations from enabled plugins. If you signed in before you added a plugin, choose **Sign In Again…** from the server menu to approve the new destination. The refresh button reloads the destinations you've already approved. If your default disappears, Dropmunk asks where to send the next file.

[Try the HomeOS demo](docs/oauth-destinations.md#try-it-locally) to play with Inbox and Receipts on your Mac.

## Drop a file and paste a link

Say you want to send someone a screenshot. Open **Destinations → Add → Add S3 Storage** and name it **Share for 24h**. Pick Amazon S3, Cloudflare R2, DigitalOcean Spaces, Backblaze B2, MinIO or another S3-compatible provider. Enter your bucket, access key ID and secret access key. For R2, paste the whole S3 API URL into **Endpoint**. If it ends in your bucket name, Dropmunk fills in **Bucket** for you. For other providers that ask for an endpoint, use the service URL without the bucket name.

Use a private bucket, choose **Copy temporary link** and leave the expiration at **24 hours**. Save it. Option-drop a screenshot, pick **Share for 24h** and wait for **Link copied**. Now paste it into a message. Drop three screenshots together and you'll get three links, one per line.

Anyone with a [temporary link](https://docs.aws.amazon.com/AmazonS3/latest/userguide/using-presigned-url.html) can download the file until the link expires or the credentials stop working. The file stays in your bucket. Need another link? Open **Drops**, click the file and pick how long the link should last. You can also copy its `s3://` path there.

To use the same keys for another destination, choose **Duplicate…** from the destination menu. Each copy keeps its own settings in Keychain. Pick **Upload only** to leave your clipboard alone, **Copy object path** for an S3 path, or **Copy public link** for files you already serve publicly. For public links, enter the bucket's public root URL, such as `https://files.example.com`. Dropmunk appends the folder and filename. It never changes your bucket permissions. Expiring a temporary link won't make a public file private.

Give the key permission to write objects and, for temporary links, read them. **Test** checks bucket access, which can require extra permissions even when uploads work. Dropmunk uses a single upload per file or zipped folder, up to 5 GiB or your provider's lower limit. Randomized filenames help avoid collisions. If you keep original names, make sure they're unique.

## Make yourself at home

Drag the chipmunk anywhere on your desktop. Each display remembers its own position. Right-click and open **Appearance** to pick a corner, adjust the inset or shrink the chipmunk down to 48 points. Slide **Depth** all the way to zero for the faintest outline.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="store/appearance-dark.png">
    <img src="store/appearance-light.png" width="460" alt="Appearance shows a preview of the top right corner, Glass and Wallpaper, Float when dragging, and the size, corner inset and depth sliders.">
  </picture>
</p>

By default the chipmunk rests on the desktop and floats above your windows when you drag a file. He stays there until the upload finishes and its message goes away. Turn off **Float when dragging** to keep him on the desktop. He always comes forward while Settings is open. You can also turn on **Launch at Login** and **Show Menu Bar Icon** here. Want to hear him eat? Turn on **Chewing Sounds**.

**Glass** lets you see windows moving behind the chipmunk. **Wallpaper** bends a still image from your wallpaper file. Dropmunk switches back to Glass while floating above windows, moving or changing Spaces, and on displays where it can't find the wallpaper.

Dropmunk takes no screenshots and needs no Screen Recording permission. The chipmunk stops animating when he settles. With Reduce Motion enabled, he draws on demand and skips the chewing, sound included.

## Updates

Dropmunk checks for updates automatically. You can also check manually from **Updates**. Before replacing the app, Dropmunk verifies the download checksum, code signature, notarization, bundle ID, version and Apple Developer Team ID. If startup fails, it restores the previous version.

## Retrying a drop

Open **Drops** after a failed transfer or restart. Check whether the receiver already got an interrupted upload before clicking **Retry**. Dropmunk never resends interrupted work automatically. A retry uses the original destination, account, endpoint and route, even after you change the default. To send somewhere else, drop the item again.

Some older Inbox drops saved the server endpoint without the account. If the endpoint still matches, **Retry** asks you to confirm the signed-in account before sending. Check the email, workspace, and server, then choose **Send to Inbox**. Dropmunk remembers that account for future retries of that file.

Keep the original file in place. If you change it while it’s queued, drop it again to send the new version. Dropmunk zips folders when their turn comes and keeps the ZIP for retries. To include later changes, drop the folder again.

**Drops** keeps the last 40 deliveries and all unresolved drops. Dropmunk stores image-only drops and prepared ZIPs in Application Support until delivery. **Clear History** removes saved copies for failed drops and leaves active uploads and original files alone.

Sign-in uses your browser, PKCE and a local callback. Each account has its own bearer token. Dropmunk stores account tokens, webhook URLs and signing keys in your Mac's login Keychain. If it can't read a credential, it disables that connection. Other destinations keep working.

If Dropmunk can't read the saved destination list, open **Destinations** and choose **Back Up and Reset…**. Dropmunk saves a copy of the damaged settings and shows it in Finder. Set up your destinations again. Your drop history and Keychain items stay on your Mac.

## Building from Source

Requires macOS 14+, Xcode / Swift 5.10+, and Node.js 22+ for builds and verification.

```sh
# Run the full verification suite (Swift tests, script tests, installer tests, release build)
bash scripts/verify.sh

# Build signed Dropmunk.app (native arch)
bash scripts/build-app.sh

# Build universal (arm64 + x86_64) signed Dropmunk.app and styled DMG
bash scripts/build-app.sh --universal
bash scripts/package-dmg.sh

# Build, install in /Applications and launch
LAUNCH=1 sh scripts/install-app.sh
```

### Refresh the artwork

Run `bash scripts/generate-gallery.sh` on a Mac with Metal and FFmpeg to rebuild the screenshots in `store/` and the animated demo above. The script renders the app’s views and shader with sample data. It leaves your accounts and drop history alone.

The welcome screen and app icon use a still from the same Metal shader that draws the chipmunk on your desktop. Builds use the PNG in the repo. After changing the face in `MercuryWell.metal`, run these commands on a Mac with Metal to update the portrait and marketplace icon.

```sh
DROPMUNK_ARTWORK_DIR="$(dirname "$PWD"/Sources/*/Resources/Dropmunk.png)" swift test --filter BrandTests.testMascotPortrait
swift scripts/generate-icon.swift .build/Dropmunk.iconset
cp .build/Dropmunk.iconset/icon_512x512.png assets/icon.png
```

## Releases & Signing

Use `workflow_dispatch` in `.github/workflows/release.yml` on `main` with a `vX.Y.Z` tag. The workflow runs these checks and builds.

1. Preflights Apple notarization credentials (`xcrun notarytool history`).
2. Verifies a passing CI run on the release commit, creates an immutable annotated tag, and opens a draft GitHub Release.
3. Builds, signs, notarizes and staples a universal `Dropmunk.app` and `Dropmunk_<version>_universal.dmg`. The workflow publishes the update archive’s URL and checksum in `latest.json`.
4. Checks the DMG layout, then extracts the update archive using the in-app installer. Verifies the manifest, digest, signatures, versions, architectures and notarization.
5. Downloads the draft assets again and checks the bytes and release notes before publishing. Only a newer stable version becomes `latest`.

Configure these GitHub Actions repository secrets.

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
| `BUILD_DIR` | Set the output directory for builds, packaging and installation. Relative paths start at the repository root. |
| `REQUIRE_STYLED_DMG` | Set to `1` to fail packaging if Finder cannot apply the layout or the saved positions and artwork do not match. Releases always enable this. |
| `SIGN_IDENTITY` | Override code signing identity for local `build-app.sh` / `package-dmg.sh` runs (set `-` for ad-hoc). |

To test updates locally, look up the environment variable name in `AppUpdater.swift` under `updateURLEnvKey`. Set that variable to the URL of your `latest.json` file. You can use HTTP on `127.0.0.1` or `localhost`.

## Local Webhook Test Receiver

Dropmunk sends the file as the raw POST body. Each drop has a unique `Webhook-Id`. Retries keep that ID and get a fresh signature timestamp. After verifying the request, use the ID to avoid processing a file twice if your first response got lost. If you set a signing key, Dropmunk signs the UTF-8 prefix `{Webhook-Id}.{Webhook-Timestamp}.` followed by the raw body bytes, using the literal UTF-8 signing key. The `Webhook-Signature` header contains `v1,` followed by the lowercase hexadecimal HMAC-SHA256 digest.

Run the local receiver to verify signed Finder drops.

```sh
DROP_SECRET=dev-secret node scripts/test-receiver.mjs
```

Open **Destinations → Add a Webhook**. Name it **Local files**, enter `http://127.0.0.1:8787/drops` and `dev-secret`, and click **Save**. Click **Test** beside the webhook. Hold **Option** when you drop a file and pick **Local files**. Look for your file in the folder the receiver printed at startup.

## License

Dropmunk is open-source software licensed under the [MIT license](LICENSE).
