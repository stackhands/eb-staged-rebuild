/-
  Data invariants for the fuzz seeds and the corpus check.
  Covers raw, seed, entry, checkFrames, checkFile, checkEntry and checkDir in zig/fuzz_corpus.zig
  and gateRuns in build.zig.
-/

import ComparatorChallenges.FuzzSeedsModel

theorem moved_seed_keeps_bytes :
    fsRaw (fsMove ⟨.file, fsSample⟩) = [100, 0, 47, 98] ∧ (fsMove ⟨.file, fsSample⟩).store = .source := by
  decide

theorem moved_seeds_keep_their_order :
    fsReplayed [fsMove ⟨.file, fsSample⟩, ⟨.file, [97]⟩, fsMove ⟨.file, []⟩] = [[100, 0, 47, 98], [97], []] ∧
      fsEntry [fsMove ⟨.file, [65, 66]⟩, ⟨.file, [67]⟩] = [2, 65, 66, 1, 67] := by
  decide

theorem seed_slices_fit_their_buffers :
    fsFits [4, 2, 2] [4096, 512, 512] = true ∧ fsFits [512] [512] = true ∧
      fsFits [513] [512] = false ∧ fsFits [4, 2] [4096] = false := by
  decide

theorem binary_name_refused (c : FsContent) :
    fsCheckFile .binary c = .binaryName := by
  cases c <;> decide

theorem binary_content_refused :
    fsCheckFile .plain .binary = .binaryContent := by
  decide

theorem other_entry_refused :
    fsCheckEntry .other = .notRegularFile ∧ fsCheckDir [fsGood, .other] = .notRegularFile := by
  decide

theorem plain_file_accepted :
    fsCheckFile .plain .text = .accepted ∧ fsCheckDir [fsGood, fsGood] = .accepted := by
  decide

theorem corpus_check_stops_at_first_refusal :
    fsCheckDir [fsGood, .file .plain .binary, .other] = .binaryContent ∧
      fsCheckDir [.file .binary .text, .file .plain .binary] = .binaryName := by
  decide

theorem every_run_waits_for_corpus :
    fsRunsStart 3 [fsGood, .file .plain .binary] = [false, false, false] ∧
      fsRunsStart 3 [fsGood] = [true, true, true] := by
  decide
