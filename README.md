<p align="center">
  <a href="https://stockshots.mojolayers.com"><img src="site/img/og.png" alt="StockShots: every stock Mac app, every view, photographed"></a>
</p>

<p align="center">
  <a href="https://github.com/moderniselife/StockShots/releases/latest/download/StockShots.zip"><b>Download</b></a> ·
  <a href="https://stockshots.mojolayers.com">Website</a> ·
  <a href="#get-started">Get started</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#settings">Settings</a> ·
  <a href="#extract-icons">Extract icons</a>
</p>

StockShots is a native macOS app that opens Apple's built-in apps and saves a crisp screenshot of every view it can reach: tabs, sidebar items, System Settings panes and everything below the fold. It works in the background, several apps at a time, so you can keep using your Mac.

It can also save the icons and artwork inside macOS itself.

![The StockShots window with a list of apps, a gallery of captures and the crawl settings](site/img/app.png)

## Get started

**[Download StockShots](https://github.com/moderniselife/StockShots/releases/latest/download/StockShots.zip)** for macOS 15 or later, on Apple silicon or Intel. Unzip it and move it to Applications.

The app isn't notarised by Apple, so macOS blocks it the first time. Open it, click **Done**, then go to System Settings > **Privacy & Security** and click **Open Anyway**.

1. Click **Request Access** for Accessibility and for Screen & System Audio Recording, and turn StockShots on in System Settings. Each gets a green tick when macOS grants it.
2. Tick the apps you want.
3. Press **Start**. Screenshots appear in the gallery as they are saved.

After an update, macOS asks for the permissions again.

### Build it yourself

With **Xcode** installed:

```bash
git clone https://github.com/moderniselife/StockShots.git
cd StockShots
./build.sh
open build/StockShots.app
```

Prefer Xcode? Open `StockShots.xcodeproj` and choose your team under Signing.

> [!TIP]
> `build.sh` signs with your Apple Development certificate if you have one, so macOS remembers the permissions between builds. Without one, you grant them again after each build.

> [!IMPORTANT]
> Screenshots show whatever is on screen, including mail, photos and account details. StockShots uploads nothing, but look through the folder before you share it.

## What you get

```
~/Desktop/macOS_Stock_Screenshots/
├── Font Book/
│   ├── Light_001_Main_01.png
│   ├── Light_002_Main - View as Grid_01.png
│   └── Light_002_Main - View as Grid_02.png
└── System Settings/
    ├── Light_002_About_01.png
    └── Light_003_Accessibility_01.png
```

Names hold the appearance, the view's number, its name and the scroll position. Existing files are never overwritten.

## How it works

1. **Open.** Each app launches without taking focus. Welcome screens are dismissed.
2. **Explore.** The accessibility tree shows which sidebar rows and tabs a window has. System Settings panes are opened by direct link.
3. **Capture.** `screencapture` photographs the window alone, even when it is covered or on another desktop.
4. **Scroll.** The view moves a page at a time until two frames match. Repeats are dropped by comparing SHA-256 hashes of the pixels, with a small allowance for things like a blinking cursor.
5. **Tidy up.** Apps that StockShots opened are quit again.

## Settings

| Setting | Default | What it does |
| --- | --- | --- |
| Navigation delay | 1.2 s | How long each view gets to settle |
| Views per app | 75 | The most sidebar items and tabs to open in one app |
| Scrolls per view | 8 | The most pages to scroll in one view |
| Light and Dark Mode | Off | Captures both, then restores yours. Asks to control System Events |
| Remove window shadows | On | Saves the window without its drop shadow |
| Work in the background | On | Leaves your focus and cursor alone |
| Apps at once | 3 | From 1 to 6, in background mode |
| Apps already open | Skip | Skip them, capture them, or capture and quit them |

Windows captured in the background have the grey title bar buttons of an inactive window. Turn background mode off for the active look. Apps then come to the front one at a time and use your cursor, and Control-Esc stops the crawl.

## Extract icons

<img src="site/img/icons.png" width="480" alt="The Extract Icons window, with a list of system folders to look in">

Click **Extract Icons** in the toolbar, or press <kbd>⇧</kbd><kbd>⌘</kbd><kbd>I</kbd>. It needs no permissions, and saves to `~/Desktop/ExtractedMacIcons`, in a folder for each app or framework:

- **Asset catalogs** (`.car`) become PNGs, one per image and appearance, at the largest size.
- **SF Symbols** are drawn once each, large and in the regular weight.
- **Icon files and PDFs** are copied as they are.

On macOS 27 that comes to about 25,000 images and a little over 1 GB, in around half a minute on an Apple silicon Mac. **Save every size and variant** keeps everything instead, which takes much longer and writes well over 100,000 files.

Reading asset catalogs relies on Apple's private CoreUI framework, so a macOS update could change what it finds. The artwork belongs to Apple. SF Symbols have [their own licence terms](https://developer.apple.com/sf-symbols/).

## What it leaves alone

- **Settings.** It presses tabs and sidebar items, not the radio buttons, switches and checkboxes that change your Mac.
- **Decisions.** If an app is waiting for an answer, the question stays open and the app is listed at the end.
- **Disruptive apps.** FaceTime, Phone, Messages, Passwords, Photo Booth, Siri, Migration Assistant and others start unticked, each with the reason beside it.

## Good to know

- Welcome screens are recognised by their English button names.
- Some apps remember the last tab they showed, so they may reopen on a different one.
- Light and Dark Mode changes the whole Mac while it runs.

## Start from the command line

```bash
open build/StockShots.app --args -crawl "Dictionary,Font Book" -maxItems 5
```

Add `-foreground YES` to bring each app to the front. Quit StockShots first if it is already running.

## Project layout

| Path | Contents |
| --- | --- |
| `Sources/App.swift` | App entry point and menu commands |
| `Sources/ContentView.swift` | The interface |
| `Sources/CrawlerEngine.swift` | Crawling, capturing and accessibility |
| `Sources/IconExtractor.swift` | Icon and artwork extraction |
| `Sources/PermissionManager.swift` | Permission checks and prompts |
| `Resources/` | App icon |
| `site/` | The website: plain HTML, CSS and JavaScript with no build step |
| `.github/workflows/build.yml` | Builds every change, and publishes releases |
| `project.yml` | [XcodeGen](https://github.com/yonaskolb/XcodeGen) spec. Run `xcodegen generate` after adding files |

## Releases

GitHub builds every pull request and every change to `main`. To publish a version, a maintainer tags a commit on `main`:

```bash
git tag v1.2.3 && git push origin v1.2.3
```

Pull requests are only compiled, with a read-only token and no secrets, and a maintainer approves each run from an outside contributor. Only a version tag can publish, and only admins can create one. Published releases can't be changed.

Each download carries a signed record of the commit and workflow that built it:

```bash
gh attestation verify StockShots.zip --repo moderniselife/StockShots
```

## Licence

[MIT](LICENSE). It covers the StockShots code, not the Apple apps and artwork shown in the screenshots or saved by the app.

## Credits

Made by [Mojo Layers](https://mojolayers.com). Not affiliated with Apple. App names and screenshots belong to their owners.
