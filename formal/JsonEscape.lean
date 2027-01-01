/-
  Data invariants for dumpString and appendHex4 in tests/golden_double.zig
  and for jsonString in tests/golden_cli.zig, which calls dumpString.
-/

import ComparatorChallenges.JsonEscapeModel

theorem quote_and_backslash_are_escaped :
    escape 34 = [92, 34] ∧ escape 92 = [92, 92] := by
  decide

theorem short_controls_use_their_letters :
    escape 8 = [92, 98] ∧ escape 12 = [92, 102] ∧ escape 10 = [92, 110] ∧
      escape 13 = [92, 114] ∧ escape 9 = [92, 116] := by
  decide

theorem other_controls_use_hex :
    escape 1 = [92, 117, 48, 48, 48, 49] ∧ escape 127 = [92, 117, 48, 48, 55, 102] := by
  decide

theorem printable_ascii_stays :
    escape 65 = [65] ∧ escape 47 = [47] := by
  decide

theorem non_ascii_uses_hex :
    escape 233 = [92, 117, 48, 48, 101, 57] := by
  decide

theorem above_ffff_is_a_surrogate_pair :
    escape 128512 = [92, 117, 100, 56, 51, 100, 92, 117, 100, 101, 48, 48] := by
  decide

theorem hex_digits_are_lowercase :
    escape 11 = [92, 117, 48, 48, 48, 98] ∧ escape 31 = [92, 117, 48, 48, 49, 102] := by
  decide

theorem invalid_bytes_use_hex :
    encodeBytes [255] = [34, 92, 117, 48, 48, 102, 102, 34] ∧
      encodeBytes [224] = [34, 92, 117, 48, 48, 101, 48, 34] ∧
      encodeBytes [237, 160, 128] =
        [34, 92, 117, 48, 48, 101, 100, 92, 117, 48, 48, 97, 48, 92, 117, 48, 48, 56, 48, 34] := by
  decide

theorem bytes_follow_escape :
    encodeBytes [195, 169] = [34] ++ escape 233 ++ [34] ∧
      encodeBytes [240, 159, 152, 128] = [34] ++ escape 128512 ++ [34] ∧
      encodeBytes [11, 8, 12, 127] = [34] ++ escape 11 ++ escape 8 ++ escape 12 ++ escape 127 ++ [34] := by
  decide
