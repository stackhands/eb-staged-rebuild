/-
  Shared vocabulary for the theorems of formal/RollbackPreview.lean.
  exitCode, lockRefusal and lockDisk model the exit status and the lock handling of rollback in zig/admin.zig and preview in zig/rootlock.zig.
  recoveredLive and recoveredOther model the paths that previewRecover in zig/swap.zig returns.
  previewStatus models how previewLedger in zig/publish.zig reads an outbox event.
  chainLive, chainIntentWith and intentEntry model the chain preview of previewRollbackTo in zig/run.zig.
  restoredIntent, previewRefusal and previewStuck model the one-run preview of previewRollbackRun in zig/run.zig.
-/

def exitCode (refused dry : Bool) : Nat :=
  if refused then 2 else if dry then 0 else 0

def previewWrites (write : Bool) : Bool :=
  write

def namesRestore (skip : Bool) : Bool :=
  !skip

inductive Disk where
  | untouched
  | written
  deriving DecidableEq, Repr

def lockDisk (dry : Bool) : Disk :=
  if dry then Disk.untouched else Disk.written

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

inductive Outbox where
  | pending
  | acknowledged
  deriving DecidableEq, Repr

/-- A preview reads an undelivered outbox event as delivered. -/
def previewStatus (e : Outbox) : Outbox :=
  match e with
  | .pending => .acknowledged
  | .acknowledged => .acknowledged

def lockRefusal (busy : Bool) (dry : Bool) : Nat :=
  if busy then 2 else if dry then 0 else 0

/-- The live path a chain preview reads after an interrupted fallback hold of the live pair.
`skipLive` leaves that pair on disk once an adjacent pair has been recorded. -/
def chainLive (pairs : Nat) (hold : Hold) (skipLive : Bool) : String :=
  if skipLive && pairs > 1 then "live" else recoveredLive hold true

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

/-- True when a chain preview writes while it reads the swap intents. -/
def chainIntentWrites (dry : Bool) : Bool :=
  !dry

/-- The exit status of a chain preview whose one done pair carries `intent`.
Clearing that intent stops only on a directory.
`readDone` reads the done pair's intent as a swap would. -/
def chainDone (intent : Intent) (readDone : Bool) : Nat :=
  if readDone then
    chainIntentWith 0 [intent, Intent.absent] false false
  else
    chainIntentWith 1 [intent, Intent.absent] false false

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

/-- True when a chain preview prints a would-undo line for exit status `code`. -/
def chainUndo (code : Nat) : Bool :=
  code == 0

/-- The exit status of a one-run preview of a tree that is already restored.
`skipClear` leaves that pair's intent unread. -/
def restoredIntent (intent : Intent) (skipClear : Bool) : Nat :=
  if !skipClear && intent == Intent.directory then 2 else 0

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
