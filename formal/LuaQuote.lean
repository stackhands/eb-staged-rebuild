/-
  Data invariants for appendLuaQuoted and decodeLuaString in tests/fake_lmod.zig.
  quote and encode are appendLuaQuoted.
  decode is decodeLuaString.
  readModule reads a module-file literal before that quote step.
-/

import ComparatorChallenges.LuaQuoteModel

theorem encode_head (s tail : List Nat) (h : s.head?.any isDigit = false) :
    ∃ c xs, encode s ++ quoteByte :: tail = c :: xs ∧ isDigit c = false := by
  cases s with
  | nil => exact ⟨quoteByte, tail, by simp [encode], by decide⟩
  | cons y ys =>
    have hy : isDigit y = false := by simpa using h
    simp only [encode, List.append_assoc]
    unfold encodeByte decimalEscape
    split
    · exact ⟨slashByte, _, rfl, by decide⟩
    · split
      · split
        · exact ⟨slashByte, _, rfl, by decide⟩
        · split
          · exact ⟨slashByte, _, rfl, by decide⟩
          · split
            · exact ⟨slashByte, _, rfl, by decide⟩
            · exact ⟨slashByte, _, rfl, by decide⟩
      · exact ⟨y, _, rfl, hy⟩

theorem digits_stop (acc : Nat) (xs : List Nat) (c : Nat) (more : List Nat) (hx : xs = c :: more) (hc : isDigit c = false) (n : Nat) :
    digits acc n xs = (acc, xs) := by
  subst hx
  simp [digits, hc]

theorem digits_three (acc : Nat) (xs : List Nat) : digits acc 3 xs = (acc, xs) := by
  cases xs <;> simp [digits]

theorem decodeBody_escape (f b : Nat) (xs : List Nat) (hb : isDigit b = false) :
    decodeBody (f + 1) (slashByte :: b :: xs) = (decodeBody f xs).map (fun r => (escapeOf b :: r.1, r.2)) := by
  simp [decodeBody, slashByte, hb]

theorem decodeBody_plain (f b : Nat) (xs : List Nat) (h1 : b ≠ slashByte) (h2 : b ≠ quoteByte) :
    decodeBody (f + 1) (b :: xs) = (decodeBody f xs).map (fun r => (b :: r.1, r.2)) := by
  simp [decodeBody, h1, h2]

theorem decodeBody_close (f : Nat) (xs : List Nat) :
    decodeBody (f + 1) (quoteByte :: xs) = some ([], xs) := by
  simp [decodeBody, quoteByte, slashByte]

