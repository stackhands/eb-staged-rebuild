inductive RootForm where
  | plain
  | symlink
  | missing
  deriving DecidableEq, Repr

inductive RootDir where
  | lex
  | followed
  | absent
  deriving DecidableEq, Repr

def givenDir : RootForm → RootDir
  | .plain => .lex
  | .symlink => .followed
  | .missing => .absent

def absoluteDir (_ : RootForm) : RootDir := .lex

def unpublishedJournalDir (f : RootForm) : RootDir := absoluteDir f

def unpublishedGenerationDir (f : RootForm) : RootDir := absoluteDir f

def plainListJournalDir (f : RootForm) : RootDir := absoluteDir f

theorem unpublished_journals_come_from_the_absolute_state_root :
    unpublishedJournalDir .plain = unpublishedGenerationDir .plain ∧
      unpublishedJournalDir .symlink = .lex ∧
      unpublishedJournalDir .missing = .lex ∧
      unpublishedJournalDir .symlink = unpublishedGenerationDir .symlink ∧
      unpublishedJournalDir .missing = unpublishedGenerationDir .missing ∧
      plainListJournalDir .symlink = .followed ∧
      plainListJournalDir .missing = .absent := by
  decide
