/-
  Data invariants for status --unfinished in zig/unfinished.zig and zig/main.zig.
  Covers next, select and selectAmong in zig/unfinished.zig, and cmdStatus and unfinishedOption in zig/main.zig.
-/

import ComparatorChallenges.UnfinishedModel

theorem every_state_is_classified (k : UKind) (s : UState) (o t r l h : Bool) :
    (uNext ⟨k, s, o, t, r, l, h⟩).isSome = uNeeds k s o l := by
  cases k <;> cases s <;> cases o <;> cases t <;> cases r <;> cases l <;> cases h <;> simp [uNext, uLanded, uHeld, uTable, uNeeds]

theorem resume_states_name_resume (f : UFacts) :
    (uNext f = some .resume) ↔
      (f.kind = .rebuild ∧ uResumeContinues f.state = true ∧ f.landed = false ∧ f.held = false) := by
  obtain ⟨k, s, o, t, r, l, h⟩ := f
  cases k <;> cases s <;> cases o <;> cases t <;> cases r <;> cases l <;> cases h <;> simp [uNext, uLanded, uHeld, uTable, uResumeContinues]

theorem interrupted_rollback_names_rollback (t r h : Bool) :
    uNext ⟨.rebuild, .complete, true, t, r, false, h⟩ = some .rollback ∧
      uNext ⟨.rebuild, .rollingBack, false, true, r, false, h⟩ = some .rollbackTo ∧
      uNext ⟨.forward, .complete, true, t, r, false, h⟩ = some .rollback := by
  cases t <;> cases r <;> cases h <;> simp [uNext, uLanded, uHeld, uTable]

theorem selected_is_ordered_subset (js : List UFacts) :
    (uSelect js).Sublist js := by
  exact List.filter_sublist

theorem selected_holds_every_unfinished (js : List UFacts) (f : UFacts) :
    f ∈ uSelect js ↔ f ∈ js ∧ (uNext f).isSome = true := by
  simp [uSelect]

theorem plain_status_without_unfinished (js : List UFacts) :
    uStatus false js = js ∧ uStatus true js = uSelect js := by
  simp [uStatus]

theorem only_full_unfinished_option :
    uOption ['u'] = false ∧ uOption ['u', 'n', 'f', 'i', 'n', 'i', 's', 'h', 'e', 'd'] = true := by
  decide

theorem landed_stop_names_intervention (s : UState) (o t r h : Bool) :
    uNext ⟨.rebuild, s, o, t, r, true, h⟩ = some .intervene := by
  simp [uNext, uLanded]

theorem held_resume_names_intervention (s : UState) (o t r : Bool) :
    uResumeContinues s = true → uNext ⟨.rebuild, s, o, t, r, false, true⟩ = some .intervene := by
  cases s <;> simp [uNext, uLanded, uHeld, uResumeContinues]

theorem shared_landed_stop_names_intervention (o r h o' r' h' : Bool) :
    uAmong [⟨.rebuild, .rollingBack, o, true, r, true, h⟩]
        ⟨.rebuild, .rollingBack, o', true, r', false, h'⟩ = some .intervene ∧
      uAmong [⟨.rebuild, .rollingBack, o, true, r, true, h⟩]
        ⟨.rebuild, .rollingBack, o', false, r', false, h'⟩ = some .rollback := by
  simp [uAmong, uShares, uRollsBack, uNext, uLanded, uHeld, uTable]

theorem complete_landed_stop_names_intervention (o h o' r' h' : Bool) :
    uAmong [⟨.rebuild, .complete, o, false, true, true, h⟩]
        ⟨.rebuild, .rollingBack, o', true, r', false, h'⟩ = some .intervene ∧
      uAmong [⟨.rebuild, .complete, o, false, false, true, h⟩]
        ⟨.rebuild, .rollingBack, o', true, r', false, h'⟩ = some .rollbackTo := by
  simp [uAmong, uShares, uCovers, uRollsBack, uNext, uLanded, uHeld, uTable]
