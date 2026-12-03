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
  copy -m util test src     Merge util and test dirs into src dir (error if conflicts)
  copy -mt util test src/   Copy test and util into src (src/util src/test) (trash non dir-on-dir conflicts)
  copy -c **.png img        Create img dir and put all the pngs in it.      
```

## move (mv replacement)
```
Usage: move src.. dest (--flags)
  Move or rename a file, or move multiple files into a directory.
  When moving files into a directory dest must have '/' at the end.
  When moving multiple files last path must be a directory and have a '/' at the end.

  Move will not partially move src.. paths. Everything must move or nothing will move.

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

## ii (build and install local CLIs)
Build, release, and install the Zig and Rust CLIs listed in `ii.zon`. Every installed version is kept, so `--undo` can go back.
```
Usage: ii (target..) (--flags)
  Build and install the Zig and Rust CLIs listed in ii.zon.
  ii.zon is found in the current dir or the closest parent dir,
  stopping at the git repo root.

  ii                        List targets and their current release.
  ii target..               Dev build each target, in order. Does not install.

  Release:
    ii target.. --release   Ask for each target's new version and desc, then for
                            each target: build with II_COMMIT=pending and run
                            .test_args, commit ii-release.zon as
                            "<target> <version>: <desc>", tag <target>-v<version>,
                            build again with the real commit, and install.
                            If that build fails, the commit and tag are removed.
                            Needs a clean working tree. Never pushes.

  Install:
    ii target.. --install   Build the release recorded in ii-release.zon at HEAD
                            and install it. Needs a clean working tree.
    ii target.. -i --dev    Dev build and install as <bin>-dev, next to <bin>.

    Each build is kept in the store and <bin dir>/<bin> is a symlink to it.
    A file already at <bin dir>/<bin> that ii did not install is moved into
    the store, and --undo puts it back.

  Undo and History: (target can also be an installed bin name, from any dir)
    ii target.. --undo      Point <bin> back at the previous installed version.
    ii target.. --history   List the installed versions, newest first.
    ii --list               List everything ii has installed.

  Builds run from the ii.zon dir with these env vars set, to stamp the binary:
    II_VERSION II_DESC II_DATE II_COMMIT II_DIRTY II_VARIANT

  ii.zon:
    .{
        .targets = .{
            .trash = .{
                .lang = .zig,  // .zig (zig build) .rust (cargo build) .cmd (args as argv)
                .variants = .{
                    .dev = .{ .args = .{ "install-trash" } },
                    .release = .{ .args = .{ "install-trash", "-Doptimize=ReleaseSafe" } },
                },
                // optional: .bin = "trash", .out = "zig-out/bin/trash",
                //   .test_args = .{ "test" }  (zig build test, cargo test, or argv for .cmd)
            },
        },
    }
  Default variant args:
    zig   dev: (none)          release: -Doptimize=ReleaseSafe
    rust  dev: --bin <bin>     release: --release --bin <bin>
    cmd   dev and release must be set
  Default .out:
    zig   zig-out/bin/<bin>
    rust  target/<debug|release>/<bin>
    cmd   must be set

  Flags:
  -r --release        Make a new release of each target and install it.
  -i --install        Install the release build of each target.
  -d --dev            With --install, --undo, --history: use the dev build, <bin>-dev.
  -u --undo           Undo the last install of each target.
  --history           List the installed versions of each target.
  -l --list           List everything ii has installed.
  --force             With --install or --release: install over a <bin> that
                      another repo's target installed.
  --bin-dir dir       Install dir. env: SAFEUTILS_II_BIN_DIR (default: ~/.local/bin)
  --store-dir dir     Version store and install history.
                      env: SAFEUTILS_II_STORE_DIR (default: $XDG_DATA_HOME/safeutils/ii)
  -s --silent         Only print errors and build tool output.
  -v --version        Print version.
  -h --help           Display this help.
```