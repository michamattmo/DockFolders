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

Later, you can also drop an app from Finder straight onto a folder in the Dock. The folder's icon updates by itself.

**Open on hover (optional):** in **Dock Folders → Settings…** (⌘,), turn on *Open folders when the mouse rests on them in the Dock*. This installs a small helper, **Dock Folders Hover**, that starts at login. It needs Accessibility permission: turn it on in System Settings → Privacy & Security → Accessibility (Settings has a button for this). Because the app is signed locally, macOS forgets this permission whenever the hover helper itself is updated (most updates leave it alone); then switch it off and on again. A folder opened by hovering doesn't take focus from your app; click into it to type.

**In the popup:** type to filter, use the arrow keys and Return to open an app, Esc to close. Right-click an app to show it in Finder, quit it or remove it from the folder. A dot under an app means it's running.

### Updating

```bash
cd DockFolders
git pull
./build.sh --install
```

Then open Dock Folders. It updates your folders in the Dock to the new version by itself, without restarting the Dock.

### Uninstalling

1. In Dock Folders, select each folder and click **Remove from Dock**.
2. Delete `/Applications/Dock Folders.app`.
3. Optionally delete your folder list: `~/Library/Application Support/DockFolders`.

## How it works

- Folders are saved in `~/Library/Application Support/DockFolders/folders.json`. Each app is stored with its path and bundle ID, so a folder finds an app again after it is renamed or moved.
- **Add to Dock** turns each folder into a small launcher app in `~/Applications/Dock Folders/`. The launcher is a copy of this app with its own bundle ID, name and a generated 3×3 icon. It is signed ad-hoc and added to the Dock's `persistent-apps` (the Dock restarts briefly, once).
- Launchers are rebuilt in place, keeping their path, so the Dock tile stays valid: icon and app changes don't restart the Dock. Only renaming a folder does (**Update Dock**). If an icon ever looks out of date, use **File → Restart Dock**.
- Launchers stay running in the background (without a Dock dot), so clicking a folder opens it instantly. Clicking it again, Esc or clicking elsewhere hides it. A folder that hasn't been opened for 10 minutes quits to free its memory; the next click then starts it again (a fraction of a second slower).

- Hover: the helper polls the mouse 10 times a second and, only when it's near the Dock, asks Accessibility which Dock icon is under it. After the delay, it tells that folder to show (a distributed notification, or starting it). Hover-opened folders close when the mouse leaves both the popup and the strip down to its Dock icon. The helper runs from `~/Library/LaunchAgents/local.dockfolders.hover.plist`; turning hover off removes it.

The screenshots in `docs/` are drawn from the app's own views with stock macOS apps: `"build/Dock Folders.app/Contents/MacOS/DockFolders" --render-screenshots docs`.
