# Dock Folders

iOS-style app folders for the macOS Dock. Make a folder, add apps, click **Add to Dock**. Clicking the folder in the Dock opens a grid of its apps right above the tile.

## Build

```bash
./build.sh            # builds build/Dock Folders.app
./build.sh --install  # also copies it to /Applications
```

Needs the Xcode command line tools and macOS 13 or later.

## How it works

- Folders are saved in `~/Library/Application Support/DockFolders/folders.json`.
- **Add to Dock** turns each folder into a small launcher app in `~/Applications/Dock Folders/`. The launcher is a copy of this app with its own bundle ID, name and a generated 3×3 icon. It is signed ad-hoc and added to the Dock's `persistent-apps` (the Dock restarts briefly).
- When you click a launcher, it reads the folder's apps, shows the popup, opens the app you pick and quits. Changes to the app list show up right away. Changing the name, colour or the first 9 apps needs **Update Dock Icon**.
- Esc, clicking outside the popup or clicking the Dock tile again closes it.
