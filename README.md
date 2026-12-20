# Readwise Reader for KOReader

A KOReader plugin that puts your [Readwise Reader](https://readwise.io/read) library on a jailbroken Kindle (or any device running KOReader). It does these things:

- **Downloads** documents from Inbox / Later / Shortlist (and Archive, if you turn it on) for offline reading. Articles become clean HTML files with their images, and Readwise's preview image becomes the cover you see in the file browser. PDFs and EPUBs are downloaded as the original files.
- **Archives or moves** documents in Readwise from the Kindle.
- **Syncs reading progress** both ways. When you open an article, it resumes where you left off in Reader. When you close it, your Kindle position is sent back.
- **Adds KOReader collections** for each location ("Readwise · Later") and each Readwise tag ("Readwise · #news"), kept in the same order as Readwise.
- **Sends highlights and notes** you make in KOReader to Readwise. They're attached to the Reader document when the text matches exactly; otherwise they go in as normal Readwise highlights.

Anything you do offline is queued and sent the next time you're online.

> This is an unofficial, community plugin. It isn't made by or affiliated with Readwise. It uses Readwise's public API with your own access token.

## Install

1. Download `readwise-koplugin.zip` from the [latest release](../../releases/latest) and unzip it.
2. Connect the Kindle over USB.
3. Copy the `readwise.koplugin` folder to `koreader/plugins/` on the Kindle, so you end up with `/mnt/us/koreader/plugins/readwise.koplugin/main.lua`.
4. Eject the Kindle, then restart KOReader (top menu › ⚙ Tools › Exit › Restart KOReader).

## Set up

1. Get your access token at <https://readwise.io/access_token>.
2. Give it to the plugin, either way:
   - **Over USB (easiest):** make a plain text file named `readwise_token.txt` that contains only the token, and copy it to the top level of the Kindle drive (next to the `koreader` folder) or into the `koreader` folder. Eject the Kindle and start KOReader. The plugin saves the token, deletes the file, and shows "Readwise access token imported". If the file doesn't contain a valid token, you'll see a warning and the file is left in place so you can fix it.
   - **On the Kindle:** open the top menu › **Tools** (🛠) › **Readwise Reader** › **Settings** › **Access token**, type the token, and tap **Save**. It checks the connection right away.
3. Optional: under **Locations to download**, choose which queues to keep on the device. The default is Inbox, Later and Shortlist.

## Use

All of these are under Tools › **Readwise Reader**:

| Item | What it does |
|---|---|
| **Sync now** | Sends queued changes, then downloads the newest documents (100 per location by default) from the chosen locations. Documents you archived elsewhere are removed from the Kindle. |
| **Browse › Inbox / Later / Shortlist / Archive** | Lists the documents in that location (progress %, ⬇ = not downloaded yet). Tap to open, downloading it first if needed. Long-press to archive, move or delete the local copy. |
| **Current document** | While reading: Archive, Move to Later/Shortlist/Inbox, or send progress and highlights now. |
| **Open Readwise folder** | Opens the download folder in the file browser. |

## Quicker access

**Put Readwise Reader at the top of the Tools menu.** By default KOReader adds it at the end of Tools (page 2). To move it to the top, copy the two files in [`extras/`](extras) to `koreader/settings/` on the Kindle:

- `extras/reader_menu_order.lua` → `koreader/settings/reader_menu_order.lua` (menu while reading)
- `extras/filemanager_menu_order.lua` → `koreader/settings/filemanager_menu_order.lua` (menu in the file browser)

Then restart KOReader. These files only change the order of the Tools menu. If you already have your own menu order files, add `"readwise",` at the top of their `tools = { ... }` list instead.

**Use a gesture.** The plugin adds these actions under Settings › Taps and gestures › Gesture manager (pick a gesture, then look under General / Reader):

- Readwise: sync now
- Readwise: browse Inbox / Later / Shortlist / Archive
- Readwise: archive current document (while reading)

For example, a two-finger swipe down for **Readwise: browse Later** opens your Later list from anywhere. To put several on one gesture, choose them together and turn on "Show as quick menu".

### Settings

- **Documents per location**: Newest 25 / 50 / 100 (default) / 200 / All. Each sync keeps the newest N documents of each location on the Kindle. Older copies you haven't opened or started are removed; anything you've opened in KOReader or have progress on in Readwise is kept. Older documents still appear in Browse (which lists up to the newest 200) and download when you tap them.
- **Download PDFs and EPUBs**: on by default.
- **Archive in Readwise when marked finished**: on by default. When you mark a document "Finished" (at the end of the book, or from the book status screen), it's archived in Readwise.
- **Delete local copy when archived**: on by default. Archived documents are removed from the Kindle on the next sync. The open document is never deleted.
- **Send progress and highlights on close**: on by default. If Wi-Fi is already on, changes are sent when you close a document; otherwise they wait for the next sync.
- **Images › Download images**: on by default. Images are saved next to the articles in a hidden `.images` folder. Articles already on the Kindle get their images at the next sync, unless you've opened them in KOReader (rewriting them would move your highlights and position). Adding images to existing articles is limited to 5 minutes per sync; the rest are done at the following sync.
- **Images › Covers from Readwise**: on by default. Each article gets a KOReader cover made from its Readwise preview image, with the site name and title underneath (grayscale on e-ink screens), shown in the file browser and collections when you use a view with covers (top menu › file cabinet › Display mode). Articles without a usable preview image, and emails and newsletters (unless their images are on), get a placeholder instead: a block of gray (color on color screens) with the site's first letter, and the same title underneath. A placeholder is replaced if Readwise gets an image for the article later. A cover you chose yourself is never replaced, and if you remove a cover it isn't added again. PDFs and EPUBs keep their own covers.
- **Images › Also in emails and newsletters**: off by default. Newsletter images often include trackers that tell the sender when you opened the email, so they're only downloaded (images and covers) if you turn this on.
- **KOReader collections**: a collection for each location and for each tag, both on by default. Open them from the top menu › ☰ › **Collections**. They're updated after every sync and every archive or move. Collections you made yourself are never changed, and turning these options off removes the plugin's collections.
- **Download folder**: defaults to `<home folder>/Readwise`.
- **Re-download everything on next sync**: makes the next sync check every document again.

## Notes and limits

- Images: at most 60 images and 10 MB per article, 3 MB per image, and 4.5 megapixels per image, so the Kindle can open them. Icons and tracking pixels are skipped. Images that can't be downloaded are left out.
- Collections can't mirror Reader's Home screen sections: the Readwise API doesn't expose saved views or the Home screen layout. Tags are the closest thing, so if a Home section is based on a tag, its "#tag" collection holds the same documents.
- Readwise tags are case-sensitive, so "AI" and "ai" become two collections.
- Readwise doesn't accept progress for PDFs, so PDF progress stays on the device.
- Videos, and other items with no text, can't be downloaded.
- Readwise allows about 20 list requests a minute. If you hit that limit, the plugin waits and retries, so a sync with "All" documents per location (or Archive on) can take a long time. A library of about 2,000 documents is roughly 130 MB as HTML, plus images (about 1 MB per article).
- Highlights are sent once. Editing a highlight's note after it has been sent doesn't update it in Readwise.
- Settings, the document index and the offline queue are stored in `koreader/settings/readwise.lua`.

## Files

| File | Purpose |
|---|---|
| `main.lua` | Menus, browsing, reader hooks (resume position, progress/highlights on close) |
| `readwisesync.lua` | Sync engine: download, offline queue, highlight push (no UI code) |
| `readwiseapi.lua` | Readwise Reader v3 / Readwise v2 HTTP client with rate-limit retry |
| `readwiselibrary.lua` | Persistent settings, document index and queue |
| `readwisehtml.lua` | Builds clean HTML files from Reader content |
| `readwiseimages.lua` | Downloads article images and points the HTML at the local copies |
| `readwisecollections.lua` | Keeps the "Readwise · …" KOReader collections up to date |

## Development

The sync engine, API client and storage have no UI code, so they can be tested off-device with plain LuaJIT:

```bash
luajit tests/run.lua readwise.koplugin /tmp/readwise-test-out
```

The tests use a fake Readwise server; they don't need a token or network access.

## License

MIT. See [LICENSE](LICENSE).
