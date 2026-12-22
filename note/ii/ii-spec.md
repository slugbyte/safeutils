# ii
> created: 2026-12-02, redesigned: 2026-12-03

> Changed by `note/ii/ii-app-spec.md` (2026-12-05): ii only releases (no dev
> builds, `.dev`, `--dev`, or `II_VARIANT`), `ii.zon` is `.spec = 2`, a
> target can install more than its bin with `.install`, and the store keeps
> `builds/<name>/<id>/<n>` with `installed.zon` at `.spec = 2`. Where the two
> notes differ, that one is current; the sections below that still mention
> dev builds describe the design before it.

## Summary

A safeutils executable, `ii` ("install it"), that builds the Zig, Rust, and other CLIs in a
repo and installs them into `~/.local/bin` without losing the previous version.

- One repo can define many CLI targets. Each target has its own version,
  description, and date.
- Each target has `dev`, `release`, and `test` commands.
- A release writes its metadata (version, desc, date) to a checked-in file,
  adds an entry to `CHANGELOG.md`, commits and tags both, then builds. The commit id baked into the binary is the
  commit that set its version.
- Installs only ever come from a release (built from its tag) or are dev
  builds installed as `<name>-dev`. Never from whatever happens to be checked
  out.
- Installed files are plain copies. ii keeps every installed build (the last
  5 per name) with its sha256, so it knows which files it put there and
  `--undo` can go back. A file ii did not install is never replaced without
  `--trash` or `--backup`.

`ii` and `zig build` are separate tools: build.zig never reads ii's files, it
only takes the `-Dii-*` options ii passes.

Scope: CLIs only. Apps (.app bundles, .desktop files, icons) come later.

## CLI

```
ii                          List targets: last release and what is installed.
ii <target>..               The same list, for the named targets only.
ii <target>.. --release --desc "x" --changelog "longer text"
                            Check build and test, commit, tag, build, install.
                            One commit per target. --desc and --changelog are
                            required; the version is --patch unless --major,
                            --minor, or --set-version 1.2.3 is given. ii never
                            prompts.
ii <target>.. --install     Install the release recorded in ii.re.zon, built
                            from its tag in a temporary worktree (or reused from
                            the store).
ii <target>.. --undo        Put back the previously installed version.
ii <target>.. --history     List the installed versions, newest first.
ii --list                   List everything ii has installed, from every repo.

  --no-check    With --release: skip the check build and tests.
  --force       Install over a <name> that another repo's target installed.
  -t --trash    Trash a file at <name> that ii did not install.
  -b --backup   Move it to <name>.backup~ instead.
  --bin-dir     env: SAFEUTILS_II_BIN_DIR  (default ~/.local/bin)
  --store-dir   env: SAFEUTILS_II_STORE_DIR (default $XDG_DATA_HOME/ii)
  -s --silent, -v --version, -h --help
```

Actions are flags, not subcommands, so any target name works (including
`install` or `list`). This also matches the other safeutils.

## Files in the repo

Two files, so ii never rewrites anything written by hand (`std.zon`
serialization drops comments). Both start with `.spec`, the file format
version: ii refuses a file with another spec, and a future format change
migrates the old one in `parseFile`.

### `ii.zon` (written by hand, never touched by ii)

```zon
.{
    .spec = 2,
    .targets = .{
        .{
            .name = "trash",   // target name and installed bin name
            .lang = .zig,
            .release = .{ "install-trash", "-Doptimize=ReleaseSafe" },
            .@"test" = .{"test-trash"},   // .{} for none
        },
        .{
            .name = "rg2",
            .lang = .rust,
            .release = .{ "build", "--release", "--bin", "rg2" },
            .@"test" = .{"test"},
        },
    },
}
```

Every field is required except `.out`. `.@"test"` is spelled that way because
`test` is a Zig keyword.

| lang    | command run                                        | binary installed                 |
|---------|----------------------------------------------------|----------------------------------|
| `.zig`  | `zig build <args> -p <store>/out/<name>-<variant> -Dii-*` | `<prefix>/bin/<name>`     |
| `.rust` | `cargo <args> --message-format=json-render-diagnostics` | the executable cargo reports |
| `.cmd`  | `<args>` (argv as given)                           | `.out` (required, cmd only)      |

- Zig builds get their own prefix, so `zig-out` is left alone and ii knows
  exactly where the binary is. `.out` and `-p`/`--prefix` are refused.