theorem decodeBody_encode (s tail : List Nat) (hs : ∀ b ∈ s, Byte b) :
    ∀ fuel, (encode s).length + 1 ≤ fuel →
    decodeBody fuel (encode s ++ quoteByte :: tail) = some (s, tail) := by
  induction s with
  | nil =>
    intro fuel hf
    cases fuel with
    | zero => simp at hf
    | succ f => simp [encode, decodeBody_close]
  | cons b rest ih =>
    intro fuel hf
    have hb : Byte b := hs b (by simp)
    have hr : ∀ x ∈ rest, Byte x := fun x hx => hs x (by simp [hx])
    have ih' := ih hr
    have hb' : b ≤ 255 := hb
    simp only [encode, List.length_append] at hf
    cases fuel with
    | zero => omega
    | succ f =>
      simp only [encode, List.append_assoc]
      unfold encodeByte at hf ⊢
      by_cases h1 : (b == quoteByte || b == slashByte || b == newlineByte) = true
      · simp only [h1, ite_true, List.cons_append, List.nil_append] at hf ⊢
        simp only [List.length_cons, List.length_nil] at hf
        simp only [Bool.or_eq_true, beq_iff_eq] at h1
        have ihf := ih' f (by omega)
        rcases h1 with (h | h) | h <;> subst h <;>
          rw [decodeBody_escape _ _ _ (by decide), ihf] <;>
          simp [escapeOf, slashByte, quoteByte, newlineByte]
      · simp only [h1, Bool.false_eq_true, ite_false] at hf ⊢
        by_cases h2 : isControl b = true
        · simp only [h2, ite_true] at hf ⊢
          have hc : b < 32 ∨ b = 127 := by simpa [isControl] using h2
          unfold decimalEscape at hf ⊢
          by_cases h3 : rest.head?.any isDigit = true
          · simp only [h3, ite_true, List.cons_append, List.nil_append, List.length_cons, List.length_nil] at hf ⊢
            have d1 : 48 ≤ 48 + b / 100 ∧ 48 + b / 100 ≤ 57 := by omega
            have d2 : 48 ≤ 48 + b / 10 % 10 ∧ 48 + b / 10 % 10 ≤ 57 := by omega
            have d3 : 48 ≤ 48 + b % 10 ∧ 48 + b % 10 ≤ 57 := by omega
            have hv : (b / 100 * 10 + b / 10 % 10) * 10 + b % 10 = b := by omega
            have ihf := ih' f (by omega)
            simp [decodeBody, slashByte, digits, digit, isDigit, d1, d2, d3, digits_three]
            simp [hv, hb', ihf]
          · have h3' : rest.head?.any isDigit = false := by simpa using h3
            obtain ⟨c, xs, he, hcd⟩ := encode_head rest tail h3'
            have stop : ∀ acc n, digits acc n (encode rest ++ quoteByte :: tail) = (acc, encode rest ++ quoteByte :: tail) :=
              fun acc n => digits_stop acc _ c xs he hcd n
            simp only [h3, Bool.false_eq_true, ite_false] at hf ⊢
            by_cases c1 : b < 10
            · simp only [c1, ite_true, List.cons_append, List.nil_append, List.length_cons, List.length_nil] at hf ⊢
              have d1 : 48 ≤ 48 + b ∧ 48 + b ≤ 57 := by omega
              have ihf := ih' f (by omega)
              simp [decodeBody, slashByte, digits, digit, isDigit, d1, stop]
              simp [hb', ihf]
            · by_cases c2 : b < 100
              · simp only [c1, c2, ite_false, ite_true, List.cons_append, List.nil_append, List.length_cons, List.length_nil] at hf ⊢
                have d1 : 48 ≤ 48 + b / 10 ∧ 48 + b / 10 ≤ 57 := by omega
                have d2 : 48 ≤ 48 + b % 10 ∧ 48 + b % 10 ≤ 57 := by omega
                have hv : b / 10 * 10 + b % 10 = b := by omega
                have ihf := ih' f (by omega)
                simp [decodeBody, slashByte, digits, digit, isDigit, d1, d2, stop]
                simp [hv, hb', ihf]
              · simp only [c1, c2, ite_false, List.cons_append, List.nil_append, List.length_cons, List.length_nil] at hf ⊢
                have d1 : 48 ≤ 48 + b / 100 ∧ 48 + b / 100 ≤ 57 := by omega
                have d2 : 48 ≤ 48 + b / 10 % 10 ∧ 48 + b / 10 % 10 ≤ 57 := by omega
                have d3 : 48 ≤ 48 + b % 10 ∧ 48 + b % 10 ≤ 57 := by omega
                have hv : (b / 100 * 10 + b / 10 % 10) * 10 + b % 10 = b := by omega
                have ihf := ih' f (by omega)
                simp [decodeBody, slashByte, digits, digit, isDigit, d1, d2, d3, digits_three]
                simp [hv, hb', ihf]
        · simp only [h2, Bool.false_eq_true, ite_false, List.cons_append, List.nil_append, List.length_cons, List.length_nil] at hf ⊢
          have hb1 : b ≠ slashByte := by
            intro e; apply h1; simp [e]
          have hb2 : b ≠ quoteByte := by
            intro e; apply h1; simp [e]
          have ihf := ih' f (by omega)
          rw [decodeBody_plain _ _ _ hb1 hb2, ihf]
          simp

theorem lua_quote_round_trips (s tail : List Nat) (hs : ∀ b ∈ s, Byte b) :
    decode (quote s ++ tail) = some (s, tail) := by
  have h := decodeBody_encode s tail hs ((encode s ++ quoteByte :: tail).length + 1) (by simp)
  simp only [List.length_append, List.length_cons, quoteByte] at h
  simp [decode, quote, quoteByte, h]

theorem quote_backslash_and_control_round_trip :
    decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) = some ([113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102], []) := by
  decide

theorem control_before_digit_takes_three_digits :
    encode [2, 49] = [92, 48, 48, 50, 49] := by
  decide

theorem control_before_letter_takes_short_escape :
    encode [1, 100] = [92, 49, 100] := by
  decide

theorem newline_is_backslash_newline :
    encode [10] = [92, 10] := by
  decide

theorem module_escapes_survive :
    relay moduleLiteral = some ([113, 34, 98, 92, 99, 1, 100, 2, 49, 101, 10, 102, 9, 103], []) := by
  decide
