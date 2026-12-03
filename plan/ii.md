# ii
> created: 2026-12-02

## Summary

A new safeutils executable, `ii`, that builds the Zig and Rust CLIs in a repo
and installs them into `~/.local/bin` without losing the previous version.

- One repo can define many CLI targets. Each target has its own version,
  description, and date.
- Each target has `dev` and `release` variants that change its build flags.
- A release writes its metadata (version, desc, date) to a checked-in file
  and commits it **before** building. The commit id baked into the binary is
  the commit that set its version.
- Installs are symlinks into a version store, so `--undo` just repoints the
  symlink.

Scope: CLIs only. Apps (.app bundles, .desktop files, icons) come later.

## CLI

```
ii                          List targets in this repo, with each one's current release.
ii <target>                 Dev build. Does not install.
ii <target>.. --release     Prompt for version and desc, commit, build release, install.
                            Several targets are released one after another, one commit each.
ii <target> --install       Build release at HEAD from the recorded metadata and install
                            (no prompt, no commit). Used for a fresh machine or a reinstall.
ii <target> --undo          Point the target back at the previous installed version.
ii <target> --history       List this target's installed versions, newest first.
ii --list                   List everything ii has installed, from every repo.

Dev installs: (add --dev to --install, --undo, or --history)
ii <target> --install --dev Build dev and install as <bin>-dev, next to the release <bin>.

Other flags:
  --bin-dir     Override install dir.  env: SAFEUTILS_II_BIN_DIR  (default ~/.local/bin)
  --store-dir   Override store dir (builds and installed.zon).  env: SAFEUTILS_II_STORE_DIR
  --force       Install over a <bin> that another repo's target owns.
  -s --silent   Only print errors.
  -v --version  Print version.
  -h --help     Display help.
```

Actions are flags, not subcommands, so any target name works (including
`install` or `list`). This also matches the other safeutils.

## Files in the repo

There are two files, so ii never rewrites anything you wrote by hand
(`std.zon` serialization drops comments).

### `ii.zon` (written by hand, never touched by ii)

```zon
.{
    .targets = .{
        .trash = .{
            .lang = .zig,
            .variants = .{
                .dev = .{ .args = .{ "install-trash", "-Doptimize=Debug" } },
                .release = .{ .args = .{ "install-trash", "-Doptimize=ReleaseSafe" } },
            },
            // optional: .bin = "trash", .out = "zig-out/bin/trash", .test_args = .{ "test" }
        },
        .rg2 = .{
            .lang = .rust,
            .variants = .{
                .dev = .{ .args = .{ "--bin", "rg2" } },
                .release = .{ .args = .{ "--release", "--bin", "rg2" } },
            },
        },
    },
}
```

| lang    | command run              | default `out`                  |
|---------|--------------------------|--------------------------------|
| `.zig`  | `zig build <args>`       | `zig-out/bin/<bin>`            |
| `.rust` | `cargo build <args>`     | `target/{debug,release}/<bin>` |
| `.cmd`  | `<args>` (argv as given) | must set `.out`                |

`.bin` defaults to the target name. `.cmd` covers anything unusual and lets
the integration tests run without a Zig or Rust toolchain.

A variant can be left out for `.zig` and `.rust`, which use these args:

| lang    | dev            | release                    |
|---------|----------------|----------------------------|
| `.zig`  | (none)         | `-Doptimize=ReleaseSafe`   |
| `.rust` | `--bin <bin>`  | `--release --bin <bin>`    |

`.cmd` needs both variants and `.out`. For Rust, the default `.out` follows
`--release`, `--profile`, `--target`, `--target-dir`, and `CARGO_TARGET_DIR`.
For Zig, it follows `-p` / `--prefix`.

`ii.zon` is found by walking up from the cwd, stopping at the git repo root
(the first dir with `.git`), so an unrelated parent's `ii.zon` is never
used. Builds run from the `ii.zon` dir.

### `ii-release.zon` (written only by ii)

```zon
.{
    .trash = .{ .version = "0.4.1", .desc = "macOS trash parity and --prune", .date = "26.12.02 09:34" },
}
```

The date uses the existing safeutils format (`yy.mm.dd HH:MM`). It is set
when the release is made, not when it is built, so rebuilding the same
commit gives the same stamp.

### Version lives only in `ii-release.zon`

ii never edits `build.zig.zon` or `Cargo.toml`. Their version fields are
ignored (Zig still requires one in `build.zig.zon`, so leave it at whatever
it is). Builds get the real version from `II_VERSION`. The release commit
always touches exactly one file.

## Passing metadata to the build

ii passes the metadata as environment variables, which works the same for
every language:

