# Changelog

All notable changes to Manicule are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

Manicule began as a fork of [OwlLuna](https://github.com/owaisazmal/OwlLuna) after its 1.0.0-build.8. What came before is in [OwlLuna's changelog](https://github.com/owaisazmal/OwlLuna/blob/main/CHANGELOG.md).

## Unreleased

### Added

- A Mac build that never expires, for a free Apple developer account: `Config/Signing.local.xcconfig.example` shows how to sign it without a provisioning profile. Without a profile there are no widgets and no AI features on the Mac (the live assistant, Ask Your Notes, Maths to TeX and AI Models), since the keychain that keeps their API keys can't be reached.
- Sync through a folder you choose in iCloud Drive, for a copy of the app built without the iCloud capability, such as one signed with a free Apple developer account. In Settings › iCloud, choose Sync Folder… and pick the same folder on your iPad and your Mac. Notebooks, folders, stickers and pens then sync through it as they would through the app's own iCloud storage. The folder is looked at every half minute, and when the app comes to the front.
- Pulling past the last page adds a page like it. With pages in a stack, pull up past the foot of the last page: a thread under it fills as you pull, and letting go once it is full adds the page and scrolls to it. One page at a time, swipe past the last page and the edge of the next sheet slides in, in the same paper, with Release on it once letting go would add it. A short pull falls back and adds nothing, and so does a quick flick, so flicking to the end of a notebook doesn't add pages. Undo takes the page away. VoiceOver has Add Page in the last page's actions. The pull is off on a Mac, while presenting, in a notebook that can only be read, and on an open whiteboard.
- Home, at the top of the library's sidebar above All notebooks: today's date, cards that start a notebook, a quick note, a recording, a PDF import, a scan, a whiteboard or today's page, and Ask Your Notes as a chat that fills the rest of the page, its question field at the foot. On a Mac without the AI features the desk's cards stand in for the chat.
- Each answer in Ask Your Notes names the model that wrote it, as the reply gives it, and how hard it was asked to reason. Sources from an imported PDF are marked PDF.

### Changed

- The app is called Manicule now, with its own bundle identifier, file types (`.manicule` notebooks, `.maniculebackup` backups), keychain entries, icon and launch screen. It installs beside OwlLuna rather than over it, and starts with an empty library: AI keys have to be entered again.
- Settings › About › Privacy opens the privacy section of the README, which says what the assistant sends to an AI provider. The Privacy Policy and Support pages of OwlLuna's website are gone, with the website.
- Add › Page at End, and the Add Page card under the last page on an iPhone, add a page like the last page with paper: same ruling, colour and size, passing over PDF pages and whiteboards. Before, they used the notebook's own paper. When no page has paper, they still do.
- On an iPhone Duo opened out, the editor is laid out like the folded cover, so the page gets the room the bar and the tray took. Held sideways, back, Undo, Redo, the pens, Eraser, Lasso, Add and More stand in the column down the right under the clock; held upright, they stand in a row in the band across the top. The notebook's title and page number sit over the top of the page, nothing floats over its foot, and the Pages column stays beside it. Record Audio, Recordings, Show Tools and Export are in More, as on the cover.
- Pens that run on past the end of the rail or the band fade out there instead of being cut off.
- On an iPhone Duo opened out, the library is laid out like the folded cover too, with no sidebar and no bar at the top. Held sideways, the thumb index stands in the column down the right under the clock: New, the shelves' tabs, then Shelves and Settings. Held upright, the tabs hang from the band across the top, the chosen one in cloth and reaching lower, with New at the start and Shelves and Settings at the end; they scroll sideways when there are many. Turning or folding the phone keeps the shelf you chose, and dropping notebooks on a folder's tab still moves them there.
- The Whiteboard Guide names each button where it is on the screen it was opened from: the column or the band on an iPhone Duo, More in a narrow pane or on an iPhone held upright, and the bar and the tray elsewhere. Before, it always described the iPad's bar and tray.
- Ask Your Notes moved from a button in the library's bar to Home. Ask This Notebook… in the editor opens in a page-sized sheet.
- On a ChatGPT plan, each use asks a set model at a set reasoning level instead of the first model Codex lists: Ask Your Notes and Maths to TeX ask GPT-6 Luna (gpt-6-luna) at medium reasoning, and Think Harder asks GPT-6.2 Sol (gpt-6.2-sol) at high. When the plan doesn't offer the model, or ChatGPT turns it down, the error names the model; no other model is asked in its place.

### Fixed

- Ask Your Notes answers from every page: imported PDFs, scanned pages and photos, handwriting, typed text and pictures. Before, it saw only pages the library had already read for search, so a PDF whose pages that never reached gave it nothing. Pages not yet read are read when you ask, for up to 15 seconds; the rest are read in the background, and the answer says how many it left out.
- On an iPhone Duo, Ruler, Shapes and Handwriting to Text can be reached from a Tools plate after Lasso in the rail or in the band across the top. Its card has Ruler, Shapes, Handwriting to Text and Zoom Window, then Picture, Text Box, Sticker, Link and Study Tape, and the plate turns mustard while Ruler, Shapes or Handwriting to Text is on. The shapes stand in a column beside the rail, or in a row under the band. Before, these were only shortcuts in the tray, which the Duo doesn't have.
- Closing a sheet in a notebook, such as the Whiteboard Guide or Pages, and tapping beside it straight away no longer drops you back to the library without saving. If iOS ever closes a notebook some other way, Manicule saves it first.
- On a folded iPhone Duo with a large text size, holding a shelf's tab in the column shows its whole name, as the column's buttons already did, and the word in the search field over the shelf is no longer cut off.
- On an iPhone Duo opened out, Manicule no longer freezes while you scroll between pages, which happened most when zoomed out. iOS 27 shrinks the bar at the top as you scroll, the pages scrolled back to keep their place on the screen, and the bar came back for that, over and over, until Manicule stopped answering and could only be closed. The editor's bar now stays as it is.
- On a folded iPhone Duo, a recording started from More can be stopped from the rail, where a Stop button stands while it runs. Before, the only way to stop it was to leave the notebook.
- On an iPhone Duo, notices such as "One finger writes" come down under the notebook's title and page number instead of behind them.
- A shape drawn from the Shapes strip starts exactly where the pen touches the page. Before, it started a little way along the drag, about 10 points, and further the faster you drew. A line or arrow drawn nearly level or upright is now straightened by moving its end, so its start stays where you began, and a rectangle or triangle is drawn starting from the corner you began at.
- When cropping a picture, the edge you touch is the one that moves, and it stays under your finger or Pencil instead of trailing behind it. Before, a quick drag that began on an edge could leave the crop as it was.
