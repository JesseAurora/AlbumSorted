# Photo Cleaner

1. Push this folder to a GitHub repo (branch `main`), keeping `.github/` at the root.
2. Open the **Actions** tab -> **Build iOS app** -> wait for it to finish (or **Run workflow**).
3. Download the artifact **PhotoCleaner-unsigned-ipa** (a zip containing `PhotoCleaner-unsigned.ipa`).
4. Install: re-sign the IPA with AltStore / SideStore / Sideloadly using your Apple ID.

Change the bundle id in `project.yml` (`PRODUCT_BUNDLE_IDENTIFIER`) to your own.
App icon: `PhotoCleaner/Assets.xcassets/AppIcon.appiconset/icon-1024.png`.
