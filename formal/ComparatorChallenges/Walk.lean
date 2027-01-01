import ComparatorChallenges.Model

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
