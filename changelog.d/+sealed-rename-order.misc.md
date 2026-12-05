An undone sealed rename reads the access list while the directory stays owner-writable.
It reads that list again after the mode returns.
A failed flush of the source parent on that undo leaves the seal journal in place.
A sealed rename refuses to finish when the directory flush fails after the mode returns.
The second prepare of an already moved directory applies the mode the journal recorded.
It removes the journal only after the destination parent is flushed.
The seal journal stays in place when that destination flush fails.
That failure covers the first rename and the prepare that finds the directory already moved.
A sealed rename flushes the destination parent before the source parent.
An undone rename flushes the source parent before the destination parent.
A new seal flushes the journal parent before the directory is made owner-writable.
A resumed seal flushes that same parent before the write bit returns.
A parent that has its own journal is flushed only after its list is back.
That journal file is still present at the flush.
That record covers a dropped child journal, a re-armed seal, a restored seal, and an undone rename.
A sealed open of a final symbolic link is refused, and the target directory keeps its mode.
A completion file written into a directory without owner write permission leaves that mode in place.
That completion file flushes the directory only after the mode returns.
A test can fail the flush of one named directory.
Recording mode 0555 in a parent journal leaves that parent owner-writable during a re-armed rename, a resumed rename, and a new child seal.
A parent that is not owner-writable returns to that mode after its access list is written back.
The source parent of an undone rename gets its access list back before its flush.
Writing each undo parent's journal back precedes that parent's flush.
The next finish puts the parent list back when the previous finish had already removed the child journal.
Refusal from a failed parent write-back comes before that parent's flush, and the parent journal stays.
After a successful write-back, a failed undo parent flush still leaves the child journal and both parent journals in place.
An owner-writable parent keeps mode 0755 when its journal records a Portable Operating System Interface (POSIX) access list taken at mode 0555.
A named user entry in that list stays, and creating a directory in the parent succeeds.
A second owner-writable parent takes its owner, mask and other entries from the live mode.
A parent left at mode 0555 keeps that mode when the recorded class entries differ from it.
A failed list write on a sealed parent puts that parent's mode back.
The access-list write sees owner write on a parent that lacked it.
A missing child journal does not flush a parent whose list write-back failed.
A parent path that escapes the prefix is refused.
A resumed finish restores a parent list after a crash between its mode changes.
That same finish flushes the parent after the list write-back and drops the child journal while the parent stays writable.
An undone rename flushes a parent at its live mode when that journal records mode 0555.
A resumed sealed rename ends at the recorded parent mode after a crash between the mode changes.
