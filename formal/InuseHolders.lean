/-
  Data invariants for the holders and the scan lock of the in-use tests.
  Covers holdLongFile, dieWithParent, lockScans and unlockScans in zig/inuse.zig and the hold action in tests/builders_child.zig.
  A living holder that keeps the lock follows holdLongCwd, holdXdev and holdDeepCwd.
-/

import ComparatorChallenges.InuseHoldersModel

theorem chosen_holder_runs_at_scan (h : IuHost) (l : IuLead) :
    iuPhaseAtScan h iuPick l = .running ∧ iuScans (iuPhaseAtScan h iuPick l) = true := by
  cases h <;> cases l <;> decide

theorem scan_follows_start_or_refusal (h : IuHost) (p : IuProg) (l : IuLead) :
    iuPhaseAtScan h p l = iuWant h p ∧ iuScans (iuPhaseAtScan h p l) = (iuWant h p == .running) := by
  cases h <;> cases p <;> cases l <;> decide

theorem idle_trees_stay_unused (k : IuHeld) (o : IuOrder) :
    (iuRun k o).first.idleMarked = false ∧ (iuRun k o).second.idleMarked = false := by
  cases k <;> cases o <;> decide

theorem both_processes_finish (k : IuHeld) (o : IuOrder) :
    (iuRun k o).first.stage = 3 ∧ (iuRun k o).second.stage = 3 := by
  cases k <;> cases o <;> decide

theorem lock_passes_on_after_kill (k : IuHeld) (d : IuKill) :
    (iuNext k d).stage = 3 ∧ (iuNext k d).idleMarked = false := by
  cases k <;> cases d <;> decide
