/-
  Data invariants for list --size in zig/listsize.zig and zig/main.zig.
  Covers counts, Ledger.take, listedTotal, treeBytes, printSized and printUnpublishedSized in zig/listsize.zig, and sizeOption and listAsksSize in zig/main.zig.
-/

import ComparatorChallenges.ListSizeModel

theorem link_adds_nothing (e : SizeEntry) (es : List SizeEntry) :
    sizeBytes ({ e with kind := .link } :: es) = sizeBytes es := by
  simp [sizeBytes, sizeLedger, sizeCounts]

theorem second_name_counted_once (e : SizeEntry) (es : List SizeEntry) :
    sizeCounts e = true → sizeBytes (e :: e :: es) = sizeBytes (e :: es) := by
  intro h
  simp [sizeBytes, sizeLedger, sizeSeen, h]

theorem other_mount_adds_nothing (e : SizeEntry) (es : List SizeEntry) :
    sizeBytes ({ e with sameMount := false } :: es) = sizeBytes es ∧
      sizeBytes ({ e with mountRoot := true } :: es) = sizeBytes es := by
  simp [sizeBytes, sizeLedger, sizeCounts]

theorem total_is_sum_of_listed (xs : List Nat) (x : Nat) :
    sizeTotal (xs ++ [x]) = sizeTotal xs + x := by
  induction xs with
  | nil => simp [sizeTotal]
  | cons y ys ih => simp [sizeTotal, ih, Nat.add_assoc]

theorem plain_listing_without_size (line : String) (bytes : Nat) :
    sizeLine false line bytes = line ∧
      sizeLine true line bytes = line ++ "  " ++ toString bytes ++ " bytes" := by
  simp [sizeLine]

theorem short_s_stays_state_root :
    sizeOption ['s'] = false ∧ sizeOption ['s', 'i'] = true ∧
      sizeOption ['s', 'i', 'z'] = true ∧ sizeOption ['s', 'i', 'z', 'e'] = true := by
  decide

theorem finished_walks_leave_no_ledger (ws : List Nat) :
    walksLeft 0 ws = 0 := by
  induction ws with
  | nil => rfl
  | cons _ rest ih => exact ih
