# App Store listing: Clack 1.0

Drafts for App Store Connect, one field per file so each can be pasted as is. The
`.txt` files hold exactly the text to paste (the short fields have no trailing newline; counts below exclude it).
CHECKLIST.md is the order to do things in.

| Field | File | Limit | Length |
|---|---|---|---|
| Name | name.txt | 30 | 26 |
| Subtitle | subtitle.txt | 30 | 27 |
| Promotional text | promotional-text.txt | 170 | 168 |
| Description | description.txt | 4000 | 2765 |
| Keywords | keywords.txt | 100 | 100 |
| What's New (1.0, see CHECKLIST) | whats-new.txt | 4000 | 177 |
| Support / marketing / privacy URLs | urls.md | | TODO |
| Category | category.md | | |
| Age rating | age-rating.md | | |
| App Privacy | app-privacy.md | | |
| Review notes | review-notes.txt | 4000 | 2570 |
| Export compliance | export-compliance.md | | |
| Screenshots | screenshots.md, screenshots/ | | |

Counts are Unicode characters, measured with Python's `len()` on the file contents.

## RSA keys and keyboard-interactive (2FA) sign-in

Landed. description.txt has the sentence in its KEYS paragraph. keywords.txt is at 100
characters; add `2fa,rsa` only by dropping a lower-value word.

