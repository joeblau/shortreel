# Publishing ShortReel

## Release from your Mac

Use a clean checkout of the current `main` commit, Xcode with a signed-in Apple Developer account, the Developer ID Application certificate and private key in Keychain, and GitHub CLI with access to `joeblau/shortreel`. The default flow keeps signing credentials on your Mac. For multiple teams, set `APPLE_TEAM_ID` to the ten-character signing team identifier.

Run the following from the repository root with a new, unused release version.

```sh
apple/scripts/release.sh 1.0.1
```

The script runs the release tests, archives the arm64 macOS app, signs with Hardened Runtime, submits to Apple's notary service, packages the stapled app, checks Gatekeeper, and prepares a draft with the ZIP and SHA-256 checksum. It pushes the matching release tag. The **Publish ShortReel** GitHub Actions workflow verifies the signed archive and publishes the draft.

To use an existing `notarytool` Keychain profile instead of the Xcode account, set `NOTARY_PROFILE` to its name. To create one interactively, run `xcrun notarytool store-credentials shortreel` and enter credentials at the prompts. Keep signing keys and passwords out of the repository and shell history.

### Staged testing

Use the same version for each stage. Output is under `apple/build/release/<version>` unless you set `SHORTREEL_OUTPUT`. Before submitting, open a copy of the archived application with the development build closed. Verify USB previews, Bluetooth Home, gestures and text in an empty search field on each platform. Check for an unintended change on the other phone.

```sh
apple/scripts/release.sh 1.0.1 build
apple/scripts/release.sh 1.0.1 notarize
apple/scripts/release.sh 1.0.1 package
apple/scripts/release.sh 1.0.1 publish
```

If Xcode reports that Apple is still processing a submission after the wait expires, run `apple/scripts/release.sh 1.0.1 collect` to resume the wait. If publishing fails after the draft and tag exist, inspect the failed workflow and rerun it for the existing tag. Never replace the ZIP of a published version. Issue a new patch release instead.

## Hosted signing option

For unattended tag builds on GitHub-hosted macOS runners, configure Actions secrets `MACOS_CERTIFICATE_BASE64` (password-protected Developer ID Application PKCS#12), `MACOS_CERTIFICATE_PASSWORD`, `APPLE_ID`, and `APPLE_APP_SPECIFIC_PASSWORD`. Restrict who can push release tags and modify workflows before provisioning these secrets. With these configured, pushing a new `vMAJOR.MINOR.PATCH` tag from main without a draft runs the build and notarization on the runner. The workflow deletes its temporary signing keychain on exit.

## Homebrew

The tap's **Update ShortReel cask** workflow checks the latest public release every three hours. It verifies the checksum, signature, signing team, app identifier, version, architecture, deployment target and stapled ticket before committing the cask. To request an immediate check, run

```sh
gh workflow run shortreel.yml --repo joeblau/homebrew-hb
```

Verify installation on a Mac without an existing ShortReel installation using `brew install --cask joeblau/hb/shortreel`. Android Platform Tools are optional for iPhone-only setups.
