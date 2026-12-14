# What's new in PathDiff

## 1.1.0 · 14 December 2026

Comparing single files, Find, saved comparisons, safer syncing and many fixes. All new text is translated into the 23 languages. The Mac App Store lists it as version 1.1.

### New
- **Compare two files.** File ▸ Compare Files… (⌥⌘O), or drop two files on the start screen. The files can have different names; editing, copying changes across, history and undo work as they do in folders.
- **Find in the diff.** ⌘F searches both sides or one, with Match Case and Whole Words, and shows "3 of 41". Matches inside folded lines are unfolded.
- **Copy lines.** Click line numbers to select lines (Shift-click for a range, ⌘-click to add one) and copy them with ⌘C.
- **Open from anywhere.** "Compare with PathDiff" in the Finder's Services menu, Open With, and drops on the Dock icon.
- **Shortcuts actions.** "Compare Folders" opens two folders; "Count Differences" returns the numbers of modified, moved, missing and extra files without opening a window.
- **Saved comparisons.** Name a pair of folders and give it its own ignore patterns, comparison method, move detection and Sync options.
- **Export changed files.** Copy only what differs on one side into a new folder or zip, at the same paths, with a CHANGES.md list (⇧⌘E).
- **Size and date filters.** Show only files over 1 MB, 100 MB or 1 GB, or modified today, in the last 7 or 30 days or in a date range. Sort the Changes list by name, size or date.
- **Safer syncs.** A check that the copies fit on the destination, an option to verify each copy against the original, and protection for files that are newer on the destination. A file that fails no longer stops the sync; a summary and an exportable log show what happened.
- **Conflicts in Merge Both Ways.** Files changed on both sides are listed apart: keep either copy, look at the diff first, or skip them.
- **Progress.** Bytes, speed and time remaining while syncing, a progress bar on the Dock icon, and a notification when a long scan or sync finishes in the background.
- **Text encodings.** Japanese, Chinese, Korean and Cyrillic encodings are detected and saved as they were; View ▸ Text Encoding picks one by hand.
- **Ignore letter case and blank lines** (Settings ▸ Comparison ▸ Text).
- **iCloud Drive files that aren't downloaded** are compared by size and date instead of being downloaded.
- **VoiceOver** reads each diff line with its line numbers and what changed, and offers copying a change or lines as actions. Images, the minimap and more controls have labels.

### Fixed
- Undoing a move to the Trash puts the items back from the Trash, with their tags and dates, instead of rewriting them from a copy. Large files are backed up as clones on APFS instead of in memory.
- A one-way sync never overwrites a file with a "moved and edited" match: the new file is copied and the old one goes to the Trash. Videos and audio are only paired as moves when their lengths and recording dates agree.
- When a subscription ends while a window is open, the comparison stays visible, unsaved edits are kept and undo still works; only new changes ask to subscribe again.
- An active subscription is recognized in every case: Family Sharing, a billing grace period, and an old refunded period alongside a current one. Settings shows the renewal or end date and payment problems.
- Saving and copying keep a file's creation date, permissions and Finder tags.
- Folders on a network volume without a Trash are detected; deleting there asks first.
- Planning a sync of 150,000 files takes a fraction of a second instead of minutes, and your unticked items stay unticked when the plan updates.
- Recent comparisons follow folders that were renamed or moved.
- CSV reports can't be read as spreadsheet formulas.
- Reverting from the Sync History handles files that were created by the sync and edited since.

## 1.0 · 10 November 2026

The first release.

- Compare two folders of any size and see every difference sorted into modified, moved, missing and extra, with counts and sizes.
- Moved, renamed, and moved-and-edited files and folders are recognized as moves.
- Review text side by side or unified, with word-level highlights, syntax colors for about 25 languages and a minimap. Edit both files in place.
- Compare photos side by side, by swiping, as an onion skin or as a difference map, and play videos and audio side by side. Compare camera, codec and other details, and verify copies with SHA-256 and MD5 checksums.
- Sync one way, as a mirror, or merge both ways, with every operation previewed first, undo, and a Sync History that can revert changes even after relaunching.
- Quick comparison by size and date for large photo and video backups.
- Export reports as Markdown or CSV, and patches in `git apply` format.
- Available in 23 languages.
- Free to try for a week, then a yearly subscription; Family Sharing included.
