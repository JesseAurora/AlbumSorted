# PhotoCleaner — GitHub Actions Package

This package contains:
- `Sources/PhotoCleaner.swift` — Updated SwiftUI app source with vertical grid scrolling fixed.
- `.github/workflows/build-ipa.yml` — GitHub Actions workflow that builds and packages an unsigned `.ipa` artifact on `macos-latest`.
- `project.yml` — Optional XcodeGen specification if your repository does not already commit `PhotoCleaner.xcodeproj`.

## How to use with GitHub Actions

1. Extract this `.zip` into your repository root (keep `Sources/PhotoCleaner.swift` and `.github/workflows/build-ipa.yml`).
2. Push to GitHub and open the **Actions** tab.
3. Run **Build PhotoCleaner IPA** and download the `PhotoCleaner-IPA` artifact once the job succeeds.
