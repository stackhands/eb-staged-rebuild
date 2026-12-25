inductive Outbox where
  | pending
  | acknowledged
  deriving DecidableEq, Repr

def previewStatus (e : Outbox) : Outbox :=
  e

theorem preview_treats_pending_as_delivered (e : Outbox) :
    previewStatus e = Outbox.acknowledged := by
  cases e <;> decide
