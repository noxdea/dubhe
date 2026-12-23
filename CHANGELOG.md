# Changelog

## Unreleased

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
