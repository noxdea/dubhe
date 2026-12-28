# Changelog

## [Unreleased]

- Resolve relative links in an entry from the `xml:base` that its feed declares.
- Find the feed of a page that sets another base for its addresses with `<base href>`.
- Reject an address without a host, such as `https:///feed`. It connected to this computer.

## 0.1.2 — 2026-12-28

- Parse Markdown with Beid. Tables, task lists, footnotes, reference links, bare addresses, hard line breaks, indented code,
  underlined headings, and nested structures now follow CommonMark and GFM.
- Show raw HTML inside Markdown, cleaned by the same policy as HTML documents, instead of its source.
- Take the title of a Markdown document from its front matter, and ignore `#` comments in code.
- Refresh feeds from up to eight servers at once, and one feed at a time from each server. Set `concurrency:` to change it;
  a fetcher of your own runs one request at a time unless you do.
- Wait as long as `Retry-After` asks when a server answers 429 or 503.
- Number the text of long lists in linear time, follow the `value` of a list item, and align tables with Japanese text in `Render.call`.

## 0.1.1 — 2026-12-24

- Add `Feeds#subscribe`, which finds the feed behind a web page address and takes its title.
- Add `Feeds#entries(subscription:)`, `Feeds#unread_counts`, and `Feeds#update` for titles and groups.
- Add `Feeds#fetch_article`, which reads the full article for an entry of a feed that carries only summaries.
- Join the wrapped lines of `format=flowed` mail when Ukdah provides `Message#text`.
- Add `Feeds#prune` and `Feeds#remove(id, entries: true)`, which delete stored entries, and
  `Store#delete_entries`.
- Keep a subscription title that a person or an OPML file chose, instead of replacing it at each refresh.
- Match every word of a search in any order, keep quoted phrases together, search tags, and ignore HTML markup.
- List stored entries in less than half the time.
- Return only the entries of an unchanged feed from `Feeds#refresh`, not those of all feeds.
- Format Markdown lists, quotes, rules, emphasis, inline code, links, and images.
- Add `links: true` to `Render.call`, which prints the address after each link, and render image descriptions and list numbers.
- Set `parent_id` on mail replies whose parent is in the same mailbox.
- Keep read and starred state independent, and keep tags when either changes.
- Keep the base URL, attachments, and blocked image count of a stored body.
- Read index files incrementally, and do not append or rewrite unchanged data.
- Stop a download at the size limit, and report TLS, protocol, and URL failures as `Dubhe::Error`.
- Report a page that is not a feed as a refresh failure, and clear `last_errors` after a success.
- Keep the whole feed entry instead of extracting an article from it.
- Resolve feed links against the address after redirects, and keep OPML groups when Iklil provides them.
- Keep an unreadable subscription file as `sources.jsonc.bak`.
- Find documents below hidden directories and names with glob characters, skip links out of the root, and hide removed files.
- Recognize mbox files without an extension, and match `cid:` references exactly and within a size limit.
- Collapse layout whitespace in plain-text rendering, and do not decode entities twice.

## 0.1.0 — 2026-09-21

- Initial release.
