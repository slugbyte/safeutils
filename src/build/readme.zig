const std = @import("std");

/// Regenerate README.md from each executable's help text whenever the install step runs.
pub fn addUpdateStep(b: *std.Build) *std.Build.Step {
    const move_help_msg = @import("../exec/move.zig").help_msg;
    const trash_help_msg = @import("../exec/trash.zig").help_msg;
    const copy_help_msg = @import("../exec/copy.zig").help_msg;
    const repo_open_help_msg = @import("../exec/repo-open.zig").help_msg;
    const ii_help_msg = @import("../exec/ii.zig").help_msg;

    const content = b.fmt(README_CONTENT, .{ trash_help_msg, copy_help_msg, move_help_msg, repo_open_help_msg, ii_help_msg });
    const generated = b.addWriteFiles().add("README.md", content);

    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(generated, "README.md");
    return &update.step;
}

const README_CONTENT =
    \\# safeutils
    \\> coreutil replacements that aim to protect me from overwriting work.
    \\
    \\## About
    \\I lost work by accident one to many times, so I decided to make some safe replacements and added
    \\a few nice modern features for fun.
    \\
    \\## Features
    \\* Verbose by default
    \\* Safe clobber strategies
    \\  * `trash` - move files to trash but rename conflicts `(name)_00.(ext) (name)_01.(ext)...`
    \\  * `backup` -  rename original file to `(original).backup~` and trash any previous backups.
    \\* `trash` can use [fzf](https://github.com/junegunn/fzf) to revert and fetch trashed files, and provides a nice trash previewer.
    \\
    \\## trash (rm replacement)
    \\`--revert-fzf` and `--fetch-fzf` have a custom [fzf](https://github.com/junegunn/fzf) preview with...
    \\* A header section with the `original path`, `file type`, and `file size`.
    \\* A content section where text is printed, non-text prints `binary data` except images can optionaly be displayed with [viu](https://github.com/atanunq/viu)
    \\```
    \\{s}
    \\```
    \\
    \\## copy (cp replacement)
    \\```
    \\{s}
    \\```
    \\
    \\## move (mv replacement)
    \\```
    \\{s}
    \\```
    \\
    \\## repo-open
    \\```
    \\{s}
    \\```
    \\
    \\## ii (build and install local CLIs)
    \\Build, release, and install the Zig and Rust CLIs listed in `ii.zon`. Every installed version is kept, so `--undo` can go back.
    \\```
    \\{s}
    \\```
;
