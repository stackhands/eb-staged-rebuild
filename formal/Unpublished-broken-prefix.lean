inductive ListTok where
  | list
  | stateRoot
  | statePrefix
  | stateRootValue
  | help
  | helpPrefix
  | unpublished
  | unpublishedPrefix
  | value
  deriving DecidableEq, Repr

def takesValue : ListTok → Bool
  | .stateRoot => true
  | _ => false

def showsNew : ListTok → Bool
  | .help => true
  | .helpPrefix => true
  | .unpublished => true
  | .unpublishedPrefix => true
  | _ => false

def scanList : Bool → List ListTok → Bool
  | _, [] => false
  | true, _ :: rest => scanList false rest
  | false, tok :: rest =>
      if takesValue tok then scanList true rest
      else if showsNew tok then true
      else scanList false rest

def listShowsNewOptions : List ListTok → Bool
  | .list :: rest => scanList false rest
  | _ => false

theorem a_state_root_prefix_takes_the_next_token :
    listShowsNewOptions [.list, .statePrefix, .help] = false ∧
      listShowsNewOptions [.list, .statePrefix, .unpublished] = false ∧
      listShowsNewOptions [.list, .stateRoot, .help] = false ∧
      listShowsNewOptions [.list, .stateRootValue, .help] = true ∧
      listShowsNewOptions [.list, .statePrefix, .value, .help] = true := by
  decide
