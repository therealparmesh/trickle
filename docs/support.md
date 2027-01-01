---
title: trickle Support
---

# trickle support

_Last updated: December 19, 2026_

## Contact

For help with trickle, contact [parmesh@hey.com](mailto:parmesh@hey.com).

See the [privacy policy](privacy) for details about local data and network requests.

## What to include

Include the following information when reporting a problem:

- Device model
- Operating-system version
- trickle version
- A short description of what happened and the action immediately before it

Do not include private-feed passwords, bearer tokens, authorization headers, or complete private-feed URLs.

## Troubleshooting

### Finding and adding content

Home’s Search button searches your library. Tap Add next to Library, then Add podcast to search Apple’s podcast catalog, or Add podcast URL to paste an RSS URL. The same menu has Add feed for RSS, Atom, JSON Feed, website, and Nostr profile addresses, and Add YouTube feed for public channels and playlists. If a podcast URL is entered under Add feed, or a regular feed under Add podcast URL, trickle explains the mismatch and adds it to the right collection.

Home shows your 20 most recent episodes and 20 most recent feed items, including items you have played or read. Opening an article marks it read but leaves it on Home. See all episodes and See all feed items open the full lists with All selected. Full lists have Load more controls for older items. Episode cards show their podcast, date, duration, and status; their actions menu offers queueing, downloads, saving, and Mark played.

Library sits between the two lists, with six shortcuts in two columns. Cyan identifies podcast actions and magenta identifies feed actions. On narrow screens or at accessibility text sizes, the shortcuts become full-width rows. At accessibility text sizes, the episode shelf also changes to one wider row and article thumbnails move above the text. The Add menu scrolls when needed. **Saved feed items** includes articles, videos, and posts.

Podcasts has a badge for new episodes you have not started. Feeds has a badge for unread feed items. Both show the full count and disappear at zero. In-progress and completed episodes are not included in the Podcasts badge.

Article thumbnails come from the feed's image, an image in its content, or the linked webpage. Some publishers provide no usable picture or block previews. In those cases, trickle shows source artwork or a placeholder. Turn on Remote images in Settings to load pictures in lists and reader view.

### Change a feed address

Open a feed or podcast and tap the sliders in the top right. Edit **Feed URL** and tap **Save settings**. Use this when the same publisher moves its feed. trickle checks the new address before saving and keeps your saved items, queue, and playback history. Changing the address won’t automatically queue or download the back catalog. Your automatic settings apply to new episodes found on later refreshes. Restoring a backup from a device that refreshed the old address won’t undo an address edit made in this version. If the new address fails, belongs to another subscription, or changes a podcast into a reading feed or vice versa, the old settings stay in place.

If a replacement URL contains a personal code in its path, turn on **Private feed** before saving. Use **Update private access** for a private feed’s URL and credentials. YouTube subscriptions show the resolved feed URL. A Nostr profile identifies an author, so you can copy its address and add another profile separately.

### Unsubscribe and subscribe again

Open the sliders, tap **Unsubscribe**, and confirm. The subscription disappears from Podcasts or Feeds and stops refreshing. Saved feed items and saved, downloaded, queued, bookmarked, or in-progress episodes stay on your device. Other items are removed.

Tap **Subscribe** on the open podcast preview or retained subscription to return it to your library. Later, open a retained item and tap **View podcast** or **View feed** to get back there. If nothing was kept, use Add to find the podcast or enter the address again. Re-enable notifications and automatic downloads or queueing if you want them.

### Feed refresh

Confirm the feed uses HTTPS and opens in a browser. For a private feed, verify its URL and authorization values in the feed settings.

If a refresh finishes with failed feeds, tap Review in the message to see the affected subscriptions. Open one to see its refresh error and try again. Other subscriptions and existing items remain available.

### Feed categories

Choose an existing category or enter a new one while adding a feed. To change it later, tap the category in feed details or open Feed settings. Clear the Category field to move a feed back to Uncategorized. Podcasts do not use categories.

To move several feeds at once, open the Feeds tab and choose Organize feeds. Rename changes every feed in a category; renaming to an existing category asks before merging them.

The Feed items tab can show one category at a time, with unread counts in the category picker. Clear your search to mark the whole category read from the Unread view.

### Playback

Confirm the device is online and the publisher's media URL is still available. Retry the episode after changing networks.

