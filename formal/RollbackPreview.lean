/-
  Data invariants for previewRollbackRun and previewRollbackTo in zig/run.zig,
  previewRetire in zig/admin.zig, previewRollback in zig/forward.zig,
  preview in zig/rootlock.zig, and previewRecover in zig/swap.zig.
  The same checks cover the dry-run path of rollback in zig/admin.zig.
-/

def exitCode (refused dry : Bool) : Nat :=
  if refused then 2 else if dry then 0 else 0

theorem refused_preview_exits_2 (dry : Bool) :
    exitCode true dry = 2 := by
  cases dry <;> decide

def previewWrites (write : Bool) : Bool :=
  write

theorem preview_writes_nothing :
    previewWrites false = false := by
  decide

def namesRestore (skip : Bool) : Bool :=
  !skip

theorem preview_names_the_restore :
    namesRestore false = true := by
  decide

inductive Disk where
  | untouched
  | written
  deriving DecidableEq, Repr

def lockDisk (dry : Bool) : Disk :=
  if dry then Disk.untouched else Disk.written

theorem preview_lock_leaves_disk :
    lockDisk true = Disk.untouched := by
  decide

theorem commit_lock_writes_lock_files :
    lockDisk false = Disk.written := by
  decide

inductive Hold where
  | absent
  | liveMissing
  | otherMissing
  deriving DecidableEq, Repr

/-- The path a preview reads as the live tree after an interrupted fallback swap. -/
def recoveredLive (hold : Hold) (simulate : Bool) : String :=
  match hold with
  | .absent => "live"
  | .liveMissing => if simulate then "hold" else "live"
  | .otherMissing => if simulate then "hold" else "live"

def recoveredOther (hold : Hold) (simulate : Bool) : String :=
  match hold with
  | .absent => "other"
  | .liveMissing => "other"
  | .otherMissing => if simulate then "live" else "other"

theorem preview_reads_hold_as_live (h : Hold) :
    (h != Hold.absent → recoveredLive h true = "hold") ∧
    (h = Hold.absent → recoveredLive h true = "live") := by
  cases h <;> decide

theorem preview_reads_recovered_other :
    recoveredOther Hold.otherMissing true = "live" := by
  decide

inductive Outbox where
  | pending
  | acknowledged
  deriving DecidableEq, Repr

/-- A preview reads an undelivered outbox event as delivered. -/
def previewStatus (e : Outbox) : Outbox :=
  match e with
  | .pending => .acknowledged
  | .acknowledged => .acknowledged

theorem preview_treats_pending_as_delivered (e : Outbox) :
    previewStatus e = Outbox.acknowledged := by
  cases e <;> decide

def lockRefusal (busy : Bool) (dry : Bool) : Nat :=
  if busy then 2 else if dry then 0 else 0

theorem preview_refuses_a_held_lock (dry : Bool) :
    lockRefusal true dry = 2 := by
  cases dry <;> decide

/-- The live path a chain preview reads after an interrupted fallback hold of the live pair.
`skipLive` leaves that pair on disk once an adjacent pair has been recorded. -/
def chainLive (pairs : Nat) (hold : Hold) (skipLive : Bool) : String :=
  if skipLive && pairs > 1 then "live" else recoveredLive hold true

theorem chain_preview_recovers_the_live_hold (pairs : Nat) :
    chainLive pairs Hold.liveMissing false = "hold" := by
  simp [chainLive, recoveredLive]

/-- The swap intent beside one retired path of a chain.
`absent` is no intent, or one that matches the trees. -/
inductive Intent where
  | absent
  | unreadable
  | directory
  deriving DecidableEq, Repr

/-- The exit status of `rollbackTo` over a chain whose retired paths carry `intents`.
The first `done` pairs already hold their own trees, so their intents are cleared,
and only a directory stops that. Every later pair's intent is read before its swap. -/
def rollbackIntent (done : Nat) (intents : List Intent) : Nat :=
  if (intents.take done).any (· == Intent.directory) ||
      (intents.drop done).any (· != Intent.absent) then 2 else 0

/-- The exit status of a chain preview over the same pairs.
`skip` leaves the intents of the pairs it would swap unread.
`skipClear` leaves the intents of the done pairs unread. -/
def chainIntentWith (done : Nat) (intents : List Intent) (skip skipClear : Bool) : Nat :=
  if (!skipClear && (intents.take done).any (· == Intent.directory)) ||
      (!skip && (intents.drop done).any (· != Intent.absent)) then 2 else 0

/-- The exit status of a chain preview when `pairs` retired paths carry `intent`.
`skip` leaves those intents unread. -/
def chainIntent (pairs : Nat) (intent : Intent) (skip : Bool) : Nat :=
  chainIntentWith 0 (List.replicate pairs intent) skip false

