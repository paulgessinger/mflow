# MFlow for Linux

A native GTK and libadwaita interface on the same `MFlowCore` as the Mac app.

## Build and install

Compiling happens inside the GNOME SDK, so only Flatpak is needed:

```bash
flatpak install --user flathub org.gnome.Sdk//50 org.freedesktop.Sdk.Extension.swift6//25.08
./build.sh
flatpak install --user --reinstall .build/MFlow.flatpak
```

After the very first user-wide Flatpak installation, log out and in once. Desktops only notice the new folder for launchers then, and until that the panel can show the app ID instead of "MFlow".

`flatpak run com.paulgessinger.MFlow.Devel --sample` opens an invented workspace without signing in.

## Layout

- `Sources/MFlowChat`: conversation state, live updates, delivery and message formatting, without interface code. `./build.sh --test` runs its tests; with `MFLOW_NETWORK_TESTS=1` also those that need the network.
- `Sources/MFlowLinux`: the interface, written directly against the GTK C libraries. `Gtk.swift` holds the few helpers that make them usable from Swift.
- `Sources/CGtk`: imports those libraries.

In debug builds, `MFLOW_PREVIEW` runs a short script against the sample workspace and can save pictures of the window; see `Preview.swift`.

## Behaviour that differs from the Mac

- Signing in happens in a window inside MFlow, because the official Mattermost app usually owns `mattermost://` links. Security keys need the browser; its final address can be pasted back.
- The session is stored in an encrypted file that the desktop's keyring unlocks.
- Unread conversations have their own section at the top of the sidebar.
- Replies appear below their message in the conversation. New ones count as read once they have been on screen.
- Closing the main window minimizes it, so that MFlow stays in the panel and can notify. Without X11 the window is hidden, and starting MFlow again brings it back. "Keep Running in Background" in the main menu turns this off. Ctrl+Q quits.
- Panels that read `_NET_WM_XAPP_ICON_NAME`, such as Cinnamon's, show the number of messages in the Inbox on MFlow's icon, or a dot for other unread channels. The window title has the number everywhere.
- An icon next to the clock (StatusNotifierItem) shows the same number. A click on it shows or puts away the main window, and its menu has the Inbox and Quit. "Icon Next to the Clock" in the main menu turns it off.
- A conversation counts as read once it was opened here, even when the server's two message counters disagree and it would report the conversation as unread forever. When only thread replies are new, opening it goes to them.
- Emojis and GIFs move unless "Moving Emojis and GIFs" in the main menu is off. GTK's own animation setting is not used, because Cinnamon reports it as off without being asked to.
- Typing `@` suggests people, by the rules of the Mac app. When nobody in the channel fits, people outside of it are offered as well. `@channel`, `@all` and `@here` ask before they reach more than five members. Mentions of oneself are highlighted in messages.
- Typing `:` and two letters suggests emojis. The emoji button also offers GIFs when the server allows it, with the GIPHY key the server gives to its clients; search words go to GIPHY. Messages only load GIFs from GIPHY and Tenor, as on the Mac.
- PDFs are drawn by the copy of PDF.js inside WebKit, in a web view that can load nothing but the document.

| Keys | |
|---|---|
| Ctrl+K | Find a conversation |
| Ctrl+F, Ctrl+Shift+F | Search messages here, or everywhere |
| Ctrl+I | Inbox |
| Up in an empty message box | Edit your last message |
| Ctrl+Shift+O | Open the conversation in a new window |
| Ctrl+Shift+T, Ctrl+0 | Choose a team, or show all teams |

Not available yet: reopening conversation windows after a restart.