| var          | dev build / dev install                | release / install          |
|--------------|----------------------------------------|----------------------------|
| `II_VERSION` | value from `ii-release.zon`, or `0.0.0` | value from `ii-release.zon` |
| `II_DESC`    | `dev`                                  | value from `ii-release.zon` |
| `II_DATE`    | now                                    | value from `ii-release.zon` |
| `II_COMMIT`  | `git rev-parse HEAD`                   | `git rev-parse HEAD`       |
| `II_DIRTY`   | `1` / `0`                              | always `0` (enforced)      |
| `II_VARIANT` | `dev`                                  | `release`                  |

- **Zig:** `build.zig` reads the vars and falls back to its own git and date
  lookup when they're unset, so plain `zig build` still works.
- **Rust:** `option_env!("II_VERSION")` with fallbacks. Add a `build.rs` with
  `cargo:rerun-if-env-changed=II_*` lines so cargo rebuilds when the stamp
  changes.

## Release flow (`ii <target>.. --release`)

1. **Preflight:** in a git repo with a commit, every target exists in
   `ii.zon` and is listed once, the working tree is fully clean (no
   uncommitted or untracked files), and `ii-release.zon` is not ignored by
   git. The install checks (another repo's install of the same bin, a
   different bin dir) also run here, so a release never gets committed only
   to fail at install. Refuse otherwise.
2. **Prompt:** for each target, show the previous version and desc. Ask for a
   version (default: bump patch, or `0.1.0` for a first release; re-ask for
   anything that isn't `MAJOR.MINOR.PATCH` or isn't greater) and a one-line
   desc (required, re-asked when empty). Prompts go to stderr and answers
   come from stdin, so answers can be piped in. All prompts happen up front,
   then any existing `<target>-v<version>` tag stops everything before a
   build runs.
