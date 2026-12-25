/-
  Data invariants for labelName, settle and versionShape in tests/golden_cli.zig,
  carries in tests/build_version.zig, and the prepare, bwrap and unshare
  answers in tests/golden_double.zig.
-/

def slugChars : List Char → Bool → List Char
  | [], _ => []
  | c :: cs, dash =>
    let low := c.toLower
    if low.isAlphanum then
      low :: slugChars cs false
    else if dash then
      slugChars cs true
    else
      '-' :: slugChars cs true

def dropDashes : List Char → List Char
  | '-' :: cs => dropDashes cs
  | cs => cs

def slug (label : String) : String :=
  String.ofList (dropDashes (dropDashes (slugChars label.toList false)).reverse).reverse

def goldenName (label : String) (seen : Nat) : String :=
  let base := slug label
  if seen ≤ 1 then base else base ++ "-" ++ toString seen

theorem first_label_keeps_its_name :
    goldenName "status" 1 = "status" := by
  decide

theorem second_label_is_numbered :
    goldenName "status" 2 = "status-2" := by
  decide

theorem third_label_is_numbered :
    goldenName "status" 3 = "status-3" := by
  decide

theorem spaced_label_is_slugged :
    goldenName "Status, four journals" 1 = "status-four-journals" := by
  decide

theorem repeated_spaced_label_is_numbered :
    goldenName "Status, four journals" 2 = "status-four-journals-2" := by
  decide

theorem punctuation_label_is_slugged :
    goldenName "status --json, four journals" 1 = "status-json-four-journals" := by
  decide

def versionAccepted (hasVersion : Bool) (hasCommit : Bool) : Bool :=
  hasVersion && hasCommit

theorem version_and_commit_are_accepted :
    versionAccepted true true = true := by
  decide

theorem missing_version_is_refused :
    versionAccepted false true = false := by
  decide

theorem missing_commit_is_refused :
    versionAccepted true false = false := by
  decide

def settled (same : Bool) (diffs : Nat) : Nat :=
  if same then diffs else diffs + 1

theorem a_match_keeps_the_count :
    settled true 2 = 2 := by
  decide

theorem a_difference_counts :
    settled false 2 = 3 := by
  decide

def listStarts : List Char → List Char → Bool
  | [], _ => true
  | _, [] => false
  | p :: ps, t :: ts => p == t && listStarts ps ts

def listEnds (suf text : List Char) : Bool :=
  listStarts suf.reverse text.reverse

def carries (line : String) : Bool :=
  let text := line.toList
  let head := "eb-staged-rebuild 0.0.0-check (".toList
  let tail := ", 0123abc)".toList
  listStarts head text && listEnds tail text && head.length + tail.length ≤ text.length

theorem hyphenated_check_version_is_carried :
    carries "eb-staged-rebuild 0.0.0-check (ReleaseSafe, 0123abc)" = true := by
  decide

theorem wrong_package_version_is_refused :
    carries "eb-staged-rebuild 0.1.0 (ReleaseSafe, 0123abc)" = false := by
  decide

theorem wrong_commit_is_refused :
    carries "eb-staged-rebuild 0.0.0-check (ReleaseSafe, unknown)" = false := by
  decide

def skipDigits : List Char → List Char
  | c :: cs => if c.isDigit then skipDigits cs else c :: cs
  | [] => []

def takeDigits : List Char → Option (List Char)
  | c :: cs => if c.isDigit then some (skipDigits cs) else none
  | [] => none

def parseVersionParts : List Char → Nat → Option (List Char)
  | cs, 0 => some cs
  | cs, n + 1 =>
    match takeDigits cs with
    | none => none
    | some rest =>
      if n = 0 then some rest
      else
        match rest with
        | '.' :: more => parseVersionParts more n
        | _ => none

def dropPrefix : List Char → List Char → Option (List Char)
  | [], rest => some rest
  | _, [] => none
  | p :: ps, t :: ts => if p = t then dropPrefix ps ts else none

def versionShape (text : String) : Bool :=
  match dropPrefix "eb-staged-rebuild ".toList text.toList with
  | none => false
  | some rest =>
    match parseVersionParts rest 3 with
    | none => false
    | some after =>
      match after with
      | ' ' :: '(' :: _ =>
        match text.toList.getLast? with
        | some ')' => true
        | _ => false
      | _ => false

theorem release_version_shape_is_accepted :
    versionShape "eb-staged-rebuild 0.1.0 (ReleaseSafe, abc)" = true := by
  decide

theorem version_without_build_is_refused :
    versionShape "eb-staged-rebuild 0.1.0" = false := by
  decide

def prepareExit (name : String) : Option Nat :=
  if name = "prepare-fails" || name = "prepare-later-fails" then some 42
  else if name = "prepare-later-ok" || name = "prepare-ok" then some 0
  else none

theorem prepare_fails_exits_42 :
    prepareExit "prepare-fails" = some 42 := by
  decide

theorem prepare_later_fails_exits_42 :
    prepareExit "prepare-later-fails" = some 42 := by
  decide

theorem prepare_ok_exits_0 :
    prepareExit "prepare-ok" = some 0 := by
  decide

theorem prepare_later_ok_exits_0 :
    prepareExit "prepare-later-ok" = some 0 := by
  decide

def nextPrepareCount (count : Nat) : Nat :=
  count + 1

theorem prepare_ok_counts :
    nextPrepareCount 2 = 3 := by
  decide

def bwrapAnswer (versionFlag fail : Bool) : String × Nat :=
  if versionFlag then
    ("bubblewrap 0.11.0\n", 0)
  else if fail then
    ("setting up uid map: Permission denied (user namespaces disabled)\n", 1)
  else
    ("", 0)

theorem bwrap_version_is_stub :
    bwrapAnswer true false = ("bubblewrap 0.11.0\n", 0) := by
  decide

theorem bwrap_failure_is_refused :
    bwrapAnswer false true = ("setting up uid map: Permission denied (user namespaces disabled)\n", 1) := by
  decide

theorem bwrap_success_is_silent :
    bwrapAnswer false false = ("", 0) := by
  decide

theorem bwrap_version_wins_over_failure :
    bwrapAnswer true true = ("bubblewrap 0.11.0\n", 0) := by
  decide

def unshareExit (fail : Bool) : Option Nat :=
  if fail then some 1 else none

theorem unshare_failure_exits_1 :
    unshareExit true = some 1 := by
  decide

theorem unshare_otherwise_replaces :
    unshareExit false = none := by
  decide
