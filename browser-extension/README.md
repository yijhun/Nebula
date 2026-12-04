# Add to Nebula

One click on a paper's web page (journal, arXiv, ADS) adds it to the Nebula
paper library (PAPER-LIBRARY.md §8.7). The page's DOI, arXiv id or ADS bibcode
is read from its citation metadata or URL and sent to Nebula as
`nebula://add?id=…&url=…&title=…`; Nebula's Add sheet looks it up in ADS and
shows what will be added. With no identifier on the page, Nebula searches ADS
by the page title. Nothing is sent anywhere else.

## Chrome

1. Open `chrome://extensions` and turn on Developer mode.
2. Load unpacked → choose this folder's `chrome/`.
3. On a paper's page, press the toolbar button or ⌥⇧N. Chrome asks once
   whether to open Nebula.

## Safari and other browsers

Nebula's Add sheet → "Add from the browser…" → "Copy bookmarklet". Make a
bookmark and replace its address with the copied text. `bookmarklet.txt` holds
the same text.

## Development

- `chrome/find.js` finds the identifier; `chrome/send.js` opens the link.
- `node test/find.test.mjs` checks typical pages and that Nebula's copy of the
  bookmarklet (`apple/Notepro/Reader/Bookmarklet.swift`) matches.
- After changing `find.js`: `node make-bookmarklet.mjs > bookmarklet.txt`,
  then update `Bookmarklet.swift` with the same text.
