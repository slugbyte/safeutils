# Changelog

## ii 0.2.0 -- 26.12.04 13:38

add --changelog

ii stands for "install it". The name is now in --help and the README.

Releases now keep a CHANGELOG.md next to ii.zon:

- --release requires --changelog, a markdown overview of the release, next to the short --desc
- each release inserts an entry (heading, desc, changelog) above the newest one and commits it together with ii.re.zon
- hand edits to CHANGELOG.md are kept; ii only inserts
- the changelog text is also the body of the release commit and tag messages
- a failed release restores CHANGELOG.md, and an ignored CHANGELOG.md stops the release before anything is committed

### What to do differently

Every --release now needs --changelog.