theorem chain_preview_refuses_an_unreadable_swap_intent :
    chainIntent 2 Intent.unreadable false = 2 := by
  decide

theorem chain_preview_refuses_an_intent_it_cannot_clear :
    chainIntentWith 1 [Intent.directory, Intent.absent, Intent.absent] false false = 2 := by
  decide

theorem chain_preview_matches_rollback_on_swap_intents (done : Nat) (intents : List Intent) :
    chainIntentWith done intents false false = rollbackIntent done intents := by
  simp [chainIntentWith, rollbackIntent]

/-- True when a chain preview writes while it reads the swap intents. -/
def chainIntentWrites (dry : Bool) : Bool :=
  !dry

theorem chain_preview_intent_writes_nothing :
    chainIntentWrites true = false := by
  decide

/-- The exit status of a chain preview whose one done pair carries `intent`.
Clearing that intent stops only on a directory.
`readDone` reads the done pair's intent as a swap would. -/
def chainDone (intent : Intent) (readDone : Bool) : Nat :=
  if readDone then
    chainIntentWith 0 [intent, Intent.absent] false false
  else
    chainIntentWith 1 [intent, Intent.absent] false false

theorem chain_preview_clears_an_unreadable_done_intent :
    chainDone Intent.unreadable false = 0 := by
  decide

inductive Seat where
  | named
  | hold
  deriving DecidableEq, Repr

/-- The entry a chain preview stats for a later pair.
A prior exchange leaves the other entry.
Otherwise a hold is read from the hold. -/
def exchangedEntry (prior : Bool) : String :=
  if prior then "exchanged" else "recovered"

def heldEntry (seat : Seat) : String :=
  match seat with
  | .hold => "hold"
  | .named => "named"

def intentEntry (prior : Bool) (seat : Seat) : String :=
  if prior then exchangedEntry prior else heldEntry seat

theorem chain_preview_reads_the_exchanged_entry :
    exchangedEntry true = "exchanged" := by
  decide

theorem chain_preview_reads_a_recovered_hold :
    heldEntry Seat.hold = "hold" := by
  decide

theorem chain_preview_reads_the_entry_on_the_disk :
    intentEntry true Seat.hold = "exchanged" ∧ intentEntry false Seat.hold = "hold" := by
  decide

/-- True when a chain preview prints a would-undo line for exit status `code`. -/
def chainUndo (code : Nat) : Bool :=
  code == 0

theorem chain_preview_refusal_names_no_undo :
    chainUndo (chainIntent 2 Intent.unreadable false) = false := by
  decide

/-- The exit status of a one-run preview of a tree that is already restored.
`skipClear` leaves that pair's intent unread. -/
def restoredIntent (intent : Intent) (skipClear : Bool) : Nat :=
  if !skipClear && intent == Intent.directory then 2 else 0

theorem restored_preview_refuses_a_directory_intent :
    restoredIntent Intent.directory false = 2 := by
  decide

/-- The refusal a one-run rollback prints. -/
inductive Refusal where
  | none
  | read
  | clear
  | restoreClear
  | restoreOther
  deriving DecidableEq, Repr

/-- The refusal of `rollbackRun` when the pair's retired path carries `intent`.
A tree that is not yet restored reads the intent before its swap.
A failed step falls back to restorePublished, which clears the same intent,
so a directory there ends with restorePublished's refusal. -/
def rollbackRefusal (restored : Bool) (intent : Intent) : Refusal :=
  if intent == Intent.directory then .restoreClear
  else if !restored && intent == Intent.unreadable then .read
  else .none

/-- The refusal of a one-run preview of the same pair.
`bare` keeps the first refusal and skips restorePublished. -/
def previewRefusal (restored : Bool) (intent : Intent) (bare : Bool) : Refusal :=
  if intent == Intent.directory then (if bare then .clear else .restoreClear)
  else if !restored && intent == Intent.unreadable then .read
  else .none

theorem one_run_preview_matches_rollback_refusal (restored : Bool) (intent : Intent) :
    previewRefusal restored intent false = rollbackRefusal restored intent := by
  cases restored <;> cases intent <;> decide

/-- The refusal of `rollbackRun` when a failed step falls back to restorePublished.
`stuck` is a pair that restorePublished cannot put back. -/
def rollbackStuck (failed stuck : Bool) : Refusal :=
  if !failed then .none
  else if stuck then .restoreOther
  else .read

/-- The refusal of a one-run preview after a failed step.
`bare` keeps the first refusal and skips restorePublished. -/
def previewStuck (failed stuck bare : Bool) : Refusal :=
  if !failed then .none
  else if stuck && !bare then .restoreOther
  else .read

theorem one_run_preview_reports_a_failed_restore (failed stuck : Bool) :
    previewStuck failed stuck false = rollbackStuck failed stuck := by
  cases failed <;> cases stuck <;> decide
