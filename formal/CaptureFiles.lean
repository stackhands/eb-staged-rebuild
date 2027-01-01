/-
  Data invariants for the capture files of the list and status tests.
  Covers openCaptureFile, readCapture and captureList in zig/main.zig.
-/

import ComparatorChallenges.CaptureFilesModel

theorem each_capture_reads_its_own_output (o : CapOrder) (x y : CapOut) :
    (capRun o x y).readFirst = capWant x ∧ (capRun o x y).readSecond = capWant y := by
  cases o <;> cases x <;> cases y <;> decide

theorem other_capture_leaves_content (x y : CapOut) :
    capContent (capWrite (capOpen (capWrite (capOpen capStart .first) .first (capBytes x)) .second) .second (capBytes y)) .first = capWant x ∧
      capContent (capWrite (capOpen (capWrite (capOpen capStart .second) .second (capBytes y)) .first) .first (capBytes x)) .second = capWant y := by
  cases x <;> cases y <;> decide

theorem writes_read_back_in_order (x y : CapOut) :
    (capRead (capWrite (capWrite (capOpen capStart .first) .first (capBytes x)) .first (capBytes y)) .first).readFirst = capWant x ++ capWant y := by
  cases x <;> cases y <;> decide

theorem read_frees_only_its_own_file (c : CapId) :
    capIsOpen (capOpen capStart c) c = true ∧
      capIsOpen (capRead (capOpen (capOpen capStart .first) .second) c) c = false ∧
      capIsOpen (capRead (capOpen (capOpen capStart .first) .second) c) (capOther c) = true := by
  cases c <;> decide
