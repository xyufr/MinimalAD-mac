MinimalAD 1.1 is a new implementation in Rust. It replaces the Swift version and keeps your settings.

**Needs a Mac with Apple silicon and macOS 14 or later.** On an Intel Mac, stay with 1.0.11.

### New in 1.1.4
- No more messages in the sidebar. Only when something did not work, a dialog says why.

### New in 1.1.3
- The cleanup page says when macOS does not let it read the Trash, instead of showing 0 B, and opens the permission.
- It leaves out categories in which there is nothing to free.

### New in 1.1.2
- Startup items of all users can be disabled and enabled in the app. macOS asks for an administrator password each time.
- "Request Permission" always answers and says what to do when macOS does not ask.
- System daemons show their real state.

### New in 1.1.1
- "Delete Permanently" in the disk page, for one item or everything that is marked. It lists what goes and asks first.
- Icons without a text show what they do when the pointer rests on them.
- A slim scroll bar in the colors of the theme.

### Better than 1.0
- Screen recording needs half the CPU (1080p: 7.3 % instead of 14.5 % of one core).
- Screenshots are about 23 % faster and need 6 MB instead of 47 MB.
- Disk scans are 1.8 to 2.4 times as fast, long screenshots about 2.5 times.
- New: treemap in the disk page, "Follow system" theme, developer performance panel, installing updates from the app.

Measured on one Mac mini M2 Pro, see [PERFORMANCE.md](https://github.com/xyufr/MinimalAD-mac/blob/v1.1.4/PERFORMANCE.md).

### Please note
- Cleaning up moves files to the Trash. Only "Delete Permanently" in the disk page skips it, after asking.
- 1.1 is a complete rewrite. Automatic tests pass, but many functions have had little use by hand so far: [what was tested](https://github.com/xyufr/MinimalAD-mac/blob/v1.1.4/docs/TESTING.md). Please [report problems](https://github.com/xyufr/MinimalAD-mac/issues). You can go back to 1.0.11 at any time.

### Install
1. Quit the old version, open `MinimalAD-mac-arm64.dmg` and drag MinimalAD into Applications.
2. The app is **not notarized by Apple**, so macOS blocks the first start. Choose *Done*, then *Open Anyway* under System Settings › Privacy & Security.
3. Allow Screen Recording again. If it does not work after an upgrade, remove the old MinimalAD entry there with `−`, add the new one and restart the app. The same goes for Accessibility, which only automatic scrolling needs.
