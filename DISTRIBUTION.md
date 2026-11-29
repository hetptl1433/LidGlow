# Distribute LidGlow on macOS

LidGlow is a native Swift app. A DMG distributes the compiled `LidGlow.app`; it is not a substitute for building on macOS.

## Development/test DMG (ad-hoc signed)

On a Mac with Xcode Command Line Tools, Swift 5.9+ and a compatible macOS SDK:

```sh
git clone https://github.com/hetptl1433/LidGlow.git
cd LidGlow
./scripts/build.sh "$PWD/dist"
zsh scripts/package-dmg.sh "$PWD/dist/LidGlow.app"
```

Alternatively, GitHub Actions **Build LidGlow DMG** creates a downloadable artifact named `LidGlow-DMG`. Extract the ZIP artifact to get the DMG. It contains the native app and a shortcut to `/Applications` for drag-to-install. The image is checked with `hdiutil verify` and a SHA-256 checksum is printed.

**This development DMG is not Apple notarized.** Do not claim it is verified for public distribution.

## Notarized DMG on your own Mac

The quickest way to get a DMG that opens without Gatekeeper warnings on any Mac. Your credentials stay in your own keychain.

### One-time setup

1. **Developer ID certificate.** In Xcode, open **Settings → Accounts**, select your team, click **Manage Certificates…**, then **+ → Developer ID Application**. Only the team's Account Holder can create one; on an individual membership, that's you. Check it with:

   ```sh
   security find-identity -v -p codesigning   # should list "Developer ID Application: <Name> (<TEAM_ID>)"
   ```

