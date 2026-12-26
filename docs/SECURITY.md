# Security review

Reviewed for 1.1.2 by reading the code and with the tests named below. No outside party has reviewed it.

| Topic | How it is handled | Test |
|---|---|---|
| Network | Only `minimalad-platform-macos/src/net.rs` makes requests, only HTTPS, only for updates, without cookies or cache. Screenshots, recordings and recognized text never leave the Mac. | – |
| Update | URLs must belong to the official repository; SHA-256 from the GitHub API; a signature that fulfils the designated requirement of the running app; two renames with rollback. Nothing is downloaded or replaced before the user agrees. | `rejects_foreign_urls_and_garbage`, `installs_and_rolls_back`, `tells_signed_from_unsigned` |
| Removal | Every path goes through `disk::delete`, which refuses the system, home and library folders themselves. Items go to the Trash, after a dialog that lists them. | tests of `minimalad-disk` |
| Permanent deletion | Only in the disk page, only after its own dialog with a list, in which Return does not delete. Device and inode are recorded before the question and must still be the same. A folder with a mounted volume is refused. Links are not followed. | `deletes_for_good_only_what_was_shown`, `keeps_folders_with_a_mounted_volume`, `native_shell` |
| Symbolic links | Scans use `O_NOFOLLOW` and `symlink_metadata`; a link is never followed or cleaned. | `respects_age_folders_links_and_open_files` |
| Path traversal | Paths are normalized before they are compared with protected folders. | tests of `minimalad-disk` |
| 24-hour rule | Files changed or created within a day stay, and so do folders with such a file in them. Open files stay. | `respects_age_folders_links_and_open_files` |
| Changes between scan and cleanup | A second scan right before moving; only entries with the same path, device and inode are taken. | `only_removes_what_was_shown_and_did_not_change` |
| Administrator | Only for switching a startup item of all users, only after a click. macOS shows its own password window, each time, with the name of the item; the app never sees the password and keeps no rights. Exactly one command runs: `launchctl enable` or `disable` with a label of letters, digits, `.`, `_` and `-`. Items of Apple are excluded. | `only_plain_labels`, `script_passes_values_unchanged`, `daemons_have_a_state_of_their_own` |
| Rights | The app itself never runs as root. No helper tool, no request to turn off SIP or Gatekeeper. Folders macOS denies are reported as denied. | – |
| Subprocesses | `launchctl` (startup switch), `ditto` (update), `open` (restart). Absolute paths, arguments never pass a shell. The one exception is `osascript` for the administrator, whose arguments are quoted by AppleScript. | `script_passes_values_unchanged` |
| `unsafe` | Only at the border to macOS. Blocks have a `SAFETY` comment, some comments cover a pair of blocks. | clippy |
| Signing | Hardened runtime without exceptions. | `codesign --verify --strict` |

## Known limits

- **An ad-hoc signature names nobody.** For such builds the updater can check the SHA-256 that GitHub reports and that
  the bundle is intact, but not who made it. Whoever controls the GitHub account controls the update. A Developer ID
  certificate closes this gap, and the code already uses it when there is one.
- A file that a program opens in the moment between the second scan and the move can still be moved. It stays in the
  Trash and the program keeps its open file.
- The settings and the CPU alert log are readable by other programs of the same user.
