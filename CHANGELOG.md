# Changelog

## ii 0.2.0 -- 26.12.04 13:38

> add --changelog

- ii stands for "install it", now said in --help and the README
- --release requires --changelog: a concise list of "- " bullets, one per change
- Each release adds an entry to CHANGELOG.md (next to ii.zon) and commits it with ii.re.zon
- The changelog bullets are also the release commit and tag message body
- Hand edits to CHANGELOG.md are kept, ii only inserts new entries
- A failed release restores CHANGELOG.md, an ignored CHANGELOG.md stops the release
