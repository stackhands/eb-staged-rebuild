/-
  Data invariants for Stage.load in zig/verify.zig, descendLong in zig/inuse.zig,
  the builders child, and serve in tests/fake_lmod.zig.
  lmodDialect is the word Stage.load passes to LMOD_CMD.
  launch is the program of each of those three children.
  holderReady is true once descendLong's names pass path_max.
  loadAccepted requires exit 0 and _LMFILES_ equal to the staged module file.
-/

import ComparatorChallenges.StagedRuntimeModel

theorem verify_asks_lmod_in_python :
    lmodDialect = .python := by
  decide

theorem builders_child_is_native :
    startsInterpreter .builders = false := by
  decide

theorem inuse_holder_is_native :
    startsInterpreter .inuse = false := by
  decide

theorem lmod_double_is_native :
    startsInterpreter .lmod = false := by
  decide

theorem ready_after_long_path :
    holderReady holdSteps = true := by
  decide

theorem no_ready_before_long_path :
    holderReady 0 = false := by
  decide

theorem staged_load_is_accepted :
    loadAccepted true [.set lmfiles staged] = true := by
  decide

theorem failed_load_is_refused :
    loadAccepted false [.set lmfiles staged] = false := by
  decide

theorem other_module_file_is_refused :
    loadAccepted true [.set lmfiles otherFile] = false := by
  decide

theorem bash_line_does_not_name_the_staged_file :
    loadAccepted true [.bash lmfiles staged] = false := by
  decide

theorem deletion_drops_the_staged_file :
    loadAccepted true [.set lmfiles staged, .del lmfiles] = false := by
  decide
