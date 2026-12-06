# Security

Manicule keeps your notes on your iPad, and in your own iCloud if you turn sync on. The assistant sends what you ask it about to the AI provider you connected, and nothing else. If you find a way for your notes to reach anyone else, a way past a notebook lock, or a way for an API key or sign-in to leak, please report it privately.

## Supported versions

Fixes go into `main` only. Build from the latest `main` first and check the problem is still there.

## How to report

Don't use a public issue. Use GitHub's private reporting:

1. Open the repository's [Security](https://github.com/Kombuchameister/NotetakingApp/security) tab.
2. Choose **Report a vulnerability**.
3. Say what you did and what happened, with your iPad model, iPadOS version, and the app's version and build.

You need a free GitHub account. Only you and the developer can read the report. Leave out notes you'd rather not share; a new notebook that shows the problem is just as good.

## What to report here

- A locked notebook that opens, or shows its pages, without Face ID, Touch ID or the passcode.
- A backup of a library with locked notebooks made without asking to unlock, or a backup file that does harm when restored.
- Notes, pictures of pages or audio sent to an AI provider you didn't connect or about something you didn't ask, or an API key or ChatGPT sign-in readable outside the device's keychain.
- Anything copied to iCloud before you allowed sync, writing history being synced, or notes going anywhere but the app's private container in your iCloud.
- A locked notebook's title, cover or pages in a widget or Spotlight, its name offered to Siri, a widget showing a title or cover while the iPad is locked, or an export that holds more than you chose.
- Privacy questions about your own notes, when asking in public would mean showing them.

Not security problems:

- A lock doesn't encrypt a notebook's files beyond what iPadOS does for every app, and backups and iCloud copies hold locked notebooks like any other. That's by design, and the [README](README.md#privacy) says so.
- Problems in iPadOS, iCloud or Face ID go to [Apple](https://security.apple.com), and problems in an AI provider's own service go to that provider.
- Crashes and bugs that don't expose your notes go in [GitHub Issues](https://github.com/Kombuchameister/NotetakingApp/issues).

## What happens next

Manicule is a personal project with one developer and no maintenance schedule, so there's no promised reply time. Reports are read, and you'll hear in the report how it's going, and before anything is made public.

Please keep the problem private until a fix is out. If you'd like credit in the advisory, say how you'd like to be named.
