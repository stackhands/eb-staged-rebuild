Publish, resume and plan now refuse a stage path when a symlink or a non-directory sits on it between the generation and the install directory.
The sealed rename, a mode change, and the prefix rewrite stop before they change anything.
A symlink above the generation is still followed, and a link inside an install stays as it is.
The same refusal covers a relative path, a trailing slash, and a path of 4096 bytes or more.
A stage that is being rebuilt is removed without following links.
When a flush fails after a swap has put the new names in place, the new names stay, and resume and rollback of an owning run stop for intervention.
