# Dock Folders

iOS-style app folders for the macOS Dock. Make a folder, add apps, click **Add to Dock**. Clicking the folder in the Dock opens a grid of its apps right above the tile.

![A Dock Folders folder open above its Dock tile](docs/popup.jpg)

## Install

There's no download: you build the app on your own Mac. It takes about a minute.

**You need:** macOS 13 (Ventura) or later, and the Xcode command line tools. If you don't have the tools yet, this opens the installer:

```bash
xcode-select --install
```

**1. Get the code**

```bash
git clone https://github.com/michamattmo/DockFolders.git
cd DockFolders
```

**2. Build and install**

```bash
./build.sh --install
```

This builds `Dock Folders.app` and copies it to `/Applications`. (`./build.sh` without `--install` only builds it, into `build/`.)

**3. Open it**

Open **Dock Folders** from `/Applications` or Spotlight. Because you built it yourself, macOS opens it without a Gatekeeper warning.

**4. Make your first folder**

1. Press **⌘N**, give the folder a name and pick a colour.
2. Drag apps into the window from Finder or the Dock, or click **Add Apps…**.
3. Click **Add to Dock**. The Dock restarts briefly and the folder appears to the right of your apps.

<img src="docs/editor.png" alt="Editing a folder in Dock Folders" width="550">

Later, you can also drop an app from Finder straight onto a folder in the Dock. Click **Update Dock Icon** in Dock Folders afterwards to refresh the folder's icon.

### Updating

```bash
cd DockFolders
git pull
./build.sh --install
```

Then open Dock Folders and choose **File → Rebuild All Dock Folders** (⇧⌘R) so your folders in the Dock use the new version.

### Uninstalling

1. In Dock Folders, select each folder and click **Remove from Dock**.
2. Delete `/Applications/Dock Folders.app`.
3. Optionally delete your folder list: `~/Library/Application Support/DockFolders`.

## How it works

- Folders are saved in `~/Library/Application Support/DockFolders/folders.json`.
- **Add to Dock** turns each folder into a small launcher app in `~/Applications/Dock Folders/`. The launcher is a copy of this app with its own bundle ID, name and a generated 3×3 icon. It is signed ad-hoc and added to the Dock's `persistent-apps` (the Dock restarts briefly).
- When you click a launcher, it reads the folder's apps, shows the popup, opens the app you pick and quits. Changes to the app list show up right away. Changing the name, colour or the first 9 apps needs **Update Dock Icon**.
- Esc, clicking outside the popup or clicking the Dock tile again closes it.

The screenshots in `docs/` are drawn from the app's own views with stock macOS apps: `"build/Dock Folders.app/Contents/MacOS/DockFolders" --render-screenshots docs`.
