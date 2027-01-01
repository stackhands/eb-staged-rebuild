/-
  Data invariants for unpublished in zig/generations.zig.
  Covers unpublished and printUnpublished, the unchanged-state records, and, in zig/main.zig, listShowsNewOptions, newListOption and cmdList.
-/

import ComparatorChallenges.UnpublishedModel

-- Comparator's kernel does not replay the `decide` proof of this goal.
theorem every_listed_generation_is_unpublished :
    (listed sample).all (fun g => unpublished g.state) = true := by
  simp [listed, sample, unpublished, published]

theorem every_listed_generation_is_unpublished_any (gs : List Gen) :
    (listed gs).all (fun g => unpublished g.state) = true := by
  simp [listed]
  intro g _
  cases g.onDisk <;> cases unpublished g.state <;> simp

theorem a_relative_state_root_lists_an_absolute_path :
    unpublishedPath workCwd ⟨false, ["state"]⟩ "r10" = ⟨true, ["work", "state", "generations", "r10"]⟩ ∧
      unpublishedPath workCwd ⟨true, ["state"]⟩ "r10" = ⟨true, ["state", "generations", "r10"]⟩ := by
  decide

theorem an_atime_change_leaves_the_state_record :
    stateRecord ⟨420, 10, 20, 30⟩ = stateRecord ⟨420, 10, 20, 31⟩ := by
  decide

theorem a_ctime_change_moves_the_state_record :
    stateRecord ⟨420, 10, 20, 30⟩ != stateRecord ⟨420, 10, 21, 30⟩ := by
  decide

theorem a_state_root_prefix_takes_the_next_token :
    listShowsNewOptions [.list, .statePrefix, .help] = false ∧
      listShowsNewOptions [.list, .statePrefix, .unpublished] = false ∧
      listShowsNewOptions [.list, .stateRoot, .help] = false ∧
      listShowsNewOptions [.list, .stateRootValue, .help] = true ∧
      listShowsNewOptions [.list, .statePrefix, .value, .help] = true := by
  decide

theorem an_option_prefix_shows_the_new_options :
    listShowsNewOptions [.list, .helpPrefix] = true ∧
      listShowsNewOptions [.list, .stateRootValue, .unpublishedPrefix] = true ∧
      listShowsNewOptions [.list, .stateRoot, .value, .unpublishedPrefix] = true ∧
      listShowsNewOptions [.list, .statePrefix, .helpPrefix] = false ∧
      listShowsNewOptions [.list, .stateRoot, .unpublishedPrefix] = false := by
  decide

theorem unpublished_journals_come_from_the_absolute_state_root :
    unpublishedJournalDir .plain = unpublishedGenerationDir .plain ∧
      unpublishedJournalDir .symlink = .lex ∧
      unpublishedJournalDir .missing = .lex ∧
      unpublishedJournalDir .symlink = unpublishedGenerationDir .symlink ∧
      unpublishedJournalDir .missing = unpublishedGenerationDir .missing ∧
      plainListJournalDir .symlink = .followed ∧
      plainListJournalDir .missing = .absent := by
  decide
