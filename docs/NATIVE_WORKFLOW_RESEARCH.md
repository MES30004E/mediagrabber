# Native workflow research — preparatory evidence

Official sources retrieved November 7, 2026. This is input to milestone C, not an
approved redesign, rendered proposal or implemented feature. P0 qualification
remains the current priority. Preserve the original icon and internal identities.

## Primary references

| Source | Explicit evidence useful to this product | Limits |
| --- | --- | --- |
| [Apple: Sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars) | Top-level navigation/collections, usually no more than two hierarchy levels; familiar show/hide and sizing; avoid critical bottom actions | Updated June 8, 2026. Does not prescribe this app's destinations |
| [Apple: Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars) | Frequent/main-task actions, logical grouping, uncluttered controls; corresponding macOS menu-bar actions | Updated June 9, 2025. Native Liquid Glass guidance does not establish equivalent Qt support |
| [Apple: Lists and tables](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables) | Descriptive headings, readable truncation/selection, sortable/resizable macOS columns, outlines for hierarchy | Updated June 21, 2023; old `/tables` URL is obsolete |
| [Apple: Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility) | Keyboard operation/system shortcuts, meaningful labels, contrast in both appearances, alternatives to color, text size/reduced motion | Updated June 9, 2025. Guidance is not certification of this Qt app |
| [Qt: Model/View Programming](https://doc.qt.io/qt-6/model-view-programming.html) | Models separate data from presentation, notify views, and delegate painting/editing; preferred over convenience item classes where appropriate | Rolling documentation reported Qt 6.12.0; refactoring needs measured justification |
| [PySide6: QMediaPlayer](https://doc.qt.io/qtforpython-6/PySide6/QtMultimedia/QMediaPlayer.html) | File playback with audio/video outputs, seekability and error signals; a format error may still allow only one media component | Some APIs are marked 6.10+. No universal codec guarantee |
| [Qt: Multimedia platform/backend notes](https://doc.qt.io/qt-6/qtmultimedia-index.html#target-platform-and-backend-notes) | Current macOS default FFmpeg backend, native AVFoundation with limited support; platform/codec/hardware testing and deployment dependencies | Qt media backend libraries are distinct from external download/conversion executables |
| [Stacher official site](https://stacher.io/) | Desktop yt-dlp GUI, configurations/trimming/logs/updates; Library playback/search/filtering/organization | Advertised 7.1.13, no visible date; Library/custom players Premium with stated trial |
| [Stacher official changelog](https://changelog.stacher.io/) | URL/configuration drawer (7.1.11), clipboard consent (7.1.10), Library filters/import (7.1.9), sortable downloads (7.1.7), playlist deselection (7.0.20) | Version evidence without calendar dates. Old MKV limitation cannot be assumed current |
| [ClipGrab official tutorial](https://clipgrab.org/faqs/howto-download-youtube-video) | Copy/paste URL → automatic information gathering → format/quality → Grab → choose filename → download; Mac shortcuts included | No visible date/version; no local Library/playback established here |

Additional implementation constraints: [QAbstractTableModel thread safety](https://doc.qt.io/qt-6/qabstracttablemodel.html#thread-safety)
keeps GUI-connected model APIs in their owning thread, with queued worker updates.
[QSortFilterProxyModel](https://doc.qt.io/qtforpython-6/PySide6/QtCore/QSortFilterProxyModel.html)
supports sorting/filtering without duplicating underlying data and requires
source/proxy index mapping.

## What remains unproven or undecided

- The declared dependency range is PySide6 >=6.7,<7; current local 6.11.2 and
  hosted 6.12.0 evidence does not qualify 6.7 or every newer API.
- Stacher textual sources do not establish exact end-to-end action labels/order.
  ClipGrab documents its sequence; adapting either workflow is a design decision.
- No competitor app was installed or automated. No screenshot-based interaction
  review, new design alternatives, reference lock or approval has happened here.
- Refero style lookup returned `NO_SUBSCRIPTION`; no style evidence was obtained
  and no subscription was changed. Official sources above remain usable.
- Future design proposals must show simple paste/analyse/select/download first,
  discoverable advanced controls, actual queue/library states, keyboard behavior,
  small-window and Light/Dark/System layouts. These are product requirements,
  not a claim that any particular layout is approved or implemented.

Research was read-only and used public sources only; no private code, credentials
or account data were sent to external research tools.
