# Changelog

## ii 0.2.1 -- 26.12.04 22:24

> changelog is bullets only, desc as a quote

- Entries are now "## <target> <version> -- <date>", then "> <desc>", then the bullets
- --changelog must be a list of "- " bullets; continue a bullet on a line indented by two spaces
- Headings, paragraphs, and blank lines in --changelog are refused
- --changelog values may start with "- "; only "--" (a missing value) is refused
- Help says --desc is the commit subject and --changelog a complete but concise list

## ii 0.2.0 -- 26.12.04 13:38

> add --changelog

- ii stands for "install it", now said in --help and the README
- --release requires --changelog: a concise list of "- " bullets, one per change
- Each release adds an entry to CHANGELOG.md (next to ii.zon) and commits it with ii.re.zon
- The changelog bullets are also the release commit and tag message body
- Hand edits to CHANGELOG.md are kept, ii only inserts new entries
- A failed release restores CHANGELOG.md, an ignored CHANGELOG.md stops the release
