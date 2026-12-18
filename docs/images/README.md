# Public UI previews

These PNGs render the native application and widget views with numbered demo accounts and invented usage values. They contain no live account information, organization names, credentials or desktop captures.

| Preview | PNG dimensions |
| --- | --- |
| [Overview](overview.png) | 1740 × 2700 |
| [Sources](sources.png) | 1740 × 3015 |
| [Settings](settings.png) | 1740 × 2745 |
| [Menu bar](menu-bar.png) | 720 × 126 |
| [Small widget](widget-small.png) | 540 × 540 |
| [Medium widget](widget-medium.png) | 1140 × 540 |
| [Large widget, dark](widget-large.png) and [light](widget-large-light.png) | 1140 × 1140 |

Each PNG is drawn at three pixels per point. A hidden AppKit window renders native controls and text at the export scale. SwiftUI renders the widgets and menu bar directly. Settings reads the version and build from `project.yml` through the preview executable's embedded information property list.

Regenerate on macOS with Xcode installed:

```sh
python3 scripts/render-previews.py
```

The renderer uses an empty temporary configuration, never starts polling, never calls a reset, and does not write the user's widget snapshot. Temporary source copies expose the initial tab and widget family for rendering; production source files are not changed.

The application icon is original vector artwork rendered with AppKit. Rebuild it with `swift scripts/make-icon.swift build/AppIcon.iconset` and `iconutil -c icns build/AppIcon.iconset -o Assets/AppIcon.icns`.
