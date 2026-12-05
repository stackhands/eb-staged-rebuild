The in-use directory walk keeps each open directory on the heap, with that level's own 8 KiB getdents buffer.
A chain of 3000 directories now finishes on a 64 KiB thread stack.
The recursive walk overflowed that stack.
A file fifty directories down still comes from the directory that lists it.
