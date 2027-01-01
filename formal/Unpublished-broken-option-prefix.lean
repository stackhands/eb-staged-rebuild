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
  | .statePrefix => true
  | _ => false

def showsNew : ListTok → Bool
  | .help => true
  | .unpublished => true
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

theorem an_option_prefix_shows_the_new_options :
    listShowsNewOptions [.list, .helpPrefix] = true ∧
      listShowsNewOptions [.list, .stateRootValue, .unpublishedPrefix] = true ∧
      listShowsNewOptions [.list, .stateRoot, .value, .unpublishedPrefix] = true ∧
      listShowsNewOptions [.list, .statePrefix, .helpPrefix] = false ∧
      listShowsNewOptions [.list, .stateRoot, .unpublishedPrefix] = false := by
  decide
