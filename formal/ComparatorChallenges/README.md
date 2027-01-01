# Comparator challenges

`formal/ComparatorChallenges/Model.lean` is the shared vocabulary.
Each challenge module imports its vocabulary and proves the statements that the comparator checks against the solution module.
`formal/FuzzInputs.lean` imports the same vocabulary and proves those statements.
[Comparator](https://github.com/leanprover/comparator) checks that both modules state the same theorems.
It also checks that the solution uses only `propext`, `Quot.sound` and `Classical.choice`.

| Challenge | Theorems |
|---|---|
| `Scratch.lean` | `scratch_gate_stays_inside`, `scratch_gate_refuses_link` |
| `FuzzStep.lean` | `fuzz_step_is_safe`, `fuzz_step_is_bounded`, `corpus_then_empty_replayed` |
| `Module.lean` | `root_is_earliest_assignment`, `root_absent_without_assignment`, `rewrite_keeps_marker`, `rewrite_moves_old`, `oracle_follows_masked_boundary` |
| `Journal.lean` | `journal_accepts_schema_two_or_four`, `ledger_journal_needs_swap`, `config_needs_absolute_path`, `str_of_text_is_raw`, `str_matches_repr_off_text` |
| `Walk.lean` | `under_refuses_climb`, `under_stops_at_link`, `unescape_decodes_space`, `unescape_keeps_length` |
| `ListSize.lean` | `link_adds_nothing`, `second_name_counted_once`, `other_mount_adds_nothing`, `total_is_sum_of_listed`, `plain_listing_without_size`, `short_s_stays_state_root`, `finished_walks_leave_no_ledger` |
| `Unfinished.lean` | `every_state_is_classified`, `resume_states_name_resume`, `interrupted_rollback_names_rollback`, `selected_is_ordered_subset`, `selected_holds_every_unfinished`, `plain_status_without_unfinished`, `only_full_unfinished_option`, `landed_stop_names_intervention`, `held_resume_names_intervention`, `shared_landed_stop_names_intervention`, `complete_landed_stop_names_intervention` |
| `Unpublished.lean` | `every_listed_generation_is_unpublished`, `every_listed_generation_is_unpublished_any`, `a_relative_state_root_lists_an_absolute_path`, `an_atime_change_leaves_the_state_record`, `a_ctime_change_moves_the_state_record`, `a_state_root_prefix_takes_the_next_token`, `an_option_prefix_shows_the_new_options`, `unpublished_journals_come_from_the_absolute_state_root` |
| `ModuleFile.lean` | `exact_cap_is_accepted`, `one_past_cap_is_refused`, `chunk_that_lands_on_cap_is_accepted`, `chunk_that_passes_cap_is_refused`, `chunked_hash_equals_concatenation`, `scanned_bytes_equal_concatenation` |
| `ReadHashed.lean` | `chunked_hash_equals_concatenation`, `length_above_cap_is_refused`, `length_within_cap_is_accepted`, `kept_bytes_equal_hashed_bytes`, `unkept_retains_nothing` |
| `RecoverStop.lean` | `refused_plain_recovery_needs_intervention`, `refused_linked_recovery_stays_failed`, `preview_gives_the_recovery_outcome`, `preview_records_and_moves_nothing`, `recovery_keeps_both_trees`, `failed_retry_flush_needs_intervention`, `only_a_plain_stop_is_recorded`, `recorded_stop_keeps_the_names`, `recorded_stop_skips_the_restore`, `both_refusals_exit_2` |
| `ClosedParent.lean` | `preview_parent_matches_rollback`, `preview_names_a_closed_parent`, `preview_closed_parent_exits_2`, `preview_leaves_a_missing_lock_missing`, `preview_lock_matches_rollback_on_a_missing_lock`, `preview_restore_refusal_matches_rollback`, `preview_names_the_restore_of_a_closed_run_directory`, `preview_names_the_restore_of_a_restored_tree` |
| `FuzzSeeds.lean` | `moved_seed_keeps_bytes`, `moved_seeds_keep_their_order`, `seed_slices_fit_their_buffers`, `binary_name_refused`, `binary_content_refused`, `other_entry_refused`, `plain_file_accepted`, `corpus_check_stops_at_first_refusal`, `every_run_waits_for_corpus` |
| `CanonicalPath.lean` | `missing_absolute_tool_bin_keeps_its_path`, `missing_absolute_golden_repo_keeps_its_path`, `missing_absolute_golden_double_keeps_its_path`, `missing_absolute_path_is_arena_owned`, `existing_absolute_path_is_arena_owned` |
| `ToolPath.lean` | `override_is_the_tool`, `unset_tool_is_the_emitted_binary`, `empty_override_is_kept`, `golden_cli_leaves_the_installed_binary`, `install_step_writes_the_installed_binary` |
| `PrepareContext.lean` | `failed_chmod_exits_1`, `successful_chmod_sets_mode_0750` |
| `JsonEscape.lean` | `quote_and_backslash_are_escaped`, `short_controls_use_their_letters`, `other_controls_use_hex`, `printable_ascii_stays`, `non_ascii_uses_hex`, `above_ffff_is_a_surrogate_pair`, `hex_digits_are_lowercase`, `invalid_bytes_use_hex`, `bytes_follow_escape` |
| `CaptureFiles.lean` | `each_capture_reads_its_own_output`, `other_capture_leaves_content`, `writes_read_back_in_order`, `read_frees_only_its_own_file` |
| `StagedRuntime.lean` | `verify_asks_lmod_in_python`, `builders_child_is_native`, `inuse_holder_is_native`, `lmod_double_is_native`, `ready_after_long_path`, `no_ready_before_long_path`, `staged_load_is_accepted`, `failed_load_is_refused`, `other_module_file_is_refused`, `bash_line_does_not_name_the_staged_file`, `deletion_drops_the_staged_file` |
| `UnlinkIntent.lean` | `preview_unlink_matches_unlinkat`, `preview_unlink_names_a_closed_parent`, `preview_unlink_names_an_immutable_parent`, `preview_unlink_names_a_sticky_parent`, `preview_unlink_names_a_read_only_filesystem`, `preview_unlink_keeps_a_missing_name`, `preview_unlink_names_a_read_only_mount_for_a_missing_name`, `preview_unlink_keeps_a_missing_parent` |
| `ReferenceScan.lean` | `exact_limit_is_complete`, `one_past_is_partial`, `shorter_is_whole` |
| `RollbackPreview.lean` | `refused_preview_exits_2`, `preview_writes_nothing`, `preview_names_the_restore`, `preview_lock_leaves_disk`, `commit_lock_writes_lock_files`, `preview_reads_hold_as_live`, `preview_reads_recovered_other`, `preview_treats_pending_as_delivered`, `preview_refuses_a_held_lock`, `chain_preview_recovers_the_live_hold`, `chain_preview_refuses_an_unreadable_swap_intent`, `chain_preview_refuses_an_intent_it_cannot_clear`, `chain_preview_matches_rollback_on_swap_intents`, `chain_preview_intent_writes_nothing`, `chain_preview_clears_an_unreadable_done_intent`, `chain_preview_reads_the_exchanged_entry`, `chain_preview_reads_a_recovered_hold`, `chain_preview_reads_the_entry_on_the_disk`, `chain_preview_refusal_names_no_undo`, `restored_preview_refuses_a_directory_intent`, `one_run_preview_matches_rollback_refusal`, `one_run_preview_reports_a_failed_restore` |
| `LuaQuote.lean` | `encode_head`, `digits_stop`, `digits_three`, `decodeBody_escape`, `decodeBody_plain`, `decodeBody_close`, `decodeBody_encode`, `lua_quote_round_trips`, `quote_backslash_and_control_round_trip`, `control_before_digit_takes_three_digits`, `control_before_letter_takes_short_escape`, `newline_is_backslash_newline`, `module_escapes_survive` |
| `InuseHolders.lean` | `chosen_holder_runs_at_scan`, `scan_follows_start_or_refusal`, `idle_trees_stay_unused`, `both_processes_finish`, `lock_passes_on_after_kill` |

The last nineteen challenges import their own vocabulary from the matching `*Model.lean` file.
Their solutions sit in `formal/` under the same file names.

Each `.json` file names the challenge module, the solution module, the theorem names and the permitted axioms.

## Run the check

```sh
zig build comparator
```

`zig build formal` runs the same check in the same step as the existing Lean 4 and Temporal Logic of Actions checks.

Install `comparator`, `landrun` and `lean4export` on `PATH` to use Comparator.
Lean 4.34.1 is the pinned toolchain, so use the standalone Comparator.
`COMPARATOR` names another Comparator binary.

The same check by hand, from `formal/`:

```sh
lake build
lake env comparator ComparatorChallenges/Scratch.json
```

## Fallback

`formal/comparator_check.zig` uses its fallback when `comparator` is absent from `PATH`.
The fallback builds both modules with `lake build`.
It then exports each challenged theorem from the challenge module and from the solution module with `formal/ExportStatement.lean`.
The export holds the theorem's type, the declarations that type uses, and the axioms its proof uses.
The fallback compares the two statements line by line and refuses any axiom outside the permitted list.
The exports are written to `.zig-cache/comparator-fallback/`.
A `match` inside a theorem statement generates hygiene names that carry the module name, so the two exports differ.
Put such a `match` in a definition of the shared vocabulary and name that definition in the statement.

`zig build comparator -Dcomparator-mode=fallback` forces the fallback.
`zig build comparator -Dcomparator-mode=comparator` requires `comparator` on `PATH`.

The fallback trusts the Lean kernel that built the solution.
Comparator is the stronger check and is used whenever it is installed.
