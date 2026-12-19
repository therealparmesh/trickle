# App Review Notes

trickle is a podcast player and RSS reader. No account, login, purchase, subscription, or reviewer credentials are required.

## Review steps

1. Launch trickle, tap Add next to Library, then Add podcast. The corner Search button searches the local library instead.
2. Search the Apple podcast catalog for a public podcast. Its description and episodes are available before subscription. Subscribe from that screen.
3. Open an episode and tap Play to stream it.
4. Download it or use the top-right header controls to share its link, save it, mark it played, or open episode actions for Up next.
5. From Library’s Add menu, tap Add feed to enter a public RSS, Atom, JSON Feed, website URL, or Nostr `npub`/`nprofile`. Add podcast URL accepts a podcast RSS URL. If a feed is entered through the wrong action, trickle explains and adds it to the appropriate collection. Nostr profile feeds show verified root posts and omit replies and reposts.
6. From Library’s Add menu, tap Add YouTube feed to enter a public YouTube channel or playlist URL. The feed appears in Feeds.
7. Open a public article. Tap the reader icon to switch between reader view and the live page. When the feed includes text, open the article menu and choose View feed content, then Return to page. The header also shares the URL, saves the article, and toggles read/unread state.
8. Open a YouTube feed entry to use its in-app web player. It can be minimized, restored without reloading, closed, or placed in system Picture in Picture. Video audio continues outside the app only during Picture in Picture; otherwise video pauses. A failed initial page falls back inside the same player to the official URL from the feed.
9. Open a feed or podcast. Tap the sliders to edit its URL or unsubscribe. Feeds also supports organizing subscriptions by category and marking items read. Open a retained item to return to its source and subscribe again.
10. In Now playing, open Transcript. Search timed segments or tap one to seek.
11. Settings contains playback speed, download cleanup, OPML import and export, and local backup controls.
12. Share a feed or website URL to trickle from another app, then open trickle if it is not already visible. An editable Add feed confirmation appears before anything is subscribed.

Save an article opened in reader view and reopen it offline to check Offline copy. Catalog search, feed refresh, live pages and streaming need a connection.

## Background audio and downloads

Podcasts support background and Lock Screen playback. Web-video background audio requires system Picture in Picture and remains subject to the active player and device settings. Episode downloads use app-private storage and the operating system's download scheduler. trickle does not access Photos or the user's media library.

## Private feeds

Private feeds are optional. Saved sign-ins stay in Keychain. Only same-origin articles can use them, outside the WebView. If unavailable, feed text and Open in browser remain accessible. Backups may include a private URL but omit passwords and authorization headers. Reconnect using Update private access in feed settings.

## Content

trickle is a general-purpose app for user-selected content. Podcast search uses Apple's public catalog. YouTube channel URLs resolve to Atom feeds. Videos play in an embedded web player that falls back to the official feed URL if needed. Nostr profile feeds request signed public events and verify them on the device. trickle does not host or sell third-party content. Downloads and library state stay on the device. Ordinary article links and videos use embedded web views.

The App Store screenshots contain only the fictional “Neon Dispatch” podcast and “Field Notes” feed. Their titles, descriptions, articles, and artwork were created specifically for trickle and are owned by the developer; no third-party content or branding appears in the screenshots.
