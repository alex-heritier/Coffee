# CoffeeReader

A book reader as plain as macOS Notes: a list on the left, the open book on the right, and
your place always kept. Reads EPUB, PDF, and plain text. No accounts, stores, or settings.

```sh
npm run run:coffeereader    # from the repository root
```

Add books with **+**, by dropping files on the list, or with Finder's Open With. The book you
read last sits at the top and opens at launch.

| Action | Shortcut |
| --- | --- |
| Add books | Command-O |
| Find in book, find next | Command-F, Command-G |
| Next, previous chapter (page in a PDF) | Command-], Command-[ |
| Page through, crossing chapters (EPUB and text) | Space, Shift-Space, arrows left and right |
| Larger, smaller, actual size | Command-=, Command--, Command-0 |
| Delete the open book | Command-Delete |

## Behavior

- Adding a book copies it into `~/Library/Application Support/CoffeeReader`; the original is
  never touched. `COFFEEREADER_HOME` overrides the location. Deleting moves the copy to the Trash.
- Adding a file whose contents are already in the library opens the existing book.
- If `library.json` cannot be read, the app says so and quits instead of overwriting it.
- EPUB scripts and remote resources are blocked. Web links open in the default browser.
- DRM-protected and ZIP64 EPUBs are not supported.
- PDFs reopen at the last page, not the exact scroll position within it.

## Build and test

```sh
sh CoffeeReader/build.sh    # universal bundle in CoffeeReader/build
sh CoffeeReader/test.sh     # end-to-end checks with generated books
```

Requires macOS 13 or later and the Xcode Command Line Tools. Set `CODESIGN_ID` to sign with a
real identity; the default is ad hoc.

## Layout

```text
src/webbook.swift   # EPUB, ZIP, and plain text parsing
src/library.swift   # imported files, reading positions, library.json
src/readers.swift   # WebKit and PDFKit reading views
src/app.swift       # window, list, toolbar, menus
test/main.swift     # end-to-end checks
```
