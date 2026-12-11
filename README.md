# Quire

A fast, native ebook library and reader for Apple Silicon Macs, built to be run by your AI as well as by you.

Quire opens a 10,000-book library instantly and reads EPUB, PDF, MOBI, AZW3 and CBZ. Your library lives on your Mac:
no account, no cloud.

## MCP: your library, in your AI's hands

Quire includes a local [Model Context Protocol](https://modelcontextprotocol.io) server. Turn it on from the MCP
button in the sidebar, copy the command for your agent, and ask in plain words:

- "What was the series where a boy gets whisked away by a wizard and his aunt?"
- "Some authors are written 'Last, First'. Fix them all, and show me the changes first."
- "Set the series and book numbers for everything by this author, in publication order."
- "Find the books without a cover and add one."
- "Make a collection of the Agatha Christie books I haven't read yet."

Agents can search titles, authors, series, tags and descriptions; read full book details and reading progress; edit
metadata and tags on up to 500 books at once (with a dry-run preview); manage collections; and set covers. They can't
delete books. The server listens on `127.0.0.1` only, refuses browser origins, and requires an access key that you
can replace at any time.

Works with Claude Code, Antigravity, Gemini CLI, Cursor and any other MCP client that speaks Streamable HTTP.

## Repository layout

| Path | What |
|---|---|
| `App/` | The Mac app (SwiftUI), generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen) from `project.yml` |
| `Packages/LibraryCore/` | Database, import (EPUB, PDF, MOBI/AZW3, CBZ), queries, metadata lookup, MCP server |
| `Packages/ReaderKit/` | The reader: WKWebView for reflowable books, PDFKit for PDFs |

`CLAUDE.md` holds the architecture decisions and project rules.

## Building

Requirements: an Apple Silicon Mac, macOS 26, Xcode 26, XcodeGen (`brew install xcodegen`).

```bash
cd App && xcodegen generate && open Quire.xcodeproj
```

Set your own development team in Xcode (or in `App/project.yml`) to sign and run it.

Tests:

```bash
cd Packages/LibraryCore && swift test
cd Packages/ReaderKit && swift test
```

## License

Quire is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as
published by the Free Software Foundation, either version 2 of the License, or (at your option) any later version.
See [LICENSE](LICENSE).
