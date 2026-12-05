The stager makes a sealed staged directory owner-writable for one rewrite or rename, then puts its mode back.
On some filesystems that mode change replaces an access list, and the list stayed replaced.
The stager restores the list after the mode.
The rewrite and the rename flush the directory after that list is back.
A parent that has its own journal is flushed only after its recorded access list is written back.
That restore leaves the parent journal in place until the drop that already removes it.
At the destination, the seal journal stays through the directory flush.
It stays through the destination parent flush too.
The source parent is flushed after that removal.
A failed restore, or a failed flush before that removal, leaves the seal journal in place.
On an undone rename the source parent is flushed before the destination parent.
A parent with its own journal has its recorded access list written back before its own flush.
A failed write-back returns the refusal before the flush of that parent.
The write-back leaves the live mode as it is, so a parent stays usable when the journal recorded mode 0555.
A Portable Operating System Interface (POSIX) access list is fitted to that live mode on the write that stays.
Its owner entry and its other entry take the live mode.
A mask entry takes the group bits of the live mode.
With no mask entry, the group entry takes those bits.
Each named entry stays.
The stager writes a Network File System version 4 list and a General Parallel File System list as recorded.
On a parent that is not owner-writable, the recorded list is written while the mode is temporarily owner-writable.
The live mode comes back, and the fitted list is written again.
A later finish writes the parent journal back when the child journal is already gone.
That finish flushes the parent only when a journal was written back.
The stager refuses a seal whose directory name is empty, `.` or `..`.
