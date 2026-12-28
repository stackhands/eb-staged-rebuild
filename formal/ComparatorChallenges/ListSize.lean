import ComparatorChallenges.ListSizeModel

theorem link_adds_nothing (e : SizeEntry) (es : List SizeEntry) :
    sizeBytes ({ e with kind := .link } :: es) = sizeBytes es := by
  sorry

theorem second_name_counted_once (e : SizeEntry) (es : List SizeEntry) :
    sizeCounts e = true → sizeBytes (e :: e :: es) = sizeBytes (e :: es) := by
  sorry

theorem other_mount_adds_nothing (e : SizeEntry) (es : List SizeEntry) :
    sizeBytes ({ e with sameMount := false } :: es) = sizeBytes es ∧
      sizeBytes ({ e with mountRoot := true } :: es) = sizeBytes es := by
  sorry

theorem total_is_sum_of_listed (xs : List Nat) (x : Nat) :
    sizeTotal (xs ++ [x]) = sizeTotal xs + x := by
  sorry

theorem plain_listing_without_size (line : String) (bytes : Nat) :
    sizeLine false line bytes = line ∧
      sizeLine true line bytes = line ++ "  " ++ toString bytes ++ " bytes" := by
  sorry

theorem short_s_stays_state_root :
    sizeOption ['s'] = false ∧ sizeOption ['s', 'i'] = true ∧
      sizeOption ['s', 'i', 'z'] = true ∧ sizeOption ['s', 'i', 'z', 'e'] = true := by
  sorry

theorem finished_walks_leave_no_ledger (ws : List Nat) :
    walksLeft 0 ws = 0 := by
  sorry