3. Then for each target, in the order given:
   1. **Check build:** build the release variant with `II_COMMIT=pending`
      (shown as `release check`), then run `.test_args` if set:
      `zig build <args>`, `cargo <args>`, or `<args>` for `.cmd`. Then make
      sure the build and tests didn't change tracked files. A failure here
      stops with nothing changed for this target.
   2. **Commit:** write the target's entry to `ii-release.zon`, commit only
      that file as `<target> <version>: <desc>`, and make an annotated tag
      `<target>-v<version>` with the same message. Commit and tag signing
      follow your git config.
   3. **Real build:** build again with the real `II_COMMIT` and copy it into
      the store.
      - If any step from the commit on fails: delete the tag,
        `git reset --soft HEAD~1`, unstage `ii-release.zon`, and restore it
        from memory (or delete it if it didn't exist). Git and the file end up
        exactly as they were before this target's commit.
   4. **Install:** link it into the bin dir (see below). If only this fails,
      the release stands and the error says to run `ii <target> --install`.
4. **Partial failure:** if a target fails, stop. Targets before it stay
   released and installed. The failed one is rolled back. Targets after it
   are not started and are listed as skipped.

Each target gets its own commit, so each binary's commit id points at the
commit that set its own version. ii never pushes.

`--install` runs the preflight, real build, and install only, using the
metadata already in `ii-release.zon`. `II_COMMIT` is HEAD, which is the code
actually built.

## Dev installs (`--install --dev`)

- Builds the dev variant and installs it as `<bin>-dev`, so the release
  `<bin>` is untouched.
- A dirty working tree is allowed (that's the point of trying a change).
  `II_DIRTY=1` is stamped in.
- Store id is `dev-<commit8>[-dirty]-<timestamp>`, since two dirty builds of
  the same commit can differ. Never reused.
- Has its own history under `<bin>-dev` in `installed.zon`.
  `--undo --dev` and `--history --dev` act on it.

## Install layout

Everything is keyed by the **install name** (`key`): the name in the bin dir,
so `<bin>` or `<bin>-dev`. Keying by target name would collide when two repos
both have a target called `tool`.

The store lives in data, not cache, because clearing a cache dir would break
every symlink. `--store-dir` / `SAFEUTILS_II_STORE_DIR` moves all of it.

```
$XDG_DATA_HOME/safeutils/ii/
  installed.zon                 install history per key
  <key>/<id>/<key>              the binary (or an adopted original file)
  <key>/<id>/meta.zon           kind, target, repo, variant, version, desc, date, commit, dirty
~/.local/bin/<key> -> $XDG_DATA_HOME/safeutils/ii/<key>/<id>/<key>
```

Store ids: `<version>-<commit8>` for release builds, `dev-...` for dev
builds (above), `adopted-<timestamp>` for files ii found in the bin dir.

- **Copy then link:** copy the artifact into the store, make a temp symlink
  next to the destination, then `rename` it over `~/.local/bin/<key>`. The
  swap is atomic, and a fresh file every time avoids "text file busy" on
  Linux and stale signature caches on macOS.
- **Same release id already in the store:** skip the build and reuse it.
  Reinstalling the current id doesn't add a history entry.
- **A failed build changes nothing:** the bin dir, the store record, and any
  existing file are only touched after the build succeeds.
- **Something already at `~/.local/bin/<key>` that ii doesn't own** (a plain
  file, or a symlink pointing outside `<store>/<key>/`): move it into
  `<key>/adopted-<timestamp>/` and add it to the history just before the new
  build. A warning says so.
- **Name collision across repos:** if `installed.zon` shows the key was
  installed by a different repo or target, refuse unless `--force`.
- **Different bin dir:** if the key was installed into another bin dir,
  refuse. `--undo` it there until it is gone first.

### `installed.zon`

```zon
.{
    .trash = .{
        .target = "trash",
        .repo = "/Users/slugbyte/Work/code/safeutils",
        .bin_dir = "/Users/slugbyte/.local/bin",
        .history = .{ "adopted-1764690000", "0.4.0-3cdc1967", "0.4.1-d16e1a60" }, // last = current
    },
    .@"trash-dev" = .{
        .target = "trash",
        .repo = "/Users/slugbyte/Work/code/safeutils",
        .bin_dir = "/Users/slugbyte/.local/bin",
        .history = .{ "dev-d16e1a60-dirty-1764700000" },
    },
}
```

### Undo

- `--undo` removes the last history entry and repoints the symlink to the
  new last entry. If history becomes empty, remove the symlink.
- If the new last entry is `adopted-*`, its file is moved back in place of
  the symlink and ii stops tracking it (the entry is dropped, and the key is
  removed from `installed.zon` if nothing older is left).
- If `~/.local/bin/<key>` is no longer an ii symlink (someone replaced it),
  `--undo` refuses and touches nothing.
- `--undo` and `--history` accept a target name (in a repo) or an install
  name, so `ii trash --undo` works from any dir.
- Undone builds stay in the store, so a later `--install` of the same
  commit reuses them.
- Same rules as the existing undo logs: a missing or empty history reports
  "nothing to undo" and exits 0. A corrupt `installed.zon` is an error (don't
  auto-reset it: it is the only record of what is installed).

## Implementation notes

- Lives at `src/exec/ii.zig`, with the store in `src/exec/ii/Store.zig`, and reuses `FlagParser`, `Reporter`, `env`,
  `exec`, and `WorkDir`.
- Integration tests in `test/ii_cli_test.zig` use a temp git repo,
  `.cmd` targets (e.g. a shell script that writes the `II_*` env to a file),
  and `--bin-dir` / `--store-dir` pointed at temp dirs.

## Phases

1. **Done (2026-12-02).** `ii.zon` parsing, `ii` (list targets), `ii <target>..`
   dev build for `.zig`, `.rust`, `.cmd`.
2. **Done (2026-12-02).** Store, symlink install, `installed.zon`, adopt
   existing files, `--install`, `--install --dev`, `--undo`, `--history`,
   `--list`. Until phase 3, `--install` needs an `ii-release.zon` entry
   written by hand (no longer needed after phase 3).
3. **Done (2026-12-02).** `--release`: prompts, check build and tests, commit
   and tag, real build, rollback on failure, several targets one commit each.
4. **Done (2026-12-02).** Dogfood: safeutils has an `ii.zon` with all five
   executables. Each target builds only its own exe (`install-<name>`) and
   runs only its own tests (`test-<name>`, a new per-exe build step), and
   releases use `-Doptimize=ReleaseSafe`. `BuildConfig.zig` reads `II_*` when
   set and keeps its git and clock fallback. `-Ddesc` is gone, so a plain
   release-mode `zig build` no longer panics. Without `II_VERSION`, each exe
   gets its own version from `ii-release.zon` (or `0.0.0`), so plain builds
   show e.g. `0.4.1 d16e1a60 (...) 'dev'`. `build.zig.zon`'s version stays
   `0.0.0` and is ignored. Verified by releasing `trash` and `ii` from a
   scratch copy of the repo, then releasing and undoing `ii` with the
   installed `ii` itself.
5. Later: fish completions per version, `--keep N` / gc for the store,
   `--doctor` (is `~/.local/bin` on PATH, do symlinks resolve), `mise exec`
   when the repo has `mise.toml`, apps.

## Decisions (2026-12-02)

- Named `ii` (was `bbb`).
- Dev builds can be installed, as `<bin>-dev` with their own undo history.
- `build.zig.zon` and `Cargo.toml` are never edited. Version lives only in
  `ii-release.zon` and reaches builds as `II_VERSION`.
- Releasing several targets makes one commit and tag per target.
