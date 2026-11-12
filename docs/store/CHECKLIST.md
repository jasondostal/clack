# Submission checklist: Clack 1.0 (1)

In order. DONE-IN-REPO: prepared here, nothing to do but check. TODO-OWNER: a hand step
in Xcode or App Store Connect. DECISION-NEEDED: the owner's call; a recommendation is
given.

## Before archiving

1. DONE-IN-REPO: version 1.0, build 1 (project.yml MARKETING_VERSION / CURRENT_PROJECT_VERSION).
2. DONE-IN-REPO: privacy manifest (Clack/Resources/PrivacyInfo.xcprivacy), purpose
   strings for local network, Face ID (App Lock and "Ask each time" Secure Enclave keys)
   and Add to Photos (notifications need no purpose string: the permission is asked only
   when the user turns on Settings > Bell > Notify on bell), app icon (1024 marketing icon, no
   alpha), launch screen (LaunchBackground colour), Settings > Acknowledgements with every
   licence text, NOTICE.
3. DONE-IN-REPO: Release builds clean for the simulator and for generic iOS (unsigned);
   debug launch flags, sample data, the Secure Enclave stand-in and CLACK_DEBUG_KEY are
   compiled out of Release (#if DEBUG; checked in the binary's strings).
4. DONE-IN-REPO: the host key card's "Cancel" button no longer lays out as an empty
   sliver beside "Trust and connect" (checked in the simulator; the card is shot 8 of
   the screenshot set).
5. DONE-IN-REPO: RSA keys and keyboard-interactive sign-in are merged; the description,
   export-compliance.md, NOTICE and Acknowledgements reflect them (the app now bundles
   BoringSSL for RSA).
6. DECISION-NEEDED: `ITSAppUsesNonExemptEncryption` is `true` in project.yml (with a
   comment recording that the owner files the documentation). Options: keep `true`
   (App Store Connect asks the encryption questions per build and may require
   documentation before release), or set `false` only if the owner concludes the
   encryption is exempt. Recommendation: keep `true` and answer from
   docs/store/export-compliance.md; add `ITSEncryptionExportComplianceCode` later if Apple
   issues one.
6a. DONE-IN-REPO: the app registers the `ssh` URL scheme (CFBundleURLTypes in project.yml): an `ssh://user@host:port` link opens Quick connect filled in and never connects by itself; no review note needed.
7. DECISION-NEEDED: alternate icon AppIcon-Esc is compiled in (ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES)
   but nothing in the app lets the user pick it. Harmless for review. Recommendation:
   leave it for a later "App icon" setting, or remove the build setting to save ~0.3 MB.

## Xcode

8. TODO-OWNER: `xcodegen generate`, open Clack.xcodeproj, scheme Clack, destination Any iOS
   Device, Product > Archive (Release). Automatic signing, team from project.yml; the App
   ID needs iCloud (key-value storage) enabled, which automatic signing does on first
   archive.
9. TODO-OWNER: Organizer > Validate App, then Distribute App > App Store Connect > Upload.

## App Store Connect: app record

10. TODO-OWNER: New App: platform iOS, name `Clack: SSH & Mosh Terminal` (name.txt),
    primary language English (U.S.), bundle ID `dev.ducktyping.clack`, SKU of your choice
    (e.g. `clack-ios`), full access.
11. TODO-OWNER: App Information: subtitle `Sessions that survive sleep` (subtitle.txt);
    category Developer Tools, secondary Utilities (category.md); age rating answers from
    age-rating.md (all None/No, expected lowest rating); copyright line (urls.md).
12. TODO-OWNER: App Privacy: privacy policy URL (urls.md has suggested text; needs a
    hosted page), then data collection: **Data Not Collected** (app-privacy.md).
13. DECISION-NEEDED: price. Recommendation: a one-time paid price, no in-app purchase
    (there is none in the code, and adding one later needs an IAP setup).
14. TODO-OWNER: Pricing and Availability: deselect **France** (owner's decision,
    export-compliance.md). DECISION-NEEDED on the same page: "iPhone and iPad Apps on
    Apple Silicon Macs" and visionOS availability. The app is iPhone-only
    (TARGETED_DEVICE_FAMILY 1, portrait + landscape left/right, UIRequiresFullScreen);
    it will also run on iPad in compatibility mode, which cannot be turned off for an
    iPhone app. Recommendation: untick Mac and Vision Pro for 1.0 (untested there; the
    keycap row assumes a touch keyboard).

## App Store Connect: version 1.0

15. DONE-IN-REPO: screenshots, 6.9-inch iPhone, 10 shots (regenerated for the final feature set): docs/store/screenshots/iphone-6.9/
    (order and notes in screenshots.md). TODO-OWNER: upload; confirm the current required
    sizes on the page (no iPad set needed for an iPhone-only app).
16. DONE-IN-REPO: promotional text (promotional-text.txt, 168/170), description
    (description.txt, 2765/4000), keywords (keywords.txt, 100/100).
17. TODO-OWNER: support URL and marketing URL (urls.md, both TODO).
18. Note: What's New is not shown for a first version; whats-new.txt is for when the
    field appears (it may not for 1.0).
19. TODO-OWNER: select the uploaded build; answer the export compliance questions from
    export-compliance.md.
20. TODO-OWNER: App Review Information: contact details (ASC only, not in the repo); sign-in
    required: No; notes from review-notes.txt, filling or deleting its TODO test-server
    paragraph. Recommendation: no test server needed, the demo covers the UI, but one
    makes a rejection under guideline 2.1 less likely.
21. TODO-OWNER: version release: manual or automatic; then Add for Review / Submit.
