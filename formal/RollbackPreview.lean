/-
  Data invariants for previewRollbackRun and previewRollbackTo in zig/run.zig,
  previewRetire in zig/admin.zig, previewRollback in zig/forward.zig,
  preview in zig/rootlock.zig, and previewRecover in zig/swap.zig.
  The same checks cover the dry-run path of rollback in zig/admin.zig.
-/

import ComparatorChallenges.RollbackPreviewModel

theorem refused_preview_exits_2 (dry : Bool) :
    exitCode true dry = 2 := by
  cases dry <;> decide

theorem preview_writes_nothing :
    previewWrites false = false := by
  decide

theorem preview_names_the_restore :
    namesRestore false = true := by
  decide

theorem preview_lock_leaves_disk :
    lockDisk true = Disk.untouched := by
  decide

theorem commit_lock_writes_lock_files :
    lockDisk false = Disk.written := by
  decide

theorem preview_reads_hold_as_live (h : Hold) :
    (h != Hold.absent → recoveredLive h true = "hold") ∧
    (h = Hold.absent → recoveredLive h true = "live") := by
  cases h <;> decide

theorem preview_reads_recovered_other :
    recoveredOther Hold.otherMissing true = "live" := by
  decide

theorem preview_treats_pending_as_delivered (e : Outbox) :
    previewStatus e = Outbox.acknowledged := by
  cases e <;> decide

theorem preview_refuses_a_held_lock (dry : Bool) :
    lockRefusal true dry = 2 := by
  cases dry <;> decide

theorem chain_preview_recovers_the_live_hold (pairs : Nat) :
    chainLive pairs Hold.liveMissing false = "hold" := by
  simp [chainLive, recoveredLive]

theorem chain_preview_refuses_an_unreadable_swap_intent :
    chainIntent 2 Intent.unreadable false = 2 := by
  decide

theorem chain_preview_refuses_an_intent_it_cannot_clear :
    chainIntentWith 1 [Intent.directory, Intent.absent, Intent.absent] false false = 2 := by
  decide

theorem chain_preview_matches_rollback_on_swap_intents (done : Nat) (intents : List Intent) :
    chainIntentWith done intents false false = rollbackIntent done intents := by
  simp [chainIntentWith, rollbackIntent]

theorem chain_preview_intent_writes_nothing :
    chainIntentWrites true = false := by
  decide

theorem chain_preview_clears_an_unreadable_done_intent :
    chainDone Intent.unreadable false = 0 := by
  decide

theorem chain_preview_reads_the_exchanged_entry :
    exchangedEntry true = "exchanged" := by
  decide

theorem chain_preview_reads_a_recovered_hold :
    heldEntry Seat.hold = "hold" := by
  decide

theorem chain_preview_reads_the_entry_on_the_disk :
    intentEntry true Seat.hold = "exchanged" ∧ intentEntry false Seat.hold = "hold" := by
  let _ := String.ofList []
  let _ := Char.ofNat 0
  decide

theorem chain_preview_refusal_names_no_undo :
    chainUndo (chainIntent 2 Intent.unreadable false) = false := by
  decide

theorem restored_preview_refuses_a_directory_intent :
    restoredIntent Intent.directory false = 2 := by
  decide

theorem one_run_preview_matches_rollback_refusal (restored : Bool) (intent : Intent) :
    previewRefusal restored intent false = rollbackRefusal restored intent := by
  cases restored <;> cases intent <;> decide

theorem one_run_preview_reports_a_failed_restore (failed stuck : Bool) :
    previewStuck failed stuck false = rollbackStuck failed stuck := by
  cases failed <;> cases stuck <;> decide
