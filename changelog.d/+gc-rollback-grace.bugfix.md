Rollback saves `restoring` before it swaps a published tree, and records `rollback_method` after the swap.
While `rolled_back` is unrecorded, garbage collection keeps the hidden trees and the generation directory of a complete run that has saved `restoring` or `restored`.
It also keeps them when a retired directory names that run in `.eb-staged-rebuild-complete`, and it reads that file from the directory without following a symbolic link.
For those kept trees, garbage collection starts the grace clock at `rolled_back_at` once rollback records `rolled_back`.
