/-
  Data invariants for a failed recovery or a failed landed retry of a swap.
  Covers recoverEntries, previewRecover, PreviewDisk.recover and previewHoldRename in zig/swap.zig,
  recoverPair, swapPair, persistLandedStop and stopIfLanded in zig/run.zig,
  outcome in zig/admin.zig, and recoverInterrupted and swapDirectories in zig-common's src/swap.zig.
-/

import ComparatorChallenges.RecoverStopModel

theorem refused_plain_recovery_needs_intervention (s : RsShape) :
    (rsRecover .plain s .first (rsStart s 17 42)).outcome = .intervene ∧
      (rsRecover .plain s .first (rsStart s 17 42)).landed = true ∧
      (rsRecover .plain .swapped .second (rsStart .swapped 17 42)).outcome = .intervene ∧
      (rsRecover .plain .swapped .second (rsStart .swapped 17 42)).landed = true := by
  cases s <;> decide

theorem refused_linked_recovery_stays_failed (s : RsShape) :
    (rsRecover .linked s .first (rsStart s 17 42)).outcome = .failed ∧
      (rsRecover .linked s .first (rsStart s 17 42)).landed = false ∧
      (rsRecover .linked .swapped .second (rsStart .swapped 17 42)).outcome = .intervene := by
  cases s <;> decide

theorem preview_gives_the_recovery_outcome (p : RsPair) (s : RsShape) (closed : Bool) :
    (rsPreview p closed (rsStart s 17 42)).outcome =
      (rsRecover p s (if closed then .first else .none) (rsStart s 17 42)).outcome := by
  cases p <;> cases s <;> cases closed <;> decide

theorem preview_records_and_moves_nothing (p : RsPair) (s : RsShape) (closed : Bool) :
    rsRecord (rsPreview p closed (rsStart s 17 42)) = false ∧
      (rsPreview p closed (rsStart s 17 42)).names = rsStart s 17 42 := by
  cases p <;> cases s <;> cases closed <;> decide

theorem recovery_keeps_both_trees :
    rsSample = [⟨0, 42, 17⟩, ⟨0, 42, 17⟩, ⟨17, 42, 0⟩] ∧
      (rsRecover .plain .swapped .first (rsStart .swapped 17 42)).names = ⟨42, 0, 17⟩ := by
  decide

theorem failed_retry_flush_needs_intervention :
    rsRetry false ⟨42, 17, 0⟩ = ⟨.intervene, true, ⟨42, 17, 0⟩⟩ ∧
      rsRetry true ⟨42, 17, 0⟩ = ⟨.ok, false, ⟨42, 17, 0⟩⟩ := by
  decide

theorem only_a_plain_stop_is_recorded (p : RsPair) (s : RsShape) (f : RsFault) :
    rsRecord (rsRecover p s f (rsStart s 17 42)) =
      decide (p = .plain ∧ ((f = .first) ∨ ((f = .second) ∧ (s = .swapped)))) := by
  cases p <;> cases s <;> cases f <;> decide

theorem recorded_stop_keeps_the_names (p : RsPair) (s : RsShape) :
    rsAgain true p s (rsStart s 17 42) = ⟨.intervene, true, rsStart s 17 42⟩ ∧
      (rsAgain false p s (rsStart s 17 42)).names = ⟨17, 42, 0⟩ := by
  cases p <;> cases s <;> decide

theorem recorded_stop_skips_the_restore :
    rsUndo (rsRecover .plain .swapped .second (rsStart .swapped 17 42)) = false ∧
      rsUndo (rsRecover .linked .aside .first (rsStart .aside 17 42)) = true ∧
      rsUndo (rsRecover .plain .aside .none (rsStart .aside 17 42)) = false := by
  decide

theorem both_refusals_exit_2 :
    rsExit .failed = 2 ∧ rsExit .intervene = 2 ∧ rsExit .ok = 0 := by
  decide