- Cargo reports where it put each executable. ii takes the only one, or the
  one named `<name>`, or asks for `--bin`. `target/` is left alone (it holds
  cargo's incremental cache), and `--manifest-path` and workspaces just work.
- `.rust` and `.cmd` need non-empty `.dev` and `.release`.
- Target names are plain (letters, digits, `.`, `_`, `-`) and unique.

`ii.zon` is found by walking up from the cwd, stopping at the git repo root,
so an unrelated parent's `ii.zon` is never used. Builds run from the `ii.zon`
dir.

### `ii.re.zon` (written only by ii)

```zon
.{
    .spec = 1,
    .releases = .{
        .{ .name = "trash", .version = "0.4.1", .desc = "macOS trash parity", .date = "26.12.02 09:34" },
    },
}
```

The date is set when the release is made, not when it is built, so
rebuilding the release gives the same stamp. Duplicate names are refused.

### `CHANGELOG.md` (ii inserts, people may edit)

One per repo, next to `ii.zon`, newest entry first. Each release adds:

```md
## <target> <version> -- <date>

> <desc>

- <--changelog bullets>
```

A missing file is created with a `# Changelog` title. Otherwise the entry is
inserted above the first line starting with `## ` (or appended when there is
none), and everything else is kept byte for byte. `--changelog` is normalized
(CRLF to LF, trailing whitespace and outer blank lines trimmed) and must be
a concise list of `- ` bullets (continuations indented by two spaces), no
headings or blank lines. Details in
`note/ii/ii-changelog-spec.md`.

### Version lives only in `ii.re.zon`

ii never edits `build.zig.zon` or `Cargo.toml`. Builds get the version from ii.

## Passing the stamp to the build

| value   | dev build / dev install            | release / install       |
|---------|------------------------------------|-------------------------|
| target  | the target's name                  | the target's name       |
| version | from `ii.re.zon`, or `0.0.0`       | from `ii.re.zon`        |
| desc    | `dev`                              | from `ii.re.zon`        |
| date    | now                                | from `ii.re.zon`        |
| commit  | `git rev-parse HEAD`               | the release commit      |
| dirty   | uncommitted changes                | always false            |

- **Zig:** as `-Dii-target -Dii-version -Dii-desc -Dii-date -Dii-commit
  -Dii-dirty`, to builds and tests. `-D` options are part of zig's configure
  cache key, so build.zig reads nothing else (no git, clock, env, or files)
  and a plain `zig build` stays cached and stamps `0.0.0 dev (dev) 'dev'`.
  build.zig must declare the six options (zig refuses unknown ones), stamp
  version, desc, and date only into the exe named by `ii-target`, and have a
  build step and a test step per target. `ii --help` has the full checklist
  and a snippet; safeutils does it in `src/build/BuildConfig.zig`.
- **Rust and cmd:** as env vars `II_TARGET II_VERSION II_DESC II_DATE
  II_COMMIT II_DIRTY II_VARIANT`. Rust reads them with `option_env!`, and
  cargo rebuilds when they change. Print `II_VERSION`, not
  `CARGO_PKG_VERSION`.

## Release flow (`ii <target>.. --release`)

1. **Preflight:** a git repo with a commit, a fully clean working tree,
   `ii.re.zon` and `CHANGELOG.md` not ignored, every target listed once, and the install checks
   (owner, bin dir, a file ii did not install) pass, so a release never gets
   committed only to fail at install. A detached HEAD is a warning.
2. **Plan:** for each target, show the last release and work out the version
   from the flags: `--patch` (the default), `--minor`, or `--major` bump it,
   and a bump gives `0.1.0` for a first release; `--set-version` must be
   greater than the last release. The desc comes from the required `--desc`.
   ii never prompts or reads stdin. Versions are `MAJOR.MINOR.PATCH` without
   leading zeros. Every target is planned up front, then an existing
   `<target>-v<version>` tag stops everything.
3. For each target, in order:
   1. **Check build** (skipped by `--no-check`): build the release with commit
      `pending`, run `.@"test"`, and make sure nothing tracked changed. A
      failure stops with nothing changed.
   2. **Commit:** write `ii.re.zon` and the `CHANGELOG.md` entry, commit only
      those two as `<target> <version>: <desc>` with the changelog text as
      the body, and make an annotated tag `<target>-v<version>` with the same
      message (both with `--cleanup=whitespace`, so `#` lines survive).
   3. **Real build** with the release commit, kept in the store. If anything
      from the commit on fails: delete the tag, `git reset --soft HEAD~1`,
      unstage everything, restore `ii.re.zon` and `CHANGELOG.md`. If a git hook changed other
      files, the rollback says so and lists them.
   4. **Install.** If only this fails, the release stands and the error says
      to run `ii <target> --install`.
4. **Partial failure:** stop. Earlier targets stay released and installed,
   the failed one is rolled back, later ones are listed as skipped.
5. Print `git push --follow-tags`. ii never pushes.

## `--install`

Builds the release in `ii.re.zon` from its tag, in a temporary `git worktree`
under the store (removed afterwards), with the `ii.zon` at the tag (or the
current one if that can't be read). Cargo builds there share the repo's
`target/`. If the same release (version, commit, repo) is still in the
install history, its stored build is reinstalled without building. Releases
made before the `-Dii-*` options existed can't be rebuilt this way.

## Store and install layout

Keyed by the install name: `<name>` or `<name>-dev`.

```
$XDG_DATA_HOME/ii/
  installed.zon            .{ .spec = 1, .installed = .{ ... } }
  builds/<name>/<id>       each installed build, the last 5 per name
  out/<name>-<variant>/    zig build prefixes
  worktrees/<tag>/         --install worktrees, removed after use
~/.local/bin/<name>        a plain copy of a build
```

Build ids are `<version>-<sha256[0..12]>` or `dev-<sha256[0..12]>`, so the
same binary is stored once and two builds never overwrite each other.

`installed.zon` keeps, per install name, the bin dir and the history (oldest
first, the last is current). Each history entry has the id, sha256, variant,
target, repo, version, desc, date, commit, and dirty flag.

- **What is at `<bin dir>/<name>`:** missing; ours (a regular file whose
  sha256 is in that name's history); or foreign (anything else, including a
  symlink). Foreign files need `--trash` or `--backup`; directories are never
  replaced.
- **Install order:** check, record the new history in `installed.zon`, then
  trash or back up a foreign file and copy the build in (temp file and
  rename). If the copy fails, the old record is put back.
- **Owner:** the current build's target and repo. Another owner needs
  `--force`. `--undo` hands it back to whoever installed the previous build.
- **Different bin dir:** refused. Bin and store dirs are resolved to real
  paths, so `/tmp` and `/private/tmp` match.
- **Keep 5:** installs drop older history entries and delete their builds;
  `--undo` deletes the build it steps back from.

### Undo

- Removes the last history entry and copies the new last one in. With
  nothing older, removes the file.
- A file changed outside ii needs `--trash` or `--backup`.
- Takes install names, so `ii trash --undo` works from any dir, even one with
  a broken `ii.zon`.
- A missing history reports "nothing to undo" and exits 0. A corrupt
  `installed.zon` is an error and is never reset: it is the only record.

## Implementation notes

- `src/exec/ii.zig`, the store in `src/exec/ii/Store.zig`, the zig stamp in
  `src/build/BuildConfig.zig`. Reuses `FlagParser`, `Reporter`, `exec`, and
  `WorkDir` (trash).
- Integration tests in `test/ii_cli_test.zig` use temp git repos, `.cmd`
  targets (a shell script that writes the `II_*` env to a file), fake `zig`
  and `cargo` scripts, and a bin dir, store, and trash dir inside the temp dir.

## Phases

1. **Done (2026-12-02).** `ii.zon` parsing, listing, dev builds.
2. **Done (2026-12-02).** Store, install, undo, history, list.
3. **Done (2026-12-02).** `--release` with check build, tests, commit, tag,
   rollback.
4. **Done (2026-12-02).** Dogfood in safeutils.
5. **Done (2026-12-03).** Redesign after review:
   - `ii.zon` and `ii.re.zon` (renamed from `ii-release.zon`) are lists of
     fixed-shape entries with required fields and a `.spec` version;
     `zon_map.zig` is gone. No per-language default args, `.bin` merged into
     `.name`, `.out` cmd only.
   - Installs are hashed copies, not symlinks; no adopting foreign files;
     `--trash`/`--backup`; store moved to `$XDG_DATA_HOME/ii`; keep 5 builds.
   - `--install` builds from the tag in a worktree; `--dev` installs.
   - `--major/--minor/--patch/--set-version/--desc`, `--no-check`, push hint,
     detached HEAD warning, installed column in `ii`.
   - Zig stamp via `-Dii-*` options (no cache poisoning), zig builds in their
     own prefix; rust binary found from cargo's JSON output.
6. **Done (2026-12-04).** "install it" in the help, `--changelog` (required)
   and `CHANGELOG.md`, see `note/ii/ii-changelog-spec.md`.
7. **Done (2026-12-05).** Release only, `.install`, and the store with
   installs, see `note/ii/ii-app-spec.md`.
8. Later: fish completions per version, `--doctor` (is `~/.local/bin` on PATH),
   `mise exec` when the repo has `mise.toml`.

## Decisions

2026-12-02:
- Named `ii` (was `bbb`).
- Dev builds can be installed, as `<name>-dev` with their own undo history.
- `build.zig.zon` and `Cargo.toml` are never edited.
- Releasing several targets makes one commit and tag per target.

2026-12-03:
- Two files kept apart: ii writes `ii.re.zon`, people write `ii.zon`.
- `-r`/`--release` stays a flag, no subcommands.
- ii and build.zig stay independent: build.zig doesn't read ii's files, and
  ii doesn't generate build.zig's exe list.
- Tests run with whatever args `.@"test"` gives (no forced ReleaseSafe).
- The check build stays, `--no-check` skips it.
- Dates keep the `yy.mm.dd HH:MM` format.
- No redo or `--use <id>` for now.

2026-12-04:
- `ii` stands for "install it".
- `--changelog` is required with `--release`: ii is meant for agents.
- One `CHANGELOG.md` per repo; the changelog text is also the commit and tag
  body; no backfill of older releases.
- Entry format: `## <target> <version> -- <date>`, `> <desc>`, then the
  bullets. `--changelog` is only bullets, complete but concise.