Episodes are marked New until they have saved listening progress, In progress while unfinished, and Played after completion or Mark played. Replaying a finished episode puts it back In progress once you have a saved position to resume from. Position is saved every 15 seconds and when playback is paused, changed, or closed. The last unfinished audio returns paused in the footer when you reopen trickle. Clearing Up next keeps it available to resume; removing it from your library removes it from the player.

To change the order in **Up next**, drag an episode by its handle. Swipe left and confirm to remove one episode. **Clear all** stops playback and empties the queue.

After a system interruption, audio can resume if the system allows it and you haven't paused it or switched to something else. Unplugging headphones pauses playback until you press Play again.

Open Podcasts, choose Episodes, then In progress to find unfinished episodes, including those kept after unsubscribing. Removing an unsaved video item also closes its player; saved items remain available after unsubscribing.

If a completed download is missing or unusable, trickle tries the publisher’s stream. Use Retry download to get a new offline copy. Streaming playlists require a connection and can’t be downloaded.

If the operating system stops an episode that was still playing, trickle tries once to restore the audio session and continue. If it still cannot play, the player leaves the loading state and shows Retry.

### Reading and sharing

Web links from both public and private feeds open in reader view when trickle can find the article text. Tap the reader icon to switch between the article and the live web page. If the icon is disabled, use the live page. The **Remote images** setting controls images in reader view. The publisher controls images and scripts on the live page.

Use **Back** to return to your list. After following a link, use **Previous page** and **Next page** at the bottom to move between pages. **Share link** shares the current page’s URL. **Save** and **Mark read** always apply to the original feed item. On narrow screens or at larger text sizes, look for these actions in the menu at the top right.

If a page asks you to sign in, open the article menu and choose **View feed content**. This option appears when the feed includes text, which may be a summary or the full article. Tap **Return to page** to resume browsing.

If the original page fails to load, trickle shows an **Offline copy** when available. Otherwise it shows any text or summary from the feed. Tap **Retry loading page** or **Try again** to reload the page. You can also choose **Open in browser**.

To keep an article for offline reading, open it in reader view while online and tap **Save**. You can also save it first and open it later while connected. Saving alone does not download the page. Some pages can’t be copied, and images may need a connection. Unsaving releases the saved copy. A temporary copy may still be available until the cache is cleared. If the article link or private access changes, open the article online again to refresh the copy. Offline copies stay on this device and aren’t included in ZIP backups.

If a feed uses a saved password or bearer token, trickle tries that sign-in for articles on the same secure site. If the site denies access or trickle recognizes a private access link, it shows any available feed text and offers **Open in browser**. The website may ask you to sign in separately. To reconnect a feed after a restore, choose **Update private access** in feed settings.

Article and episode sharing is disabled for private feeds, recognized access links and items without a public link. Nostr posts and items without a web link use stored content.

### Video feeds

Use Add YouTube feed to add a public channel, playlist, or YouTube Atom feed. Private and members-only feeds are not supported.

Video items use Opened and Unopened instead of Watched: opening an item does not mean you finished watching it. Unopened videos count toward the Feeds badge. The item menu can change this status manually.

Video requires a network connection. Public YouTube videos play without ads when supported. If that player fails, trickle tries the official source. If neither works, choose Try again or Open original. Minimize the player to keep watching while using trickle.

Use the Picture in Picture button on a supported device to keep video and audio playing outside trickle or when the screen is locked. Closing or restoring Picture in Picture while trickle is visible returns the video to the minimized player. Closing it while trickle is in the background ends playback. Without Picture in Picture, hiding trickle pauses video. Podcast audio continues normally in the background.

### Nostr profile feeds

Paste an `npub`, `nprofile`, or `nostr:` profile address into Add feed. trickle shows verified original posts from a small set of secure relays. It skips replies and reposts. On busy profiles, trickle looks further back for up to 200 original posts per relay. Each refresh limits how much it downloads, so it may leave gaps in a profile’s history.

Posts can contain text, Markdown articles, content warnings, images, audio, and direct video. An edited article keeps its original publication date. For posts with a content warning, lists and search results show the warning instead of a preview. Open the post and tap **Show content** to read it. Audio uses the native player and saves progress. Relay and media availability remain controlled by their respective operators; retry the feed or attachment if one is temporarily unavailable.

### Background refresh or downloads

Allow background activity for trickle in system settings. The selected interval applies to each subscription from its last refresh. Work is time-bounded; subscriptions that do not fit remain eligible for the next opportunity. Android battery restrictions and iOS Low Power Mode can delay operating-system scheduled work.

