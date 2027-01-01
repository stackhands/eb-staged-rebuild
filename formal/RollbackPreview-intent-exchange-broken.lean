def exchangedEntry (prior : Bool) : String :=
  if prior then "named" else "recovered"

theorem chain_preview_reads_the_exchanged_entry :
    exchangedEntry true = "exchanged" := by
  decide
