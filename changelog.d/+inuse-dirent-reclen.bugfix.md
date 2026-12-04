The in-use scan takes a directory name from the bytes inside its record, cut at the first NUL byte.
A header that does not fit is an error.
A record of length zero, or a record past the bytes read, is an error.
The name must hold at least one byte past the header.
A name with no NUL byte inside the record is an error.
On each of these errors `onTooLong` keeps the tree.
The scan stats an entry, with `AT_SYMLINK_NOFOLLOW` and `AT_NO_AUTOMOUNT`, only when its inode matches or its type is a directory or `DT_UNKNOWN`.
With `AT_NO_AUTOMOUNT`, statx on an automount point returns the autofs node and triggers no mount.
