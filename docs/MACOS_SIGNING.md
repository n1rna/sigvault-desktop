# macOS signing and notarization

Release builds are signed with SigVault's Apple **Developer ID Application** certificate and
notarized by Apple, so macOS opens them without the "unidentified developer" warning. Local builds
stay ad-hoc signed (`signing-identity = "-"`), which only runs cleanly on the Mac that built them.

`release.yaml` does this on both macOS runners through `scripts/macos-signing.sh`:

1. `setup` loads the credentials into a temporary keychain and sets the signing identity. A release
   stops here if any are missing; a dry run without them packages an ad-hoc signed app.
2. cargo-packager signs the app with the hardened runtime, has Apple notarize it, staples the
   ticket, then builds and signs the DMG.
3. `finish` notarizes and staples the DMG, then checks the DMG, the app and the update archive the
   way Gatekeeper does. Any failure fails the release.

## One-time setup

You need a paid [Apple Developer Program](https://developer.apple.com/programs/enroll/) membership.
The name on it is the name macOS shows users. Only the Account Holder can create the certificate.

1. **Certificate.** In Xcode: Settings → Accounts → your team → Manage Certificates → + →
   Developer ID Application. Then right-click it → Export Certificate, and save a `.p12` with a
   password. Keep a backup: Apple limits how many you can have.
2. **Notarization key.** In [App Store Connect](https://appstoreconnect.apple.com/access/integrations/api):
   Users and Access → Integrations → Team Keys → + with the Developer role. Download
   `AuthKey_<key id>.p8` (possible only once) and note the Issuer ID above the table.
3. **Store both** in the secrets sheet. This checks the certificate and prompts for its password and
   the Issuer ID, so neither ends up in your shell history:

   ```sh
   scripts/macos-signing.sh sheet ../sigvault-secrets/projects/desktop/development.env \
     ~/Downloads/DeveloperID.p12 ~/Downloads/AuthKey_XXXXXXXXXX.p8
   ```

   Commit and push sigvault-secrets, then delete the two downloads once they are backed up.
4. **Try it** with a dry run of the Release workflow, which signs and notarizes without publishing.

The certificate lasts five years. Apps signed before it expires keep working.

## Checking a download

```sh
spctl --assess --type execute --verbose=2 /Applications/SigVault.app
```

It should say `accepted` and `source=Notarized Developer ID`.
