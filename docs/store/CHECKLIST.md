# Submission checklist: Clack 1.0 (1)

In order. DONE-IN-REPO: prepared here, nothing to do but check. TODO-OWNER: a hand step
in Xcode or App Store Connect. DECISION-NEEDED: the owner's call; a recommendation is
given. DONE-IN-ASC: already entered in App Store Connect.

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

Items marked DONE-IN-ASC were entered through the App Store Connect API on 2026-11-11.

10. DONE-IN-ASC: the app record exists (name `Clack: SSH & Mosh Terminal`, bundle ID
    `dev.ducktyping.clack`, English (U.S.)).
11. DONE-IN-ASC: subtitle `Sessions that survive sleep`; category Developer Tools,
    secondary Utilities; age rating answers (all None/No); copyright `2026 Jason Dostal`;
    content rights: contains third-party content with the rights to use it (the bundled
    JetBrains Mono font, under the OFL).
12. TODO-OWNER: App Privacy. The privacy policy URL needs a hosted page first (urls.md
    has the text; the owner's other apps use `https://ducktyping.dev/<app>/privacy/`,
    and `https://ducktyping.dev/clack/privacy/` does not exist yet). Then data
    collection: **Data Not Collected** (app-privacy.md). The privacy answers have no
    API; they are entered in App Store Connect by hand.
13. DONE-IN-ASC (owner): price is free everywhere. There is no in-app purchase.
14. DONE-IN-ASC (owner): France is not available; the other 174 territories are.
    TODO-OWNER: the 27 EU territories show "trader status not provided" (the EU Digital
    Services Act declaration, in Business on the account). Until it is given, the app
    is not distributed in the EU. DECISION-NEEDED on the availability page: "iPhone
    and iPad Apps on Apple Silicon Macs" and visionOS. Recommendation: untick both for
    1.0 (untested there; the keycap row assumes a touch keyboard).

## App Store Connect: version 1.0

15. DONE-IN-ASC: ten 6.9-inch iPhone screenshots uploaded in order (screenshots.md),
    all processed. No iPad set is needed for an iPhone-only app.
16. DONE-IN-ASC: promotional text, description and keywords, from the files here.
17. TODO-OWNER: support URL and marketing URL: both need a page first
    (`https://ducktyping.dev/clack/` by the pattern of the other apps; it does not
    exist yet).
18. Note: What's New is not shown for a first version; whats-new.txt is for 1.0.1.
19. TODO-OWNER: after the build is uploaded, select it and answer the export
    compliance questions from export-compliance.md.
20. DONE-IN-ASC: App Review Information: contact details (the same as the owner's other
    apps), sign-in required: No, notes from review-notes.txt with no test server.
    Optional: add a throwaway test server to the notes; the demo covers the UI, but a
    server makes a rejection under guideline 2.1 less likely.
21. TODO-OWNER: version release: manual or automatic; then Add for Review / Submit.
