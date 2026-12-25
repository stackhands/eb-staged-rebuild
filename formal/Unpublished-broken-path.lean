structure GenPath where
  absolute : Bool
  parts : List String
  deriving DecidableEq, Repr

def unpublishedPath (_cwd root : GenPath) (run : String) : GenPath :=
  { absolute := root.absolute, parts := root.parts ++ ["generations", run] }

def workCwd : GenPath := ⟨true, ["work"]⟩

theorem a_relative_state_root_lists_an_absolute_path :
    unpublishedPath workCwd ⟨false, ["state"]⟩ "r10" = ⟨true, ["work", "state", "generations", "r10"]⟩ ∧
      unpublishedPath workCwd ⟨true, ["state"]⟩ "r10" = ⟨true, ["state", "generations", "r10"]⟩ := by
  decide
