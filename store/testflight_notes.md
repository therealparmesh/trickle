# TestFlight Notes

## What's new

Scroll Home and try Search and Settings. Scroll down in Podcasts, Feeds, or Saved, switch tabs and return to the same row.

Open a feed or podcast and tap the sliders. Change its URL, then check your saved items and playback progress. Try a duplicate URL and a broken address. Both should leave the original subscription intact. Unsubscribe in settings, open a retained item, and use View feed or View podcast to subscribe again.

Upgrade with an existing library, then restore the same backup twice and refresh. Check that each episode and article appears once and that downloads, listening progress, bookmarks, saved articles, and the order of Up next survive.

Subscribe to the same podcast independently on two devices. Restore a backup from the first on the second, change the public URL on the first, then repeat the transfer. Check for one podcast and one copy of each episode.

Change a podcast URL to a private address, then restore a backup from before the move. Confirm the podcast appears once and keeps its private address.

Try sharing a private article and confirm the share sheet shows only its title. Finish an unsaved episode and unsubscribe with nothing else retained. Check that the episode disappears from search and restoring an older backup leaves you unsubscribed. On iPhone, try opening trickle from a cold start and returning from the background after sharing a link into it.

## What to test

Please test the combined podcast and feed flow:

- Open a PDF and verify Open PDF launches the original without a retry button. Close Now playing and confirm any selected glitch waits for the underlying screen to settle.
- Check spacing above and below Home's section actions, with populated and empty lists and at large text sizes; rows should stay aligned and readable
- Check artwork in Podcasts, podcast details, and episode lists, including existing subscriptions whose image servers use a generic binary content type
- Cold-launch trickle, use Library shortcuts to open Podcasts or Feeds, open Search or Settings, and open podcast, feed, and episode details; roughly one in four navigations should use a brief full-surface signal glitch. It must settle cleanly without persistent lines, duplicate controls, state resets, or delayed interaction; retries and background/resume must not reroll the choice
- Compare timestamps on Home, podcast and feed lists, and item details: recent items use minutes or hours followed by ago, and items at least 24 hours old use a calendar date. Older years include the year. Long bylines and large text must not hide timestamps or confuse them with podcast lengths
- Open episode details at normal and large text sizes. More actions should stay in the top-right toolbar next to Share; Play next, Download, and Save should remain reachable and wrap from the left without clipping. Confirm the menu can queue and mark episodes played or unplayed
- Enable Reduce Motion and repeat several forward and back navigations; the signal effect should be skipped while navigation and playback remain unchanged
- Swipe back from search, podcast details, episode details, and the reader on iOS; complete and cancel the gesture. Check Android system Back. The previous page should retain its position and the glitch should wait until navigation settles
- On Home, play and resume episodes directly from the shelf. Check the podcast name, date, duration, and episode actions menu. Loading and buffering must not briefly appear as Paused, and Pause must stay visible while playing audio buffers. Reading or playing an item must not remove it from Home. Library should have six shortcuts, with cyan podcast actions and magenta feed actions. See all episodes and See all feed items should open their respective full lists and stay hidden when those sections are empty
- Open Add next to Library and check all four choices: Add podcast, Add podcast URL, Add feed, and Add YouTube feed. Dismissing the sheet or canceling a dialog should return to Home without opening another screen. The Feeds screen’s Add button offers the same feed and YouTube choices
- At accessibility text sizes, check the wider single-row episode shelf, full-width Library rows, readable count badges, scrollable Add menu, and article thumbnails above their text. At normal sizes, the shelf should have two rows and Library two columns
- After a refresh with failed feeds, tap Review, open an affected subscription, and retry it. Existing items must remain usable
- Check Podcasts' new-episode badge and Feeds' unread-item badge. Starting an episode removes it from the new count; marking an article read removes it from the unread count. Zero counts have no badge
- Search from Home and confirm results are local. Use Add podcast for Apple catalog results. Add a regular feed through Add podcast URL, then a podcast through Add feed; each should explain and use the correct collection
- Verify the Podcasts episode filters: New contains untouched episodes, In progress contains partially played episodes ordered by most recently heard, and All contains the recent combined timeline
- Unsubscribe while an episode or video is open, then immediately leave the details screen. Unfinished episodes must still appear in In progress, and queued episodes must remain in Up next. Removed items must disappear from their player, including minimized video and Picture in Picture; saved articles and their videos must remain available
- At the largest system text size, verify controls, shortcuts, the mini player, and tab navigation reflow without clipping or overlap
- During rapid refreshes, browse Home's episode shelf and the podcast, feed, saved, and download lists. Incoming rows must not interrupt a drag or fling; once scrolling stops, the visible item should stay in place. Open menus and pending row actions must remain attached to the same item. At the top, new items should appear normally. Removing an item must not leave an actionable stale row after scrolling stops
- While audio buffers or changes between playing and paused, scroll a long episode list; unrelated rows should remain stable and responsive
- Search for multiple podcasts and subscribe to more than one; only the tapped row should show progress, and the rest of the results should remain usable
- Type a lowercase podcast query, then allow autocorrect or capitalization to change only its letter case; results must remain visible without a new loading flash
- Open a podcast result and verify its description, art, dates, durations, and summaries appear before subscription and after unsubscribing
- Partially play an episode; verify lists change from New to In progress, show saved progress and Resume, then change to Played after completion
- Compare explicit episodes with one-line and wrapped titles; the E marker should remain immediately before the first title line
- Verify a failed audio source shows a clear message and Retry action; retry after restoring the network
- Play a podcast, leave trickle, lock the phone for at least 30 seconds, and confirm playback and its saved position continue. Return to trickle and verify the controls still match the native player
- Add episodes to Up next, reorder the queue, and verify it survives relaunch
- Pause an unfinished episode and relaunch; the mini player must restore it paused at the saved position without fetching audio. Resume it, then clear Up next; it should remain available in the mini player. Mark it unplayed and confirm its progress resets. Remove it from the library and confirm it no longer restores
- Let an episode finish while pressing Pause or selecting another episode; the completed item must not restart playback or replace the newer selection
- With Repeat episode enabled, let a downloaded episode loop. Then set the sleep timer to End of episode and confirm playback stops at the next end, including with an outro skip
- Update over a build with existing downloads, then go offline and play one without downloading it again
- Start one video, immediately choose another, then start a podcast; only the latest selection may remain visible or audible
- Download an episode, use it offline, and test automatic cleanup after playback. Change the retention setting during cleanup and turn off Keep for a played download that is due for removal
- Open Downloads and verify its item count and storage total, Remove played downloads keeps items marked Keep, and Remove all downloads cancels active work before clearing the list
- With several subscriptions due, confirm background refresh does not postpone unprocessed feeds
- With automatic queueing enabled, let a background refresh add episodes while Up next is open or playing; each episode should appear once after the existing queue
- Pause, resume, retry, keep, and remove downloads; only that row should show command progress
- Open an article in reader mode, change text size, close and reopen it, share it, and open it in the browser. Save the article, go offline, and verify its readable text remains available while remote media is clearly network-dependent
- Check linked articles with ordinary HTML5 markup, including omitted optional closing tags, and podcast show notes with nested lists, tables, links, and code blocks. Long articles should scroll smoothly. Disable Remote images and confirm that no article images load. Retry an unavailable page and confirm that saved or feed text remains visible
- Share a feed or website URL to trickle from Safari or another app, then open trickle if needed; verify Add feed appears with an editable address and canceling makes no subscription change
- Add a Nostr profile by `npub` and `nprofile`; verify only signed root posts appear, replies and reposts are absent, content warnings require a reveal, Markdown is readable, images keep their aspect ratio, native audio saves progress, and direct video can be minimized
- Refresh a Nostr profile while offline or while its relays are unavailable; existing verified posts must remain, the source must show a retryable failure, and a late older refresh must not replace newer content. Deleted posts must not return from an older relay response or backup. If a post removes the attachment currently playing, the video player must close
- Paste a public YouTube handle, channel, playlist, video-with-playlist, and Atom feed URL; verify each resolves correctly and does not appear in Podcasts
- Open YouTube entries from both a YouTube feed and a post attachment; both should use the same initial player path and keep any official-source fallback inside that player
- Video items should change from Unopened to Opened when opened, without claiming playback completed. Mark opened and Mark unopened should update the item and Feeds count consistently
- Minimize a video, navigate between tabs, expand it, then close and reopen it; playback should persist without reloading until closed
- Rapidly alternate Play and Pause while expanded, minimized, and buffering; Now playing must match the active video
- During Picture in Picture, verify Now playing shows the entry thumbnail; restore it and verify the live minimized player returns without reloading
- Start Picture in Picture, lock the phone without closing the system window, wait at least 15 seconds, and verify audio and playback position continue before and after unlocking
- Try Picture in Picture on a video or device where it is unavailable; the request should end with a clear message and immediately restore usable controls
- With trickle visible, close Picture in Picture with its system X; the same live video and timestamp must continue in the minimized player
- With trickle backgrounded or locked, close Picture in Picture with its system X; playback and the stored video session must end
- With VoiceOver or TalkBack on the minimized video, verify only the visible expand, play or pause, and close controls are reachable; controls inside the compact page preview must not receive focus
- Close the in-app Now playing bar with its X; it must discard the player so reopening starts fresh
- Background, lock, restore, and fully exit from expanded, minimized, and Picture in Picture video; only Picture in Picture may continue and none may crash
- Check square podcast art and landscape article and video previews; images should crop without stretching
- Compare source artwork in Feeds and source details, including YouTube channels and playlists without a source image. A recent item image should appear in both. Check item images in Home, Feed items, Saved, and source timelines; a failed item image should fall back to source artwork. Content-warning images must not appear as source artwork, and disabling Remote images must suppress image loading and previews
- Fail the initial video page and verify the same player loads the official source URL without opening a second player
- Block both playback sources or go offline and verify Try again and Open original remain available
- Open the OPML importer and select a standard `.opml` or `.xml` file; verify UTF-8 and UTF-16 files import, including large podcast lists
- Import a public podcast through OPML and search for it; its catalog row should show Subscribed. A private URL or different authentication must remain a separate subscription, even if its title matches
- Import a podcast feed containing an announcement without audio; confirm the subscription appears only in Podcasts and does not create an article
- Assign categories while adding RSS, YouTube, and Nostr sources; verify the field suggests previous categories case-insensitively and accepts a new category. Change a category from the source page, then use the Feeds tab > Organize feeds to move several sources at once. Rename a category and verify every matching source moves together; merging into an existing category must ask first. In Feed items, verify category unread counts, choose a category, search and sort it, then mark it read. Podcasts must not offer categories, and clearing the field returns a source to Uncategorized
- During refresh, OPML import, or local backup restore, confirm the active row reports progress, Settings remains usable, and Back works immediately
- During an active import, reopen Settings and tap Import OPML; it should rejoin the operation rather than open another picker
- Import and export each OPML scope: Podcasts, Feeds, and All subscriptions. Reimport a mixed export and verify each source appears once in the correct collection with its category. Empty podcast feeds must remain podcasts on refresh
- In a podcast and a feed, search with different capitalization, switch filters, change newest/oldest sorting, load another page, and verify the list and count stay consistent without a full-screen loading flash
- On an episode with multiple transcripts, choose a language and format. Switch back to Automatic and check that it tries another source if the first fails. Search a timed VTT, SRT, or JSON transcript and tap a result to seek. Plain text should remain searchable and selectable without a seek button
- Export and restore a local backup; verify Nostr profiles, post attachments, saved articles, audio progress, queue entries, bookmarks, settings, and tokenized private feed URLs survive, while sign-in headers and downloaded files are absent. While a restore is active, leave and reopen Settings, tap Restore local backup again, and confirm it rejoins the same restore without another picker or duplicate data
- Check a large library backup with more than 50 MiB of expanded data, reader text-size settings, and cached article bodies. Older version 1 and 2 backups should still restore. An incomplete or damaged ZIP must fail without changing the library
- Lock the screen during playback and verify system media controls
- Interrupt playback or disconnect headphones and confirm playback pauses appropriately
- Try large system text and VoiceOver or TalkBack on the primary views
- Cold-launch the app with an empty library and an existing library, including a restored Now playing item. The logo should stay centered on the dark background until Home appears. If that navigation was selected for a glitch, the effect should wait until the page is visible and the app is active. Backgrounding and returning must not trigger an effect that was skipped or already finished. Repeat offline and with Reduce Motion enabled; reduced motion must suppress the effect

Report the device model, OS version, network state, and affected feed or episode. Never include private-feed credentials or complete private-feed URLs.
