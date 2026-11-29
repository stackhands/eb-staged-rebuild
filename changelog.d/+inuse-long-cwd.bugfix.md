Garbage collection now keeps a tree in use when `readlink` cannot return a long working directory or open file path.
On `ENAMETOOLONG`, the scan compares device and inode.
A file on the same device uses its directory, and the executable link receives the same check.
A different device keeps the tree, since a mount inside the tree may hold the path.
A full `readlink` buffer keeps every tree the prefix can still name, so a cut inside a shorter neighbour does not hide the real tree.
Other errors also keep the tree, unless the process or path is gone.
A walk that reaches `path_max` steps keeps the tree as well.
