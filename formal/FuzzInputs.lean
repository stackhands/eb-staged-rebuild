/-
  Data invariants for the fuzz step and the parsers it checks.
  gate and leaves model staysInside in zig/fuzz_scratch.zig.
  fuzzMode, fuzzLimit and replay model the fuzz step in build.zig.
  rootAt models parseRoot in zig/modulefile.zig.
  rewrite models replacePath in zig/modulefile.zig.
  replaceModel and oracleModel model the boundary after an old root in replacePath and expectedReplace.
  journalAccepts models loadJournalFd in zig/main.zig.
  configAccepts models loadConfig in zig/publish.zig.
  walkUnder models classifyUnder in zig/pathwalk.zig.
  unescape models unescape in zig/inuse.zig.
  strOf models str in zig/pyfmt.zig.
-/

import ComparatorChallenges.Model

theorem scratch_gate_stays_inside (nul absolute : Bool) (x y z : Part) :
    gate true ⟨nul, absolute, [x, y, z]⟩ = true → leaves ⟨nul, absolute, [x, y, z]⟩ = false := by
  cases nul <;> cases absolute <;> cases x <;> cases y <;> cases z <;> decide

theorem scratch_gate_refuses_link (x y z : Part) :
    hasLink [x, y, z] = true → gate true ⟨false, false, [x, y, z]⟩ = false := by
  cases x <;> cases y <;> cases z <;> decide

theorem fuzz_step_is_safe : fuzzMode = .safe := by
  decide

theorem fuzz_step_is_bounded : 0 < fuzzLimit ∧ fuzzLimit ≤ 1000000 := by
  decide

theorem corpus_then_empty_replayed : replay [1, 2] = [1, 2, 0] ∧ replay [] = [0] := by
  decide

theorem root_is_earliest_assignment (x y : Line) :
    rootAt (.other :: x :: [y]) = rootAt [x, y] := by
  cases x <;> cases y <;> decide

theorem root_absent_without_assignment (x y z : Line) :
    luaOnly [x, y, z] = true → rootAt [x, y, z] = none := by
  cases x <;> cases y <;> cases z <;> decide

theorem rewrite_keeps_marker (x y z : Piece) :
    (rewrite true [x, y, z]).count .marker = [x, y, z].count .marker := by
  cases x <;> cases y <;> cases z <;> decide

theorem rewrite_moves_old (x y z : Piece) :
    (rewrite true [x, y, z]).count .old = 0 := by
  cases x <;> cases y <;> cases z <;> decide

theorem oracle_follows_masked_boundary (w x y z : Cell) :
    oracleModel [w, x, y, z] = replaceModel [w, x, y, z] ∧
    oracleModel [.old, .kept, .kept, .old] = [.kept, .kept, .kept, .kept] := by
  cases w <;> cases x <;> cases y <;> cases z <;> decide

theorem journal_accepts_schema_two_or_four (s : Schema) (swap ledger : Bool) :
    journalAccepts s swap ledger = true → s = .two ∨ s = .four := by
  cases s <;> cases swap <;> cases ledger <;> decide

theorem ledger_journal_needs_swap (swap ledger : Bool) :
    journalAccepts .four swap ledger = (swap && ledger) := by
  cases swap <;> cases ledger <;> decide

theorem config_needs_absolute_path (h : Head) :
    configAccepts h = true → h = .slash := by
  cases h <;> decide

theorem under_refuses_climb (x y : Step) :
    walkUnder [.up, x, y] = .failed := by
  cases x <;> cases y <;> decide

theorem under_stops_at_link (x y : Step) :
    walkUnder [.link, x, y] = .link := by
  cases x <;> cases y <;> decide

theorem unescape_decodes_space (x y : Octet) :
    unescape [x, .escapedSpace, y] = unescape [x, .space, y] := by
  cases x <;> cases y <;> decide

theorem unescape_keeps_length (x y z : Octet) :
    (unescape [x, y, z]).length = 3 := by
  cases x <;> cases y <;> cases z <;> decide

theorem str_of_text_is_raw : strOf .text = .raw := by
  decide

theorem str_matches_repr_off_text (v : Value) :
    v ≠ .text → strOf v = reprOf v := by
  cases v <;> decide