2. **Notary credentials.** Create an app-specific password at [account.apple.com](https://account.apple.com) → **Sign-In and Security → App-Specific Passwords**. Then save it in your keychain under the profile name the script uses (it prompts for the password, so the password never appears in your shell history):

   ```sh
   xcrun notarytool store-credentials lidglow-notary --apple-id "<your Apple ID email>" --team-id "<TEAM_ID>"
   ```

   Your Team ID is the 10 characters in parentheses in the certificate name, also shown under **Membership details** at developer.apple.com.

### Each release

```sh
zsh scripts/release.sh            # writes dist/LidGlow-<version>-macOS-arm64.dmg
```

It checks both credentials before building, then:

- builds the app
- signs the app and the `LidGlowSignal` helper with Developer ID, hardened runtime and a secure timestamp
- notarizes and staples the app itself, so a copy dragged out of the DMG opens even offline
- packages the DMG and signs it
- submits the DMG to Apple and waits for the result (each submission usually takes a few minutes; the script gives up after 30)
- staples the ticket and confirms that Gatekeeper accepts it as `Notarized Developer ID`

If Apple rejects the DMG, the script prints Apple's log for that submission. Set `LIDGLOW_SIGN_IDENTITY` if you have more than one Developer ID certificate, or `LIDGLOW_NOTARY_PROFILE` to use a different profile name. Bump `CFBundleShortVersionString`/`CFBundleVersion` in `scripts/build.sh` before shipping a new version, then follow [Shipping an update](#shipping-an-update) to publish it to existing installs.

## Shipping an update

Installed copies of LidGlow check `https://folio-pearl-delta.vercel.app/updates/lidglow.json` (Info.plist key `LGUpdateFeedURL`) and install a newer build only if it is signed with your **update signing key**. This is separate from the Apple Developer ID certificate: Apple's signature gets the app past Gatekeeper, the update key proves a download came from you.

### One-time: create and back up the update key

```sh
swift scripts/make-update-key.swift
```

This writes the private key (base64, raw 32 bytes) to `~/Library/Application Support/LidGlow-Release/update-signing-key` (mode 0600, in a 0700 folder), refuses to overwrite an existing key, and prints **only the public key**. The public key lives in `scripts/build.sh` as `LGUpdatePublicKey`; it is already set for the current key.

**Back up the private key now**, to a password manager or an encrypted drive, and never commit, paste or email it. **If it is lost, existing installs can never accept another update**: you would have to ship a new key in a new build that people download and install by hand. Anyone holding the key can push code to every install.

### Each release

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `scripts/build.sh`. The build number must increase every release; installs only update to a higher build.
2. Build the final DMG: `zsh scripts/release.sh` (notarized, stapled), or `scripts/build.sh` plus `scripts/package-dmg.sh` for an ad-hoc development build. The updater runs `codesign --verify --deep --strict` on the app inside, so it must be validly signed either way.
3. Sign the final DMG. The signature covers its exact bytes, so do this last and never modify the DMG afterwards (stapling or re-signing changes it):

   ```sh
   swift scripts/sign-update.swift dist/LidGlow-0.2.0-macOS-arm64.dmg 0.2.0 6 \
     https://folio-pearl-delta.vercel.app/downloads/LidGlow-0.2.0-macOS-arm64.dmg \
     "First note shown in the update banner" "Second note"
   ```

   This writes `lidglow.json` (version, build, minimumSystemVersion, url, length, sha256, signature, notes, published) next to the DMG. The URL must be HTTPS, and the DMG at most 200 MB.
4. Copy both files into the Folio site checkout:

   ```sh
   zsh scripts/publish-update.sh dist/LidGlow-0.2.0-macOS-arm64.dmg /path/to/Folio
   ```

   It checks the manifest matches the DMG, copies the DMG to `public/downloads/` and the manifest to `public/updates/lidglow.json`, and prints the git commands to commit and push. It never runs git itself. Review them, push, and wait for the deploy.
5. Verify: `curl -s https://folio-pearl-delta.vercel.app/updates/lidglow.json` must return the JSON (not the site's HTML page; the app treats HTML as "couldn't check"). Then run **Check for Updates…** from an older install.

For local testing set `LIDGLOW_UPDATE_FEED` (an `https` URL, or `http://localhost…`, which then also allows a loopback `http` DMG URL) when launching the app. Never point it at anything else, and never use it for real installs.

How an install works: LidGlow downloads the DMG, checks length, SHA-256 and signature, attaches it read-only, checks that it holds exactly one `LidGlow.app` with identifier `local.lidglow.mac` and the manifest's build, verifies its code signature, and copies it with `ditto` to `.LidGlow-update-<id>.app` beside the running app. A small script (`Resources/lidglow-install-update.sh`) then waits for LidGlow to quit through **Quit LidGlow** (which hands the logo back to macOS), moves the old app to `~/Library/Application Support/LidGlow/updates/previous.app`, renames the new one into place and reopens it, restoring the old app on any failure. The next launch deletes `previous.app` and leftover staging files.

## Apple-verified distribution in GitHub Actions: Developer ID and notarization

Apple's notarization service requires a **Developer ID Application** certificate, hardened runtime, secure timestamp, and an accepted notarization submission. The release workflow signs the app and bundled native signal helper, creates the DMG, submits it to Apple with `notarytool`, staples the ticket, validates it, and uploads `LidGlow-Notarized-DMG`. It runs **manually on main only**; PR builds do not receive signing secrets.

### One-time Apple account setup

1. In the [Apple Developer account](https://developer.apple.com/account/resources/certificates/list), the team's **Account Holder** must create a **Developer ID Application** certificate (not Apple Development, Apple Distribution, or Developer ID Installer). This is for direct distribution outside the Mac App Store.
2. In **Keychain Access → My Certificates**, make sure the Developer ID certificate is paired with its private key. Export that identity to a password-protected `.p12` file. Do not commit or upload the P12 or password to the repository or to chat.
3. In [App Store Connect](https://appstoreconnect.apple.com/access/integrations/api), create a **team App Store Connect API key** with adequate permissions to use the notary service. Save the downloaded `.p8` file securely (Apple normally offers it only once). Note its **Key ID** and **Issuer ID**.
4. In the GitHub repository's **Settings → Secrets and variables → Actions**, create these **repository secrets**:

| Name | Value |
| --- | --- |
| `APPSTORE_CERTIFICATES_FILE_BASE64` | Base64 of the exported Developer ID Application `.p12` |
| `APPSTORE_CERTIFICATES_PASSWORD` | Password used to export the P12 |
| `APPSTORE_API_PRIVATE_KEY` | Entire text of the App Store Connect team `.p8` key, including BEGIN/END lines |
| `APPSTORE_API_KEY_ID` | App Store Connect API key ID |
| `APPSTORE_ISSUER_ID` | App Store Connect API issuer ID |

On macOS, to copy the Base64 P12 text into your clipboard without printing it in Terminal:

```sh
base64 -i "/path/to/DeveloperID.p12" | pbcopy
```

Paste this into the GitHub secret; repeat for the other secret values via their source. **Never put these values into a workflow YAML file, a commit, a PR comment, or chat.** Only repository admins should be able to trigger trusted release builds.

### Create the notarized installer

1. Merge the DMG packaging PR into `main`. The manual workflow will then appear in **Actions**.
2. In **Actions → Notarized LidGlow release → Run workflow**, select `main` and run it. Release signing is deliberately not performed for pull requests.
3. After the run succeeds, download the `LidGlow-Notarized-DMG` artifact and extract its ZIP. The DMG is now Developer ID signed, accepted by Apple's notary service, and stapled.
4. Install and test on a **real supported Mac**. Notarization is a security scan, not proof that private CoreBrightness hardware interfaces still work.

If the workflow fails at Apple's notarization step, read the job log: the accepted or rejected result and any codesigning reason must be resolved before calling the release verified. A **Developer ID certificate/private key** and **App Store Connect API key** are prerequisites; an Apple Developer membership by itself does not automatically sign or notarize an ad-hoc build.

Apple references: [Notarizing macOS software](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution), [Developer ID certificates](https://developer.apple.com/help/account/certificates/create-developer-id-certificates).

