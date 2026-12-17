# MFlow

MFlow is a native macOS 26+ client for Mattermost. It connects directly to your server, keeps your session in the Mac login Keychain, and caches recent conversations in a SQLite database for each account. Attachment bytes stay in files on disk. The Inbox brings together direct messages, favorites, mentions and followed threads.

**MFlow is an independent project. It is not a CERN product.** The project has no affiliation with Mattermost, Inc. or CERN. Neither organization sponsors, endorses, or supports MFlow.

## Install MFlow

Download the `.dmg` from the [latest GitHub release](https://github.com/paulgessinger/mflow/releases/latest). Open it and drag **MFlow** onto **Applications**. Eject the disk image, then open MFlow from Applications. If you’re updating, quit MFlow before replacing it.

## Build and install

Development uses Xcode 27.2, XcodeGen, just and xcbeautify. From the project directory, run:

```sh
just open        # Open the project in Xcode, then press ⌘R to run MFlow
just release     # Build the signed Release app in DerivedData/Build/Products/Release/
just install     # Install the Release app in /Applications
```

For a per-user installation, run `just install_dir="$HOME/Applications" install`. Installation quits the running app. The first launch of the SQLite version starts with an empty workspace and fetches data from Mattermost. Later launches restore that workspace. Enter your Mattermost hostname. MFlow finds the available single sign-on providers. Choose one if prompted, then sign in through your browser. **Settings → Account → Sign Out…** removes the local session, messages and downloaded files and requests revocation on the server. It asks before discarding unsent work. If your session expires, signing back in with the same account restores your drafts and outbox.

## Using MFlow

MFlow checks GitHub daily for signed updates. Choose **MFlow → Check for Updates…** or **Update Available** in the sidebar to review changes and install an update. In **Settings → Updates**, you can disable background checks or opt into automatic installation when you quit. Browse past releases in **MFlow → What’s New…**. Builds released before in-app updates need one last manual installation.

- **Teams** share one Inbox and sidebar. Open **Mattermost** at the top of the sidebar and choose **Mark [team] as Read…**, or find the command in **View** or **⌘K**. MFlow checks the server and shows how many unread channels and followed threads the action will clear. Confirm to sync that team’s read state across devices, including muted channels and items you kept unread. Direct and group messages have their own read state across teams.
- **Inbox** groups unread posts by conversation. Use J/K to move, E to mark read, and ⌘Z to undo the last item marked read by hand or by scrolling. Press → to open the focused item in context, or click an excerpt’s timestamp to jump to that post. R starts a reply and ⌘Return sends it and marks the item read. Choose “Why is this in my Inbox?” from a card’s … menu to see why it appeared. Settings controls the order, scroll-to-read behaviour, keywords, badges and notification privacy.
- **Favorites** sync with Mattermost. Click the star in a conversation or use its sidebar context menu. All Teams shows each favorite once. For a direct or group message, choose teams individually or select **Remove from All Favorites**. Inside a team, the star only affects that team. Mattermost moves favorites out of any custom category. Removing a favorite returns it to the default category.
- **Inbox rules** apply across all teams. Automatic includes every incoming message from favorites and DMs, plus mentions and followed threads from other channels. The tray menu changes the rule for a channel on this Mac. The bell changes Mattermost desktop notifications independently. You can keep a favorite in your Inbox with notifications set to None. Changing a rule or star sends no read receipt.
- **Sidebar order** is saved for this account on this Mac. Drag rows within a section for manual order. Use the section menu to move sections or sort conversations alphabetically or by recent activity. Filtering by team preserves the order.
- **New conversations** start in the sidebar. Click **+** or choose **File → New Channel…** to select a team, edit the suggested channel URL and choose public or private access. For a direct message, press ⌘N, select one to seven people and choose **Open**. Selections persist across searches.
- **Thread Layout** in the conversation toolbar switches between collapsed threads (speech bubbles) and inline replies in chronological order (list). You can also right-click a conversation in the sidebar and choose **Expand All Threads**. This setting is saved per channel or DM on this Mac. The thread is marked read when the end of its latest reply stays visible in the active window for 600 ms. Click the quoted message above a reply to open its thread.
- **Channels and threads** support Markdown, reactions and staged uploads. Messages and channel headers also typeset inline LaTeX, for example $E=mc^2$ or \(\frac{a}{b}\). Return sends, Shift-Return adds a line. Drag a file into the conversation, paste it or use the attachment button. WebSocket delivers live updates. During a connection failure you can browse cached conversations and queue messages in Drafts. A send with uncertain delivery stays available for manual review.
- **Saved** (⌘4) loads your saved messages from Mattermost across all teams, including conversations you haven’t opened on this Mac. Choose **Save Message** from a message’s menu. Filter by conversation type or search by author, message, channel, team or filename. Click a message to open it in context or click its bookmark to remove it from Saved.
- **Drafts** sync across clients when enabled in Mattermost. You can edit offline and resolve conflicting edits in **Drafts** when you reconnect. Files you attach on this Mac stay local until you send. The outbox records each send before contacting Mattermost and keeps interrupted deliveries available for review.
- **Conversation windows** are optional. Clicking a channel or DM opens it in the main window, and clicking a thread there opens its inline inspector. Choose **File → New Conversation Window…** (⌥⌘N) to pick a destination, or right-click a channel or DM in the sidebar and choose **Open in New Window**. In the thread inspector, **Open Thread in New Window** moves the replies and composer into their own window and keeps your draft.
- **Files** indexes attachment metadata in the background from Mattermost file search. The count reflects the local index and grows during the first sync. Files and Jump support offline word-prefix search across filenames, locally known message captions, and text extracted from downloaded PDFs. Images and single-page non-A4 PDFs appear inline. Other PDFs show a first-page thumbnail and document details. Files requests thumbnails as items become visible. If a thumbnail is missing, the gallery shows an icon until you open the file. Inline conversation previews can still use a temporary original. Each account caches up to 128 MiB of thumbnails and 512 MiB of reusable originals, with active files protected during use. Right-click a file for actions such as forwarding or jumping to its message. Select a file and click the toolbar Info button or press ⌘I for details. Select or hover an attachment and press Space for system Quick Look, then use the arrow keys to move through the files. Double-click opens the original in its default app. Choose **Save As…** to export a copy. Option-click a plot to float it. Online searches also include results from Mattermost. Server-side text extraction depends on your server configuration.
- **Jump** opens with ⌘K. Search conversations, messages, files or commands. ⌘Return opens a result in a new window and ⌥Return opens it beside the current conversation.
- **macOS** exposes the Inbox in the menu bar (⌃⌥M). The app includes a Share extension, Dock file drop, notification reply and preview actions, Focus filters, Spotlight results and Shortcuts actions. Share destinations are drawn from the signed-in workspace. The Share extension may need enabling in System Settings.

## Command-line helper

The installed app bundles a signed helper. To make it available as `mflow`, run `just install-cli` after installing the app, and include `~/.local/bin` in your PATH. For a per-user app installation, give both recipes the same `install_dir` override.

```sh
mflow inbox --count
mflow send track-residual.pdf --to tracking-performance -m "Updated fit"
mflow send slides.pdf --to tracking-performance --thread last
```

The count is the last locally synced Inbox count. For sends, the helper opens MFlow and reports whether the app posted or queued the request. It accepts a channel name, slug or ID and can also target an exact thread root ID.

## Project and signing

For each user-facing change, add a Markdown file with one or more single-line bullets under `changelog.d/`. Preview the release body for the committed changes with `just release-notes`. [GitHub Releases](https://github.com/paulgessinger/mflow/releases) holds the full history.

To change the marketing version, run `just set-version 0.2.0` with your chosen version and commit `Config/Version.xcconfig` together with the removal of already published fragments. Each `just publish-release` automatically selects the next build number, tests, signs and notarizes the committed app, then publishes a GitHub Release such as `v0.1.0+4`. See [local release setup](Design/github-releases.md#local-release). For a local build without publishing, use `just release`.

`Package.swift` defines the UI-independent Swift 6 `MFlowCore` library, which still supports macOS 14. The XcodeGen spec in `project.yml` defines the app, its tests, helper and Share extension. Edit the spec and run `just generate` to regenerate the project. `just open` opens it in Xcode.

`Config/Version.xcconfig` supplies the version, local build number, bundle ID `com.paulgessinger.MFlow` and team `ZHKJ4NHK6F`. Xcode signs the app and its helpers with an Apple Development identity for that team. The sandboxed app has outgoing network and user-selected file access. It exchanges send requests with its signed helpers through the app group `<team>.<bundle ID>.shared`.

To build under your own team, create the untracked `Config/Local.xcconfig` with your `DEVELOPMENT_TEAM` and a bundle ID of your own in `APP_BUNDLE_IDENTIFIER`, then run `just generate`. That build is a separate app with its own data, so install it somewhere other than an official copy of MFlow, for example with `just install_dir="$HOME/Applications" install`. The session token stays in the app’s Keychain entry.

## How sign-in works

MFlow supports one active server at a time. Enter a hostname such as `chat.example.com` or its HTTPS URL. The server must be hosted at the site root on the standard HTTPS port and support Mattermost’s desktop OAuth handoff. MFlow reads the public `/api/v4/config/client?format=old` endpoint without credentials and offers enabled GitLab, OpenID Connect, Google and Microsoft 365 providers. GitLab and OpenID Connect use the server’s custom labels when available. If discovery fails or returns no supported providers, choose one manually. Password-only and SAML-only installations are unsupported.

1. MFlow opens `/oauth/<provider>/login` in a macOS web authentication session with a fresh random desktop token.
2. After sign-in, Mattermost hands a short-lived server token and the original desktop token back to the browser session. MFlow verifies the scheme, configured host, path, and original token.
3. MFlow exchanges the server token at `/api/v4/users/login/desktop_token`. The returned Mattermost session authorizes subsequent API requests to that server. The app needs no separately registered OAuth client or embedded client secret.

The implementation follows the server and web client shipped with the corresponding Mattermost release. [SSO handler](https://github.com/mattermost/mattermost/blob/v11.7.16/server/channels/web/oauth.go) · [Desktop callback](https://github.com/mattermost/mattermost/blob/v11.7.16/webapp/channels/src/components/desktop_auth_token.tsx) · [Session exchange](https://github.com/mattermost/mattermost/blob/v11.7.16/server/channels/api4/user.go#L2152-L2189) · [Apple web authentication sessions](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/)

## Verification

Run `just test` for the core API tests and the signed app-hosted tests. The suites use isolated conversations and generated PDFs. For an authenticated end-to-end check, sign in to your server, send a single-page plot and a slide deck to your self-DM, and reply from the web client while MFlow is open.

## Existing clients

**MattCha** is the closest existing match. It is a native Mac client that connects directly to Mattermost, supports channels and DMs, and lists GitLab SSO and OpenID Connect. It requires macOS 26 or later. [App Store listing and version history](https://apps.apple.com/au/app/mattcha-for-mattermost/id6782971560)

The official **Mattermost Desktop** uses Electron and supports browser SSO. **Matterhorn** offers a terminal interface with documented session-token authentication for external identity providers. [Mattermost Desktop architecture](https://developers.mattermost.com/contribute/more-info/desktop/) · [Mattermost Desktop sign-in](https://docs.mattermost.com/install/desktop) · [Matterhorn authentication](https://github.com/matterhorn-chat/matterhorn/blob/master/docs/UserGuide.md#authentication)

## License

MFlow is distributed under the [MIT License](LICENSE). Copyright © 2026 Paul Gessinger.

Third-party components retain their own licenses. See the [SwiftMath and HighlightSwift notices](Mac/ThirdPartyNotices.txt) and the [emoji data license](Mac/EmojiDataLicense.txt). The bundled math fonts and Highlight.js include their own license files.
