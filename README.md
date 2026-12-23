# safeutils
> coreutil replacements that aim to protect me from overwriting work.

## About
I lost work by accident one to many times, so I decided to make some safe replacements and added
a few nice modern features for fun.

## Features
* Verbose by default
* Safe clobber strategies
  * `trash` - move files to trash but rename conflicts `(name)_00.(ext) (name)_01.(ext)...`
  * `backup` -  rename original file to `(original).backup~` and trash any previous backups.
* `trash` can use [fzf](https://github.com/junegunn/fzf) to revert and fetch trashed files, and provides a nice trash previewer.

## trash (rm replacement)
`--revert-fzf` and `--fetch-fzf` have a custom [fzf](https://github.com/junegunn/fzf) preview with...
* A header section with the `original path`, `file type`, and `file size`.
* A content section where text is printed, non-text prints `binary data` except images can optionaly be displayed with [viu](https://github.com/atanunq/viu)
```
USAGE: trash files.. (--flags)
  Move files to the trash.
  Revert trash fetch back to where they came from.
  Fetch trash files to current dir.

  Undo:
    -u --undo                 Undo the most recent trash operation.

  Revert and Fetch:
    -r --revert trashfile     Revert a trash file to its original location.
    -f --fetch  trashfile     Fetch a trash file to the current directory.
                              Fetch and Revert also manage .trashinfo files.
                              linux: $XDG_DATA_HOME/Trash/info
                              macOS: $XDG_CACHE_HOME/safeutils/trash

    FZF:
    -R --revert-fzf           Use fzf to revert a trash file.
    -F --fetch-fzf            Use fzf to fetch a trash file to the current dir.

    Prune:
    --prune                   Delete .trashinfo files whose trash file is gone
                              (trash emptied or restored outside safeutils), or,
                              on macOS, was replaced by a different item.

    FZF Preview Options: (Combine with --revert-fzf or --fetch-fzf)
    --viu                  Add support for viu block image display in fzf preview.
    --viu-width            Overwrite the width viu images are displayed at.
    --fzf-preview-window   Overwrite the --preview-window fzf flag. (see fzf --help)

  Other Flags:
  --trash-dir             Override trash files dir. env: SAFEUTILS_TRASH_DIR
  --trash-info-dir        Override trash info dir. env: SAFEUTILS_TRASH_INFO_DIR
  -s --silent               Only print errors.
  -v --version              Print version.
  -h --help                 Display this help.

  OPTIONAL DEPS:
  fzf: https://github.com/junegunn/fzf (fuzzy find)
  viu: https://github.com/atanunq/viu  (image preview)
```

## copy (cp replacement)
```
Usage: copy src.. dest (--flags)
  Copy a files and a directories.

  -u --undo            undo the most recent copy operation

  -d --dir             dirs copy recursively, and clobber conflicts
  -m --merge           dirs copy recursively, but src_dirs dont clobber dest_dirs
  -t --trash           trash conflicting files
  -c --create          create dest dir if not exists
  -b --backup          backup conflicting files

  -s --silent          only print errors
  -v --version         print this version
  -h --help            print this help
 
  EXAMPLES:
  copy boom.zig bap.zig     Copy boom.zig to bap.zig
  copy -dt util src         Copy util to src (trash src if exists)
  copy -db util src/        Copy util to src/util (backup src/util if exists)
  copy -m util test src/    Merge util and test dirs into src dir (error if conflicts)
  copy -mt util test src/   Copy test and util into src (src/util src/test) (trash non dir-on-dir conflicts)
  copy -c **.png img        Create img dir and put all the pngs in it.      
```

## move (mv replacement)
```
Usage: move src.. dest (--flags)
  Move or rename a file, or move multiple files into a directory.
  When moving files into a directory dest must have '/' at the end.
  When moving multiple files last path must be a directory and have a '/' at the end.

  All src.. paths are checked first, and nothing moves if one has a problem.

  Undo:
    -u --undo     Undo the most recent move operation.

  Clobber Style:
    (default)     Print error and exit
    -t --trash    Move original dest to trash
    -b --backup   Rename original dest (original).backup~

    If both clobber flags are found it will choose backup over trash.

  Rename:
    -r --rename   Replace only the src basename with dest.
                  Only works with one src path.
    example:
      ($ move --rename /example/oldname.zig newname.zig) results in /example/newname.zig

  Other Flags:
    -s --silent   Only print errors
    -v --version  Print version
    -h --help     Print this help
```

## repo-open
```
Usage: repo-open (--flags)
  Open this repository on the forge remote, or print the URL.
  Supports github.com, gitlab.com, and codeberg.org remotes.

  -r --remote   remote     remote name (default: origin, fallback first supported)
  -b --branch   branch     open branch URL
  -c --commit   commit     open commit URL
  -p --print               print URL only, do not open browser

  -v --version             print this version
  -h --help                print this help
```

## ii (install it)
Build, release, and install the Zig and Rust CLIs listed in `ii.zon`. Every installed version is kept, so `--undo` can go back.
```
Usage: ii (target..) (--flags)
  ii (install it): release and install the Zig, Rust, and other CLIs listed in ii.zon.
  ii.zon is found in the current dir or the closest parent dir,
  stopping at the git repo root.

  ii never prompts and never reads stdin, so it is safe to run from scripts
  and agents. Builds and tests also get no stdin. On success ii exits 0;
  on any error it exits 1 with the reason on stderr.

  ii                        List targets, their last release, and what is installed.
  ii target..               The same, for the named targets only. Builds nothing.
  ii only releases. For a dev build, run the build tool yourself.

  Release: (needs a clean working tree, never pushes)
    ii target.. --release --desc "text" --changelog "text"
                [--major | --minor | --patch | --set-version x.y.z]
      --desc and --changelog are required. Write them like a commit message:
      --desc is the subject line (short, one line, what changed), --changelog
      is the body: a complete but concise list of "- " bullets, one per
      change, including anything a user has to do differently.
      The version comes from each target's last release in ii.re.zon:
      --patch (the default when no version flag is given), --minor, or
      --major bump it; --set-version sets it and must be greater. The first
      release is always 0.1.0, except with --set-version.
      With several targets, each gets the same desc, changelog, and bump.
      For each target, in order:
        1. build with II_COMMIT=pending and run .@"test" (skip with --no-check)
        2. write ii.re.zon, add an entry to CHANGELOG.md, commit both as
           "<target> <version>: <desc>" with the changelog as the message body,
           tag <target>-v<version> with the same message
        3. build again with the real commit and install that build
      If step 3 fails, the commit and tag are removed. If files changed during
      its build, the release stands but is not installed. Ctrl-C during step 3
      leaves the commit and tag. Finish both with ii <target> --install, which
      builds from the tag. A failed target stops the run: targets already
      released stay released, the rest are skipped.
    Examples:
      ii trash -r --desc "fix symlink handling" --changelog "..."        1.2.3 > 1.2.4
      ii trash -r --minor --desc "add --backup" --changelog "..."         1.2.3 > 1.3.0
      ii trash -r --set-version 2.0.0 --desc "x" --changelog "..."        1.2.3 > 2.0.0
      git push --follow-tags                                              publish it

  CHANGELOG.md: (next to ii.zon, one per repo, newest first)
    # Changelog

    ## trash 1.2.4 -- 26.12.04 10:12

    > fix symlink handling

    - <the --changelog bullets>
  ii creates the file if it is missing and inserts each new entry above the
  first line starting with "## ". Everything else is left as it is, so the
  file can be edited by hand.

  Install:
    ii target.. --install   Install the release recorded in ii.re.zon, built from
                            its tag in a temporary git worktree with the ii.zon
                            at that tag (or reused from the store). What is
                            checked out doesn't matter.
  Installs only ever come from a release, never from whatever is checked out.

  Installed files:
    <bin dir>/<name> is a copy of the build, and so is everything a target's
    .install lists. Every installed build is kept in the store with a sha256
    per destination, so ii knows what it put there. A file or directory ii
    did not install is never replaced unless --trash or --backup is given.
    The store keeps the last 5 builds of each name, so --undo goes back 5.

  Undo and History: (target is an installed name, from any dir)
    ii target.. --undo      Put back the previously installed version.
    ii target.. --history   List the installed versions, newest first.
    ii --list               List everything ii has installed.

  ii.zon:
    .{
      .spec = 2,  // file format version, so a future ii can migrate it
      .targets = .{
        .{
            .name = "trash",  // the target and installed bin name
            .lang = .zig,     // .zig (zig build) .rust (cargo) .cmd (args as argv)
            .release = .{ "install-trash", "-Doptimize=ReleaseSafe" },
            .@"test" = .{"test-trash"},  // run before a release, .{} for none
            // .cmd only: .out = "out/trash",  // where the build leaves the binary
        },
      },
    }
  .release and .@"test" are args for `zig build`, `cargo`, or the
  whole argv for .cmd. With .rust and .cmd, .release can't be empty.
  Every build runs from the ii.zon dir.

  Installing more than the bin: (.lang = .zig only)
    A target can list extra files or directories for ii to copy, like a
    macOS .app bundle or a Linux desktop entry and icon. The build makes
    them, ii only copies them: it never edits or signs anything.
        .install = .{
            .macos = .{
                .{ "Demo.app", "{app}/Demo.app" },
            },
            .linux = .{
                .{ "share/applications/demo.desktop", "{data}/applications/demo.desktop" },
            },
        },
    Each entry is (path under the zig prefix, destination). ii uses the list
    for the OS it runs on, and always installs the bin as well.
    A destination starts with a template, then a path below it:
      {bin}    the bin dir
      {app}    ~/Applications (macOS only)
      {data}   macOS: ~/Library/Application Support
               Linux: $XDG_DATA_HOME, or ~/.local/share
    No absolute paths, no ~, no "..". Destinations can't overlap each other
    or the bin. A source the build did not make is an error, as is a symlink
    inside a source directory (at most 4096 files, 32 levels deep).
    A directory is ii's own only while it holds exactly the files ii copied.

  Setting up a zig build:
    ii runs `zig build <args> -p <dir> -Dii-target=<name> -Dii-version=<v>
    -Dii-desc=<d> -Dii-date=<d> -Dii-commit=<c> -Dii-dirty=<bool>` and
    installs <dir>/bin/<name>. The tests get the same -Dii-* options. build.zig must:
      - declare all six ii-* options (zig refuses -D options it doesn't know)
      - stamp version, desc, and date only into the exe named by ii-target,
        and commit and dirty into every exe
      - have a step for each target that builds and installs only that exe
        as bin/<name> (like `install-<name>`), and a step that runs only
        its tests (like `test-<name>`), for .release and .@"test"
      - not set the prefix, ii sets it so zig-out is left alone
      - not read git, the clock, or env vars for the stamp: zig caches the
        configure step on the -D options, a plain `zig build` stays cached
      - with .install only: declare ii-bin-dir too. ii passes
        -Dii-bin-dir=<absolute bin dir> so the build can write the bin's
        path into what it makes (a desktop entry's Exec= line), and install
        every .install source into the prefix in the same step
    For example:
      const ii_target = b.option([]const u8, "ii-target", "set by ii");
      const ii_version = b.option([]const u8, "ii-version", "set by ii") orelse "0.0.0";
      const ii_desc = b.option([]const u8, "ii-desc", "set by ii") orelse "dev";
      const ii_date = b.option([]const u8, "ii-date", "set by ii") orelse "dev";
      const ii_commit = b.option([]const u8, "ii-commit", "set by ii") orelse "dev";
      const ii_dirty = b.option(bool, "ii-dirty", "set by ii") orelse false;
      // for each exe: stamped = ii_target == null or ii_target == exe name
      const options = b.addOptions();
      options.addOption([]const u8, "version", if (stamped) ii_version else "0.0.0");
      exe.root_module.addOptions("build_option", options);
      const install = b.step("install-trash", "Build and install trash");
      install.dependOn(&b.addInstallArtifact(exe, .{}).step);

  Setting up a rust build:
    ii runs `cargo <args> --message-format=json-render-diagnostics` with the
    stamp in env vars, and installs the executable cargo reports: the only one,
    or the one named <name>. So:
      - .release is a `build` command, like .{ "build", "--bin", "x" }
        or .{ "build", "--release", "--manifest-path", "sub/Cargo.toml" }
      - if the build makes several executables, add `--bin <name>`
      - read the stamp at compile time, cargo rebuilds when it changes:
          const VERSION: &str = match option_env!("II_VERSION") {
              Some(v) => v,
              None => "0.0.0",
          };
      - print II_VERSION in --version, not CARGO_PKG_VERSION: ii never
        changes Cargo.toml
    The env vars: II_TARGET II_VERSION II_DESC II_DATE II_COMMIT
    II_DIRTY (always 0: ii only builds a clean tree or a tag). A plain
    `cargo build` has none of them.

  Setting up a cmd build:
    ii runs the args as a command with the same env vars, then installs .out.

  Flags:
  -r --release        Make a new release of each target and install it.
  --major             With --release: bump the major version, 1.2.3 > 2.0.0.
  --minor             With --release: bump the minor version, 1.2.3 > 1.3.0.
  --patch             With --release: bump the patch version, 1.2.3 > 1.2.4.
                      The default when no version flag is given.
  --set-version x.y.z With --release: release exactly this version, no leading zeros.
  --desc text         With --release (required): a short description, like the
                      first line of a commit message. Goes in ii.re.zon, the
                      commit subject, and the binary's version stamp.
                      One line, can't be empty or start with '-'.
  --changelog text    With --release (required): every change, like the body of a
                      commit message. Goes in CHANGELOG.md and the commit and
                      tag message body. Only "- " bullets, one per line; continue
                      a long bullet on a line indented by two spaces. No
                      headings, paragraphs, or blank lines. Example:
                        --changelog "- add --backup
                        - --trash no longer follows symlinks"
  --no-check          With --release: skip the check build and .@"test", commit
                      and tag right away. The commit and tag are still removed
                      if the build fails.
  -i --install        Install the recorded release of each target.
  -u --undo           Undo the last install of each target.
  --history           List the installed versions of each target.
  -l --list           List everything ii has installed.
  --force             With --release, --install: install over a <name> that
                      another repo's target installed.
  -t --trash          With --release, --install, --undo: trash what is at a
                      destination and ii did not install.
  -b --backup         Same, but move it to <name>.backup~.
  --bin-dir dir       Install dir. env: SAFEUTILS_II_BIN_DIR (default: ~/.local/bin)
  --store-dir dir     Install history and every installed build.
                      env: SAFEUTILS_II_STORE_DIR (default: $XDG_DATA_HOME/ii)
  -s --silent         Only print errors and build tool output.
  -v --version        Print version.
  -h --help           Display this help.
```