If you update a private podcast’s sign-in while a download is paused, **Resume download** starts it again with the new sign-in. If an interrupted download can’t resume after an app update, use **Retry download**. Completed downloads stay available.

### Notifications

Enable notifications for trickle in system settings, then enable notifications for the individual feed inside trickle.

### Transcripts

Open Transcript in Now playing. When several transcripts are available, Automatic tries another source if the first fails. You can also choose a language and format, then search that transcript. Timed VTT, SRT, and Podcasting 2.0 JSON segments can be tapped to seek; plain-text transcripts remain selectable but cannot seek without publisher timing.

Updating a podcast’s private access clears cached transcripts and chapters. Reopen them while connected to fetch fresh copies. Downloaded episodes stay on your device.

### Storage

Open Downloads to see the number of downloads and their stored size. Its menu can remove played downloads or all downloads. Downloads marked Keep are excluded from played-only and automatic cleanup. If you manually download an episode you already played, trickle keeps it by default. Choose Allow automatic removal to let the cleanup timing in Settings apply again.

## Backup and migration

Settings can import and export standard OPML files. Before importing, choose Podcasts, Feeds, or Mixed subscriptions. Use Podcasts for a podcast-player export; mixed files use saved types when available and detect the rest. If you leave Settings during an import, return and tap Import OPML to see its progress. Your original selection stays in effect until the import finishes. Export offers podcasts, feeds, or all compatible subscriptions. trickle exports preserve subscription types and store feed categories as OPML folders. Portable URLs with embedded tokens are included; feeds that require separate authorization headers are skipped. Nostr profiles are stored only in trickle backups because OPML does not support them.

You can also share a feed, website, podcast RSS, YouTube, `npub`, or `nprofile` address to trickle from another app. On iOS, open trickle after sharing. Review or edit the address in Add feed before subscribing.

If a public feed permanently moves, refreshing it can update the address without losing saved items or listening progress. A backup of the same subscription won’t roll back a newer address. trickle keeps private and temporary addresses unchanged and doesn’t combine two existing subscriptions automatically.

The local ZIP backup includes subscriptions, Nostr profiles and deletions, articles, episode transcript links and cached text, playback and reading state, queues, bookmarks, and settings. Private feeds that use Basic or Bearer sign-in restore with their items, progress, queue entries, and bookmarks. To refresh them on a new device, open the feed’s settings, choose **Update private access**, and enter the feed URL and sign-in details. Downloaded media stays on the original device.

New backups support up to 2 GiB of expanded data and are split into smaller chunks to keep large libraries manageable. Version 3 chunked backups remain supported. Version 1 and 2 backups retain their original 50 MiB expanded-data limit. If an older backup exceeds that limit, export a new one from an updated copy of trickle. Keep the ZIP intact; removing a chunk makes it incomplete.

On startup, trickle checks for duplicate episodes and articles created by earlier restores when a feed supplied fractional publication times without item IDs. It combines matching items within the same subscription, keeping saved items, bookmarks, the latest listening progress, and the earliest position in Up next. If private media links are unavailable, trickle retries the check on a later launch.

Restore accepts only trickle ZIP backups and merges them into your library. While the backup is applied, podcast playback pauses and Up next edits wait until the queue reloads. Restored episodes are appended after existing Up next entries, including episodes added in the background. An old queue entry is skipped if the episode was marked played more recently on this device and is no longer queued. Restore keeps the more recent playback progress and settings, and keeps the read or unread status of articles already on this device. Saved items and bookmarks merge without duplicates. An invalid or unsupported archive is rejected without changing existing data. Canceling the picker makes no changes. If a restore is already running, tapping Restore local backup again rejoins that operation.

For backups made with separate feed preference timestamps, an ordinary refresh does not override newer feed settings or subscription choices. After you unsubscribe, restoring an older backup on the same device won’t resubscribe you or bring back untouched items. You can still recover saved articles and episodes, unfinished listening, queued episodes, and bookmarks. If two libraries have already merged the same subscription, later restores from that source recognize a change to its public URL. Private feeds that can be opened with just their URL restore with private access on a new device. Keep any backup that includes those URLs somewhere safe. Backups don’t carry separate passwords or authorization headers.

## Project

- GitHub: [therealparmesh/trickle](https://github.com/therealparmesh/trickle)
