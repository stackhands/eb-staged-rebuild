import ComparatorChallenges.Model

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
