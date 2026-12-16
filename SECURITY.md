# Security and privacy

Use a private report for vulnerabilities. If GitHub private vulnerability reporting is enabled, use the repository Security tab. Otherwise open an issue asking for a private channel without disclosing details.

Never attach keychains, signing credentials, microphone recordings, clipboard contents, transcripts, unredacted logs or your Application Support directory. For ordinary bug reports, include the app version, macOS version, model filename and steps using a synthetic draft.

Review the source before granting Accessibility. TinyASR monitors keyboard and mouse events to detect the Fn shortcut and interruptions, reads focused editor content where available, and simulates selection and paste. Avoid password fields and sensitive drafts. Clipboard history and cross-device clipboard features may retain dictated text. Quit the app to stop its global shortcut listener.

Optional transcript history is stored as plain text in `~/Library/Application Support/TinyASR Dictation/history.json` with owner-only file permissions. It is off by default. Expired entries are pruned on launch and periodically while running. Turning history off deletes the file. Local backups may retain older copies. Custom dictionary entries are stored in local preferences. The notch preview can be visible during screen sharing.


Chat is optional. Only pressing Send transmits the chat draft and current conversation to OpenAI. The last transcript can be copied into the draft explicitly from the menu. Audio stays local. OAuth tokens and the stable host identifier are stored in the macOS Keychain; chat messages are kept in memory. Signing out attempts remote revocation and clears local tokens. If revocation cannot be confirmed, disconnect the app in ChatGPT Settings. Do not share OAuth URLs or tokens in bug reports.
