%% Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
%% SPDX-License-Identifier: Apache-2.0
%% vim:ft=erlang:
%% -*- mode: erlang; -*-

-module(unit_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-include_lib("rabbit_common/include/rabbit.hrl").
-include("rqm.hrl").
-include_lib("rabbitmq_management_agent/include/rabbit_mgmt_records.hrl").

%% The TagSpecification the plugin sends for the mocked data volume, tagged
%% Name=my-cluster and Team=t.
-define(DATA_VOLUME_TAG_SPECIFICATION,
    "&TagSpecification.1.ResourceType=snapshot"
    "&TagSpecification.1.Tag.1.Key=Name"
    "&TagSpecification.1.Tag.1.Value=my-cluster"
    "&TagSpecification.1.Tag.2.Key=Team"
    "&TagSpecification.1.Tag.2.Value=t"
    "&TagSpecification.1.Tag.3.Key=rabbitmq-queue-migration%3Apurpose"
    "&TagSpecification.1.Tag.3.Value=pre-migration"
).

%% Common Test callbacks
-define(TEST_POLICIES_KEY, {?MODULE, policies}).

-export([
    earlier_version_fix_fresh_install_test/1,
    earlier_version_fix_records_test/1,
    earlier_version_fix_second_boot_test/1,
    earlier_version_fix_concurrent_test/1,
    init_state_runs_earlier_version_fix_test/1,
    init_state_failed_body_hides_setup_error_test/1,
    init_state_local_copy_type_test/1,
    earlier_version_fix_failed_can_end_rollback_test/1,
    unsafe_mode_options_test/1,
    unsafe_mode_recorded_test/1,
    unsafe_queue_failure_keeps_status_test/1,
    unsafe_failed_migration_is_skipped_not_completed_test/1,
    unsafe_phase_rules_test/1,
    unsafe_lost_coordinator_refuses_work_test/1,
    unsafe_strict_message_count_test/1,
    unsafe_declare_keeps_client_queue_test/1,
    unsafe_failed_queue_bindings_moved_test/1,
    unsafe_phase_two_unbinds_source_test/1,
    init_state_creates_marker_table_when_cluster_whole_test/1,
    count_wait_reports_lost_node_test/1,
    count_wait_reports_failed_dispatch_test/1,
    queue_wait_reports_lost_node_test/1,
    queue_wait_keeps_failures_in_order_test/1,
    lost_node_queue_of_live_node_kept_test/1,
    lost_node_queue_ended_meanwhile_kept_test/1,
    two_lost_nodes_test/1,
    dispatch_raise_after_count_reports_failure_test/1,
    dispatch_refused_reports_failed_dispatch_test/1,
    watch_reports_missing_pool_test/1,
    watch_reports_each_node_once_test/1,
    restore_wait_ignores_reported_lost_node_test/1,
    restore_wait_counts_late_report_test/1,
    restore_wait_reports_missing_results_test/1,
    restore_wait_stops_gatherer_on_error_test/1,
    restore_task_reports_exit_test/1,
    restore_counts_nodes_before_dispatch_test/1,
    restore_wait_ends_on_failed_dispatch_test/1,
    dispatch_failed_error_text_test/1,
    guard_resumes_raised_suspend_on_done_test/1,
    guard_done_leaves_other_suspension_test/1,
    guard_done_drops_stranded_tasks_test/1,
    late_preparation_resumed_when_guard_does_not_own_test/1,
    late_resume_after_newer_suspension_test/1,
    late_preparation_resumed_without_guard_token_test/1,
    guard_resumes_orphaned_on_stop_test/1,
    lost_node_queues_from_its_report_test/1,
    lost_node_queues_without_its_report_test/1,
    lost_node_fails_migration_test/1,
    unsafe_lost_node_tidies_failed_queues_test/1,
    watch_reports_exited_pool_test/1,
    watch_reports_failed_dispatch_test/1,
    watch_ignores_finished_dispatch_test/1,
    dispatch_raise_reports_failure_test/1,
    restore_wait_ends_on_lost_node_test/1,
    restore_wait_is_bounded_test/1,
    restore_wait_raises_on_error_test/1,
    end_migration_resumes_through_guard_test/1,
    node_lost_error_text_test/1,
    quorum_count_includes_checked_out_test/1,
    quorum_count_read_retried_test/1,
    quorum_count_retry_uses_current_leader_test/1,
    quorum_count_read_failure_raises_test/1,
    classic_count_read_test/1,
    unanswered_classic_count_raises_test/1,
    unanswered_queue_fails_before_child_test/1,
    unanswered_queue_sorted_last_test/1,
    failed_disk_reading_reported_as_unknown_test/1,
    failed_memory_reading_reported_as_unknown_test/1,
    memory_over_limit_reported_before_unknown_test/1,
    failed_boot_answer_counts_as_not_booted_test/1,
    all/0,
    groups/0,
    init_per_suite/1,
    end_per_suite/1,
    init_per_group/2,
    end_per_group/2,
    init_per_testcase/2,
    end_per_testcase/2
]).

%% Test cases
-export([
    prep_snapshot_deleted_when_done_before_queue_work_test/1,
    restore_takes_snapshot_from_guard_test/1,
    late_resume_leaves_snapshot_to_guard_test/1,
    prep_snapshot_kept_when_done_after_queue_work_test/1,
    prep_snapshot_checked_with_coordinator_node_test/1,
    prep_snapshot_kept_after_lost_connection_test/1,
    late_prep_snapshot_deleted_after_done_test/1,
    superseded_prep_snapshot_kept_test/1,
    failed_prep_snapshot_delete_listed_test/1,
    prep_snapshot_kept_by_setting_listed_test/1,
    prep_snapshot_handed_to_coordinator_cleanup_test/1,
    released_prep_snapshot_unknown_test/1,
    coordinator_cleanup_lists_kept_snapshots_test/1,
    queue_work_may_have_started_test/1,
    kept_prep_snapshots_not_restorable_test/1,
    pending_verdict_test/1,
    pending_snapshot_deleted_after_restart_test/1,
    pending_snapshot_forgotten_when_recorded_test/1,
    pending_snapshot_left_to_live_coordinator_test/1,
    pending_snapshot_kept_without_record_test/1,
    pending_snapshot_kept_by_setting_listed_test/1,
    pending_note_cleared_by_delete_test/1,
    pending_note_not_removed_fails_test/1,
    pending_snapshot_of_other_mode_kept_test/1,
    kept_prep_snapshot_handed_to_cleanup_test/1,
    node_snapshot_shapes_test/1,
    transaction_log_sync_test/1,
    none_mode_snapshot_entries_test/1,
    failed_run_with_unordered_result_stays_rollback_pending_test/1,
    failed_run_names_first_queue_marked_failed_test/1,
    interrupted_queue_keeps_its_record_test/1,
    interrupted_skip_reason_is_a_list_test/1,
    quorum_only_policy_limit_unsuitable_test/1,
    classic_limit_covers_quorum_limit_test/1,
    temporary_queue_limit_unsuitable_test/1,
    operator_policy_limit_unsuitable_test/1,
    quorum_length_limit_issue_message_test/1,
    over_quorum_max_length_unsuitable_test/1,
    over_quorum_max_length_bytes_unsuitable_test/1,
    over_temporary_queue_limit_unsuitable_test/1,
    no_quorum_limit_queue_not_asked_test/1,
    unanswered_queue_not_over_limit_test/1,
    over_quorum_length_limit_issue_message_test/1,
    over_limit_after_preparation_fails_migration_test/1,
    unanswered_after_preparation_fails_migration_test/1,
    deleted_queue_after_preparation_passes_test/1,
    suitability_returns_timed_out_queues_test/1,
    disk_check_does_not_ask_timed_out_queues_test/1,
    start_shares_timed_out_queues_with_disk_check_test/1,
    check_shares_timed_out_queues_with_disk_check_test/1,
    every_protocol_closed_and_waited_for_test/1,
    mqtt_connections_missed_by_collector_closed_test/1,
    mqtt_connections_missed_by_raising_collector_closed_test/1,
    stopped_plugins_not_touched_test/1,
    closing_connection_supervisor_skipped_test/1,
    failed_listing_leaves_close_unverified_test/1,
    late_connection_closed_test/1,
    lingering_amqp10_reader_killed_test/1,
    failed_amqp091_close_does_not_stop_others_test/1,
    listener_connections_killed_test/1,
    listener_connections_listing_failure_skipped_test/1,
    listener_connection_supervisor_tree_killed_test/1,
    listener_connections_asked_to_close_left_test/1,
    preparation_closes_listener_connections_after_wait_test/1
]).

-export([
    start_refused_while_migration_runs_test/1,
    start_refused_while_shovel_supervisor_stopped_test/1,
    snapshot_dry_run_is_last_validation_step_test/1,
    snapshot_in_progress_check_runs_after_cheap_steps_test/1,
    snapshot_in_progress_checked_on_every_node_test/1,
    node_lost_during_dry_run_refuses_start_test/1,
    plugin_not_ready_after_dry_run_refuses_start_test/1,
    start_refused_while_local_plugin_not_ready_test/1,
    start_holds_lock_until_migration_has_it_test/1,
    start_waits_out_a_status_read_test/1,
    start_refused_when_migration_fails_before_record_test/1,
    migration_without_lock_recorded_not_started_test/1,
    migration_without_lock_with_taken_id_refused_test/1,
    migration_lets_start_go_holding_lock_test/1,
    migration_with_taken_id_refused_test/1,
    overlapping_status_reads_test/1,
    start_from_shell_waits_out_a_status_read_test/1,
    start_from_shell_holds_lock_through_checks_test/1,
    unanswered_queue_info_times_out_test/1,
    unanswered_queue_fails_disk_check_test/1,
    gone_queue_info_unreachable_test/1,
    gone_queue_fails_disk_check_test/1,
    deleted_or_moved_queue_read_again_test/1,
    queue_size_refusal_by_cause_test/1,
    disk_check_asks_queues_at_once_test/1,
    stuck_queue_size_asker_unanswered_test/1,
    migration_waits_out_a_status_read_test/1,
    unmatched_names_warned_only_for_a_start_that_passes_test/1,
    not_started_record_keeps_existing_migration_test/1,
    migration_record_keeps_existing_migration_test/1,
    rollback_pending_keeps_first_error_test/1,
    migration_record_written_with_sync_writes_test/1,
    % URL-safe base64 encoding tests
    base64url_encode_basic_test/1,
    base64url_encode_with_padding_test/1,
    base64url_encode_with_special_chars_test/1,
    base64url_encode_empty_binary_test/1,
    base64url_encode_large_binary_test/1,

    % URL-safe base64 decoding tests
    base64url_decode_basic_test/1,
    base64url_decode_with_padding_test/1,
    base64url_decode_with_special_chars_test/1,
    base64url_decode_empty_binary_test/1,
    base64url_decode_invalid_length_test/1,

    % Round-trip tests
    base64url_roundtrip_test/1,
    base64url_roundtrip_migration_id_test/1,
    base64url_roundtrip_various_sizes_test/1,

    % Migration ID specific tests
    migration_id_encoding_test/1,
    migration_id_no_url_unsafe_chars_test/1,
    migration_id_different_nodes_test/1,
    migration_id_different_timestamps_test/1,
    migration_ids_never_repeat_test/1,
    migration_ids_from_concurrent_callers_never_repeat_test/1,
    migration_id_parse_roundtrip_test/1,
    migration_id_unknown_atom_rejected_test/1,
    migration_id_wrong_shape_rejected_test/1,

    % Padding tests
    add_base64_padding_test/1,
    add_base64_padding_edge_cases_test/1,

    % Compatibility tests
    url_safety_test/1,
    standard_base64_comparison_test/1,

    % Migration checks tests
    check_balance_test/1,
    estimate_queue_disk_usage_test/1,
    determine_insufficient_space_reason_test/1,
    has_all_mirrors_synchronized_test/1,

    % Queue naming tests
    queue_naming_simple_test/1,
    queue_naming_with_underscores_test/1,
    queue_naming_with_hyphens_test/1,
    queue_naming_with_dots_test/1,
    queue_naming_multiple_underscores_test/1,
    queue_naming_looks_like_temp_test/1,
    queue_naming_empty_test/1,
    queue_naming_long_name_test/1,
    queue_naming_different_migration_ids_test/1,

    % allow_message_ttl option tests
    parse_options_allow_message_ttl_test/1,
    parse_options_defaults_test/1,
    parse_options_invalid_values_rejected_test/1,
    parse_options_set_default_queue_type_test/1,
    message_ttl_opts_forces_tolerance_test/1,
    message_ttl_opts_without_flag_test/1,
    failed_preparation_cleans_up_snapshots_test/1,
    preparation_missing_result_fails_test/1,
    preparation_dispatch_failure_cleans_up_test/1,
    failed_connection_close_resumes_listeners_test/1,
    failed_preparation_leaves_superseded_listeners_test/1,
    guard_release_if_current_test/1,
    guard_resume_test/1,
    restore_resumes_through_guard_test/1,
    guard_resumes_when_coordinator_lost_test/1,
    guard_waits_for_local_work_test/1,
    guard_drops_tasks_of_exited_pool_test/1,
    guard_counts_task_of_exited_pool_test/1,
    guard_submits_to_counted_pool_test/1,
    pool_counts_task_until_it_ends_test/1,
    pool_task_crash_ends_its_count_test/1,
    pool_task_killed_ends_its_count_test/1,
    pool_crash_drops_waiting_tasks_test/1,
    pool_shutdown_ends_running_tasks_test/1,
    watch_reports_stopped_rqm_pool_test/1,
    plugin_supervisor_runs_rqm_pool_test/1,
    guard_keeps_partial_suspend_while_draining_test/1,
    suspend_each_reports_suspended_test/1,
    unknown_ranch_listener_skipped_test/1,
    known_ranch_listener_badarg_raises_test/1,
    lone_unknown_ranch_listener_fails_test/1,
    shared_web_stomp_listener_connections_listed_test/1,
    guard_drops_work_of_exited_process_test/1,
    guard_ignores_task_without_pool_test/1,
    guard_exit_does_not_skip_task_test/1,
    guard_undoes_partial_suspend_test/1,
    guard_keeps_newer_suspension_test/1,
    guard_refuses_older_migration_test/1,
    guard_refuses_ended_coordinator_test/1,
    guard_refuses_work_only_for_lost_coordinator_test/1,
    guard_coordinator_done_test/1,
    coordinator_done_without_guard_test/1,
    guard_keeps_suspension_on_lost_connection_test/1,
    guard_resumes_after_coordinator_unreachable_test/1,
    guard_skips_resume_while_draining_test/1,
    guard_resumes_each_listener_test/1,
    restore_releases_guard_test/1,
    late_preparation_left_to_guard_test/1,
    dispatch_refused_after_coordinator_lost_test/1,
    dispatch_holds_listeners_test/1,
    reported_node_down_waits_for_others_test/1,
    preparation_cleanup_counts_each_node_once_test/1,
    late_preparation_listeners_resumed_under_lock_test/1,
    start_retry_refused_while_cleanup_holds_lock_test/1,
    lost_node_fails_preparation_wait_test/1,
    peer_lost_during_preparation_test/1,
    cleanup_takes_no_lock_when_nothing_pending_test/1,
    cleanup_without_lock_skips_late_resume_test/1,
    drained_node_not_resumed_after_failed_preparation_test/1,
    late_node_resumed_before_others_report_test/1,
    blocked_late_resume_does_not_hold_up_others_test/1,
    coordinator_waits_for_cleanup_lock_test/1,
    peer_resumes_own_late_listeners_test/1,
    kept_ebs_snapshot_ids_test/1,
    kept_ebs_snapshot_ids_other_modes_test/1,
    service_available_init_state_timeout_test/1,
    app_start_survives_sup_error_test/1,
    app_start_survives_sup_ignore_test/1,
    app_start_survives_raise_test/1,
    app_start_fails_after_boot_test/1,
    local_readiness_reports_unavailable_test/1,
    app_start_failure_cleared_test/1,
    application_starts_when_sup_fails_test/1,
    rollback_hint_only_after_queue_migration_failure_test/1,
    kept_preparation_snapshots_are_named_test/1,
    log/2,
    failed_preparation_does_not_wait_test/1,
    preparation_cleanup_skips_none_mode_test/1,
    preparation_cleanup_honours_setting_test/1,
    preparation_cleanup_runs_on_each_node_test/1,
    successful_preparation_keeps_snapshots_test/1,
    request_body_empty_test/1,
    request_body_object_test/1,
    request_body_invalid_json_test/1,
    request_body_not_object_test/1,
    request_body_error_rejects_request_test/1,
    unknown_option_rejected_test/1,
    vhost_key_ignored_test/1,
    every_option_accepted_test/1,
    queue_names_non_string_rejected_test/1,

    % EBS snapshot credential refresh tests
    delete_snapshot_request_test/1,
    delete_snapshot_dry_run_test/1,
    delete_snapshot_credentials_error_test/1,
    delete_snapshot_refreshed_credentials_test/1,
    delete_snapshot_credentials_still_missing_test/1,
    cleanup_deleted_snapshot_after_refresh_test/1,
    delete_snapshot_service_error_test/1,
    delete_snapshot_transport_error_retried_test/1,
    cleanup_already_deleted_snapshot_test/1,
    delete_snapshot_unexpected_response_test/1,
    delete_snapshot_not_found_retried_test/1,
    delete_snapshot_in_use_test/1,
    create_snapshot_transport_error_test/1,
    create_snapshot_undecodable_body_test/1,

    % Plugin version tests
    plugin_version_test/1,

    % EBS snapshot tagging tests
    build_snapshot_body_without_tags_test/1,
    build_snapshot_body_with_tags_test/1,
    parse_volume_keeps_tags_test/1,
    parse_volume_without_tag_set_test/1,
    snapshot_tags_copies_volume_tags_test/1,
    snapshot_tags_skips_reserved_and_purpose_keys_test/1,
    snapshot_tags_respects_ec2_tag_limit_test/1,
    snapshot_tags_keeps_name_at_ec2_tag_limit_test/1,

    % EBS snapshot error reporting tests
    snapshot_unauthorized_error_names_create_tags_test/1,
    snapshot_other_error_reports_code_without_hint_test/1,
    ebs_snapshot_copies_data_volume_tags_test/1,
    snapshot_dry_run_sends_real_request_test/1,
    snapshot_dry_run_refused_test/1,
    snapshot_not_permitted_on_all_nodes_message_test/1,
    snapshot_permitted_outside_ebs_mode_test/1,
    snapshot_dry_run_throttled_passes_test/1,
    snapshot_dry_run_transport_error_passes_test/1,
    unchecked_node_passes_snapshot_check_test/1,
    migration_error_with_non_latin1_queue_name_test/1,
    missing_data_volume_test/1,
    recurring_volume_discovery_failures_fail_dry_run_test/1,
    transient_volume_discovery_failure_passes_dry_run_test/1,
    describe_volumes_refused_fails_dry_run_test/1,
    describe_volumes_refused_not_retried_by_in_progress_check_test/1,
    describe_volumes_refused_before_credentials_loaded_test/1,
    describe_volumes_after_credentials_loaded_test/1,
    throttled_describe_volumes_is_retried_test/1,
    no_aws_credentials_fails_dry_run_test/1,
    aws_credentials_loaded_on_retry_test/1,
    snapshot_check_failure_precedence_test/1,
    data_volume_not_found_on_all_nodes_message_test/1,
    data_volume_not_found_message_names_each_cause_test/1,
    snapshot_refusal_reported_before_missing_volume_test/1,
    snapshots_in_progress_checks_data_volume_test/1,
    snapshots_in_progress_skipped_without_data_volume_test/1,
    snapshots_in_progress_refused_not_retried_test/1,
    checked_get_stops_retrying_at_deadline_test/1,
    status_json_converts_latin1_error_test/1,
    status_json_converts_latin1_queue_name_test/1,

    % HTTP API authorization tests
    requires_admin_test/1,
    cors_preflight_allowed_methods_test/1,
    cors_preflight_answers_every_route_test/1,

    % Shovel start verification tests
    verify_started_accepts_starting_shovel_test/1,
    verify_started_accepts_running_shovel_test/1,
    failed_shovel_stop_releases_shovel_lock_test/1,
    failed_shovel_start_releases_shovel_lock_test/1,
    failed_shovel_start_is_retried_test/1,
    failed_clear_after_failed_start_releases_shovel_lock_test/1,
    killed_caller_stops_shovel_call_test/1,
    shovel_uri_keeps_vhost_name_test/1,
    prefetch_within_configured_maximum_test/1,

    % Eligible queue count tests
    eligible_count_dedupes_unsuitable_queues_test/1,
    eligible_count_ignores_unsuitable_queues_outside_queue_names_test/1,
    eligible_count_no_eligible_queues_test/1,
    suitability_error_counts_queues_test/1,
    eligible_count_named_queues_all_unsuitable_test/1,
    eligible_count_named_queues_not_found_test/1,
    eligible_count_named_queues_unsuitable_or_not_found_test/1,
    eligible_count_not_found_lists_each_name_once_test/1,
    select_migration_queues_reports_ineligible_test/1,
    exclude_skipped_test/1,
    batch_limit_test/1,
    node_selects_local_unskipped_queues_test/1,
    node_reads_only_durable_queues_test/1,
    batch_allocation_follows_leaders_test/1,
    batch_allocation_splits_evenly_test/1,
    batch_allocation_gives_spare_to_other_nodes_test/1,
    batch_allocation_stays_balanced_test/1,
    batch_allocation_moves_only_as_needed_test/1,
    batch_allocation_drains_lightest_nodes_test/1,
    batch_allocation_warns_when_unbalanced_test/1,
    batch_allocation_excludes_skipped_queues_test/1,
    batch_allocation_caps_at_eligible_queues_test/1,
    batch_allocation_without_batch_size_test/1,
    node_queue_names_override_batch_size_test/1,
    node_applies_batch_size_test/1,
    skipped_records_written_before_preparation_test/1,
    compat_results_use_migration_set_test/1,
    compat_results_honour_queue_names_test/1,
    compat_issues_come_from_suitability_test/1,
    compat_issues_include_long_name_test/1,
    compat_issues_honour_allow_message_ttl_test/1,
    compat_issues_include_unsynchronized_test/1,
    compat_results_convert_latin1_queue_name_test/1,
    check_all_converts_latin1_vhost_name_test/1,
    start_unsynchronized_converts_latin1_queue_name_test/1,
    start_formatted_errors_give_readable_reason_test/1,
    chain_failures_keep_details_and_text_test/1,
    status_converts_latin1_vhost_name_test/1,
    display_id_keeps_unicode_test/1,
    check_all_route_checks_vhost_named_all_test/1,
    check_reads_queue_checks_once_test/1,
    check_reads_queue_set_once_test/1,
    check_vhost_reads_queue_set_once_test/1,
    system_checks_use_given_queues_test/1,
    system_checks_leave_out_given_skipped_queues_test/1,
    check_lists_checks_in_start_order_test/1,
    check_reports_migration_in_progress_test/1,
    check_and_status_read_overlap_test/1,
    status_waits_out_a_moments_hold_test/1,
    unmatched_queue_names_counts_each_name_once_test/1,
    check_queue_count_fails_when_all_mirrored_skipped_test/1,
    check_queue_count_fails_when_named_queues_skipped_test/1,
    plugin_not_ready_error_is_readable_test/1,
    shovel_supervisor_not_running_test/1,
    validation_errors_are_readable_test/1,
    relaxed_checks_error_names_setting_test/1,
    memory_error_lists_nodes_test/1,
    snapshot_in_progress_error_names_volume_test/1,
    snapshot_in_progress_error_names_node_test/1,
    other_errors_keep_fallback_text_test/1,
    migration_queues_excludes_unmigratable_queues_test/1,
    migration_queues_filters_by_queue_names_test/1,
    migration_eligibility_reasons_test/1,
    suitability_ignores_non_mirrored_queue_test/1,
    suitability_ignores_queue_outside_queue_names_test/1,
    suitability_ignores_exclusive_queue_test/1,
    suitability_reports_named_unsuitable_queue_test/1,
    suitability_reports_long_name_test/1,
    longest_migratable_name_fits_shovel_test/1,
    synchronization_ignores_queue_outside_queue_names_test/1,
    synchronization_reports_named_unsynchronized_queue_test/1,
    leader_balance_reports_imbalanced_queues_test/1,
    leader_balance_ignores_queues_outside_queue_names_test/1,
    eligible_count_ignores_exclusive_queues_test/1,
    disk_estimate_counts_only_migrated_queues_test/1,
    queue_count_rejects_run_over_limit_test/1,
    queue_count_counts_only_named_queues_test/1,
    queue_count_caps_at_batch_size_test/1,
    queue_count_excludes_skipped_queues_test/1,
    suitability_does_not_report_too_many_queues_test/1,
    queue_count_result_reports_run_over_limit_test/1,
    queue_count_result_caps_at_batch_size_test/1,
    queue_count_result_excludes_skipped_queues_test/1,
    wait_for_migration_timeout_names_queue_test/1,
    crashed_worker_reports_once_test/1,
    default_queue_type_set_only_when_completed_test/1,
    migration_acts_as_one_user_test/1,
    timed_out_worker_reports_once_test/1,
    queue_completed_as_budget_ends_reported_completed_test/1,
    queue_failed_as_budget_ends_keeps_its_error_test/1,
    shovel_wait_takes_what_is_left_of_budget_test/1,
    completed_shovel_wait_ok_after_budget_test/1,
    timed_out_child_shovels_cleared_after_failing_queue_test/1,
    killed_child_queue_failed_before_shovels_cleared_test/1,
    killed_child_keeps_recorded_failure_test/1,
    shovel_without_parameter_cleared_test/1,
    stopped_shovel_without_parameter_test/1,
    shovel_stopped_from_other_node_test/1,
    shovel_stop_without_any_supervisor_test/1,
    shovel_stop_after_supervisor_shutdown_test/1,
    shovel_stop_timeout_not_retried_test/1,
    failed_clear_stops_shovel_without_parameter_test/1,
    cleanup_survives_failed_lookup_test/1,
    completed_after_budget_survives_mnesia_fault_test/1,
    unanswered_shovel_supervisor_skipped_test/1,
    running_dynamic_shovels_test/1,
    failed_tar_removes_partial_archive_test/1,
    crashed_child_reports_once_test/1,
    late_child_result_is_kept_test/1,
    other_messages_do_not_extend_wait_test/1,
    child_stops_with_worker_test/1,
    killed_child_reports_once_test/1,
    killed_child_clears_existing_shovels_test/1,
    slow_shovel_clear_is_not_killed_test/1,
    failed_status_write_reports_once_test/1,
    aborted_worker_reports_once_test/1,
    completed_queue_keeps_measured_count_test/1,
    completed_queue_keeps_rollback_metadata_test/1,
    completed_queue_without_record_test/1,
    failed_queue_keeps_rollback_metadata_test/1,
    failed_queue_without_record_test/1,
    failed_queue_error_keeps_unicode_test/1,
    timeout_error_keeps_unicode_test/1,
    shovel_timeout_error_message_test/1,
    unsynchronized_queues_message_keeps_unicode_test/1,
    unsynchronized_queues_message_capped_test/1,
    rollback_pending_is_sticky_test/1,
    skip_unstarted_queue_test/1,
    unstarted_queue_skipped_after_failure_test/1,
    started_queue_skipped_after_failure_test/1,
    dispatch_cut_short_records_rest_test/1,
    interrupt_transition_test/1,
    rollback_completed_transition_test/1,
    transition_of_missing_migration_test/1,
    rollback_skipped_ends_rollback_pending_test/1,
    rollback_pending_blocks_start_test/1,
    orphaned_in_progress_blocks_start_test/1,
    earlier_migration_work_blocks_start_test/1,
    orphans_refuse_start_through_chain_test/1,
    orphaned_detail_reads_status_first_test/1,
    orphaned_migration_detail_test/1,
    rollback_pending_error_names_migration_test/1,
    start_refused_while_rollback_pending_test/1,
    status_endpoint_marks_rollback_test/1,
    rollback_pending_advice_follows_recorded_snapshots_test/1,
    rollback_completed_after_pending_test/1,
    mark_rollback_completed_test/1,
    mark_rollback_completed_while_not_ready_test/1,
    no_rollback_pending_while_not_ready_test/1,
    count_update_waits_for_other_writer_test/1,
    snapshots_update_keeps_status_test/1,
    rollback_pending_failure_returns_error_test/1,
    old_snapshot_record_json_test/1,
    rollback_pending_json_is_bare_binary_test/1,
    skipped_status_json_lists_all_reasons_test/1,
    skipped_status_json_with_one_reason_test/1
]).

%% Test groups
all() ->
    [
        {group, listener_guard},
        {group, worker_pool},
        {group, lost_node},
        {group, base64url_encoding},
        {group, base64url_decoding},
        {group, roundtrip_tests},
        {group, migration_id_tests},
        {group, padding_tests},
        {group, compatibility_tests},
        {group, migration_checks},
        {group, queue_naming},
        {group, allow_message_ttl_options},
        {group, request_body},
        {group, ebs_snapshot_credentials},
        {group, plugin_version},
        {group, ebs_snapshot_tags},
        {group, ebs_snapshot_errors},
        {group, http_authorization},
        {group, cors_preflight},
        {group, shovel_verification},
        {group, quorum_message_count},
        {group, classic_queue_info},
        {group, resource_readings},
        {group, eligible_queue_count},
        {group, migration_queue_scope},
        {group, queue_count_limit},
        {group, skipped_status_json},
        {group, queue_selection},
        {group, compat_check_scope},
        {group, validation_error_text},
        {group, worker_outcome},
        {group, start_validation},
        {group, preparation_failure},
        {group, preparation_snapshots},
        {group, failure_reporting},
        {group, queue_status_records},
        {group, migration_records},
        {group, earlier_version_fix},
        {group, unsafe_mode},
        {group, client_connections},
        {group, app_start}
    ].

groups() ->
    [
        %% Not parallel: meck replaces modules node-wide.
        {client_connections, [], [
            every_protocol_closed_and_waited_for_test,
            mqtt_connections_missed_by_collector_closed_test,
            mqtt_connections_missed_by_raising_collector_closed_test,
            stopped_plugins_not_touched_test,
            closing_connection_supervisor_skipped_test,
            failed_listing_leaves_close_unverified_test,
            shared_web_stomp_listener_connections_listed_test,
            late_connection_closed_test,
            lingering_amqp10_reader_killed_test,
            failed_amqp091_close_does_not_stop_others_test,
            listener_connections_killed_test,
            listener_connections_listing_failure_skipped_test,
            listener_connection_supervisor_tree_killed_test,
            listener_connections_asked_to_close_left_test,
            preparation_closes_listener_connections_after_wait_test
        ]},
        {lost_node, [], [
            count_wait_reports_lost_node_test,
            count_wait_reports_failed_dispatch_test,
            queue_wait_reports_lost_node_test,
            queue_wait_keeps_failures_in_order_test,
            lost_node_queues_from_its_report_test,
            lost_node_queues_without_its_report_test,
            lost_node_fails_migration_test,
            unsafe_lost_node_tidies_failed_queues_test,
            watch_reports_exited_pool_test,
            watch_reports_failed_dispatch_test,
            watch_ignores_finished_dispatch_test,
            dispatch_raise_reports_failure_test,
            restore_wait_ends_on_lost_node_test,
            restore_wait_is_bounded_test,
            restore_wait_raises_on_error_test,
            end_migration_resumes_through_guard_test,
            node_lost_error_text_test,
            lost_node_queue_of_live_node_kept_test,
            lost_node_queue_ended_meanwhile_kept_test,
            two_lost_nodes_test,
            dispatch_raise_after_count_reports_failure_test,
            dispatch_refused_reports_failed_dispatch_test,
            watch_reports_missing_pool_test,
            watch_reports_each_node_once_test,
            restore_wait_ignores_reported_lost_node_test,
            restore_wait_counts_late_report_test,
            restore_wait_reports_missing_results_test,
            restore_wait_stops_gatherer_on_error_test,
            restore_task_reports_exit_test,
            restore_counts_nodes_before_dispatch_test,
            restore_wait_ends_on_failed_dispatch_test,
            dispatch_failed_error_text_test
        ]},
        {worker_pool, [], [
            pool_counts_task_until_it_ends_test,
            pool_task_crash_ends_its_count_test,
            pool_task_killed_ends_its_count_test,
            pool_crash_drops_waiting_tasks_test,
            pool_shutdown_ends_running_tasks_test,
            watch_reports_stopped_rqm_pool_test,
            plugin_supervisor_runs_rqm_pool_test
        ]},
        {listener_guard, [], [
            guard_resumes_when_coordinator_lost_test,
            guard_waits_for_local_work_test,
            guard_drops_tasks_of_exited_pool_test,
            guard_counts_task_of_exited_pool_test,
            guard_submits_to_counted_pool_test,
            guard_keeps_partial_suspend_while_draining_test,
            suspend_each_reports_suspended_test,
            unknown_ranch_listener_skipped_test,
            known_ranch_listener_badarg_raises_test,
            lone_unknown_ranch_listener_fails_test,
            guard_drops_work_of_exited_process_test,
            guard_ignores_task_without_pool_test,
            guard_exit_does_not_skip_task_test,
            guard_undoes_partial_suspend_test,
            guard_keeps_newer_suspension_test,
            guard_refuses_older_migration_test,
            guard_refuses_ended_coordinator_test,
            guard_refuses_work_only_for_lost_coordinator_test,
            guard_coordinator_done_test,
            coordinator_done_without_guard_test,
            guard_keeps_suspension_on_lost_connection_test,
            guard_resumes_after_coordinator_unreachable_test,
            guard_skips_resume_while_draining_test,
            guard_resumes_each_listener_test,
            restore_releases_guard_test,
            late_preparation_left_to_guard_test,
            guard_resumes_raised_suspend_on_done_test,
            guard_done_leaves_other_suspension_test,
            guard_done_drops_stranded_tasks_test,
            late_preparation_resumed_when_guard_does_not_own_test,
            late_resume_after_newer_suspension_test,
            late_preparation_resumed_without_guard_token_test,
            guard_resumes_orphaned_on_stop_test,
            dispatch_refused_after_coordinator_lost_test,
            dispatch_holds_listeners_test
        ]},
        %% Not parallel: meck replaces modules node-wide.
        {preparation_snapshots, [], [
            prep_snapshot_deleted_when_done_before_queue_work_test,
            restore_takes_snapshot_from_guard_test,
            late_resume_leaves_snapshot_to_guard_test,
            prep_snapshot_kept_when_done_after_queue_work_test,
            prep_snapshot_checked_with_coordinator_node_test,
            prep_snapshot_kept_after_lost_connection_test,
            late_prep_snapshot_deleted_after_done_test,
            superseded_prep_snapshot_kept_test,
            failed_prep_snapshot_delete_listed_test,
            prep_snapshot_kept_by_setting_listed_test,
            prep_snapshot_handed_to_coordinator_cleanup_test,
            released_prep_snapshot_unknown_test,
            coordinator_cleanup_lists_kept_snapshots_test,
            queue_work_may_have_started_test,
            kept_prep_snapshots_not_restorable_test,
            kept_prep_snapshot_handed_to_cleanup_test,
            pending_verdict_test,
            pending_snapshot_deleted_after_restart_test,
            pending_snapshot_forgotten_when_recorded_test,
            pending_snapshot_left_to_live_coordinator_test,
            pending_snapshot_kept_without_record_test,
            pending_snapshot_kept_by_setting_listed_test,
            pending_note_cleared_by_delete_test,
            pending_snapshot_of_other_mode_kept_test,
            pending_note_not_removed_fails_test,
            node_snapshot_shapes_test,
            transaction_log_sync_test,
            none_mode_snapshot_entries_test,
            interrupted_skip_reason_is_a_list_test,
            failed_run_names_first_queue_marked_failed_test,
            failed_run_with_unordered_result_stays_rollback_pending_test,
            interrupted_queue_keeps_its_record_test
        ]},
        {failure_reporting, [], [
            kept_ebs_snapshot_ids_test,
            kept_ebs_snapshot_ids_other_modes_test,
            service_available_init_state_timeout_test,
            rollback_hint_only_after_queue_migration_failure_test,
            kept_preparation_snapshots_are_named_test
        ]},
        {preparation_failure, [], [
            failed_preparation_cleans_up_snapshots_test,
            preparation_missing_result_fails_test,
            preparation_dispatch_failure_cleans_up_test,
            failed_connection_close_resumes_listeners_test,
            failed_preparation_leaves_superseded_listeners_test,
            guard_release_if_current_test,
            guard_resume_test,
            restore_resumes_through_guard_test,
            reported_node_down_waits_for_others_test,
            preparation_cleanup_counts_each_node_once_test,
            late_preparation_listeners_resumed_under_lock_test,
            start_retry_refused_while_cleanup_holds_lock_test,
            lost_node_fails_preparation_wait_test,
            peer_lost_during_preparation_test,
            cleanup_takes_no_lock_when_nothing_pending_test,
            cleanup_without_lock_skips_late_resume_test,
            drained_node_not_resumed_after_failed_preparation_test,
            late_node_resumed_before_others_report_test,
            blocked_late_resume_does_not_hold_up_others_test,
            coordinator_waits_for_cleanup_lock_test,
            peer_resumes_own_late_listeners_test,
            failed_preparation_does_not_wait_test,
            preparation_cleanup_skips_none_mode_test,
            preparation_cleanup_honours_setting_test,
            preparation_cleanup_runs_on_each_node_test,
            successful_preparation_keeps_snapshots_test
        ]},
        {base64url_encoding, [parallel], [
            base64url_encode_basic_test,
            base64url_encode_with_padding_test,
            base64url_encode_with_special_chars_test,
            base64url_encode_empty_binary_test,
            base64url_encode_large_binary_test
        ]},
        {base64url_decoding, [parallel], [
            base64url_decode_basic_test,
            base64url_decode_with_padding_test,
            base64url_decode_with_special_chars_test,
            base64url_decode_empty_binary_test,
            base64url_decode_invalid_length_test
        ]},
        {roundtrip_tests, [parallel], [
            base64url_roundtrip_test,
            base64url_roundtrip_migration_id_test,
            base64url_roundtrip_various_sizes_test
        ]},
        {migration_id_tests, [parallel], [
            migration_id_encoding_test,
            migration_id_no_url_unsafe_chars_test,
            migration_id_different_nodes_test,
            migration_id_different_timestamps_test,
            migration_ids_never_repeat_test,
            migration_ids_from_concurrent_callers_never_repeat_test,
            migration_id_parse_roundtrip_test,
            migration_id_unknown_atom_rejected_test,
            migration_id_wrong_shape_rejected_test
        ]},
        {padding_tests, [parallel], [
            add_base64_padding_test,
            add_base64_padding_edge_cases_test
        ]},
        {compatibility_tests, [parallel], [
            url_safety_test,
            standard_base64_comparison_test
        ]},
        {migration_checks, [parallel], [
            check_balance_test,
            estimate_queue_disk_usage_test,
            determine_insufficient_space_reason_test,
            has_all_mirrors_synchronized_test
        ]},
        {queue_naming, [parallel], [
            queue_naming_simple_test,
            queue_naming_with_underscores_test,
            queue_naming_with_hyphens_test,
            queue_naming_with_dots_test,
            queue_naming_multiple_underscores_test,
            queue_naming_looks_like_temp_test,
            queue_naming_empty_test,
            queue_naming_long_name_test,
            queue_naming_different_migration_ids_test
        ]},
        {allow_message_ttl_options, [parallel], [
            parse_options_allow_message_ttl_test,
            parse_options_defaults_test,
            parse_options_invalid_values_rejected_test,
            parse_options_set_default_queue_type_test,
            message_ttl_opts_forces_tolerance_test,
            message_ttl_opts_without_flag_test
        ]},
        {request_body, [parallel], [
            request_body_empty_test,
            request_body_object_test,
            request_body_invalid_json_test,
            request_body_not_object_test,
            request_body_error_rejects_request_test,
            unknown_option_rejected_test,
            vhost_key_ignored_test,
            every_option_accepted_test,
            queue_names_non_string_rejected_test
        ]},
        {ebs_snapshot_credentials, [], [
            delete_snapshot_request_test,
            delete_snapshot_dry_run_test,
            delete_snapshot_credentials_error_test,
            delete_snapshot_refreshed_credentials_test,
            delete_snapshot_credentials_still_missing_test,
            cleanup_deleted_snapshot_after_refresh_test,
            delete_snapshot_service_error_test,
            delete_snapshot_transport_error_retried_test,
            cleanup_already_deleted_snapshot_test,
            delete_snapshot_unexpected_response_test,
            delete_snapshot_not_found_retried_test,
            delete_snapshot_in_use_test,
            create_snapshot_transport_error_test,
            create_snapshot_undecodable_body_test
        ]},
        {plugin_version, [], [
            plugin_version_test
        ]},
        %% Not parallel: meck replaces modules node-wide.
        {app_start, [], [
            app_start_survives_sup_error_test,
            app_start_survives_sup_ignore_test,
            app_start_survives_raise_test,
            app_start_fails_after_boot_test,
            local_readiness_reports_unavailable_test,
            app_start_failure_cleared_test,
            application_starts_when_sup_fails_test
        ]},
        {ebs_snapshot_tags, [parallel], [
            build_snapshot_body_without_tags_test,
            build_snapshot_body_with_tags_test,
            parse_volume_keeps_tags_test,
            parse_volume_without_tag_set_test,
            snapshot_tags_copies_volume_tags_test,
            snapshot_tags_skips_reserved_and_purpose_keys_test,
            snapshot_tags_respects_ec2_tag_limit_test,
            snapshot_tags_keeps_name_at_ec2_tag_limit_test
        ]},
        %% Not parallel: meck replaces modules node-wide.
        {ebs_snapshot_errors, [], [
            snapshot_unauthorized_error_names_create_tags_test,
            snapshot_other_error_reports_code_without_hint_test,
            ebs_snapshot_copies_data_volume_tags_test,
            snapshot_dry_run_sends_real_request_test,
            snapshot_dry_run_refused_test,
            snapshot_not_permitted_on_all_nodes_message_test,
            snapshot_permitted_outside_ebs_mode_test,
            snapshot_dry_run_throttled_passes_test,
            snapshot_dry_run_transport_error_passes_test,
            unchecked_node_passes_snapshot_check_test,
            migration_error_with_non_latin1_queue_name_test,
            missing_data_volume_test,
            recurring_volume_discovery_failures_fail_dry_run_test,
            transient_volume_discovery_failure_passes_dry_run_test,
            describe_volumes_refused_fails_dry_run_test,
            describe_volumes_refused_not_retried_by_in_progress_check_test,
            describe_volumes_refused_before_credentials_loaded_test,
            describe_volumes_after_credentials_loaded_test,
            throttled_describe_volumes_is_retried_test,
            no_aws_credentials_fails_dry_run_test,
            aws_credentials_loaded_on_retry_test,
            snapshot_check_failure_precedence_test,
            data_volume_not_found_on_all_nodes_message_test,
            data_volume_not_found_message_names_each_cause_test,
            snapshot_refusal_reported_before_missing_volume_test,
            snapshots_in_progress_checks_data_volume_test,
            snapshots_in_progress_skipped_without_data_volume_test,
            snapshots_in_progress_refused_not_retried_test,
            checked_get_stops_retrying_at_deadline_test,
            status_json_converts_latin1_error_test,
            status_json_converts_latin1_queue_name_test,
            unsynchronized_queues_message_keeps_unicode_test,
            unsynchronized_queues_message_capped_test
        ]},
        {http_authorization, [parallel], [
            requires_admin_test
        ]},
        %% Not parallel: the tests set the management plugin's CORS origins.
        {cors_preflight, [], [
            cors_preflight_allowed_methods_test,
            cors_preflight_answers_every_route_test
        ]},
        %% Not parallel: meck replaces modules node-wide.
        {quorum_message_count, [], [
            quorum_count_includes_checked_out_test,
            quorum_count_read_retried_test,
            quorum_count_retry_uses_current_leader_test,
            quorum_count_read_failure_raises_test
        ]},
        %% Not parallel: meck replaces modules node-wide.
        {classic_queue_info, [], [
            classic_count_read_test,
            unanswered_classic_count_raises_test,
            unanswered_queue_fails_before_child_test,
            unanswered_queue_sorted_last_test
        ]},
        {resource_readings, [], [
            failed_disk_reading_reported_as_unknown_test,
            failed_memory_reading_reported_as_unknown_test,
            memory_over_limit_reported_before_unknown_test,
            failed_boot_answer_counts_as_not_booted_test
        ]},
        {shovel_verification, [], [
            verify_started_accepts_starting_shovel_test,
            verify_started_accepts_running_shovel_test,
            failed_shovel_stop_releases_shovel_lock_test,
            failed_shovel_start_releases_shovel_lock_test,
            failed_shovel_start_is_retried_test,
            failed_clear_after_failed_start_releases_shovel_lock_test,
            killed_caller_stops_shovel_call_test,
            shovel_uri_keeps_vhost_name_test,
            prefetch_within_configured_maximum_test
        ]},
        {eligible_queue_count, [], [
            eligible_count_dedupes_unsuitable_queues_test,
            eligible_count_ignores_unsuitable_queues_outside_queue_names_test,
            eligible_count_no_eligible_queues_test,
            suitability_error_counts_queues_test,
            eligible_count_named_queues_all_unsuitable_test,
            eligible_count_named_queues_not_found_test,
            eligible_count_named_queues_unsuitable_or_not_found_test,
            eligible_count_not_found_lists_each_name_once_test
        ]},
        %% Not parallel: meck replaces modules node-wide.
        {migration_queue_scope, [], [
            quorum_only_policy_limit_unsuitable_test,
            classic_limit_covers_quorum_limit_test,
            temporary_queue_limit_unsuitable_test,
            operator_policy_limit_unsuitable_test,
            quorum_length_limit_issue_message_test,
            over_quorum_max_length_unsuitable_test,
            over_quorum_max_length_bytes_unsuitable_test,
            over_temporary_queue_limit_unsuitable_test,
            no_quorum_limit_queue_not_asked_test,
            unanswered_queue_not_over_limit_test,
            over_quorum_length_limit_issue_message_test,
            suitability_returns_timed_out_queues_test,
            disk_check_does_not_ask_timed_out_queues_test,
            start_shares_timed_out_queues_with_disk_check_test,
            check_shares_timed_out_queues_with_disk_check_test,
            migration_queues_excludes_unmigratable_queues_test,
            migration_queues_filters_by_queue_names_test,
            migration_eligibility_reasons_test,
            suitability_ignores_non_mirrored_queue_test,
            suitability_ignores_queue_outside_queue_names_test,
            suitability_ignores_exclusive_queue_test,
            suitability_reports_named_unsuitable_queue_test,
            suitability_reports_long_name_test,
            longest_migratable_name_fits_shovel_test,
            synchronization_ignores_queue_outside_queue_names_test,
            synchronization_reports_named_unsynchronized_queue_test,
            leader_balance_reports_imbalanced_queues_test,
            leader_balance_ignores_queues_outside_queue_names_test,
            eligible_count_ignores_exclusive_queues_test,
            disk_estimate_counts_only_migrated_queues_test
        ]},
        %% Not parallel: meck and application env are node-wide.
        {queue_count_limit, [], [
            queue_count_rejects_run_over_limit_test,
            queue_count_counts_only_named_queues_test,
            queue_count_caps_at_batch_size_test,
            queue_count_excludes_skipped_queues_test,
            suitability_does_not_report_too_many_queues_test,
            queue_count_result_reports_run_over_limit_test,
            queue_count_result_caps_at_batch_size_test,
            queue_count_result_excludes_skipped_queues_test
        ]},
        %% Not parallel: meck replaces modules node-wide.
        {compat_check_scope, [], [
            compat_results_use_migration_set_test,
            compat_results_honour_queue_names_test,
            compat_issues_come_from_suitability_test,
            compat_issues_include_long_name_test,
            compat_issues_honour_allow_message_ttl_test,
            compat_issues_include_unsynchronized_test,
            compat_results_convert_latin1_queue_name_test,
            check_all_converts_latin1_vhost_name_test,
            start_unsynchronized_converts_latin1_queue_name_test,
            start_formatted_errors_give_readable_reason_test,
            chain_failures_keep_details_and_text_test,
            status_converts_latin1_vhost_name_test,
            display_id_keeps_unicode_test,
            check_all_route_checks_vhost_named_all_test,
            check_reads_queue_checks_once_test,
            check_reads_queue_set_once_test,
            check_vhost_reads_queue_set_once_test,
            system_checks_use_given_queues_test,
            system_checks_leave_out_given_skipped_queues_test,
            check_lists_checks_in_start_order_test,
            check_reports_migration_in_progress_test,
            check_and_status_read_overlap_test,
            status_waits_out_a_moments_hold_test,
            unmatched_queue_names_counts_each_name_once_test,
            check_queue_count_fails_when_all_mirrored_skipped_test,
            check_queue_count_fails_when_named_queues_skipped_test,
            plugin_not_ready_error_is_readable_test,
            shovel_supervisor_not_running_test
        ]},
        {validation_error_text, [parallel], [
            validation_errors_are_readable_test,
            relaxed_checks_error_names_setting_test,
            memory_error_lists_nodes_test,
            snapshot_in_progress_error_names_volume_test,
            snapshot_in_progress_error_names_node_test,
            other_errors_keep_fallback_text_test
        ]},
        {queue_selection, [], [
            select_migration_queues_reports_ineligible_test,
            exclude_skipped_test,
            batch_limit_test,
            node_selects_local_unskipped_queues_test,
            node_reads_only_durable_queues_test,
            batch_allocation_follows_leaders_test,
            batch_allocation_splits_evenly_test,
            batch_allocation_gives_spare_to_other_nodes_test,
            batch_allocation_stays_balanced_test,
            batch_allocation_moves_only_as_needed_test,
            batch_allocation_drains_lightest_nodes_test,
            batch_allocation_warns_when_unbalanced_test,
            batch_allocation_excludes_skipped_queues_test,
            batch_allocation_caps_at_eligible_queues_test,
            batch_allocation_without_batch_size_test,
            node_queue_names_override_batch_size_test,
            node_applies_batch_size_test,
            skipped_records_written_before_preparation_test
        ]},
        {start_validation, [], [
            start_refused_while_migration_runs_test,
            start_refused_while_shovel_supervisor_stopped_test,
            snapshot_dry_run_is_last_validation_step_test,
            snapshot_in_progress_check_runs_after_cheap_steps_test,
            snapshot_in_progress_checked_on_every_node_test,
            node_lost_during_dry_run_refuses_start_test,
            plugin_not_ready_after_dry_run_refuses_start_test,
            start_refused_while_local_plugin_not_ready_test,
            start_holds_lock_until_migration_has_it_test,
            start_waits_out_a_status_read_test,
            start_refused_when_migration_fails_before_record_test,
            migration_without_lock_recorded_not_started_test,
            migration_without_lock_with_taken_id_refused_test,
            migration_lets_start_go_holding_lock_test,
            migration_with_taken_id_refused_test,
            overlapping_status_reads_test,
            start_from_shell_waits_out_a_status_read_test,
            start_from_shell_holds_lock_through_checks_test,
            unanswered_queue_info_times_out_test,
            unanswered_queue_fails_disk_check_test,
            gone_queue_info_unreachable_test,
            gone_queue_fails_disk_check_test,
            deleted_or_moved_queue_read_again_test,
            queue_size_refusal_by_cause_test,
            disk_check_asks_queues_at_once_test,
            stuck_queue_size_asker_unanswered_test,
            migration_waits_out_a_status_read_test,
            unmatched_names_warned_only_for_a_start_that_passes_test,
            start_refused_while_rollback_pending_test,
            rollback_pending_error_names_migration_test
        ]},
        {worker_outcome, [], [
            wait_for_migration_timeout_names_queue_test,
            crashed_worker_reports_once_test,
            default_queue_type_set_only_when_completed_test,
            migration_acts_as_one_user_test,
            timed_out_worker_reports_once_test,
            queue_completed_as_budget_ends_reported_completed_test,
            queue_failed_as_budget_ends_keeps_its_error_test,
            shovel_wait_takes_what_is_left_of_budget_test,
            completed_shovel_wait_ok_after_budget_test,
            timed_out_child_shovels_cleared_after_failing_queue_test,
            killed_child_queue_failed_before_shovels_cleared_test,
            killed_child_keeps_recorded_failure_test,
            shovel_without_parameter_cleared_test,
            stopped_shovel_without_parameter_test,
            shovel_stopped_from_other_node_test,
            shovel_stop_without_any_supervisor_test,
            shovel_stop_after_supervisor_shutdown_test,
            shovel_stop_timeout_not_retried_test,
            failed_clear_stops_shovel_without_parameter_test,
            cleanup_survives_failed_lookup_test,
            completed_after_budget_survives_mnesia_fault_test,
            unanswered_shovel_supervisor_skipped_test,
            running_dynamic_shovels_test,
            failed_tar_removes_partial_archive_test,
            crashed_child_reports_once_test,
            late_child_result_is_kept_test,
            other_messages_do_not_extend_wait_test,
            child_stops_with_worker_test,
            killed_child_reports_once_test,
            killed_child_clears_existing_shovels_test,
            slow_shovel_clear_is_not_killed_test,
            failed_status_write_reports_once_test,
            aborted_worker_reports_once_test,
            unstarted_queue_skipped_after_failure_test,
            started_queue_skipped_after_failure_test,
            dispatch_cut_short_records_rest_test
        ]},
        %% Not parallel: the tests share one Mnesia table.
        {queue_status_records, [], [
            completed_queue_keeps_measured_count_test,
            completed_queue_keeps_rollback_metadata_test,
            completed_queue_without_record_test,
            failed_queue_keeps_rollback_metadata_test,
            failed_queue_without_record_test,
            failed_queue_error_keeps_unicode_test,
            timeout_error_keeps_unicode_test,
            shovel_timeout_error_message_test
        ]},
        %% Not parallel: the tests share the Mnesia tables, and meck replaces
        %% modules node-wide.
        %% Not parallel: meck replaces modules node-wide.
        {unsafe_mode, [], [
            unsafe_mode_options_test,
            unsafe_mode_recorded_test,
            unsafe_queue_failure_keeps_status_test,
            unsafe_failed_migration_is_skipped_not_completed_test,
            unsafe_phase_rules_test,
            unsafe_lost_coordinator_refuses_work_test,
            unsafe_strict_message_count_test,
            unsafe_declare_keeps_client_queue_test,
            unsafe_failed_queue_bindings_moved_test,
            unsafe_phase_two_unbinds_source_test
        ]},
        {earlier_version_fix, [], [
            earlier_version_fix_fresh_install_test,
            earlier_version_fix_records_test,
            earlier_version_fix_second_boot_test,
            earlier_version_fix_concurrent_test,
            init_state_runs_earlier_version_fix_test,
            init_state_failed_body_hides_setup_error_test,
            init_state_local_copy_type_test,
            earlier_version_fix_failed_can_end_rollback_test,
            init_state_creates_marker_table_when_cluster_whole_test
        ]},
        {migration_records, [], [
            rollback_pending_is_sticky_test,
            skip_unstarted_queue_test,
            rollback_completed_after_pending_test,
            interrupt_transition_test,
            rollback_completed_transition_test,
            transition_of_missing_migration_test,
            rollback_skipped_ends_rollback_pending_test,
            rollback_pending_blocks_start_test,
            orphaned_in_progress_blocks_start_test,
            earlier_migration_work_blocks_start_test,
            orphans_refuse_start_through_chain_test,
            orphaned_detail_reads_status_first_test,
            orphaned_migration_detail_test,
            status_endpoint_marks_rollback_test,
            mark_rollback_completed_test,
            mark_rollback_completed_while_not_ready_test,
            no_rollback_pending_while_not_ready_test,
            rollback_pending_advice_follows_recorded_snapshots_test,
            count_update_waits_for_other_writer_test,
            snapshots_update_keeps_status_test,
            rollback_pending_failure_returns_error_test,
            over_limit_after_preparation_fails_migration_test,
            unanswered_after_preparation_fails_migration_test,
            deleted_queue_after_preparation_passes_test,
            old_snapshot_record_json_test,
            not_started_record_keeps_existing_migration_test,
            migration_record_keeps_existing_migration_test,
            rollback_pending_keeps_first_error_test,
            migration_record_written_with_sync_writes_test,
            rollback_pending_json_is_bare_binary_test
        ]},
        {skipped_status_json, [parallel], [
            skipped_status_json_lists_all_reasons_test,
            skipped_status_json_with_one_reason_test
        ]}
    ].

%% Setup and teardown
init_per_suite(Config) ->
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(queue_status_records, Config) ->
    %% A RAM-only Mnesia with the plugin's queue status table.
    ok = application:set_env(mnesia, dir, ?config(priv_dir, Config)),
    ok = mnesia:start(),
    {atomic, ok} = mnesia:create_table(queue_migration_status, [
        {attributes, record_info(fields, queue_migration_status)},
        {ram_copies, [node()]}
    ]),
    Config;
init_per_group(Group, Config) when
    Group =:= migration_records; Group =:= preparation_snapshots
->
    %% A RAM-only Mnesia with both of the plugin's tables.
    ok = application:set_env(mnesia, dir, ?config(priv_dir, Config)),
    ok = mnesia:start(),
    {atomic, ok} = mnesia:create_table(queue_migration, [
        {attributes, record_info(fields, queue_migration)},
        {ram_copies, [node()]}
    ]),
    {atomic, ok} = mnesia:create_table(queue_migration_status, [
        {attributes, record_info(fields, queue_migration_status)},
        {ram_copies, [node()]}
    ]),
    Config;
init_per_group(Group, Config) when Group =:= earlier_version_fix; Group =:= unsafe_mode ->
    %% A RAM-only Mnesia with the plugin's migration and marker tables.
    ok = application:set_env(mnesia, dir, ?config(priv_dir, Config)),
    ok = mnesia:start(),
    {atomic, ok} = mnesia:create_table(queue_migration, [
        {attributes, record_info(fields, queue_migration)},
        {ram_copies, [node()]}
    ]),
    {atomic, ok} = mnesia:create_table(queue_migration_meta, [
        {attributes, record_info(fields, queue_migration_meta)},
        {ram_copies, [node()]}
    ]),
    {atomic, ok} = mnesia:create_table(queue_migration_status, [
        {attributes, record_info(fields, queue_migration_status)},
        {ram_copies, [node()]}
    ]),
    Config;
init_per_group(_GroupName, Config) ->
    Config.

end_per_group(Group, _Config) when
    Group =:= queue_status_records;
    Group =:= migration_records;
    Group =:= preparation_snapshots;
    Group =:= earlier_version_fix;
    Group =:= unsafe_mode
->
    stopped = mnesia:stop(),
    ok;
end_per_group(_GroupName, _Config) ->
    ok.

init_per_testcase(_TestCase, Config) ->
    Config.

end_per_testcase(_TestCase, _Config) ->
    %% A guard or fake pool left by a test that failed or timed out.
    _ = catch gen_server:stop(rqm_listener_guard),
    _ = persistent_term:erase(?START_FAILURE_KEY),
    _ = persistent_term:erase(?TEST_POLICIES_KEY),
    _ = catch gen_server:stop(rqm_init_state),
    _ = catch exit(whereis(rqm_test_pool), kill),
    _ = catch gen_server:stop(rqm_test_real_pool),
    _ = catch gen_server:stop(rqm_test_real_pool_tasks),
    _ = meck:unload(),
    application:unset_env(rabbitmq_queue_migration, snapshot_mode),
    application:unset_env(rabbitmq_queue_migration, ebs_volume_device),
    application:unset_env(rabbitmq_queue_migration, max_queues_for_migration),
    application:unset_env(rabbitmq_queue_migration, cleanup_snapshots_on_success),
    ok.

%% =============================================================================
%% URL-safe Base64 Encoding Tests
%% =============================================================================

base64url_encode_basic_test(_Config) ->
    % Test basic encoding
    Input = <<"hello world">>,
    % Standard base64 without padding
    Expected = <<"aGVsbG8gd29ybGQ">>,
    Result = rqm_util:base64url_encode(Input),
    ?assertEqual(Expected, Result).

base64url_encode_with_padding_test(_Config) ->
    % Test encoding that would normally require padding
    Input = <<"hello">>,
    Result = rqm_util:base64url_encode(Input),
    % Should not contain padding characters
    ?assertEqual(false, binary:match(Result, <<"=">>) =/= nomatch),
    ?assertEqual(<<"aGVsbG8">>, Result).

base64url_encode_with_special_chars_test(_Config) ->
    % Test encoding that produces + and / in standard base64
    % This binary is crafted to produce + and / characters in standard base64

    % This should produce "/////w==" in standard base64
    Input = <<255, 255, 255>>,
    StandardBase64 = base64:encode(Input),
    Result = rqm_util:base64url_encode(Input),

    % Verify standard base64 contains problematic characters
    ?assertNotEqual(nomatch, binary:match(StandardBase64, <<"/">>)),

    % Verify URL-safe version doesn't contain problematic characters
    ?assertEqual(nomatch, binary:match(Result, <<"+">>)),
    ?assertEqual(nomatch, binary:match(Result, <<"/">>)),
    ?assertEqual(nomatch, binary:match(Result, <<"=">>)).

base64url_encode_empty_binary_test(_Config) ->
    % Test encoding empty binary
    Input = <<>>,
    Expected = <<>>,
    Result = rqm_util:base64url_encode(Input),
    ?assertEqual(Expected, Result).

base64url_encode_large_binary_test(_Config) ->
    % Test encoding large binary
    Input = crypto:strong_rand_bytes(1024),
    Result = rqm_util:base64url_encode(Input),

    % Verify no problematic characters
    ?assertEqual(nomatch, binary:match(Result, <<"+">>)),
    ?assertEqual(nomatch, binary:match(Result, <<"/">>)),
    ?assertEqual(nomatch, binary:match(Result, <<"=">>)),

    % Verify it's not empty
    ?assertNotEqual(<<>>, Result).

%% =============================================================================
%% URL-safe Base64 Decoding Tests
%% =============================================================================

base64url_decode_basic_test(_Config) ->
    % Test basic decoding
    Input = <<"aGVsbG8gd29ybGQ">>,
    Expected = <<"hello world">>,
    Result = rqm_util:base64url_decode(Input),
    ?assertEqual(Expected, Result).

base64url_decode_with_padding_test(_Config) ->
    % Test decoding that requires padding

    % Missing padding
    Input = <<"aGVsbG8">>,
    Expected = <<"hello">>,
    Result = rqm_util:base64url_decode(Input),
    ?assertEqual(Expected, Result).

base64url_decode_with_special_chars_test(_Config) ->
    % Test decoding with URL-safe characters

    % URL-safe characters that should become ////
    Input = <<"____">>,
    % This should decode without error
    Result = rqm_util:base64url_decode(Input),
    ?assert(is_binary(Result)).

base64url_decode_empty_binary_test(_Config) ->
    % Test decoding empty binary
    Input = <<>>,
    Expected = <<>>,
    Result = rqm_util:base64url_decode(Input),
    ?assertEqual(Expected, Result).

base64url_decode_invalid_length_test(_Config) ->
    % Test decoding with invalid length (length % 4 == 1)

    % Length 1, should cause error
    Input = <<"a">>,
    ?assertError(
        invalid_base64_length,
        rqm_util:base64url_decode(Input)
    ).

%% =============================================================================
%% Round-trip Tests
%% =============================================================================

base64url_roundtrip_test(_Config) ->
    % Test various inputs for round-trip encoding/decoding
    TestInputs = [
        <<"hello world">>,
        <<"">>,
        <<"a">>,
        <<"ab">>,
        <<"abc">>,
        <<"abcd">>,
        crypto:strong_rand_bytes(100),
        <<255, 255, 255>>,
        <<0, 0, 0>>,
        <<"The quick brown fox jumps over the lazy dog">>
    ],

    lists:foreach(
        fun(Input) ->
            Encoded = rqm_util:base64url_encode(Input),
            Decoded = rqm_util:base64url_decode(Encoded),
            ?assertEqual(Input, Decoded)
        end,
        TestInputs
    ).

base64url_roundtrip_migration_id_test(_Config) ->
    % Test round-trip with actual migration ID structures
    TestMigrationIds = [
        {1234567890123, 'rabbit@node1'},
        {erlang:system_time(millisecond), node()},
        {0, 'test@localhost'},
        {999999999999999, 'very-long-node-name@some-host.example.com'}
    ],

    lists:foreach(
        fun(MigrationId) ->
            Binary = term_to_binary(MigrationId),
            Encoded = rqm_util:base64url_encode(Binary),
            Decoded = rqm_util:base64url_decode(Encoded),
            DecodedTerm = binary_to_term(Decoded),
            ?assertEqual(MigrationId, DecodedTerm)
        end,
        TestMigrationIds
    ).

base64url_roundtrip_various_sizes_test(_Config) ->
    % Test round-trip with various binary sizes
    Sizes = [0, 1, 2, 3, 4, 5, 10, 50, 100, 255, 256, 1000, 1024],

    lists:foreach(
        fun(Size) ->
            Input = crypto:strong_rand_bytes(Size),
            Encoded = rqm_util:base64url_encode(Input),
            Decoded = rqm_util:base64url_decode(Encoded),
            ?assertEqual(Input, Decoded)
        end,
        Sizes
    ).

%% =============================================================================
%% Migration ID Specific Tests
%% =============================================================================

migration_id_encoding_test(_Config) ->
    % Test the actual format_migration_id function
    MigrationId = {1234567890123, 'rabbit@node1'},
    EncodedId = rqm_util:format_migration_id(MigrationId),

    % Should be a binary
    ?assert(is_binary(EncodedId)),

    % Should not be empty
    ?assertNotEqual(<<>>, EncodedId),

    % Should be decodable back to original
    DecodedBinary = rqm_util:base64url_decode(EncodedId),
    DecodedId = binary_to_term(DecodedBinary),
    ?assertEqual(MigrationId, DecodedId).

migration_id_no_url_unsafe_chars_test(_Config) ->
    % Test that migration IDs never contain URL-unsafe characters
    TestMigrationIds = [
        {1234567890123, 'rabbit@node1'},
        {erlang:system_time(millisecond), node()},
        {0, 'test'},
        {999999999999999, 'very-long-node-name@some-host.example.com'},
        {1, 'a'},
        % Max 64-bit integer
        {18446744073709551615, 'max-int@node'}
    ],

    UnsafeChars = [<<"+">>, <<"/">>, <<"=">>],

    lists:foreach(
        fun(MigrationId) ->
            EncodedId = rqm_util:format_migration_id(MigrationId),
            lists:foreach(
                fun(UnsafeChar) ->
                    ?assertEqual(nomatch, binary:match(EncodedId, UnsafeChar))
                end,
                UnsafeChars
            )
        end,
        TestMigrationIds
    ).

migration_id_different_nodes_test(_Config) ->
    % Test that different nodes produce different encoded IDs
    Timestamp = 1234567890123,
    Node1 = 'rabbit@node1',
    Node2 = 'rabbit@node2',

    Id1 = rqm_util:format_migration_id({Timestamp, Node1}),
    Id2 = rqm_util:format_migration_id({Timestamp, Node2}),

    ?assertNotEqual(Id1, Id2).

migration_id_different_timestamps_test(_Config) ->
    % Test that different timestamps produce different encoded IDs
    Node = 'rabbit@node1',
    Timestamp1 = 1234567890123,
    Timestamp2 = 1234567890124,

    Id1 = rqm_util:format_migration_id({Timestamp1, Node}),
    Id2 = rqm_util:format_migration_id({Timestamp2, Node}),

    ?assertNotEqual(Id1, Id2).

%% Ids asked for faster than one per millisecond must still differ (#212).
migration_ids_never_repeat_test(_Config) ->
    Before = erlang:system_time(millisecond),
    Ids = [rqm_util:generate_migration_id() || _ <- lists:seq(1, 5000)],
    ?assertEqual(length(Ids), length(lists:usort(Ids))),
    ?assertEqual([node()], lists:usort([Node || {_, Node} <- Ids])),
    Timestamps = [Ts || {Ts, _} <- Ids],
    ?assertEqual(Timestamps, lists:sort(Timestamps)),
    ?assert(hd(Timestamps) >= Before).

migration_ids_from_concurrent_callers_never_repeat_test(_Config) ->
    Self = self(),
    Pids = [
        spawn_link(fun() ->
            Self ! {self(), [rqm_util:generate_migration_id() || _ <- lists:seq(1, 500)]}
        end)
     || _ <- lists:seq(1, 20)
    ],
    Ids = lists:append([
        receive
            {Pid, PidIds} -> PidIds
        end
     || Pid <- Pids
    ]),
    ?assertEqual(10000, length(lists:usort(Ids))).

migration_id_parse_roundtrip_test(_Config) ->
    MigrationId = rqm_util:generate_migration_id(),
    ?assertEqual(
        {ok, MigrationId},
        rqm_util:parse_migration_id(rqm_util:format_migration_id(MigrationId))
    ).

%% An ID naming a node this one has never seen must not add an atom.
migration_id_unknown_atom_rejected_test(_Config) ->
    Name = iolist_to_binary([
        "rqm_unknown_node_", integer_to_list(erlang:unique_integer([positive]))
    ]),
    %% {1, Name} in the external term format, built without creating the atom.
    Bin = <<131, 104, 2, 97, 1, 119, (byte_size(Name)), Name/binary>>,
    ?assertEqual(error, rqm_util:parse_migration_id(rqm_util:base64url_encode(Bin))),
    ?assertError(badarg, binary_to_existing_atom(Name)).

migration_id_wrong_shape_rejected_test(_Config) ->
    lists:foreach(
        fun(Term) ->
            Encoded = rqm_util:base64url_encode(term_to_binary(Term)),
            ?assertEqual(error, rqm_util:parse_migration_id(Encoded))
        end,
        [<<"x">>, {node(), 1}, {1, <<"x">>}, {<<"x">>, node()}, {1, node(), extra}, [1 | node()]]
    ).

%% =============================================================================
%% Padding Tests
%% =============================================================================

add_base64_padding_test(_Config) ->
    % Test padding addition for various lengths
    TestCases = [
        % Length 0 -> no padding
        {<<"">>, <<"">>},
        % Length 2 -> add 2 padding chars
        {<<"YQ">>, <<"YQ==">>},
        % Length 3 -> add 1 padding char
        {<<"YWI">>, <<"YWI=">>},
        % Length 4 -> no padding needed
        {<<"YWJD">>, <<"YWJD">>}
    ],

    lists:foreach(
        fun({Input, Expected}) ->
            Result = rqm_util:add_base64_padding(Input),
            ?assertEqual(Expected, Result)
        end,
        TestCases
    ).

add_base64_padding_edge_cases_test(_Config) ->
    % Test edge cases for padding

    % Length 1 should cause an error (invalid base64)
    ?assertError(
        invalid_base64_length,
        rqm_util:add_base64_padding(<<"A">>)
    ),

    % Length 5 should add 3 padding chars (5 % 4 = 1, invalid)
    ?assertError(
        invalid_base64_length,
        rqm_util:add_base64_padding(<<"ABCDE">>)
    ).

%% =============================================================================
%% Compatibility Tests
%% =============================================================================

url_safety_test(_Config) ->
    % Test that encoded values are safe for use in URLs
    TestData = [
        term_to_binary({erlang:system_time(millisecond), node()}),
        crypto:strong_rand_bytes(100),
        % Should produce lots of / and + in standard base64
        <<255, 255, 255, 255>>,
        term_to_binary([{key, value}, {another, <<"binary">>}])
    ],

    % Characters that are problematic in URLs
    ProblematicChars = [<<"+">>, <<"/">>, <<"=">>, <<" ">>, <<"?">>, <<"&">>, <<"#">>],

    lists:foreach(
        fun(Data) ->
            Encoded = rqm_util:base64url_encode(Data),
            lists:foreach(
                fun(ProblematicChar) ->
                    ?assertEqual(
                        nomatch,
                        binary:match(Encoded, ProblematicChar),
                        io_lib:format(
                            "Found problematic char ~p in encoded data ~p",
                            [ProblematicChar, Encoded]
                        )
                    )
                end,
                ProblematicChars
            )
        end,
        TestData
    ).

standard_base64_comparison_test(_Config) ->
    % Compare URL-safe base64 with standard base64 to ensure they're different
    % when standard base64 contains problematic characters

    % This produces "//8=" in standard base64
    TestData = <<255, 255>>,

    StandardEncoded = base64:encode(TestData),
    UrlSafeEncoded = rqm_util:base64url_encode(TestData),

    % They should be different
    ?assertNotEqual(StandardEncoded, UrlSafeEncoded),

    % Standard should contain problematic chars
    ?assertNotEqual(nomatch, binary:match(StandardEncoded, <<"/">>)),
    ?assertNotEqual(nomatch, binary:match(StandardEncoded, <<"=">>)),

    % URL-safe should not contain problematic chars
    ?assertEqual(nomatch, binary:match(UrlSafeEncoded, <<"/">>)),
    ?assertEqual(nomatch, binary:match(UrlSafeEncoded, <<"=">>)),

    % But they should decode to the same value
    StandardDecoded = base64:decode(StandardEncoded),
    UrlSafeDecoded = rqm_util:base64url_decode(UrlSafeEncoded),
    ?assertEqual(StandardDecoded, UrlSafeDecoded),
    ?assertEqual(TestData, UrlSafeDecoded).

%% =============================================================================
%% Migration Checks Tests
%% =============================================================================

check_balance_test(_Config) ->
    % Test balanced distribution
    BalancedDist = #{node1 => 10, node2 => 10, node3 => 10},
    ?assertEqual(
        {ok, balanced},
        rqm_checks_queue_set:check_balance(BalancedDist, 2.0, 30)
    ),

    % Test slightly imbalanced but acceptable
    SlightlyImbalanced = #{node1 => 8, node2 => 10, node3 => 12},
    ?assertEqual(
        {ok, balanced},
        rqm_checks_queue_set:check_balance(SlightlyImbalanced, 2.0, 30)
    ),

    % Test severely imbalanced
    SeverelyImbalanced = #{node1 => 2, node2 => 3, node3 => 25},
    ?assertMatch(
        {error, {imbalanced, _}},
        rqm_checks_queue_set:check_balance(SeverelyImbalanced, 2.0, 30)
    ),

    % Test single node
    SingleNode = #{node1 => 30, node2 => 0, node3 => 0},
    ?assertEqual(
        {ok, balanced},
        rqm_checks_queue_set:check_balance(SingleNode, 2.0, 30)
    ).

estimate_queue_disk_usage_test(_Config) ->
    % Test the disk usage estimation calculation logic
    % Note: This tests the calculation logic with direct values since we can't
    % easily mock queue objects in Common Test without complex setup

    % Test memory-based estimate (higher)
    Messages1 = 1000,
    % 10MB
    Memory1 = 10000000,
    MinPerMessage = 1024,
    % 20MB
    MemoryBased1 = Memory1 * 2,
    % ~1MB
    MessageBased1 = Messages1 * MinPerMessage,
    % Should be 20MB
    Expected1 = max(MemoryBased1, MessageBased1),
    ?assertEqual(20000000, Expected1),

    % Test message-based estimate (higher)
    Messages2 = 100000,
    % 1MB
    Memory2 = 1000000,
    % 2MB
    MemoryBased2 = Memory2 * 2,
    % ~100MB
    MessageBased2 = Messages2 * MinPerMessage,
    % Should be ~100MB
    Expected2 = max(MemoryBased2, MessageBased2),
    ?assertEqual(102400000, Expected2).

determine_insufficient_space_reason_test(_Config) ->
    % Test already below limit
    ?assertEqual(
        already_below_limit,
        rqm_checks_resources:determine_insufficient_space_reason(
            1000, 2000, 500, -1000
        )
    ),

    % Test insufficient available space
    ?assertEqual(
        insufficient_available_space,
        rqm_checks_resources:determine_insufficient_space_reason(
            10000, 2000, 10000, 8000
        )
    ),

    % Test would exceed limit after migration
    % Available space is sufficient, but after migration we'd be below the disk free limit
    ?assertEqual(
        would_exceed_limit_after_migration,
        rqm_checks_resources:determine_insufficient_space_reason(
            10000, 9500, 1000, 2000
        )
    ).

has_all_mirrors_synchronized_test(_Config) ->
    % Test with mock queue data structures
    % Since we can't easily create real amqqueue records in unit tests,
    % we test the logic with mock data that simulates the key behaviors

    % Test case 1: All mirrors synchronized (sync_pids = slave_pids)
    % This simulates a queue where all 3 mirrors are synchronized
    SyncPids1 = [pid1, pid2, pid3],
    SlavePids1 = [pid1, pid2, pid3],
    ?assertEqual(true, length(SyncPids1) =:= length(SlavePids1)),

    % Test case 2: Not all mirrors synchronized (sync_pids < slave_pids)
    % This simulates a queue where only 2 out of 3 mirrors are synchronized
    SyncPids2 = [pid1, pid2],
    SlavePids2 = [pid1, pid2, pid3],
    ?assertEqual(false, length(SyncPids2) =:= length(SlavePids2)),

    % Test case 3: No mirrors (empty lists)
    % This simulates a non-mirrored queue
    SyncPids3 = [],
    SlavePids3 = [],
    ?assertEqual(true, length(SyncPids3) =:= length(SlavePids3)),

    % Test case 4: Single mirror synchronized
    SyncPids4 = [pid1],
    SlavePids4 = [pid1],
    ?assertEqual(true, length(SyncPids4) =:= length(SlavePids4)).

%%--------------------------------------------------------------------
%% Queue Naming Tests
%%--------------------------------------------------------------------

queue_naming_simple_test(_Config) ->
    MigrationId = {1737438787123, 'rabbit@node1'},
    Original = <<"myqueue">>,

    Temp = rqm_queue_naming:add_temp_prefix(Original, MigrationId),
    ?assertEqual(<<"tmp_1737438787123_myqueue">>, Temp),

    Restored = rqm_queue_naming:remove_temp_prefix(Temp, MigrationId),
    ?assertEqual(Original, Restored).

queue_naming_with_underscores_test(_Config) ->
    MigrationId = {1737438787123, 'rabbit@node1'},
    Original = <<"my_queue_name">>,

    Temp = rqm_queue_naming:add_temp_prefix(Original, MigrationId),
    ?assertEqual(<<"tmp_1737438787123_my_queue_name">>, Temp),

    Restored = rqm_queue_naming:remove_temp_prefix(Temp, MigrationId),
    ?assertEqual(Original, Restored).

queue_naming_with_hyphens_test(_Config) ->
    MigrationId = {1737438787123, 'rabbit@node1'},
    Original = <<"my-queue-name">>,

    Temp = rqm_queue_naming:add_temp_prefix(Original, MigrationId),
    ?assertEqual(<<"tmp_1737438787123_my-queue-name">>, Temp),

    Restored = rqm_queue_naming:remove_temp_prefix(Temp, MigrationId),
    ?assertEqual(Original, Restored).

queue_naming_with_dots_test(_Config) ->
    MigrationId = {1737438787123, 'rabbit@node1'},
    Original = <<"my.queue.name">>,

    Temp = rqm_queue_naming:add_temp_prefix(Original, MigrationId),
    ?assertEqual(<<"tmp_1737438787123_my.queue.name">>, Temp),

    Restored = rqm_queue_naming:remove_temp_prefix(Temp, MigrationId),
    ?assertEqual(Original, Restored).

queue_naming_multiple_underscores_test(_Config) ->
    MigrationId = {1737438787123, 'rabbit@node1'},
    Original = <<"foo_bar_baz_qux">>,

    Temp = rqm_queue_naming:add_temp_prefix(Original, MigrationId),
    ?assertEqual(<<"tmp_1737438787123_foo_bar_baz_qux">>, Temp),

    Restored = rqm_queue_naming:remove_temp_prefix(Temp, MigrationId),
    ?assertEqual(Original, Restored).

queue_naming_looks_like_temp_test(_Config) ->
    MigrationId = {1737438787123, 'rabbit@node1'},
    Original = <<"tmp_9999999999999_foo_bar">>,

    Temp = rqm_queue_naming:add_temp_prefix(Original, MigrationId),
    ?assertEqual(<<"tmp_1737438787123_tmp_9999999999999_foo_bar">>, Temp),

    Restored = rqm_queue_naming:remove_temp_prefix(Temp, MigrationId),
    ?assertEqual(Original, Restored).

queue_naming_empty_test(_Config) ->
    MigrationId = {1737438787123, 'rabbit@node1'},
    Original = <<"">>,

    Temp = rqm_queue_naming:add_temp_prefix(Original, MigrationId),
    ?assertEqual(<<"tmp_1737438787123_">>, Temp),

    Restored = rqm_queue_naming:remove_temp_prefix(Temp, MigrationId),
    ?assertEqual(Original, Restored).

queue_naming_long_name_test(_Config) ->
    MigrationId = {1737438787123, 'rabbit@node1'},
    % RabbitMQ queue names can be up to 255 characters
    Original = binary:copy(<<"a">>, 200),

    Temp = rqm_queue_naming:add_temp_prefix(Original, MigrationId),
    Expected = <<"tmp_1737438787123_", Original/binary>>,
    ?assertEqual(Expected, Temp),

    Restored = rqm_queue_naming:remove_temp_prefix(Temp, MigrationId),
    ?assertEqual(Original, Restored).

queue_naming_different_migration_ids_test(_Config) ->
    MigrationId1 = {1737438787123, 'rabbit@node1'},
    MigrationId2 = {1737438999999, 'rabbit@node2'},
    Original = <<"myqueue">>,

    % Add prefix with first migration ID
    Temp1 = rqm_queue_naming:add_temp_prefix(Original, MigrationId1),
    ?assertEqual(<<"tmp_1737438787123_myqueue">>, Temp1),

    % Add prefix with second migration ID
    Temp2 = rqm_queue_naming:add_temp_prefix(Original, MigrationId2),
    ?assertEqual(<<"tmp_1737438999999_myqueue">>, Temp2),

    % Verify different temp names
    ?assertNotEqual(Temp1, Temp2),

    % Remove with correct migration IDs
    Restored1 = rqm_queue_naming:remove_temp_prefix(Temp1, MigrationId1),
    ?assertEqual(Original, Restored1),

    Restored2 = rqm_queue_naming:remove_temp_prefix(Temp2, MigrationId2),
    ?assertEqual(Original, Restored2).

%%--------------------------------------------------------------------
%% allow_message_ttl option tests
%%--------------------------------------------------------------------

%% allow_message_ttl is parsed from the request body as a boolean.
parse_options_allow_message_ttl_test(_Config) ->
    {ok, OptsTrue} = rqm_mgmt_options:parse_all_options(#{}, #{<<"allow_message_ttl">> => true}),
    ?assertEqual(true, maps:get(allow_message_ttl, OptsTrue)),

    {ok, OptsFalse} = rqm_mgmt_options:parse_all_options(#{}, #{<<"allow_message_ttl">> => false}),
    ?assertEqual(false, maps:get(allow_message_ttl, OptsFalse)).

%% An empty body succeeds. The two boolean options are always materialized
%% (defaulting to false); the value-typed options (batch_size, batch_order,
%% queue_names, tolerance) stay absent so their downstream defaults apply.
parse_options_defaults_test(_Config) ->
    ?assertEqual(
        {ok, #{skip_unsuitable_queues => false, allow_message_ttl => false}},
        rqm_mgmt_options:parse_all_options(#{}, #{})
    ),

    %% A value-typed option is only present when supplied.
    {ok, Opts} = rqm_mgmt_options:parse_all_options(#{}, #{<<"skip_unsuitable_queues">> => true}),
    ?assertEqual(true, maps:get(skip_unsuitable_queues, Opts)),
    ?assertEqual(false, maps:is_key(tolerance, Opts)).

%% A present-but-invalid value for any option is rejected rather than silently
%% ignored.
parse_options_invalid_values_rejected_test(_Config) ->
    ?assertMatch(
        {error, _},
        rqm_mgmt_options:parse_all_options(#{}, #{<<"allow_message_ttl">> => <<"yes">>})
    ),
    ?assertMatch(
        {error, _},
        rqm_mgmt_options:parse_all_options(#{}, #{<<"skip_unsuitable_queues">> => <<"nope">>})
    ),
    ?assertMatch(
        {error, _},
        rqm_mgmt_options:parse_all_options(#{}, #{<<"batch_order">> => <<"random">>})
    ),
    ?assertMatch(
        {error, _},
        rqm_mgmt_options:parse_all_options(#{}, #{<<"tolerance">> => 150.0})
    ),
    ?assertMatch(
        {error, _},
        rqm_mgmt_options:parse_all_options(#{}, #{<<"batch_size">> => -5})
    ),
    ?assertMatch(
        {error, _},
        rqm_mgmt_options:parse_all_options(#{}, #{<<"set_default_queue_type">> => <<"stream">>})
    ).

%% set_default_queue_type accepts only "quorum" or "classic"; absent leaves it unset.
parse_options_set_default_queue_type_test(_Config) ->
    {ok, OptsQuorum} = rqm_mgmt_options:parse_all_options(#{}, #{
        <<"set_default_queue_type">> => <<"quorum">>
    }),
    ?assertEqual(<<"quorum">>, maps:get(set_default_queue_type, OptsQuorum)),

    {ok, OptsClassic} = rqm_mgmt_options:parse_all_options(#{}, #{
        <<"set_default_queue_type">> => <<"classic">>
    }),
    ?assertEqual(<<"classic">>, maps:get(set_default_queue_type, OptsClassic)),

    %% Absent: the key is not added (downstream treats this as "leave unchanged").
    {ok, OptsAbsent} = rqm_mgmt_options:parse_all_options(#{}, #{}),
    ?assertEqual(false, maps:is_key(set_default_queue_type, OptsAbsent)),

    %% An invalid value is rejected.
    ?assertMatch(
        {error, _},
        rqm_mgmt_options:parse_all_options(#{}, #{<<"set_default_queue_type">> => <<"bogus">>})
    ).

%% allow_message_ttl forces tolerance to 100.0, overriding any supplied value.
message_ttl_opts_forces_tolerance_test(_Config) ->
    ?assertEqual(
        {true, 100.0}, rqm_validation:message_ttl_opts(safe, #{allow_message_ttl => true})
    ),

    %% An explicit tolerance is overridden when the flag is set.
    ?assertEqual(
        {true, 100.0},
        rqm_validation:message_ttl_opts(safe, #{allow_message_ttl => true, tolerance => 10.0})
    ).

%% Without the flag, tolerance is the supplied value, or undefined to fall back
%% to the configured defaults.
message_ttl_opts_without_flag_test(_Config) ->
    ?assertEqual({false, undefined}, rqm_validation:message_ttl_opts(safe, #{})),
    ?assertEqual(
        {false, undefined}, rqm_validation:message_ttl_opts(safe, #{allow_message_ttl => false})
    ),
    ?assertEqual(
        {false, 10.0},
        rqm_validation:message_ttl_opts(safe, #{allow_message_ttl => false, tolerance => 10.0})
    ).

delete_snapshot_request_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(rabbitmq_aws, get, 2, {ok, {[], [{"DeleteSnapshotResponse", []}]}}),
        ?assertEqual({ok, "snap-123"}, rqm_ebs:delete_volume_snapshot("snap-123")),
        ?assert(
            meck:called(
                rabbitmq_aws,
                get,
                ["ec2", "/?Action=DeleteSnapshot&SnapshotId=snap-123&Version=2016-11-15"]
            )
        )
    end).

delete_snapshot_dry_run_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(rabbitmq_aws, get, 2, {ok, {[], [{"DeleteSnapshotResponse", []}]}}),
        ?assertEqual(
            {ok, "snap-123"},
            rqm_ebs:delete_volume_snapshot("snap-123", #{dry_run => true})
        ),
        ?assert(
            meck:called(
                rabbitmq_aws,
                get,
                [
                    "ec2",
                    "/?Action=DeleteSnapshot&SnapshotId=snap-123&Version=2016-11-15&DryRun=true"
                ]
            )
        )
    end).

%% Missing or expired credentials are refreshed, in this process, by
%% api_get_request/2; rabbitmq_aws:refresh_credentials/0 is not safe to call.
delete_snapshot_credentials_error_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(rabbitmq_aws, get, 2, {error, {credentials, "Credentials expired!"}}),
        meck:expect(rabbitmq_aws, api_get_request, 2, {error, credentials}),
        ?assertEqual({error, credentials}, rqm_ebs:delete_volume_snapshot("snap-123")),
        ?assertEqual(1, meck:num_calls(rabbitmq_aws, get, '_')),
        ?assertEqual(0, meck:num_calls(rabbitmq_aws, refresh_credentials, '_'))
    end).

delete_snapshot_refreshed_credentials_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(
            rabbitmq_aws,
            get,
            2,
            meck:seq([
                {error, {credentials, "Credentials expired!"}},
                {ok, {[], [{"DeleteSnapshotResponse", []}]}}
            ])
        ),
        meck:expect(rabbitmq_aws, api_get_request, 2, {ok, [{"DescribeSnapshotsResponse", []}]}),
        ?assertEqual({ok, "snap-123"}, rqm_ebs:delete_volume_snapshot("snap-123")),
        ?assert(
            meck:called(rabbitmq_aws, api_get_request, [
                "ec2",
                "/?Action=DescribeSnapshots&Filter.1.Name=snapshot-id&Filter.1.Value.1=snap-123&Version=2016-11-15"
            ])
        ),
        ?assertEqual(
            2,
            meck:num_calls(rabbitmq_aws, get, [
                "ec2", "/?Action=DeleteSnapshot&SnapshotId=snap-123&Version=2016-11-15"
            ])
        ),
        ?assertEqual(0, meck:num_calls(rabbitmq_aws, refresh_credentials, '_'))
    end).

%% The error code is kept after a credential refresh too.
cleanup_deleted_snapshot_after_refresh_test(_Config) ->
    ok = application:set_env(rabbitmq_queue_migration, snapshot_mode, ebs),
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(
            rabbitmq_aws,
            get,
            2,
            meck:seq([{error, {credentials, "Credentials expired!"}}, snapshot_not_found_response()])
        ),
        meck:expect(rabbitmq_aws, api_get_request, 2, {ok, [{"DescribeSnapshotsResponse", []}]}),
        ?assertEqual(ok, rqm_snapshot:cleanup_snapshot(<<"snap-123">>))
    end).

delete_snapshot_credentials_still_missing_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(rabbitmq_aws, get, 2, {error, {credentials, undefined}}),
        meck:expect(rabbitmq_aws, api_get_request, 2, {ok, [{"DescribeSnapshotsResponse", []}]}),
        ?assertEqual({error, credentials}, rqm_ebs:delete_volume_snapshot("snap-123")),
        ?assertEqual(2, meck:num_calls(rabbitmq_aws, get, '_'))
    end).

%% An error EC2 may stop returning is retried, as before.
delete_snapshot_service_error_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(
            rabbitmq_aws,
            get,
            2,
            ec2_error_response("RequestLimitExceeded", "Request limit exceeded.")
        ),
        ?assertEqual(
            {error, "AWS service is unavailable"},
            rqm_ebs:delete_volume_snapshot("snap-123")
        ),
        ?assertEqual(5, meck:num_calls(rabbitmq_aws, get, '_'))
    end).

delete_snapshot_transport_error_retried_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(
            rabbitmq_aws,
            get,
            2,
            meck:seq([
                {error, timeout, undefined},
                {ok, {[], [{"DeleteSnapshotResponse", []}]}}
            ])
        ),
        ?assertEqual({ok, "snap-123"}, rqm_ebs:delete_volume_snapshot("snap-123"))
    end).

%% A snapshot that is already gone counts as cleaned up.
cleanup_already_deleted_snapshot_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(rabbitmq_aws, get, 2, snapshot_not_found_response()),
        ?assertEqual(ok, rqm_snapshot:cleanup_snapshot(<<"snap-123">>)),
        ?assertEqual(5, meck:num_calls(rabbitmq_aws, get, '_'))
    end).

%% EC2 can briefly report a snapshot it has just created as missing.
delete_snapshot_not_found_retried_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(
            rabbitmq_aws,
            get,
            2,
            meck:seq([snapshot_not_found_response(), {ok, {[], [{"DeleteSnapshotResponse", []}]}}])
        ),
        ?assertEqual({ok, "snap-123"}, rqm_ebs:delete_volume_snapshot("snap-123"))
    end).

delete_snapshot_unexpected_response_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(rabbitmq_aws, get, 2, {ok, {[], [{"SomethingElse", []}]}}),
        ?assertMatch(
            {error, {unexpected_response, _}}, rqm_ebs:delete_volume_snapshot("snap-123")
        )
    end).

snapshot_not_found_response() ->
    ec2_error_response("InvalidSnapshot.NotFound", "The snapshot 'snap-123' does not exist.").

delete_snapshot_in_use_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(
            rabbitmq_aws,
            get,
            2,
            ec2_error_response("InvalidSnapshot.InUse", "The snapshot is in use by ami-1.")
        ),
        ?assertMatch({error, {in_use, _}}, rqm_ebs:delete_volume_snapshot("snap-123")),
        ?assertEqual(1, meck:num_calls(rabbitmq_aws, get, '_'))
    end).

create_snapshot_transport_error_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(rabbitmq_aws, post, 4, {error, timeout, undefined}),
        ?assertEqual(
            {error, {request_failed, timeout}},
            rqm_ebs:create_volume_snapshot("vol-1")
        )
    end).

%% rabbitmq_aws:post/4 returns this for a 200 whose body it cannot decode.
create_snapshot_undecodable_body_test(_Config) ->
    with_rabbitmq_aws_mock(fun() ->
        meck:expect(
            rabbitmq_aws,
            post,
            4,
            {error, "Malformed response body", {[], "<html>gateway</html>"}}
        ),
        ?assertEqual(
            {error, {unexpected_response, "Malformed response body"}},
            rqm_ebs:create_volume_snapshot("vol-1")
        )
    end).

with_rabbitmq_aws_mock(Test) ->
    meck:new(rabbitmq_aws, [passthrough, no_link]),
    try
        Test()
    after
        meck:unload(rabbitmq_aws)
    end.

%% plugin_version/0 surfaces the application's `vsn' (baked in from
%% PROJECT_VERSION at build time) as a binary. Once the app is loaded it
%% must match the `vsn' key verbatim and never be the `unknown' fallback.
%% This is the value the management UI renders as the "Version" link and
%% the HTTP API returns in its `version' field.
plugin_version_test(_Config) ->
    %% Ensure the application is loaded so its `vsn' key is available;
    %% loading is idempotent and independent of the app being started.
    case application:load(rabbitmq_queue_migration) of
        ok -> ok;
        {error, {already_loaded, rabbitmq_queue_migration}} -> ok
    end,
    Version = rqm_util:plugin_version(),
    ?assert(is_binary(Version)),
    ?assertNotEqual(<<>>, Version),
    ?assertNotEqual(<<"unknown">>, Version),
    {ok, Vsn} = application:get_key(rabbitmq_queue_migration, vsn),
    ?assertEqual(unicode:characters_to_binary(Vsn), Version).

%% =============================================================================
%% EBS Snapshot Tagging Tests
%% =============================================================================

build_snapshot_body_without_tags_test(_Config) ->
    ?assertEqual(
        "Action=CreateSnapshot&VolumeId=vol-1&Description=RabbitMQ%20snapshot"
        "&Version=2016-11-15",
        rqm_ebs:build_snapshot_body("vol-1", <<"RabbitMQ snapshot">>, [], false)
    ).

%% Keys and values are URI-encoded, and tags are numbered from 1 in order.
build_snapshot_body_with_tags_test(_Config) ->
    Tags = [
        {"Name", "my-cluster"},
        {"team:owner", "ops@example.com"}
    ],
    ?assertEqual(
        "Action=CreateSnapshot&VolumeId=vol-1&Description=desc"
        "&TagSpecification.1.ResourceType=snapshot"
        "&TagSpecification.1.Tag.1.Key=Name"
        "&TagSpecification.1.Tag.1.Value=my-cluster"
        "&TagSpecification.1.Tag.2.Key=team%3Aowner"
        "&TagSpecification.1.Tag.2.Value=ops%40example.com"
        "&Version=2016-11-15",
        rqm_ebs:build_snapshot_body("vol-1", "desc", Tags, false)
    ).

parse_volume_keeps_tags_test(_Config) ->
    Volume = rqm_ebs:parse_volume(
        parsed_volume_item([{"Name", "my-cluster"}, {"Initialized", "true"}])
    ),
    ?assertEqual("vol-1", proplists:get_value(volume_id, Volume)),
    ?assertEqual(
        [{device, "/dev/sdh"}, {state, "attached"}],
        proplists:get_value(attachment, Volume)
    ),
    ?assertEqual(
        [{"Name", "my-cluster"}, {"Initialized", "true"}],
        proplists:get_value(tags, Volume)
    ).

parse_volume_without_tag_set_test(_Config) ->
    Volume = rqm_ebs:parse_volume(parsed_volume_item(no_tag_set)),
    ?assertEqual([], proplists:get_value(tags, Volume)).

snapshot_tags_copies_volume_tags_test(_Config) ->
    VolumeTags = [{"Name", "my-cluster"}, {"Team", "my-team"}],
    ?assertEqual(
        [
            {"Name", "my-cluster"},
            {"Team", "my-team"},
            {"rabbitmq-queue-migration:purpose", "pre-migration"}
        ],
        rqm_snapshot:snapshot_tags(VolumeTags)
    ).

snapshot_tags_skips_reserved_and_purpose_keys_test(_Config) ->
    VolumeTags = [
        {"aws:cloudformation:stack-name", "my-stack"},
        {"rabbitmq-queue-migration:purpose", "something-else"},
        {"Name", "my-cluster"}
    ],
    ?assertEqual(
        [{"Name", "my-cluster"}, {"rabbitmq-queue-migration:purpose", "pre-migration"}],
        rqm_snapshot:snapshot_tags(VolumeTags)
    ).

snapshot_tags_respects_ec2_tag_limit_test(_Config) ->
    VolumeTags = [{"key" ++ integer_to_list(N), "v"} || N <- lists:seq(1, 50)],
    Tags = rqm_snapshot:snapshot_tags(VolumeTags),
    ?assertEqual(50, length(Tags)),
    ?assertEqual({"rabbitmq-queue-migration:purpose", "pre-migration"}, lists:last(Tags)).

%% With 50 copyable volume tags one must go to make room for the purpose tag,
%% and it must not be Name, even when Name comes last.
snapshot_tags_keeps_name_at_ec2_tag_limit_test(_Config) ->
    VolumeTags =
        [{"key" ++ integer_to_list(N), "v"} || N <- lists:seq(1, 49)] ++
            [{"Name", "my-cluster"}],
    Tags = rqm_snapshot:snapshot_tags(VolumeTags),
    ?assertEqual(50, length(Tags)),
    ?assert(lists:member({"Name", "my-cluster"}, Tags)),
    ?assertNot(lists:member({"key49", "v"}, Tags)),
    ?assertEqual({"rabbitmq-queue-migration:purpose", "pre-migration"}, lists:last(Tags)).

%% Parse a DescribeVolumes item the same way rabbitmq_aws parses the response.
parsed_volume_item(Tags) ->
    [{"item", Props}] = rabbitmq_aws_xml:parse(describe_volumes_item("vol-1", "/dev/sdh", Tags)),
    {"item", Props}.

%% =============================================================================
%% EBS Snapshot Error Reporting Tests
%% =============================================================================

%% The AWS message names the instance role, so it must not reach the stored
%% migration error.
snapshot_unauthorized_error_names_create_tags_test(_Config) ->
    ?assertEqual(
        <<
            "Snapshot creation failed: UnauthorizedOperation (the plugin's AWS credentials, "
            "normally the EC2 instance role, lack a required permission; "
            "credentials set up for 1.x lack ec2:CreateTags; the required permissions are in "
            "https://github.com/amazon-mq/rabbitmq-queue-migration/blob/main/docs/EC2_SETUP.md)"
        >>,
        snapshot_failure_message(
            "UnauthorizedOperation",
            "You are not authorized to perform this operation. User: "
            "arn:aws:sts::111122223333:assumed-role/broker-role/i-1 is not authorized"
        )
    ).

%% A message outside Latin-1 must not crash formatting.
snapshot_other_error_reports_code_without_hint_test(_Config) ->
    ?assertEqual(
        <<"Snapshot creation failed: SnapshotCreationPerVolumeRateExceeded">>,
        snapshot_failure_message(
            "SnapshotCreationPerVolumeRateExceeded", "Ralentissez, \x{90E8}\x{7F72}"
        )
    ).

%% Run a snapshot that EC2 rejects with Code and Message, and return the
%% migration error that a failed preparation records. The gatherer wraps a
%% node's preparation error as {error, {migration_preparation, Error}}.
snapshot_failure_message(Code, Message) ->
    mock_ebs_instance(ec2_error_response(Code, Message)),
    {error, Error} = rqm_snapshot:create_snapshot(<<"/">>),
    rqm_migration_error:format_migration_error(throw, {error, {migration_preparation, Error}}).

%% The instance has a root volume and the RabbitMQ data volume, listed root
%% first. The CreateSnapshot request must target the data volume and carry the
%% data volume's tags, not the root volume's.
ebs_snapshot_copies_data_volume_tags_test(_Config) ->
    mock_ebs_instance(
        {ok, {
            [],
            rabbitmq_aws_xml:parse(
                "<CreateSnapshotResponse><snapshotId>snap-1</snapshotId>"
                "<volumeId>vol-data</volumeId><status>pending</status></CreateSnapshotResponse>"
            )
        }}
    ),
    ?assertEqual(
        {ok, {<<"snap-1">>, <<"vol-data">>, <<"i-1">>}},
        rqm_snapshot:create_snapshot(<<"/">>)
    ),
    Body = meck:capture(first, rabbitmq_aws, post, '_', 3),
    ?assertMatch("Action=CreateSnapshot&VolumeId=vol-data&" ++ _, Body),
    %% The body must end here: a real snapshot request must not be a dry run.
    ?assert(lists:suffix(?DATA_VOLUME_TAG_SPECIFICATION ++ "&Version=2016-11-15", Body)).

%% The dry run must be the real request, tags included, plus DryRun=true:
%% EC2 checks the tagging permission only when the request carries tags.
snapshot_dry_run_sends_real_request_test(_Config) ->
    mock_ebs_instance(ec2_error_response("DryRunOperation", "Request would have succeeded")),
    ?assertEqual(ok, rqm_snapshot:check_snapshot_permitted()),
    Body = meck:capture(first, rabbitmq_aws, post, '_', 3),
    ?assertMatch("Action=CreateSnapshot&VolumeId=vol-data&" ++ _, Body),
    ?assertNotEqual(
        nomatch,
        string:find(Body, ?DATA_VOLUME_TAG_SPECIFICATION ++ "&Version=2016-11-15&DryRun=true")
    ).

snapshot_dry_run_refused_test(_Config) ->
    mock_ebs_instance(ec2_error_response("UnauthorizedOperation", "You are not authorized")),
    ?assertEqual(
        {error, {snapshot_not_permitted, "UnauthorizedOperation"}},
        rqm_snapshot:check_snapshot_permitted()
    ).

%% Runs the cluster-wide check through erpc against this node only.
snapshot_not_permitted_on_all_nodes_message_test(_Config) ->
    mock_ebs_instance(ec2_error_response("UnauthorizedOperation", "You are not authorized")),
    ok = meck:new(rabbit_nodes, [no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node()] end),
    {error, {snapshot_not_permitted_on_nodes, BadNodes}} =
        rqm_checks_cluster:check_snapshot_permitted_on_all_nodes(),
    ?assertEqual([node()], BadNodes),
    ?assertEqual(
        rqm_util:unicode_format(
            "EC2 refused the EBS snapshot dry run (UnauthorizedOperation) on 1 node(s): ~ts. "
            "The AWS credentials the plugin uses (normally the EC2 instance role) must allow "
            "ec2:DescribeVolumes, ec2:CreateSnapshot and ec2:CreateTags; "
            "credentials set up for 1.x lack ec2:CreateTags; the required permissions are in "
            "https://github.com/amazon-mq/rabbitmq-queue-migration/blob/main/docs/EC2_SETUP.md",
            [node()]
        ),
        rqm_checks_format:format_snapshot_not_permitted_error(BadNodes)
    ).

%% Outside ebs mode the check must not touch EC2 at all. The check fails open,
%% so a return of ok alone would not show that; count the calls instead.
%% stub_all makes meck record a call to any function of the two modules.
snapshot_permitted_outside_ebs_mode_test(_Config) ->
    ok = meck:new([rabbitmq_aws_config, rabbitmq_aws], [no_link, stub_all]),
    lists:foreach(
        fun(Mode) ->
            ok = application:set_env(rabbitmq_queue_migration, snapshot_mode, Mode),
            ?assertEqual(ok, rqm_snapshot:check_snapshot_permitted())
        end,
        [none, tar]
    ),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws_config, '_', '_')),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, '_', '_')).

%% Throttling says nothing about permissions, so it must not block migration.
snapshot_dry_run_throttled_passes_test(_Config) ->
    mock_ebs_instance(ec2_error_response("RequestLimitExceeded", "Request limit exceeded.")),
    ?assertEqual(ok, rqm_snapshot:check_snapshot_permitted()),
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, post, '_')).

%% rabbitmq_aws:post/4 returns this shape for an httpc failure.
snapshot_dry_run_transport_error_passes_test(_Config) ->
    mock_ebs_instance({error, timeout, undefined}),
    ?assertEqual(ok, rqm_snapshot:check_snapshot_permitted()),
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, post, '_')).

%% A node whose check cannot run passes; only a refusal blocks.
unchecked_node_passes_snapshot_check_test(_Config) ->
    ok = meck:new(rabbit_nodes, [no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node()] end),
    ok = meck:new(rqm_snapshot, [passthrough, no_link]),
    ok = meck:expect(rqm_snapshot, check_snapshot_permitted, fun() -> error(boom) end),
    ?assertEqual(ok, rqm_checks_cluster:check_snapshot_permitted_on_all_nodes()),
    ?assertEqual(1, meck:num_calls(rqm_snapshot, check_snapshot_permitted, [])).

%% A queue named outside Latin-1 must not stop the migration error from being
%% stored, and must be stored as valid UTF-8.
migration_error_with_non_latin1_queue_name_test(_Config) ->
    lists:foreach(
        fun(Name) ->
            Queue = #resource{virtual_host = <<"/">>, kind = queue, name = Name},
            ?assertEqual(
                <<"Migration failed: 1 error(s), 0 aborted. No rollback needed. First error: ",
                    Name/binary, " - timeout">>,
                rqm_migration_error:format_migration_error(
                    throw, {migration_failed_no_rollback, {errors, [{error, Queue, timeout}]}}
                )
            ),
            %% The shape a failed queue worker reports.
            ?assertEqual(
                <<"Migration failed: 1 error(s), 0 aborted. First error: ", Name/binary,
                    " - timeout">>,
                rqm_migration_error:format_migration_error(
                    error,
                    {migration_failed_rollback_pending,
                        {errors, [{error, Queue, {exit, timeout, []}}]}}
                )
            )
        end,
        [<<"\x{6CE8}\x{6587}"/utf8>>, <<"caf\x{E9}"/utf8>>]
    ).

%% 1.x stored a first failed queue named café as the Latin-1 byte 0xE9, which
%% rabbit_json cannot encode. Every serializer that emits a stored error must
%% still produce a document rabbit_json can encode.
status_json_converts_latin1_error_test(_Config) ->
    Prefix = <<"Migration failed: 1 error(s), 0 aborted. No rollback needed. First error: ">>,
    Stored = <<Prefix/binary, "caf", 16#E9, " - timeout">>,
    Expected = <<Prefix/binary, "caf\x{E9}"/utf8, " - timeout">>,
    Migration = #queue_migration{
        id = {1700000000000, node()},
        vhost = <<"/">>,
        started_at = {1700, 0, 0},
        total_queues = 1,
        completed_queues = 0,
        status = failed,
        error = Stored
    },
    QueueStatus = #queue_migration_status{
        queue_resource = #resource{virtual_host = <<"/">>, kind = queue, name = <<"q">>},
        total_messages = 0,
        migrated_messages = 0,
        status = failed,
        error = Stored
    },
    lists:foreach(
        fun(Json) ->
            #{<<"error">> := Error} = rabbit_json:decode(rabbit_json:encode(Json)),
            ?assertEqual(Expected, Error)
        end,
        [
            rqm_mgmt_json:migration_to_json(Migration),
            rqm_mgmt_json:migration_to_json_detail(Migration),
            rqm_mgmt_json:queue_status_to_json(QueueStatus)
        ]
    ).

%% With no volume at the configured device, the real snapshot would fail
%% after migration preparation has closed every client connection, so the dry
%% run must fail too, without sending a CreateSnapshot (#130). The device is
%% not the default, so the check must read the setting.
missing_data_volume_test(_Config) ->
    mock_ebs_instance(
        [describe_volumes_item("vol-data", "/dev/sdh", [{"Name", "my-cluster"}])],
        {error, unexpected}
    ),
    ok = application:set_env(rabbitmq_queue_migration, ebs_volume_device, "/dev/sdf"),
    ?assertEqual(
        {error,
            {data_volume_not_found, #{
                reason => no_rabbitmq_volumes_found, ebs_volume_device => "/dev/sdf"
            }}},
        rqm_snapshot:check_snapshot_permitted()
    ),
    ?assertEqual(
        {error, {volume_discovery_failed, no_rabbitmq_volumes_found}},
        rqm_snapshot:create_snapshot(<<"/">>)
    ),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, post, '_')).

%% More than one volume at the configured device fails the dry run as well.
recurring_volume_discovery_failures_fail_dry_run_test(_Config) ->
    Data = fun(Id) -> describe_volumes_item(Id, "/dev/sdh", [{"Name", "my-cluster"}]) end,
    mock_ebs_instance([Data("vol-a"), Data("vol-b")], {error, unexpected}),
    ?assertEqual(
        {error,
            {data_volume_not_found, #{
                reason => {multiple_rabbitmq_volumes_found, ["vol-a", "vol-b"]},
                ebs_volume_device => "/dev/sdh"
            }}},
        rqm_snapshot:check_snapshot_permitted()
    ),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, post, '_')).

%% Discovery failures that may not recur pass: an EC2 error other than a
%% refusal that outlasts the retries, a transport error, no volumes at all (a
%% DescribeVolumes sent to the fallback region lists none), and no instance
%% ID (the instance metadata service can time out).
transient_volume_discovery_failure_passes_dry_run_test(_Config) ->
    mock_ebs_instance({error, unexpected}),
    lists:foreach(
        fun(Result) ->
            ok = meck:expect(rabbitmq_aws, get, fun("ec2", _) -> Result end),
            ?assertEqual(ok, rqm_snapshot:check_snapshot_permitted())
        end,
        [
            ec2_error_response("RequestLimitExceeded", "Request limit exceeded."),
            {error, timeout, undefined},
            {ok, {[], describe_volumes_response([])}}
        ]
    ),
    ok = meck:expect(rabbitmq_aws_config, instance_id, fun() -> {error, undefined} end),
    ?assertEqual(ok, rqm_snapshot:check_snapshot_permitted()),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, post, '_')),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, api_get_request, '_')).

%% A throttled DescribeVolumes is retried, so the CreateSnapshot dry run still
%% runs and can catch a missing ec2:CreateTags.
throttled_describe_volumes_is_retried_test(_Config) ->
    mock_ebs_instance(ec2_error_response("UnauthorizedOperation", "You are not authorized")),
    {ok, {[], DescribeVolumes}} = rabbitmq_aws:get("ec2", "/?Action=DescribeVolumes"),
    ok = meck:reset(rabbitmq_aws),
    Throttled = ec2_error_response("RequestLimitExceeded", "Request limit exceeded."),
    ok = meck:expect(
        rabbitmq_aws, get, 2, meck:seq([Throttled, Throttled, {ok, {[], DescribeVolumes}}])
    ),
    ?assertEqual(
        {error, {snapshot_not_permitted, "UnauthorizedOperation"}},
        rqm_snapshot:check_snapshot_permitted()
    ),
    ?assertEqual(3, meck:num_calls(rabbitmq_aws, get, '_')),
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, post, '_')).

%% A role that may not describe volumes cannot take the snapshot either. The
%% dry run must report the refusal without retrying it, and send no
%% CreateSnapshot (#134).
describe_volumes_refused_fails_dry_run_test(_Config) ->
    mock_ebs_instance({error, unexpected}),
    Refused = ec2_error_response("UnauthorizedOperation", "You are not authorized"),
    ok = meck:expect(rabbitmq_aws, get, fun("ec2", "/?Action=DescribeVolumes" ++ _) -> Refused end),
    ?assertEqual(
        {error, {snapshot_not_permitted, "UnauthorizedOperation"}},
        rqm_snapshot:check_snapshot_permitted()
    ),
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, get, '_')),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, api_get_request, '_')),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, post, '_')).

%% Every node checks for a snapshot in progress, so a refused DescribeVolumes
%% must not be retried there either: the check passes at once, and the dry run
%% then refuses the start.
describe_volumes_refused_not_retried_by_in_progress_check_test(_Config) ->
    mock_ebs_instance({error, unexpected}),
    Refused = ec2_error_response("UnauthorizedOperation", "You are not authorized"),
    ok = meck:expect(rabbitmq_aws, get, fun("ec2", "/?Action=DescribeVolumes" ++ _) -> Refused end),
    ?assertEqual(ok, rqm_snapshot:check_no_snapshots_in_progress()),
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, get, '_')),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, api_get_request, '_')).

%% On a node where nothing has loaded credentials yet, get/2 cannot sign the
%% request. The lookup loads them with api_get_request/2, in this process,
%% whose retries end in "AWS service is unavailable" for a refusal, then asks
%% again and gets EC2's error code.
describe_volumes_refused_before_credentials_loaded_test(_Config) ->
    mock_ebs_instance({error, unexpected}),
    Refused = ec2_error_response("UnauthorizedOperation", "You are not authorized"),
    ok = meck:expect(
        rabbitmq_aws, get, 2, meck:seq([{error, {credentials, undefined}}, Refused])
    ),
    ok = meck:expect(rabbitmq_aws, api_get_request, fun("ec2", "/?Action=DescribeVolumes" ++ _) ->
        {error, "AWS service is unavailable"}
    end),
    ?assertEqual(
        {error, {snapshot_not_permitted, "UnauthorizedOperation"}},
        rqm_snapshot:check_snapshot_permitted()
    ),
    ?assertEqual(2, meck:num_calls(rabbitmq_aws, get, '_')),
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, api_get_request, '_')),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, post, '_')).

%% When the refresh's own DescribeVolumes succeeds, its answer is used: the
%% lookup does not ask again, and goes on to the CreateSnapshot dry run.
describe_volumes_after_credentials_loaded_test(_Config) ->
    mock_ebs_instance(ec2_error_response("DryRunOperation", "Request would have succeeded")),
    ok = meck:expect(rabbitmq_aws, get, fun("ec2", _) -> {error, {credentials, undefined}} end),
    ?assertEqual(ok, rqm_snapshot:check_snapshot_permitted()),
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, get, '_')),
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, api_get_request, '_')),
    ?assertMatch(
        "Action=CreateSnapshot&VolumeId=vol-data&" ++ _,
        meck:capture(first, rabbitmq_aws, post, '_', 3)
    ).

%% No credentials at all, for example without an instance profile: the real
%% snapshot could not be signed either, so the dry run fails, after loading
%% them has been tried more than once (#134).
no_aws_credentials_fails_dry_run_test(_Config) ->
    mock_ebs_instance({error, unexpected}),
    ok = meck:expect(rabbitmq_aws, get, fun("ec2", _) -> {error, {credentials, undefined}} end),
    ok = meck:expect(rabbitmq_aws, api_get_request, fun("ec2", _) -> {error, credentials} end),
    ?assertEqual({error, no_aws_credentials}, rqm_snapshot:check_snapshot_permitted()),
    ?assertEqual(3, meck:num_calls(rabbitmq_aws, api_get_request, '_')),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, post, '_')).

%% Credentials that load on a later attempt let the check go on.
aws_credentials_loaded_on_retry_test(_Config) ->
    mock_ebs_instance(ec2_error_response("DryRunOperation", "Request would have succeeded")),
    {ok, Volumes} = rabbitmq_aws:api_get_request("ec2", "/?Action=DescribeVolumes"),
    ok = meck:reset(rabbitmq_aws),
    ok = meck:expect(rabbitmq_aws, get, fun("ec2", _) -> {error, {credentials, undefined}} end),
    ok = meck:expect(
        rabbitmq_aws, api_get_request, 2, meck:seq([{error, credentials}, {ok, Volumes}])
    ),
    ?assertEqual(ok, rqm_snapshot:check_snapshot_permitted()),
    ?assertEqual(2, meck:num_calls(rabbitmq_aws, api_get_request, '_')).

%% The cluster-wide check reports a refusal first, then missing credentials,
%% then a missing volume, and names the nodes without credentials.
snapshot_check_failure_precedence_test(_Config) ->
    ok = meck:new(rabbit_nodes, [no_link]),
    ok = meck:new(rqm_snapshot, [passthrough, no_link]),
    NotFound =
        {error,
            {data_volume_not_found, #{
                reason => no_rabbitmq_volumes_found, ebs_volume_device => "/dev/sdh"
            }}},
    Check = fun(NodeResults) ->
        ok = meck:expect(rabbit_nodes, list_running, fun() -> [node() || _ <- NodeResults] end),
        ok = meck:expect(rqm_snapshot, check_snapshot_permitted, 0, meck:seq(NodeResults)),
        rqm_checks_cluster:check_snapshot_permitted_on_all_nodes()
    end,
    ?assertEqual(
        {error, {snapshot_not_permitted_on_nodes, [node()]}},
        Check([NotFound, {error, no_aws_credentials}, {error, {snapshot_not_permitted, "x"}}])
    ),
    {error, {no_aws_credentials_on_nodes, [_]}} =
        Error =
        Check([NotFound, {error, no_aws_credentials}]),
    ?assertEqual(
        rqm_util:unicode_format(
            "No AWS credentials could be loaded on 1 node(s): ~ts. In ebs snapshot mode the "
            "plugin needs credentials, normally from the EC2 instance role, that allow the "
            "permissions in "
            "https://github.com/amazon-mq/rabbitmq-queue-migration/blob/main/docs/EC2_SETUP.md",
            [node()]
        ),
        rqm_checks_format:format_validation_error(Error)
    ).

%% Through the cluster-wide check, against this node only: the error names the
%% node, the cause and the setting to change.
data_volume_not_found_on_all_nodes_message_test(_Config) ->
    mock_ebs_instance(
        [describe_volumes_item("vol-root", "/dev/xvda", [{"Name", "root-disk"}])],
        {error, unexpected}
    ),
    ok = meck:new(rabbit_nodes, [no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node()] end),
    {error, {data_volume_not_found_on_nodes, NotFound}} =
        Error =
        rqm_checks_cluster:check_snapshot_permitted_on_all_nodes(),
    ?assertEqual(
        [{node(), #{reason => no_rabbitmq_volumes_found, ebs_volume_device => "/dev/sdh"}}],
        NotFound
    ),
    ?assertEqual(
        rqm_util:unicode_format(
            "The EBS data volume to snapshot was not found on 1 node(s): ~ts "
            "(no attached EBS volume has device /dev/sdh. Set queue_migration.ebs_volume_device "
            "to the device name EC2 reports for the RabbitMQ data volume's attachment, such as "
            "/dev/sdh, not the NVMe name the operating system shows, and restart the node).",
            [node()]
        ),
        rqm_checks_format:format_validation_error(Error)
    ).

%% Each cause has its own text; several nodes are listed in order.
data_volume_not_found_message_names_each_cause_test(_Config) ->
    Message = rqm_checks_format:format_data_volume_not_found_error([
        {a@h, #{reason => no_rabbitmq_volumes_found, ebs_volume_device => "/dev/sdf"}},
        {b@h, #{
            reason => {multiple_rabbitmq_volumes_found, ["vol-a", "vol-b"]},
            ebs_volume_device => "/dev/sdh"
        }}
    ]),
    ?assertMatch(
        <<
            "The EBS data volume to snapshot was not found on 2 node(s): "
            "a@h (no attached EBS volume has device /dev/sdf. ",
            _/binary
        >>,
        Message
    ),
    ?assertNotEqual(
        nomatch,
        binary:match(
            Message,
            <<
                "; b@h (2 attached EBS volumes have device /dev/sdh: vol-a, vol-b. "
                "The plugin snapshots exactly one volume; set queue_migration.ebs_volume_device "
                "to the RabbitMQ data volume's device and restart the node)."
            >>
        )
    ).

%% A refusal on one node is reported even when another node's volume is missing.
snapshot_refusal_reported_before_missing_volume_test(_Config) ->
    ok = meck:new(rabbit_nodes, [no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node(), node()] end),
    ok = meck:new(rqm_snapshot, [passthrough, no_link]),
    ok = meck:sequence(rqm_snapshot, check_snapshot_permitted, 0, [
        {error,
            {data_volume_not_found, #{reason => no_volumes_found, ebs_volume_device => "/dev/sdh"}}},
        {error, {snapshot_not_permitted, "UnauthorizedOperation"}}
    ]),
    ?assertEqual(
        {error, {snapshot_not_permitted_on_nodes, [node()]}},
        rqm_checks_cluster:check_snapshot_permitted_on_all_nodes()
    ).

%% The in-progress check must look up the snapshots of the data volume, not
%% the root volume listed before it, and report a pending one.
snapshots_in_progress_checks_data_volume_test(_Config) ->
    mock_ebs_instance({error, unexpected}),
    Snapshots = rabbitmq_aws_xml:parse(
        "<DescribeSnapshotsResponse><snapshotSet><item><snapshotId>snap-1</snapshotId>"
        "<volumeId>vol-data</volumeId><status>pending</status><progress>10%</progress>"
        "</item></snapshotSet></DescribeSnapshotsResponse>"
    ),
    Volumes = describe_volumes_response([
        describe_volumes_item("vol-root", "/dev/xvda", [{"Name", "root-disk"}]),
        describe_volumes_item("vol-data", "/dev/sdh", [{"Name", "my-cluster"}])
    ]),
    ok = meck:expect(rabbitmq_aws, get, fun
        ("ec2", "/?Action=DescribeVolumes" ++ _) -> {ok, {[], Volumes}};
        ("ec2", "/?Action=DescribeSnapshots" ++ _) -> {ok, {[], Snapshots}}
    end),
    ?assertEqual(
        {error,
            {snapshot_in_progress, #{
                volume_id => "vol-data", snapshot_id => "snap-1", state => "pending"
            }}},
        rqm_snapshot:check_no_snapshots_in_progress()
    ),
    SnapshotsPath = meck:capture(last, rabbitmq_aws, get, '_', 2),
    ?assertMatch(
        "/?Action=DescribeSnapshots&Filter.1.Name=volume-id&Filter.1.Value.1=vol-data&" ++ _,
        SnapshotsPath
    ).

%% Without a data volume at the configured device there is nothing to check:
%% the check passes and sends no DescribeSnapshots.
snapshots_in_progress_skipped_without_data_volume_test(_Config) ->
    mock_ebs_instance(
        [describe_volumes_item("vol-root", "/dev/xvda", [{"Name", "root-disk"}])],
        {error, unexpected}
    ),
    ?assertEqual(ok, rqm_snapshot:check_no_snapshots_in_progress()),
    %% The volume is looked up as the dry run looks it up, and no
    %% DescribeSnapshots is sent.
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, get, '_')),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, api_get_request, '_')).

%% EC2 refusing DescribeSnapshots is not retried; the check logs it and
%% passes, and the dry run refuses the start (#326).
snapshots_in_progress_refused_not_retried_test(_Config) ->
    mock_ebs_instance({error, unexpected}),
    Volumes = describe_volumes_response([
        describe_volumes_item("vol-data", "/dev/sdh", [{"Name", "my-cluster"}])
    ]),
    Refused = ec2_error_response("UnauthorizedOperation", "not authorized"),
    ok = meck:expect(rabbitmq_aws, get, fun
        ("ec2", "/?Action=DescribeVolumes" ++ _) -> {ok, {[], Volumes}};
        ("ec2", "/?Action=DescribeSnapshots" ++ _) -> Refused
    end),
    ?assertEqual(ok, rqm_snapshot:check_no_snapshots_in_progress()),
    %% One DescribeVolumes, one DescribeSnapshots.
    ?assertEqual(2, meck:num_calls(rabbitmq_aws, get, '_')).

%% No request, and no retry, starts that could not end before the deadline
%% (#326).
checked_get_stops_retrying_at_deadline_test(_Config) ->
    ok = meck:new(rabbitmq_aws, [no_link]),
    Path = "/?Action=DescribeSnapshots",
    Throttled = ec2_error_response("RequestLimitExceeded", "slow down"),
    ok = meck:expect(rabbitmq_aws, get, fun("ec2", _Path) -> Throttled end),
    Now = erlang:monotonic_time(millisecond),
    %% Too late for a first request.
    ?assertEqual(
        {error, {deadline_reached, "DescribeSnapshots"}},
        rqm_ebs:checked_get("DescribeSnapshots", Path, Now)
    ),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, get, '_')),
    %% Time for one request, but not for a retry.
    ?assertMatch(
        {error, {ec2_error, _}},
        rqm_ebs:checked_get("DescribeSnapshots", Path, Now + 3400)
    ),
    ?assertEqual(1, meck:num_calls(rabbitmq_aws, get, '_')),
    %% Time for a request, but not for loading credentials.
    ok = meck:expect(rabbitmq_aws, get, fun("ec2", _Path) -> {error, {credentials, expired}} end),
    ok = meck:expect(rabbitmq_aws, api_get_request, fun("ec2", _Path) -> {ok, []} end),
    ?assertEqual(
        {error, {deadline_reached, "DescribeSnapshots"}},
        rqm_ebs:checked_get(
            "DescribeSnapshots", Path, erlang:monotonic_time(millisecond) + 10000
        )
    ),
    ?assertEqual(0, meck:num_calls(rabbitmq_aws, api_get_request, '_')).

describe_volumes_response(VolumeItems) ->
    rabbitmq_aws_xml:parse(
        "<DescribeVolumesResponse><volumeSet>" ++ lists:append(VolumeItems) ++
            "</volumeSet></DescribeVolumesResponse>"
    ).

%% Mock an EC2 instance with a root volume listed before the RabbitMQ data
%% volume, and have CreateSnapshot return PostResult.
mock_ebs_instance(PostResult) ->
    mock_ebs_instance(
        [
            describe_volumes_item("vol-root", "/dev/xvda", [{"Name", "root-disk"}]),
            describe_volumes_item("vol-data", "/dev/sdh", [{"Name", "my-cluster"}, {"Team", "t"}])
        ],
        PostResult
    ).

mock_ebs_instance(VolumeItems, PostResult) ->
    ok = application:set_env(rabbitmq_queue_migration, snapshot_mode, ebs),
    ok = application:set_env(rabbitmq_queue_migration, ebs_volume_device, "/dev/sdh"),
    DescribeVolumes = describe_volumes_response(VolumeItems),
    ok = meck:new(rabbitmq_aws_config, [no_link]),
    ok = meck:expect(rabbitmq_aws_config, region, fun() -> {ok, "us-east-1"} end),
    ok = meck:expect(rabbitmq_aws_config, instance_id, fun() -> {ok, "i-1"} end),
    ok = meck:new(rabbitmq_aws, [no_link]),
    ok = meck:expect(rabbitmq_aws, set_region, fun("us-east-1") -> ok end),
    ok = meck:expect(rabbitmq_aws, api_get_request, fun("ec2", _Path) -> {ok, DescribeVolumes} end),
    %% The dry run's DescribeVolumes, which keeps EC2's error (#134).
    ok = meck:expect(rabbitmq_aws, get, fun("ec2", "/?Action=DescribeVolumes" ++ _) ->
        {ok, {[], DescribeVolumes}}
    end),
    ok = meck:expect(rabbitmq_aws, post, fun("ec2", "/", _Body, _Headers) -> PostResult end).

%% An EC2 4xx error response as rabbitmq_aws:post/4 returns it.
ec2_error_response(Code, Message) ->
    Xml =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<Response><Errors><Error><Code>" ++ Code ++ "</Code><Message>" ++ Message ++
            "</Message></Error></Errors><RequestID>r-1</RequestID></Response>",
    %% httpc hands rabbitmq_aws the body as a list of UTF-8 bytes.
    {error, "Bad Request", {
        [], rabbitmq_aws_xml:parse(binary_to_list(unicode:characters_to_binary(Xml)))
    }}.

%% A DescribeVolumes <item>; `no_tag_set' omits the <tagSet> element, as EC2
%% does for a volume without tags.
describe_volumes_item(VolumeId, Device, Tags) ->
    "<item><volumeId>" ++ VolumeId ++
        "</volumeId><size>8</size><volumeType>gp3</volumeType><status>in-use</status>"
        "<attachmentSet><item><device>" ++ Device ++
        "</device><status>attached</status></item></attachmentSet>" ++
        tag_set_xml(Tags) ++ "</item>".

tag_set_xml(no_tag_set) ->
    "";
tag_set_xml(Tags) ->
    "<tagSet>" ++
        lists:append([
            "<item><key>" ++ K ++ "</key><value>" ++ V ++ "</value></item>"
         || {K, V} <- Tags
        ]) ++ "</tagSet>".

%% Which endpoint and method combinations need the administrator tag rather
%% than monitoring. An endpoint or method not listed here must need
%% administrator.
requires_admin_test(_Config) ->
    Cases = [
        {status_list, <<"GET">>, false},
        {status_list, <<"HEAD">>, false},
        {status_detail, <<"GET">>, false},
        {status_detail, <<"HEAD">>, false},
        {rollback_pending, <<"GET">>, false},
        {rollback_pending, <<"HEAD">>, false},
        {check, <<"POST">>, false},
        {check_all_vhosts, <<"POST">>, false},
        {check, <<"OPTIONS">>, false},
        {start, <<"OPTIONS">>, false},
        {status_detail, <<"POST">>, true},
        {start, <<"POST">>, true},
        {start_vhost, <<"POST">>, true},
        {interrupt, <<"POST">>, true},
        {check, <<"GET">>, true},
        {check, <<"HEAD">>, true},
        {start, <<"GET">>, true},
        {interrupt, <<"GET">>, true},
        {status_list, <<"POST">>, true},
        {status_list, <<"DELETE">>, true},
        {rollback_pending, <<"PUT">>, true},
        {some_future_endpoint, <<"GET">>, true}
    ],
    [
        ?assertEqual({Endpoint, Method, Expected}, {
            Endpoint, Method, rqm_mgmt:requires_admin(Endpoint, Method)
        })
     || {Endpoint, Method, Expected} <- Cases
    ],
    ok.

%% Client connections (#300)

-define(CLOSE_REASON, "rqm: preparation").

%% Every protocol's connections are closed, each as its plugin closes them,
%% and waited for. The Web STOMP connection is a TLS one on a listener bound
%% to an address of its own.
every_protocol_closed_and_waited_for_test(_Config) ->
    Conns = #{
        amqp091 => [connection()],
        amqp10 => [connection()],
        mqtt => [connection()],
        stomp => [connection()],
        web_stomp => [connection()],
        stream => [connection()]
    },
    with_plugins(all_plugins(), fun() ->
        mock_connections(Conns, #{web_stomp_child => cowboy_tls, web_stomp_ip => {127, 0, 0, 2}}),
        ?assertEqual({6, true}, rqm_util:close_local_client_connections()),
        [?assertEqual(false, is_process_alive(P)) || P <- lists:append(maps:values(Conns))],
        ?assertEqual(
            lists:sort([
                {amqp091, ?CLOSE_REASON},
                {amqp10, ?CLOSE_REASON},
                {mqtt, maintenance},
                {stomp, ?CLOSE_REASON},
                {web_stomp, ?CLOSE_REASON},
                {stream, ?CLOSE_REASON}
            ]),
            lists:sort(closed_connections())
        ),
        ?assert(meck:called(ranch, procs, [{acceptor, {127, 0, 0, 2}, 15673}, connections]))
    end).

%% An MQTT connection the Ra client-id collector does not list, as when its
%% query fails, is still closed and waited for, as an MQTT connection; a stream
%% connection, registered as non-AMQP too, is closed only as a stream (#330).
mqtt_connections_missed_by_collector_closed_test(_Config) ->
    mqtt_connections_missed_by_collector_closed(fun() -> ok end).

%% The same when the collector's query raises, as it does when no Ra server
%% answers (#330).
mqtt_connections_missed_by_raising_collector_closed_test(_Config) ->
    mqtt_connections_missed_by_collector_closed(fun() ->
        ok = meck:expect(rabbit_mqtt, local_connection_pids, fun() -> error({case_clause, x}) end)
    end).

mqtt_connections_missed_by_collector_closed(Mock) ->
    Conns = #{mqtt_unlisted => [connection()], stream => [connection()]},
    with_plugins(all_plugins(), fun() ->
        mock_connections(Conns, #{}),
        ok = Mock(),
        ?assertEqual({2, true}, rqm_util:close_local_client_connections()),
        [?assertEqual(false, is_process_alive(P)) || P <- lists:append(maps:values(Conns))],
        ?assertEqual(
            lists:sort([{mqtt_unlisted, maintenance}, {stream, ?CLOSE_REASON}]),
            lists:sort(closed_connections())
        )
    end).

%% A plugin that is not running is neither listed nor asked to close.
stopped_plugins_not_touched_test(_Config) ->
    Conns = #{amqp091 => [connection()]},
    with_plugins([], fun() ->
        mock_connections(Conns, #{}),
        ?assertEqual({1, true}, rqm_util:close_local_client_connections()),
        ?assertEqual(0, meck:num_calls(rabbit_amqp1_0, list, '_')),
        ?assertEqual(0, meck:num_calls(rabbit_mqtt, local_connection_pids, '_')),
        ?assertEqual(0, meck:num_calls(ranch, procs, '_')),
        ?assertEqual(0, meck:num_calls(pg_local, get_members, '_'))
    end).

%% A connection supervisor that exits while it is listed is skipped, and the
%% other connections are still closed.
closing_connection_supervisor_skipped_test(_Config) ->
    Conns = #{stomp => [connection(), connection()]},
    with_plugins([rabbitmq_stomp], fun() ->
        mock_connections(Conns, #{extra_stomp_sups => [exited_process()]}),
        ?assertEqual({2, true}, rqm_util:close_local_client_connections()),
        ?assertEqual([{stomp, ?CLOSE_REASON}, {stomp, ?CLOSE_REASON}], closed_connections())
    end).

%% A listing that fails is not read as no connections: the close is not
%% verified, and the other protocols are still closed.
failed_listing_leaves_close_unverified_test(_Config) ->
    Conns = #{amqp091 => [connection()], web_stomp => [connection()]},
    with_plugins([rabbitmq_web_stomp], fun() ->
        mock_connections(Conns, #{}),
        ok = meck:expect(ranch, procs, fun(_, connections) -> error(badarg) end),
        ?assertEqual({1, false}, rqm_util:close_local_client_connections()),
        ?assertEqual([{amqp091, ?CLOSE_REASON}], closed_connections())
    end).

%% The connections of a dual-stack Web STOMP listener with no `ip' set are
%% listed through the address whose ranch listener they share; the other
%% address's record lists nothing of its own (#323).
shared_web_stomp_listener_connections_listed_test(_Config) ->
    Conn = connection(),
    with_plugins([rabbitmq_web_stomp], fun() ->
        mock_connections(#{web_stomp => [Conn]}, #{}),
        Listeners = [
            #listener{node = node(), protocol = 'http/web-stomp', ip_address = Ip, port = 15674}
         || Ip <- [{0, 0, 0, 0, 0, 0, 0, 0}, {0, 0, 0, 0}]
        ],
        ok = meck:expect(rabbit_networking, node_client_listeners, fun(_) -> Listeners end),
        Known = rabbit_networking:ranch_ref({0, 0, 0, 0, 0, 0, 0, 0}, 15674),
        Sup = connection_sup(cowboy_clear, Conn),
        ok = meck:expect(ranch, procs, fun
            (Ref, connections) when Ref =:= Known -> [Sup];
            (_, connections) -> error(badarg)
        end),
        ok = meck:new(ranch_server, [no_link]),
        ok = meck:expect(ranch_server, get_listener_sups, fun() -> [{Known, self()}] end),
        ?assertEqual({[{web_stomp, Conn}], []}, rqm_util:local_client_connections())
    end).

%% A connection that registers after the first pass is closed too.
late_connection_closed_test(_Config) ->
    Late = connection(),
    with_plugins([rabbitmq_mqtt], fun() ->
        mock_connections(#{}, #{}),
        Polls = counters:new(1, []),
        ok = meck:expect(rabbit_mqtt, local_connection_pids, fun() ->
            ok = counters:add(Polls, 1, 1),
            case counters:get(Polls, 1) of
                1 -> [];
                _ -> alive([Late])
            end
        end),
        ?assertEqual({1, true}, rqm_util:close_local_client_connections()),
        ?assertEqual([{mqtt, maintenance}], closed_connections())
    end).

%% An AMQP 1.0 reader leaves the connection list once asked to close but can
%% outlive it, waiting for its client. It counts as open until it is killed.
lingering_amqp10_reader_killed_test(_Config) ->
    Reader = spawn(fun() ->
        receive
            {close, amqp10, _} -> timer:sleep(infinity)
        end
    end),
    MRef = monitor(process, Reader),
    with_plugins([rabbitmq_amqp1_0], fun() ->
        mock_connections(#{}, #{}),
        Asked = counters:new(1, []),
        ok = meck:expect(rabbit_amqp1_0, list, fun() ->
            case counters:get(Asked, 1) of
                0 -> [Reader];
                _ -> []
            end
        end),
        ok = meck:expect(rabbit_amqp1_0_reader, shutdown, fun(Pid, Reason) ->
            ok = counters:add(Asked, 1, 1),
            Pid ! {close, amqp10, Reason},
            ok
        end),
        ?assertEqual({1, true}, rqm_util:close_local_client_connections()),
        receive
            {'DOWN', MRef, process, Reader, Why} -> ?assertEqual(killed, Why)
        after 1000 -> ct:fail(reader_not_killed)
        end
    end).

%% An AMQP 0-9-1 connection that fails its shutdown, as one that has just
%% gone does, neither fails preparation nor keeps the others open.
failed_amqp091_close_does_not_stop_others_test(_Config) ->
    [Gone, Open] = [connection(), connection()],
    with_plugins([], fun() ->
        mock_connections(#{amqp091 => [Gone, Open]}, #{}),
        ok = meck:expect(rabbit_reader, shutdown, fun
            (Pid, _) when Pid =:= Gone ->
                exit(Gone, kill),
                exit({noproc, {gen_server, call, [Gone, shutdown]}});
            (Pid, Reason) ->
                close_connection(Pid, amqp091, Reason)
        end),
        ?assertEqual({2, true}, rqm_util:close_local_client_connections()),
        ?assertEqual([{amqp091, ?CLOSE_REASON}], closed_connections())
    end).

all_plugins() ->
    [rabbitmq_amqp1_0, rabbitmq_mqtt, rabbitmq_stomp, rabbitmq_web_stomp, rabbitmq_stream].

%% Runs Fun with stand-in applications of these names running.
with_plugins(Apps, Fun) ->
    [
        begin
            ok = application:load(
                {application, App, [
                    {description, "stand-in"},
                    {vsn, "0"},
                    {modules, []},
                    {registered, []},
                    {applications, [kernel, stdlib]}
                ]}
            ),
            ok = application:start(App)
        end
     || App <- Apps
    ],
    try
        Fun()
    after
        [
            begin
                _ = application:stop(App),
                _ = application:unload(App)
            end
         || App <- Apps
        ]
    end.

%% Every connection still under the given listeners of this node is killed,
%% registered or not, such as a client still authenticating (#331). A
%% listener of another node, and one sharing another address's ranch
%% listener, list nothing, and a listener of another protocol, such as
%% Prometheus', keeps its connections.
listener_connections_killed_test(_Config) ->
    [Mqtt1, Mqtt2, Stomp] = Procs = [connection() || _ <- [1, 2, 3]],
    MqttV4 = #listener{node = node(), protocol = mqtt, ip_address = {0, 0, 0, 0}, port = 1883},
    MqttV6 = MqttV4#listener{ip_address = {0, 0, 0, 0, 0, 0, 0, 0}},
    StompL = #listener{node = node(), protocol = stomp, ip_address = {0, 0, 0, 0}, port = 61613},
    Remote = StompL#listener{node = 'other@nowhere'},
    Prometheus = #listener{
        node = node(), protocol = 'http/prometheus', ip_address = {0, 0, 0, 0}, port = 15692
    },
    Known = [
        rabbit_networking:ranch_ref({0, 0, 0, 0}, 1883),
        rabbit_networking:ranch_ref({0, 0, 0, 0}, 61613)
    ],
    ok = meck:new(rabbit_networking, [passthrough, no_link]),
    ok = meck:expect(rabbit_networking, node_client_listeners, fun(_) ->
        [MqttV4, MqttV6, StompL]
    end),
    ok = meck:new(ranch, [passthrough, no_link]),
    ok = meck:expect(ranch, procs, fun
        ({acceptor, {0, 0, 0, 0}, 1883}, connections) -> [Mqtt1, Mqtt2];
        ({acceptor, {0, 0, 0, 0}, 61613}, connections) -> [Stomp];
        (_, connections) -> error(badarg)
    end),
    ok = meck:new(ranch_server, [no_link]),
    ok = meck:expect(ranch_server, get_listener_sups, fun() -> [{R, self()} || R <- Known] end),
    Refs = [erlang:monitor(process, P) || P <- Procs],
    ?assertEqual(
        3, rqm_util:close_listener_connections([MqttV4, MqttV6, StompL, Remote, Prometheus], [])
    ),
    ?assertEqual(
        [killed, killed, killed],
        [
            receive
                {'DOWN', R, process, _, Reason} -> Reason
            after 5000 -> not_down
            end
         || R <- Refs
        ]
    ),
    ?assertEqual(3, meck:num_calls(ranch, procs, '_')).

%% A listener whose connections cannot be listed is skipped, and the other
%% listeners' connections are still killed.
listener_connections_listing_failure_skipped_test(_Config) ->
    Conn = connection(),
    Bad = #listener{node = node(), protocol = mqtt, ip_address = {0, 0, 0, 0}, port = 1883},
    Good = #listener{node = node(), protocol = stomp, ip_address = {0, 0, 0, 0}, port = 61613},
    ok = meck:new(ranch, [passthrough, no_link]),
    ok = meck:expect(ranch, procs, fun
        ({acceptor, {0, 0, 0, 0}, 1883}, connections) -> exit(timeout);
        ({acceptor, {0, 0, 0, 0}, 61613}, connections) -> [Conn]
    end),
    MRef = erlang:monitor(process, Conn),
    ?assertEqual(1, rqm_util:close_listener_connections([Bad, Good], [])),
    receive
        {'DOWN', MRef, process, Conn, Reason} -> ?assertEqual(killed, Reason)
    after 5000 -> ct:fail(connection_not_killed)
    end.

%% A connection supervisor is killed with its children: its reader traps
%% exits, so it would outlive its supervisor, as a reader blocked in
%% authentication does.
listener_connection_supervisor_tree_killed_test(_Config) ->
    {Sup, Reader} = rqm_test_connection_sup:start(),
    Stomp = #listener{node = node(), protocol = stomp, ip_address = {0, 0, 0, 0}, port = 61613},
    ok = meck:new(ranch, [passthrough, no_link]),
    ok = meck:expect(ranch, procs, fun({acceptor, {0, 0, 0, 0}, 61613}, connections) -> [Sup] end),
    ?assertEqual(1, rqm_util:close_listener_connections([Stomp], [])),
    ?assertEqual([false, false], [is_process_alive(P) || P <- [Sup, Reader]]).

%% A connection the wait asked to close is left to finish closing, so that an
%% MQTT client's Will is still published; the others are killed.
listener_connections_asked_to_close_left_test(_Config) ->
    [Closing, Unseen] = [connection(), connection()],
    {Sup, Reader} = rqm_test_connection_sup:start(),
    Mqtt = #listener{node = node(), protocol = mqtt, ip_address = {0, 0, 0, 0}, port = 1883},
    ok = meck:new(ranch, [passthrough, no_link]),
    ok = meck:expect(ranch, procs, fun({acceptor, {0, 0, 0, 0}, 1883}, connections) ->
        [Closing, Unseen, Sup]
    end),
    %% The supervisor's reader was asked to close, so its tree is left too.
    ?assertEqual(1, rqm_util:close_listener_connections([Mqtt], [Closing, Reader])),
    ?assertEqual(
        [true, false, true, true], [is_process_alive(P) || P <- [Closing, Unseen, Sup, Reader]]
    ),
    _ = [exit(P, kill) || P <- [Closing, Sup, Reader]],
    ok.

%% Preparation closes the connections still on the listeners it suspended,
%% after the connection wait has ended (#331).
preparation_closes_listener_connections_after_wait_test(_Config) ->
    Self = self(),
    ok = meck:new(rqm_listener_guard, [passthrough, no_link]),
    ok = meck:expect(rqm_listener_guard, suspend, fun(_) -> {ok, [listener_1], make_ref()} end),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    [Asked1, Asked2] = [connection(), connection()],
    ok = meck:expect(rqm_util, close_and_list_client_connections, fun() ->
        Self ! wait_ended,
        {[Asked1, Asked2], true}
    end),
    ok = meck:expect(rqm_util, close_listener_connections, fun(Listeners, Asked) ->
        Self ! {listener_connections_closed, Listeners, Asked},
        1
    end),
    {ok, State} = rqm_node_prepare:prepare_node_connections(<<"/">>, {self(), 1}),
    ?assertMatch(#{closed_connections := 2, suspended_listeners := [listener_1]}, State),
    ?assertEqual(
        [wait_ended, {listener_connections_closed, [listener_1], [Asked1, Asked2]}],
        [
            receive
                M -> M
            after 0 -> missing
            end
         || _ <- [1, 2]
        ]
    ).

%% A stand-in connection process. Asked to close, it reports how and exits.
connection() ->
    Self = self(),
    spawn(fun() ->
        receive
            {close, Protocol, Reason} -> Self ! {closed, self(), Protocol, Reason};
            %% As a stream connection is closed.
            {shutdown, Reason} -> Self ! {closed, self(), stream, Reason}
        end
    end).

close_connection(Pid, Protocol, Reason) ->
    Pid ! {close, Protocol, Reason},
    ok.

closed_connections() ->
    receive
        {closed, _Pid, Protocol, Reason} -> [{Protocol, Reason} | closed_connections()]
    after 100 -> []
    end.

alive(Pids) ->
    [P || P <- Pids, is_process_alive(P)].

exited_process() ->
    {Pid, MRef} = spawn_monitor(fun() -> ok end),
    receive
        {'DOWN', MRef, process, Pid, _} -> Pid
    end.

%% A stand-in ranch connection supervisor with one child, which exits with
%% its child, as a connection's supervisor does.
connection_sup(ChildId, Child) ->
    spawn(fun() ->
        MRef = monitor(process, Child),
        connection_sup_loop(ChildId, Child, MRef)
    end).

connection_sup_loop(ChildId, Child, MRef) ->
    receive
        {'$gen_call', From, which_children} ->
            gen:reply(From, [{ChildId, Child, worker, []}]),
            connection_sup_loop(ChildId, Child, MRef);
        {'DOWN', MRef, process, Child, _} ->
            ok
    end.

%% Mocks each protocol's listing and closing. Conns gives each protocol's
%% connections; a listing shows those still alive.
mock_connections(Conns, Opts) ->
    Get = fun(Protocol) -> alive(maps:get(Protocol, Conns, [])) end,
    ok = meck:new(rabbit_networking, [passthrough, no_link]),
    ok = meck:expect(rabbit_networking, local_connections, fun() -> Get(amqp091) end),
    %% MQTT and Web MQTT connections, and stream connections, register as
    %% non-AMQP connections. mqtt_unlisted are MQTT connections the Ra
    %% collector does not list (#330).
    ok = meck:expect(rabbit_networking, local_non_amqp_connections, fun() ->
        Get(mqtt) ++ Get(mqtt_unlisted) ++ Get(stream)
    end),
    ok = meck:new(rabbit_reader, [passthrough, no_link]),
    ok = meck:expect(rabbit_reader, shutdown, fun(Pid, Reason) ->
        close_connection(Pid, amqp091, Reason)
    end),
    ok = meck:new(rabbit_amqp1_0, [non_strict, no_link]),
    ok = meck:expect(rabbit_amqp1_0, list, fun() -> Get(amqp10) end),
    ok = meck:new(rabbit_amqp1_0_reader, [non_strict, no_link]),
    ok = meck:expect(rabbit_amqp1_0_reader, shutdown, fun(Pid, Reason) ->
        close_connection(Pid, amqp10, Reason)
    end),
    ok = meck:new(rabbit_mqtt, [non_strict, no_link]),
    ok = meck:expect(rabbit_mqtt, local_connection_pids, fun() -> Get(mqtt) end),
    ok = meck:new(rabbit_mqtt_reader, [non_strict, no_link]),
    ok = meck:expect(rabbit_mqtt_reader, close_connection, fun(Pid, Reason) ->
        Protocol =
            case lists:member(Pid, maps:get(mqtt_unlisted, Conns, [])) of
                true -> mqtt_unlisted;
                false -> mqtt
            end,
        close_connection(Pid, Protocol, Reason)
    end),
    ok = meck:new(rabbit_stomp_reader, [non_strict, no_link]),
    ok = meck:expect(rabbit_stomp_reader, close_connection, fun(Pid, Reason) ->
        close_connection(Pid, stomp, Reason)
    end),
    ok = meck:new(rabbit_web_stomp_handler, [non_strict, no_link]),
    ok = meck:expect(rabbit_web_stomp_handler, close_connection, fun(Pid, Reason) ->
        close_connection(Pid, web_stomp, Reason)
    end),
    WebStompIp = maps:get(web_stomp_ip, Opts, {0, 0, 0, 0}),
    ok = meck:expect(rabbit_networking, node_client_listeners, fun(Node) when Node =:= node() ->
        [
            #listener{node = node(), protocol = stomp, ip_address = {0, 0, 0, 0}, port = 61613},
            #listener{
                node = node(), protocol = 'https/web-stomp', ip_address = WebStompIp, port = 15673
            }
        ]
    end),
    StompSups =
        [connection_sup(rabbit_stomp_reader, P) || P <- maps:get(stomp, Conns, [])] ++
            maps:get(extra_stomp_sups, Opts, []),
    WebStompChild = maps:get(web_stomp_child, Opts, cowboy_clear),
    WebStompSups = [connection_sup(WebStompChild, P) || P <- maps:get(web_stomp, Conns, [])],
    ok = meck:new(ranch, [passthrough, no_link]),
    ok = meck:expect(ranch, procs, fun
        ({acceptor, {0, 0, 0, 0}, 61613}, connections) -> StompSups;
        ({acceptor, Ip, 15673}, connections) when Ip =:= WebStompIp -> WebStompSups
    end),
    ok = meck:new(pg_local, [passthrough, no_link]),
    ok = meck:expect(pg_local, get_members, fun(rabbit_stream_connections) -> Get(stream) end),
    ok.
%% The management plugin builds a CORS preflight's Access-Control-Allow-Methods
%% from allowed_methods(undefined, undefined) (#256).
cors_preflight_allowed_methods_test(_Config) ->
    ?assertEqual(
        {[<<"GET">>, <<"HEAD">>, <<"OPTIONS">>, <<"POST">>], undefined, undefined},
        rqm_mgmt:allowed_methods(undefined, undefined)
    ).

%% A preflight to any of the plugin's routes from an allowed origin gets
%% the CORS headers from init/2 instead of crashing it (#256).
cors_preflight_answers_every_route_test(_Config) ->
    Origin = <<"https://ui.example">>,
    Previous = application:get_env(rabbitmq_management, cors_allow_origins),
    ok = application:set_env(rabbitmq_management, cors_allow_origins, [binary_to_list(Origin)]),
    try
        [
            begin
                Req = #{
                    method => <<"OPTIONS">>,
                    headers => #{<<"origin">> => Origin}
                },
                {cowboy_rest, Req1, {EndpointType, _}} = rqm_mgmt:init(Req, [EndpointType]),
                ?assertEqual(
                    {EndpointType, Origin, <<"GET, HEAD, OPTIONS, POST">>},
                    {
                        EndpointType,
                        cowboy_req:resp_header(<<"access-control-allow-origin">>, Req1),
                        iolist_to_binary(
                            cowboy_req:resp_header(<<"access-control-allow-methods">>, Req1)
                        )
                    }
                )
            end
         || {_Path, rqm_mgmt, [EndpointType]} <- rqm_mgmt:dispatcher()
        ],
        ok
    after
        case Previous of
            {ok, Value} -> application:set_env(rabbitmq_management, cors_allow_origins, Value);
            undefined -> application:unset_env(rabbitmq_management, cors_allow_origins)
        end
    end.

%% Shovel start verification tests

%% A shovel still connecting reports the bare atom `starting`.
verify_started_accepts_starting_shovel_test(_Config) ->
    mock_shovel_status(starting),
    ?assertEqual(ok, rqm_shovel:verify_started(<<"/">>, <<"s">>)).

verify_started_accepts_running_shovel_test(_Config) ->
    mock_shovel_status({running, []}),
    ?assertEqual(ok, rqm_shovel:verify_started(<<"/">>, <<"s">>)).

%% Stopping or starting a shovel can raise in the shovel plugin while it holds
%% the lock shared by every dynamic shovel (#211). The lock must not outlive
%% the call, or every other shovel in the cluster waits on it.
failed_shovel_stop_releases_shovel_lock_test(_Config) ->
    ok = meck:new(rabbit_runtime_parameters, [no_link]),
    ok = meck:expect(rabbit_runtime_parameters, lookup, 3, [{value, []}]),
    Self = self(),
    ok = meck:expect(rabbit_runtime_parameters, clear, 4, fun(_, _, Name, _) ->
        take_shovel_lock_and_raise(Name, Self)
    end),
    ?assertEqual(ok, rqm_shovel:cleanup(<<"s">>, <<"/">>)),
    assert_shovel_lock_was_taken(),
    ?assert(shovel_lock_free()).

failed_shovel_start_releases_shovel_lock_test(_Config) ->
    Self = self(),
    Starts = mock_shovel_parameters(fun(Name, Start) ->
        case Start of
            1 -> take_shovel_lock_and_raise(Name, Self);
            _ -> ok
        end
    end),
    mock_shovel_status({running, []}),
    ?assertEqual(ok, rqm_shovel:create_and_verify(<<"/">>, <<"s">>, [])),
    ?assertEqual(2, counters:get(Starts, 1)),
    assert_shovel_lock_was_taken(),
    ?assert(shovel_lock_free()).

%% Setting a stored shovel parameter to the same value starts nothing, and a
%% start that raised has already stored it. A retry must still start the
%% shovel (#223).
failed_shovel_start_is_retried_test(_Config) ->
    Starts = mock_shovel_parameters(fun(_Name, Start) ->
        case Start of
            1 -> error({badmatch, {error, not_found}});
            _ -> ok
        end
    end),
    mock_shovel_status({running, []}),
    ?assertEqual(ok, rqm_shovel:create_and_verify(<<"/">>, <<"s">>, [])),
    ?assertEqual(2, counters:get(Starts, 1)),
    %% Cleared once, after the failed start, and stored again by the retry.
    ?assertEqual(1, meck:num_calls(rabbit_runtime_parameters, clear, 4)),
    ?assertMatch([{value, _}], rabbit_runtime_parameters:lookup(<<"/">>, <<"shovel">>, <<"s">>)).

%% Clearing after a failed start stops the shovel, which can raise while
%% holding the lock shared by every dynamic shovel; that lock must not leak.
failed_clear_after_failed_start_releases_shovel_lock_test(_Config) ->
    Self = self(),
    Starts = mock_shovel_parameters(
        fun(_Name, Start) ->
            case Start of
                1 -> error({badmatch, {error, not_found}});
                _ -> ok
            end
        end,
        %% As the real clear does: the parameter is deleted, then stopping the
        %% shovel raises.
        fun(Name) -> take_shovel_lock_and_raise(Name, Self) end
    ),
    mock_shovel_status({running, []}),
    ?assertEqual(ok, rqm_shovel:create_and_verify(<<"/">>, <<"s">>, [])),
    assert_shovel_lock_was_taken(),
    ?assert(shovel_lock_free()),
    ?assertEqual(2, counters:get(Starts, 1)).

%% Mocks the shovel parameters as rabbit_runtime_parameters stores them: set/5
%% stores the value and then starts the shovel through Start(Name, N), where N
%% counts starts, unless the same value is already stored; clear/4 deletes it
%% and then stops the shovel through Stop(Name).
mock_shovel_parameters(Start) ->
    mock_shovel_parameters(Start, fun(_Name) -> ok end).

mock_shovel_parameters(Start, Stop) ->
    Starts = counters:new(1, []),
    Stored = ets:new(shovel_parameters, [public]),
    ok = meck:new(rabbit_runtime_parameters, [no_link]),
    ok = meck:expect(rabbit_runtime_parameters, set, 5, fun(_, _, Name, Def, _) ->
        case ets:lookup(Stored, Name) of
            [{Name, Def}] ->
                ok;
            _ ->
                true = ets:insert(Stored, {Name, Def}),
                ok = counters:add(Starts, 1, 1),
                Start(Name, counters:get(Starts, 1))
        end
    end),
    ok = meck:expect(rabbit_runtime_parameters, clear, 4, fun(_, _, Name, _) ->
        case ets:lookup(Stored, Name) of
            [] ->
                {error_string, "Parameter does not exist"};
            [_] ->
                true = ets:delete(Stored, Name),
                Stop(Name)
        end
    end),
    ok = meck:expect(rabbit_runtime_parameters, lookup, 3, fun(_, _, Name) ->
        case ets:lookup(Stored, Name) of
            [{Name, Def}] -> [{value, Def}];
            [] -> not_found
        end
    end),
    Starts.

%% A migration child killed by its worker's timeout takes its shovel call
%% with it, as when the child made the call itself.
killed_caller_stops_shovel_call_test(_Config) ->
    Self = self(),
    ok = meck:new(rabbit_runtime_parameters, [no_link]),
    ok = meck:expect(rabbit_runtime_parameters, lookup, 3, [{value, []}]),
    ok = meck:expect(rabbit_runtime_parameters, clear, 4, fun(_, _, _, _) ->
        Self ! {clearing, self()},
        timer:sleep(infinity)
    end),
    Caller = spawn(fun() -> rqm_shovel:cleanup(<<"s">>, <<"/">>) end),
    Clearer =
        receive
            {clearing, Pid} -> Pid
        after 5000 -> ct:fail(clear_not_called)
        end,
    ?assertNotEqual(Caller, Clearer),
    MRef = erlang:monitor(process, Clearer),
    exit(Caller, kill),
    receive
        {'DOWN', MRef, process, Clearer, _} -> ok
    after 5000 ->
        exit(Clearer, kill),
        ct:fail(clear_outlived_caller)
    end.

%% The shovel's URIs must name exactly the migration's vhost once the shovel
%% plugin parses them, whatever characters the name holds.
%% A shovel's prefetch is at least 1, since 0 means no limit, and never more
%% than shovel_prefetch_count, however small that is set (#310).
prefetch_within_configured_maximum_test(_Config) ->
    App = rabbitmq_queue_migration,
    Saved = application:get_env(App, shovel_prefetch_count),
    Prefetch = fun(Count) ->
        Def = rqm_shovel:build_definition(<<"q">>, <<"tmp_q">>, Count, <<"/">>),
        proplists:get_value(<<"prefetch-count">>, Def)
    end,
    try
        ok = application:set_env(App, shovel_prefetch_count, 1),
        ?assertEqual([1, 1, 1, 1], [Prefetch(C) || C <- [0, 128, 129, 501]]),
        ok = application:set_env(App, shovel_prefetch_count, 10),
        ?assertEqual([1, 10, 5, 10], [Prefetch(C) || C <- [3, 128, 500, 501]]),
        ok = application:set_env(App, shovel_prefetch_count, 128),
        ?assertEqual([1, 32, 64, 128], [Prefetch(C) || C <- [3, 128, 500, 501]])
    after
        case Saved of
            {ok, V} -> application:set_env(App, shovel_prefetch_count, V);
            undefined -> application:unset_env(App, shovel_prefetch_count)
        end
    end.

shovel_uri_keeps_vhost_name_test(_Config) ->
    VHosts = [
        <<"/">>,
        <<"my vhost">>,
        <<"a+b">>,
        <<"50%">>,
        <<"a/b">>,
        <<"x?y#z">>,
        <<"a;b=c&d">>,
        <<".">>,
        <<"..">>,
        <<"caf", 16#C3, 16#A9>>,
        <<16#E9>>
    ],
    lists:foreach(
        fun(VHost) ->
            Def = rqm_shovel:build_definition(<<"q">>, <<"tmp_q">>, 10, VHost),
            lists:foreach(
                fun(Key) ->
                    Uri = proplists:get_value(Key, Def),
                    %% amqp_client.hrl clashes with rabbit.hrl, so read the
                    %% #amqp_params_direct{} record's virtual_host field by position.
                    {ok, Params} = amqp_uri:parse(Uri),
                    ?assertEqual(
                        {amqp_params_direct, VHost},
                        {element(1, Params), element(4, Params)},
                        {Key, Uri}
                    )
                end,
                [<<"src-uri">>, <<"dest-uri">>]
            )
        end,
        VHosts
    ).

%% As rabbit_shovel_dyn_worker_sup_sup does: lock, then raise before unlocking.
take_shovel_lock_and_raise(Name, Test) ->
    true = global:set_lock({dynamic_shovel, {<<"/">>, Name}}, [node()], 0),
    Test ! shovel_lock_taken,
    error({badmatch, {error, not_found}}).

assert_shovel_lock_was_taken() ->
    receive
        shovel_lock_taken -> ok
    after 0 -> ct:fail(shovel_lock_not_taken)
    end.

%% Whether another requester can take the shovel lock. The lock is freed
%% once global has seen the holder exit, so retry for a moment.
shovel_lock_free() ->
    shovel_lock_free(100).

shovel_lock_free(0) ->
    false;
shovel_lock_free(Tries) ->
    Self = self(),
    Pid = spawn(fun() ->
        Id = {dynamic_shovel, {<<"/">>, <<"other">>}},
        Free = global:set_lock(Id, [node()], 0),
        global:del_lock(Id, [node()]),
        Self ! {lock_free, self(), Free}
    end),
    receive
        {lock_free, Pid, true} ->
            true;
        {lock_free, Pid, false} ->
            timer:sleep(10),
            shovel_lock_free(Tries - 1)
    after 5000 ->
        exit(Pid, kill),
        ct:fail(no_lock_result)
    end.

mock_shovel_status(Info) ->
    ok = meck:new(rabbit_shovel_status, [non_strict, no_link]),
    ok = meck:expect(rabbit_shovel_status, lookup, fun({<<"/">>, <<"s">>}) ->
        [
            {name, {<<"/">>, <<"s">>}},
            {type, dynamic},
            {info, Info},
            {timestamp, {{2026, 1, 1}, {0, 0, 0}}}
        ]
    end).

%% Eligible queue count tests

%% One suitable queue and two that each have two issues.
eligible_count_dedupes_unsuitable_queues_test(_Config) ->
    mock_mirrored_queues([<<"ok">>, <<"bad1">>, <<"bad2">>]),
    Opts = eligible_count_opts(undefined, [<<"bad1">>, <<"bad2">>]),
    ?assertEqual({ok, Opts}, rqm_checks_queue_set:check_eligible_queue_count(Opts)).

eligible_count_ignores_unsuitable_queues_outside_queue_names_test(_Config) ->
    mock_mirrored_queues([<<"ok">>, <<"bad1">>, <<"bad2">>]),
    Opts = eligible_count_opts([<<"ok">>], [<<"bad1">>, <<"bad2">>]),
    ?assertEqual({ok, Opts}, rqm_checks_queue_set:check_eligible_queue_count(Opts)).

eligible_count_no_eligible_queues_test(_Config) ->
    mock_mirrored_queues([<<"bad1">>, <<"bad2">>]),
    Opts = eligible_count_opts(undefined, [<<"bad1">>, <<"bad2">>]),
    ?assertEqual(
        {error, {no_eligible_queues, #{total => 2, unsuitable => 2, skipped => true}}},
        rqm_checks_queue_set:check_eligible_queue_count(Opts)
    ).

mock_mirrored_queues(Names) ->
    mock_classic_queues([scope_queue(Name, #{}) || Name <- Names]).

mock_classic_queues(Queues) ->
    ok = mock_test_policies(),
    ok = meck:new(rqm_db_queue, [no_link]),
    ok = meck:expect(
        rqm_db_queue, get_all_by_vhost_and_type, fun(<<"/">>, rabbit_classic_queue) -> Queues end
    ),
    %% The workers read the durable queues led from their node.
    ok = meck:new(rabbit_db_queue, [non_strict, no_link]),
    ok = meck:expect(
        rabbit_db_queue,
        get_all_by_type_and_node,
        fun(<<"/">>, rabbit_classic_queue, Node) ->
            [Q || Q <- Queues, amqqueue:is_durable(Q), amqqueue:qnode(Q) =:= Node]
        end
    ).

%% A classic queue in vhost "/". Options: `durable` (default true),
%% `mirrored` (default true) applies an ha-mode policy, `exclusive` gives it an owner, `args` sets arguments,
%% `unsynchronized` gives it a mirror that is not synchronized, and `leader`
%% puts its leader on the given node.
scope_queue(Name, Opts) ->
    Owner =
        case maps:get(exclusive, Opts, false) of
            true -> self();
            false -> none
        end,
    Pid =
        case maps:get(leader, Opts, undefined) of
            undefined -> none;
            Node -> remote_pid(Node)
        end,
    Q0 = amqqueue:new(
        rabbit_misc:r(<<"/">>, queue, Name),
        Pid,
        maps:get(durable, Opts, true),
        false,
        Owner,
        maps:get(args, Opts, []),
        <<"/">>,
        #{}
    ),
    Q1 =
        case maps:get(mirrored, Opts, true) of
            true ->
                amqqueue:set_policy(Q0, [
                    {name, <<"ha">>}, {definition, [{<<"ha-mode">>, <<"all">>}]}
                ]);
            false ->
                Q0
        end,
    case maps:get(unsynchronized, Opts, false) of
        true -> amqqueue:set_sync_slave_pids(amqqueue:set_slave_pids(Q1, [self()]), []);
        false -> Q1
    end.

%% A pid on another node, for amqqueue:qnode/1. NEW_PID_EXT with the node
%% name as a SMALL_ATOM_UTF8_EXT.
remote_pid(Node) ->
    NodeBin = atom_to_binary(Node),
    binary_to_term(
        <<131, 88, 119, (byte_size(NodeBin)), NodeBin/binary, 1:32, 0:32, 0:32>>
    ).

%% Eleven leaders on one node and one on another: imbalanced when all twelve
%% are in scope.
mock_imbalanced_leaders() ->
    Queues = [
        scope_queue(integer_to_binary(N), #{leader => Node})
     || {N, Node} <- lists:zip(
            lists:seq(1, 12), lists:duplicate(11, 'a@host') ++ ['b@host']
        )
    ],
    mock_classic_queues(Queues),
    ok = meck:new(rabbit_nodes, [no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> ['a@host', 'b@host'] end).

queue_names(Queues) ->
    [(amqqueue:get_name(Q))#resource.name || Q <- Queues].

%% Two issue records per unsuitable queue, as for a queue with both
%% x-expires and x-message-ttl.
eligible_count_opts(QueueNames, UnsuitableNames) ->
    Unsuitable = [
        #unsuitable_queue{
            resource = rabbit_misc:r(<<"/">>, queue, Name), reason = Reason, details = #{}
        }
     || Name <- UnsuitableNames, Reason <- [queue_expires, message_ttl]
    ],
    #migration_opts{
        vhost = <<"/">>,
        mode = validation_only,
        skip_unsuitable_queues = true,
        unsuitable_queues = Unsuitable,
        queue_names = QueueNames
    }.

suitability_error_counts_queues_test(_Config) ->
    #migration_opts{unsuitable_queues = Unsuitable} =
        eligible_count_opts(undefined, [<<"bad1">>, <<"bad2">>]),
    ?assertEqual(
        <<
            "Found 2 unsuitable queue(s). Run the compatibility check to see each queue's "
            "reasons, or start with skip_unsuitable_queues to skip them."
        >>,
        rqm_checks_format:format_validation_error(
            {error, {unsuitable_queues, #{problematic_queues => Unsuitable}}}
        )
    ).

eligible_count_named_queues_all_unsuitable_test(_Config) ->
    mock_mirrored_queues([<<"ok">>, <<"bad1">>, <<"bad2">>]),
    Opts = eligible_count_opts([<<"bad1">>], [<<"bad1">>, <<"bad2">>]),
    ?assertEqual(
        {error,
            {unsuitable_named_queues, #{
                specified => [<<"bad1">>], unsuitable => 1, not_found => []
            }}},
        rqm_checks_queue_set:check_eligible_queue_count(Opts)
    ).

eligible_count_named_queues_not_found_test(_Config) ->
    mock_mirrored_queues([<<"ok">>, <<"bad1">>]),
    Opts = eligible_count_opts([<<"missing">>], [<<"bad1">>]),
    ?assertEqual(
        {error, {no_matching_queues, #{specified => [<<"missing">>]}}},
        rqm_checks_queue_set:check_eligible_queue_count(Opts)
    ).

eligible_count_named_queues_unsuitable_or_not_found_test(_Config) ->
    mock_mirrored_queues([<<"ok">>, <<"bad1">>]),
    Opts = eligible_count_opts([<<"bad1">>, <<"typo">>], [<<"bad1">>]),
    ?assertEqual(
        {error,
            {unsuitable_named_queues, #{
                specified => [<<"bad1">>, <<"typo">>], unsuitable => 1, not_found => [<<"typo">>]
            }}},
        rqm_checks_queue_set:check_eligible_queue_count(Opts)
    ).

%% A missing name given twice is listed once (#279).
eligible_count_not_found_lists_each_name_once_test(_Config) ->
    mock_mirrored_queues([<<"ok">>, <<"bad1">>]),
    Specified = [<<"typo">>, <<"bad1">>, <<"typo">>],
    Opts = eligible_count_opts(Specified, [<<"bad1">>]),
    ?assertEqual(
        {error,
            {unsuitable_named_queues, #{
                specified => Specified, unsuitable => 1, not_found => [<<"typo">>]
            }}},
        rqm_checks_queue_set:check_eligible_queue_count(Opts)
    ).

%% Migration queue scope tests

migration_queues_excludes_unmigratable_queues_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.ok">>, #{}),
        scope_queue(<<"p.plain">>, #{mirrored => false}),
        scope_queue(<<"m.transient">>, #{durable => false}),
        scope_queue(<<"m.excl">>, #{exclusive => true})
    ]),
    ?assertEqual(
        [<<"m.ok">>], queue_names(rqm_checks_queue_set:migration_queues(<<"/">>, undefined))
    ).

migration_queues_filters_by_queue_names_test(_Config) ->
    mock_mirrored_queues([<<"m.a">>, <<"m.b">>, <<"m.c">>]),
    ?assertEqual(
        [<<"m.a">>, <<"m.c">>],
        queue_names(rqm_checks_queue_set:migration_queues(<<"/">>, [<<"m.c">>, <<"m.a">>]))
    ).

migration_eligibility_reasons_test(_Config) ->
    ?assertEqual(ok, rqm_util:migration_eligibility(scope_queue(<<"m.ok">>, #{}))),
    ?assertEqual(
        {error, not_classic},
        rqm_util:migration_eligibility(
            amqqueue:new(
                rabbit_misc:r(<<"/">>, queue, <<"qq">>),
                none,
                true,
                false,
                none,
                [],
                <<"/">>,
                #{},
                rabbit_quorum_queue
            )
        )
    ),
    ?assertEqual(
        {error, transient},
        rqm_util:migration_eligibility(scope_queue(<<"m.transient">>, #{durable => false}))
    ),
    ?assertEqual(
        {error, exclusive},
        rqm_util:migration_eligibility(scope_queue(<<"m.excl">>, #{exclusive => true}))
    ),
    ?assertEqual(
        {error, no_ha_policy},
        rqm_util:migration_eligibility(scope_queue(<<"p.plain">>, #{mirrored => false}))
    ).

suitability_ignores_non_mirrored_queue_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.ok">>, #{}),
        scope_queue(<<"p.ttl">>, #{
            mirrored => false, args => [{<<"x-message-ttl">>, long, 60000}]
        })
    ]),
    ?assertEqual(ok, rqm_checks_suitability:check_queue_suitability(<<"/">>, #{})).

suitability_ignores_queue_outside_queue_names_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.a">>, #{}),
        scope_queue(<<"m.b">>, #{args => [{<<"x-expires">>, long, 3600000}]})
    ]),
    ?assertEqual(
        ok, rqm_checks_suitability:check_queue_suitability(<<"/">>, #{queue_names => [<<"m.a">>]})
    ).

suitability_ignores_exclusive_queue_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.ok">>, #{}),
        scope_queue(<<"m.excl">>, #{
            exclusive => true, args => [{<<"x-expires">>, long, 3600000}]
        })
    ]),
    ?assertEqual(ok, rqm_checks_suitability:check_queue_suitability(<<"/">>, #{})).

suitability_reports_named_unsuitable_queue_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.a">>, #{}),
        scope_queue(<<"m.b">>, #{args => [{<<"x-expires">>, long, 3600000}]})
    ]),
    {error, {unsuitable_queues, #{problematic_queues := Issues}}} =
        rqm_checks_suitability:check_queue_suitability(<<"/">>, #{queue_names => [<<"m.b">>]}),
    ?assertEqual(
        [{<<"m.b">>, queue_expires}],
        [{R#resource.name, Reason} || #unsuitable_queue{resource = R, reason = Reason} <- Issues]
    ).

%% A queue whose temporary name would be too long for its shovel is unsuitable,
%% rather than failing at shovel creation (#309). The longest name that fits is
%% suitable.
suitability_reports_long_name_test(_Config) ->
    Max = rqm_queue_naming:max_migratable_name_bytes(),
    Fits = <<"m.", (binary:copy(<<"a">>, Max - 2))/binary>>,
    TooLong = <<"m.", (binary:copy(<<"b">>, Max - 1))/binary>>,
    mock_classic_queues([scope_queue(Fits, #{}), scope_queue(TooLong, #{})]),
    {error, {unsuitable_queues, #{problematic_queues := Issues}}} =
        rqm_checks_suitability:check_queue_suitability(<<"/">>, #{}),
    ?assertEqual(
        [{TooLong, name_too_long, #{name_bytes => Max + 1, max_name_bytes => Max}}],
        [
            {R#resource.name, Reason, Details}
         || #unsuitable_queue{resource = R, reason = Reason, details = Details} <- Issues
        ]
    ).

%% The temporary name of the longest migratable name is as long as a shovel's
%% queue name can be, and the shovel's validation accepts it (#309).
longest_migratable_name_fits_shovel_test(_Config) ->
    Max = rqm_queue_naming:max_migratable_name_bytes(),
    Name = binary:copy(<<"a">>, Max),
    TempName = rqm_queue_naming:add_temp_prefix(Name, {erlang:system_time(millisecond), node()}),
    ?assertEqual(255, byte_size(TempName)),
    ?assertEqual(ok, rabbit_parameter_validation:amqp091_queue_name(<<"dest-queue">>, TempName)),
    ?assertMatch(
        {error, _, _},
        rabbit_parameter_validation:amqp091_queue_name(<<"dest-queue">>, <<TempName/binary, "a">>)
    ).

synchronization_ignores_queue_outside_queue_names_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.a">>, #{}),
        scope_queue(<<"u.q">>, #{unsynchronized => true})
    ]),
    ?assertEqual(ok, rqm_checks_suitability:check_queue_synchronization(<<"/">>, [<<"m.a">>])).

synchronization_reports_named_unsynchronized_queue_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.a">>, #{}),
        scope_queue(<<"u.q">>, #{unsynchronized => true})
    ]),
    {error, {unsynchronized_queues, Issues}} =
        rqm_checks_suitability:check_queue_synchronization(<<"/">>, [<<"u.q">>]),
    ?assertEqual(
        [<<"u.q">>], [R#resource.name || #unsuitable_queue{resource = R} <- Issues]
    ).

leader_balance_reports_imbalanced_queues_test(_Config) ->
    mock_imbalanced_leaders(),
    ?assertMatch(
        {error, {imbalanced, #{total_queues := 12}}},
        rqm_checks_queue_set:check_leader_balance(<<"/">>, undefined)
    ).

%% Ten named queues, all with leaders on one node: balanced, because the two
%% queues outside queue_names are left out.
leader_balance_ignores_queues_outside_queue_names_test(_Config) ->
    mock_imbalanced_leaders(),
    Named = [integer_to_binary(N) || N <- lists:seq(1, 10)],
    ?assertEqual({ok, balanced}, rqm_checks_queue_set:check_leader_balance(<<"/">>, Named)).

eligible_count_ignores_exclusive_queues_test(_Config) ->
    mock_classic_queues([scope_queue(<<"m.excl">>, #{exclusive => true})]),
    Opts = #migration_opts{
        vhost = <<"/">>, mode = validation_only, skip_unsuitable_queues = false
    },
    ?assertEqual(
        {error, {no_eligible_queues, #{total => 0, unsuitable => 0, skipped => false}}},
        rqm_checks_queue_set:check_eligible_queue_count(Opts)
    ).

%% The disk estimate counts only the queues the run migrates: not a
%% non-mirrored queue, one outside queue_names, or one the run skips (#148,
%% #165). Each queue reports a different size, and with no free space the
%% refusal gives the estimate.
disk_estimate_counts_only_migrated_queues_test(_Config) ->
    Sizes = [{<<"m.in">>, 1}, {<<"p.plain">>, 10}, {<<"m.unnamed">>, 100}, {<<"m.skipped">>, 1000}],
    Answering = [{Name, spawn(fun() -> answer_queue_size(Bytes) end)} || {Name, Bytes} <- Sizes],
    Queues = [
        amqqueue:set_pid(scope_queue(Name, #{mirrored => Name =/= <<"p.plain">>}), Pid)
     || {Name, Pid} <- Answering
    ],
    mock_classic_queues(Queues),
    ok = mock_disk_space(0, 0),
    Skipped = [
        #unsuitable_queue{
            resource = rabbit_misc:r(<<"/">>, queue, <<"m.skipped">>),
            reason = queue_expires,
            details = #{}
        }
    ],
    try
        {error, {insufficient_disk_space, #{estimated_migration_usage_bytes := Estimate}}} =
            from_other_process(fun() ->
                rqm_checks_resources:check_disk_space(
                    <<"/">>, [<<"m.in">>, <<"p.plain">>, <<"m.skipped">>], Skipped
                )
            end),
        ?assertEqual(round(1 * rqm_config:disk_usage_peak_multiplier()), Estimate)
    after
        [exit(Pid, kill) || {_Name, Pid} <- Answering]
    end.

%% Queue count limit tests: three mirrored queues and a limit of two.

mock_three_queues_over_limit() ->
    mock_mirrored_queues([<<"m.0">>, <<"m.1">>, <<"m.2">>]),
    ok = application:set_env(rabbitmq_queue_migration, max_queues_for_migration, 2).

queue_count_opts(Fields) ->
    Opts = #migration_opts{vhost = <<"/">>, mode = validation_only},
    lists:foldl(
        fun
            ({queue_names, V}, O) ->
                O#migration_opts{queue_names = V};
            ({batch_size, V}, O) ->
                O#migration_opts{batch_size = V};
            ({unsuitable, Names}, O) ->
                O#migration_opts{
                    skip_unsuitable_queues = true,
                    unsuitable_queues = [
                        #unsuitable_queue{
                            resource = rabbit_misc:r(<<"/">>, queue, N),
                            reason = queue_expires,
                            details = #{}
                        }
                     || N <- Names
                    ]
                }
        end,
        Opts,
        Fields
    ).

%% The queue_count result of /check for vhost "/", from the real
%% check_system_migration_readiness/3, so that its wiring of the skipped
%% queues and the options into the check is tested too (#183). The cluster
%% checks are stubbed. Call mock_unknown_disk_space/0 first.
queue_count_result(Opts) ->
    Checks = rqm_checks:check_system_migration_readiness(<<"/">>, Opts, stub_cluster_results()),
    [Result] = [C || #{check_type := queue_count} = C <- Checks],
    Result.

%% The checks that do not depend on the vhost, in the order
%% cluster_check_results/0 lists them, each passed.
stub_cluster_results() ->
    ClusterChecks = [
        migration_not_running,
        shovel_plugin,
        khepri_disabled,
        no_rollback_pending,
        relaxed_checks_setting,
        active_alarms,
        memory_usage,
        snapshot_not_in_progress,
        plugin_ready_on_all_nodes,
        snapshot_permitted,
        cluster_partitions
    ],
    maps:from_list([{C, #{check_type => C, status => passed}} || C <- ClusterChecks]).

%% This node is the only one running, and its free disk space cannot be
%% read, so the disk check fails before it asks any queue for its size.
mock_unknown_disk_space() ->
    mock_disk_space(unknown, unknown).

%% This node is the only one running, with Free bytes free and a free disk
%% limit of Limit bytes.
mock_disk_space(Free, Limit) ->
    ok = meck:new(rabbit_nodes, [no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node()] end),
    ok = meck:new(rabbit_disk_monitor, [non_strict, no_link]),
    ok = meck:expect(rabbit_disk_monitor, get_disk_free, fun() -> Free end),
    ok = meck:expect(rabbit_disk_monitor, get_disk_free_limit, fun() -> Limit end).

queue_count_rejects_run_over_limit_test(_Config) ->
    mock_three_queues_over_limit(),
    ?assertEqual(
        {error, {too_many_queues, #{queue_count => 3, max_queues => 2}}},
        rqm_checks_queue_set:check_eligible_queue_count(queue_count_opts([]))
    ).

queue_count_counts_only_named_queues_test(_Config) ->
    mock_three_queues_over_limit(),
    Opts = queue_count_opts([{queue_names, [<<"m.0">>]}]),
    ?assertEqual({ok, Opts}, rqm_checks_queue_set:check_eligible_queue_count(Opts)).

queue_count_caps_at_batch_size_test(_Config) ->
    mock_three_queues_over_limit(),
    Opts = queue_count_opts([{batch_size, 2}]),
    ?assertEqual({ok, Opts}, rqm_checks_queue_set:check_eligible_queue_count(Opts)).

queue_count_excludes_skipped_queues_test(_Config) ->
    mock_three_queues_over_limit(),
    Opts = queue_count_opts([{unsuitable, [<<"m.2">>]}]),
    ?assertEqual({ok, Opts}, rqm_checks_queue_set:check_eligible_queue_count(Opts)).

%% The limit applies to the run, not to each queue, so skipping cannot get
%% past it.
suitability_does_not_report_too_many_queues_test(_Config) ->
    mock_three_queues_over_limit(),
    ?assertEqual(ok, rqm_checks_suitability:check_queue_suitability(<<"/">>, #{})).

%% /check fails a run over max_queues_for_migration, naming the limit, rather
%% than for having no eligible queue as the 2.0.0 per-queue limit did (#183).
queue_count_result_reports_run_over_limit_test(_Config) ->
    mock_three_queues_over_limit(),
    ok = mock_unknown_disk_space(),
    ?assertEqual(
        #{
            check_type => queue_count,
            status => failed,
            message => rqm_checks_format:format_validation_error(
                {error, {too_many_queues, #{queue_count => 3, max_queues => 2}}}
            )
        },
        queue_count_result(#{skip_unsuitable_queues => true})
    ).

%% /check passes batch_size to the queue count check: a run capped at the
%% limit passes, and one capped above it fails (#183).
queue_count_result_caps_at_batch_size_test(_Config) ->
    mock_three_queues_over_limit(),
    ok = mock_unknown_disk_space(),
    ?assertMatch(
        #{check_type := queue_count, status := passed},
        queue_count_result(#{batch_size => 2})
    ),
    ?assertMatch(
        #{check_type := queue_count, status := failed},
        queue_count_result(#{batch_size => 3})
    ).

%% /check leaves the queues a start would skip out of the count, so passing
%% it no skipped queues would fail this (#183).
queue_count_result_excludes_skipped_queues_test(_Config) ->
    ok = mock_unknown_disk_space(),
    mock_classic_queues([
        scope_queue(<<"m.0">>, #{}),
        scope_queue(<<"m.1">>, #{}),
        scope_queue(<<"m.2">>, #{args => [{<<"x-expires">>, long, 3600000}]})
    ]),
    ok = application:set_env(rabbitmq_queue_migration, max_queues_for_migration, 2),
    ?assertMatch(
        #{check_type := queue_count, status := passed},
        queue_count_result(#{skip_unsuitable_queues => true})
    ),
    ?assertMatch(
        #{check_type := queue_count, status := failed},
        queue_count_result(#{})
    ).

%% `error` keeps the first reason so existing clients still get one value.
skipped_status_json_lists_all_reasons_test(_Config) ->
    Json = rqm_mgmt_json:queue_status_to_json(skipped_status([queue_expires, message_ttl])),
    ?assertEqual(queue_expires, maps:get(error, Json)),
    ?assertEqual([queue_expires, message_ttl], maps:get(skip_reasons, Json)).

%% Records written before skip_reasons hold a single reason atom.
skipped_status_json_with_one_reason_test(_Config) ->
    Json = rqm_mgmt_json:queue_status_to_json(skipped_status(unsuitable_overflow)),
    ?assertEqual(unsuitable_overflow, maps:get(error, Json)),
    ?assertEqual([unsuitable_overflow], maps:get(skip_reasons, Json)).

skipped_status(Error) ->
    #queue_migration_status{
        queue_resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
        total_messages = 0,
        migrated_messages = 0,
        status = skipped,
        error = Error
    }.

%% Queue selection tests: the checks and the workers pick a run's queues
%% with the same functions.

select_migration_queues_reports_ineligible_test(_Config) ->
    Self = self(),
    Queues = [
        scope_queue(<<"m.a">>, #{}),
        scope_queue(<<"m.b">>, #{}),
        scope_queue(<<"p.plain">>, #{mirrored => false}),
        scope_queue(<<"m.transient">>, #{durable => false})
    ],
    Selected = rqm_checks_queue_set:select_migration_queues(
        Queues, [<<"m.b">>, <<"p.plain">>], fun(Q, Reason) ->
            Self ! {ineligible, (amqqueue:get_name(Q))#resource.name, Reason}
        end
    ),
    ?assertEqual([<<"m.b">>], queue_names(Selected)),
    ?assertEqual(
        [{ineligible, <<"p.plain">>, no_ha_policy}, {ineligible, <<"m.transient">>, transient}],
        flush_ineligible()
    ).

exclude_skipped_test(_Config) ->
    Queues = [scope_queue(N, #{}) || N <- [<<"m.a">>, <<"m.b">>, <<"m.c">>]],
    #migration_opts{unsuitable_queues = Unsuitable} = eligible_count_opts(undefined, [<<"m.b">>]),
    ?assertEqual(
        [<<"m.a">>, <<"m.c">>],
        queue_names(rqm_checks_queue_set:exclude_skipped(Queues, Unsuitable))
    ),
    ?assertEqual(Queues, rqm_checks_queue_set:exclude_skipped(Queues, [])).

batch_limit_test(_Config) ->
    ?assertEqual(5, rqm_checks_queue_set:batch_limit(5, undefined)),
    ?assertEqual(all, rqm_checks_queue_set:batch_limit(5, [<<"q">>])),
    ?assertEqual(all, rqm_checks_queue_set:batch_limit(all, undefined)),
    ?assertEqual(all, rqm_checks_queue_set:batch_limit(all, [<<"q">>])).

%% A worker migrates the eligible queues led from its node, less those the
%% checks skipped. It reads the same queue source as the checks, and takes
%% the skipped queues from the options rather than from status records.
node_selects_local_unskipped_queues_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.local">>, #{leader => node()}),
        scope_queue(<<"m.skipped">>, #{leader => node()}),
        scope_queue(<<"p.local">>, #{leader => node(), mirrored => false}),
        scope_queue(<<"m.remote">>, #{leader => 'other@host'})
    ]),
    #migration_opts{unsuitable_queues = Unsuitable} =
        eligible_count_opts(undefined, [<<"m.skipped">>]),
    Opts = node_opts(#migration_opts{vhost = <<"/">>, unsuitable_queues = Unsuitable}),
    ?assertEqual({ok, [<<"m.local">>]}, run_node_selection(all, Opts)).

%% A worker never sees a transient queue, so it does not log one as skipped.
node_reads_only_durable_queues_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.local">>, #{leader => node()}),
        scope_queue(<<"t.local">>, #{leader => node(), durable => false})
    ]),
    Opts = node_opts(#migration_opts{vhost = <<"/">>}),
    ?assertEqual({ok, [<<"m.local">>]}, run_node_selection(all, Opts)),
    ?assertEqual(0, meck:num_calls(rqm_db_queue, get_all_by_vhost_and_type, '_')),
    ?assertEqual(
        1,
        meck:num_calls(
            rabbit_db_queue, get_all_by_type_and_node, [<<"/">>, rabbit_classic_queue, node()]
        )
    ).

node_queue_names_override_batch_size_test(_Config) ->
    mock_classic_queues([
        scope_queue(N, #{leader => node()})
     || N <- [<<"m.a">>, <<"m.b">>, <<"m.c">>]
    ]),
    Opts = node_opts(#migration_opts{vhost = <<"/">>, queue_names = [<<"m.a">>, <<"m.c">>]}),
    ?assertEqual({ok, [<<"m.a">>, <<"m.c">>]}, run_node_selection(1, Opts)).

node_applies_batch_size_test(_Config) ->
    mock_classic_queues([
        scope_queue(N, #{leader => node()})
     || N <- [<<"m.a">>, <<"m.b">>, <<"m.c">>]
    ]),
    Sizes = fun() ->
        ok = meck:expect(rqm_db, classic_queue_info, fun(Q, [message_bytes], _Timeout) ->
            case (amqqueue:get_name(Q))#resource.name of
                <<"m.b">> -> [{message_bytes, 1}];
                _ -> [{message_bytes, 100}]
            end
        end)
    end,
    Opts = node_opts(#migration_opts{vhost = <<"/">>}),
    ?assertEqual({ok, [<<"m.b">>]}, run_node_selection(1, Opts, Sizes)).

%% The migration record counts the skipped queues when it is created, so
%% their status records must exist from then on, even if preparation fails.
skipped_records_written_before_preparation_test(_Config) ->
    ok = meck:new(rqm_db, [no_link]),
    ok = meck:expect(rqm_db, create_migration, fun(_, _, _, _, _, _, safe) -> {ok, created} end),
    ok = meck:expect(rqm_db, create_skipped_queue_statuses, fun(_, _) -> ok end),
    ok = meck:expect(rqm_db, get_migration, fun(_) -> {error, not_found} end),
    ok = meck:expect(rqm_db, update_migration_failed, fun(_, _) -> {ok, failed} end),
    %% Preparation starts by starting a gatherer; make that fail.
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    ok = meck:expect(rqm_gatherer, start_link, fun() -> {error, preparation_test} end),
    Opts0 = eligible_count_opts(undefined, [<<"m.a">>, <<"m.b">>]),
    Opts = node_opts(Opts0#migration_opts{skip_unsuitable_queues = true}),
    ?assertMatch({error, _}, rqm_start:start_with_lock({?MODULE, self()}, [], Opts)),
    ?assertMatch(
        [{_, {rqm_db, create_skipped_queue_statuses, [_, Reasons]}, ok}] when
            map_size(Reasons) =:= 2,
        [C || {_, {_, create_skipped_queue_statuses, _}, _} = C <- meck:history(rqm_db)]
    ),
    ?assertMatch([{_, {rqm_db, create_migration, _}, _} | _], meck:history(rqm_db)).

node_opts(Opts) ->
    Opts#migration_opts{mode = migration, migration_id = {erlang:system_time(), node()}}.

%% Runs one node's queue selection and returns the names of the queues it
%% would migrate. Workers are not started.
run_node_selection(NodeBatchSize, Opts) ->
    run_node_selection(NodeBatchSize, Opts, fun() -> ok end).

%% As run_node_selection/2, with MockDb run once rqm_db is mocked.
run_node_selection(NodeBatchSize, Opts, MockDb) ->
    ok = meck:new(rqm_db, [no_link]),
    ok = MockDb(),
    Self = self(),
    ok = meck:expect(rqm_db, update_migration_with_queues, fun(_, Queues, _) ->
        Self ! {selected, queue_names(Queues)},
        {atomic, {ok, length(Queues)}}
    end),
    ok = meck:new(rqm_pool, [passthrough, no_link]),
    ok = meck:expect(rqm_pool, submit_async, fun(_, _) -> ok end),
    {ok, QueueCountGatherer} = rqm_gatherer:start_link(),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    ok = rqm_gatherer:fork(QueueCountGatherer),
    ok = rqm_worker:start_migration_on_node(
        QueueCountGatherer, Gatherer, NodeBatchSize, Opts, self()
    ),
    receive
        {selected, Names} -> {ok, Names}
    after 0 -> {ok, []}
    end.

flush_ineligible() ->
    receive
        {ineligible, _, _} = M -> [M | flush_ineligible()]
    after 0 -> []
    end.

%% /check per-queue results: the queues a migration would move, with the
%% reasons the suitability and synchronization checks give.

compat_results_use_migration_set_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.ok">>, #{}),
        scope_queue(<<"p.ttl">>, #{
            mirrored => false, args => [{<<"x-message-ttl">>, long, 60000}]
        }),
        scope_queue(<<"m.excl">>, #{exclusive => true}),
        scope_queue(<<"m.transient">>, #{durable => false})
    ]),
    {<<"/">>, Results, Summary} = rqm_compat_checker:check_vhost(<<"/">>, all, #{}),
    ?assertEqual([{<<"m.ok">>, compatible}], compat_statuses(Results)),
    ?assertMatch(#{total_queues := 1, compatible_queues := 1, unsuitable_queues := 0}, Summary).

compat_results_honour_queue_names_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.a">>, #{}),
        scope_queue(<<"m.b">>, #{args => [{<<"x-expires">>, long, 3600000}]})
    ]),
    {<<"/">>, Results, Summary} =
        rqm_compat_checker:check_vhost(<<"/">>, all, #{queue_names => [<<"m.a">>]}),
    ?assertEqual([{<<"m.a">>, compatible}], compat_statuses(Results)),
    ?assertMatch(#{total_queues := 1, unsuitable_queues := 0}, Summary).

compat_issues_come_from_suitability_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.ok">>, #{}),
        scope_queue(<<"m.two">>, #{
            args => [{<<"x-expires">>, long, 3600000}, {<<"x-message-ttl">>, long, 60000}]
        }),
        scope_queue(<<"m.dlx">>, #{args => [{<<"x-overflow">>, longstr, <<"reject-publish-dlx">>}]})
    ]),
    {<<"/">>, Results, _} = rqm_compat_checker:check_vhost(<<"/">>, unsuitable_only, #{}),
    ?assertEqual(
        [{<<"m.dlx">>, [unsuitable_overflow]}, {<<"m.two">>, [message_ttl, queue_expires]}],
        compat_issue_types(Results)
    ).

%% A queue whose name is too long to migrate is listed with that reason (#309).
compat_issues_include_long_name_test(_Config) ->
    TooLong = <<"m.", (binary:copy(<<"a">>, rqm_queue_naming:max_migratable_name_bytes()))/binary>>,
    mock_classic_queues([scope_queue(<<"m.ok">>, #{}), scope_queue(TooLong, #{})]),
    {<<"/">>, Results, _} = rqm_compat_checker:check_vhost(<<"/">>, unsuitable_only, #{}),
    ?assertEqual([{TooLong, [name_too_long]}], compat_issue_types(Results)).

compat_issues_honour_allow_message_ttl_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.ttl">>, #{args => [{<<"x-message-ttl">>, long, 60000}]})
    ]),
    {<<"/">>, Results, _} =
        rqm_compat_checker:check_vhost(<<"/">>, all, #{allow_message_ttl => true}),
    ?assertEqual([{<<"m.ttl">>, compatible}], compat_statuses(Results)).

%% A queue a start would skip as unsynchronized is listed with that reason,
%% and counted as unsuitable (#182).
compat_issues_include_unsynchronized_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.ok">>, #{}),
        scope_queue(<<"m.unsync">>, #{unsynchronized => true}),
        scope_queue(<<"m.both">>, #{
            unsynchronized => true, args => [{<<"x-expires">>, long, 3600000}]
        })
    ]),
    {<<"/">>, Results, Summary} = rqm_compat_checker:check_vhost(<<"/">>, all, #{}),
    ?assertEqual(
        [{<<"m.both">>, [queue_expires, unsynchronized]}, {<<"m.unsync">>, [unsynchronized]}],
        compat_issue_types(Results)
    ),
    ?assertMatch(
        #{total_queues := 3, compatible_queues := 1, unsuitable_queues := 2},
        Summary
    ).

%% A listed queue whose name is not valid UTF-8 is shown as Latin-1, as in
%% migration status, rather than failing the response.
compat_results_convert_latin1_queue_name_test(_Config) ->
    mock_classic_queues([scope_queue(<<"caf", 16#E9>>, #{unsynchronized => true})]),
    {<<"/">>, Results, Summary} = rqm_compat_checker:check_vhost(<<"/">>, all, #{}),
    #{<<"results">> := [#{<<"name">> := Name}]} =
        rabbit_json:decode(
            rabbit_json:encode(
                rqm_mgmt_check:format_queue_checks(#{summary => Summary, results => Results})
            )
        ),
    ?assertEqual(<<"caf\x{E9}"/utf8>>, Name).

%% /check/all reports every vhost, and a vhost name that is not valid UTF-8
%% is shown as Latin-1, in the vhost's entry and in its queues' results,
%% rather than failing the whole response (#215).
check_all_converts_latin1_vhost_name_test(_Config) ->
    VHost = <<"caf", 16#E9>>,
    Readiness = #{
        vhost => VHost,
        overall_ready => false,
        skip_unsuitable_queues => false,
        system_checks => #{all_passed => true, checks => []},
        queue_checks => #{
            summary => #{},
            results => [
                {rabbit_misc:r(VHost, queue, <<"q">>), {unsuitable, [{queue_expires, "expires"}]}}
            ]
        }
    },
    #{<<"vhost">> := Name, <<"queue_checks">> := #{<<"results">> := [#{<<"vhost">> := QName}]}} =
        rabbit_json:decode(rabbit_json:encode(rqm_mgmt_check:format_readiness(Readiness))),
    ?assertEqual(<<"caf\x{E9}"/utf8>>, Name),
    ?assertEqual(<<"caf\x{E9}"/utf8>>, QName).

%% Status shows a stored migration whose vhost is not valid UTF-8, which
%% 1.0.0-1.0.4 could record, as Latin-1, rather than failing (#215).
status_converts_latin1_vhost_name_test(_Config) ->
    VHost = <<"caf", 16#E9>>,
    M = #queue_migration{
        id = {erlang:system_time(millisecond), node()},
        vhost = VHost,
        started_at = os:timestamp(),
        status = completed,
        total_queues = 1,
        completed_queues = 1,
        skipped_queues = 0,
        snapshots = []
    },
    Q = #queue_migration_status{
        key = {rabbit_misc:r(VHost, queue, <<"q">>), M#queue_migration.id},
        queue_resource = rabbit_misc:r(VHost, queue, <<"q">>),
        migration_id = M#queue_migration.id,
        status = completed,
        total_messages = 1,
        migrated_messages = 1
    },
    #{<<"vhost">> := Name, <<"display_id">> := DisplayId} =
        rabbit_json:decode(rabbit_json:encode(rqm_mgmt_json:migration_to_json(M))),
    ?assertEqual(<<"caf\x{E9}"/utf8>>, Name),
    ?assertMatch(<<"caf\x{E9} ("/utf8, _/binary>>, DisplayId),
    #{<<"resource">> := #{<<"vhost">> := QVHost}} =
        rabbit_json:decode(rabbit_json:encode(rqm_mgmt_json:queue_status_to_json(Q))),
    ?assertEqual(<<"caf\x{E9}"/utf8>>, QVHost).

%% The display id keeps a UTF-8 vhost, and a node name outside Latin-1, as
%% UTF-8, and takes a vhost that is not valid UTF-8 as Latin-1 (#334).
display_id_keeps_unicode_test(_Config) ->
    Node = list_to_atom([$r, $a, $b, $b, $i, $t, $@, 16#4F60, 16#597D]),
    ?assertEqual(
        <<"\x{6CE8}\x{6587} (1970-01-01 00:00:00) on rabbit@\x{4F60}\x{597D}"/utf8>>,
        rqm_util:format_display_id({0, Node}, <<"\x{6CE8}\x{6587}"/utf8>>)
    ),
    ?assertEqual(
        <<"caf\x{E9} (1970-01-01 00:00:00) on rabbit@host"/utf8>>,
        rqm_util:format_display_id({0, 'rabbit@host'}, <<"caf", 16#E9>>)
    ).

%% A start refused for unsynchronized queues gets its 400 even when a queue
%% name is not valid UTF-8, with the name shown as Latin-1 (#215).
start_unsynchronized_converts_latin1_queue_name_test(_Config) ->
    ok = meck:new(rqm_start, [passthrough, no_link]),
    ok = meck:expect(rqm_start, validate_and_start, fun(_) ->
        {error, {unsynchronized_queues, [<<"caf", 16#E9>>, <<"plain">>]}}
    end),
    ok = meck:new(cowboy_req, [passthrough, no_link]),
    ok = meck:expect(cowboy_req, reply, fun(Code, _Headers, Req) -> Req#{test_code => Code} end),
    {stop, Req, {start, context}} =
        rqm_mgmt:start_validated_migration(#{}, #{}, {start, context}),
    ?assertEqual(400, maps:get(test_code, Req)),
    #{<<"unsynchronized_queues">> := Names} =
        rabbit_json:decode(iolist_to_binary(maps:get(resp_body, Req))),
    ?assertEqual([<<"caf\x{E9}"/utf8>>, <<"plain">>], Names).

%% The start endpoint's 400 for an error format_validation_error/1 covers
%% gives that text as its reason, not the raw term, including the errors
%% #162 gave text to (#183).
start_formatted_errors_give_readable_reason_test(_Config) ->
    Errors = [
        relaxed_checks_disabled,
        alarms_active,
        {memory_usage_too_high, #{
            max_allowed_percent => 40, problematic_nodes => [{'a@host', {ok, 55, 1, 2}}]
        }},
        {snapshot_in_progress, #{
            snapshot_id => "snap-1", volume_id => "vol-1", state => "pending", node => 'a@host'
        }},
        {plugin_not_ready_on_nodes, [{'a@host', starting}]},
        {queue_leaders_imbalanced, imbalance_details()},
        {insufficient_disk_space, #{required_free_mb => 5000, available_for_migration_mb => 2000}},
        {unsynchronized_queues, [<<"q1">>]}
    ],
    ok = meck:new(rqm_start, [passthrough, no_link]),
    ok = meck:new(cowboy_req, [passthrough, no_link]),
    ok = meck:expect(cowboy_req, reply, fun(Code, _Headers, Req) -> Req#{test_code => Code} end),
    lists:foreach(
        fun(Error) ->
            ok = meck:expect(rqm_start, validate_and_start, fun(_) -> {error, Error} end),
            {stop, Req, {start, context}} =
                rqm_mgmt:start_validated_migration(#{}, #{}, {start, context}),
            ?assertEqual(400, maps:get(test_code, Req), Error),
            #{<<"reason">> := Reason} =
                rabbit_json:decode(iolist_to_binary(maps:get(resp_body, Req))),
            ?assertEqual(rqm_checks_format:format_validation_error({error, Error}), Reason, Error),
            %% Its own text, not the catch-all that prints the raw term.
            ?assertEqual(nomatch, binary:match(Reason, <<"Migration validation failed:">>), Error)
        end,
        Errors
    ).

%% A start refused for imbalanced leaders or too little disk space keeps the
%% check's details, and the start's 400, /check and the log give the same text
%% (#176).
chain_failures_keep_details_and_text_test(_Config) ->
    Details = imbalance_details(),
    Disk = #{required_free_mb => 5000, available_for_migration_mb => 2000},
    Cases = [
        {rqm_checks_queue_set, check_leader_balance, 2, {error, {imbalanced, Details}},
            {error, {queue_leaders_imbalanced, Details}}},
        {rqm_checks_resources, check_disk_space, 5, {error, {insufficient_disk_space, Disk}},
            {error, {insufficient_disk_space, Disk}}}
    ],
    mock_validation_chain(),
    lists:foreach(
        fun({Module, Check, Arity, CheckResult, Expected}) ->
            ok = meck:expect(rqm_checks_queue_set, check_leader_balance, 2, {ok, balanced}),
            ok = meck:expect(rqm_checks_resources, check_disk_space, 5, {ok, sufficient}),
            ok = meck:expect(Module, Check, Arity, CheckResult),
            Logs = capture_log_messages(fun() ->
                ?assertEqual(Expected, rqm:validate_migration(#{vhost => <<"/">>}))
            end),
            Text = rqm_checks_format:format_validation_error(Expected),
            ?assert(
                lists:member(
                    unicode:characters_to_binary(["rqm: stopping migration: ", Text]),
                    [unicode:characters_to_binary(L) || L <- Logs]
                ),
                {Check, Logs}
            )
        end,
        Cases
    ),
    ?assertMatch(
        <<
            "Queue leaders are not balanced across 2 cluster nodes (min: 1 queues, "
            "max: 11 queues per node, ratio: 11.00, threshold: 1.60).",
            _/binary
        >>,
        rqm_checks_format:format_validation_error({error, {queue_leaders_imbalanced, Details}})
    ),
    ?assertEqual(
        <<
            "Insufficient disk space for migration. Required: 5000MB, Available: 2000MB. "
            "Free up disk space before migration."
        >>,
        rqm_checks_format:format_validation_error({error, {insufficient_disk_space, Disk}})
    ).

%% The check_leader_balance/2 details for eleven leaders on one node and one
%% on another.
imbalance_details() ->
    #{
        total_queues => 12,
        node_count => 2,
        min_queues_per_node => 1,
        max_queues_per_node => 11,
        imbalance_ratio => 11.0,
        max_allowed_ratio => 1.6
    }.

%% /check/all checks every vhost only when no vhost is named all; otherwise
%% it checks that vhost, so its results match what a start on it would do
%% (#216).
check_all_route_checks_vhost_named_all_test(_Config) ->
    ok = meck:new(rabbit_vhost, [no_link]),
    ok = meck:expect(rabbit_vhost, exists, fun(<<"all">>) -> false end),
    ?assertEqual(all_vhosts, rqm_mgmt_check:compatibility_check_scope(<<"all">>)),
    ok = meck:expect(rabbit_vhost, exists, fun(<<"all">>) -> true end),
    ?assertEqual(<<"all">>, rqm_mgmt_check:compatibility_check_scope(<<"all">>)),
    ?assertEqual(<<"/">>, rqm_mgmt_check:compatibility_check_scope(<<"/">>)).

%% /check builds its per-queue results from the same synchronization and
%% suitability results as its system checks, rather than reading each
%% queue's state again, so the two cannot disagree (#216). Here the queue is
%% synchronized when the per-queue results are built, but was not when the
%% queue checks ran, and the per-queue results follow the queue checks.
check_reads_queue_checks_once_test(_Config) ->
    Q = scope_queue(<<"m.a">>, #{}),
    mock_classic_queues([Q]),
    Unsynchronized = #unsuitable_queue{
        resource = amqqueue:get_name(Q), reason = unsynchronized, details = #{}
    },
    ok = meck:new(rqm_checks, [passthrough, no_link]),
    ok = meck:new(rqm_checks_suitability, [passthrough, no_link]),
    ok = meck:expect(rqm_checks, queue_check_results, fun(<<"/">>, _, _) ->
        {{error, {unsynchronized_queues, [Unsynchronized]}}, ok, []}
    end),
    ok = meck:expect(rqm_checks, check_system_migration_readiness, fun(<<"/">>, _, _, _, _) ->
        []
    end),
    #{queue_checks := #{results := Results}} =
        rqm_compat_checker:check_migration_readiness(<<"/">>, #{}, #{}),
    ?assertEqual([{<<"m.a">>, [unsynchronized]}], compat_issue_types(Results)),
    ?assertEqual(1, meck:num_calls(rqm_checks, queue_check_results, '_')),
    ?assertEqual(0, meck:num_calls(rqm_checks_suitability, unsynchronized_queues, '_')).

%% /check reads the vhost's queues once, and its per-queue rows, its queue
%% checks and its system checks all use that read (#278). Here queue m.a is
%% suitable in the first read, and any later read finds it unsuitable and
%% finds m.b declared too. The real checks run (#333): over a limit of one
%% queue, a later read would fail the queue count check, and the suitability
%% check. The disk check fails before it asks any queue for its size.
check_reads_queue_set_once_test(_Config) ->
    mock_queue_set_change(),
    ok = mock_unknown_disk_space(),
    ok = application:set_env(rabbitmq_queue_migration, max_queues_for_migration, 1),
    #{
        system_checks := #{checks := Checks},
        queue_checks := #{summary := Summary, results := Results}
    } = rqm_compat_checker:check_migration_readiness(<<"/">>, #{}, stub_cluster_results()),
    ?assertMatch(#{total_queues := 1, unsuitable_queues := 0}, Summary),
    ?assertEqual([], Results),
    Statuses = maps:from_list([{T, St} || #{check_type := T, status := St} <- Checks]),
    ?assertMatch(
        #{queue_count := passed, queue_suitability := passed, queue_synchronization := passed},
        Statuses
    ),
    assert_queue_set_changes().

%% The per-vhost compatibility check reads the vhost's queues once, for its
%% rows and the suitability reasons in them (#278).
check_vhost_reads_queue_set_once_test(_Config) ->
    mock_queue_set_change(),
    {<<"/">>, Results, Summary} = rqm_compat_checker:check_vhost(<<"/">>, all, #{}),
    ?assertEqual([], compat_issue_types(Results)),
    ?assertMatch(#{total_queues := 1, unsuitable_queues := 0}, Summary),
    assert_queue_set_changes().

%% The system checks of /check use the queues they are given, not a read of
%% their own (#278, #363). The read finds one large queue, m.read; the checks
%% are given m.a and m.b, of different sizes. Over a limit of one queue, the
%% queue count check fails for two queues, and the disk check's estimate is
%% m.a's and m.b's.
system_checks_use_given_queues_test(_Config) ->
    with_sized_queues(fun([_Read, A, B]) ->
        Checks = from_other_process(fun() ->
            rqm_checks:check_system_migration_readiness(
                <<"/">>, #{}, stub_cluster_results(), {ok, ok, []}, [A, B]
            )
        end),
        ?assertMatch(
            #{status := failed, message := <<"This migration would move 2 queues", _/binary>>},
            check_of_type(queue_count, Checks)
        ),
        ?assertMatch(
            #{status := failed, required_free_mb := 1100}, check_of_type(disk_space, Checks)
        )
    end).

%% With skip mode, the system checks leave out the queues the queue checks
%% skip: here m.b, so that the queue count check passes for m.a alone, and
%% the disk check's estimate is m.a's (#363).
system_checks_leave_out_given_skipped_queues_test(_Config) ->
    with_sized_queues(fun([_Read, A, B]) ->
        Skipped = #unsuitable_queue{
            resource = amqqueue:get_name(B), reason = queue_expires, details = #{}
        },
        Suitability = {error, {unsuitable_queues, #{problematic_queues => [Skipped]}}},
        Checks = from_other_process(fun() ->
            rqm_checks:check_system_migration_readiness(
                <<"/">>,
                #{skip_unsuitable_queues => true},
                stub_cluster_results(),
                {ok, Suitability, []},
                [A, B]
            )
        end),
        ?assertMatch(#{status := passed}, check_of_type(queue_count, Checks)),
        ?assertMatch(
            #{status := failed, required_free_mb := 700}, check_of_type(disk_space, Checks)
        )
    end).

%% Runs Fun with three mirrored queues on this node, m.read of 1000 MiB, m.a
%% of 100 MiB and m.b of 200 MiB, of which a read of the vhost's queues finds
%% only m.read; with no free disk space and a limit of one queue per
%% migration. The default buffer of 500 MiB and multiplier of 2.0 apply, and
%% the read must not happen.
with_sized_queues(Fun) ->
    MiB = 1024 * 1024,
    Sizes = [{<<"m.read">>, 1000 * MiB}, {<<"m.a">>, 100 * MiB}, {<<"m.b">>, 200 * MiB}],
    Answering = [{Name, spawn(fun() -> answer_queue_size(Bytes) end)} || {Name, Bytes} <- Sizes],
    Queues = [amqqueue:set_pid(scope_queue(Name, #{}), Pid) || {Name, Pid} <- Answering],
    [Read | _] = Queues,
    mock_classic_queues([Read]),
    ok = mock_disk_space(0, 0),
    ok = application:set_env(rabbitmq_queue_migration, max_queues_for_migration, 1),
    try
        Fun(Queues)
    after
        [exit(Pid, kill) || {_Name, Pid} <- Answering]
    end,
    ?assertEqual(0, meck:num_calls(rqm_db_queue, get_all_by_vhost_and_type, '_')).

check_of_type(Type, Checks) ->
    [Check] = [C || #{check_type := T} = C <- Checks, T =:= Type],
    Check.

%% /check lists its checks in the order a start runs them, as its doc comment
%% and docs/HTTP_API.md say (#183). The start's order is the order
%% rqm_validation:pre_migration_validation/2 calls each check, after the migration lock
%% that migration_not_running reports; the checks it runs again at the end
%% count where they first run. Moving snapshot_permitted before
%% cluster_partitions in /check would fail this.
check_lists_checks_in_start_order_test(_Config) ->
    %% The list in docs/HTTP_API.md.
    Documented = [
        migration_not_running,
        shovel_plugin,
        khepri_disabled,
        no_rollback_pending,
        relaxed_checks_setting,
        leader_balance,
        queue_synchronization,
        queue_suitability,
        disk_space,
        active_alarms,
        memory_usage,
        plugin_ready_on_all_nodes,
        cluster_partitions,
        queue_count,
        snapshot_not_in_progress,
        snapshot_permitted
    ],
    mock_classic_queues([]),
    ok = mock_unknown_disk_space(),
    Checks = rqm_checks:check_system_migration_readiness(<<"/">>, #{}, stub_cluster_results()),
    ?assertEqual(Documented, [T || #{check_type := T} <- Checks]),
    CheckTypes = #{
        check_shovel_plugin => shovel_plugin,
        check_khepri_disabled => khepri_disabled,
        check_no_rollback_pending => no_rollback_pending,
        check_relaxed_checks_setting => relaxed_checks_setting,
        check_leader_balance => leader_balance,
        check_queue_synchronization => queue_synchronization,
        queue_suitability => queue_suitability,
        check_disk_space => disk_space,
        check_active_alarms => active_alarms,
        check_memory_usage => memory_usage,
        check_plugin_ready_on_all_nodes => plugin_ready_on_all_nodes,
        check_cluster_partitions => cluster_partitions,
        check_eligible_queue_count => queue_count,
        check_snapshot_not_in_progress => snapshot_not_in_progress,
        check_snapshot_permitted_on_all_nodes => snapshot_permitted
    },
    mock_validation_chain(),
    %% The checks are in several modules, and meck keeps a history per module,
    %% so each check reports its call to this process, in the order of the
    %% calls. The results are mock_validation_chain/0's.
    Self = self(),
    Report = fun(F, Result) ->
        Self ! {validation_check, F},
        Result
    end,
    ok = meck:expect(rqm_checks_cluster, check_shovel_plugin, fun() ->
        Report(check_shovel_plugin, ok)
    end),
    ok = meck:expect(rqm_checks_cluster, check_khepri_disabled, fun() ->
        Report(check_khepri_disabled, ok)
    end),
    ok = meck:expect(rqm_checks_unresolved, check_no_rollback_pending, fun(_) ->
        Report(check_no_rollback_pending, ok)
    end),
    ok = meck:expect(rqm_checks_cluster, check_relaxed_checks_setting, fun() ->
        Report(check_relaxed_checks_setting, {ok, enabled})
    end),
    ok = meck:expect(rqm_checks_queue_set, check_leader_balance, fun(_, _) ->
        Report(check_leader_balance, {ok, balanced})
    end),
    ok = meck:expect(rqm_checks_suitability, check_queue_synchronization, fun(_, _) ->
        Report(check_queue_synchronization, ok)
    end),
    ok = meck:expect(rqm_checks_suitability, queue_suitability, fun(_, _, _) ->
        Report(queue_suitability, {ok, []})
    end),
    ok = meck:expect(rqm_checks_resources, check_disk_space, fun(_, _, _, _, _) ->
        Report(check_disk_space, {ok, sufficient})
    end),
    ok = meck:expect(rqm_checks_resources, check_active_alarms, fun() ->
        Report(check_active_alarms, ok)
    end),
    ok = meck:expect(rqm_checks_resources, check_memory_usage, fun() ->
        Report(check_memory_usage, {ok, sufficient})
    end),
    ok = meck:expect(rqm_checks_plugin, check_plugin_ready_on_all_nodes, fun() ->
        Report(check_plugin_ready_on_all_nodes, ok)
    end),
    ok = meck:expect(rqm_checks_cluster, check_cluster_partitions, fun() ->
        Report(check_cluster_partitions, {ok, [node()]})
    end),
    ok = meck:expect(rqm_checks_queue_set, check_eligible_queue_count, fun(Opts) ->
        Report(check_eligible_queue_count, {ok, Opts})
    end),
    ok = meck:expect(rqm_checks_cluster, check_snapshot_not_in_progress, fun() ->
        Report(check_snapshot_not_in_progress, ok)
    end),
    ok = meck:expect(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, fun() ->
        Report(check_snapshot_permitted_on_all_nodes, ok)
    end),
    ?assertEqual(ok, rqm:validate_migration(#{vhost => <<"/">>})),
    Called = [maps:get(F, CheckTypes) || F <- reported_validation_checks()],
    ?assertEqual(Documented, [migration_not_running | lists:uniq(Called)]).

%% The checks reported to this process, in the order they were called.
reported_validation_checks() ->
    receive
        {validation_check, F} -> [F | reported_validation_checks()]
    after 0 -> []
    end.

%% The first read of the vhost's queues finds m.a suitable; every later read
%% finds it with x-expires, and m.b declared.
mock_queue_set_change() ->
    ok = mock_test_policies(),
    Before = [scope_queue(<<"m.a">>, #{})],
    After = [
        scope_queue(<<"m.a">>, #{args => [{<<"x-expires">>, long, 3600000}]}),
        scope_queue(<<"m.b">>, #{})
    ],
    ok = meck:new(rqm_db_queue, [no_link]),
    ok = meck:expect(rqm_db_queue, get_all_by_vhost_and_type, 2, meck:seq([Before, After])).

%% The check read the queues once, and a later read would have seen the
%% change, so the test exercised one.
assert_queue_set_changes() ->
    ?assertEqual(1, meck:num_calls(rqm_db_queue, get_all_by_vhost_and_type, '_')),
    ?assertEqual(
        [<<"m.a">>, <<"m.b">>],
        queue_names(rqm_checks_queue_set:migration_queues(<<"/">>, undefined))
    ),
    ?assertMatch(
        {error, {unsuitable_queues, _}},
        rqm_checks_suitability:check_queue_suitability(<<"/">>, #{})
    ).

%% /check reports a running migration, or a start being checked, which a
%% start would be refused for (#216).
check_reports_migration_in_progress_test(_Config) ->
    ?assertMatch(
        #{check_type := migration_not_running, status := passed},
        rqm_checks:check_migration_not_running_result()
    ),
    Self = self(),
    Holder = spawn(fun() ->
        Id = {rqm, make_ref()},
        true = global:set_lock(Id, [node()], 0),
        Self ! locked,
        receive
            release -> ok
        end,
        global:del_lock(Id, [node()]),
        Self ! released
    end),
    receive
        locked -> ok
    after 5000 -> ct:fail(lock_not_taken)
    end,
    try
        ?assertMatch(
            #{check_type := migration_not_running, status := failed},
            rqm_checks:check_migration_not_running_result()
        )
    after
        Holder ! release
    end,
    receive
        released -> ok
    after 5000 -> ct:fail({lock_not_released, Holder})
    end,
    %% A moment's hold, such as a status read's, is waited out, as a start
    %% would wait it out.
    Brief = spawn(fun() ->
        true = global:set_lock({rqm, make_ref()}, [node()], 10),
        Self ! locked,
        timer:sleep(20)
    end),
    receive
        locked -> ok
    after 5000 -> ct:fail({lock_not_taken, Brief})
    end,
    ?assertMatch(
        #{check_type := migration_not_running, status := passed},
        rqm_checks:check_migration_not_running_result()
    ).

%% A status read and /check's lock probe that overlap see no migration in
%% each other, so neither a check hides the UI's start controls nor a status
%% poll fails a check. A start's hold still counts for both.
check_and_status_read_overlap_test(_Config) ->
    Self = self(),
    %% Holds the lock as either probe does, mid-probe.
    Probe = spawn(fun() ->
        true = global:set_lock({rqm, status}, [node()], 0),
        Self ! locked,
        timer:sleep(infinity)
    end),
    receive
        locked -> ok
    after 5000 -> ct:fail(lock_not_taken)
    end,
    try
        ?assertEqual({ok, not_running}, from_other_process(fun rqm_lock:status/0)),
        ?assertEqual(false, from_other_process(fun rqm_lock:migration_running/0))
    after
        exit(Probe, kill)
    end,
    %% As a running migration holds it; retried while the probe's hold goes.
    Start = spawn(fun() ->
        true = global:set_lock({rqm, self()}, [node()], 10),
        Self ! locked,
        timer:sleep(infinity)
    end),
    receive
        locked -> ok
    after 5000 -> ct:fail(lock_not_taken)
    end,
    try
        ?assertEqual({ok, in_progress}, from_other_process(fun rqm_lock:status/0)),
        ?assertEqual(true, from_other_process(fun rqm_lock:migration_running/0))
    after
        exit(Start, kill)
    end.

%% A status read, and so /check's orphan check, waits out a moment's hold of
%% the migration lock, as the migration_not_running check does, so that they
%% agree on whether a migration is running (#366).
status_waits_out_a_moments_hold_test(_Config) ->
    cluster_healthy(true),
    Probes = [
        fun rqm_lock:status/0,
        fun rqm_lock:migration_running/0,
        fun() -> rqm_checks_unresolved:orphans_detectable(false) end
    ],
    ?assertEqual(
        [{ok, not_running}, false, true],
        [probe_through_moments_hold(Probe) || Probe <- Probes]
    ).

%% Runs Probe in another process while the migration lock is held, and
%% releases the lock once the probe is backing off after a refused attempt.
probe_through_moments_hold(Probe) ->
    Holder = hold_migration_lock(),
    try
        {Pid, MRef} = spawn_monitor(fun() -> exit({result, Probe()}) end),
        ok = wait_until_backing_off(Pid, 100),
        exit(Holder, kill),
        receive
            {'DOWN', MRef, process, Pid, {result, Result}} -> Result;
            {'DOWN', MRef, process, Pid, Reason} -> ct:fail({crashed, Reason})
        after 10000 ->
            exit(Pid, kill),
            ct:fail(no_result)
        end
    after
        exit(Holder, kill)
    end.

%% A name listed twice is reported once if no queue matches it, and not at
%% all if one does (#216).
unmatched_queue_names_counts_each_name_once_test(_Config) ->
    ?assertEqual(
        [], rqm_checks_queue_set:unmatched_queue_names([<<"orders">>], [<<"orders">>, <<"orders">>])
    ),
    ?assertEqual(
        [<<"missing">>],
        rqm_checks_queue_set:unmatched_queue_names([<<"orders">>], [
            <<"missing">>, <<"orders">>, <<"missing">>
        ])
    ).

compat_statuses(Results) ->
    lists:sort([{R#resource.name, Status} || {R, {Status, _}} <- Results]).

compat_issue_types(Results) ->
    lists:sort([
        {R#resource.name, lists:sort([Type || {Type, _Message} <- Issues])}
     || {R, {unsuitable, Issues}} <- Results
    ]).

%% #148 case 6: with skip, a non-mirrored queue used to make /check report
%% ready when start would fail because every mirrored queue is skipped.
check_queue_count_fails_when_all_mirrored_skipped_test(_Config) ->
    ok = mock_unknown_disk_space(),
    mock_classic_queues([
        scope_queue(<<"p.plain">>, #{mirrored => false}),
        scope_queue(<<"m.bad">>, #{args => [{<<"x-expires">>, long, 3600000}]})
    ]),
    ?assertEqual(
        #{
            check_type => queue_count,
            status => failed,
            message => <<"All mirrored classic queues in this vhost are unsuitable for migration.">>
        },
        queue_count_result(#{skip_unsuitable_queues => true})
    ).

check_queue_count_fails_when_named_queues_skipped_test(_Config) ->
    ok = mock_unknown_disk_space(),
    mock_classic_queues([
        scope_queue(<<"m.a">>, #{}),
        scope_queue(<<"m.b">>, #{args => [{<<"x-expires">>, long, 3600000}]})
    ]),
    ?assertEqual(
        #{
            check_type => queue_count,
            status => failed,
            message => <<"Every queue in queue_names is unsuitable for migration.">>
        },
        queue_count_result(#{skip_unsuitable_queues => true, queue_names => [<<"m.b">>]})
    ).

plugin_not_ready_error_is_readable_test(_Config) ->
    ?assertEqual(
        <<
            "The queue migration plugin cannot confirm it is ready on 2 node(s): a@host, b@host. "
            "On each affected node, run 'rabbitmq-plugins disable rabbitmq_queue_migration' "
            "followed by 'rabbitmq-plugins enable rabbitmq_queue_migration'."
        >>,
        rqm_checks_format:format_validation_error(
            {error,
                {plugin_not_ready_on_nodes, [
                    {'a@host', starting}, {'b@host', {rpc_error, timeout}}
                ]}}
        )
    ).

%% The shovel plugin check refuses a start while a node's dynamic shovel
%% supervisor is stopped, which a 3.13 mirrored_supervisor crash can leave
%% for good, or while a node does not answer (#136). A node where the shovel
%% plugin is not running is not reported.
shovel_supervisor_not_running_test(_Config) ->
    ok = meck:new(rabbit_plugins, [no_link]),
    ok = meck:expect(rabbit_plugins, active, fun() -> [rabbitmq_shovel] end),
    ok = meck:new(rabbit_nodes, [no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node(), 'nohost@nohost'] end),
    NoAnswer = {'nohost@nohost', {rpc_error, noconnection}},
    try
        ?assertEqual(not_enabled, rqm_checks_cluster:shovel_supervisor_status()),
        ?assertEqual(
            {error, {shovel_supervisor_not_running, [NoAnswer]}},
            rqm_checks_cluster:check_shovel_plugin()
        ),
        with_registered(rabbit_shovel_sup, fun idle_process/0, fun() ->
            ?assertEqual(stopped, rqm_checks_cluster:shovel_supervisor_status()),
            ?assertEqual(
                {error, {shovel_supervisor_not_running, [{node(), stopped}, NoAnswer]}},
                rqm_checks_cluster:check_shovel_plugin()
            ),
            %% A supervisor that has lost its mirroring process, or does
            %% not answer, is stopped too.
            with_registered(
                rabbit_shovel_dyn_worker_sup_sup,
                fun() -> fake_supervisor([delegate]) end,
                fun() -> ?assertEqual(stopped, rqm_checks_cluster:shovel_supervisor_status()) end
            ),
            with_registered(rabbit_shovel_dyn_worker_sup_sup, fun idle_process/0, fun() ->
                ?assertEqual(stopped, rqm_checks_cluster:shovel_supervisor_status())
            end),
            with_registered(
                rabbit_shovel_dyn_worker_sup_sup,
                fun() -> fake_supervisor([delegate, mirroring]) end,
                fun() ->
                    ?assertEqual(running, rqm_checks_cluster:shovel_supervisor_status()),
                    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node()] end),
                    ?assertEqual(ok, rqm_checks_cluster:check_shovel_plugin())
                end
            )
        end),
        ?assertEqual(
            <<
                "The rabbitmq_shovel plugin's dynamic shovel supervisor is not running, or did "
                "not answer, on 2 node(s): a@host (stopped), b@host (no answer). No shovel can "
                "start on a node where it is stopped, so every non-empty queue that node leads "
                "would fail to migrate. A known RabbitMQ 3.13 shovel supervisor crash leaves it "
                "stopped. On each node listed, restart the shovel plugin ('rabbitmq-plugins "
                "disable rabbitmq_shovel' followed by 'rabbitmq-plugins enable rabbitmq_shovel', "
                "and enable rabbitmq_shovel_management again if it was enabled), or restart "
                "RabbitMQ on that node."
            >>,
            rqm_checks_format:format_validation_error(
                {error,
                    {shovel_supervisor_not_running, [
                        {'a@host', stopped}, {'b@host', {rpc_error, timeout}}
                    ]}}
            )
        )
    after
        meck:unload()
    end.

with_registered(Name, Start, Fun) ->
    Pid = spawn(Start),
    true = register(Name, Pid),
    try
        Fun()
    after
        exit(Pid, kill),
        wait_until_unregistered(Name)
    end.

wait_until_unregistered(Name) ->
    case whereis(Name) of
        undefined ->
            ok;
        _ ->
            timer:sleep(5),
            wait_until_unregistered(Name)
    end.

idle_process() ->
    receive
        stop -> ok
    end.

%% Answers which_children as a mirrored supervisor with these live children.
fake_supervisor(ChildIds) ->
    receive
        {'$gen_call', From, which_children} ->
            gen:reply(From, [{Id, self(), worker, []} || Id <- ChildIds]),
            fake_supervisor(ChildIds)
    end.

%% Batch allocation: the coordinator splits the batch evenly across the
%% nodes, capped at the queues each node leads, so a batch never misses every
%% leader and leaders stay balanced between batches.

-define(ALLOC_NODES, ['a@host', 'b@host', 'c@host']).

allocation_opts(BatchSize, BatchOrder) ->
    #migration_opts{vhost = <<"/">>, batch_size = BatchSize, batch_order = BatchOrder}.

led_by(Node, Count) ->
    [
        scope_queue(<<"m.", (atom_to_binary(Node))/binary, ".", (integer_to_binary(I))/binary>>, #{
            leader => Node
        })
     || I <- lists:seq(1, Count)
    ].

batch_allocation_follows_leaders_test(_Config) ->
    mock_classic_queues([scope_queue(N, #{leader => 'c@host'}) || N <- [<<"m.0">>, <<"m.1">>]]),
    ?assertEqual(
        [{'a@host', 0}, {'b@host', 0}, {'c@host', 1}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, allocation_opts(1, smallest_first))
    ).

%% When every node leads enough queues, the split is the same as 2.0.0's.
batch_allocation_splits_evenly_test(_Config) ->
    mock_classic_queues(led_by('a@host', 5) ++ led_by('b@host', 5) ++ led_by('c@host', 5)),
    ?assertEqual(
        [{'a@host', 4}, {'b@host', 3}, {'c@host', 3}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, allocation_opts(10, smallest_first))
    ).

%% A node's unused share goes to the nodes that lead more queues.
batch_allocation_gives_spare_to_other_nodes_test(_Config) ->
    mock_classic_queues(led_by('b@host', 1) ++ led_by('c@host', 5)),
    ?assertEqual(
        [{'a@host', 0}, {'b@host', 1}, {'c@host', 3}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, allocation_opts(4, largest_first))
    ).

%% Repeated batches keep passing the leader balance check, which counts the
%% queues a run skips too, since they stay classic queues (#188). Each batch
%% is still the full batch size.
batch_allocation_stays_balanced_test(_Config) ->
    Unsuitable = [<<"m.a@host.u", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 4)],
    #migration_opts{unsuitable_queues = Skipped} = eligible_count_opts(undefined, Unsuitable),
    Layouts = [
        {[{N, 10} || N <- ?ALLOC_NODES], [], 4},
        {[{'a@host', 16}, {'b@host', 10}, {'c@host', 10}], [], 6},
        {[{'a@host', 10}, {'b@host', 11}, {'c@host', 10}], Skipped, 4}
    ],
    lists:foreach(
        fun({Start, Skip, BatchSize}) ->
            Opts0 = allocation_opts(BatchSize, smallest_first),
            Opts1 = Opts0#migration_opts{unsuitable_queues = Skip},
            run_batches(Start, Skip, Opts1, 5)
        end,
        Layouts
    ).

run_batches(_Remaining, _Skip, _Opts, 0) ->
    ok;
run_batches(Remaining, Skip, #migration_opts{batch_size = BatchSize} = Opts, Batches) ->
    _ = meck:unload(),
    Unsuitable = [
        scope_queue(Name, #{leader => 'a@host'})
     || Name <- lists:usort([R#unsuitable_queue.resource#resource.name || R <- Skip])
    ],
    mock_classic_queues(lists:append([led_by(N, C) || {N, C} <- Remaining]) ++ Unsuitable),
    Shares = rqm_allocation:compute_node_allocations(?ALLOC_NODES, Opts),
    ?assertEqual(BatchSize, lists:sum([S || {_, S} <- Shares])),
    Left = [{N, C - proplists:get_value(N, Shares)} || {N, C} <- Remaining],
    Held = maps:from_list([
        {N,
            C +
                case N of
                    'a@host' -> length(Unsuitable);
                    _ -> 0
                end}
     || {N, C} <- Left
    ]),
    ?assertEqual({Held, true}, {Held, rqm_checks_queue_set:leaders_balanced(Held)}),
    run_batches(Left, Skip, Opts, Batches - 1).

%% Only as many queues as needed are moved to keep the leaders balanced, and
%% from a node the run would leave leading none only when nothing else helps.
%% If neither the moves nor draining nodes (see the drain test) get the split
%% to pass, the split is left even.
batch_allocation_moves_only_as_needed_test(_Config) ->
    mock_classic_queues(led_by('a@host', 16) ++ led_by('b@host', 10) ++ led_by('c@host', 10)),
    ?assertEqual(
        [{'a@host', 4}, {'b@host', 1}, {'c@host', 1}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, allocation_opts(6, smallest_first))
    ),
    _ = meck:unload(),
    mock_classic_queues(led_by('a@host', 10) ++ led_by('b@host', 12) ++ led_by('c@host', 16)),
    ?assertEqual(
        [{'a@host', 10}, {'b@host', 8}, {'c@host', 10}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, allocation_opts(28, smallest_first))
    ),
    _ = meck:unload(),
    Ten = [list_to_atom("n" ++ integer_to_list(I) ++ "@host") || I <- lists:seq(1, 10)],
    [X, Y | Others] = Ten,
    mock_classic_queues(
        led_by(X, 4) ++ led_by(Y, 6) ++ lists:append([led_by(N, 5) || N <- Others])
    ),
    ?assertEqual(
        [{X, 3}, {Y, 5} | [{N, 4} || N <- Others]],
        rqm_allocation:compute_node_allocations(Ten, allocation_opts(40, smallest_first))
    ),
    _ = meck:unload(),
    mock_classic_queues(led_by('a@host', 5) ++ led_by('b@host', 4) ++ led_by('c@host', 5)),
    #migration_opts{unsuitable_queues = Skipped} = eligible_count_opts(
        undefined, [<<"m.a@host.", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 5)]
    ),
    Opts0 = allocation_opts(3, smallest_first),
    Opts1 = Opts0#migration_opts{unsuitable_queues = Skipped},
    ?assertEqual(
        [{'a@host', 0}, {'b@host', 2}, {'c@host', 1}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, Opts1)
    ).

%% When no move between the shares passes the check, the nodes leading the
%% fewest queues are drained, since the check ignores a node left leading
%% none, and the rest of the batch is split over the other nodes (#217).
batch_allocation_drains_lightest_nodes_test(_Config) ->
    mock_classic_queues(led_by('a@host', 10) ++ led_by('b@host', 10) ++ led_by('c@host', 2)),
    ?assertEqual(
        [{'a@host', 0}, {'b@host', 0}, {'c@host', 2}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, allocation_opts(2, smallest_first))
    ),
    ?assertEqual(
        [{'a@host', 1}, {'b@host', 1}, {'c@host', 2}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, allocation_opts(4, smallest_first))
    ),
    _ = meck:unload(),
    Four = ['a@host', 'b@host', 'c@host', 'd@host'],
    mock_classic_queues(
        led_by('a@host', 10) ++ led_by('b@host', 10) ++ led_by('c@host', 1) ++ led_by('d@host', 2)
    ),
    ?assertEqual(
        [{'a@host', 0}, {'b@host', 0}, {'c@host', 1}, {'d@host', 2}],
        rqm_allocation:compute_node_allocations(Four, allocation_opts(3, smallest_first))
    ),
    %% A node that leads skipped queues cannot be drained: they stay classic.
    _ = meck:unload(),
    ?assertEqual(
        [{'a@host', 4}, {'b@host', 8}, {'c@host', 3}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, skipped_a_opts(5, 15))
    ).

%% a leads 10 queues, the first SkippedCount of them skipped; b and c lead 8.
skipped_a_opts(SkippedCount, BatchSize) ->
    mock_classic_queues(led_by('a@host', 10) ++ led_by('b@host', 8) ++ led_by('c@host', 8)),
    #migration_opts{unsuitable_queues = Skipped} = eligible_count_opts(
        undefined,
        [<<"m.a@host.", (integer_to_binary(I))/binary>> || I <- lists:seq(1, SkippedCount)]
    ),
    Opts = allocation_opts(BatchSize, smallest_first),
    Opts#migration_opts{unsuitable_queues = Skipped}.

%% If no split passes the check, the even split is kept and a warning says
%% the next start may be refused (#217); a split that passes logs nothing.
batch_allocation_warns_when_unbalanced_test(_Config) ->
    Self = self(),
    ok = logger:add_primary_filter(
        allocation_capture,
        {
            fun
                (#{msg := {Format, _}} = Event, Pid) when is_list(Format) ->
                    case string:find(Format, "keeps queue leaders balanced") of
                        nomatch -> ok;
                        _ -> Pid ! leaders_unbalanced_warning
                    end,
                    Event;
                (Event, _) ->
                    Event
            end,
            Self
        }
    ),
    try
        mock_classic_queues(led_by('a@host', 5) ++ led_by('b@host', 4) ++ led_by('c@host', 5)),
        #migration_opts{unsuitable_queues = Skipped} = eligible_count_opts(
            undefined, [<<"m.a@host.", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 5)]
        ),
        Opts0 = allocation_opts(3, smallest_first),
        Opts1 = Opts0#migration_opts{unsuitable_queues = Skipped},
        ?assertEqual(
            [{'a@host', 0}, {'b@host', 2}, {'c@host', 1}],
            rqm_allocation:compute_node_allocations(?ALLOC_NODES, Opts1)
        ),
        ?assertEqual(1, count_unbalanced_warnings()),
        _ = meck:unload(),
        mock_classic_queues(led_by('a@host', 5) ++ led_by('b@host', 5) ++ led_by('c@host', 5)),
        _ = rqm_allocation:compute_node_allocations(
            ?ALLOC_NODES, allocation_opts(3, smallest_first)
        ),
        ?assertEqual(0, count_unbalanced_warnings()),
        %% b leads a skipped queue, so it cannot be drained.
        _ = meck:unload(),
        mock_classic_queues(led_by('a@host', 6) ++ led_by('b@host', 4) ++ led_by('c@host', 5)),
        #migration_opts{unsuitable_queues = SkippedAB} = eligible_count_opts(
            undefined,
            [<<"m.a@host.", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 6)] ++
                [<<"m.b@host.1">>]
        ),
        OptsAB0 = allocation_opts(4, smallest_first),
        OptsAB1 = OptsAB0#migration_opts{unsuitable_queues = SkippedAB},
        ?assertEqual(
            [{'a@host', 0}, {'b@host', 2}, {'c@host', 2}],
            rqm_allocation:compute_node_allocations(?ALLOC_NODES, OptsAB1)
        ),
        ?assertEqual(1, count_unbalanced_warnings()),
        %% A split that only draining gets to pass logs nothing either.
        _ = meck:unload(),
        _ = rqm_allocation:compute_node_allocations(?ALLOC_NODES, skipped_a_opts(5, 15)),
        ?assertEqual(0, count_unbalanced_warnings())
    after
        logger:remove_primary_filter(allocation_capture)
    end.

count_unbalanced_warnings() ->
    receive
        leaders_unbalanced_warning -> 1 + count_unbalanced_warnings()
    after 0 -> 0
    end.

batch_allocation_excludes_skipped_queues_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.a">>, #{leader => 'a@host'}),
        scope_queue(<<"m.b">>, #{leader => 'b@host'})
    ]),
    #migration_opts{unsuitable_queues = Skipped} = eligible_count_opts(undefined, [<<"m.a">>]),
    Opts0 = allocation_opts(1, smallest_first),
    Opts1 = Opts0#migration_opts{unsuitable_queues = Skipped},
    ?assertEqual(
        [{'a@host', 0}, {'b@host', 1}, {'c@host', 0}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, Opts1)
    ).

batch_allocation_caps_at_eligible_queues_test(_Config) ->
    mock_classic_queues([
        scope_queue(<<"m.a">>, #{leader => 'a@host'}),
        scope_queue(<<"m.c1">>, #{leader => 'c@host'}),
        scope_queue(<<"m.c2">>, #{leader => 'c@host'}),
        scope_queue(<<"p.c">>, #{leader => 'c@host', mirrored => false})
    ]),
    ?assertEqual(
        [{'a@host', 1}, {'b@host', 0}, {'c@host', 2}],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, allocation_opts(10, smallest_first))
    ).

%% Without batch_size, or with queue_names, every node migrates all its queues.
batch_allocation_without_batch_size_test(_Config) ->
    ?assertEqual(
        [{N, all} || N <- ?ALLOC_NODES],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, allocation_opts(all, smallest_first))
    ),
    Opts = allocation_opts(1, smallest_first),
    Named = Opts#migration_opts{queue_names = [<<"m.a">>]},
    ?assertEqual(
        [{N, all} || N <- ?ALLOC_NODES],
        rqm_allocation:compute_node_allocations(?ALLOC_NODES, Named)
    ).

%% Every error the validation chain returns that the start endpoint's 400
%% takes from format_validation_error/1 has its own text, not the fallback's
%% raw term.
validation_errors_are_readable_test(_Config) ->
    Errors = [
        shovel_plugin_not_enabled,
        {shovel_supervisor_not_running, [{'a@host', stopped}]},
        khepri_enabled,
        relaxed_checks_disabled,
        {unsuitable_queues, #{problematic_queues => []}},
        alarms_active,
        {memory_usage_too_high, #{max_allowed_percent => 40, problematic_nodes => []}},
        {snapshot_in_progress, #{}},
        {plugin_not_ready_on_nodes, [{'a@host', starting}]},
        {snapshot_not_permitted_on_nodes, ['a@host']},
        nodes_down,
        nodes_not_booted,
        partitions_detected,
        {no_eligible_queues, #{total => 0, unsuitable => 0}},
        {no_matching_queues, #{specified => [<<"q">>]}},
        {unsuitable_named_queues, #{specified => [<<"q">>], unsuitable => 1, not_found => []}},
        {too_many_queues, #{queue_count => 2, max_queues => 1}}
    ],
    lists:foreach(
        fun(Error) ->
            Text = rqm_checks_format:format_validation_error({error, Error}),
            ?assert(is_binary(Text)),
            ?assertEqual(
                nomatch,
                binary:match(Text, <<"Migration validation failed">>),
                {Error, Text}
            )
        end,
        Errors
    ).

relaxed_checks_error_names_setting_test(_Config) ->
    ?assertEqual(
        <<
            "quorum_queue.property_equivalence.relaxed_checks_on_redeclaration must be set to true. "
            "It lets applications keep declaring queues as classic after they become quorum queues."
        >>,
        rqm_checks_format:format_validation_error({error, relaxed_checks_disabled})
    ).

memory_error_lists_nodes_test(_Config) ->
    ?assertEqual(
        <<
            "Memory usage exceeds 40% on 2 node(s): a@host, b@host. "
            "Reduce memory usage before migration."
        >>,
        rqm_checks_format:format_validation_error(
            {error,
                {memory_usage_too_high, #{
                    max_allowed_percent => 40,
                    problematic_nodes => [
                        {'a@host', {ok, 55, 1, 2}}, {'b@host', {error, no_data}}
                    ],
                    all_results => []
                }}}
        )
    ).

%% rqm_snapshot gives the IDs and state as strings.
snapshot_in_progress_error_names_volume_test(_Config) ->
    ?assertEqual(
        <<
            "EBS snapshot snap-1 is in progress for volume vol-1 (state: pending). "
            "Wait for it to complete before starting a migration."
        >>,
        rqm_checks_format:format_validation_error(
            {error,
                {snapshot_in_progress, #{
                    snapshot_id => "snap-1", volume_id => "vol-1", state => "pending"
                }}}
        )
    ).

%% The check on every node names the node with the snapshot (#227).
snapshot_in_progress_error_names_node_test(_Config) ->
    ?assertEqual(
        <<
            "EBS snapshot snap-1 is in progress for volume vol-1 on node rabbit@b "
            "(state: pending). Wait for it to complete before starting a migration."
        >>,
        rqm_checks_format:format_validation_error(
            {error,
                {snapshot_in_progress, #{
                    snapshot_id => "snap-1",
                    volume_id => "vol-1",
                    state => "pending",
                    node => 'rabbit@b'
                }}}
        )
    ).

other_errors_keep_fallback_text_test(_Config) ->
    ?assertEqual(
        <<"Migration validation failed: some_future_error">>,
        rqm_checks_format:format_validation_error({error, some_future_error})
    ).

%%--------------------------------------------------------------------
%% Request body tests (#179)
%%--------------------------------------------------------------------

%% An empty body, or one with only whitespace, means the defaults.
request_body_empty_test(_Config) ->
    ?assertEqual(empty, rqm_mgmt_options:decode_body(<<>>)),
    ?assertEqual(empty, rqm_mgmt_options:decode_body(<<" \r\n\t">>)).

request_body_object_test(_Config) ->
    ?assertEqual(
        {ok, #{<<"batch_size">> => 1}},
        rqm_mgmt_options:decode_body(<<"{\"batch_size\": 1}">>)
    ).

request_body_invalid_json_test(_Config) ->
    lists:foreach(
        fun(Body) ->
            {error, Reason} = rqm_mgmt_options:decode_body(Body),
            ?assertNotEqual(nomatch, binary:match(Reason, <<"JSON">>))
        end,
        [<<"{\"queue_names\": [\"a\"]">>, <<255, 254, " ">>]
    ).

request_body_not_object_test(_Config) ->
    lists:foreach(
        fun(Body) ->
            {error, Reason} = rqm_mgmt_options:decode_body(Body),
            ?assertNotEqual(nomatch, binary:match(Reason, <<"object">>))
        end,
        [<<"[\"a\"]">>, <<"\"a\"">>, <<"42">>, <<"null">>, <<"true">>]
    ).

%% A body that can't be decoded rejects the request instead of meaning the
%% defaults.
request_body_error_rejects_request_test(_Config) ->
    ?assertEqual(
        {error, <<"bad">>},
        rqm_mgmt_options:maybe_parse_json_body(#{vhost => <<"/">>}, {error, <<"bad">>})
    ),
    ?assertEqual(
        {ok, #{vhost => <<"/">>}},
        rqm_mgmt_options:maybe_parse_json_body(#{vhost => <<"/">>}, empty)
    ).

%% A misspelled option must not fall back to the defaults, which would migrate
%% the whole vhost.
unknown_option_rejected_test(_Config) ->
    {error, Reason} = rqm_mgmt_options:parse_all_options(#{}, #{<<"queue_name">> => [<<"a">>]}),
    ?assertNotEqual(nomatch, binary:match(Reason, <<"queue_name">>)),
    ?assertNotEqual(nomatch, binary:match(Reason, <<"queue_names">>)),
    {error, Reason2} = rqm_mgmt_options:parse_all_options(#{}, #{
        <<"batch_size">> => 1, <<"zzz">> => 1, <<"aaa">> => 2
    }),
    ?assertNotEqual(nomatch, binary:match(Reason2, <<"aaa, zzz">>)).

%% The HTTP API documents that a "vhost" key in the body is ignored; the vhost
%% always comes from the URL path.
vhost_key_ignored_test(_Config) ->
    {ok, Opts} = rqm_mgmt_options:parse_all_options(#{vhost => <<"/">>}, #{
        <<"vhost">> => <<"other">>
    }),
    ?assertEqual(<<"/">>, maps:get(vhost, Opts)).

%% Every documented option is accepted together.
every_option_accepted_test(_Config) ->
    ?assertMatch(
        {ok, _},
        rqm_mgmt_options:parse_all_options(#{}, #{
            <<"skip_unsuitable_queues">> => true,
            <<"batch_size">> => 2,
            <<"batch_order">> => <<"largest_first">>,
            <<"queue_names">> => [<<"a">>],
            <<"tolerance">> => 1.5,
            <<"allow_message_ttl">> => false,
            <<"set_default_queue_type">> => <<"quorum">>
        })
    ).

%% A queue_names item that isn't a string is a 400, not a crash.
queue_names_non_string_rejected_test(_Config) ->
    lists:foreach(
        fun(Names) ->
            ?assertMatch(
                {error, _},
                rqm_mgmt_options:parse_all_options(#{}, #{<<"queue_names">> => Names})
            )
        end,
        [[1], [null], [#{}], [[<<"a">>]], [<<"a">>, true]]
    ),
    ?assertMatch(
        {ok, #{queue_names := [<<"a">>]}},
        rqm_mgmt_options:parse_all_options(#{}, #{<<"queue_names">> => [<<"a">>]})
    ).

%% Worker outcome tests: every queue a worker takes on reports exactly one
%% result to the gatherer, or the coordinator waits forever.

wait_for_migration_timeout_names_queue_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual(
        {error, Resource, timeout},
        rqm_worker:wait_for_migration(self(), make_ref(), Resource, 0)
    ).

crashed_worker_reports_once_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(rqm_db, store_original_queue_metadata, fun(_, _, _, _) ->
        error(boom)
    end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertMatch([{error, Resource, {error, boom, _}}], run_worker(Resource)),
    ?assertEqual(1, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
    ?assertEqual(1, meck:num_calls(rqm_db, update_migration_rollback_pending, '_')).

%% An interrupted migration leaves classic queues, which a quorum default
%% would make clients fail to redeclare, so only a completed migration sets
%% the vhost's default queue type (#253).
default_queue_type_set_only_when_completed_test(_Config) ->
    ok = meck:new(rabbit_vhost, [no_link]),
    ok = meck:expect(rabbit_vhost, update_metadata, 3, ok),
    ok = rqm_coordinator:maybe_set_default_queue_type(<<"/">>, interrupted, <<"quorum">>),
    ?assertEqual(0, meck:num_calls(rabbit_vhost, update_metadata, '_')),
    ok = rqm_coordinator:maybe_set_default_queue_type(<<"/">>, completed, undefined),
    ?assertEqual(0, meck:num_calls(rabbit_vhost, update_metadata, '_')),
    ok = rqm_coordinator:maybe_set_default_queue_type(<<"/">>, completed, <<"quorum">>),
    ?assertEqual(
        1,
        meck:num_calls(
            rabbit_vhost, update_metadata, [<<"/">>, #{default_queue_type => <<"quorum">>}, '_']
        )
    ).

%% The migration's changes to queues, bindings, the vhost and its shovels'
%% parameters name one acting user, rmq-queue-migration, in RabbitMQ's events,
%% as rabbitmq_shovel names rmq-shovel (#166, #474): setting the default queue
%% type, copying a binding, declaring a quorum queue, deleting the source
%% queue, and setting and clearing a shovel's parameter.
migration_acts_as_one_user_test(_Config) ->
    User = <<"rmq-queue-migration">>,
    ?assertEqual(User, ?RQM_ACTING_USER),
    ok = meck:new(rabbit_vhost, [no_link]),
    ok = meck:expect(rabbit_vhost, update_metadata, 3, ok),
    ok = rqm_coordinator:maybe_set_default_queue_type(<<"/">>, completed, <<"quorum">>),
    ?assertEqual(1, meck:num_calls(rabbit_vhost, update_metadata, ['_', '_', User])),
    ok = meck:new(rabbit_binding, [no_link]),
    ok = meck:expect(rabbit_binding, add, 2, ok),
    Source = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Destination = rabbit_misc:r(<<"/">>, queue, <<"tmp_q">>),
    Binding = #binding{
        source = rabbit_misc:r(<<"/">>, exchange, <<"x">>),
        key = <<"k">>,
        destination = Source,
        args = []
    },
    _ = rqm_phases:copy_bindings([Binding], Source, Destination),
    ?assertEqual(
        1,
        meck:num_calls(rabbit_binding, add, [Binding#binding{destination = Destination}, User])
    ),
    ok = meck:new(rabbit_amqqueue, [no_link]),
    ok = meck:expect(rabbit_amqqueue, delete, 4, {ok, 0}),
    _ = rqm_phases:delete_source_queue(queue, Source),
    ?assertEqual(1, meck:num_calls(rabbit_amqqueue, delete, [queue, false, false, User])),
    ok = meck:expect(rabbit_amqqueue, declare, 6, {new, queue}),
    Args = [{<<"x-queue-type">>, longstr, <<"quorum">>}],
    {new, queue} = rqm_phases:declare_quorum_queue(Destination, Args),
    ?assertEqual(
        1,
        meck:num_calls(rabbit_amqqueue, declare, [Destination, true, false, Args, none, User])
    ),
    %% The first start raises, so the parameter is cleared before the retry,
    %% and cleared again by the cleanup.
    ok = meck:new(rabbit_runtime_parameters, [no_link]),
    ok = meck:expect(
        rabbit_runtime_parameters, set, 5, meck:seq([meck:raise(error, start_failed), ok])
    ),
    ok = meck:expect(rabbit_runtime_parameters, clear, 4, ok),
    ok = meck:expect(rabbit_runtime_parameters, lookup, 3, [{value, []}]),
    ok = rqm_shovel:create_with_retry(<<"/">>, <<"s">>, [], 2),
    ?assertEqual(
        2,
        meck:num_calls(rabbit_runtime_parameters, set, [<<"/">>, <<"shovel">>, <<"s">>, [], User])
    ),
    ok = rqm_shovel:cleanup(<<"s">>, <<"/">>),
    ?assertEqual(
        2, meck:num_calls(rabbit_runtime_parameters, clear, [<<"/">>, <<"shovel">>, <<"s">>, User])
    ),
    ?assertEqual(2, meck:num_calls(rabbit_runtime_parameters, clear, 4)).

%% The child process hangs in its own status check, so the worker's wait
%% runs out.
timed_out_worker_reports_once_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([true, meck:exec(fun(_, _) -> timer:sleep(infinity) end)])
    ),
    ok = meck:new(rqm_config, [passthrough, no_link]),
    ok = meck:expect(rqm_config, queue_migration_timeout_ms, fun() -> 100 end),
    ok = meck:expect(rqm_config, queue_migration_timeout_retries, fun() -> 1 end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{error, Resource, timeout}], run_worker(Resource)),
    ?assertEqual(1, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
    ?assertEqual(1, meck:num_calls(rqm_db, update_migration_rollback_pending, '_')).

%% The child marks its queue completed, then the budget ends before it
%% reports. The queue is reported completed, not failed (#181).
queue_completed_as_budget_ends_reported_completed_test(_Config) ->
    mock_worker_db(),
    rqm_test_child = ets:new(rqm_test_child, [public, named_table]),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([
            true,
            meck:exec(fun(_, _) ->
                true = ets:insert(rqm_test_child, {child, self()}),
                timer:sleep(infinity)
            end)
        ])
    ),
    %% The completed status is only seen once the child is dead, as it
    %% would be if the child marked the queue just before it was killed.
    ok = meck:expect(rqm_db, get_queue_status, fun(R, M) ->
        [{_, Child}] = ets:lookup(rqm_test_child, child),
        false = is_process_alive(Child),
        {ok, #queue_migration_status{
            key = {R, M}, queue_resource = R, migration_id = M, status = completed
        }}
    end),
    ok = meck:expect(rqm_db, update_queue_status_completed, 2, {ok, completed}),
    ok = meck:expect(rqm_db, update_migration_completed_count, 1, {ok, 1}),
    ok = meck:new(rqm_config, [passthrough, no_link]),
    ok = meck:expect(rqm_config, queue_migration_timeout_ms, fun() -> 100 end),
    ok = meck:expect(rqm_config, queue_migration_timeout_retries, fun() -> 1 end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{ok, Resource, "queue 'q' in vhost '/'"}], run_worker(Resource)),
    ?assertEqual(0, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
    ?assertEqual(0, meck:num_calls(rqm_db, update_migration_rollback_pending, '_')),
    ?assertEqual(1, meck:num_calls(rqm_db, update_queue_status_completed, 2)),
    ?assertEqual(1, meck:num_calls(rqm_db, update_migration_completed_count, 1)),
    true = ets:delete(rqm_test_child).

%% The child marks its queue failed, then the budget ends before it reports.
%% The queue keeps the child's error rather than a bare timeout, the worker
%% reports that error, and the migration is still marked rollback_pending
%% (#260).
queue_failed_as_budget_ends_keeps_its_error_test(_Config) ->
    mock_worker_db(),
    rqm_test_child = ets:new(rqm_test_child, [public, named_table]),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([
            true,
            meck:exec(fun(_, _) ->
                true = ets:insert(rqm_test_child, {child, self()}),
                timer:sleep(infinity)
            end)
        ])
    ),
    ok = meck:expect(rqm_db, get_queue_status, fun(R, M) ->
        [{_, Child}] = ets:lookup(rqm_test_child, child),
        false = is_process_alive(Child),
        {ok, #queue_migration_status{
            key = {R, M},
            queue_resource = R,
            migration_id = M,
            status = failed,
            error = <<"error: boom">>
        }}
    end),
    ok = meck:new(rqm_config, [passthrough, no_link]),
    ok = meck:expect(rqm_config, queue_migration_timeout_ms, fun() -> 100 end),
    ok = meck:expect(rqm_config, queue_migration_timeout_retries, fun() -> 1 end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    %% The child's error is what the worker reports, so the migration's final
    %% error names it rather than the timeout.
    Reported = run_worker(Resource),
    ?assertEqual([{error, Resource, <<"error: boom">>}], Reported),
    ?assertEqual(
        <<"Migration failed: 1 error(s), 0 aborted. First error: q - error: boom">>,
        rqm_migration_error:format_migration_error(
            error, {migration_failed_rollback_pending, {errors, Reported}}
        )
    ),
    ?assertEqual(0, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
    ?assertEqual(
        1, meck:num_calls(rqm_db, update_migration_rollback_pending, ['_', <<"error: boom">>])
    ),
    ?assertEqual(1, meck:num_calls(rqm_db, update_migration_rollback_pending, '_')),
    true = ets:delete(rqm_test_child).

%% A shovel wait runs until the queue's budget ends, rather than for a
%% fixed number of timeout periods from when it started (#181).
shovel_wait_takes_what_is_left_of_budget_test(_Config) ->
    ok = mock_shovel_wait(5, 5),
    Started = erlang:monotonic_time(millisecond),
    Result = run_shovel_wait(Started + 1500),
    Elapsed = erlang:monotonic_time(millisecond) - Started,
    ?assertMatch({error, {shovel_timeout, 10, #{src_count := 5}}}, Result),
    ?assert(Elapsed >= 1500),
    ?assert(Elapsed < 5000),
    %% Each reading writes the destination's count as progress (#269).
    ?assert(meck:called(rqm_db, update_queue_status_progress, ['_', {1, node()}, 5])).

%% A transfer that is complete when its wait starts completes, even with
%% none of the budget left (#181).
completed_shovel_wait_ok_after_budget_test(_Config) ->
    ok = mock_shovel_wait(0, 10),
    ?assertEqual(ok, run_shovel_wait(erlang:monotonic_time(millisecond) - 1)).

mock_shovel_wait(SrcCount, DestCount) ->
    ok = meck:new(rqm_db, [no_link]),
    %% Given a queue, or, for the progress write, a queue's name.
    ok = meck:expect(rqm_db, get_message_count, fun
        (#resource{name = <<"q">>}) -> {ok, SrcCount};
        (#resource{name = <<"tmp_q">>}) -> {ok, DestCount};
        (Q) -> rqm_db:get_message_count(amqqueue:get_name(Q))
    end),
    ok = meck:expect(rqm_db, update_queue_status_progress, 3, {ok, in_progress}),
    ok = meck:new(rqm_config, [passthrough, no_link]),
    ok = meck:expect(rqm_config, queue_migration_timeout_ms, 0, 60000).

run_shovel_wait(QueueDeadline) ->
    Src = amqqueue:new(
        rabbit_misc:r(<<"/">>, queue, <<"q">>), none, true, false, none, [], <<"/">>, #{}
    ),
    Dest = amqqueue:new(
        rabbit_misc:r(<<"/">>, queue, <<"tmp_q">>), none, true, false, none, [], <<"/">>, #{}
    ),
    Opts = #migration_opts{
        vhost = <<"/">>,
        migration_id = {1, node()},
        queue_deadline = QueueDeadline
    },
    from_other_process(fun() ->
        try
            rqm_phases:wait_for_shovel_completion(
                <<"s">>,
                <<"/">>,
                rabbit_misc:r(<<"/">>, queue, <<"q">>),
                Src,
                Dest,
                #{expected_total => 10},
                Opts
            )
        catch
            error:Reason -> {error, Reason}
        end
    end).

%% A child killed at the timeout did not clear the shovel it may have been
%% running; the worker clears it, after marking the queue failed (#214).
timed_out_child_shovels_cleared_after_failing_queue_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([true, meck:exec(fun(_, _) -> timer:sleep(infinity) end)])
    ),
    ok = meck:new(rqm_config, [passthrough, no_link]),
    ok = meck:expect(rqm_config, queue_migration_timeout_ms, fun() -> 100 end),
    ok = meck:expect(rqm_config, queue_migration_timeout_retries, fun() -> 1 end),
    ok = mock_one_running_shovel(),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{error, Resource, timeout}], run_worker(Resource)),
    ?assertMatch(
        [{_, {rqm_shovel, cleanup, [<<"migration_q_p1">>, <<"/">>]}, {failed_before, 1}}],
        shovel_cleanups()
    ).

%% A killed child's queue is marked failed before its shovels are cleared,
%% which can take minutes (#214).
killed_child_queue_failed_before_shovels_cleared_test(_Config) ->
    mock_worker_db(),
    Killer = spawn(fun() ->
        receive
            {child, CPid} -> exit(CPid, killed_by_test)
        after 5000 -> ok
        end
    end),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([
            true,
            meck:exec(fun(_, _) ->
                Killer ! {child, self()},
                timer:sleep(infinity)
            end)
        ])
    ),
    ok = mock_one_running_shovel(),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{error, Resource, {exit, killed_by_test, []}}], run_worker(Resource)),
    ?assertMatch(
        [{_, {rqm_shovel, cleanup, [<<"migration_q_p1">>, <<"/">>]}, {failed_before, 1}}],
        shovel_cleanups()
    ).

%% A child killed after it marked its queue failed keeps its own error: the
%% worker reports it and marks the migration rollback_pending, rather
%% than failing the queue again with the exit reason. Its shovels are still
%% cleared (#286).
killed_child_keeps_recorded_failure_test(_Config) ->
    mock_worker_db(),
    Killer = spawn(fun() ->
        receive
            {child, CPid} -> exit(CPid, killed_by_test)
        after 5000 -> ok
        end
    end),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([
            true,
            meck:exec(fun(_, _) ->
                Killer ! {child, self()},
                timer:sleep(infinity)
            end)
        ])
    ),
    ok = meck:expect(rqm_db, get_queue_status, fun(R, M) ->
        {ok, #queue_migration_status{
            key = {R, M},
            queue_resource = R,
            migration_id = M,
            status = failed,
            error = <<"error: boom">>
        }}
    end),
    ok = mock_one_running_shovel(),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{error, Resource, <<"error: boom">>}], run_worker(Resource)),
    ?assertEqual(0, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
    ?assertEqual(
        1, meck:num_calls(rqm_db, update_migration_rollback_pending, ['_', <<"error: boom">>])
    ),
    ?assertEqual(1, meck:num_calls(rqm_db, update_migration_rollback_pending, '_')),
    ?assertMatch(
        [{_, {rqm_shovel, cleanup, [<<"migration_q_p1">>, <<"/">>]}, _}], shovel_cleanups()
    ).

%% The worker stops a shovel that runs on after its parameter is gone, and
%% only clears a shovel whose parameter exists (#214).
shovel_without_parameter_cleared_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([true, meck:exec(fun(_, _) -> timer:sleep(infinity) end)])
    ),
    ok = meck:new(rqm_config, [passthrough, no_link]),
    ok = meck:expect(rqm_config, queue_migration_timeout_ms, fun() -> 100 end),
    ok = meck:expect(rqm_config, queue_migration_timeout_retries, fun() -> 1 end),
    ok = meck:new(rqm_shovel, [no_link]),
    ok = meck:expect(rqm_shovel, cleanup, 2, ok),
    ok = meck:expect(rqm_shovel, stop_if_running, 2, ok),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{error, Resource, timeout}], run_worker(Resource)),
    ?assertMatch(
        [
            {_, {rqm_shovel, stop_if_running, [<<"/">>, <<"migration_q_p1">>]}, ok},
            {_, {rqm_shovel, stop_if_running, [<<"/">>, <<"migration_q_p2">>]}, ok}
        ],
        meck:history(rqm_shovel)
    ).

%% Cleaning up a shovel whose parameter is gone stops its process if the
%% shovel supervisor has a running child for it, in a process of its own as
%% other shovel stops are, and does nothing otherwise (#214).
stopped_shovel_without_parameter_test(_Config) ->
    Self = self(),
    Running = spawn(fun() -> timer:sleep(infinity) end),
    ok = meck:new(rabbit_runtime_parameters, [non_strict, no_link]),
    ok = meck:expect(rabbit_runtime_parameters, lookup, 3, not_found),
    ok = meck:new(mirrored_supervisor, [no_link]),
    ok = meck:expect(mirrored_supervisor, which_children, 1, [
        {{<<"/">>, <<"running">>}, Running, worker, [rabbit_shovel_dyn_worker_sup]},
        {{[<<"/">>, <<"temp">>], {<<"/">>, <<"temp">>}}, Running, worker, []},
        {{<<"/">>, <<"restarting">>}, restarting, worker, []}
    ]),
    ok = meck:new(rabbit_shovel_dyn_worker_sup_sup, [non_strict, no_link]),
    ok = meck:expect(rabbit_shovel_dyn_worker_sup_sup, stop_child, fun(Name) ->
        Self ! {stopped, Name, self()},
        ok
    end),
    try
        ?assertEqual(ok, rqm_shovel:cleanup(<<"gone">>, <<"/">>)),
        ?assertEqual(ok, rqm_shovel:stop_if_running(<<"/">>, <<"restarting">>)),
        ?assertEqual(ok, rqm_shovel:cleanup(<<"running">>, <<"/">>)),
        ?assertEqual(ok, rqm_shovel:stop_if_running(<<"/">>, <<"temp">>)),
        Stopped = [
            receive
                {stopped, Name, Pid} -> {Name, Pid =/= self()}
            after 0 -> ct:fail(shovel_not_stopped)
            end
         || _ <- [1, 2]
        ],
        ?assertEqual([{{<<"/">>, <<"running">>}, true}, {{<<"/">>, <<"temp">>}, true}], Stopped),
        ?assertEqual(2, meck:num_calls(rabbit_shovel_dyn_worker_sup_sup, stop_child, 1))
    after
        exit(Running, kill)
    end.

%% With this node's shovel supervisor down, as after it crashed here and
%% another node restarted this node's shovels, a shovel without a parameter
%% is stopped through another node's supervisor (#249). The test reaches
%% this node through erpc, standing in for the other node.
shovel_stopped_from_other_node_test(_Config) ->
    Self = self(),
    Running = spawn(fun() -> timer:sleep(infinity) end),
    ok = meck:new(rabbit_nodes, [passthrough, no_link]),
    ok = meck:expect(rabbit_nodes, list_running, 0, [node(), node()]),
    ok = meck:new(mirrored_supervisor, [no_link]),
    ok = meck:expect(
        mirrored_supervisor,
        which_children,
        1,
        meck:seq([
            meck:raise(exit, {noproc, {gen_server, call, []}}),
            [{{<<"/">>, <<"s">>}, Running, worker, [rabbit_shovel_dyn_worker_sup]}]
        ])
    ),
    ok = meck:new(rabbit_shovel_dyn_worker_sup_sup, [non_strict, no_link]),
    ok = meck:expect(rabbit_shovel_dyn_worker_sup_sup, stop_child, fun(Name) ->
        Self ! {stopped, Name},
        ok
    end),
    try
        ?assertEqual(ok, rqm_shovel:stop_if_running(<<"/">>, <<"s">>)),
        receive
            {stopped, {<<"/">>, <<"s">>}} -> ok
        after 5000 -> ct:fail(shovel_not_stopped)
        end
    after
        exit(Running, kill)
    end.

%% With no node running the supervisor, nothing is stopped and nothing raises.
shovel_stop_without_any_supervisor_test(_Config) ->
    ok = meck:new(rabbit_nodes, [passthrough, no_link]),
    ok = meck:expect(rabbit_nodes, list_running, 0, [node()]),
    ok = meck:new(mirrored_supervisor, [no_link]),
    ok = meck:expect(mirrored_supervisor, which_children, fun(_) ->
        exit({noproc, {gen_server, call, []}})
    end),
    ok = meck:new(rabbit_shovel_dyn_worker_sup_sup, [non_strict, no_link]),
    ok = meck:expect(rabbit_shovel_dyn_worker_sup_sup, stop_child, 1, ok),
    ?assertEqual(ok, rqm_shovel:stop_if_running(<<"/">>, <<"s">>)),
    ?assertEqual(0, meck:num_calls(rabbit_shovel_dyn_worker_sup_sup, stop_child, 1)).

%% A supervisor that is shutting down counts as gone, so the stop is tried
%% from another node.
shovel_stop_after_supervisor_shutdown_test(_Config) ->
    Running = spawn(fun() -> timer:sleep(infinity) end),
    ok = meck:new(rabbit_nodes, [passthrough, no_link]),
    ok = meck:expect(rabbit_nodes, list_running, 0, [node(), node()]),
    ok = meck:new(mirrored_supervisor, [no_link]),
    ok = meck:expect(
        mirrored_supervisor,
        which_children,
        1,
        meck:seq([
            meck:raise(exit, {{shutdown, stopping}, {gen_server, call, []}}),
            [{{<<"/">>, <<"s">>}, Running, worker, [rabbit_shovel_dyn_worker_sup]}]
        ])
    ),
    ok = meck:new(rabbit_shovel_dyn_worker_sup_sup, [non_strict, no_link]),
    ok = meck:expect(rabbit_shovel_dyn_worker_sup_sup, stop_child, 1, ok),
    try
        ?assertEqual(ok, rqm_shovel:stop_if_running(<<"/">>, <<"s">>)),
        ?assertEqual(1, meck:num_calls(rabbit_shovel_dyn_worker_sup_sup, stop_child, 1))
    after
        exit(Running, kill)
    end.

%% A stop that times out on another node may still be running there, so it
%% is not tried again from a further node.
shovel_stop_timeout_not_retried_test(_Config) ->
    Running = spawn(fun() -> timer:sleep(infinity) end),
    ok = meck:new(rabbit_nodes, [passthrough, no_link]),
    ok = meck:expect(rabbit_nodes, list_running, 0, [node(), node(), node()]),
    ok = meck:new(mirrored_supervisor, [no_link]),
    ok = meck:expect(
        mirrored_supervisor,
        which_children,
        1,
        meck:seq([
            meck:raise(exit, {noproc, {gen_server, call, []}}),
            meck:loop([[{{<<"/">>, <<"s">>}, Running, worker, [rabbit_shovel_dyn_worker_sup]}]])
        ])
    ),
    ok = meck:new(rabbit_shovel_dyn_worker_sup_sup, [non_strict, no_link]),
    ok = meck:expect(rabbit_shovel_dyn_worker_sup_sup, stop_child, fun(_) ->
        timer:sleep(5000),
        ok
    end),
    try
        ?assertEqual(ok, rqm_shovel:stop_if_running(<<"/">>, <<"s">>)),
        ?assertEqual(2, meck:num_calls(mirrored_supervisor, which_children, 1))
    after
        exit(Running, kill)
    end.

%% Running dynamic shovels are listed by vhost and name, whichever form their
%% child id takes; one not running, or a supervisor not answering, is not.
running_dynamic_shovels_test(_Config) ->
    Running = spawn(fun() -> timer:sleep(infinity) end),
    ok = meck:new(mirrored_supervisor, [no_link]),
    ok = meck:expect(
        mirrored_supervisor,
        which_children,
        1,
        meck:seq([
            [
                {{<<"/">>, <<"b">>}, Running, worker, []},
                {{tag, {<<"v">>, <<"a">>}}, Running, worker, []},
                {{<<"/">>, <<"stopped">>}, undefined, worker, []},
                {other, Running, worker, []}
            ],
            meck:raise(exit, {noproc, {gen_server, call, []}})
        ])
    ),
    try
        ?assertEqual(
            {ok, [{<<"/">>, <<"b">>}, {<<"v">>, <<"a">>}]}, rqm_shovel:running_dynamic_shovels()
        ),
        ?assertEqual(unknown, rqm_shovel:running_dynamic_shovels())
    after
        exit(Running, kill)
    end.

%% A supervisor that does not answer is given up on, and nothing raises.
unanswered_shovel_supervisor_skipped_test(_Config) ->
    ok = meck:new(mirrored_supervisor, [no_link]),
    ok = meck:expect(mirrored_supervisor, which_children, fun(_) -> timer:sleep(infinity) end),
    ok = meck:new(rabbit_shovel_dyn_worker_sup_sup, [non_strict, no_link]),
    ok = meck:expect(rabbit_shovel_dyn_worker_sup_sup, stop_child, 1, ok),
    ?assertEqual(ok, from_other_process(fun() -> rqm_shovel:stop_if_running(<<"/">>, <<"s">>) end)),
    ?assertEqual(0, meck:num_calls(rabbit_shovel_dyn_worker_sup_sup, stop_child, 1)).

%% cleanup/2 runs in after clauses, so a lookup that raises is logged, not
%% raised, and the clear is still tried (#269).
cleanup_survives_failed_lookup_test(_Config) ->
    ok = meck:new(rabbit_runtime_parameters, [no_link]),
    ok = meck:expect(rabbit_runtime_parameters, lookup, fun(_, _, _) ->
        exit({aborted, mnesia_fault})
    end),
    ok = meck:expect(rabbit_runtime_parameters, clear, 4, ok),
    ?assertEqual(ok, rqm_shovel:cleanup(<<"s">>, <<"/">>)),
    ?assert(
        meck:called(rabbit_runtime_parameters, clear, [<<"/">>, <<"shovel">>, <<"s">>, '_'])
    ).

%% A Mnesia fault while checking for a late completion does not crash the
%% worker (#269). If the status cannot be read, the timeout is reported, whose
%% handling clears the queue's shovels; once it reads completed, the queue is
%% reported completed even if writing it again fails.
completed_after_budget_survives_mnesia_fault_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Timeout = {error, Resource, timeout},
    ok = meck:new(rqm_db, [no_link]),
    ok = meck:expect(rqm_db, get_queue_status, fun(_, _) -> exit({aborted, mnesia_fault}) end),
    ?assertEqual(Timeout, rqm_worker:completed_after_budget(Timeout, Resource, {1, node()})),
    ok = meck:expect(
        rqm_db, get_queue_status, 2, {ok, #queue_migration_status{status = completed}}
    ),
    ok = meck:expect(rqm_db, update_queue_status_completed, fun(_, _) ->
        exit({aborted, mnesia_fault})
    end),
    ?assertEqual(
        {ok, Resource, rabbit_misc:rs(Resource)},
        rqm_worker:completed_after_budget(Timeout, Resource, {1, node()})
    ).

%% A clear that deletes the parameter and then fails to stop the shovel
%% leaves it running with no parameter; cleanup then stops it (#214).
failed_clear_stops_shovel_without_parameter_test(_Config) ->
    _ = mock_shovel_parameters(fun(_, _) -> ok end, fun(_) ->
        exit({noproc, {gen_server, call, []}})
    end),
    ok = rabbit_runtime_parameters:set(<<"/">>, <<"shovel">>, <<"s">>, [], none),
    Running = spawn(fun() -> timer:sleep(infinity) end),
    ok = meck:new(mirrored_supervisor, [no_link]),
    ok = meck:expect(mirrored_supervisor, which_children, 1, [
        {{<<"/">>, <<"s">>}, Running, worker, []}
    ]),
    ok = meck:new(rabbit_shovel_dyn_worker_sup_sup, [non_strict, no_link]),
    ok = meck:expect(rabbit_shovel_dyn_worker_sup_sup, stop_child, 1, ok),
    try
        ?assertEqual(ok, rqm_shovel:cleanup(<<"s">>, <<"/">>)),
        ?assert(meck:called(rabbit_shovel_dyn_worker_sup_sup, stop_child, [{<<"/">>, <<"s">>}]))
    after
        exit(Running, kill)
    end.

%% A failed tar command leaves nothing behind, since nothing records a failed
%% snapshot (#214).
failed_tar_removes_partial_archive_test(Config) ->
    %% Must match the snapshot root in rqm_snapshot:create_snapshot(tar, _).
    Root = "/tmp/rabbitmq_migration_snapshots",
    RootExisted = filelib:is_dir(Root),
    case RootExisted andalso file:read_file_info(Root) of
        {ok, #file_info{access = Access}} when Access =/= read_write ->
            {skip, "snapshot root is not writable"};
        _ ->
            Stamp = "rqm-214-" ++ integer_to_list(erlang:unique_integer([positive])),
            ok = meck:new(rqm_util, [passthrough, no_link]),
            ok = meck:expect(rqm_util, format_iso8601_utc, 0, Stamp),
            ok = meck:new(rabbit, [non_strict, no_link]),
            ok = meck:expect(
                rabbit, data_dir, 0, filename:join(?config(priv_dir, Config), "missing")
            ),
            try
                ?assertMatch(
                    {error, {tar_command_failed, _}}, rqm_snapshot:create_snapshot(tar, <<"/">>)
                ),
                %% The snapshot folder was made, so the root path matches.
                ?assert(filelib:is_dir(Root)),
                ?assertNot(filelib:is_file(filename:join(Root, Stamp)))
            after
                RootExisted orelse file:del_dir(Root)
            end
    end.

%% The queue's phase-one shovel exists; its cleanup reports how many times
%% the queue had been marked failed by then.
mock_one_running_shovel() ->
    ok = meck:expect(rabbit_runtime_parameters, lookup, fun
        (<<"/">>, <<"shovel">>, <<"migration_q_p1">>) -> [{value, running}];
        (<<"/">>, <<"shovel">>, _) -> not_found
    end),
    ok = meck:new(rqm_shovel, [no_link]),
    ok = meck:expect(rqm_shovel, stop_if_running, 2, ok),
    ok = meck:expect(rqm_shovel, cleanup, fun(_, _) ->
        {failed_before, meck:num_calls(rqm_db, update_queue_status_failed, '_')}
    end).

%% The rqm_shovel:cleanup/2 calls in the mock's history.
shovel_cleanups() ->
    [H || {_, {rqm_shovel, cleanup, _}, _} = H <- meck:history(rqm_shovel)].

%% The child process crashes in its status check, outside the try around its
%% migration steps. Its outer catch still reports the error, with its class
%% and stack.
crashed_child_reports_once_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([true, meck:raise(error, boom)])
    ),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertMatch([{error, Resource, {error, boom, _}}], run_worker(Resource)),
    ?assertEqual(1, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
    ?assertEqual(1, meck:num_calls(rqm_db, update_migration_rollback_pending, '_')).

%% The child is killed by an exit signal, which no try can catch, so it never
%% reports. The worker survives it, clears the queue's migration shovels,
%% which the child may have been running, marks the queue failed and reports
%% once (#168).
killed_child_reports_once_test(_Config) ->
    mock_worker_db(),
    Killer = spawn(fun() ->
        receive
            {child, CPid} -> exit(CPid, killed_by_test)
        after 5000 -> ok
        end
    end),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([
            true,
            meck:exec(fun(_, _) ->
                Killer ! {child, self()},
                timer:sleep(infinity)
            end)
        ])
    ),
    ok = meck:expect(rabbit_runtime_parameters, lookup, fun
        (<<"/">>, <<"shovel">>, <<"migration_q_p", _>>) -> [{value, running}];
        (<<"/">>, <<"shovel">>, _) -> not_found
    end),
    %% The first cleanup fails after taking its shovel's lock, as
    %% rabbitmq_shovel's can; the lock is released when the process clearing
    %% that shovel exits, so the other shovel is still cleared.
    ok = meck:new(rqm_shovel, [no_link]),
    ok = meck:expect(rqm_shovel, cleanup, fun
        (<<"migration_q_p1">> = Name, _) ->
            true = global:set_lock({dynamic_shovel, Name}, [node()]),
            exit(noproc);
        (Name, _) ->
            case global:set_lock({dynamic_shovel, Name}, [node()], 10) of
                true -> global:del_lock({dynamic_shovel, Name}, [node()]);
                false -> exit(lock_held)
            end
    end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{error, Resource, {exit, killed_by_test, []}}], run_worker(Resource)),
    ?assertMatch(
        [
            {_, {rqm_shovel, cleanup, [<<"migration_q_p1">>, <<"/">>]}, exit, noproc, _},
            {_, {rqm_shovel, cleanup, [<<"migration_q_p2">>, <<"/">>]}, true}
        ],
        meck:history(rqm_shovel)
    ),
    %% Neither shovel is cleared in the worker, which would keep a lock left
    %% held, and the worker waits for both clears.
    [Worker] = [P || {P, {rqm_db, update_queue_status_failed, _}, _} <- meck:history(rqm_db)],
    Cleaners = [element(1, H) || H <- meck:history(rqm_shovel)],
    ?assertNot(lists:member(Worker, Cleaners)),
    ?assertEqual([], [C || C <- Cleaners, is_process_alive(C)]),
    ?assertEqual(1, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
    ?assertEqual(1, meck:num_calls(rqm_db, update_migration_rollback_pending, '_')).

%% A shovel that takes too long to clear is left to finish rather than
%% killed, and the worker still clears the other shovel and reports.
slow_shovel_clear_is_not_killed_test(_Config) ->
    mock_worker_db(),
    Killer = spawn(fun() ->
        receive
            {child, CPid} -> exit(CPid, killed_by_test)
        after 5000 -> ok
        end
    end),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([
            true,
            meck:exec(fun(_, _) ->
                Killer ! {child, self()},
                timer:sleep(infinity)
            end)
        ])
    ),
    ok = meck:expect(rabbit_runtime_parameters, lookup, fun(<<"/">>, <<"shovel">>, _) ->
        [{value, running}]
    end),
    Self = self(),
    ok = meck:new(rqm_shovel, [no_link]),
    ok = meck:expect(rqm_shovel, cleanup, fun
        (<<"migration_q_p1">>, _) ->
            Self ! {clearing, self()},
            receive
                release -> Self ! cleared
            after 10000 -> ok
            end,
            ok;
        (_, _) ->
            ok
    end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{error, Resource, {exit, killed_by_test, []}}], run_worker(Resource)),
    ?assertMatch(
        [{_, {rqm_shovel, cleanup, [<<"migration_q_p2">>, <<"/">>]}, ok}],
        meck:history(rqm_shovel)
    ),
    Cleaner =
        receive
            {clearing, C} -> C
        after 5000 -> ct:fail(never_cleared)
        end,
    Cleaner ! release,
    receive
        cleared -> ok
    after 5000 -> ct:fail(clear_did_not_finish)
    end.

%% Only the shovels that exist are cleared.
killed_child_clears_existing_shovels_test(_Config) ->
    mock_worker_db(),
    Killer = spawn(fun() ->
        receive
            {child, CPid} -> exit(CPid, killed_by_test)
        after 5000 -> ok
        end
    end),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([
            true,
            meck:exec(fun(_, _) ->
                Killer ! {child, self()},
                timer:sleep(infinity)
            end)
        ])
    ),
    ok = meck:expect(rabbit_runtime_parameters, lookup, fun
        (<<"/">>, <<"shovel">>, <<"migration_q_p2">>) -> [{value, running}];
        (<<"/">>, <<"shovel">>, _) -> not_found
    end),
    ok = meck:new(rqm_shovel, [no_link]),
    ok = meck:expect(rqm_shovel, cleanup, 2, ok),
    ok = meck:expect(rqm_shovel, stop_if_running, 2, ok),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{error, Resource, {exit, killed_by_test, []}}], run_worker(Resource)),
    ?assertMatch(
        [{_, {rqm_shovel, cleanup, [<<"migration_q_p2">>, <<"/">>]}, ok}],
        shovel_cleanups()
    ).

%% The child does not outlive its worker.
child_stops_with_worker_test(_Config) ->
    mock_worker_db(),
    Self = self(),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([
            true,
            meck:exec(fun(_, _) ->
                Self ! {child, self()},
                timer:sleep(infinity)
            end)
        ])
    ),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Q = amqqueue:new(Resource, none, true, false, none, [], <<"/">>, #{}),
    Opts = #migration_opts{vhost = <<"/">>, migration_id = {erlang:system_time(), node()}},
    {ok, Gatherer} = rqm_gatherer:start_link(),
    ok = rqm_gatherer:fork(Gatherer),
    Worker = spawn(fun() -> rqm_worker:do_migration(Q, Gatherer, Opts) end),
    CPid =
        receive
            {child, C} -> C
        after 5000 ->
            exit(Worker, kill),
            ct:fail(child_never_started)
        end,
    MRef = erlang:monitor(process, CPid),
    exit(Worker, kill),
    receive
        {'DOWN', MRef, process, CPid, _} -> ok
    after 5000 ->
        exit(CPid, kill),
        ct:fail(child_outlived_worker)
    end.

%% Messages that are not the child's result do not extend the wait (#168).
other_messages_do_not_extend_wait_test(_Config) ->
    ok = meck:new(rqm_config, [passthrough, no_link]),
    ok = meck:expect(rqm_config, queue_migration_timeout_ms, fun() -> 200 end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Self = self(),
    {Waiter, WRef} = spawn_monitor(fun() ->
        Self ! {waited, rqm_worker:wait_for_migration(self(), make_ref(), Resource, 1)}
    end),
    Pinger = spawn(fun Ping() ->
        Waiter ! unrelated,
        timer:sleep(20),
        Ping()
    end),
    receive
        {waited, Result} ->
            exit(Pinger, kill),
            ?assertEqual({error, Resource, timeout}, Result);
        {'DOWN', WRef, process, Waiter, Why} ->
            exit(Pinger, kill),
            ct:fail({waiter_crashed, Why})
    after 2000 ->
        exit(Pinger, kill),
        exit(Waiter, kill),
        ct:fail(wait_was_extended)
    end.

%% A child that reports just as the worker's last wait runs out. Its result
%% is used, and nothing is left in the worker's mailbox: a pool worker stops
%% on any message it does not expect.
late_child_result_is_kept_test(_Config) ->
    Ref = make_ref(),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Self = self(),
    CPid = spawn_link(fun() ->
        Self ! {self(), Ref, {ok, Resource, "q"}},
        timer:sleep(infinity)
    end),
    wait_for_message_queue_len(1),
    ?assertEqual(
        {ok, Resource, "q"}, rqm_worker:stop_child(CPid, Ref, {error, Resource, timeout})
    ),
    ?assertNot(is_process_alive(CPid)),
    ?assertEqual({message_queue_len, 0}, erlang:process_info(self(), message_queue_len)).

%% Marking the queue failed can itself fail. The worker still reports the
%% original error once, and does not mark the queue a second time.
failed_status_write_reports_once_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(
        rqm_db,
        is_current_status,
        2,
        meck:seq([true, meck:exec(fun(_, _) -> timer:sleep(infinity) end)])
    ),
    ok = meck:expect(rqm_db, update_migration_rollback_pending, fun(_, _) -> {error, not_found} end),
    ok = meck:new(rqm_config, [passthrough, no_link]),
    ok = meck:expect(rqm_config, queue_migration_timeout_ms, fun() -> 100 end),
    ok = meck:expect(rqm_config, queue_migration_timeout_retries, fun() -> 1 end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{error, Resource, timeout}], run_worker(Resource)),
    ?assertEqual(1, meck:num_calls(rqm_db, update_queue_status_failed, '_')).

aborted_worker_reports_once_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(rqm_db, is_current_status, fun(_, in_progress) -> false end),
    ok = meck:expect(rqm_db, get_migration_status_value, fun(_) -> interrupted end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    ?assertEqual([{aborted, Resource, interrupted}], run_worker(Resource)),
    ?assertEqual(0, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
    %% Recorded by the worker too, since the migration can still fail after
    %% the interrupt, and the coordinator then does not record it (#542).
    ?assertEqual(1, meck:num_calls(rqm_db, skip_unstarted_queue, [Resource, '_', interrupted])).

%% A queue whose migration failed before it started is recorded skipped by
%% its worker, whether the migration is rollback_pending or failed, as after
%% a lost node (#542). A queue already ended is left alone, and a failure to
%% record it still reports the queue aborted.
unstarted_queue_skipped_after_failure_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(rqm_db, is_current_status, fun(_, in_progress) -> false end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Id = {erlang:system_time(), node()},
    ok = meck:expect(rqm_db, get_migration_status_value, fun(_) -> rollback_pending end),
    ?assertEqual([{aborted, Resource, rollback_pending}], run_worker(Resource, Id)),
    ok = meck:expect(rqm_db, get_migration_status_value, fun(_) -> failed end),
    ?assertEqual([{aborted, Resource, migration_stopped}], run_worker(Resource, Id)),
    ?assertEqual(
        [[Resource, Id, migration_failed], [Resource, Id, migration_failed]],
        skip_unstarted_calls()
    ),
    ok = meck:expect(rqm_db, skip_unstarted_queue, fun(_, _, _) -> {ok, not_pending} end),
    ?assertEqual([{aborted, Resource, migration_stopped}], run_worker(Resource, Id)),
    ok = meck:expect(rqm_db, skip_unstarted_queue, fun(_, _, _) -> {error, refused} end),
    ?assertEqual([{aborted, Resource, migration_stopped}], run_worker(Resource, Id)),
    ?assertEqual(0, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
    ?assertEqual(0, meck:num_calls(rqm_db, update_migration_rollback_pending, '_')).

%% A queue whose migration fails after its worker wrote it in_progress, but
%% before any work on it, is recorded skipped by the worker's child (#542).
started_queue_skipped_after_failure_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(rqm_db, is_current_status, 2, meck:seq([true, false])),
    ok = meck:expect(rqm_db, get_migration_status_value, fun(_) -> rollback_pending end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Id = {erlang:system_time(), node()},
    ?assertEqual([{aborted, Resource, rollback_pending}], run_worker(Resource, Id)),
    ?assertEqual([[Resource, Id, migration_failed]], skip_unstarted_calls()),
    ?assertEqual(0, meck:num_calls(rqm_db, update_queue_status_failed, '_')).

%% A dispatch whose gatherer the coordinator stopped, as after a lost node,
%% records the queues it had not handed to a worker, and still fails as
%% before (#542). While the migration is in_progress it records none.
dispatch_cut_short_records_rest_test(_Config) ->
    mock_worker_db(),
    ok = meck:expect(rqm_db, is_current_status, fun(_, in_progress) -> false end),
    ok = meck:expect(rqm_db, get_migration_status_value, fun(_) -> failed end),
    Id = {erlang:system_time(), node()},
    Opts = #migration_opts{vhost = <<"/">>, migration_id = Id},
    Resources = [rabbit_misc:r(<<"/">>, queue, N) || N <- [<<"a">>, <<"b">>]],
    Queues = [amqqueue:new(R, none, true, false, none, [], <<"/">>, #{}) || R <- Resources],
    {ok, Gatherer} = rqm_gatherer:start_link(),
    ok = rqm_gatherer:stop(Gatherer),
    ?assertExit(_, rqm_worker:process_queues_for_migration(Queues, Gatherer, Opts)),
    ?assertEqual([[R, Id, migration_failed] || R <- Resources], skip_unstarted_calls()),
    ok = meck:expect(rqm_db, is_current_status, fun(_, in_progress) -> true end),
    ?assertExit(_, rqm_worker:process_queues_for_migration(Queues, Gatherer, Opts)),
    ?assertEqual(2, length(skip_unstarted_calls())).

skip_unstarted_calls() ->
    [A || {_, {rqm_db, skip_unstarted_queue, A}, _} <- meck:history(rqm_db)].

wait_for_message_queue_len(N) ->
    case erlang:process_info(self(), message_queue_len) of
        {message_queue_len, N} ->
            ok;
        _ ->
            timer:sleep(10),
            wait_for_message_queue_len(N)
    end.

mock_worker_db() ->
    mock_worker_db([no_link]).

mock_worker_db(MeckOpts) ->
    ok = meck:new(rqm_db, MeckOpts),
    ok = meck:expect(rqm_db, is_current_status, fun(_, in_progress) -> true end),
    ok = meck:expect(rqm_db, store_original_queue_metadata, fun(_, _, _, _) -> {ok, stored} end),
    ok = meck:expect(rqm_db, get_message_count, fun(_) -> {ok, 0} end),
    ok = meck:expect(rqm_db, get_message_count, fun(_, _) -> {ok, 0} end),
    ok = meck:expect(rqm_db, update_queue_status_started, fun(R, M, N) ->
        {ok, #queue_migration_status{
            key = {R, M}, queue_resource = R, migration_id = M, total_messages = N
        }}
    end),
    ok = meck:expect(rqm_db, update_queue_status_failed, fun(_, _, _, _, _, _) -> {ok, failed} end),
    ok = meck:expect(rqm_db, update_migration_rollback_pending, fun(_, _) -> {ok, pending} end),
    ok = meck:expect(rqm_db, migration_mode, 1, safe),
    ok = meck:expect(rqm_db, skip_unstarted_queue, fun(_, _, _) -> {ok, skipped} end),
    ok = meck:expect(rqm_db, get_queue_status, fun(R, M) ->
        {ok, #queue_migration_status{
            key = {R, M}, queue_resource = R, migration_id = M, status = in_progress
        }}
    end),
    ok = meck:new(rabbit_binding, [non_strict, no_link]),
    ok = meck:expect(rabbit_binding, list_for_destination, fun(_) -> [] end),
    %% No migration shovel exists unless a test says otherwise, so that a
    %% clear makes no broker call that could outlive the test.
    ok = meck:new(rabbit_runtime_parameters, [non_strict, no_link]),
    ok = meck:expect(rabbit_runtime_parameters, lookup, 3, not_found),
    ok = meck:new(mirrored_supervisor, [no_link]),
    ok = meck:expect(mirrored_supervisor, which_children, 1, []).

%% Runs one queue's migration as a worker pool task would, and returns every
%% value the gatherer received, or fails if the gatherer never hears back.
run_worker(Resource) ->
    run_worker(Resource, {erlang:system_time(), node()}).

run_worker(Resource, MigrationId) ->
    Q = amqqueue:new(Resource, none, true, false, none, [], <<"/">>, #{}),
    Opts = #migration_opts{vhost = <<"/">>, migration_id = MigrationId},
    {ok, Gatherer} = rqm_gatherer:start_link(),
    ok = rqm_gatherer:fork(Gatherer),
    _ = spawn(fun() -> catch rqm_worker:do_migration(Q, Gatherer, Opts) end),
    Self = self(),
    Collector = spawn(fun() -> Self ! {gathered, collect_gathered(Gatherer, [])} end),
    receive
        {gathered, Values} -> Values
    after 5000 ->
        exit(Collector, kill),
        ct:fail(gatherer_never_finished)
    end.

collect_gathered(Gatherer, Acc) ->
    case rqm_gatherer:out(Gatherer) of
        empty -> lists:reverse(Acc);
        {value, V} -> collect_gathered(Gatherer, [V | Acc])
    end.

%% Starting a migration (#123)

%% A start while another migration holds the migration lock is refused with the
%% 400 reason HTTP_API.md documents, before any check runs. /check gives the
%% same reason (#280).
start_refused_while_migration_runs_test(_Config) ->
    mock_validation_chain(),
    Holder = hold_migration_lock(),
    try
        ?assertEqual({error, in_progress}, rqm_start:validate_and_start(#{vhost => <<"/">>})),
        Reason = <<
            "A migration is running, or another start is being checked. "
            "Wait for GET /api/queue-migration/status to report not_running "
            "before starting a migration."
        >>,
        ?assertEqual(Reason, rqm_checks_format:format_validation_error({error, in_progress})),
        ?assertMatch(
            #{status := failed, message := Reason},
            rqm_checks:check_migration_not_running_result()
        ),
        ?assertEqual(0, meck:num_calls(rqm_checks_cluster, check_shovel_plugin, 0))
    after
        exit(Holder, kill)
    end.

%% A stopped shovel supervisor stops the validation chain at its first step,
%% with the error the start endpoint's 400 formats (#136).
start_refused_while_shovel_supervisor_stopped_test(_Config) ->
    mock_validation_chain(),
    Error = {error, {shovel_supervisor_not_running, [{node(), stopped}]}},
    ok = meck:expect(rqm_checks_cluster, check_shovel_plugin, 0, Error),
    ?assertEqual(Error, rqm_start:validate_and_start(#{vhost => <<"/">>})),
    ?assertEqual(0, meck:num_calls(rqm_checks_cluster, check_khepri_disabled, 0)).

%% The checks run once per start. The start holds the migration lock while it
%% is checked, so no other migration or start can run meanwhile, and the
%% migration then holds it. (That the start keeps its hold until then needs a
%% second node to observe; migration_lets_start_go_holding_lock_test covers
%% the migration's side.)
start_holds_lock_until_migration_has_it_test(_Config) ->
    mock_validation_chain(),
    Self = self(),
    ok = meck:expect(rqm_checks_queue_set, check_eligible_queue_count, fun(Opts) ->
        Self !
            {during_checks, from_other_process(fun rqm_lock:status/0),
                from_other_process(fun() -> rqm_start:validate_and_start(#{vhost => <<"/">>}) end)},
        {ok, Opts}
    end),
    ok = mock_created_migration(),
    %% The migration's first step after its record; hold the migration there.
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    ok = meck:expect(rqm_gatherer, start_link, fun() ->
        Self ! {preparing, self()},
        receive
            stop -> error(stop_test_migration)
        end
    end),
    {ok, MigrationId} = rqm_start:validate_and_start(#{vhost => <<"/">>}),
    ?assert(meck:called(rqm_db, create_migration, [MigrationId, '_', '_', '_', '_', '_', safe])),
    Migration =
        receive
            {preparing, M} -> M
        after 10000 -> ct:fail(migration_not_started)
        end,
    try
        ?assertEqual({ok, in_progress}, from_other_process(fun rqm_lock:status/0)),
        receive
            {during_checks, Status, Start} ->
                ?assertEqual({ok, in_progress}, Status),
                ?assertEqual({error, in_progress}, Start)
        after 0 -> ct:fail(checks_not_run)
        end
    after
        stop_parked_migration(Migration)
    end,
    ?assertEqual(1, meck:num_calls(rqm_checks_cluster, check_shovel_plugin, 0)),
    ?assertEqual(1, meck:num_calls(rqm_checks_queue_set, check_eligible_queue_count, 1)),
    ?assertEqual(0, meck:num_calls(rqm_db, create_not_started_migration, '_')).

%% A migration that fails before it has a record never lets its start go.
%% The start is refused, rather than answered with an id that never gets a
%% status (#242).
start_refused_when_migration_fails_before_record_test(_Config) ->
    mock_validation_chain(),
    ok = mock_created_migration(),
    ok = meck:expect(rqm_db, create_migration, 7, meck:raise(exit, {aborted, test})),
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    Result = rqm_start:validate_and_start(#{vhost => <<"/">>}),
    ?assertMatch({error, {not_started, _}}, Result),
    ?assertEqual(1, meck:num_calls(rqm_db, create_migration, '_')),
    ?assertEqual(0, meck:num_calls(rqm_gatherer, start_link, 0)),
    ?assertEqual(
        <<"The migration failed before it started. See the broker logs, then start the migration again.">>,
        rqm_checks_format:format_validation_error(Result)
    ),
    %% The lock was released.
    ?assertEqual({ok, not_running}, from_other_process(fun rqm_lock:status/0)).

%% A status read holds the migration lock for a moment. A start whose first
%% attempt meets one still starts, rather than being refused.
start_waits_out_a_status_read_test(_Config) ->
    mock_validation_chain(),
    Self = self(),
    ok = mock_created_migration(),
    ok = meck:expect(rqm_db, create_migration, fun(Id, _, _, _, _, _, safe) ->
        Self ! {created, Id, self()},
        {ok, created}
    end),
    ok = mock_stopped_preparation(),
    Holder = hold_status_lock(),
    try
        %% Release the lock once the start is backing off after a refused attempt.
        _ = spawn(fun() ->
            ok = wait_until_backing_off(Self, 100),
            exit(Holder, kill)
        end),
        {ok, MigrationId} = rqm_start:validate_and_start(#{vhost => <<"/">>}),
        Migration =
            receive
                {created, MigrationId, M} -> M
            after 10000 -> ct:fail(start_did_not_take_lock)
            end,
        ?assertEqual(0, meck:num_calls(rqm_db, create_not_started_migration, '_')),
        %% Wait for the migration to end while the mocks are still loaded, so
        %% that it neither runs into the real modules nor keeps the lock for
        %% the next test (#318).
        stop_parked_migration(Migration)
    after
        exit(Holder, kill)
    end.

%% A migration that cannot take the lock records a failed migration under its
%% id, so that the id the start endpoint returned has a status, and lets the
%% start go.
migration_without_lock_recorded_not_started_test(_Config) ->
    ok = meck:new(rqm_db, [no_link]),
    ok = meck:expect(rqm_db, create_not_started_migration, 6, ok),
    Holder = hold_migration_lock(),
    Self = self(),
    MigrationId = {1, node()},
    Opts = #migration_opts{vhost = <<"/">>, migration_id = MigrationId},
    try
        ?assertEqual(
            {error, in_progress},
            rqm_start:run_validated_migration({rqm, make_ref()}, [node()], Opts, fun(Started) ->
                Self ! {let_go, Started}
            end)
        ),
        receive
            {let_go, Started} -> ?assertEqual(ok, Started)
        after 0 -> ct:fail(start_not_let_go)
        end,
        ?assert(
            meck:called(rqm_db, create_not_started_migration, [
                MigrationId, <<"/">>, false, undefined, '_', safe
            ])
        )
    after
        exit(Holder, kill)
    end.

%% A migration that cannot take the lock, and whose id already has a record,
%% refuses its start rather than answer with that other migration's id (#314).
migration_without_lock_with_taken_id_refused_test(_Config) ->
    ok = meck:new(rqm_db, [no_link]),
    ok = meck:expect(rqm_db, create_not_started_migration, 6, {error, exists}),
    Holder = hold_migration_lock(),
    Self = self(),
    MigrationId = {1, node()},
    Opts = #migration_opts{vhost = <<"/">>, migration_id = MigrationId},
    try
        ?assertEqual(
            {error, {migration_exists, MigrationId}},
            rqm_start:run_validated_migration({rqm, make_ref()}, [node()], Opts, fun(Started) ->
                Self ! {let_go, Started}
            end)
        ),
        receive
            {let_go, Started} ->
                ?assertEqual({error, {migration_exists, MigrationId}}, Started)
        after 0 -> ct:fail(start_not_let_go)
        end
    after
        exit(Holder, kill)
    end.

%% The migration lets its start go only once it holds the lock and has its
%% record, so that the lock is held throughout and the id has a status.
migration_lets_start_go_holding_lock_test(_Config) ->
    ok = mock_created_migration(),
    ok = mock_stopped_preparation(),
    Self = self(),
    MigrationId = {1, node()},
    Opts = #migration_opts{vhost = <<"/">>, migration_id = MigrationId},
    ?assertMatch(
        {error, {migration_failed, {error, stop_test_migration}}},
        rqm_start:run_validated_migration({rqm, make_ref()}, [node()], Opts, fun(Started) ->
            {Pid, MRef} = spawn_monitor(fun() -> exit({status, rqm_lock:status()}) end),
            receive
                {'DOWN', MRef, process, Pid, Reason} ->
                    Self !
                        {let_go, Started, Reason,
                            meck:called(rqm_db, create_migration, [
                                MigrationId, '_', '_', '_', '_', '_', safe
                            ])}
            end,
            ok
        end)
    ),
    receive
        {let_go, Started, Status, Created} ->
            ?assertEqual(ok, Started),
            ?assertEqual({status, {ok, in_progress}}, Status),
            ?assert(Created)
    after 0 -> ct:fail(start_not_let_go)
    end.

%% A migration whose id already has a record does not run. Its start is told
%% so, rather than being answered with the other migration's id (#212).
migration_with_taken_id_refused_test(_Config) ->
    ok = mock_created_migration(),
    ok = meck:expect(rqm_db, create_migration, 7, {error, exists}),
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    Self = self(),
    MigrationId = {1, node()},
    Opts = #migration_opts{vhost = <<"/">>, migration_id = MigrationId},
    ?assertEqual(
        {error, {migration_exists, MigrationId}},
        rqm_start:run_validated_migration({rqm, make_ref()}, [node()], Opts, fun(Started) ->
            Self ! {let_go, Started}
        end)
    ),
    receive
        {let_go, Started} -> ?assertEqual({error, {migration_exists, MigrationId}}, Started)
    after 0 -> ct:fail(start_not_let_go)
    end,
    ?assertEqual(0, meck:num_calls(rqm_gatherer, start_link, 0)),
    ?assertEqual(0, meck:num_calls(rqm_db, update_migration_failed, '_')),
    %% The lock was released.
    ?assertEqual({ok, not_running}, from_other_process(fun rqm_lock:status/0)),
    ?assertEqual(
        <<"Another migration already has this start's migration ID. Start the migration again.">>,
        rqm_checks_format:format_validation_error({error, {migration_exists, MigrationId}})
    ).

%% Two status reads that overlap both see that nothing runs, and neither
%% frees the other's hold (#213).
overlapping_status_reads_test(_Config) ->
    Holder = hold_status_lock(),
    try
        ?assertEqual({ok, not_running}, from_other_process(fun rqm_lock:status/0)),
        %% The holder's read still holds the lock.
        ?assertEqual(
            false,
            from_other_process(fun() -> global:set_lock({rqm, self()}, [node()], 0) end)
        )
    after
        exit(Holder, kill)
    end.

%% rqm:start/1 waits out a status read, as a validated start does (#213).
start_from_shell_waits_out_a_status_read_test(_Config) ->
    mock_validation_chain(),
    ok = mock_created_migration(),
    ok = mock_stopped_preparation(),
    Self = self(),
    Holder = hold_status_lock(),
    try
        _ = spawn(fun() ->
            ok = wait_until_backing_off(Self, 100),
            exit(Holder, kill)
        end),
        ?assertMatch(
            {error, {migration_failed, {error, stop_test_migration}}},
            rqm:start(#{vhost => <<"/">>})
        ),
        ?assertEqual(1, meck:num_calls(rqm_db, create_migration, 7))
    after
        exit(Holder, kill)
    end.

%% rqm:start/1 takes the migration lock before its checks, as a validated
%% start does, so no other migration can run while it is checked and make
%% its checks stale. While a migration holds the lock, it is refused without
%% being checked (#245).
start_from_shell_holds_lock_through_checks_test(_Config) ->
    mock_validation_chain(),
    Self = self(),
    ok = meck:expect(rqm_checks_queue_set, check_eligible_queue_count, fun(Opts) ->
        Self !
            {during_checks, from_other_process(fun rqm_lock:status/0),
                from_other_process(fun() -> rqm_start:validate_and_start(#{vhost => <<"/">>}) end)},
        {ok, Opts}
    end),
    ok = mock_created_migration(),
    ok = mock_stopped_preparation(),
    ?assertMatch(
        {error, {migration_failed, {error, stop_test_migration}}},
        rqm:start(#{vhost => <<"/">>})
    ),
    receive
        {during_checks, Status, Start} ->
            ?assertEqual({ok, in_progress}, Status),
            ?assertEqual({error, in_progress}, Start)
    after 0 -> ct:fail(checks_not_run)
    end,
    %% It checks for left-over migrations knowing it holds the lock (#246).
    ?assertEqual(1, meck:num_calls(rqm_checks_unresolved, check_no_rollback_pending, [true])),
    ?assertEqual({ok, not_running}, from_other_process(fun rqm_lock:status/0)),
    Holder = hold_migration_lock(),
    try
        ?assertEqual({error, in_progress}, rqm:start(#{vhost => <<"/">>})),
        ?assertEqual(1, meck:num_calls(rqm_checks_cluster, check_shovel_plugin, 0))
    after
        exit(Holder, kill)
    end.

%% A classic queue that does not answer is reported as reporting nothing,
%% rather than blocking the disk check, and with it every start (#213).
unanswered_queue_info_times_out_test(_Config) ->
    Self = self(),
    QPid = spawn(fun() ->
        receive
            Request -> Self ! {asked, Request}
        end,
        timer:sleep(infinity)
    end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Q = amqqueue:new(Resource, QPid, true, false, none, [], <<"/">>, #{}),
    try
        ?assertEqual(
            timeout,
            from_other_process(fun() ->
                rqm_checks_queue_set:queue_info(Q, [messages, message_bytes], 500)
            end)
        ),
        receive
            {asked, _} -> ok
        after 0 -> ct:fail(queue_not_asked)
        end
    after
        exit(QPid, kill)
    end.

%% The disk check refuses a start, naming the queue, when a queue does not
%% report its size, rather than counting it as empty (#213).
unanswered_queue_fails_disk_check_test(_Config) ->
    QPid = spawn(fun() -> timer:sleep(infinity) end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Q = amqqueue:new(Resource, QPid, true, false, none, [], <<"/">>, #{}),
    try
        ?assertEqual(
            {error, {queue_size_unknown, [{Resource, timeout}]}},
            from_other_process(fun() -> rqm_checks_resources:estimate_queues_disk_usage([Q], []) end)
        ),
        %% The production wording, with the 30 s call timeout (#317).
        ?assertEqual(
            <<
                "The disk space needed cannot be estimated. 1 queue(s) did not report their "
                "size within 30 seconds: queue 'q' in vhost '/'. Check that these queues are "
                "responsive before migration."
            >>,
            rqm_checks_format:format_validation_error(
                {error,
                    {insufficient_disk_space, #{
                        reason => queue_size_unknown,
                        queues => [{Resource, timeout}],
                        timeout_ms => 30000
                    }}}
            )
        )
    after
        exit(QPid, kill)
    end.

%% A classic queue whose process is gone, for example one deleted after the
%% queue list was read, is reported as unreachable rather than raising out
%% of the disk check (#254).
gone_queue_info_unreachable_test(_Config) ->
    Q = queue_with_pid(<<"q">>, dead_pid()),
    ?assertEqual(
        unreachable,
        from_other_process(fun() ->
            rqm_checks_queue_set:queue_info(Q, [messages, message_bytes], 500)
        end)
    ).

%% The disk check refuses a start, naming the queue, when a queue's process
%% is gone, instead of failing the request with a 500 (#254).
gone_queue_fails_disk_check_test(_Config) ->
    Q = queue_with_pid(<<"gone">>, dead_pid()),
    %% Looked up again, the queue still has the same process.
    ok = meck:new(rabbit_amqqueue, [passthrough, no_link]),
    ok = meck:expect(rabbit_amqqueue, lookup, fun(_) -> {ok, Q} end),
    ?assertEqual(
        {error, {queue_size_unknown, [{amqqueue:get_name(Q), unreachable}]}},
        from_other_process(fun() -> rqm_checks_resources:estimate_queues_disk_usage([Q], []) end)
    ).

%% A queue that cannot be asked because it was deleted after the queue list
%% was read counts as empty, and one that moved is asked again (#317).
deleted_or_moved_queue_read_again_test(_Config) ->
    Gone = queue_with_pid(<<"gone">>, dead_pid()),
    Answering = spawn(fun answer_queue_info/0),
    Moved = queue_with_pid(<<"moved">>, dead_pid()),
    ok = meck:new(rabbit_amqqueue, [passthrough, no_link]),
    ok = meck:expect(rabbit_amqqueue, lookup, fun
        (#resource{name = <<"gone">>}) -> {error, not_found};
        (#resource{name = <<"moved">>}) -> {ok, queue_with_pid(<<"moved">>, Answering)}
    end),
    try
        ?assertEqual(
            {ok, 0},
            from_other_process(fun() ->
                rqm_checks_resources:estimate_queues_disk_usage([Gone], [])
            end)
        ),
        ?assertMatch(
            {ok, Usage} when Usage > 0,
            from_other_process(fun() ->
                rqm_checks_resources:estimate_queues_disk_usage([Gone, Moved], [])
            end)
        )
    after
        exit(Answering, kill)
    end.

%% The refusal says which queues timed out and which could not be asked, and
%% names at most 20 of each, counting the rest (#317).
queue_size_refusal_by_cause_test(_Config) ->
    Names = [rabbit_misc:r(<<"/">>, queue, integer_to_binary(N)) || N <- lists:seq(1, 25)],
    Text = rqm_checks_format:format_validation_error(
        {error,
            {insufficient_disk_space, #{
                reason => queue_size_unknown,
                queues => [{rabbit_misc:r(<<"/">>, queue, <<"slow">>), timeout}] ++
                    [{N, unreachable} || N <- Names],
                timeout_ms => 30000
            }}}
    ),
    ?assertMatch(
        {match, _},
        re:run(Text, "1 queue\\(s\\) did not report their size within 30 seconds: queue 'slow'")
    ),
    ?assertMatch(
        {match, _},
        re:run(
            Text,
            "25 queue\\(s\\) could not be asked for their size, because their process or node "
            "is gone: queue '1' in vhost '/'"
        )
    ),
    ?assertMatch({match, _}, re:run(Text, "queue '20' in vhost '/' and 5 more")),
    ?assertEqual(nomatch, re:run(Text, "queue '21'")).

%% Queues that do not answer cost one call timeout in all, not one each, and
%% a queue that answers is still counted (#254). The result names the
%% unanswered queues in the order given.
disk_check_asks_queues_at_once_test(_Config) ->
    Hung = [spawn(fun() -> timer:sleep(infinity) end) || _ <- lists:seq(1, 4)],
    Answering = spawn(fun answer_queue_info/0),
    HungQueues = [
        queue_with_pid(integer_to_binary(N), Pid)
     || {N, Pid} <- lists:zip(lists:seq(1, 4), Hung)
    ],
    Queues = [queue_with_pid(<<"answers">>, Answering) | HungQueues],
    try
        Started = erlang:monotonic_time(millisecond),
        Result = from_other_process(fun() ->
            rqm_checks_resources:estimate_queues_disk_usage(Queues, [])
        end),
        Elapsed = erlang:monotonic_time(millisecond) - Started,
        ?assertEqual(
            {error, {queue_size_unknown, [{amqqueue:get_name(Q), timeout} || Q <- HungQueues]}},
            Result
        ),
        %% One at a time, four queues would take four 500 ms timeouts.
        ?assert(Elapsed < 1000, {elapsed_ms, Elapsed}),
        %% With only the answering queue, its size is counted.
        ?assertMatch(
            {ok, Usage} when Usage > 0,
            from_other_process(fun() ->
                rqm_checks_resources:estimate_queues_disk_usage(
                    [queue_with_pid(<<"answers">>, Answering)], []
                )
            end)
        )
    after
        [exit(Pid, kill) || Pid <- [Answering | Hung]]
    end.

%% An asker stuck outside the bounded classic queue call, here in
%% rabbit_amqqueue:info/2 for a queue of another type, counts as unanswered
%% once the check's deadline passes, and so does one that crashes (#254).
stuck_queue_size_asker_unanswered_test(_Config) ->
    ok = meck:new(rabbit_amqqueue, [passthrough, no_link]),
    ok = meck:expect(rabbit_amqqueue, info, fun(_, _) -> timer:sleep(infinity) end),
    Resource = rabbit_misc:r(<<"/">>, queue, <<"stuck">>),
    Q = amqqueue:new(
        Resource, none, true, false, none, [], <<"/">>, #{}, rabbit_quorum_queue
    ),
    ?assertEqual(
        {error, {queue_size_unknown, [{Resource, timeout}]}},
        from_other_process(fun() -> rqm_checks_resources:estimate_queues_disk_usage([Q], []) end)
    ),
    %% An asker that crashes there counts as unreachable.
    ok = meck:expect(rabbit_amqqueue, info, fun(_, _) -> exit(noproc) end),
    ?assertEqual(
        {error, {queue_size_unknown, [{Resource, unreachable}]}},
        from_other_process(fun() -> rqm_checks_resources:estimate_queues_disk_usage([Q], []) end)
    ).

queue_with_pid(Name, Pid) ->
    amqqueue:new(rabbit_misc:r(<<"/">>, queue, Name), Pid, true, false, none, [], <<"/">>, #{}).

dead_pid() ->
    {Pid, MRef} = spawn_monitor(fun() -> ok end),
    receive
        {'DOWN', MRef, process, Pid, _} -> Pid
    end.

%% Answers classic queue info calls as a queue with one message would.
answer_queue_info() ->
    receive
        {'$gen_call', From, {info, _Items}} ->
            gen:reply(From, {ok, [{messages, 1}, {message_bytes, 100}]}),
            answer_queue_info()
    end.

%% Answers classic queue info calls as a queue holding Bytes of messages.
answer_queue_size(Bytes) ->
    receive
        {'$gen_call', From, {info, _Items}} ->
            gen:reply(From, {ok, [{messages, 1}, {message_bytes, Bytes}]}),
            answer_queue_size(Bytes)
    end.

%% Holds the migration lock as a status read does, until killed.
hold_status_lock() ->
    Self = self(),
    Holder = spawn(fun() ->
        true = global:set_lock({rqm, status}, [node()], 0),
        Self ! {locked, self()},
        timer:sleep(infinity)
    end),
    receive
        {locked, Holder} -> Holder
    after 5000 -> ct:fail(lock_not_taken)
    end.

%% The migration's record is created, and its failures recorded, in a mock.
mock_created_migration() ->
    ok = meck:new(rqm_db, [no_link]),
    ok = meck:expect(rqm_db, create_not_started_migration, 6, ok),
    ok = meck:expect(rqm_db, create_migration, 7, {ok, created}),
    ok = meck:expect(rqm_db, update_migration_failed, 2, {ok, failed}).

%% The migration stops at its first step after its record.
mock_stopped_preparation() ->
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    ok = meck:expect(rqm_gatherer, start_link, fun() -> error(stop_test_migration) end).

%% A status read can hold the lock on a node the start did not lock. The
%% migration waits it out, rather than being recorded as not started.
migration_waits_out_a_status_read_test(_Config) ->
    ok = mock_created_migration(),
    ok = mock_stopped_preparation(),
    Self = self(),
    Opts = #migration_opts{vhost = <<"/">>, migration_id = {1, node()}},
    Holder = hold_status_lock(),
    try
        _ = spawn(fun() ->
            ok = wait_until_backing_off(Self, 100),
            exit(Holder, kill)
        end),
        ?assertMatch(
            {error, {migration_failed, {error, stop_test_migration}}},
            rqm_start:run_validated_migration({rqm, make_ref()}, [node()], Opts, fun(_) -> ok end)
        ),
        ?assertEqual(0, meck:num_calls(rqm_db, create_not_started_migration, '_'))
    after
        exit(Holder, kill)
    end.

from_other_process(Fun) ->
    {Pid, MRef} = spawn_monitor(fun() -> exit({result, Fun()}) end),
    receive
        {'DOWN', MRef, process, Pid, {result, Result}} -> Result;
        {'DOWN', MRef, process, Pid, Reason} -> ct:fail({crashed, Reason})
    after 10000 ->
        exit(Pid, kill),
        ct:fail(no_result)
    end.

%% Stops a migration parked in a mock and waits for it, so that it no longer
%% holds the migration lock.
stop_parked_migration(Pid) ->
    MRef = erlang:monitor(process, Pid),
    Pid ! stop,
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    after 5000 ->
        exit(Pid, kill),
        receive
            {'DOWN', MRef, process, Pid, _} -> ok
        end
    end.

%% Waits until Pid is in global's backoff after a refused set_lock attempt.
wait_until_backing_off(_Pid, 0) ->
    {error, not_backing_off};
wait_until_backing_off(Pid, Tries) ->
    case process_info(Pid, current_function) of
        {current_function, {global, random_sleep, 1}} ->
            ok;
        undefined ->
            {error, not_alive};
        _ ->
            timer:sleep(10),
            wait_until_backing_off(Pid, Tries - 1)
    end.

%% A queue_names entry that matches nothing is warned about once, for a start
%% that passes every check; a start refused by the check logs no warning for it.
unmatched_names_warned_only_for_a_start_that_passes_test(_Config) ->
    mock_classic_queues([scope_queue(<<"m.a">>, #{})]),
    Self = self(),
    ok = logger:add_primary_filter(
        unmatched_names_capture,
        {
            fun
                (#{msg := {_, Args}} = Event, Pid) ->
                    Pid ! {logged, Args},
                    Event;
                (Event, _) ->
                    Event
            end,
            Self
        }
    ),
    Opts = #migration_opts{vhost = <<"/">>, mode = migration},
    try
        ?assertMatch(
            {error, {no_matching_queues, _}},
            rqm_checks_queue_set:check_eligible_queue_count(Opts#migration_opts{
                queue_names = [<<"missing">>]
            })
        ),
        ?assertEqual([], logged_with(<<"missing">>)),
        ?assertMatch(
            {ok, _},
            rqm_checks_queue_set:check_eligible_queue_count(
                Opts#migration_opts{queue_names = [<<"m.a">>, <<"missing">>]}
            )
        ),
        ?assertEqual([[<<"missing">>]], logged_with(<<"missing">>))
    after
        logger:remove_primary_filter(unmatched_names_capture)
    end.

logged_with(Arg) ->
    receive
        {logged, Args} ->
            case lists:member(Arg, Args) of
                true -> [Args | logged_with(Arg)];
                false -> logged_with(Arg)
            end
    after 0 -> []
    end.

%% The snapshot dry run sends EC2 requests from every node, so it runs last:
%% a start any other step refuses must not send it (#124).
snapshot_dry_run_is_last_validation_step_test(_Config) ->
    mock_validation_chain(),
    NoQueues = {error, {no_eligible_queues, #{total => 0, unsuitable => 0}}},
    ok = meck:expect(rqm_checks_queue_set, check_eligible_queue_count, 1, NoQueues),
    ?assertEqual(NoQueues, rqm:validate_migration(#{vhost => <<"/">>})),
    ok = meck:expect(rqm_checks_cluster, check_cluster_partitions, 0, {error, nodes_down}),
    ?assertEqual({error, nodes_down}, rqm:validate_migration(#{vhost => <<"/">>})),
    ?assertEqual(0, meck:num_calls(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, 0)),
    %% Once every other step passes, the dry run decides.
    ok = meck:expect(rqm_checks_cluster, check_cluster_partitions, 0, {ok, [node()]}),
    ok = meck:expect(rqm_checks_queue_set, check_eligible_queue_count, fun(Opts) -> {ok, Opts} end),
    Refused = {error, {snapshot_not_permitted_on_nodes, [node()]}},
    ok = meck:expect(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, 0, Refused),
    ?assertEqual(Refused, rqm:validate_migration(#{vhost => <<"/">>})),
    ok = meck:expect(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, 0, ok),
    ?assertEqual(ok, rqm:validate_migration(#{vhost => <<"/">>})),
    ?assertEqual(2, meck:num_calls(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, 0)).

%% The snapshot-in-progress check also sends EC2 requests, so it runs with the
%% dry run, after every cheaper step (#235). A snapshot in progress refuses
%% the start before the dry run.
snapshot_in_progress_check_runs_after_cheap_steps_test(_Config) ->
    mock_validation_chain(),
    NoQueues = {error, {no_eligible_queues, #{total => 0, unsuitable => 0}}},
    ok = meck:expect(rqm_checks_queue_set, check_eligible_queue_count, 1, NoQueues),
    ?assertEqual(NoQueues, rqm:validate_migration(#{vhost => <<"/">>})),
    ok = meck:expect(rqm_checks_queue_set, check_eligible_queue_count, fun(Opts) -> {ok, Opts} end),
    ok = meck:expect(rqm_checks_cluster, check_cluster_partitions, 0, {error, partitions_detected}),
    ?assertEqual({error, partitions_detected}, rqm:validate_migration(#{vhost => <<"/">>})),
    ok = meck:expect(rqm_checks_cluster, check_cluster_partitions, 0, {ok, [node()]}),
    NotReady = {error, {plugin_not_ready_on_nodes, [{node(), starting}]}},
    ok = meck:expect(rqm_checks_plugin, check_plugin_ready_on_all_nodes, 0, NotReady),
    ?assertEqual(NotReady, rqm:validate_migration(#{vhost => <<"/">>})),
    ?assertEqual(0, meck:num_calls(rqm_checks_cluster, check_snapshot_not_in_progress, 0)),
    ok = meck:expect(rqm_checks_plugin, check_plugin_ready_on_all_nodes, 0, ok),
    InProgress = {error, {snapshot_in_progress, #{snapshot_id => "snap-1"}}},
    ok = meck:expect(rqm_checks_cluster, check_snapshot_not_in_progress, 0, InProgress),
    ?assertEqual(InProgress, rqm:validate_migration(#{vhost => <<"/">>})),
    ?assertEqual(0, meck:num_calls(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, 0)),
    ok = meck:expect(rqm_checks_cluster, check_snapshot_not_in_progress, 0, ok),
    ?assertEqual(ok, rqm:validate_migration(#{vhost => <<"/">>})),
    ?assertEqual(1, meck:num_calls(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, 0)).

%% A snapshot in progress on another node's data volume refuses the start,
%% naming that node, and a node that cannot be asked passes (#227). The other
%% node is a peer with a stand-in rqm_snapshot that reports a snapshot.
snapshot_in_progress_checked_on_every_node_test(_Config) ->
    {ok, Peer, Other} = peer:start_link(#{name => peer:random_name(rqm_snapshot_peer)}),
    try
        {ok, rqm_snapshot, Bin} = compile:forms(
            [
                {attribute, 1, module, rqm_snapshot},
                {attribute, 1, export, [{check_no_snapshots_in_progress, 0}]},
                {function, 1, check_no_snapshots_in_progress, 0, [
                    {clause, 1, [], [], [
                        erl_parse:abstract(
                            {error,
                                {snapshot_in_progress, #{
                                    volume_id => "vol-2",
                                    snapshot_id => "snap-2",
                                    state => "pending"
                                }}}
                        )
                    ]}
                ]}
            ],
            []
        ),
        {module, rqm_snapshot} = erpc:call(Other, code, load_binary, [
            rqm_snapshot, "rqm_snapshot.erl", Bin
        ]),
        ok = meck:new(rabbit_nodes, [no_link]),
        ok = meck:new(rqm_snapshot, [passthrough, no_link]),
        Self = self(),
        ok = meck:expect(rqm_snapshot, check_no_snapshots_in_progress, fun() ->
            Self ! {checked_locally, self()},
            ok
        end),
        [_, Host] = string:split(atom_to_list(node()), "@"),
        Absent = list_to_atom("rqm-absent@" ++ Host),
        ok = meck:expect(rabbit_nodes, list_running, fun() -> [node(), Absent, Other] end),
        ?assertEqual(
            {error,
                {snapshot_in_progress, #{
                    volume_id => "vol-2",
                    snapshot_id => "snap-2",
                    state => "pending",
                    node => Other
                }}},
            rqm_checks_cluster:check_snapshot_not_in_progress()
        ),
        %% This node is checked in the calling process, with no deadline.
        ?assertEqual({checked_locally, Self}, receive_checked_locally()),
        ok = meck:expect(rabbit_nodes, list_running, fun() -> [node(), Absent] end),
        ?assertEqual(ok, rqm_checks_cluster:check_snapshot_not_in_progress()),
        ?assertEqual({checked_locally, Self}, receive_checked_locally()),
        %% A snapshot in progress on this node's own volume refuses the start.
        ok = meck:expect(rqm_snapshot, check_no_snapshots_in_progress, 0, {
            error, {snapshot_in_progress, #{volume_id => "vol-1"}}
        }),
        ?assertEqual(
            {error, {snapshot_in_progress, #{volume_id => "vol-1", node => node()}}},
            rqm_checks_cluster:check_snapshot_not_in_progress()
        )
    after
        catch peer:stop(Peer)
    end.

receive_checked_locally() ->
    receive
        {checked_locally, Pid} -> {checked_locally, Pid}
    after 1000 -> not_checked_locally
    end.

%% The dry run can take up to 30 seconds and passes a node it cannot reach,
%% so the cluster is checked again after it: a node lost meanwhile refuses the
%% start, as when cluster_partitions ran after the dry run.
node_lost_during_dry_run_refuses_start_test(_Config) ->
    mock_validation_chain(),
    ok = meck:expect(
        rqm_checks_cluster,
        check_cluster_partitions,
        0,
        meck:seq([{ok, [node()]}, {error, nodes_down}])
    ),
    ?assertEqual({error, nodes_down}, rqm:validate_migration(#{vhost => <<"/">>})),
    ?assertEqual(1, meck:num_calls(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, 0)),
    ?assertEqual(2, meck:num_calls(rqm_checks_cluster, check_cluster_partitions, 0)).

%% A node restarted during the dry run can be up and connected with its
%% plugin not ready, so readiness is checked again with the cluster after it,
%% before preparation disconnects any client (#386).
plugin_not_ready_after_dry_run_refuses_start_test(_Config) ->
    mock_validation_chain(),
    NotReady = {error, {plugin_not_ready_on_nodes, [{node(), initializing}]}},
    ok = meck:expect(
        rqm_checks_plugin, check_plugin_ready_on_all_nodes, 0, meck:seq([ok, NotReady])
    ),
    ?assertEqual(NotReady, rqm:validate_migration(#{vhost => <<"/">>})),
    ?assertEqual(1, meck:num_calls(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, 0)),
    ?assertEqual(2, meck:num_calls(rqm_checks_plugin, check_plugin_ready_on_all_nodes, 0)).

%% While the plugin on this node is not ready, the rollback check, which
%% reads the plugin's tables, refuses the start with the readiness error
%% instead of raising (#387).
start_refused_while_local_plugin_not_ready_test(_Config) ->
    mock_validation_chain(),
    NotReady = {error, {plugin_not_ready_on_nodes, [{node(), failed}]}},
    ok = meck:expect(rqm_checks_unresolved, check_no_rollback_pending, 1, NotReady),
    ?assertEqual(NotReady, rqm:validate_migration(#{vhost => <<"/">>})),
    ?assertEqual(0, meck:num_calls(rqm_checks_cluster, check_relaxed_checks_setting, 0)).

%% Every check passes.
mock_validation_chain() ->
    ok = meck:new(rqm_checks, [passthrough, no_link]),
    ok = meck:new(rqm_checks_unresolved, [passthrough, no_link]),
    ok = meck:new(rqm_checks_plugin, [passthrough, no_link]),
    ok = meck:new(rqm_checks_resources, [passthrough, no_link]),
    ok = meck:new(rqm_checks_suitability, [passthrough, no_link]),
    ok = meck:new(rqm_checks_queue_set, [passthrough, no_link]),
    ok = meck:new(rqm_checks_cluster, [passthrough, no_link]),
    ok = meck:expect(rqm_checks_cluster, check_shovel_plugin, 0, ok),
    ok = meck:expect(rqm_checks_cluster, check_khepri_disabled, 0, ok),
    ok = meck:expect(rqm_checks_unresolved, check_no_rollback_pending, 1, ok),
    ok = meck:expect(rqm_checks_cluster, check_relaxed_checks_setting, 0, {ok, enabled}),
    ok = meck:expect(rqm_checks_queue_set, check_leader_balance, 2, {ok, balanced}),
    ok = meck:expect(rqm_checks_suitability, check_queue_synchronization, 2, ok),
    ok = meck:expect(rqm_checks_queue_set, vhost_queues, 1, []),
    ok = meck:expect(rqm_checks_suitability, queue_suitability, 3, {ok, []}),
    ok = meck:expect(rqm_checks_resources, check_disk_space, 5, {ok, sufficient}),
    ok = meck:expect(rqm_checks_resources, check_active_alarms, 0, ok),
    ok = meck:expect(rqm_checks_resources, check_memory_usage, 0, {ok, sufficient}),
    ok = meck:expect(rqm_checks_cluster, check_snapshot_not_in_progress, 0, ok),
    ok = meck:expect(rqm_checks_plugin, check_plugin_ready_on_all_nodes, 0, ok),
    ok = meck:expect(rqm_checks_cluster, check_snapshot_permitted_on_all_nodes, 0, ok),
    ok = meck:expect(rqm_checks_cluster, check_cluster_partitions, 0, {ok, [node()]}),
    ok = meck:expect(rqm_checks_queue_set, check_eligible_queue_count, fun(Opts) -> {ok, Opts} end).

%% The plugin's state on this node, as rqm_checks_plugin:local_plugin_status/0
%% reports it.
%% The shovel parameters in every vhost, on a cluster of this node alone with
%% no dynamic shovel running. Each is {VHost, Name, Definition}, or
%% {VHost, Name} for a migration shovel's own definition.
mock_migration_shovels(Shovels) ->
    [
        case catch meck:new(M, [passthrough, no_link]) of
            ok -> ok;
            {'EXIT', {{already_started, _}, _}} -> ok
        end
     || M <- [rabbit_runtime_parameters, rabbit_nodes, rqm_shovel]
    ],
    ok = meck:expect(rabbit_nodes, list_running, 0, [node()]),
    ok = meck:expect(rqm_shovel, running_dynamic_shovels, 0, {ok, []}),
    meck:expect(rabbit_runtime_parameters, list_component, fun(<<"shovel">>) ->
        [
            [{vhost, VHost}, {component, <<"shovel">>}, {name, Name}, {value, Value}]
         || Shovel <- Shovels,
            {VHost, Name, Value} <- [migration_shovel_parameter(Shovel)]
        ]
    end).

migration_shovel_parameter({VHost, Name, Value}) ->
    {VHost, Name, Value};
migration_shovel_parameter({VHost, <<"migration_", Rest/binary>> = Name}) ->
    Size = byte_size(Rest) - 3,
    <<Queue:Size/binary, Phase/binary>> = Rest,
    Tmp = <<"tmp_1700000000000_", Queue/binary>>,
    {Src, Dest} =
        case Phase of
            <<"_p1">> -> {Queue, Tmp};
            <<"_p2">> -> {Tmp, Queue}
        end,
    {VHost, Name, rqm_shovel:build_definition(Src, Dest, 0, VHost)}.

mock_local_plugin_status(Status) ->
    ok = meck:new(rqm_checks_plugin, [passthrough, no_link]),
    meck:expect(rqm_checks_plugin, local_plugin_status, 0, Status).

%% Holds the migration lock as a running migration does, until killed.
hold_migration_lock() ->
    Self = self(),
    Holder = spawn(fun() ->
        true = global:set_lock({rqm, self()}, [node()], 0),
        Self ! {locked, self()},
        timer:sleep(infinity)
    end),
    receive
        {locked, Holder} -> Holder
    after 5000 -> ct:fail(lock_not_taken)
    end.

%% Queue status records

%% Verification records the count that reached the quorum queue. Completing
%% the queue must keep it, not overwrite it with the total.
completed_queue_keeps_measured_count_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"measured">>),
    MigrationId = {erlang:system_time(), node()},
    {ok, _} = rqm_db:update_queue_status_started(Resource, MigrationId, 10),
    {ok, _} = rqm_db:update_queue_status_progress(Resource, MigrationId, 8),
    {ok, _} = rqm_db:update_queue_status_completed(Resource, MigrationId),
    {ok, Status} = rqm_db:get_queue_status(Resource, MigrationId),
    ?assertMatch(
        #queue_migration_status{status = completed, total_messages = 10, migrated_messages = 8},
        Status
    ),
    ?assertNotEqual(undefined, Status#queue_migration_status.completed_at).

completed_queue_keeps_rollback_metadata_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"metadata">>),
    MigrationId = {erlang:system_time(), node()},
    {ok, _} = rqm_db:update_queue_status_started(Resource, MigrationId, 0),
    Args = [{<<"x-queue-type">>, longstr, <<"classic">>}],
    {ok, _} = rqm_db:store_original_queue_metadata(Resource, MigrationId, Args, [binding]),
    {ok, _} = rqm_db:update_queue_status_completed(Resource, MigrationId),
    {ok, Status} = rqm_db:get_queue_status(Resource, MigrationId),
    ?assertMatch(
        #queue_migration_status{
            status = completed, original_queue_args = Args, original_bindings = [binding]
        },
        Status
    ).

completed_queue_without_record_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"no-record">>),
    MigrationId = {erlang:system_time(), node()},
    {ok, _} = rqm_db:update_queue_status_completed(Resource, MigrationId),
    ?assertMatch(
        {ok, #queue_migration_status{status = completed}},
        rqm_db:get_queue_status(Resource, MigrationId)
    ).

failed_queue_keeps_rollback_metadata_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"failed-metadata">>),
    MigrationId = {erlang:system_time(), node()},
    {ok, Started} = rqm_db:update_queue_status_started(Resource, MigrationId, 10),
    Args = [{<<"x-queue-type">>, longstr, <<"classic">>}],
    {ok, _} = rqm_db:store_original_queue_metadata(Resource, MigrationId, Args, [binding]),
    %% Verification recorded 4 messages before the queue failed. The caller
    %% passes the counts from before the queue started, which must not win.
    {ok, _} = rqm_db:update_queue_status_progress(Resource, MigrationId, 4),
    {ok, _} = rqm_db:update_queue_status_failed(
        Resource, MigrationId, undefined, 0, 0, {error, boom, []}
    ),
    {ok, Status} = rqm_db:get_queue_status(Resource, MigrationId),
    ?assertMatch(
        #queue_migration_status{
            status = failed,
            total_messages = 10,
            migrated_messages = 4,
            original_queue_args = Args,
            original_bindings = [binding]
        },
        Status
    ),
    %% A caller that does not know the start time keeps the recorded one.
    ?assertEqual(
        Started#queue_migration_status.started_at, Status#queue_migration_status.started_at
    ),
    ?assertNotEqual(undefined, Status#queue_migration_status.error).

failed_queue_without_record_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"failed-no-record">>),
    MigrationId = {erlang:system_time(), node()},
    {ok, _} = rqm_db:update_queue_status_failed(
        Resource, MigrationId, undefined, 5, 2, {error, boom, []}
    ),
    ?assertMatch(
        {ok, #queue_migration_status{
            status = failed, error = <<"error: boom">>, total_messages = 5, migrated_messages = 2
        }},
        rqm_db:get_queue_status(Resource, MigrationId)
    ).

%%--------------------------------------------------------------------
%% Migration record updates (#178)
%%--------------------------------------------------------------------

%% Whether every cluster node is up and connected, for the checks that report
%% a migration whose coordinator is gone.
cluster_healthy(Healthy) ->
    case catch meck:new(rqm_checks, [passthrough, no_link]) of
        ok -> ok;
        {'EXIT', {{already_started, _}, _}} -> ok
    end,
    Result =
        case Healthy of
            true -> {ok, [node()]};
            false -> {error, nodes_down}
        end,
    ok = meck:expect(rqm_checks_cluster, check_cluster_partitions, 0, Result).

new_migration(Name) ->
    Id = {Name, erlang:unique_integer([positive])},
    {ok, _} = rqm_db:create_migration(Id, <<"/">>, os:timestamp(), false, 0, undefined),
    Id.

%% A migration whose id has the production shape, so it can be formatted.
real_id_migration(Node) ->
    Id = {erlang:system_time(millisecond), Node},
    {ok, _} = rqm_db:create_migration(Id, <<"/">>, os:timestamp(), false, 0, undefined),
    Id.

migration_status(Id) ->
    {ok, #queue_migration{status = Status}} = rqm_db:get_migration(Id),
    Status.

%% The migration record, and the skipped records written before preparation,
%% are written in sync transactions, which return once every node with a
%% copy has logged them, so that every node's preparation snapshot holds them
%% (#548). A skipped record written later, as for an interrupt, need not wait.
migration_record_written_with_sync_writes_test(_Config) ->
    ok = meck:new(mnesia, [passthrough, no_link]),
    try
        Id = new_migration(sync_writes),
        Q1 = rabbit_misc:r(<<"/">>, queue, <<"skipped-1">>),
        Q2 = rabbit_misc:r(<<"/">>, queue, <<"skipped-2">>),
        ok = rqm_db:create_skipped_queue_statuses(Id, #{
            Q1 => [unsynchronized], Q2 => [message_ttl, queue_expires]
        }),
        ?assertEqual(2, meck:num_calls(mnesia, sync_transaction, '_', self())),
        ?assertEqual(0, meck:num_calls(mnesia, transaction, '_', self())),
        ?assertEqual(0, meck:num_calls(mnesia, dirty_write, '_', self())),
        ?assertMatch({ok, #queue_migration{status = in_progress}}, rqm_db:get_migration(Id)),
        ?assertMatch(
            [#queue_migration_status{status = skipped, error = [unsynchronized]}],
            mnesia:dirty_read(queue_migration_status, {Q1, Id})
        ),
        ?assertMatch(
            [#queue_migration_status{status = skipped, error = [message_ttl, queue_expires]}],
            mnesia:dirty_read(queue_migration_status, {Q2, Id})
        ),
        Q3 = rabbit_misc:r(<<"/">>, queue, <<"interrupted">>),
        {ok, _} = rqm_db:create_skipped_queue_status(Q3, Id, [interrupted]),
        ?assertEqual(2, meck:num_calls(mnesia, sync_transaction, '_', self())),
        ?assertEqual(1, meck:num_calls(mnesia, dirty_write, '_', self()))
    after
        meck:unload(mnesia)
    end.

%% A failed migration keeps its first failure's error while its queues go on
%% failing, including a lost node's, so that the record names the first
%% failure until the coordinator writes its own (#556).
rollback_pending_keeps_first_error_test(_Config) ->
    Id = new_migration(first_error),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"first">>),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"second">>),
    ?assertMatch(
        {ok, #queue_migration{status = rollback_pending, error = <<"first">>}},
        rqm_db:get_migration(Id)
    ),
    Lost = new_migration(lost_node_error),
    {ok, _} = rqm_db:update_migration_failed(Lost, <<"node lost">>),
    {ok, _} = rqm_db:update_migration_rollback_pending(Lost, <<"queue failed">>),
    ?assertMatch(
        {ok, #queue_migration{status = rollback_pending, error = <<"node lost">>}},
        rqm_db:get_migration(Lost)
    ),
    %% The coordinator's own write still replaces the kept error.
    {ok, _} = rqm_db:update_migration_failed(Id, <<"summary">>),
    ?assertMatch(
        {ok, #queue_migration{status = rollback_pending, error = <<"summary">>}},
        rqm_db:get_migration(Id)
    ).

%% A new migration never replaces the record of one with the same id (#212).
migration_record_keeps_existing_migration_test(_Config) ->
    Id = rqm_util:generate_migration_id(),
    {ok, _} = rqm_db:create_migration(Id, <<"a">>, os:timestamp(), false, 3, undefined),
    ?assertEqual(
        {error, exists},
        rqm_db:create_migration(Id, <<"b">>, os:timestamp(), true, 0, 5.0)
    ),
    ?assertMatch(
        {ok, #queue_migration{vhost = <<"a">>, skipped_queues = 3, tolerance = undefined}},
        rqm_db:get_migration(Id)
    ).

write_completed_queue_status(Id, N) ->
    ok = mnesia:dirty_write(#queue_migration_status{
        key = {rabbit_misc:r(<<"/">>, queue, integer_to_binary(N)), Id},
        migration_id = Id,
        status = completed
    }).

%% A start that never ran is recorded already failed, in one write. A
%% migration that already has a record under the id keeps it.
not_started_record_keeps_existing_migration_test(_Config) ->
    %% Ids the migration id clock cannot produce, so that no other test's
    %% record can share them.
    Running = {-erlang:unique_integer([positive]), node()},
    {ok, _} = rqm_db:create_migration(Running, <<"a">>, os:timestamp(), false, 3, undefined),
    ?assertEqual(
        {error, exists},
        rqm_db:create_not_started_migration(Running, <<"b">>, true, 5.0, <<"Not started">>)
    ),
    ?assertMatch(
        {ok, #queue_migration{vhost = <<"a">>, status = in_progress, skipped_queues = 3}},
        rqm_db:get_migration(Running)
    ),
    NotStarted = {-erlang:unique_integer([positive]), node()},
    ok = rqm_db:create_not_started_migration(NotStarted, <<"b">>, true, 5.0, <<"Not started">>),
    {ok, #queue_migration{completed_at = CompletedAt} = M} = rqm_db:get_migration(NotStarted),
    ?assertMatch(
        #queue_migration{
            vhost = <<"b">>,
            status = failed,
            error = <<"Not started">>,
            skip_unsuitable_queues = true,
            tolerance = 5.0
        },
        M
    ),
    ?assertNotEqual(undefined, CompletedAt).

%% Once a migration needs a rollback, nothing but the rollback's completion
%% may change its status.
rollback_pending_is_sticky_test(_Config) ->
    Id = new_migration(sticky),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
    {ok, _} = rqm_db:update_migration_completed(Id, completed),
    ?assertEqual(rollback_pending, migration_status(Id)),
    {ok, _} = rqm_db:update_migration_status(Id, interrupted),
    ?assertEqual(rollback_pending, migration_status(Id)),
    {ok, _} = rqm_db:update_migration_failed(Id, <<"crash">>),
    ?assertEqual(rollback_pending, migration_status(Id)),
    {ok, _} = rqm_db:update_migration_status(Id, in_progress),
    ?assertEqual(rollback_pending, migration_status(Id)),
    {ok, _} = rqm_db:update_migration_error(Id, <<"updated">>),
    {ok, #queue_migration{status = rollback_pending, error = <<"updated">>}} =
        rqm_db:get_migration(Id).

%% A queue its migration stopped before any work on it, pending or already
%% written in_progress, is recorded skipped and counted once; a queue that
%% ended or has no record is left as it is (#542). The migration stays
%% rollback_pending.
skip_unstarted_queue_test(_Config) ->
    Id = new_migration(skip_unstarted),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
    Pending = rabbit_misc:r(<<"/">>, queue, <<"pending">>),
    Done = rabbit_misc:r(<<"/">>, queue, <<"done">>),
    Missing = rabbit_misc:r(<<"/">>, queue, <<"missing">>),
    Started = rabbit_misc:r(<<"/">>, queue, <<"started">>),
    ok = mnesia:dirty_write(#queue_migration_status{
        key = {Pending, Id}, queue_resource = Pending, migration_id = Id, status = pending
    }),
    ok = mnesia:dirty_write(#queue_migration_status{
        key = {Started, Id}, queue_resource = Started, migration_id = Id, status = in_progress
    }),
    ?assertEqual({ok, skipped}, rqm_db:skip_unstarted_queue(Started, Id, interrupted)),
    [#queue_migration_status{status = skipped, error = [interrupted]}] =
        mnesia:dirty_read(queue_migration_status, {Started, Id}),
    ok = mnesia:dirty_write(#queue_migration_status{
        key = {Done, Id}, queue_resource = Done, migration_id = Id, status = completed
    }),
    ?assertEqual({ok, skipped}, rqm_db:skip_unstarted_queue(Pending, Id, migration_failed)),
    ?assertEqual({ok, not_pending}, rqm_db:skip_unstarted_queue(Pending, Id, migration_failed)),
    ?assertEqual({ok, not_pending}, rqm_db:skip_unstarted_queue(Done, Id, migration_failed)),
    ?assertEqual({ok, not_pending}, rqm_db:skip_unstarted_queue(Missing, Id, migration_failed)),
    [#queue_migration_status{status = skipped, error = [migration_failed], completed_at = At}] =
        mnesia:dirty_read(queue_migration_status, {Pending, Id}),
    ?assertNotEqual(undefined, At),
    [#queue_migration_status{status = completed}] =
        mnesia:dirty_read(queue_migration_status, {Done, Id}),
    ?assertEqual([], mnesia:dirty_read(queue_migration_status, {Missing, Id})),
    {ok, #queue_migration{status = rollback_pending, skipped_queues = 2}} =
        rqm_db:get_migration(Id).

%% The interrupt endpoint's transition: only an in_progress migration is
%% interrupted, a repeat changes nothing, and any other status is a conflict
%% that leaves the migration as it was.
interrupt_transition_test(_Config) ->
    Id = new_migration(interrupt),
    ?assertMatch(
        {ok, changed, #queue_migration{status = interrupted}},
        rqm_db:transition_migration_status(Id, [in_progress], interrupted)
    ),
    ?assertMatch(
        {ok, unchanged, #queue_migration{status = interrupted}},
        rqm_db:transition_migration_status(Id, [in_progress], interrupted)
    ),
    Done = new_migration(interrupt_done),
    {ok, _} = rqm_db:update_migration_completed(Done, completed),
    ?assertEqual(
        {error, {conflict, completed}},
        rqm_db:transition_migration_status(Done, [in_progress], interrupted)
    ),
    ?assertEqual(completed, migration_status(Done)),
    Pending = new_migration(interrupt_pending),
    {ok, _} = rqm_db:update_migration_rollback_pending(Pending, <<"q1 failed">>),
    ?assertEqual(
        {error, {conflict, rollback_pending}},
        rqm_db:transition_migration_status(Pending, [in_progress], interrupted)
    ),
    ?assertEqual(rollback_pending, migration_status(Pending)).

%% The status endpoint's transition: only a rollback_pending migration is
%% marked rollback_completed, and a repeat keeps the first completion time.
rollback_completed_transition_test(_Config) ->
    Running = new_migration(mark_running),
    ?assertEqual(
        {error, {conflict, in_progress}},
        rqm_db:transition_migration_status(Running, [rollback_pending], rollback_completed)
    ),
    ?assertEqual(in_progress, migration_status(Running)),
    Id = new_migration(mark_pending),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
    {ok, changed, #queue_migration{status = rollback_completed, rollback_completed_at = At}} =
        rqm_db:transition_migration_status(Id, [rollback_pending], rollback_completed),
    ?assertNotEqual(undefined, At),
    ?assertMatch(
        {ok, unchanged, #queue_migration{rollback_completed_at = At}},
        rqm_db:transition_migration_status(Id, [rollback_pending], rollback_completed)
    ),
    {ok, #queue_migration{rollback_completed_at = At}} = rqm_db:get_migration(Id).

transition_of_missing_migration_test(_Config) ->
    ?assertEqual(
        {error, not_found},
        rqm_db:transition_migration_status({missing, 1}, [in_progress], interrupted)
    ),
    %% Only a status that ends the rollback may replace rollback_pending.
    ?assertError(
        {badmatch, false},
        rqm_db:transition_migration_status({missing, 1}, [rollback_pending], interrupted)
    ).

%% An administrator can end a pending rollback without restoring: only from
%% rollback_pending, and the status then stays rollback_skipped.
rollback_skipped_ends_rollback_pending_test(_Config) ->
    Running = new_migration(skip_running),
    ?assertEqual(
        {error, {conflict, in_progress}},
        rqm_db:transition_migration_status(Running, [rollback_pending], rollback_skipped)
    ),
    Id = new_migration(skip_pending),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
    ?assertMatch(
        {ok, changed, #queue_migration{status = rollback_skipped}},
        rqm_db:transition_migration_status(Id, [rollback_pending], rollback_skipped)
    ),
    ?assertMatch(
        {ok, unchanged, _},
        rqm_db:transition_migration_status(Id, [rollback_pending], rollback_skipped)
    ),
    %% rollback_skipped is not sticky: a queue that fails afterwards, which
    %% needs a coordinator that died without finishing the migration, makes the
    %% migration rollback_pending again, since the skip predates that failure.
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q2 failed">>),
    ?assertEqual(rollback_pending, migration_status(Id)),
    %% keep_rollback_pending/2 lets rollback_skipped replace rollback_pending.
    Other = new_migration(skip_update),
    {ok, _} = rqm_db:update_migration_rollback_pending(Other, <<"q1 failed">>),
    {ok, _} = rqm_db:update_migration_status(Other, rollback_skipped),
    ?assertEqual(rollback_skipped, migration_status(Other)).

%% A start is refused while any migration is rollback_pending, and allowed
%% again once that migration's rollback is completed or skipped.
rollback_pending_blocks_start_test(_Config) ->
    ok = mock_local_plugin_status(ready),
    ok = mock_migration_shovels([]),
    {atomic, ok} = mnesia:clear_table(queue_migration),
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending()),
    Restored = new_migration(blocks_restored),
    {ok, _} = rqm_db:update_migration_rollback_pending(Restored, <<"q1 failed">>),
    ?assertEqual(
        {error, {rollback_pending, [{Restored, <<"/">>, false}]}},
        rqm_checks_unresolved:check_no_rollback_pending()
    ),
    {ok, changed, _} =
        rqm_db:transition_migration_status(Restored, [rollback_pending], rollback_completed),
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending()),
    %% Every rollback_pending migration is listed, most recent first, as an
    %% upgraded cluster can hold several.
    Older = new_migration(blocks_older),
    {ok, _} = rqm_db:update_migration_rollback_pending(Older, <<"q2 failed">>),
    timer:sleep(2),
    Kept = new_migration(blocks_kept),
    {ok, _} = rqm_db:update_migration_rollback_pending(Kept, <<"q3 failed">>),
    ?assertEqual(
        {error, {rollback_pending, [{Kept, <<"/">>, false}, {Older, <<"/">>, false}]}},
        rqm_checks_unresolved:check_no_rollback_pending()
    ),
    [
        {ok, changed, _} = rqm_db:transition_migration_status(
            M, [rollback_pending], rollback_skipped
        )
     || M <- [Kept, Older]
    ],
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending()).

%% A migration left in_progress while no migration runs lost its coordinator.
%% A start, which holds the migration lock while it is checked, is refused
%% and told which; /check, which does not hold it, reports it only while no
%% migration runs. Rollback_pending migrations are reported first (#246).
orphaned_in_progress_blocks_start_test(_Config) ->
    ok = mock_local_plugin_status(ready),
    ok = mock_migration_shovels([]),
    {atomic, ok} = mnesia:clear_table(queue_migration),
    ok = meck:new(rqm_lock, [passthrough, no_link]),
    ok = meck:expect(rqm_lock, status, 0, {ok, not_running}),
    cluster_healthy(true),
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending(true)),
    %% An interrupt the coordinator finished is not left over.
    Finished = new_migration(finished),
    {ok, _} = rqm_db:update_migration_completed(Finished, interrupted),
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending(true)),
    Orphaned = new_migration(orphaned),
    Orphans = {error, {orphaned_in_progress, [{Orphaned, <<"/">>, false}]}},
    ?assertEqual(Orphans, rqm_checks_unresolved:check_no_rollback_pending(true)),
    ?assertEqual(Orphans, rqm_checks_unresolved:check_no_rollback_pending()),
    %% While a node is down or partitioned, the coordinator may be running on
    %% the other side.
    cluster_healthy(false),
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending(true)),
    cluster_healthy(true),
    %% So is one interrupted before its coordinator finished it.
    {ok, _} = rqm_db:update_migration_status(Orphaned, interrupted),
    ?assertEqual(Orphans, rqm_checks_unresolved:check_no_rollback_pending(true)),
    {ok, _} = rqm_db:update_migration_status(Orphaned, in_progress),
    %% While a migration runs, /check cannot tell its record from a left-over one.
    ok = meck:expect(rqm_lock, status, 0, {ok, in_progress}),
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending()),
    ?assertEqual(Orphans, rqm_checks_unresolved:check_no_rollback_pending(true)),
    Pending = new_migration(pending_too),
    {ok, _} = rqm_db:update_migration_rollback_pending(Pending, <<"q1 failed">>),
    ?assertEqual(
        {error, {rollback_pending, [{Pending, <<"/">>, false}]}},
        rqm_checks_unresolved:check_no_rollback_pending(true)
    ),
    [
        {ok, changed, _} = rqm_db:transition_migration_status(
            M, [rollback_pending, in_progress], rollback_skipped
        )
     || M <- [Pending, Orphaned]
    ],
    [
        {ok, changed, _} = rqm_db:transition_migration_status(
            M, [interrupted], rollback_completed
        )
     || M <- [Finished]
    ],
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending(true)),
    Message = rqm_checks_format:format_validation_error(
        {error, {orphaned_in_progress, [{{1700000000000, 'rabbit@node1'}, <<"orders">>, true}]}}
    ),
    Has = fun(Part) -> binary:match(Message, Part) =/= nomatch end,
    ?assert(Has(<<"1 earlier migration(s) did not finish, because their coordinator stopped">>)),
    ?assert(Has(<<"orders">>)),
    ?assert(Has(<<"mark each one rollback_skipped">>)),
    ?assert(Has(<<"restore the cluster from its snapshots">>)).

%% Once a lost coordinator's migration is marked, its tasks on other nodes and
%% its shovels can still be going on, so a start is refused until they end
%% (#293). Only shovels a migration made count: named, and for parameters
%% defined, as a migration names and defines them.
earlier_migration_work_blocks_start_test(_Config) ->
    ok = mock_local_plugin_status(ready),
    {atomic, ok} = mnesia:clear_table(queue_migration),
    ok = meck:new(rqm_lock, [passthrough, no_link]),
    ok = meck:expect(rqm_lock, status, 0, {ok, not_running}),
    cluster_healthy(true),
    ok = mock_migration_shovels([
        {<<"orders">>, <<"migration_q1_p1">>},
        {<<"/">>, <<"migration_q2_p2">>},
        %% Named like migration shovels, but the user's own.
        {<<"/">>, <<"migration_q3">>, []},
        {<<"/">>, <<"my_shovel_p1">>, []},
        {<<"/">>, <<"migration_q4_p1">>, #{
            <<"src-queue">> => <<"q4">>, <<"dest-queue">> => <<"elsewhere">>
        }},
        {<<"/">>, <<"migration_q5_p2">>, #{
            <<"src-queue">> => <<"tmp_x_q5">>, <<"dest-queue">> => <<"q5">>
        }}
    ]),
    ok = meck:new(rqm_listener_guard, [passthrough, no_link]),
    ok = meck:expect(rqm_listener_guard, has_work, 0, false),
    Shovels = [{<<"/">>, <<"migration_q2_p2">>}, {<<"orders">>, <<"migration_q1_p1">>}],
    ?assertEqual(
        {error, {earlier_migration_work, #{nodes => [], shovels => Shovels}}},
        rqm_checks_unresolved:check_no_rollback_pending(true)
    ),
    %% A migration shovel still running after its parameter was deleted
    %% (#214), but not one whose parameter is the user's own.
    ok = mock_migration_shovels([{<<"/">>, <<"migration_q4_p1">>, []}]),
    ok = meck:expect(
        rqm_shovel,
        running_dynamic_shovels,
        0,
        {ok, [{<<"/">>, <<"migration_q4_p1">>}, {<<"/">>, <<"migration_q6_p2">>}]}
    ),
    ?assertEqual(
        {error,
            {earlier_migration_work, #{nodes => [], shovels => [{<<"/">>, <<"migration_q6_p2">>}]}}},
        rqm_checks_unresolved:check_no_rollback_pending(true)
    ),
    ok = mock_migration_shovels([]),
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending(true)),
    %% A node whose guard does not answer may have work.
    ok = meck:expect(rqm_listener_guard, has_work, fun() -> error(busy) end),
    ?assertEqual(
        {error, {earlier_migration_work, #{nodes => [node()], shovels => []}}},
        rqm_checks_unresolved:check_no_rollback_pending(true)
    ),
    ok = meck:expect(rqm_listener_guard, has_work, 0, true),
    Tasks = {error, {earlier_migration_work, #{nodes => [node()], shovels => []}}},
    ?assertEqual(Tasks, rqm_checks_unresolved:check_no_rollback_pending(true)),
    ?assertEqual(Tasks, rqm_checks_unresolved:check_no_rollback_pending()),
    %% While a node is down or partitioned, the coordinator may be running on
    %% the other side.
    cluster_healthy(false),
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending(true)),
    cluster_healthy(true),
    %% While a migration runs, /check cannot tell its work from a left-over one.
    ok = meck:expect(rqm_lock, status, 0, {ok, in_progress}),
    ?assertEqual(ok, rqm_checks_unresolved:check_no_rollback_pending()),
    ?assertEqual(Tasks, rqm_checks_unresolved:check_no_rollback_pending(true)),
    %% An unmarked orphan is reported first.
    Orphaned = new_migration(orphaned_with_work),
    ?assertEqual(
        {error, {orphaned_in_progress, [{Orphaned, <<"/">>, false}]}},
        rqm_checks_unresolved:check_no_rollback_pending(true)
    ),
    Message = rqm_checks_format:format_validation_error(
        {error,
            {earlier_migration_work, #{
                nodes => ['rabbit@node2'], shovels => [{<<"orders">>, <<"migration_q1_p1">>}]
            }}}
    ),
    Has = fun(Part) -> binary:match(Message, Part) =/= nomatch end,
    ?assert(Has(<<"migration tasks are still running, or did not answer, on rabbit@node2">>)),
    ?assert(Has(<<"migration_q1_p1 in vhost orders">>)),
    ?assert(Has(<<"Coordinator Stopped">>)).

%% A start goes through the real check: orphans refuse it, newest first, the
%% lock is released, and the 400 lists their ids in that order (#294).
orphans_refuse_start_through_chain_test(_Config) ->
    mock_validation_chain(),
    ok = meck:expect(rqm_checks_plugin, local_plugin_status, 0, ready),
    ok = meck:expect(rqm_checks_unresolved, check_no_rollback_pending, fun(LockHeld) ->
        meck:passthrough([LockHeld])
    end),
    {atomic, ok} = mnesia:clear_table(queue_migration),
    Older = real_id_migration('older@host'),
    timer:sleep(1100),
    Newer = real_id_migration('newer@host'),
    ?assertEqual(
        {error, {orphaned_in_progress, [{Newer, <<"/">>, false}, {Older, <<"/">>, false}]}},
        rqm_start:validate_and_start(#{vhost => <<"/">>})
    ),
    ?assertNot(rqm_lock:migration_running()),
    ok = meck:new(cowboy_req, [passthrough, no_link]),
    ok = meck:expect(cowboy_req, reply, fun(Code, _Headers, Req) -> Req#{test_code => Code} end),
    {stop, Req, {start, context}} =
        rqm_mgmt:start_validated_migration(#{}, #{}, {start, context}),
    ?assertEqual(400, maps:get(test_code, Req)),
    #{<<"orphaned_migration_ids">> := Ids} =
        rabbit_json:decode(iolist_to_binary(maps:get(resp_body, Req))),
    ?assertEqual([rqm_util:format_migration_id(Id) || Id <- [Newer, Older]], Ids).

%% The details read whether orphans can be detected before the record, so a
%% migration that ends in between is not shown orphaned, and the list shows
%% which are (#294).
orphaned_detail_reads_status_first_test(_Config) ->
    ok = meck:new(rqm_lock, [passthrough, no_link]),
    Id = real_id_migration('ends@host'),
    ok = meck:expect(rqm_lock, status, 0, {ok, in_progress}),
    cluster_healthy(true),
    ok = meck:new(rqm_db, [passthrough, no_link]),
    ok = meck:expect(rqm_db, get_queue_migration_status, fun(MigrationId) ->
        %% The migration ends just after the status is read.
        ok = meck:expect(rqm_lock, status, 0, {ok, not_running}),
        meck:passthrough([MigrationId])
    end),
    Context = #context{impl = {migration_id, Id}},
    {Json, _, _} = rqm_mgmt:to_json(req, {status_detail, Context}),
    ?assertMatch(
        #{<<"migration">> := #{<<"orphaned">> := false}}, rabbit_json:decode(Json)
    ),
    ok = meck:expect(rqm_lock, status, 0, {ok, not_running}),
    {ListJson, _, _} = rqm_mgmt:to_json(req, {status_list, #context{}}),
    #{<<"migrations">> := Listed} = rabbit_json:decode(ListJson),
    ?assertMatch(
        [#{<<"orphaned">> := true}],
        [M || #{<<"id">> := MId} = M <- Listed, MId =:= rqm_util:format_migration_id(Id)]
    ).

%% A migration's details say whether it is left in_progress with no
%% migration running, so the page offers Skip rather than waiting (#246).
orphaned_migration_detail_test(_Config) ->
    ok = meck:new(rqm_lock, [passthrough, no_link]),
    Id = real_id_migration('detail@host'),
    Detail = fun() ->
        Context = #context{impl = {migration_id, Id}},
        {Json, _, _} = rqm_mgmt:to_json(req, {status_detail, Context}),
        maps:get(<<"migration">>, rabbit_json:decode(Json))
    end,
    ok = meck:expect(rqm_lock, status, 0, {ok, not_running}),
    cluster_healthy(true),
    ?assertMatch(#{<<"status">> := <<"in_progress">>, <<"orphaned">> := true}, Detail()),
    ok = meck:expect(rqm_lock, status, 0, {ok, in_progress}),
    ?assertMatch(#{<<"orphaned">> := false}, Detail()),
    ok = meck:expect(rqm_lock, status, 0, {ok, not_running}),
    cluster_healthy(false),
    ?assertMatch(#{<<"orphaned">> := false}, Detail()),
    cluster_healthy(true),
    {ok, _} = rqm_db:update_migration_status(Id, interrupted),
    ?assertMatch(#{<<"status">> := <<"interrupted">>, <<"orphaned">> := true}, Detail()),
    {ok, _} = rqm_db:update_migration_completed(Id, interrupted),
    ?assertMatch(#{<<"orphaned">> := false}, Detail()),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
    ?assertMatch(#{<<"status">> := <<"rollback_pending">>, <<"orphaned">> := false}, Detail()).

%% The status endpoint's handler: each body's 200, repeat and 409 replies.
status_endpoint_marks_rollback_test(_Config) ->
    ok = meck:new(cowboy_req, [passthrough, no_link]),
    ok = meck:expect(cowboy_req, read_body, fun(#{body := B} = R) -> {ok, B, R} end),
    ok = meck:expect(cowboy_req, set_resp_body, fun(B, R) -> R#{resp => B} end),
    ok = meck:expect(cowboy_req, reply, fun(Code, _Headers, R) -> R#{code => Code} end),
    ok = meck:new(rqm_lock, [passthrough, no_link]),
    ok = meck:expect(rqm_lock, migration_running, 0, false),
    cluster_healthy(true),
    Post = fun(Id, Status) ->
        Req = #{body => rabbit_json:encode(#{status => Status})},
        Reply =
            case rqm_mgmt:accept_status_update(rqm_util:format_migration_id(Id), Req, {s, ctx}) of
                {true, #{resp := Body}, _} -> {200, Body};
                {stop, #{code := Code, resp := Body}, _} -> {Code, Body}
            end,
        {element(1, Reply), rabbit_json:decode(element(2, Reply))}
    end,
    Pending = fun(Name) ->
        Id = {erlang:system_time(millisecond), list_to_atom(Name ++ "@host")},
        {ok, _} = rqm_db:create_migration(Id, <<"/">>, os:timestamp(), false, 0, undefined),
        {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
        Id
    end,
    Skip = Pending("skip"),
    ?assertMatch({200, #{<<"updated">> := true}}, Post(Skip, <<"rollback_skipped">>)),
    ?assertMatch({200, #{<<"updated">> := false}}, Post(Skip, <<"rollback_skipped">>)),
    ?assertEqual(rollback_skipped, migration_status(Skip)),
    ?assertMatch(
        {409, #{<<"error">> := <<"conflict">>, <<"status">> := <<"rollback_skipped">>}},
        Post(Skip, <<"rollback_completed">>)
    ),
    Done = Pending("done"),
    ?assertMatch({200, #{<<"updated">> := true}}, Post(Done, <<"rollback_completed">>)),
    ?assertMatch(
        {409, #{<<"status">> := <<"rollback_completed">>}}, Post(Done, <<"rollback_skipped">>)
    ),
    %% A record restored from a snapshot is in_progress, and can be marked
    %% rolled back.
    Restored = {erlang:system_time(millisecond), 'restored@host'},
    {ok, _} = rqm_db:create_migration(Restored, <<"/">>, os:timestamp(), false, 0, undefined),
    ?assertMatch({200, #{<<"updated">> := true}}, Post(Restored, <<"rollback_completed">>)),
    %% One left in_progress or interrupted while no migration runs can have
    %% its rollback skipped (#246).
    Orphaned = {erlang:system_time(millisecond), 'orphaned@host'},
    {ok, _} = rqm_db:create_migration(Orphaned, <<"/">>, os:timestamp(), false, 0, undefined),
    %% Not while a node is down or partitioned: the coordinator may be running
    %% on the other side.
    cluster_healthy(false),
    {409, #{<<"reason">> := DownReason}} = Post(Orphaned, <<"rollback_skipped">>),
    ?assertNotEqual(nomatch, binary:match(DownReason, <<"not every cluster node">>)),
    ?assertEqual(in_progress, migration_status(Orphaned)),
    cluster_healthy(true),
    ?assertMatch({200, #{<<"updated">> := true}}, Post(Orphaned, <<"rollback_skipped">>)),
    ?assertEqual(rollback_skipped, migration_status(Orphaned)),
    Interrupted = {erlang:system_time(millisecond), 'interrupted@host'},
    {ok, _} = rqm_db:create_migration(Interrupted, <<"/">>, os:timestamp(), false, 0, undefined),
    {ok, _} = rqm_db:update_migration_status(Interrupted, interrupted),
    ?assertMatch({200, #{<<"updated">> := true}}, Post(Interrupted, <<"rollback_skipped">>)),
    %% One whose coordinator finished its interrupt keeps its outcome (#294).
    Finished = {erlang:system_time(millisecond), 'finished@host'},
    {ok, _} = rqm_db:create_migration(Finished, <<"/">>, os:timestamp(), false, 0, undefined),
    {ok, _} = rqm_db:update_migration_completed(Finished, interrupted),
    {409, #{<<"status">> := <<"interrupted">>, <<"reason">> := FinishedReason}} =
        Post(Finished, <<"rollback_skipped">>),
    ?assertNotEqual(nomatch, binary:match(FinishedReason, <<"finished the interrupt">>)),
    ?assertEqual(interrupted, migration_status(Finished)),
    ?assertMatch({200, #{<<"updated">> := true}}, Post(Finished, <<"rollback_completed">>)),
    Completed = {erlang:system_time(millisecond), 'completed@host'},
    {ok, _} = rqm_db:create_migration(Completed, <<"/">>, os:timestamp(), false, 0, undefined),
    {ok, _} = rqm_db:update_migration_status(Completed, completed),
    {409, #{<<"reason">> := CompletedReason}} = Post(Completed, <<"rollback_skipped">>),
    ?assertEqual(
        <<
            "The migration is completed. Only a migration that is rollback_pending, in_progress "
            "or interrupted, a failed unsafe migration, or one an earlier plugin version left "
            "unfinished and this version marked failed, can be marked rollback_skipped."
        >>,
        CompletedReason
    ),
    %% While a migration runs, nothing is marked.
    ok = meck:expect(rqm_lock, migration_running, 0, true),
    Running = Pending("running"),
    {409, #{<<"reason">> := Reason}} = Post(Running, <<"rollback_skipped">>),
    ?assertNotEqual(nomatch, binary:match(Reason, <<"A migration is running">>)),
    ?assertMatch({409, _}, Post(Running, <<"rollback_completed">>)),
    ?assertEqual(rollback_pending, migration_status(Running)),
    ?assertMatch({400, _}, Post(Running, <<"interrupted">>)).

%% rqm:mark_rollback_completed/1, for rabbitmqctl eval, applies the same rule
%% as the status endpoint and takes the id as the HTTP API returns it.
mark_rollback_completed_test(_Config) ->
    ok = mock_local_plugin_status(ready),
    ok = meck:new(rqm_lock, [passthrough, no_link]),
    ok = meck:expect(rqm_lock, migration_running, 0, false),
    Mark = fun(Id) -> rqm:mark_rollback_completed(rqm_util:format_migration_id(Id)) end,
    Pending = real_id_migration('mark_pending@host'),
    {ok, _} = rqm_db:update_migration_rollback_pending(Pending, <<"q1 failed">>),
    ?assertEqual({ok, changed}, Mark(Pending)),
    ?assertEqual(rollback_completed, migration_status(Pending)),
    ?assertEqual({ok, unchanged}, Mark(Pending)),
    ?assertEqual(rollback_completed, migration_status(Pending)),
    %% A record restored from a snapshot is in_progress.
    InProgress = real_id_migration('mark_in_progress@host'),
    ?assertEqual({ok, changed}, Mark(InProgress)),
    ?assertEqual(rollback_completed, migration_status(InProgress)),
    Interrupted = real_id_migration('mark_interrupted@host'),
    {ok, _} = rqm_db:update_migration_status(Interrupted, interrupted),
    ?assertEqual({ok, changed}, Mark(Interrupted)),
    ?assertEqual(rollback_completed, migration_status(Interrupted)),
    Completed = real_id_migration('mark_completed@host'),
    {ok, _} = rqm_db:update_migration_status(Completed, completed),
    ?assertEqual({error, {conflict, completed}}, Mark(Completed)),
    ?assertEqual(completed, migration_status(Completed)),
    Failed = real_id_migration('mark_failed@host'),
    {ok, _} = rqm_db:update_migration_status(Failed, failed),
    ?assertEqual({error, {conflict, failed}}, Mark(Failed)),
    ?assertEqual(failed, migration_status(Failed)),
    Unknown = {erlang:system_time(millisecond), 'mark_unknown@host'},
    ?assertEqual({error, not_found}, Mark(Unknown)),
    ?assertEqual({error, invalid_migration_id}, rqm:mark_rollback_completed(<<"not-an-id">>)),
    %% While a migration runs, nothing is marked.
    ok = meck:expect(rqm_lock, migration_running, 0, true),
    Running = real_id_migration('mark_running@host'),
    {ok, _} = rqm_db:update_migration_rollback_pending(Running, <<"q1 failed">>),
    ?assertEqual({error, {conflict, rollback_pending}}, Mark(Running)),
    ?assertEqual(rollback_pending, migration_status(Running)).

%% The start's 400 and /check name the migration whose rollback is pending.
%% Each is named by vhost and start time as well as id, and a restore is
%% suggested only for a migration that recorded snapshots.
rollback_pending_error_names_migration_test(_Config) ->
    Id = {1700000000000, 'rabbit@node1'},
    Message = rqm_checks_format:format_validation_error(
        {error, {rollback_pending, [{Id, <<"orders">>, true}]}}
    ),
    Has = fun(M, Part) -> binary:match(M, Part) =/= nomatch end,
    ?assert(Has(Message, rqm_util:format_migration_id(Id))),
    ?assert(Has(Message, <<"orders (2023-11-14 22:13:20) on rabbit@node1">>)),
    ?assert(Has(Message, <<"1 earlier migration(s)">>)),
    ?assert(Has(Message, <<"rollback_skipped">>)),
    ?assert(Has(Message, <<"rollback_completed">>)),
    NoSnapshots = rqm_checks_format:format_validation_error(
        {error, {rollback_pending, [{Id, <<"orders">>, false}]}}
    ),
    ?assert(Has(NoSnapshots, <<"rollback_skipped">>)),
    ?assert(Has(NoSnapshots, <<"no snapshots">>)),
    ?assertNot(Has(NoSnapshots, <<"restore">>)).

%% The advice follows each migration's recorded snapshots, not the current
%% snapshot mode: a migration that ran in mode none gets no restore advice in
%% mode ebs, and one with an EBS snapshot does.
%% While the plugin on this node is not ready, its tables may not be loaded,
%% so mark_rollback_completed/1 changes nothing and says why (#400).
mark_rollback_completed_while_not_ready_test(_Config) ->
    ok = mock_local_plugin_status(initializing),
    Pending = real_id_migration('mark_not_ready@host'),
    {ok, _} = rqm_db:update_migration_rollback_pending(Pending, <<"q1 failed">>),
    ?assertEqual(
        {error, {plugin_not_ready, initializing}},
        rqm:mark_rollback_completed(rqm_util:format_migration_id(Pending))
    ),
    ?assertEqual(rollback_pending, migration_status(Pending)),
    ?assertEqual({error, invalid_migration_id}, rqm:mark_rollback_completed(<<"not-an-id">>)).

%% The rollback check reports a plugin that is not ready on this node rather
%% than reading tables that may not be loaded (#387).
no_rollback_pending_while_not_ready_test(_Config) ->
    {atomic, ok} = mnesia:clear_table(queue_migration),
    ok = mock_local_plugin_status(failed),
    Pending = new_migration(not_ready_pending),
    {ok, _} = rqm_db:update_migration_rollback_pending(Pending, <<"q1 failed">>),
    NotReady = {error, {plugin_not_ready_on_nodes, [{node(), failed}]}},
    ?assertEqual(NotReady, rqm_checks_unresolved:check_no_rollback_pending()),
    ?assertEqual(NotReady, rqm_checks_unresolved:check_no_rollback_pending(true)).

rollback_pending_advice_follows_recorded_snapshots_test(_Config) ->
    ok = mock_local_plugin_status(ready),
    {atomic, ok} = mnesia:clear_table(queue_migration),
    application:set_env(rabbitmq_queue_migration, snapshot_mode, ebs),
    Has = fun(M, Part) -> binary:match(M, Part) =/= nomatch end,
    try
        None = real_id_migration('ran_in_none@host'),
        {ok, _} = rqm_db:update_migration_snapshots(None, [
            {node(), <<"none">>, "none", <<>>}
        ]),
        {ok, _} = rqm_db:update_migration_rollback_pending(None, <<"q1 failed">>),
        NoSnapshots = rqm_checks_unresolved:check_no_rollback_pending(),
        ?assertEqual({error, {rollback_pending, [{None, <<"/">>, false}]}}, NoSnapshots),
        ?assertNot(Has(rqm_checks_format:format_validation_error(NoSnapshots), <<"restore">>)),
        {ok, changed, _} =
            rqm_db:transition_migration_status(None, [rollback_pending], rollback_skipped),
        Ebs = real_id_migration('ran_in_ebs@host'),
        {ok, _} = rqm_db:update_migration_snapshots(Ebs, [
            {node(), <<"snap-1">>, <<"vol-1">>, <<"i-1">>}
        ]),
        {ok, _} = rqm_db:update_migration_rollback_pending(Ebs, <<"q1 failed">>),
        WithSnapshots = rqm_checks_unresolved:check_no_rollback_pending(),
        ?assertEqual({error, {rollback_pending, [{Ebs, <<"/">>, true}]}}, WithSnapshots),
        ?assert(Has(rqm_checks_format:format_validation_error(WithSnapshots), <<"restore">>))
    after
        application:unset_env(rabbitmq_queue_migration, snapshot_mode)
    end.

%% A start is refused while a migration is rollback_pending: the chain runs
%% the check after khepri_disabled and stops there.
start_refused_while_rollback_pending_test(_Config) ->
    mock_validation_chain(),
    Pending = {rollback_pending, [{{1, node()}, <<"/">>, true}]},
    ok = meck:expect(rqm_checks_unresolved, check_no_rollback_pending, 1, {error, Pending}),
    ?assertEqual({error, Pending}, rqm_start:validate_and_start(#{vhost => <<"/">>})),
    ?assertEqual(1, meck:num_calls(rqm_checks_cluster, check_khepri_disabled, 0)),
    %% The start holds the migration lock while it is checked.
    ?assertEqual(1, meck:num_calls(rqm_checks_unresolved, check_no_rollback_pending, [true])),
    ?assertEqual(0, meck:num_calls(rqm_checks_cluster, check_relaxed_checks_setting, 0)).

rollback_completed_after_pending_test(_Config) ->
    Id = new_migration(rollback_completed),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
    {ok, _} = rqm_db:update_migration_status(Id, rollback_completed),
    ?assertEqual(rollback_completed, migration_status(Id)).

%% A count update that runs while another writer holds the record must wait
%% for it, then keep that writer's change.
count_update_waits_for_other_writer_test(_Config) ->
    Id = new_migration(waits),
    write_completed_queue_status(Id, 1),
    Self = self(),
    Writer = spawn_link(fun() ->
        {atomic, ok} = mnesia:transaction(fun() ->
            [M] = mnesia:read(queue_migration, Id, write),
            Self ! locked,
            receive
                go -> ok
            end,
            mnesia:write(M#queue_migration{status = rollback_pending})
        end),
        Self ! {done, writer}
    end),
    receive
        locked -> ok
    end,
    spawn_link(fun() ->
        {ok, 1} = rqm_db:update_migration_completed_count(Id),
        Self ! {done, counter}
    end),
    timer:sleep(200),
    Writer ! go,
    [
        receive
            {done, Who} -> ok
        end
     || Who <- [writer, counter]
    ],
    {ok, M} = rqm_db:get_migration(Id),
    ?assertEqual(rollback_pending, M#queue_migration.status),
    ?assertEqual(1, M#queue_migration.completed_queues).

snapshots_update_keeps_status_test(_Config) ->
    Id = new_migration(snapshots),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
    {ok, _} = rqm_db:update_migration_snapshots(Id, [snap]),
    {ok, M} = rqm_db:get_migration(Id),
    ?assertEqual(rollback_pending, M#queue_migration.status),
    ?assertEqual([snap], M#queue_migration.snapshots).

%% A migration that ends rollback_pending must come back from
%% start_with_lock/3 as an error, not crash its exception handler (#127).
rollback_pending_failure_returns_error_test(_Config) ->
    Id = {erlang:system_time(), node()},
    Errors = [{error, rabbit_misc:r(<<"/">>, queue, <<"q1">>), {error, boom, []}}],
    Failure = {migration_failed_rollback_pending, {errors, Errors}},
    %% Preparation starts by starting a gatherer. Fail there the way a failed
    %% queue does: mark the migration rollback_pending, then raise.
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    ok = meck:expect(rqm_gatherer, start_link, fun() ->
        {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
        error(Failure)
    end),
    Opts0 = eligible_count_opts(undefined, []),
    Opts = Opts0#migration_opts{mode = migration, migration_id = Id},
    ?assertEqual({error, {error, Failure}}, rqm_start:start_with_lock({?MODULE, self()}, [], Opts)),
    {ok, M} = rqm_db:get_migration(Id),
    ?assertEqual(rollback_pending, M#queue_migration.status),
    %% The handler recorded the formatted error.
    ?assertMatch(
        <<"Migration failed: 1 error(s), 0 aborted. First error: ", _/binary>>,
        M#queue_migration.error
    ).

%% A queue over its quorum queue's length limit once preparation has closed
%% client connections fails the migration before any queue work (#436).
over_limit_after_preparation_fails_migration_test(_Config) ->
    set_test_policies([ha_test_policy()], []),
    Queue = counted_queue(<<"q1">>, [{<<"x-max-length">>, long, 5}], 6, 10),
    mock_classic_queues([Queue]),
    %% Preparation starts one gatherer, and the queue work two more.
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    Id = {erlang:system_time(), node()},
    Opts0 = eligible_count_opts(undefined, []),
    Opts = Opts0#migration_opts{mode = migration, migration_id = Id},
    ?assertMatch(
        {error, {error, {queues_over_quorum_length_limit, [_], []}}},
        rqm_start:start_with_lock({?MODULE, self()}, [], Opts)
    ),
    ?assertEqual(1, meck:num_calls(rqm_gatherer, start_link, [])),
    {ok, M} = rqm_db:get_migration(Id),
    ?assertEqual(failed, M#queue_migration.status),
    ?assertEqual(
        <<
            "Once client connections were closed, 1 queue(s) hold more messages than their "
            "quorum queue's length limit: queue 'q1' in vhost '/'. No queue was migrated. "
            "Run the compatibility check, then start the migration again."
        >>,
        M#queue_migration.error
    ).

%% A queue with a limit that does not report its count after preparation fails
%% the migration too: no later check asks it.
unanswered_after_preparation_fails_migration_test(_Config) ->
    set_test_policies([ha_test_policy()], []),
    Hung = spawn_link(fun() -> timer:sleep(infinity) end),
    Queue = amqqueue:set_pid(limited_queue(<<"q1">>, [{<<"x-max-length">>, long, 5}]), Hung),
    mock_classic_queues([Queue]),
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    Id = {erlang:system_time(), node()},
    Opts0 = eligible_count_opts(undefined, []),
    Opts = Opts0#migration_opts{mode = migration, migration_id = Id},
    ?assertMatch(
        {error, {error, {queues_over_quorum_length_limit, [], [_]}}},
        rqm_start:start_with_lock({?MODULE, self()}, [], Opts)
    ),
    ?assertEqual(1, meck:num_calls(rqm_gatherer, start_link, [])),
    {ok, M} = rqm_db:get_migration(Id),
    ?assertEqual(failed, M#queue_migration.status),
    ?assertEqual(
        <<
            "Once client connections were closed, 1 queue(s) with a quorum queue length limit "
            "did not report their message count: queue 'q1' in vhost '/'. No queue was "
            "migrated. Run the compatibility check, then start the migration again."
        >>,
        M#queue_migration.error
    ),
    unlink(Hung),
    exit(Hung, kill).

%% A queue deleted since the queues were read is not migrated, so it does not
%% fail the migration.
deleted_queue_after_preparation_passes_test(_Config) ->
    set_test_policies([ha_test_policy()], []),
    Queue = amqqueue:set_pid(
        limited_queue(<<"q1">>, [{<<"x-max-length">>, long, 5}]), dead_pid()
    ),
    mock_classic_queues([Queue]),
    ok = meck:new(rabbit_amqqueue, [passthrough, no_link]),
    ok = meck:expect(rabbit_amqqueue, lookup, fun(_) -> {error, not_found} end),
    %% Stop at the queue work's first gatherer.
    Starts = counters:new(1, []),
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    ok = meck:expect(rqm_gatherer, start_link, fun() ->
        ok = counters:add(Starts, 1, 1),
        case counters:get(Starts, 1) of
            1 -> meck:passthrough([]);
            _ -> {error, queue_work_reached}
        end
    end),
    Id = {erlang:system_time(), node()},
    Opts0 = eligible_count_opts(undefined, []),
    Opts = Opts0#migration_opts{mode = migration, migration_id = Id},
    ?assertMatch(
        {error, {error, {badmatch, {error, queue_work_reached}}}},
        rqm_start:start_with_lock({?MODULE, self()}, [], Opts)
    ).

%% A queue name need not be valid UTF-8, and its status record outlives the
%% queue, so the status of its migration must still encode (#131). Valid
%% UTF-8 names are kept as they are.
status_json_converts_latin1_queue_name_test(_Config) ->
    lists:foreach(
        fun({Name, Expected}) ->
            QueueStatus = #queue_migration_status{
                queue_resource = #resource{virtual_host = <<"/">>, kind = queue, name = Name},
                total_messages = 0,
                migrated_messages = 0,
                status = completed
            },
            #{<<"resource">> := Resource} =
                rabbit_json:decode(
                    rabbit_json:encode(rqm_mgmt_json:queue_status_to_json(QueueStatus))
                ),
            ?assertEqual(#{<<"vhost">> => <<"/">>, <<"name">> => Expected}, Resource)
        end,
        [
            {<<"caf", 16#E9>>, <<"caf\x{E9}"/utf8>>},
            {<<"caf\x{E9}"/utf8>>, <<"caf\x{E9}"/utf8>>},
            {<<"\x{6CE8}\x{6587}"/utf8>>, <<"\x{6CE8}\x{6587}"/utf8>>}
        ]
    ).

%% rqm:get_rollback_pending_migration_json/0 returns the JSON binary itself,
%% which external callers depend on (#251).
rollback_pending_json_is_bare_binary_test(_Config) ->
    Id = rqm_util:generate_migration_id(),
    {ok, _} = rqm_db:create_migration(Id, <<"/">>, os:timestamp(), false, 0, undefined),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
    Json = rqm:get_rollback_pending_migration_json(),
    ?assertMatch(<<_/binary>>, Json),
    ExpectedId = rqm_util:format_migration_id(Id),
    ?assertMatch(
        #{<<"id">> := ExpectedId, <<"status">> := <<"rollback_pending">>},
        rabbit_json:decode(Json)
    ).

%% Records written by 1.0.0 and 1.0.1 store each snapshot as
%% {Node, SnapshotId, VolumeId}, with no instance ID (#129).
old_snapshot_record_json_test(_Config) ->
    Id = rqm_util:generate_migration_id(),
    {ok, _} = rqm_db:create_migration(Id, <<"/">>, os:timestamp(), false, 0, undefined),
    {ok, _} = rqm_db:update_migration_snapshots(Id, [{node(), <<"snap-1">>, <<"vol-1">>}]),
    {ok, Migration} = rqm_db:update_migration_rollback_pending(Id, <<"q1 failed">>),
    %% The status detail and rollback-pending endpoints both encode this.
    Json = rabbit_json:decode(
        rabbit_json:encode(rqm_mgmt_json:migration_to_json_detail(Migration))
    ),
    ?assertEqual(
        [
            #{
                <<"node">> => atom_to_binary(node()),
                <<"snapshot_id">> => <<"snap-1">>,
                <<"volume_id">> => <<"vol-1">>,
                <<"instance_id">> => null
            }
        ],
        maps:get(<<"snapshots">>, Json)
    ).

%% A queue's stored error must keep UTF-8 names in its reason intact (#126).
%% Names outside Latin-1 also need the node's printable range to be unicode
%% (+pc unicode), which RabbitMQ sets by default but this test node does not.
failed_queue_error_keeps_unicode_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"failed-unicode">>),
    MigrationId = rqm_util:generate_migration_id(),
    {ok, _} = rqm_db:update_queue_status_failed(
        Resource, MigrationId, undefined, 0, 0, {error, {badmatch, <<"caf\x{E9}"/utf8>>}, []}
    ),
    {ok, #queue_migration_status{error = Error}} = rqm_db:get_queue_status(Resource, MigrationId),
    ?assertEqual(<<"error: {badmatch,<<\"caf\x{E9}\"/utf8>>}"/utf8>>, Error).

%% The other recorded errors print their details with ~tp, as the one above
%% does (#334).
timeout_error_keeps_unicode_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"timeout-unicode">>),
    MigrationId = rqm_util:generate_migration_id(),
    {ok, _} = rqm_db:update_queue_status_failed(
        Resource, MigrationId, undefined, 0, 0, {timeout, <<"caf\x{E9}"/utf8>>}
    ),
    {ok, #queue_migration_status{error = Error}} = rqm_db:get_queue_status(Resource, MigrationId),
    ?assertEqual(<<"Timeout: <<\"caf\x{E9}\"/utf8>>"/utf8>>, Error).

%% A shovel timeout, recorded as the child records any failure, is stored as
%% a readable message that names the expected count (#261).
shovel_timeout_error_message_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"shovel-timeout">>),
    MigrationId = rqm_util:generate_migration_id(),
    Counts = #{src_count => 5, dest_count => 3, total_count => 8},
    {ok, _} = rqm_db:update_queue_status_failed(
        Resource, MigrationId, undefined, 0, 0, {error, {shovel_timeout, 10, Counts}, []}
    ),
    {ok, #queue_migration_status{error = Error}} = rqm_db:get_queue_status(Resource, MigrationId),
    ?assertEqual(
        <<"Shovel timeout: expected 10 messages, found 5 in source + 3 in destination">>, Error
    ).

%% /check must report unsynchronized queues whatever their names (#126).
unsynchronized_queues_message_keeps_unicode_test(_Config) ->
    Records = [
        #unsuitable_queue{
            resource = rabbit_misc:r(<<"/">>, queue, Name), reason = unsynchronized, details = #{}
        }
     || Name <- [<<"\x{6CE8}\x{6587}"/utf8>>, <<"caf\x{E9}"/utf8>>]
    ],
    Result = rqm_checks:check_queue_synchronization_result(
        {error, {unsynchronized_queues, Records}}
    ),
    #{<<"message">> := Message} = rabbit_json:decode(rabbit_json:encode(Result)),
    ?assertEqual(
        <<
            "Unsynchronized queues: queue '\x{6CE8}\x{6587}' in vhost '/', "
            "queue 'caf\x{E9}' in vhost '/'. "
            "Wait for all mirrors to synchronize before migration, "
            "or synchronize them with 'rabbitmqctl sync_queue'."/utf8
        >>,
        Message
    ).

%% /check names at most 20 unsynchronized queues and counts the rest, as the
%% other refusals do (#317, #334).
unsynchronized_queues_message_capped_test(_Config) ->
    Names = [integer_to_binary(N) || N <- lists:seq(1, 25)],
    Records = [
        #unsuitable_queue{
            resource = rabbit_misc:r(<<"/">>, queue, Name), reason = unsynchronized, details = #{}
        }
     || Name <- Names
    ],
    #{message := Message} = rqm_checks:check_queue_synchronization_result(
        {error, {unsynchronized_queues, Records}}
    ),
    Listed = lists:join(", ", [
        ["queue '", Name, "' in vhost '/'"]
     || Name <- lists:sublist(Names, 20)
    ]),
    Expected = iolist_to_binary([
        "Unsynchronized queues: ",
        Listed,
        " and 5 more. Wait for all mirrors to synchronize before migration, "
        "or synchronize them with 'rabbitmqctl sync_queue'."
    ]),
    ?assertEqual(Expected, Message).

%% =============================================================================
%% Preparation failure
%% =============================================================================

%% Run collect_preparation_results/3 over these node results, in this order.
collect_preparation(Results) ->
    {ok, Gatherer} = rqm_gatherer:start_link(),
    lists:foreach(fun(Result) -> report_preparation(Gatherer, Result) end, Results),
    catch rqm_prepare:collect_preparation_results(Gatherer, length(Results), test_lock()).

report_preparation(Gatherer, Result) ->
    ok = rqm_gatherer:fork(Gatherer),
    ok = rqm_gatherer:in(Gatherer, Result),
    ok = rqm_gatherer:finish(Gatherer).

%% A migration lock of the test's own, which a failed preparation's cleanup
%% holds until it ends.
test_lock() ->
    {{rqm, make_ref()}, [node()]}.

prepared(SnapshotState) ->
    {ok, #{
        node() => #{
            ebs_snapshot_state => SnapshotState,
            connection_preparation_state => #{
                node => node(), vhost => <<"/">>, suspended_listeners => []
            }
        }
    }}.

mock_snapshot_cleanup() ->
    ok = meck:new(rqm_snapshot, [passthrough, no_link]),
    ok = meck:expect(rqm_snapshot, cleanup_snapshot, fun(_) -> ok end).

cleaned_up_snapshots() ->
    [Id || {_, {rqm_snapshot, cleanup_snapshot, [Id]}, _} <- meck:history(rqm_snapshot)].

-define(PREPARATION_ERROR, {snapshot_failed, "vol-2", refused}).

%% A node whose preparation task ends without a result fails preparation,
%% rather than the migration running without it, and the snapshot of a node
%% that did prepare is cleaned up (#234).
preparation_missing_result_fails_test(_Config) ->
    mock_snapshot_cleanup(),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    report_preparation(Gatherer, prepared({<<"snap-1">>, <<"vol-1">>, <<"i-1">>})),
    ok = rqm_gatherer:fork(Gatherer),
    ok = rqm_gatherer:finish(Gatherer),
    ?assertEqual(
        {error, {migration_preparation, {missing_results, 1}}},
        catch rqm_prepare:collect_preparation_results(Gatherer, 2, test_lock())
    ),
    meck:wait(rqm_snapshot, cleanup_snapshot, '_', 5000),
    ?assertEqual([<<"snap-1">>], cleaned_up_snapshots()).

%% A dispatch whose round trip to the gatherer times out fails preparation,
%% and still starts the preparation cleanup, which stops the gatherer (#291).
preparation_dispatch_failure_cleans_up_test(_Config) ->
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    ok = meck:expect(rqm_gatherer, fork, fun(_) ->
        receive
            never -> ok
        end
    end),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    GatherMRef = erlang:monitor(process, Gatherer),
    ?assertMatch(
        {'EXIT', {wait_for_processes_timeout, _}},
        from_other_process(fun() ->
            catch rqm_prepare:dispatch_migration_preparation(
                [node()], Gatherer, <<"/">>, 1, test_lock()
            )
        end)
    ),
    receive
        {'DOWN', GatherMRef, process, Gatherer, _} -> ok
    after 5000 ->
        ct:fail(gatherer_not_stopped)
    end.

%% Listeners suspended for a preparation whose connection close fails are
%% resumed at once, and the failure is raised (#290).
failed_connection_close_resumes_listeners_test(_Config) ->
    Self = self(),
    Token = make_ref(),
    ok = meck:new(rqm_listener_guard, [passthrough, no_link]),
    ok = meck:expect(rqm_listener_guard, suspend, fun(_) -> {ok, [listener_1], Token} end),
    ok = meck:expect(rqm_listener_guard, release_if_current, fun(T) ->
        Self ! {released, T},
        true
    end),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    ok = meck:expect(rqm_util, close_and_list_client_connections, fun() -> exit(noproc) end),
    ok = meck:expect(rqm_util, resume_non_http_listeners, fun(Listeners) ->
        Self ! {resumed, Listeners},
        {ok, Listeners}
    end),
    ?assertExit(noproc, rqm_node_prepare:prepare_node_connections(<<"/">>, {self(), 1})),
    %% The suspension is the coordinator's, for its migration (#297).
    ?assert(meck:called(rqm_listener_guard, suspend, [{self(), 1}])),
    receive
        {resumed, Resumed} -> ?assertEqual([listener_1], Resumed)
    after 0 ->
        ct:fail(listeners_not_resumed)
    end,
    receive
        {released, Released} -> ?assertEqual(Token, Released)
    after 0 ->
        ct:fail(guard_not_released)
    end.

%% A failed preparation whose suspension is no longer the guard's current one
%% leaves the listeners suspended: a newer migration suspended them, or the
%% guard resumes them itself (#290).
failed_preparation_leaves_superseded_listeners_test(_Config) ->
    Self = self(),
    ok = meck:new(rqm_listener_guard, [passthrough, no_link]),
    ok = meck:expect(rqm_listener_guard, suspend, fun(_) -> {ok, [listener_1], make_ref()} end),
    ok = meck:expect(rqm_listener_guard, release_if_current, fun(_) -> false end),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    ok = meck:expect(rqm_util, close_and_list_client_connections, fun() -> exit(noproc) end),
    ok = meck:expect(rqm_util, resume_non_http_listeners, fun(Listeners) ->
        Self ! {resumed, Listeners},
        {ok, Listeners}
    end),
    ?assertExit(noproc, rqm_node_prepare:prepare_node_connections(<<"/">>, {self(), 1})),
    receive
        {resumed, Resumed} -> ct:fail({resumed, Resumed})
    after 0 ->
        ok
    end.

%% resume/3 resumes the suspension the guard watches and stops watching it in
%% the same step, so a coordinator that exits afterwards has nothing resumed
%% again; one whose coordinator is lost is left to the guard (#297). While it
%% watches a newer migration's suspension it resumes nothing (#462); while it
%% watches none, or an older one's, as it can after a restart, it resumes the
%% listeners it is given.
guard_resume_test(_Config) ->
    Guard = start_listener_guard(),
    try
        First = coordinator(),
        {ok, [l1], Token} = rqm_listener_guard:suspend({First, migration_id(1)}),
        ?assertEqual(
            {superseded, migration_id(1)},
            rqm_listener_guard:resume(make_ref(), migration_id(0), [l2])
        ),
        ?assertEqual(
            {superseded, migration_id(1)}, rqm_listener_guard:resume(make_ref(), undefined, [l2])
        ),
        assert_not_resumed(),
        ?assertEqual(
            {ok, [l2]}, rqm_listener_guard:resume(make_ref(), migration_id(2), [l2])
        ),
        assert_resumed([l2]),
        ?assertEqual(not_held, rqm_listener_guard:resume(undefined, migration_id(1), [l2])),
        ?assertEqual({ok, [l1]}, rqm_listener_guard:resume(Token, migration_id(1), [l1])),
        assert_resumed([l1]),
        ?assertEqual({ok, [l2]}, rqm_listener_guard:resume(Token, migration_id(1), [l2])),
        assert_resumed([l2]),
        ok = stop_coordinator(First),
        assert_not_resumed(),
        %% Lost, the guard resumes it, and the coordinator's resume does not.
        Second = coordinator(),
        {ok, [l1], Lost} = rqm_listener_guard:suspend({Second, migration_id(2)}),
        ok = stop_coordinator(Second),
        assert_resumed([l1]),
        ?assertEqual(guard_resumes, rqm_listener_guard:resume(Lost, migration_id(2), [l1])),
        assert_not_resumed(),
        %% A resume that fails leaves the suspension watched, so the guard
        %% resumes it once the coordinator is lost.
        Third = coordinator(),
        {ok, [l1], Failing} = rqm_listener_guard:suspend({Third, migration_id(3)}),
        ok = meck:expect(rqm_util, resume_non_http_listeners, 1, {error, boom}),
        ?assertEqual(
            {error, {error, boom}}, rqm_listener_guard:resume(Failing, migration_id(3), [l1])
        ),
        Self = self(),
        ok = meck:expect(rqm_util, resume_non_http_listeners, fun(Listeners) ->
            Self ! {resumed, Listeners},
            {ok, Listeners}
        end),
        ok = stop_coordinator(Third),
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

%% The migration's own restore resumes through the guard, and resumes the
%% listeners itself only when no guard runs (#297); a newer migration's
%% suspension is left alone (#462).
restore_resumes_through_guard_test(_Config) ->
    Self = self(),
    ok = meck:new(rqm_listener_guard, [passthrough, no_link]),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    ok = meck:expect(rqm_util, resume_non_http_listeners, fun(Listeners) ->
        Self ! {resumed, Listeners},
        {ok, Listeners}
    end),
    Token = make_ref(),
    ConnectionState = #{
        node => node(),
        vhost => <<"/">>,
        suspended_listeners => [l1],
        guard_token => Token,
        migration_id => migration_id(1)
    },
    ok = meck:expect(rqm_listener_guard, resume, 3, guard_resumes),
    {ok, _} = rqm_node_prepare:restore_connection_listeners(ConnectionState),
    ?assert(meck:called(rqm_listener_guard, resume, [Token, migration_id(1), [l1]])),
    receive
        {resumed, Resumed} -> ct:fail({resumed, Resumed})
    after 0 -> ok
    end,
    ok = meck:expect(rqm_listener_guard, resume, 3, {superseded, migration_id(2)}),
    {ok, _} = rqm_node_prepare:restore_connection_listeners(ConnectionState),
    receive
        {resumed, Superseded} -> ct:fail({resumed, Superseded})
    after 0 -> ok
    end,
    ok = meck:expect(rqm_listener_guard, resume, 3, {error, boom}),
    ?assertError(
        {listeners_not_resumed, boom},
        rqm_node_prepare:restore_connection_listeners(ConnectionState)
    ),
    ok = meck:expect(rqm_listener_guard, resume, 3, not_held),
    {ok, _} = rqm_node_prepare:restore_connection_listeners(ConnectionState),
    receive
        {resumed, [l1]} -> ok
    after 0 -> ct:fail(listeners_not_resumed)
    end.

%% release_if_current/1 releases only the suspension the guard watches, and
%% only once; a token it replaced with a newer migration's is not current.
guard_release_if_current_test(_Config) ->
    Guard = start_listener_guard(),
    try
        First = coordinator(),
        {ok, [l1], Token1} = rqm_listener_guard:suspend({First, migration_id(1)}),
        Second = coordinator(),
        {ok, [l1], Token2} = rqm_listener_guard:suspend({Second, migration_id(2)}),
        ?assertNot(rqm_listener_guard:release_if_current(Token1)),
        ?assert(rqm_listener_guard:release_if_current(Token2)),
        ?assertNot(rqm_listener_guard:release_if_current(Token2)),
        ?assert(rqm_listener_guard:release_if_current(undefined)),
        ok = stop_coordinator(First),
        ok = stop_coordinator(Second),
        assert_not_resumed()
    after
        stop_listener_guard(Guard)
    end.

%% A node that prepares after another failed has suspended its listeners.
%% The cleanup resumes them, and holds the migration lock until then, so it
%% cannot resume listeners that a later migration suspended (#258).
late_preparation_listeners_resumed_under_lock_test(_Config) ->
    mock_snapshot_cleanup(),
    Self = self(),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    ok = meck:expect(rqm_util, resume_non_http_listeners, fun(Listeners) ->
        Self ! {resumed, Listeners, from_other_process(fun rqm_lock:status/0)},
        {ok, Listeners}
    end),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    ok = rqm_gatherer:fork(Gatherer),
    report_preparation(Gatherer, {error, ?PREPARATION_ERROR}),
    LockId = {rqm, make_ref()},
    %% The coordinator holds the lock, collects, and releases its hold.
    ?assertEqual(
        {error, {migration_preparation, ?PREPARATION_ERROR}},
        from_other_process(fun() ->
            true = global:set_lock(LockId, [node()], 0),
            try
                catch rqm_prepare:collect_preparation_results(Gatherer, 2, {LockId, [node()]})
            after
                global:del_lock(LockId, [node()])
            end
        end)
    ),
    %% The cleanup still holds it while the other node prepares.
    ?assertEqual({ok, in_progress}, from_other_process(fun rqm_lock:status/0)),
    Late = #{
        node() => #{
            ebs_snapshot_state => {<<"snap-late">>, <<"vol-1">>, <<"i-1">>},
            connection_preparation_state => #{
                node => node(), vhost => <<"/">>, suspended_listeners => [late_listener]
            }
        }
    },
    ok = rqm_gatherer:in(Gatherer, {ok, Late}),
    ok = rqm_gatherer:finish(Gatherer),
    receive
        {resumed, Listeners, Status} ->
            ?assertEqual([late_listener], Listeners),
            ?assertEqual({ok, in_progress}, Status)
    after 5000 -> ct:fail(late_listeners_not_resumed)
    end,
    meck:wait(rqm_snapshot, cleanup_snapshot, [<<"snap-late">>], 5000),
    ok = wait_until_status(not_running, 50).

%% A start retried from the same process, as from a shell, is refused while a
%% failed preparation's cleanup holds the last start's lock (#258).
start_retry_refused_while_cleanup_holds_lock_test(_Config) ->
    {true, LockId} = rqm_lock:get_queue_migrate_lock([node()]),
    Self = self(),
    Cleanup = spawn(fun() ->
        true = global:set_lock(LockId, [node()], 0),
        Self ! holding,
        receive
            stop -> global:del_lock(LockId, [node()])
        end
    end),
    receive
        holding -> ok
    after 5000 -> ct:fail(cleanup_not_holding)
    end,
    true = global:del_lock(LockId, [node()]),
    try
        ?assertEqual(false, rqm_lock:get_queue_migrate_lock([node()]))
    after
        Cleanup ! stop
    end,
    ok = wait_until_status(not_running, 50).

wait_until_status(Expected, 0) ->
    ct:fail({status_not, Expected});
wait_until_status(Expected, N) ->
    case from_other_process(fun rqm_lock:status/0) of
        {ok, Expected} ->
            ok;
        _ ->
            timer:sleep(100),
            wait_until_status(Expected, N - 1)
    end.

%% A node lost while it prepares fails preparation, rather than leaving the
%% coordinator waiting forever for its result (#234).
lost_node_fails_preparation_wait_test(_Config) ->
    mock_snapshot_cleanup(),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    %% The lost node's task forked and will never finish.
    ok = rqm_gatherer:fork(Gatherer),
    Lost = 'rqm_lost_node@nowhere',
    Pool = fake_pool(rqm_config:worker_pool_name()),
    Watch = rqm_dispatch:start_node_watch(Gatherer, [node(), Lost]),
    try
        ?assertEqual(
            {error, {migration_preparation, {node_down, Lost}}},
            from_other_process(fun() ->
                catch rqm_prepare:collect_preparation_results(Gatherer, 1, test_lock())
            end)
        )
    after
        rqm_dispatch:stop_node_watch(Watch),
        stop_fake_pool(Pool)
    end,
    ok = wait_until_status(not_running, 50).

%% A node that goes down while the coordinator waits for its preparation result
%% fails the start with node_down, through pre_migration_preparation and its
%% node watch, and the migration lock is released (#289). The other node is a
%% peer bound to 127.0.0.1, with a stand-in rqm_node_prepare whose preparation
%% forks and never reports, and a stand-in worker pool. This node prepares at
%% once. As in a start, the lock is taken on both nodes, so the preparation
%% cleanup holds it on this node too: the status shows that the cleanup ended,
%% rather than waiting, with the lock, for the lost node.
peer_lost_during_preparation_test(_Config) ->
    {ok, Peer, Other} = peer:start_link(#{
        name => peer:random_name(rqm_lost_peer),
        args => [
            "-kernel",
            "inet_dist_use_interface",
            "{127,0,0,1}",
            "-pa",
            filename:dirname(code:which(rqm_gatherer)),
            "-pa",
            filename:dirname(code:which(gen_server2))
        ]
    }),
    try
        {module, rqm_node_prepare} = erpc:call(Other, code, load_binary, [
            rqm_node_prepare, "rqm_node_prepare.erl", compile_source(peer_preparation_stand_in())
        ]),
        ok = erpc:call(Other, rqm_node_prepare, start_pool, [rqm_config:worker_pool_name()]),
        %% Loaded now, so that the peer's dispatch, which has a second under
        %% TEST, does not load them from disk.
        [
            {module, M} = erpc:call(Other, code, ensure_loaded, [M])
         || M <- [rqm_gatherer, gen_server2]
        ],
        true = register(rqm_peer_test, self()),
        _ = fake_pool(rqm_config:worker_pool_name()),
        ok = meck:new(rqm_node_prepare, [passthrough, no_link]),
        ok = meck:expect(rqm_node_prepare, start_migration_preparation_on_node, fun(Gatherer, _, _) ->
            ok = rqm_gatherer:fork(Gatherer),
            ok = rqm_gatherer:in(Gatherer, {ok, #{node() => #{ebs_snapshot_state => <<"none">>}}}),
            ok = rqm_gatherer:finish(Gatherer)
        end),
        Nodes = [node(), Other],
        {LockId, _} = test_lock(),
        {Coordinator, MRef} = spawn_monitor(fun() ->
            true = global:set_lock(LockId, Nodes),
            Result =
                try
                    catch rqm_prepare:pre_migration_preparation(
                        LockId, Nodes, <<"/">>, <<"peer-lost">>
                    )
                after
                    global:del_lock(LockId, Nodes)
                end,
            exit({result, Result})
        end),
        receive
            {forked, Other} -> ok
        after 10000 -> ct:fail(peer_did_not_fork)
        end,
        %% The coordinator is waiting for the peer's result.
        ?assert(is_process_alive(Coordinator)),
        ok = peer:stop(Peer),
        receive
            {'DOWN', MRef, process, Coordinator, {result, Result}} ->
                ?assertEqual({error, {migration_preparation, {node_down, Other}}}, Result)
        after 10000 -> ct:fail(coordinator_did_not_fail)
        end,
        ok = wait_until_status(not_running, 50)
    after
        catch exit(whereis(rqm_config:worker_pool_name()), kill),
        catch unregister(rqm_peer_test),
        catch peer:stop(Peer)
    end.

peer_preparation_stand_in() ->
    "-module(rqm_node_prepare).\n"
    "-export([start_migration_preparation_on_node/3, start_pool/1]).\n"
    "start_migration_preparation_on_node(Gatherer, _VHost, _Owner) ->\n"
    "    ok = rqm_gatherer:fork(Gatherer),\n"
    "    {rqm_peer_test, node(Gatherer)} ! {forked, node()},\n"
    "    ok.\n"
    "start_pool(Name) ->\n"
    "    true = register(Name, spawn(fun() -> receive stop -> ok end end)),\n"
    "    ok.\n".

compile_source(Source) ->
    {ok, Tokens, _} = erl_scan:string(Source),
    Forms = [Form || Ts <- split_forms(Tokens, []), {ok, Form} <- [erl_parse:parse_form(Ts)]],
    {ok, _, Bin} = compile:forms(Forms, []),
    Bin.

split_forms([], []) ->
    [];
split_forms([{dot, _} = Dot | Rest], Acc) ->
    [lists:reverse([Dot | Acc]) | split_forms(Rest, [])];
split_forms([T | Rest], Acc) ->
    split_forms(Rest, [T | Acc]).

%% With no node left to report, the cleanup does not take the migration
%% lock: it would hold it through the snapshot cleanup for nothing (#292).
cleanup_takes_no_lock_when_nothing_pending_test(_Config) ->
    mock_snapshot_cleanup(),
    Holder = hold_migration_lock(),
    try
        Logged = capture_log_messages(fun() ->
            ?assertEqual(
                {error, {migration_preparation, ?PREPARATION_ERROR}},
                collect_preparation([{error, ?PREPARATION_ERROR}])
            )
        end),
        ?assertEqual([], [M || M <- Logged, string:find(M, "could not take") =/= nomatch]),
        %% Nor when the last node still to report went down: it is not
        %% waited for.
        Lost = 'rqm_lost_node@nowhere',
        LoggedLost = capture_log_messages(fun() ->
            ?assertEqual(
                {error, {migration_preparation, {node_down, Lost}}},
                collect_preparation([{error, {node_down, Lost}}])
            )
        end),
        ?assertEqual([], [M || M <- LoggedLost, string:find(M, "could not take") =/= nomatch])
    after
        exit(Holder, kill)
    end.

%% A cleanup that could not take the migration lock leaves a late node's
%% listeners to its listener guard: without the lock, it could resume ones a
%% later migration suspended (#258, #292).
cleanup_without_lock_skips_late_resume_test(_Config) ->
    mock_snapshot_cleanup(),
    ok = meck:new(rqm_node_prepare, [passthrough, no_link]),
    Holder = hold_migration_lock(),
    try
        Logged = capture_log_messages(fun() ->
            ?assertEqual(
                {error, {migration_preparation, ?PREPARATION_ERROR}},
                collect_preparation([{error, ?PREPARATION_ERROR}, prepared(<<"none">>)])
            )
        end),
        ?assertMatch([_], [M || M <- Logged, string:find(M, "could not take") =/= nomatch]),
        %% The cleanup reads the late result at once; give it time to act on it.
        timer:sleep(500),
        ?assertEqual(0, meck:num_calls(rqm_node_prepare, resume_preparation_listeners, '_'))
    after
        exit(Holder, kill)
    end.

%% A node an operator drained after it prepared late is left suspended.
drained_node_not_resumed_after_failed_preparation_test(_Config) ->
    ok = meck:new(rqm_listener_guard, [passthrough, no_link]),
    ok = meck:expect(rqm_listener_guard, owns, 1, false),
    ok = meck:expect(rqm_listener_guard, is_being_drained, 0, true),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    {ok, PreparationState} = prepared(<<"none">>),
    ?assertMatch(
        {ok, #{resumed := false, reason := draining}},
        rqm_node_prepare:resume_preparation_listeners(PreparationState)
    ),
    ?assertEqual(0, meck:num_calls(rqm_util, resume_non_http_listeners, '_')),
    ?assertEqual(0, meck:num_calls(rqm_listener_guard, resume, '_')).

%% A late node's listeners are resumed as soon as its result arrives, while
%% another node is still preparing, rather than once every node has reported
%% (#292).
late_node_resumed_before_others_report_test(_Config) ->
    mock_snapshot_cleanup(),
    Self = self(),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    ok = meck:expect(rqm_util, resume_non_http_listeners, fun(Listeners) ->
        Self ! {resumed, Listeners},
        {ok, Listeners}
    end),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    report_preparation(Gatherer, {error, ?PREPARATION_ERROR}),
    %% The late node, and one that is still preparing.
    ok = rqm_gatherer:fork(Gatherer),
    ok = rqm_gatherer:fork(Gatherer),
    ?assertEqual(
        {error, {migration_preparation, ?PREPARATION_ERROR}},
        from_other_process(fun() ->
            catch rqm_prepare:collect_preparation_results(Gatherer, 3, test_lock())
        end)
    ),
    Late = #{
        node() => #{
            ebs_snapshot_state => <<"none">>,
            connection_preparation_state => #{
                node => node(), vhost => <<"/">>, suspended_listeners => [late_listener]
            }
        }
    },
    ok = rqm_gatherer:in(Gatherer, {ok, Late}),
    ok = rqm_gatherer:finish(Gatherer),
    receive
        {resumed, Listeners} -> ?assertEqual([late_listener], Listeners)
    after 5000 -> ct:fail(late_listeners_not_resumed)
    end,
    %% The other node has not reported, so the cleanup still holds the lock.
    ?assertEqual({ok, in_progress}, from_other_process(fun rqm_lock:status/0)),
    ok = rqm_gatherer:finish(Gatherer),
    ok = wait_until_status(not_running, 50).

%% A late node whose resume blocks does not stop a second late node's result
%% being read and its listeners resumed; the cleanup holds the migration lock
%% until the blocked resume ends (#258, #292).
blocked_late_resume_does_not_hold_up_others_test(_Config) ->
    mock_snapshot_cleanup(),
    Self = self(),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    ok = meck:expect(rqm_util, resume_non_http_listeners, fun
        ([blocking_listener] = Listeners) ->
            Self ! {blocked, self()},
            receive
                release -> {ok, Listeners}
            end;
        (Listeners) ->
            Self ! {resumed, Listeners},
            {ok, Listeners}
    end),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    report_preparation(Gatherer, {error, ?PREPARATION_ERROR}),
    ok = rqm_gatherer:fork(Gatherer),
    ok = rqm_gatherer:fork(Gatherer),
    ?assertEqual(
        {error, {migration_preparation, ?PREPARATION_ERROR}},
        from_other_process(fun() ->
            catch rqm_prepare:collect_preparation_results(Gatherer, 3, test_lock())
        end)
    ),
    ok = rqm_gatherer:in(Gatherer, late_result(blocking_listener)),
    ok = rqm_gatherer:finish(Gatherer),
    Blocked =
        receive
            {blocked, Pid} -> Pid
        after 5000 -> ct:fail(first_resume_not_started)
        end,
    ok = rqm_gatherer:in(Gatherer, late_result(second_listener)),
    ok = rqm_gatherer:finish(Gatherer),
    receive
        {resumed, Listeners} -> ?assertEqual([second_listener], Listeners)
    after 5000 -> ct:fail(second_listeners_not_resumed)
    end,
    %% The blocked resume has not ended, so the cleanup still holds the lock.
    timer:sleep(200),
    ?assertEqual({ok, in_progress}, from_other_process(fun rqm_lock:status/0)),
    Blocked ! release,
    ok = wait_until_status(not_running, 50).

late_result(Listener) ->
    {ok, #{
        node() => #{
            ebs_snapshot_state => <<"none">>,
            connection_preparation_state => #{
                node => node(), vhost => <<"/">>, suspended_listeners => [Listener]
            }
        }
    }}.

%% The coordinator raises a failed preparation only once the cleanup has tried
%% to take the migration lock (#258, #292). Here another migration holds it, so
%% the cleanup's try ends in a warning, which is logged before the coordinator
%% returns.
coordinator_waits_for_cleanup_lock_test(_Config) ->
    mock_snapshot_cleanup(),
    Holder = hold_migration_lock(),
    try
        {ok, Gatherer} = rqm_gatherer:start_link(),
        report_preparation(Gatherer, {error, ?PREPARATION_ERROR}),
        ok = rqm_gatherer:fork(Gatherer),
        Logged = capture_log_messages(fun() ->
            ?assertEqual(
                {error, {migration_preparation, ?PREPARATION_ERROR}},
                from_other_process(fun() ->
                    catch rqm_prepare:collect_preparation_results(Gatherer, 2, test_lock())
                end)
            )
        end),
        ?assertMatch([_], [M || M <- Logged, string:find(M, "could not take") =/= nomatch]),
        ok = rqm_gatherer:finish(Gatherer)
    after
        exit(Holder, kill)
    end.

%% Each late node resumes its own listeners: the cleanup asks the node that
%% prepared late, here a peer bound to 127.0.0.1 with a stand-in
%% rqm_node_prepare, not the node it runs on (#292).
peer_resumes_own_late_listeners_test(_Config) ->
    {ok, Peer, Other} = peer:start_link(#{
        name => peer:random_name(rqm_late_peer),
        args => [
            "-kernel",
            "inet_dist_use_interface",
            "{127,0,0,1}",
            "-pa",
            filename:dirname(code:which(rqm_gatherer))
        ]
    }),
    try
        {module, rqm_node_prepare} = erpc:call(Other, code, load_binary, [
            rqm_node_prepare, "rqm_node_prepare.erl", compile_source(peer_resume_stand_in())
        ]),
        true = register(rqm_peer_test, self()),
        mock_snapshot_cleanup(),
        {ok, Gatherer} = rqm_gatherer:start_link(),
        report_preparation(Gatherer, {error, ?PREPARATION_ERROR}),
        ok = rqm_gatherer:fork(Gatherer),
        ?assertEqual(
            {error, {migration_preparation, ?PREPARATION_ERROR}},
            from_other_process(fun() ->
                catch rqm_prepare:collect_preparation_results(Gatherer, 2, test_lock())
            end)
        ),
        Late = #{Other => #{ebs_snapshot_state => <<"none">>}},
        ok = rqm_gatherer:in(Gatherer, {ok, Late}),
        ok = rqm_gatherer:finish(Gatherer),
        receive
            {resumed_on, Node, State} ->
                ?assertEqual(Other, Node),
                ?assertEqual(Late, State)
        after 5000 -> ct:fail(peer_not_asked_to_resume)
        end,
        ok = wait_until_status(not_running, 50)
    after
        catch unregister(rqm_peer_test),
        catch peer:stop(Peer)
    end.

peer_resume_stand_in() ->
    "-module(rqm_node_prepare).\n"
    "-export([resume_preparation_listeners/1]).\n"
    "resume_preparation_listeners(PreparationState) ->\n"
    "    [Coordinator | _] = nodes(connected),\n"
    "    {rqm_peer_test, Coordinator} ! {resumed_on, node(), PreparationState},\n"
    "    {ok, #{}}.\n".

%% A node that goes down after it reported still fails preparation, but the
%% cleanup goes on waiting for the node still preparing, and cleans up its
%% snapshot once it reports (#234).
reported_node_down_waits_for_others_test(_Config) ->
    mock_snapshot_cleanup(),
    {ok, Gatherer} = rqm_gatherer:start_link(),
    Reported = 'rqm_reported_node@nowhere',
    report_preparation(Gatherer, {ok, #{Reported => #{ebs_snapshot_state => <<"none">>}}}),
    %% The slow node's task forked and has not reported yet.
    ok = rqm_gatherer:fork(Gatherer),
    ok = rqm_gatherer:in(Gatherer, {error, {node_down, Reported}}),
    ?assertEqual(
        {error, {migration_preparation, {node_down, Reported}}},
        from_other_process(fun() ->
            catch rqm_prepare:collect_preparation_results(Gatherer, 2, test_lock())
        end)
    ),
    ok = rqm_gatherer:in(Gatherer, prepared({<<"snap-slow">>, <<"vol-1">>, <<"i-1">>})),
    ok = rqm_gatherer:finish(Gatherer),
    meck:wait(rqm_snapshot, cleanup_snapshot, '_', 5000),
    ?assertEqual([<<"snap-slow">>], cleaned_up_snapshots()),
    ok = wait_until_status(not_running, 50).

%% While the cleanup waits, a node down for a node that already reported, or
%% that was already counted as down, is not another node's result, and the late
%% result of a node counted as down takes no further slot (#234).
preparation_cleanup_counts_each_node_once_test(_Config) ->
    {ok, Gatherer} = rqm_gatherer:start_link(),
    Reported = 'rqm_reported_node@nowhere',
    Down = 'rqm_down_node@nowhere',
    Slow = 'rqm_slow_node@nowhere',
    State = #{ebs_snapshot_state => <<"none">>},
    Values = [
        {error, {node_down, Reported}},
        {error, {node_down, Down}},
        {ok, #{Down => State}},
        {ok, #{Slow => State}}
    ],
    lists:foreach(fun(V) -> report_preparation(Gatherer, V) end, Values),
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    ?assertEqual(
        {#{Down => State, Slow => State}, []},
        rqm_prepare:collect_remaining_preparation(
            Gatherer, 1, {#{Reported => State}, [Down]}, #{}, Deadline, false, []
        )
    ).

%% A node that fails before this one has reported must not leave this node's
%% snapshot behind (#121).
failed_preparation_cleans_up_snapshots_test(_Config) ->
    mock_snapshot_cleanup(),
    Snapshot = {<<"snap-1">>, <<"vol-1">>, <<"i-1">>},
    lists:foreach(
        fun(Results) ->
            meck:reset(rqm_snapshot),
            ?assertEqual(
                {error, {migration_preparation, ?PREPARATION_ERROR}}, collect_preparation(Results)
            ),
            meck:wait(rqm_snapshot, cleanup_snapshot, '_', 5000),
            ?assertError(timeout, meck:wait(2, rqm_snapshot, cleanup_snapshot, '_', 500)),
            ?assertEqual([<<"snap-1">>], cleaned_up_snapshots())
        end,
        [
            [{error, ?PREPARATION_ERROR}, prepared(Snapshot)],
            [prepared(Snapshot), {error, ?PREPARATION_ERROR}]
        ]
    ).

%% The failure is raised without waiting for the nodes that have not reported.
%% The snapshot of a node that already prepared is cleaned up at once, and that
%% of a node still preparing once the remaining nodes have reported, even though the process that
%% collected the results, which started the gatherer, has since exited. A
%% second failure is passed over.
failed_preparation_does_not_wait_test(_Config) ->
    mock_snapshot_cleanup(),
    Self = self(),
    {Collector, CollectorRef} = spawn_monitor(fun() ->
        {ok, G} = rqm_gatherer:start_link(),
        Self ! {gatherer, G},
        receive
            collect -> ok
        after 5000 -> exit(never_told_to_collect)
        end,
        Self ! {collected, catch rqm_prepare:collect_preparation_results(G, 4, test_lock())},
        exit(collector_exited)
    end),
    Gatherer =
        receive
            {gatherer, G} -> G;
            {'DOWN', CollectorRef, process, Collector, Why} -> ct:fail({collector_crashed, Why})
        after 5000 -> ct:fail(no_gatherer)
        end,
    ok = rqm_gatherer:fork(Gatherer),
    ok = rqm_gatherer:fork(Gatherer),
    report_preparation(Gatherer, prepared({<<"snap-early">>, <<"vol-1">>, <<"i-1">>})),
    report_preparation(Gatherer, {error, ?PREPARATION_ERROR}),
    Collector ! collect,
    receive
        {collected, Collected} ->
            ?assertEqual({error, {migration_preparation, ?PREPARATION_ERROR}}, Collected)
    after 5000 ->
        ct:fail(waited_for_unreported_nodes)
    end,
    receive
        {'DOWN', CollectorRef, process, Collector, collector_exited} -> ok
    after 5000 -> ct:fail(collector_still_running)
    end,
    ?assert(is_process_alive(Gatherer)),
    meck:wait(rqm_snapshot, cleanup_snapshot, '_', 5000),
    ?assertEqual([<<"snap-early">>], cleaned_up_snapshots()),
    ok = rqm_gatherer:in(Gatherer, {error, another_failure}),
    ok = rqm_gatherer:finish(Gatherer),
    ok = rqm_gatherer:in(Gatherer, prepared({<<"snap-late">>, <<"vol-1">>, <<"i-1">>})),
    ok = rqm_gatherer:finish(Gatherer),
    meck:wait(2, rqm_snapshot, cleanup_snapshot, '_', 5000),
    ?assertError(timeout, meck:wait(3, rqm_snapshot, cleanup_snapshot, '_', 500)),
    ?assertEqual([<<"snap-early">>, <<"snap-late">>], cleaned_up_snapshots()).

preparation_cleanup_skips_none_mode_test(_Config) ->
    mock_snapshot_cleanup(),
    ok = rqm_prepare:clean_up_preparation_snapshots(#{node() => #{ebs_snapshot_state => <<"none">>}}),
    ?assertEqual(0, meck:num_calls(rqm_snapshot, cleanup_snapshot, '_')).

%% With cleanup_snapshots_on_success set to false, snapshots are kept.
preparation_cleanup_honours_setting_test(_Config) ->
    application:set_env(rabbitmq_queue_migration, cleanup_snapshots_on_success, false),
    mock_snapshot_cleanup(),
    ok = rqm_prepare:clean_up_preparation_snapshots(prepared_state(<<"snap-1">>)),
    ?assertEqual(0, meck:num_calls(rqm_snapshot, cleanup_snapshot, '_')).

%% Each node cleans up only its own snapshot; a node that cannot be reached
%% does not stop the others.
preparation_cleanup_runs_on_each_node_test(_Config) ->
    mock_snapshot_cleanup(),
    State = maps:merge(prepared_state(<<"snap-here">>), #{
        'nonode@nohost' => #{ebs_snapshot_state => {<<"snap-there">>, <<"v">>, <<"i">>}}
    }),
    ok = rqm_prepare:clean_up_preparation_snapshots(State),
    ?assertEqual([<<"snap-here">>], cleaned_up_snapshots()).

prepared_state(SnapshotId) ->
    #{node() => #{ebs_snapshot_state => {SnapshotId, <<"vol-1">>, <<"i-1">>}}}.

successful_preparation_keeps_snapshots_test(_Config) ->
    mock_snapshot_cleanup(),
    Snapshot = {<<"snap-1">>, <<"vol-1">>, <<"i-1">>},
    ?assertEqual(prepared(Snapshot), collect_preparation([prepared(Snapshot)])),
    ?assertError(timeout, meck:wait(rqm_snapshot, cleanup_snapshot, '_', 500)).

%% =============================================================================
%% Listener guard (#285, #288)
%% =============================================================================

%% Starts the guard, with listeners mocked: suspending returns [l1], and each
%% resume is sent to the test process.
start_listener_guard() ->
    Self = self(),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    ok = meck:expect(rqm_util, suspend_each_non_http_listener, fun() -> {ok, [l1]} end),
    ok = meck:expect(rqm_util, resume_non_http_listeners, fun(Listeners) ->
        Self ! {resumed, Listeners},
        {ok, Listeners}
    end),
    {ok, Guard} = rqm_listener_guard:start_link(),
    true = unlink(Guard),
    Guard.

stop_listener_guard(Guard) ->
    ok = gen_server:stop(Guard).

coordinator() ->
    spawn(fun() ->
        receive
            stop -> ok
        end
    end).

stop_coordinator(Coordinator) ->
    MRef = monitor(process, Coordinator),
    Coordinator ! stop,
    receive
        {'DOWN', MRef, process, Coordinator, _} -> ok
    end.

assert_resumed(Listeners) ->
    receive
        {resumed, Resumed} -> ?assertEqual(Listeners, Resumed)
    after 5000 -> ct:fail(listeners_not_resumed)
    end.

assert_not_resumed() ->
    %% A call orders this check after the guard has handled what came before.
    _ = sys:get_state(rqm_listener_guard),
    receive
        {resumed, Resumed} -> ct:fail({resumed, Resumed})
    after 200 -> ok
    end.

migration_id(N) ->
    {N, node()}.

guard_state() ->
    sys:get_state(rqm_listener_guard).

%% The monitor the guard holds on the coordinator it watches.
guard_monitor() ->
    %% #state{suspension = #suspension{monitor = MRef}}
    element(4, element(2, guard_state())).

%% A pid on a node this node can't reach.
unreachable_pid() ->
    Node = <<"rqm_unreachable@localhost">>,
    binary_to_term(<<131, 88, 119, (byte_size(Node)), Node/binary, 1:32, 0:32, 1:32>>).

%% A node whose listeners a lost coordinator suspended resumes them.
guard_resumes_when_coordinator_lost_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        {ok, [l1], Token} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        ?assert(is_reference(Token)),
        ok = stop_coordinator(Coordinator),
        assert_resumed([l1]),
        assert_not_resumed()
    after
        stop_listener_guard(Guard)
    end.

%% A stand-in for the worker pool, registered as Pool: each task submitted
%% to it is sent to the test process, which runs it.
fake_pool(Pool) ->
    Self = self(),
    Pid = spawn(fun() -> fake_pool_loop(Self) end),
    true = register(Pool, Pid),
    Pid.

fake_pool_loop(Test) ->
    receive
        {'$gen_cast', {run_async, Fun}} ->
            Test ! {task, Fun},
            fake_pool_loop(Test);
        stop ->
            ok
    end.

stop_fake_pool(Pool) ->
    exit(Pool, kill),
    catch unregister(rqm_test_pool),
    ok.

next_task() ->
    receive
        {task, Fun} -> Fun
    after 5000 -> ct:fail(no_task_submitted)
    end.

%% Runs a submitted task in its own process, as a pool worker would, and
%% returns once it has started; the task then waits for go.
run_task(Task) ->
    Pid = spawn(Task),
    receive
        {started, Pid} -> Pid
    after 5000 -> ct:fail(task_not_started)
    end.

%% The guard counts a task's start before the task runs, so {started, Pid}
%% comes after it.
waiting_task() ->
    Self = self(),
    fun() ->
        Self ! {started, self()},
        receive
            go -> ok
        end
    end.

%% The listeners stay suspended until the node's own migration work ends, and
%% no new dispatch from the lost coordinator starts.
guard_waits_for_local_work_test(_Config) ->
    Guard = start_listener_guard(),
    Pool = fake_pool(rqm_test_pool),
    try
        Coordinator = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        ok = rqm_listener_guard:submit(rqm_test_pool, waiting_task()),
        Task = next_task(),
        {ok, Dispatch} = rqm_listener_guard:work_begin({Coordinator, migration_id(1)}),
        ?assert(rqm_listener_guard:has_work()),
        ok = stop_coordinator(Coordinator),
        assert_not_resumed(),
        ?assertEqual(
            {error, coordinator_lost}, rqm_listener_guard:work_begin({Coordinator, migration_id(1)})
        ),
        ok = rqm_listener_guard:work_done(Dispatch),
        assert_not_resumed(),
        Runner = run_task(Task),
        assert_not_resumed(),
        ?assertEqual(1, rqm_listener_guard:work_count()),
        ?assert(rqm_listener_guard:has_work()),
        Runner ! go,
        assert_resumed([l1]),
        ?assertNot(rqm_listener_guard:has_work())
    after
        stop_fake_pool(Pool),
        stop_listener_guard(Guard)
    end.

%% Queued tasks stop holding the listeners suspended once their pool has
%% exited and the grace period (500 ms under TEST) has passed without them
%% starting (#296).
guard_drops_tasks_of_exited_pool_test(_Config) ->
    Guard = start_listener_guard(),
    Pool = fake_pool(rqm_test_pool),
    try
        Coordinator = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        ok = rqm_listener_guard:submit(rqm_test_pool, waiting_task()),
        ok = rqm_listener_guard:submit(rqm_test_pool, waiting_task()),
        _ = next_task(),
        _ = next_task(),
        ok = stop_coordinator(Coordinator),
        assert_not_resumed(),
        exit(Pool, kill),
        assert_not_resumed(),
        ?assertEqual(2, rqm_listener_guard:work_count()),
        assert_resumed([l1]),
        ?assertEqual(0, rqm_listener_guard:work_count())
    after
        stop_fake_pool(Pool),
        stop_listener_guard(Guard)
    end.

%% A task that its pool handed to a worker before exiting still runs; it
%% holds the listeners suspended until it ends (#296).
guard_counts_task_of_exited_pool_test(_Config) ->
    Guard = start_listener_guard(),
    Pool = fake_pool(rqm_test_pool),
    try
        Coordinator = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        ok = rqm_listener_guard:submit(rqm_test_pool, waiting_task()),
        Task = next_task(),
        exit(Pool, kill),
        ok = stop_coordinator(Coordinator),
        Runner = run_task(Task),
        timer:sleep(1000),
        assert_not_resumed(),
        Runner ! go,
        assert_resumed([l1])
    after
        stop_fake_pool(Pool),
        stop_listener_guard(Guard)
    end.

%% A task is handed to the pool process the count watches, not to a later
%% holder of the pool's name (#296).
guard_submits_to_counted_pool_test(_Config) ->
    Guard = start_listener_guard(),
    Pool = fake_pool(rqm_test_pool),
    try
        ok = meck:new(rqm_pool, [passthrough, no_link]),
        ok = rqm_listener_guard:submit(rqm_test_pool, waiting_task()),
        _ = next_task(),
        ?assert(meck:called(rqm_pool, submit_async, [Pool, '_']))
    after
        stop_fake_pool(Pool),
        stop_listener_guard(Guard)
    end.

%% A task or dispatch whose process exits without reporting its end stops
%% holding the listeners suspended (#296).
guard_drops_work_of_exited_process_test(_Config) ->
    Guard = start_listener_guard(),
    Pool = fake_pool(rqm_test_pool),
    try
        Coordinator = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        ok = rqm_listener_guard:submit(rqm_test_pool, waiting_task()),
        Runner = run_task(next_task()),
        Self = self(),
        Dispatch = spawn(fun() ->
            {ok, _} = rqm_listener_guard:work_begin({Coordinator, migration_id(1)}),
            Self ! dispatching,
            receive
                go -> ok
            end
        end),
        receive
            dispatching -> ok
        after 5000 -> ct:fail(dispatch_not_started)
        end,
        ok = stop_coordinator(Coordinator),
        exit(Runner, kill),
        assert_not_resumed(),
        exit(Dispatch, kill),
        assert_resumed([l1]),
        ?assertEqual(0, rqm_listener_guard:work_count())
    after
        stop_fake_pool(Pool),
        stop_listener_guard(Guard)
    end.

%% A task runs even if the guard exits while counting it, so that its
%% migration does not wait for a result that never comes.
guard_exit_does_not_skip_task_test(_Config) ->
    Guard = start_listener_guard(),
    Pool = fake_pool(rqm_test_pool),
    try
        ok = rqm_listener_guard:submit(rqm_test_pool, waiting_task()),
        Task = next_task(),
        ok = sys:suspend(Guard),
        Runner = spawn(Task),
        ok = wait_until(fun() -> is_waiting(Runner) end, 50),
        exit(Guard, kill),
        receive
            {started, Runner} -> Runner ! go
        after 5000 -> ct:fail(task_skipped)
        end
    after
        stop_fake_pool(Pool)
    end.

is_waiting(Pid) ->
    {status, waiting} =:= process_info(Pid, status).

wait_until(_Fun, 0) ->
    ct:fail(condition_not_met);
wait_until(Fun, N) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(20),
            wait_until(Fun, N - 1)
    end.

%% A task submitted while no pool is running is refused and not counted,
%% since it would not run.
guard_ignores_task_without_pool_test(_Config) ->
    Guard = start_listener_guard(),
    try
        ?assertEqual({error, no_pool}, rqm_listener_guard:submit(rqm_test_pool, waiting_task())),
        ?assertEqual(0, rqm_listener_guard:work_count())
    after
        stop_listener_guard(Guard)
    end.

%% A suspension that fails part way resumes the listeners it suspended,
%% and only those, unless an earlier suspension still watches them (#296).
%% A listener added since that earlier suspension is not watched by it, so
%% it is resumed (#301). Listeners are compared by address and port, which
%% their ranch ref is made of: a watched listener restarted with another
%% record is still watched.
guard_undoes_partial_suspend_test(_Config) ->
    L1 = #listener{node = node(), protocol = amqp, host = "h", ip_address = {0, 0, 0, 0}, port = 1},
    L1Restarted = L1#listener{host = "other"},
    L2 = #listener{node = node(), protocol = amqp, host = "h", ip_address = {0, 0, 0, 0}, port = 2},
    Guard = start_listener_guard(),
    try
        ok = meck:expect(rqm_util, suspend_each_non_http_listener, fun() ->
            {error, failed, [L2]}
        end),
        First = coordinator(),
        ?assertEqual({error, failed}, rqm_listener_guard:suspend({First, migration_id(1)})),
        assert_resumed([L2]),
        assert_not_resumed(),
        ok = meck:expect(rqm_util, suspend_each_non_http_listener, fun() -> {ok, [L1]} end),
        {ok, [L1], _} = rqm_listener_guard:suspend({First, migration_id(2)}),
        ok = meck:expect(rqm_util, suspend_each_non_http_listener, fun() ->
            {error, failed, [L1Restarted, L2]}
        end),
        Second = coordinator(),
        ?assertEqual({error, failed}, rqm_listener_guard:suspend({Second, migration_id(3)})),
        assert_resumed([L2]),
        assert_not_resumed(),
        ok = stop_coordinator(First),
        assert_resumed([L1])
    after
        stop_listener_guard(Guard)
    end.

%% A failed suspension reports the listeners it suspended before the
%% failure, and still tries the rest (#296).
suspend_each_reports_suspended_test(_Config) ->
    L1 = #listener{
        node = node(), protocol = amqp, host = "h", ip_address = {127, 0, 0, 1}, port = 1
    },
    L2 = #listener{
        node = node(), protocol = amqp, host = "h", ip_address = {127, 0, 0, 1}, port = 2
    },
    L3 = #listener{
        node = node(), protocol = mqtt, host = "h", ip_address = {127, 0, 0, 1}, port = 3
    },
    Http = #listener{
        node = node(), protocol = http, host = "h", ip_address = {127, 0, 0, 1}, port = 4
    },
    ok = meck:new(rabbit_networking, [passthrough, no_link]),
    ok = meck:expect(rabbit_networking, node_client_listeners, fun(_) -> [L1, L2, Http, L3] end),
    ok = meck:new(ranch, [no_link]),
    ok = meck:expect(ranch, suspend_listener, fun(Ref) ->
        case Ref =:= rabbit_networking:ranch_ref({127, 0, 0, 1}, 2) of
            true -> {error, failed};
            false -> ok
        end
    end),
    ?assertEqual(
        {error, {error, failed}, [L1, L3]}, rqm_util:suspend_each_non_http_listener()
    ),
    ?assertEqual({error, {error, failed}}, rqm_util:suspend_non_http_listeners()),
    ?assertEqual(6, meck:num_calls(ranch, suspend_listener, '_')).

%% Two recorded listeners of a dual-stack Web MQTT listener with no `ip' set,
%% which share one ranch listener, the first one's.
dual_stack_web_listeners() ->
    [
        #listener{
            node = node(), protocol = 'http/web-mqtt', host = "h", ip_address = Ip, port = 15675
        }
     || Ip <- [{0, 0, 0, 0, 0, 0, 0, 0}, {0, 0, 0, 0}]
    ].

mock_ranch_listeners(KnownRefs) ->
    ok = meck:new(ranch_server, [no_link]),
    ok = meck:expect(ranch_server, get_listener_sups, fun() ->
        [{Ref, self()} || Ref <- KnownRefs]
    end),
    ok = meck:new(ranch, [no_link]),
    Known = fun(Ref) ->
        case lists:member(Ref, KnownRefs) of
            true -> ok;
            false -> error(badarg)
        end
    end,
    ok = meck:expect(ranch, suspend_listener, Known),
    ok = meck:expect(ranch, resume_listener, Known).

%% A recorded listener that has no ranch listener of its own is skipped when
%% listeners are suspended and resumed, instead of failing them (#323).
unknown_ranch_listener_skipped_test(_Config) ->
    [L1, L2] = Listeners = dual_stack_web_listeners(),
    ok = meck:new(rabbit_networking, [passthrough, no_link]),
    ok = meck:expect(rabbit_networking, node_client_listeners, fun(_) -> Listeners end),
    Ref1 = rabbit_networking:ranch_ref(L1#listener.ip_address, 15675),
    Ref2 = rabbit_networking:ranch_ref(L2#listener.ip_address, 15675),
    ok = mock_ranch_listeners([Ref1]),
    ?assertEqual({ok, Listeners}, rqm_util:suspend_each_non_http_listener()),
    ?assertEqual({ok, Listeners}, rqm_util:resume_non_http_listeners(Listeners)),
    ?assert(meck:called(ranch, suspend_listener, [Ref1])),
    ?assert(meck:called(ranch, suspend_listener, [Ref2])),
    ?assert(meck:called(ranch, resume_listener, [Ref1])).

%% A listener ranch does not know that shares no other listener's ranch
%% listener fails the suspension, as it could still be accepting clients.
lone_unknown_ranch_listener_fails_test(_Config) ->
    [_L1, L2] = dual_stack_web_listeners(),
    ok = meck:new(rabbit_networking, [passthrough, no_link]),
    ok = meck:expect(rabbit_networking, node_client_listeners, fun(_) -> [L2] end),
    Ref2 = rabbit_networking:ranch_ref(L2#listener.ip_address, 15675),
    ok = mock_ranch_listeners([]),
    ?assertEqual(
        {error, {error, {unknown_ranch_ref, Ref2}}, []},
        rqm_util:suspend_each_non_http_listener()
    ).

%% A badarg for a ref that ranch does know is not taken as a missing listener.
known_ranch_listener_badarg_raises_test(_Config) ->
    [L1, _L2] = Listeners = dual_stack_web_listeners(),
    ok = meck:new(rabbit_networking, [passthrough, no_link]),
    ok = meck:expect(rabbit_networking, node_client_listeners, fun(_) -> Listeners end),
    Ref1 = rabbit_networking:ranch_ref(L1#listener.ip_address, 15675),
    ok = mock_ranch_listeners([Ref1]),
    ok = meck:expect(ranch, suspend_listener, fun(_) -> error(badarg) end),
    ?assertError(badarg, rqm_util:suspend_each_non_http_listener()).

%% A drained node keeps the listeners a failed suspension suspended.
guard_keeps_partial_suspend_while_draining_test(_Config) ->
    Guard = start_listener_guard(),
    try
        ok = meck:new(rabbit_maintenance, [no_link]),
        ok = meck:expect(rabbit_maintenance, is_being_drained_local_read, fun(_) -> true end),
        ok = meck:expect(rqm_util, suspend_each_non_http_listener, fun() ->
            {error, failed, [l2]}
        end),
        Coordinator = coordinator(),
        ?assertEqual(
            {error, failed}, rqm_listener_guard:suspend({Coordinator, migration_id(1)})
        ),
        assert_not_resumed(),
        ?assert(meck:called(rabbit_maintenance, is_being_drained_local_read, [node()]))
    after
        stop_listener_guard(Guard)
    end.

%% The loss of an older coordinator, or a release with its token, leaves the
%% newer migration's suspension in place; a released suspension is not resumed.
guard_keeps_newer_suspension_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Old = coordinator(),
        {ok, [l1], OldToken} = rqm_listener_guard:suspend({Old, migration_id(1)}),
        New = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({New, migration_id(2)}),
        ok = stop_coordinator(Old),
        ok = rqm_listener_guard:release(OldToken),
        assert_not_resumed(),
        ok = stop_coordinator(New),
        assert_resumed([l1]),
        Released = coordinator(),
        {ok, [l1], Token} = rqm_listener_guard:suspend({Released, migration_id(3)}),
        ok = rqm_listener_guard:release(Token),
        ok = stop_coordinator(Released),
        assert_not_resumed()
    after
        stop_listener_guard(Guard)
    end.

%% A preparation for an older migration than one this node has already
%% suspended its listeners for is refused, and so is that migration's
%% dispatch; the newer suspension is kept.
guard_refuses_older_migration_test(_Config) ->
    Guard = start_listener_guard(),
    try
        New = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({New, migration_id(2)}),
        Old = coordinator(),
        ?assertEqual(
            {error, {superseded, migration_id(2)}},
            rqm_listener_guard:suspend({Old, migration_id(1)})
        ),
        ?assertEqual(1, meck:num_calls(rqm_util, suspend_each_non_http_listener, [])),
        ?assertEqual(
            {error, coordinator_lost}, rqm_listener_guard:work_begin({Old, migration_id(1)})
        ),
        ok = stop_coordinator(Old),
        assert_not_resumed(),
        ok = stop_coordinator(New),
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

%% A preparation that runs after its coordinator ended suspends nothing.
guard_refuses_ended_coordinator_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        ok = stop_coordinator(Coordinator),
        ?assertEqual(
            {error, coordinator_lost},
            rqm_listener_guard:suspend({Coordinator, migration_id(1)})
        ),
        ?assertEqual(0, meck:num_calls(rqm_util, suspend_each_non_http_listener, [])),
        ?assertEqual(
            {error, coordinator_lost}, rqm_listener_guard:work_begin({Coordinator, migration_id(1)})
        )
    after
        stop_listener_guard(Guard)
    end.

%% A dispatch is refused only when its coordinator is known to be lost, not
%% because this node holds no suspension for it.
guard_refuses_work_only_for_lost_coordinator_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        {ok, T1} = rqm_listener_guard:work_begin({Coordinator, migration_id(1)}),
        ok = rqm_listener_guard:work_done(T1),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        {ok, T2} = rqm_listener_guard:work_begin({Coordinator, migration_id(1)}),
        ok = rqm_listener_guard:work_done(T2),
        ok = stop_coordinator(Coordinator),
        assert_resumed([l1]),
        ?assertEqual(
            {error, coordinator_lost}, rqm_listener_guard:work_begin({Coordinator, migration_id(1)})
        )
    after
        stop_listener_guard(Guard)
    end.

%% A failed migration tells each node it has ended: the node resumes the
%% listeners it suspended for it once its own work ends, and refuses a later
%% suspension or dispatch for it, but not for another migration from the
%% same process (#234).
guard_coordinator_done_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        {ok, Ticket} = rqm_listener_guard:work_begin({Coordinator, migration_id(1)}),
        ok = rqm_listener_guard:coordinator_done({Coordinator, migration_id(0)}),
        ok = rqm_listener_guard:coordinator_done({Coordinator, migration_id(1)}),
        assert_not_resumed(),
        ok = rqm_listener_guard:work_done(Ticket),
        assert_resumed([l1]),
        ?assertEqual(
            {error, coordinator_lost}, rqm_listener_guard:suspend({Coordinator, migration_id(1)})
        ),
        ?assertEqual(
            {error, coordinator_lost},
            rqm_listener_guard:work_begin({Coordinator, migration_id(1)})
        ),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(2)}),
        {ok, Next} = rqm_listener_guard:work_begin({Coordinator, migration_id(2)}),
        ok = rqm_listener_guard:work_done(Next),
        ok = rqm_listener_guard:coordinator_done({Coordinator, migration_id(3)}),
        ?assertEqual(
            {error, coordinator_lost}, rqm_listener_guard:suspend({Coordinator, migration_id(3)})
        ),
        ok = stop_coordinator(Coordinator),
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

%% With no guard running, a failed migration resumes the node's listeners at
%% once, as before the guard.
coordinator_done_without_guard_test(_Config) ->
    Self = self(),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    ok = meck:expect(rqm_util, resume_all_non_http_listeners, fun() ->
        Self ! resumed_all,
        {ok, []}
    end),
    ok = rqm_listener_guard:coordinator_done({self(), migration_id(1)}),
    receive
        resumed_all -> ok
    after 0 -> ct:fail(not_resumed)
    end.

%% A lost connection to a coordinator that is still running does not resume
%% the listeners; the guard watches the coordinator again.
guard_keeps_suspension_on_lost_connection_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        MRef = guard_monitor(),
        Guard ! {'DOWN', MRef, process, Coordinator, noconnection},
        ok = wait_for_new_guard_monitor(MRef, 50),
        assert_not_resumed(),
        ok = stop_coordinator(Coordinator),
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

wait_for_new_guard_monitor(_MRef, 0) ->
    ct:fail(coordinator_not_monitored_again);
wait_for_new_guard_monitor(MRef, N) ->
    case guard_monitor() of
        New when is_reference(New), New =/= MRef ->
            ok;
        _ ->
            timer:sleep(50),
            wait_for_new_guard_monitor(MRef, N - 1)
    end.

%% A coordinator whose node stays out of reach is taken as lost, but only
%% after the unreachable limit (1 s under TEST).
guard_resumes_after_coordinator_unreachable_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = unreachable_pid(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        assert_not_resumed(),
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

%% A node that is being drained keeps its listeners suspended.
guard_skips_resume_while_draining_test(_Config) ->
    Guard = start_listener_guard(),
    try
        ok = meck:new(rabbit_maintenance, [no_link]),
        ok = meck:expect(rabbit_maintenance, is_being_drained_local_read, fun(_) -> true end),
        Coordinator = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        ok = stop_coordinator(Coordinator),
        assert_not_resumed(),
        ?assert(meck:called(rabbit_maintenance, is_being_drained_local_read, [node()]))
    after
        stop_listener_guard(Guard)
    end.

%% A listener that can't be resumed does not keep the others suspended.
guard_resumes_each_listener_test(_Config) ->
    Guard = start_listener_guard(),
    Self = self(),
    try
        ok = meck:expect(rqm_util, suspend_each_non_http_listener, fun() -> {ok, [l1, l2, l3]} end),
        ok = meck:expect(rqm_util, resume_non_http_listeners, fun
            ([l1]) ->
                error(gone);
            ([l2]) ->
                {error, gone};
            (Listeners) ->
                Self ! {resumed, Listeners},
                {ok, Listeners}
        end),
        Coordinator = coordinator(),
        {ok, [l1, l2, l3], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        ok = stop_coordinator(Coordinator),
        assert_resumed([l3])
    after
        stop_listener_guard(Guard)
    end.

%% Listeners the migration restored itself are not resumed again when the
%% coordinator later goes down.
restore_releases_guard_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        {ok, [l1], Token} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        State = #{
            node() => #{
                connection_preparation_state => #{
                    node => node(),
                    vhost => <<"/">>,
                    suspended_listeners => [l1],
                    guard_token => Token
                }
            }
        },
        #{node() := #{connection_preparation_state := ConnectionState}} = State,
        {ok, _} = rqm_node_prepare:restore_connection_listeners(ConnectionState),
        assert_resumed([l1]),
        ok = stop_coordinator(Coordinator),
        assert_not_resumed()
    after
        stop_listener_guard(Guard)
    end.

late_state(Token) ->
    #{
        node() => #{
            connection_preparation_state => #{
                node => node(),
                vhost => <<"/">>,
                suspended_listeners => [l1],
                guard_token => Token,
                migration_id => migration_id(1)
            }
        }
    }.

%% A node that prepared after its migration failed, and whose guard resumed
%% it, is not resumed a second time by the cleanup (#234).
late_preparation_left_to_guard_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        {ok, [l1], Token} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        ok = rqm_listener_guard:coordinator_done({Coordinator, migration_id(1)}),
        assert_resumed([l1]),
        ?assertEqual(
            {ok, #{resumed_by => rqm_listener_guard}},
            rqm_node_prepare:resume_preparation_listeners(late_state(Token))
        ),
        assert_not_resumed()
    after
        stop_listener_guard(Guard)
    end.

%% A suspension the guard still holds for a live migration, which it would
%% not resume, is resumed by the cleanup, and released.
late_preparation_resumed_when_guard_does_not_own_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        {ok, [l1], Token} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        {ok, _} = rqm_node_prepare:resume_preparation_listeners(late_state(Token)),
        assert_resumed([l1]),
        ok = stop_coordinator(Coordinator),
        assert_not_resumed()
    after
        stop_listener_guard(Guard)
    end.

%% A late resume that arrives after a newer migration suspended the
%% listeners, as one the cleanup gave up on can, leaves them suspended (#462).
late_resume_after_newer_suspension_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Failed = coordinator(),
        {ok, [l1], Late} = rqm_listener_guard:suspend({Failed, migration_id(1)}),
        Newer = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Newer, migration_id(2)}),
        {ok, _} = rqm_node_prepare:resume_preparation_listeners(late_state(Late)),
        assert_not_resumed(),
        ok = stop_coordinator(Failed),
        assert_not_resumed(),
        ok = stop_coordinator(Newer),
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

%% A suspension the guard does not know, as after it restarted, is resumed
%% by the cleanup.
late_preparation_resumed_without_guard_token_test(_Config) ->
    Guard = start_listener_guard(),
    try
        {ok, _} = rqm_node_prepare:resume_preparation_listeners(late_state(make_ref())),
        assert_resumed([l1]),
        {ok, _} = rqm_node_prepare:resume_preparation_listeners(late_state(undefined)),
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

%% A suspension that raised part way, so that the guard holds none, is
%% undone when the migration ends: every non-HTTP listener is resumed (#287).
guard_resumes_raised_suspend_on_done_test(_Config) ->
    L1 = #listener{
        node = node(), protocol = amqp, host = "h", ip_address = {127, 0, 0, 1}, port = 1
    },
    L2 = #listener{
        node = node(), protocol = amqp, host = "h", ip_address = {127, 0, 0, 1}, port = 2
    },
    Self = self(),
    ok = meck:new(rabbit_networking, [passthrough, no_link]),
    ok = meck:expect(rabbit_networking, node_client_listeners, fun(_) -> [L1, L2] end),
    ok = meck:expect(rabbit_networking, node_listeners, fun(_) -> [L1, L2] end),
    ok = meck:new(ranch, [no_link]),
    Ref2 = rabbit_networking:ranch_ref({127, 0, 0, 1}, 2),
    ok = meck:expect(ranch, suspend_listener, fun
        (Ref) when Ref =:= Ref2 -> error(raised);
        (_) -> ok
    end),
    ok = meck:expect(ranch, resume_listener, fun(Ref) ->
        Self ! {ranch_resumed, Ref},
        ok
    end),
    {ok, Guard} = rqm_listener_guard:start_link(),
    true = unlink(Guard),
    try
        Coordinator = coordinator(),
        Owner = {Coordinator, migration_id(1)},
        ?assertEqual({error, {error, raised}}, rqm_listener_guard:suspend(Owner)),
        ?assertNot(meck:called(ranch, resume_listener, '_')),
        ok = rqm_listener_guard:coordinator_done(Owner),
        Ref1 = rabbit_networking:ranch_ref({127, 0, 0, 1}, 1),
        receive
            {ranch_resumed, Ref1} -> ok
        after 5000 -> ct:fail(first_listener_not_resumed)
        end
    after
        stop_listener_guard(Guard)
    end.

%% The end of a migration leaves alone a suspension held for another, live,
%% migration.
guard_done_leaves_other_suspension_test(_Config) ->
    Guard = start_listener_guard(),
    try
        ok = meck:expect(rqm_util, resume_all_non_http_listeners, fun() ->
            ct:fail(resumed_all)
        end),
        Live = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Live, migration_id(2)}),
        ok = rqm_listener_guard:coordinator_done({coordinator(), migration_id(1)}),
        assert_not_resumed(),
        ok = stop_coordinator(Live),
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

%% Once the migration has ended, tasks of an exited pool that have not
%% started no longer hold the listeners suspended.
guard_done_drops_stranded_tasks_test(_Config) ->
    Guard = start_listener_guard(),
    Pool = fake_pool(rqm_test_pool),
    try
        Coordinator = coordinator(),
        Owner = {Coordinator, migration_id(1)},
        {ok, [l1], _} = rqm_listener_guard:suspend(Owner),
        ok = rqm_listener_guard:submit(rqm_test_pool, waiting_task()),
        _ = next_task(),
        exit(Pool, kill),
        %% The guard learns of the pool's exit from a monitor, so wait until
        %% it has marked the task stranded: otherwise the task still counts as
        %% queued, and only the stranded-task grace period resumes the listeners.
        ok = wait_until(fun() -> rqm_listener_guard:stranded_count() =:= 1 end, 250),
        ?assertEqual(1, rqm_listener_guard:work_count()),
        %% A stranded task finds its migration ended if it starts.
        ?assertNot(rqm_listener_guard:has_work()),
        ok = rqm_listener_guard:coordinator_done(Owner),
        %% The guard resumes the listeners before it replies, so the message
        %% is already here.
        receive
            {resumed, [l1]} -> ok
        after 0 -> ct:fail(not_resumed_at_once)
        end
    after
        stop_fake_pool(Pool),
        stop_listener_guard(Guard)
    end.

%% A guard stopped while it holds a lost migration's suspension resumes it.
guard_resumes_orphaned_on_stop_test(_Config) ->
    Guard = start_listener_guard(),
    Pool = fake_pool(rqm_test_pool),
    try
        Coordinator = coordinator(),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, migration_id(1)}),
        ok = rqm_listener_guard:submit(rqm_test_pool, waiting_task()),
        _ = next_task(),
        ok = stop_coordinator(Coordinator),
        assert_not_resumed(),
        ok = stop_listener_guard(Guard),
        assert_resumed([l1])
    after
        stop_fake_pool(Pool)
    end.

%% A dispatch that reaches a node after its coordinator was lost does not
%% start that node's queues.
dispatch_refused_after_coordinator_lost_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        Opts = node_opts(#migration_opts{vhost = <<"/">>}),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, Opts#migration_opts.migration_id}),
        ok = stop_coordinator(Coordinator),
        assert_resumed([l1]),
        Self = self(),
        ok = meck:new(rabbit_db_queue, [no_link]),
        ok = meck:expect(rabbit_db_queue, get_all_by_type_and_node, fun(_, _, _) ->
            Self ! selecting,
            []
        end),
        {ok, CountGatherer} = rqm_gatherer:start_link(),
        {ok, Gatherer} = rqm_gatherer:start_link(),
        ok = rqm_gatherer:fork(CountGatherer),
        ok = rqm_worker:start_migration_on_node(
            CountGatherer,
            Gatherer,
            all,
            Opts,
            Coordinator
        ),
        ?assertEqual(
            {value, {error, {dispatch_failed, node(), coordinator_lost}}},
            rqm_gatherer:out(CountGatherer)
        ),
        receive
            selecting -> ct:fail(queues_selected)
        after 0 -> ok
        end
    after
        stop_listener_guard(Guard)
    end.

%% A node's listeners stay suspended while its dispatch is still choosing and
%% handing out queues, even if the coordinator is lost meanwhile.
dispatch_holds_listeners_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Coordinator = coordinator(),
        Opts = node_opts(#migration_opts{vhost = <<"/">>}),
        {ok, [l1], _} = rqm_listener_guard:suspend({Coordinator, Opts#migration_opts.migration_id}),
        Self = self(),
        ok = meck:new(rabbit_db_queue, [no_link]),
        ok = meck:expect(rabbit_db_queue, get_all_by_type_and_node, fun(_, _, _) ->
            Self ! {selecting, self()},
            receive
                go -> []
            end
        end),
        {ok, CountGatherer} = rqm_gatherer:start_link(),
        {ok, Gatherer} = rqm_gatherer:start_link(),
        ok = rqm_gatherer:fork(CountGatherer),
        _ = spawn(fun() ->
            ok = rqm_worker:start_migration_on_node(CountGatherer, Gatherer, all, Opts, Coordinator)
        end),
        Dispatch =
            receive
                {selecting, Pid} -> Pid
            after 5000 -> ct:fail(dispatch_not_started)
            end,
        ok = stop_coordinator(Coordinator),
        assert_not_resumed(),
        Dispatch ! go,
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

%% =============================================================================
%% Lost nodes after dispatch (#234, #287)
%% =============================================================================

queue(Name) ->
    rabbit_misc:r(<<"/">>, queue, Name).

%% A gatherer with Forks producers, holding Values.
gatherer_with(Forks, Values) ->
    {ok, G} = rqm_gatherer:start_link(),
    _ = [ok = rqm_gatherer:fork(G) || _ <- lists:seq(1, Forks)],
    _ = [ok = rqm_gatherer:in(G, V) || V <- Values],
    G.

count_wait_reports_lost_node_test(_Config) ->
    G = gatherer_with(3, [{ok, {node_queues, a, [queue(<<"q1">>)]}}, {error, {node_down, b}}]),
    ?assertEqual(
        {node_lost, b, {node_down, b}, #{a => [queue(<<"q1">>)]}},
        rqm_coordinator:wait_for_total_queue_count(G, [a, b, c])
    ).

count_wait_reports_failed_dispatch_test(_Config) ->
    G = gatherer_with(2, [{error, {dispatch_failed, b, {error, boom}}}]),
    ?assertEqual(
        {node_lost, b, {dispatch_failed, b, {error, boom}}, #{}},
        rqm_coordinator:wait_for_total_queue_count(G, [a, b])
    ).

%% A lost node ends the per-queue wait; it is not counted as a queue's result.
queue_wait_reports_lost_node_test(_Config) ->
    G = gatherer_with(3, [ok, {error, {node_down, b}}, ok]),
    ?assertEqual(
        {node_lost, b, {node_down, b}}, rqm_coordinator:wait_for_per_queue_migration_results(G, 3)
    ).

%% A failed run's results come back in the order the queues reported them,
%% so that the migration's error names the first queue to fail (#552).
queue_wait_keeps_failures_in_order_test(_Config) ->
    First = {error, queue(<<"q1">>), message_count_mismatch},
    Second = {error, queue(<<"q2">>), timeout},
    G = gatherer_with(3, [First, ok, Second]),
    {error, Results} = rqm_coordinator:wait_for_per_queue_migration_results(G, 3),
    ?assertEqual([First, ok, Second], Results),
    Text = rqm_migration_error:format_migration_error(
        error, {migration_failed_rollback_pending, {errors, Results}}
    ),
    ?assertNotEqual(nomatch, binary:match(Text, <<"First error: q1 - ">>)).

queue_statuses(Statuses) ->
    ok = meck:new(rqm_db, [no_link]),
    Self = self(),
    ok = meck:expect(rqm_db, get_queue_statuses_for_migration, fun(_) ->
        [
            #queue_migration_status{queue_resource = queue(N), status = S}
         || {N, S} <- Statuses
        ]
    end),
    ok = meck:expect(rqm_db, fail_unfinished_queue, fun(R, _, Error) ->
        Self ! {failed, R, Error},
        {ok, failed}
    end),
    ok = meck:expect(rqm_db, update_migration_failed, fun(_, Error) ->
        Self ! {migration_failed, Error},
        {ok, #queue_migration{}}
    end),
    ok = meck:expect(rqm_db, migration_mode, 1, safe).

failed_queues() ->
    receive
        {failed, R, Error} -> [{R, Error} | failed_queues()]
    after 0 -> []
    end.

%% Queue leaders, as #{Name => Node}, for queues no node reported.
queue_leaders(Leaders) ->
    ok = meck:new(rabbit_amqqueue, [passthrough, no_link]),
    ok = meck:expect(rabbit_amqqueue, lookup, fun(#resource{name = Name}) ->
        case Leaders of
            #{Name := Node} -> {ok, Node};
            #{} -> {error, not_found}
        end
    end),
    ok = meck:new(amqqueue, [passthrough, no_link]),
    ok = meck:expect(amqqueue, get_pid, fun(Node) -> fake_pid(Node) end).

%% A pid on Node, for node/1.
fake_pid(Node) ->
    Name = atom_to_binary(Node),
    binary_to_term(<<131, 88, 119, (byte_size(Name)), Name/binary, 1:32, 0:32, 1:32>>).

%% The shovels cleared, as queue names.
mock_shovel_clear() ->
    Self = self(),
    ok = meck:new(rabbit_runtime_parameters, [passthrough, no_link]),
    ok = meck:expect(rabbit_runtime_parameters, lookup, fun(_, _, _) -> not_found end),
    ok = meck:new(rqm_shovel, [passthrough, no_link]),
    ok = meck:expect(rqm_shovel, stop_if_running, fun(_, Name) ->
        Self ! {shovel_cleared, Name},
        ok
    end).

cleared_shovels() ->
    receive
        {shovel_cleared, Name} -> [Name | cleared_shovels()]
    after 0 -> []
    end.

%% The lost node's own report says which of the unfinished queues are its.
lost_node_queues_from_its_report_test(_Config) ->
    queue_statuses([
        {<<"b1">>, in_progress},
        {<<"b2">>, completed},
        {<<"b3">>, pending},
        {<<"a1">>, in_progress}
    ]),
    NodeQueues = #{
        a => [queue(<<"a1">>)], b => [queue(<<"b1">>), queue(<<"b2">>), queue(<<"b3">>)]
    },
    ?assertEqual(
        [queue(<<"b1">>), queue(<<"b3">>)],
        lists:sort(rqm_coordinator:mark_lost_node_queues(id, [b], NodeQueues))
    ),
    ?assertEqual(
        [{queue(<<"b1">>), {node_lost, b}}, {queue(<<"b3">>), {node_lost, b}}],
        lists:sort(failed_queues())
    ).

%% Without its report, the lost node's queues are the unfinished ones it
%% leads.
lost_node_queues_without_its_report_test(_Config) ->
    queue_statuses([{<<"b1">>, in_progress}, {<<"b2">>, completed}, {<<"a1">>, in_progress}]),
    queue_leaders(#{<<"b1">> => b, <<"b2">> => b, <<"a1">> => b}),
    ?assertEqual(
        [queue(<<"b1">>)], rqm_coordinator:mark_lost_node_queues(id, [b], #{a => [queue(<<"a1">>)]})
    ),
    ?assertEqual([{queue(<<"b1">>), {node_lost, b}}], failed_queues()).

%% A queue of a node that has not reported yet, however long it takes, is
%% not taken for the lost node's (#287).
lost_node_queue_of_live_node_kept_test(_Config) ->
    queue_statuses([{<<"b1">>, pending}, {<<"c1">>, pending}, {<<"x1">>, pending}]),
    queue_leaders(#{<<"b1">> => b, <<"c1">> => c}),
    ?assertEqual([queue(<<"b1">>)], rqm_coordinator:mark_lost_node_queues(id, [b], #{a => []})),
    ?assertEqual([{queue(<<"b1">>), {node_lost, b}}], failed_queues()).

%% A queue that ended between the read and the write keeps its status.
lost_node_queue_ended_meanwhile_kept_test(_Config) ->
    queue_statuses([{<<"b1">>, in_progress}, {<<"b2">>, in_progress}]),
    ok = meck:expect(rqm_db, fail_unfinished_queue, fun
        (#resource{name = <<"b1">>}, _, _) -> {ok, not_unfinished};
        (_, _, _) -> {ok, failed}
    end),
    ?assertEqual(
        [queue(<<"b2">>)],
        rqm_coordinator:mark_lost_node_queues(id, [b], #{b => [queue(<<"b1">>), queue(<<"b2">>)]})
    ).

%% The migration is marked failed before the lost node's queues, so the other
%% nodes' queued queues stop; the gatherers are stopped, the lost queues'
%% shovels cleared, and it raises.
lost_node_fails_migration_test(_Config) ->
    queue_statuses([{<<"b1">>, in_progress}]),
    mock_shovel_clear(),
    {ok, QCG} = rqm_gatherer:start_link(),
    {ok, G} = rqm_gatherer:start_link(),
    ?assertError(
        {node_lost, b, {node_down, b}},
        rqm_coordinator:fail_lost_node(
            {migration_id(1), QCG, G}, [node()], b, {node_down, b}, #{b => [queue(<<"b1">>)]}
        )
    ),
    receive
        {migration_failed, Text} -> ?assertMatch(<<"Node b was lost", _/binary>>, Text)
    after 0 -> ct:fail(migration_not_failed)
    end,
    ?assertEqual([{queue(<<"b1">>), {node_lost, b}}], failed_queues()),
    [{_, {rqm_db, update_migration_failed, _}, _} | _] = [
        H
     || {_, {rqm_db, F, _}, _} = H <- meck:history(rqm_db),
        F =/= get_queue_statuses_for_migration
    ],
    ?assertEqual(
        [<<"migration_b1_p1">>, <<"migration_b1_p2">>], lists:sort(cleared_shovels())
    ),
    ?assertNot(is_process_alive(QCG)),
    ?assertNot(is_process_alive(G)).

%% In unsafe mode the lost node's failed queues have their temporary queues
%% tidied too, as the worker does for a queue that fails (#561).
unsafe_lost_node_tidies_failed_queues_test(_Config) ->
    queue_statuses([{<<"b1">>, in_progress}]),
    ok = meck:expect(rqm_db, migration_mode, 1, unsafe),
    mock_shovel_clear(),
    ok = meck:new(rqm_unsafe, [passthrough, no_link]),
    ok = meck:expect(rqm_unsafe, tidy_failed_queue, 3, ok),
    {ok, QCG} = rqm_gatherer:start_link(),
    {ok, G} = rqm_gatherer:start_link(),
    ?assertError(
        {node_lost, b, {node_down, b}},
        rqm_coordinator:fail_lost_node(
            {migration_id(1), QCG, G}, [node()], b, {node_down, b}, #{b => [queue(<<"b1">>)]}
        )
    ),
    ?assert(meck:called(rqm_unsafe, tidy_failed_queue, [unsafe, queue(<<"b1">>), migration_id(1)])).

%% Every node of the migration that is down when it fails is lost, not only
%% the first one seen.
two_lost_nodes_test(_Config) ->
    C = 'rqm_lost_c@nowhere',
    queue_statuses([{<<"b1">>, in_progress}, {<<"c1">>, pending}, {<<"a1">>, pending}]),
    queue_leaders(#{<<"c1">> => C, <<"a1">> => node()}),
    mock_shovel_clear(),
    {ok, QCG} = rqm_gatherer:start_link(),
    {ok, G} = rqm_gatherer:start_link(),
    ?assertError(
        {node_lost, b, {node_down, b}},
        rqm_coordinator:fail_lost_node(
            {migration_id(1), QCG, G}, [node(), b, C], b, {node_down, b}, #{b => [queue(<<"b1">>)]}
        )
    ),
    ?assertEqual(
        [{queue(<<"b1">>), {node_lost, b}}, {queue(<<"c1">>), {node_lost, C}}],
        lists:sort(failed_queues())
    ).

%% A node whose worker pool exits while it stays connected is reported, as
%% that ends every task it runs (#287).
watch_reports_exited_pool_test(_Config) ->
    Pool = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    true = register(rqm_config:worker_pool_name(), Pool),
    G = gatherer_with(1, []),
    Watch = rqm_dispatch:start_node_watch([G], [node()]),
    try
        exit(Pool, kill),
        ?assertEqual({value, {error, {node_down, node()}}}, rqm_gatherer:out(G))
    after
        rqm_dispatch:stop_node_watch(Watch)
    end.

watch_reports_failed_dispatch_test(_Config) ->
    Pool = fake_pool(rqm_config:worker_pool_name()),
    G1 = gatherer_with(1, []),
    G2 = gatherer_with(1, []),
    Watch = rqm_dispatch:start_node_watch([G1, G2], [node()]),
    try
        {Dispatch, MRef} = rqm_dispatch:spawn_dispatch(
            Watch, node(), {erlang, apply, [fun go_then/1, [boom]]}
        ),
        Dispatch ! go,
        receive
            {'DOWN', MRef, process, Dispatch, boom} -> ok
        after 5000 -> ct:fail(dispatch_not_ended)
        end,
        Expected = {value, {error, {dispatch_failed, node(), boom}}},
        ?assertEqual(Expected, rqm_gatherer:out(G1)),
        ?assertEqual(Expected, rqm_gatherer:out(G2))
    after
        rqm_dispatch:stop_node_watch(Watch),
        stop_gatherers([G1, G2]),
        stop_fake_pool(Pool)
    end.

%% A dispatch that ends normally is not reported; one that exits before the
%% caller sees it still is, as the watch monitors it from its start.
watch_ignores_finished_dispatch_test(_Config) ->
    Pool = fake_pool(rqm_config:worker_pool_name()),
    G1 = gatherer_with(1, []),
    Watch1 = rqm_dispatch:start_node_watch([G1], [node()]),
    try
        {Gone, _} = rqm_dispatch:spawn_dispatch(Watch1, node(), {erlang, exit, [early]}),
        ?assertEqual({value, {error, {dispatch_failed, node(), early}}}, rqm_gatherer:out(G1)),
        ?assertNot(is_process_alive(Gone))
    after
        rqm_dispatch:stop_node_watch(Watch1),
        stop_gatherers([G1])
    end,
    G2 = gatherer_with(1, []),
    Watch2 = rqm_dispatch:start_node_watch([G2], [node()]),
    try
        {Dispatch, MRef} = rqm_dispatch:spawn_dispatch(
            Watch2, node(), {erlang, apply, [fun go_then/1, [normal]]}
        ),
        Dispatch ! go,
        receive
            {'DOWN', MRef, process, Dispatch, normal} -> ok
        end,
        assert_no_value(G2)
    after
        rqm_dispatch:stop_node_watch(Watch2),
        stop_gatherers([G2]),
        stop_fake_pool(Pool)
    end.

%% No value comes from G, which still waits for a producer. G is not read
%% again: the caller that timed out would take its next value.
assert_no_value(G) ->
    ?assertError(
        timeout_or_exit,
        try
            rqm_gatherer:out(G, 200)
        catch
            exit:_ -> error(timeout_or_exit)
        end
    ).

go_then(Reason) ->
    receive
        go -> exit(Reason)
    end.

stop_gatherers(Gs) ->
    lists:foreach(fun(G) -> catch rqm_gatherer:stop(G) end, Gs).

%% A node that runs no worker pool when the watch starts is lost at once.
watch_reports_missing_pool_test(_Config) ->
    G = gatherer_with(1, []),
    Watch = rqm_dispatch:start_node_watch([G], [node()]),
    try
        ?assertEqual({value, {error, {node_down, node()}}}, rqm_gatherer:out(G))
    after
        rqm_dispatch:stop_node_watch(Watch),
        stop_gatherers([G])
    end.

%% Each node is reported once, for its first failure, and a later node too.
%% The second dispatch starts only after the first is reported, so the two
%% exits have a known order (#535).
watch_reports_each_node_once_test(_Config) ->
    Pool = fake_pool(rqm_config:worker_pool_name()),
    Lost = 'rqm_lost_node@nowhere',
    G = gatherer_with(1, []),
    Watch = rqm_dispatch:start_node_watch([G], [node(), Lost]),
    try
        ?assertEqual({value, {error, {node_down, Lost}}}, rqm_gatherer:out(G)),
        {_, _} = rqm_dispatch:spawn_dispatch(Watch, node(), {erlang, exit, [first]}),
        ?assertEqual({value, {error, {dispatch_failed, node(), first}}}, rqm_gatherer:out(G)),
        {Second, MRef} = rqm_dispatch:spawn_dispatch(Watch, node(), {erlang, exit, [second]}),
        %% Second may have exited before spawn_dispatch/3 monitored it, which
        %% gives noproc.
        receive
            {'DOWN', MRef, process, Second, _} -> ok
        end,
        ok = stop_fake_pool(Pool),
        assert_no_value(G)
    after
        rqm_dispatch:stop_node_watch(Watch),
        stop_gatherers([G]),
        stop_fake_pool(Pool)
    end.

%% A dispatch that raises reports its failure, so the coordinator does not
%% wait for its count (#287).
dispatch_raise_reports_failure_test(_Config) ->
    ok = meck:new(rabbit_db_queue, [no_link]),
    ok = meck:expect(rabbit_db_queue, get_all_by_type_and_node, fun(_, _, _) -> error(boom) end),
    {ok, QCG} = rqm_gatherer:start_link(),
    {ok, G} = rqm_gatherer:start_link(),
    ok = rqm_gatherer:fork(QCG),
    ok = rqm_worker:start_migration_on_node(
        QCG, G, all, node_opts(#migration_opts{vhost = <<"/">>}), self()
    ),
    Failed = {value, {error, {dispatch_failed, node(), {error, boom}}}},
    ?assertEqual(Failed, rqm_gatherer:out(QCG)),
    ?assertEqual(empty, rqm_gatherer:out(QCG)),
    ?assertEqual(Failed, rqm_gatherer:out(G)),
    stop_gatherers([QCG, G]).

%% A dispatch that fails after reporting its queues, as when no worker pool
%% runs for them, reports its failure to the per-queue wait too (#287).
dispatch_raise_after_count_reports_failure_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Q = scope_queue(<<"m.ok">>, #{leader => node()}),
        mock_classic_queues([Q]),
        ok = meck:new(rqm_db, [no_link]),
        ok = meck:expect(rqm_db, update_migration_with_queues, fun(_, Qs, _) ->
            {atomic, {ok, length(Qs)}}
        end),
        {ok, QCG} = rqm_gatherer:start_link(),
        {ok, G} = rqm_gatherer:start_link(),
        ok = rqm_gatherer:fork(QCG),
        ok = rqm_worker:start_migration_on_node(
            QCG, G, all, node_opts(#migration_opts{vhost = <<"/">>}), self()
        ),
        Failed =
            {value, {error, {dispatch_failed, node(), {error, {worker_pool_not_running, node()}}}}},
        ?assertEqual(
            {value, {ok, {node_queues, node(), [amqqueue:get_name(Q)]}}}, rqm_gatherer:out(QCG)
        ),
        ?assertEqual(Failed, rqm_gatherer:out(QCG)),
        ?assertEqual(Failed, rqm_gatherer:out(G)),
        stop_gatherers([QCG, G])
    after
        stop_listener_guard(Guard)
    end.

%% A dispatch refused because its coordinator is lost is a failed dispatch,
%% which the count wait ends on (#287).
dispatch_refused_reports_failed_dispatch_test(_Config) ->
    G = gatherer_with(1, [{error, {dispatch_failed, b, coordinator_lost}}]),
    ?assertEqual(
        {node_lost, b, {dispatch_failed, b, coordinator_lost}, #{}},
        rqm_coordinator:wait_for_total_queue_count(G, [b])
    ).

restore_wait_ends_on_lost_node_test(_Config) ->
    G = gatherer_with(2, [{ok, #{a => restored}}, {error, {node_down, b}}]),
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    ?assertEqual(
        {incomplete, #{a => restored}, {node_down, b}},
        rqm_prepare:collect_restore_results(G, 2, #{}, Deadline)
    ).

restore_wait_is_bounded_test(_Config) ->
    G = gatherer_with(2, [{ok, #{a => restored}}]),
    Deadline = erlang:monotonic_time(millisecond) + 200,
    ?assertEqual(
        {incomplete, #{a => restored}, timeout},
        rqm_prepare:collect_restore_results(G, 2, #{}, Deadline)
    ),
    ?assertNot(is_process_alive(G)).

%% A node lost after it reported its restore does not make it incomplete.
restore_wait_ignores_reported_lost_node_test(_Config) ->
    G = gatherer_with(
        2, [{ok, #{a => restored}}, {error, {node_down, a}}, {ok, #{b => restored}}]
    ),
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    ?assertEqual(
        {ok, #{a => restored, b => restored}},
        rqm_prepare:collect_restore_results(G, 2, #{}, Deadline)
    ),
    ?assertNot(is_process_alive(G)).

%% The other nodes' results are still collected after a node is lost, and a
%% node counted lost that still reports is not counted twice.
restore_wait_counts_late_report_test(_Config) ->
    G = gatherer_with(
        3,
        [
            {error, {node_down, a}},
            {ok, #{a => restored}},
            {ok, #{b => restored}},
            {error, {node_down, c}}
        ]
    ),
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    ?assertEqual(
        {incomplete, #{a => restored, b => restored}, {node_down, c}},
        rqm_prepare:collect_restore_results(G, 3, #{}, Deadline)
    ).

%% Fewer results than nodes, with nothing left to come, is incomplete.
restore_wait_reports_missing_results_test(_Config) ->
    {ok, G} = rqm_gatherer:start_link(),
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    ?assertEqual(
        {incomplete, #{}, missing_results}, rqm_prepare:collect_restore_results(G, 1, #{}, Deadline)
    ),
    ?assertNot(is_process_alive(G)).

restore_wait_stops_gatherer_on_error_test(_Config) ->
    G = gatherer_with(2, [{error, {exit, boom}}]),
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    ?assertThrow(
        {error, {post_migration_restore, {exit, boom}}},
        rqm_prepare:collect_restore_results(G, 2, #{}, Deadline)
    ),
    ?assertNot(is_process_alive(G)).

%% A restore task that exits reports an error, which fails the restore,
%% rather than a value the wait does not know.
restore_task_reports_exit_test(_Config) ->
    ok = meck:new(rqm_pool, [passthrough, no_link]),
    Self = self(),
    ok = meck:expect(rqm_pool, submit_async, fun(_, Fun) ->
        Self ! {task, Fun},
        ok
    end),
    ok = meck:new(rqm_util, [passthrough, no_link]),
    ok = meck:expect(rqm_util, resume_non_http_listeners, fun(_) -> exit(gone) end),
    {ok, G} = rqm_gatherer:start_link(),
    %% The coordinator counts the node's restore before it dispatches it.
    ok = rqm_gatherer:fork(G),
    State = #{
        connection_preparation_state => #{
            node => node(), vhost => <<"/">>, suspended_listeners => [l1]
        }
    },
    ok = rqm_node_prepare:start_post_migration_restore_on_node(G, State, <<"/">>),
    Task = next_task(),
    ok = Task(),
    ?assertEqual({value, {error, {exit, gone}}}, rqm_gatherer:out(G)),
    stop_gatherers([G]).

%% The coordinator counts each node's restore on the gatherer before it
%% dispatches it, so the dispatch makes no call back to the coordinator, and
%% the wait for results blocks for a node whose task has not run yet rather
%% than finding nothing to wait for (#480).
restore_counts_nodes_before_dispatch_test(_Config) ->
    Pool = fake_pool(rqm_config:worker_pool_name()),
    ok = meck:new(rqm_gatherer, [passthrough, no_link]),
    {ok, G} = rqm_gatherer:start_link(),
    Watch = rqm_dispatch:start_node_watch([G], [node()]),
    State = #{
        node() => #{
            connection_preparation_state => #{
                node => node(), vhost => <<"/">>, suspended_listeners => []
            }
        }
    },
    try
        ok = rqm_prepare:start_post_migration_restore_on_each_node(
            [node()], Watch, G, State, <<"/">>
        ),
        _Task = next_task(),
        Self = self(),
        ?assertEqual(
            [Self], [P || {P, {rqm_gatherer, fork, _}, _} <- meck:history(rqm_gatherer)]
        ),
        _ = spawn(fun() ->
            timer:sleep(300),
            ok = rqm_gatherer:in(G, {ok, #{node() => restored}}),
            ok = rqm_gatherer:finish(G)
        end),
        Deadline = erlang:monotonic_time(millisecond) + 5000,
        ?assertEqual(
            {ok, #{node() => restored}}, rqm_prepare:collect_restore_results(G, 1, #{}, Deadline)
        )
    after
        rqm_dispatch:stop_node_watch(Watch),
        stop_gatherers([G]),
        stop_fake_pool(Pool)
    end.

%% A node whose restore dispatch failed, as the node watch reports it, leaves
%% the restore incomplete; the other nodes' results are still collected (#480).
restore_wait_ends_on_failed_dispatch_test(_Config) ->
    G = gatherer_with(
        2, [{ok, #{a => restored}}, {error, {dispatch_failed, b, boom}}]
    ),
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    ?assertEqual(
        {incomplete, #{a => restored}, {dispatch_failed, b, boom}},
        rqm_prepare:collect_restore_results(G, 2, #{}, Deadline)
    ),
    ?assertNot(is_process_alive(G)).

%% A restore that failed on a node still fails the migration, as before.
restore_wait_raises_on_error_test(_Config) ->
    G = gatherer_with(1, [{error, {boom, []}}]),
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    ?assertThrow(
        {error, {post_migration_restore, {boom, []}}},
        rqm_prepare:collect_restore_results(G, 1, #{}, Deadline)
    ).

%% The migration's end reaches each node's guard, which resumes what it
%% suspended for the migration once its own work ends.
end_migration_resumes_through_guard_test(_Config) ->
    Guard = start_listener_guard(),
    try
        Id = migration_id(1),
        {ok, [l1], _} = rqm_listener_guard:suspend({self(), Id}),
        ok = rqm_prepare:end_migration_on_nodes([node()], Id),
        assert_resumed([l1])
    after
        stop_listener_guard(Guard)
    end.

%% A failed dispatch is named as such, with its cause; the node still runs.
dispatch_failed_error_text_test(_Config) ->
    Text = rqm_migration_error:format_migration_error(
        error, {node_lost, 'rabbit@b', {dispatch_failed, 'rabbit@b', {error, boom}}}
    ),
    ?assertMatch(
        <<"The migration's dispatch on node rabbit@b failed (error:boom).", _/binary>>, Text
    ),
    ?assertNotEqual(nomatch, binary:match(Text, <<"check every queue before starting again">>)).

node_lost_error_text_test(_Config) ->
    Text = rqm_migration_error:format_migration_error(
        error, {node_lost, 'rabbit@b', {node_down, 'rabbit@b'}}
    ),
    ?assertMatch(<<"Node rabbit@b was lost during the migration.", _/binary>>, Text),
    ?assertNotEqual(nomatch, binary:match(Text, <<"check every queue before starting again">>)).

%% =============================================================================
%% Failure reporting (#220)
%% =============================================================================

%% The rollback hint names the EBS snapshots recorded on the migration, and
%% only those: a migration not in the database, or with no snapshots or only
%% tar archives and none-mode placeholders recorded, has none.
kept_ebs_snapshot_ids_test(_Config) ->
    Kept = [
        {node(), <<"snap-1">>, <<"vol-1">>, <<"i-1">>},
        {'other@host', <<"snap-2">>, <<"vol-2">>, <<"i-2">>}
    ],
    ok = meck:new(rqm_db, [no_link]),
    lists:foreach(
        fun({Lookup, Expected}) ->
            ok = meck:expect(rqm_db, get_migration, fun(id) -> Lookup end),
            ?assertEqual(Expected, lists:sort(rqm_coordinator:kept_ebs_snapshot_ids(id)))
        end,
        [
            {{ok, #queue_migration{id = id, snapshots = Kept}}, [<<"snap-1">>, <<"snap-2">>]},
            {{ok, #queue_migration{id = id, snapshots = []}}, []},
            {{error, not_found}, []}
        ]
    ).

%% Tar archives are recorded with their path in place of a snapshot id, and
%% none mode records a placeholder. Neither is an EBS snapshot.
kept_ebs_snapshot_ids_other_modes_test(_Config) ->
    Recorded = [
        {node(), <<"/tmp/a.tar">>, <<"/tmp/a.tar">>, <<>>},
        {'other@host', <<"none">>, <<"none">>, <<>>}
    ],
    ok = meck:new(rqm_db, [no_link]),
    ok = meck:expect(rqm_db, get_migration, fun(id) ->
        {ok, #queue_migration{id = id, snapshots = Recorded}}
    end),
    ?assertEqual([], rqm_coordinator:kept_ebs_snapshot_ids(id)).

%% A failure in the queue migration step points at the kept EBS snapshots; a
%% failed preparation, whose snapshots are deleted, does not (#220).
rollback_hint_only_after_queue_migration_failure_test(_Config) ->
    Id = {erlang:system_time(), node()},
    ok = meck:new(rqm_db, [no_link]),
    ok = meck:expect(rqm_db, create_migration, fun(_, _, _, _, _, _, safe) -> {ok, created} end),
    ok = meck:expect(rqm_db, get_migration, fun(_) ->
        {ok, #queue_migration{
            id = Id, snapshots = [{node(), <<"snap-1">>, <<"vol-1">>, <<"i-1">>}]
        }}
    end),
    ok = meck:expect(rqm_db, update_migration_failed, fun(_, _) -> {ok, failed} end),
    %% No queues for the length limit check after preparation (#436).
    mock_classic_queues([]),
    Opts0 = eligible_count_opts(undefined, []),
    Opts = Opts0#migration_opts{mode = migration, migration_id = Id},
    %% Preparation starts the first gatherer and the queue migration step the
    %% second. Fail the one given.
    Hints = fun(FailingStart) ->
        Starts = counters:new(1, []),
        ok = meck:new(rqm_gatherer, [passthrough, no_link]),
        ok = meck:expect(rqm_gatherer, start_link, fun() ->
            ok = counters:add(Starts, 1, 1),
            case counters:get(Starts, 1) of
                FailingStart -> {error, gatherer_test};
                _ -> meck:passthrough([])
            end
        end),
        Logged = capture_log_messages(fun() ->
            ?assertMatch({error, _}, rqm_start:start_with_lock({?MODULE, self()}, [], Opts))
        end),
        ok = meck:unload(rqm_gatherer),
        [M || M <- Logged, string:find(M, "can be used for rollback") =/= nomatch]
    end,
    ?assertEqual([], Hints(1)),
    ?assertMatch(["rqm: EBS snapshot can be used for rollback if needed: snap-1"], Hints(2)).

%% After a failed preparation, a snapshot the cleanup keeps is named at
%% WARNING, because nothing else records it (#220).
kept_preparation_snapshots_are_named_test(_Config) ->
    ok = application:set_env(rabbitmq_queue_migration, cleanup_snapshots_on_success, false),
    Prepared = #{node() => #{ebs_snapshot_state => {<<"snap-kept">>, <<"vol-1">>, <<"i-1">>}}},
    Logged = capture_log_messages(fun() ->
        ok = rqm_prepare:clean_up_preparation_snapshots(Prepared)
    end),
    ?assertMatch(
        [_],
        [M || M <- Logged, string:find(M, "keeping snapshots: snap-kept") =/= nomatch]
    ).

%% The messages logged while Fun runs, formatted
capture_log_messages(Fun) ->
    HandlerId = list_to_atom(
        "rqm_test_capture_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = logger:add_handler(HandlerId, ?MODULE, #{config => #{pid => self()}}),
    try
        Fun()
    after
        ok = logger:remove_handler(HandlerId)
    end,
    collect_log_messages([]).

collect_log_messages(Acc) ->
    receive
        {captured_log, Message} -> collect_log_messages([Message | Acc])
    after 0 -> lists:reverse(Acc)
    end.

%% logger handler callback for capture_log_messages/1
log(#{msg := Msg}, #{config := #{pid := Pid}}) ->
    Text =
        case Msg of
            {report, Report} -> io_lib:format("~tp", [Report]);
            {string, String} -> String;
            {Format, Args} -> io_lib:format(Format, Args)
        end,
    Pid ! {captured_log, unicode:characters_to_list(Text)},
    ok.

%% A request that finds the init-state server busy gets a 503 with a body
%% that says so, not a 500 from the call's exit.
service_available_init_state_timeout_test(_Config) ->
    ok = meck:new(rqm_init_state, [passthrough, no_link]),
    ok = meck:expect(rqm_init_state, status_detail, fun() ->
        exit({timeout, {gen_server, call, [rqm_init_state, status_detail]}})
    end),
    {false, Req, State} = rqm_mgmt:service_available(#{}, {status, context}),
    ?assertEqual({status, context}, State),
    ?assertEqual(<<"application/json">>, maps:get(<<"content-type">>, maps:get(resp_headers, Req))),
    Body = rabbit_json:decode(iolist_to_binary(maps:get(resp_body, Req))),
    ?assertMatch(#{<<"status">> := <<"unavailable">>, <<"reason">> := _}, Body),
    %% So does a server that is not running.
    ok = meck:expect(rqm_init_state, status_detail, fun() ->
        exit({noproc, {gen_server, call, [rqm_init_state, status_detail]}})
    end),
    ?assertMatch({false, _, {status, context}}, rqm_mgmt:service_available(#{}, {status, context})),
    %% Other exits still propagate.
    ok = meck:expect(rqm_init_state, status_detail, fun() -> exit(boom) end),
    ?assertExit(boom, rqm_mgmt:service_available(#{}, {status, context})).

%% =============================================================================
%% Application start
%% =============================================================================

%% When rqm_sup fails to start during broker boot, the application still
%% starts, with a supervisor that has no children, and the plugin reports
%% that it failed, with the error (#341).
app_start_survives_sup_error_test(_Config) ->
    ok = mock_broker_booting(true),
    ok = meck:new(rqm_sup, [no_link]),
    ok = meck:expect(rqm_sup, start_link, fun() -> {error, boom} end),
    assert_started_failed("rqm_sup:start_link/0 returned {error, boom}").

app_start_survives_sup_ignore_test(_Config) ->
    ok = mock_broker_booting(true),
    ok = meck:new(rqm_sup, [no_link]),
    ok = meck:expect(rqm_sup, start_link, fun() -> ignore end),
    assert_started_failed("rqm_sup:start_link/0 returned `ignore`").

app_start_survives_raise_test(_Config) ->
    ok = mock_broker_booting(true),
    ok = meck:new(rqm_sup, [no_link]),
    ok = meck:expect(rqm_sup, start_link, fun() -> error(boom) end),
    assert_started_failed("application start raised error:boom").

%% Once the broker has booted, as on `rabbitmq-plugins enable`, a failed
%% start is returned as an error, so the command reports it.
app_start_fails_after_boot_test(_Config) ->
    ok = mock_broker_booting(false),
    ok = meck:new(rqm_sup, [no_link]),
    ok = meck:expect(rqm_sup, start_link, fun() -> {error, boom} end),
    ?assertEqual({error, boom}, rqm_app:start(normal, [])),
    ok = meck:expect(rqm_sup, start_link, fun() -> ignore end),
    ?assertEqual({error, rqm_sup_ignored}, rqm_app:start(normal, [])),
    ok = meck:expect(rqm_sup, start_link, fun() -> error(boom) end),
    ?assertEqual({error, {error, boom}}, rqm_app:start(normal, [])),
    ?assertEqual(undefined, rqm_init_state:start_failure_detail()).

%% A recorded start failure is cleared by a later successful start and by
%% stop/1.
app_start_failure_cleared_test(_Config) ->
    ok = mock_broker_booting(true),
    ok = meck:new(rqm_sup, [no_link]),
    ok = meck:expect(rqm_sup, start_link, fun() -> {error, boom} end),
    {ok, Failed} = rqm_app:start(normal, []),
    ok = stop_linked_sup(Failed),
    ?assertMatch(#{status := <<"failed">>}, rqm_init_state:start_failure_detail()),
    ok = rqm_app:stop([]),
    ?assertEqual(undefined, rqm_init_state:start_failure_detail()),
    {ok, Failed1} = rqm_app:start(normal, []),
    ok = stop_linked_sup(Failed1),
    ?assertNotEqual(undefined, rqm_init_state:start_failure_detail()),
    Fake = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    ok = meck:expect(rqm_sup, start_link, fun() -> {ok, Fake} end),
    ?assertEqual({ok, Fake}, rqm_app:start(normal, [])),
    ?assertEqual(undefined, rqm_init_state:start_failure_detail()),
    Fake ! stop.

%% The application master accepts what start/2 returns when rqm_sup fails
%% at boot, so the application starts. The mock fails like a real rqm_sup,
%% whose process exits while linked to its caller. Then, after boot, the
%% start fails. The last part shows this test would catch a start/2 that
%% returned `ignore`.
application_starts_when_sup_fails_test(_Config) ->
    App = rqm_app_start_test,
    ok = mock_broker_booting(true),
    ok = meck:new(rqm_sup, [no_link]),
    ok = meck:expect(rqm_sup, start_link, fun() ->
        proc_lib:start_link(erlang, apply, [
            fun() ->
                proc_lib:init_ack({error, boom}),
                exit({shutdown, boom})
            end,
            []
        ])
    end),
    ok = load_rqm_app_test_application(App),
    try
        ?assertEqual(ok, application:start(App)),
        ?assert(lists:keymember(App, 1, application:which_applications())),
        ?assertEqual(undefined, whereis(rqm_init_state)),
        ?assert(meck:called(rqm_sup, start_link, [])),
        ok = application:stop(App),
        ok = mock_broker_booting(false),
        ?assertMatch({error, _}, application:start(App)),
        ?assertNot(lists:keymember(App, 1, application:which_applications())),
        ok = meck:new(rqm_app, [passthrough, no_link]),
        ok = meck:expect(rqm_app, start, fun(_, _) -> ignore end),
        ?assertMatch({error, {bad_return, _}}, application:start(App))
    after
        _ = application:stop(App),
        _ = application:unload(App)
    end.

%% With the local init-state server not running, the readiness check reports
%% the node `unavailable`, or `failed` after a failed start at boot, instead
%% of exiting, so a start is refused with its usual error and hint (#341).
local_readiness_reports_unavailable_test(_Config) ->
    ok = meck:new(rabbit_nodes, [passthrough, no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node()] end),
    ?assertEqual(undefined, whereis(rqm_init_state)),
    NotReady = {error, {plugin_not_ready_on_nodes, [{node(), unavailable}]}},
    ?assertEqual(NotReady, rqm_checks_plugin:check_plugin_ready_on_all_nodes()),
    Text = rqm_checks_format:format_validation_error(NotReady),
    ?assertNotEqual(nomatch, string:find(Text, atom_to_list(node()))),
    ok = persistent_term:put(?START_FAILURE_KEY, #{started_at => 0, failed_at => 1, error => boom}),
    ?assertEqual(
        {error, {plugin_not_ready_on_nodes, [{node(), failed}]}},
        rqm_checks_plugin:check_plugin_ready_on_all_nodes()
    ),
    _ = persistent_term:erase(?START_FAILURE_KEY),
    %% So does a server that does not answer in time.
    ok = meck:new(rqm_init_state, [passthrough, no_link]),
    ok = meck:expect(rqm_init_state, status, fun() ->
        exit({timeout, {gen_server, call, [rqm_init_state, status]}})
    end),
    ?assertEqual(NotReady, rqm_checks_plugin:check_plugin_ready_on_all_nodes()),
    %% Other exits still propagate.
    ok = meck:expect(rqm_init_state, status, fun() -> exit(boom) end),
    ?assertExit(boom, rqm_checks_plugin:check_plugin_ready_on_all_nodes()).

mock_broker_booting(Booting) ->
    case lists:member(rabbit, meck:mocked()) of
        true -> ok;
        false -> ok = meck:new(rabbit, [passthrough, no_link])
    end,
    ok = meck:expect(rabbit, is_booting, fun() -> Booting end).

load_rqm_app_test_application(App) ->
    application:load(
        {application, App, [
            {description, "rqm_app start test"},
            {vsn, "0"},
            {modules, []},
            {registered, []},
            {applications, [kernel, stdlib]},
            {mod, {rqm_app, []}}
        ]}
    ).

%% Starts the plugin and checks it started without its children and reports
%% that it failed, logging the cause before the line that says the plugin is
%% unavailable.
assert_started_failed(Cause) ->
    Logged = capture_log_messages(fun() ->
        put(rqm_app_start_result, rqm_app:start(normal, []))
    end),
    Result = erase(rqm_app_start_result),
    ?assertMatch({ok, _}, Result),
    {ok, Pid} = Result,
    try
        ?assert(meck:called(rqm_sup, start_link, [])),
        ?assertEqual([], supervisor:which_children(Pid)),
        ?assertEqual(undefined, whereis(rqm_init_state)),
        {false, Req, {status, context}} =
            rqm_mgmt:service_available(#{}, {status, context}),
        Body = rabbit_json:decode(iolist_to_binary(maps:get(resp_body, Req))),
        ?assertMatch(
            #{
                <<"status">> := <<"failed">>,
                <<"attempts">> := 1,
                <<"max_attempts">> := 1,
                <<"started_at">> := _,
                <<"failed_at">> := _,
                <<"error">> := _
            },
            Body
        ),
        %% The reason is in the log only: the body is sent unauthorised.
        ?assertEqual(nomatch, binary:match(maps:get(<<"error">>, Body), <<"boom">>)),
        Indexes = [
            index_of_first(fun(M) -> string:find(M, Text) =/= nomatch end, Logged)
         || Text <- [Cause, "the plugin failed to start and is unavailable"]
        ],
        ?assertMatch([I, J] when is_integer(I) andalso is_integer(J) andalso I < J, Indexes)
    after
        stop_linked_sup(Pid)
    end.

index_of_first(Pred, List) ->
    index_of_first(Pred, List, 1).

index_of_first(_Pred, [], _N) ->
    undefined;
index_of_first(Pred, [H | T], N) ->
    case Pred(H) of
        true -> N;
        false -> index_of_first(Pred, T, N + 1)
    end.

stop_linked_sup(Pid) ->
    true = unlink(Pid),
    MRef = erlang:monitor(process, Pid),
    exit(Pid, shutdown),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    after 5000 -> error({sup_did_not_stop, Pid})
    end.

%% =============================================================================
%% One-time fix of migrations left unfinished by an earlier version (#365)
%% =============================================================================

%% A fresh install has nothing to fix, but still records that the fix ran.
earlier_version_fix_fresh_install_test(_Config) ->
    ok = clear_earlier_version_fix_tables(),
    ?assertEqual({ok, {failed, []}}, rqm_db:fail_unfinished_from_earlier_version()),
    [#queue_migration_meta{value = Marker}] =
        mnesia:dirty_read(queue_migration_meta, earlier_version_fix),
    ?assertMatch(#{failed := [], version := _, node := _, at := _}, Marker),
    ?assertEqual({ok, already_done}, rqm_db:fail_unfinished_from_earlier_version()).

%% in_progress records, and interrupted ones without a completion time, are
%% marked failed with an error that says why. Every other record is left as
%% it is, rollback_pending included.
earlier_version_fix_records_test(_Config) ->
    ok = clear_earlier_version_fix_tables(),
    Done = os:timestamp(),
    InProgress = earlier_version_record(1, in_progress, undefined, undefined),
    Interrupted = earlier_version_record(2, interrupted, undefined, undefined),
    WithError = earlier_version_record(3, in_progress, undefined, <<"disk full">>),
    Kept = [
        earlier_version_record(4, interrupted, Done, undefined),
        earlier_version_record(5, rollback_pending, undefined, <<"queue failed">>),
        earlier_version_record(6, completed, Done, undefined),
        earlier_version_record(7, failed, Done, <<"queue failed">>),
        earlier_version_record(8, rollback_completed, Done, undefined),
        earlier_version_record(9, rollback_skipped, Done, undefined)
    ],
    _ = [ok = mnesia:dirty_write(M) || M <- [InProgress, Interrupted, WithError | Kept]],
    {ok, {failed, Ids}} = rqm_db:fail_unfinished_from_earlier_version(),
    ?assertEqual(
        lists:sort([M#queue_migration.id || M <- [InProgress, Interrupted, WithError]]),
        lists:sort(Ids)
    ),
    Version = rqm_util:plugin_version(),
    lists:foreach(
        fun({#queue_migration{id = Id}, LeftAs}) ->
            {ok, #queue_migration{status = Status, completed_at = CompletedAt, error = Error}} =
                rqm_db:get_migration(Id),
            ?assertEqual(failed, Status),
            ?assertNotEqual(undefined, CompletedAt),
            Expected =
                <<"Left ", LeftAs/binary, " by an earlier plugin version, which did not ",
                    "finish it. Marked failed by the one-time fix when version ", Version/binary,
                    " started on this cluster.">>,
            ?assertEqual(Expected, binary:part(Error, 0, byte_size(Expected)))
        end,
        [
            {InProgress, <<"in_progress">>},
            {Interrupted, <<"interrupted">>},
            {WithError, <<"in_progress">>}
        ]
    ),
    {ok, #queue_migration{error = WithErrorText}} = rqm_db:get_migration(
        WithError#queue_migration.id
    ),
    ?assertNotEqual(nomatch, binary:match(WithErrorText, <<"Earlier error: disk full">>)),
    _ = [?assertEqual({ok, M}, rqm_db:get_migration(M#queue_migration.id)) || M <- Kept],
    ?assertEqual([], rqm_db:get_in_progress_migrations()),
    [#queue_migration_meta{value = #{failed := MarkedIds}}] =
        mnesia:dirty_read(queue_migration_meta, earlier_version_fix),
    ?assertEqual(lists:sort(Ids), lists:sort(MarkedIds)).

%% Once the fix has run, a record left in_progress is a real orphan: a later
%% start of the plugin leaves it, so it keeps refusing starts.
earlier_version_fix_second_boot_test(_Config) ->
    ok = clear_earlier_version_fix_tables(),
    ?assertEqual({ok, {failed, []}}, rqm_db:fail_unfinished_from_earlier_version()),
    Orphan = earlier_version_record(1, in_progress, undefined, undefined),
    ok = mnesia:dirty_write(Orphan),
    ?assertEqual({ok, already_done}, rqm_db:fail_unfinished_from_earlier_version()),
    ?assertEqual({ok, Orphan}, rqm_db:get_migration(Orphan#queue_migration.id)),
    ?assertEqual([Orphan], rqm_db:get_in_progress_migrations()).

%% Several nodes starting at once: one fix runs, and every other caller finds
%% its marker. Mnesia locks the same way on one node, so callers in parallel
%% processes stand in for the nodes.
earlier_version_fix_concurrent_test(_Config) ->
    ok = clear_earlier_version_fix_tables(),
    Migrations = [
        earlier_version_record(N, in_progress, undefined, undefined)
     || N <- lists:seq(1, 20)
    ],
    _ = [ok = mnesia:dirty_write(M) || M <- Migrations],
    Self = self(),
    Callers = [
        spawn_link(fun() ->
            receive
                go -> ok
            end,
            Self ! {fix_result, self(), rqm_db:fail_unfinished_from_earlier_version()}
        end)
     || _ <- lists:seq(1, 10)
    ],
    _ = [Pid ! go || Pid <- Callers],
    Results = [
        receive
            {fix_result, Pid, Result} -> Result
        after 10000 -> error({no_fix_result, Pid})
        end
     || Pid <- Callers
    ],
    {Fixed, AlreadyDone} = lists:partition(
        fun(R) -> R =/= {ok, already_done} end, Results
    ),
    ?assertEqual(9, length(AlreadyDone)),
    [{ok, {failed, Ids}}] = Fixed,
    ?assertEqual(lists:sort([M#queue_migration.id || M <- Migrations]), lists:sort(Ids)),
    ?assertEqual([], rqm_db:get_in_progress_migrations()).

%% The plugin is ready only after the fix has run, and a fix that fails or
%% raises leaves it initializing, to be retried, without stopping it.
init_state_runs_earlier_version_fix_test(_Config) ->
    ok = meck:new(rabbit_table, [no_link]),
    ok = meck:expect(rabbit_table, create, fun(_, _) -> ok end),
    ok = meck:expect(rabbit_table, ensure_table_copy, fun(_, _, _) -> ok end),
    ok = meck:expect(rabbit_table, wait, fun(_) -> ok end),
    ok = meck:new(rabbit_nodes, [passthrough, no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() ->
        ['rabbit@other', 'rabbit@ram', node()]
    end),
    ok = meck:new(rabbit_mnesia, [no_link]),
    ok = meck:expect(rabbit_mnesia, cluster_nodes, fun(disc) -> ['rabbit@other', node()] end),
    ok = meck:new(rqm_db, [passthrough, no_link]),
    ok = meck:expect(rqm_db, fail_unfinished_from_earlier_version, fun() ->
        {error, {no_exists, queue_migration_meta}}
    end),
    {ok, Pid} = rqm_init_state:start_link(),
    try
        ?assertEqual(initializing, rqm_init_state:status()),
        ?assert(
            meck:called(rabbit_table, wait, [
                [queue_migration, queue_migration_status, queue_migration_meta]
            ])
        ),
        %% The marker table gets a copy on every running disc node, and
        %% none on the RAM node, which cannot hold one.
        [MetaDef] = [
            Def
         || {_, {rabbit_table, create, [queue_migration_meta, Def]}, _} <- meck:history(
                rabbit_table
            )
        ],
        ?assertEqual(
            lists:sort(['rabbit@other', node()]),
            lists:sort(proplists:get_value(disc_copies, MetaDef))
        ),
        ok = meck:expect(rqm_db, fail_unfinished_from_earlier_version, fun() -> error(boom) end),
        rqm_init_state ! attempt,
        ?assertEqual(initializing, rqm_init_state:status()),
        ok = meck:expect(rqm_db, fail_unfinished_from_earlier_version, fun() ->
            {ok, already_done}
        end),
        rqm_init_state ! attempt,
        ?assertEqual(ready, rqm_init_state:status()),
        ?assertEqual(3, meck:num_calls(rqm_db, fail_unfinished_from_earlier_version, [])),
        ?assert(is_process_alive(Pid))
    after
        true = unlink(Pid),
        ok = gen_server:stop(Pid)
    end.

%% Once setup has failed every attempt, the status detail, which the HTTP API
%% sends before the caller is authorised, points to the broker log instead of
%% carrying the setup error (#388).
init_state_failed_body_hides_setup_error_test(_Config) ->
    ok = meck:new(rabbit_table, [no_link]),
    ok = meck:expect(rabbit_table, create, fun(_, _) -> ok end),
    ok = meck:expect(rabbit_table, ensure_table_copy, fun(_, _, _) -> ok end),
    ok = meck:expect(rabbit_table, wait, fun(_) -> ok end),
    ok = meck:new(rabbit_nodes, [passthrough, no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node()] end),
    ok = meck:new(rabbit_mnesia, [no_link]),
    ok = meck:expect(rabbit_mnesia, cluster_nodes, fun(disc) -> [node()] end),
    ok = meck:new(rqm_db, [passthrough, no_link]),
    ok = meck:expect(rqm_db, fail_unfinished_from_earlier_version, fun() ->
        {error, {internal_detail, 'rabbit@hidden-host'}}
    end),
    {ok, Pid} = rqm_init_state:start_link(),
    try
        %% start_link/0 runs the first attempt; run the rest, then the one
        %% that finds the budget spent.
        _ = [rqm_init_state ! attempt || _ <- lists:seq(1, 10)],
        ?assertEqual(failed, rqm_init_state:status()),
        {ok, {not_ready, Detail}} = rqm_init_state:status_detail(),
        #{error := Error} = Detail,
        ?assertEqual(nomatch, binary:match(Error, <<"hidden-host">>)),
        ?assertNotEqual(nomatch, binary:match(Error, <<"broker log">>))
    after
        true = unlink(Pid),
        ok = gen_server:stop(Pid)
    end.

%% Each node holds the plugin's tables in the copy type RabbitMQ uses for its
%% own: disc copies on a disc node, RAM copies on a RAM node, which cannot
%% hold a disc copy, so the plugin becomes ready there too (#391). A table a
%% RAM node creates also gets a disc copy on every running disc node, so that
%% its records are never in memory only.
init_state_local_copy_type_test(_Config) ->
    Other = 'rabbit@other',
    Tables = [queue_migration, queue_migration_status, queue_migration_meta],
    Cases = [
        %% {local copy type, disc nodes, expected copies per table}
        {disc_copies, [Other, node()], #{
            queue_migration => [{disc_copies, [node()]}],
            queue_migration_status => [{disc_copies, [node()]}],
            queue_migration_meta => [{disc_copies, lists:sort([Other, node()])}]
        }},
        {ram_copies, [Other],
            maps:from_list([
                {T, [{disc_copies, [Other]}, {ram_copies, [node()]}]}
             || T <- Tables
            ])}
    ],
    lists:foreach(
        fun({CopyType, DiscNodes, Expected}) ->
            {ok, Pid} = start_init_state_for_copy_test(DiscNodes, [Other, node()]),
            try
                ?assertEqual(ready, rqm_init_state:status()),
                History = meck:history(rabbit_table),
                Defs = maps:from_list([
                    {Table, Def}
                 || {_, {rabbit_table, create, [Table, Def]}, _} <- History
                ]),
                lists:foreach(
                    fun(Table) ->
                        Copies = lists:sort([
                            {K, lists:sort(V)}
                         || {K, V} <- maps:get(Table, Defs), is_copy_key(K)
                        ]),
                        ?assertEqual({Table, maps:get(Table, Expected)}, {Table, Copies})
                    end,
                    Tables
                ),
                LocalCopies = [
                    {Table, Type}
                 || {_, {rabbit_table, ensure_table_copy, [Table, N, Type]}, _} <- History,
                    N =:= node()
                ],
                ?assertEqual(
                    lists:sort([{T, CopyType} || T <- Tables]), lists:sort(LocalCopies)
                )
            after
                stop_init_state_for_copy_test(Pid)
            end
        end,
        Cases
    ),
    %% A RAM node creates nothing while no disc node runs.
    {ok, Pid} = start_init_state_for_copy_test([Other], [node()]),
    try
        ?assertEqual(initializing, rqm_init_state:status()),
        ?assertNot(meck:called(rabbit_table, create, '_'))
    after
        stop_init_state_for_copy_test(Pid)
    end.

start_init_state_for_copy_test(DiscNodes, Running) ->
    ok = meck:new(rabbit_table, [no_link]),
    ok = meck:expect(rabbit_table, create, fun(_, _) -> ok end),
    ok = meck:expect(rabbit_table, ensure_table_copy, fun(_, _, _) -> ok end),
    ok = meck:expect(rabbit_table, wait, fun(_) -> ok end),
    ok = meck:new(rabbit_nodes, [passthrough, no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> Running end),
    ok = meck:new(rabbit_mnesia, [no_link]),
    ok = meck:expect(rabbit_mnesia, cluster_nodes, fun(disc) -> DiscNodes end),
    ok = meck:new(rqm_db, [passthrough, no_link]),
    ok = meck:expect(rqm_db, fail_unfinished_from_earlier_version, fun() ->
        {ok, already_done}
    end),
    rqm_init_state:start_link().

stop_init_state_for_copy_test(Pid) ->
    true = unlink(Pid),
    ok = gen_server:stop(Pid),
    _ = [meck:unload(M) || M <- [rabbit_table, rabbit_nodes, rabbit_mnesia, rqm_db]],
    ok.

is_copy_key(K) ->
    lists:member(K, [disc_copies, ram_copies, disc_only_copies]).

%% The marker table is not created while a cluster node is down or
%% partitioned: the attempt fails, nothing is created, and the next attempt
%% creates it once the cluster is whole.
init_state_creates_marker_table_when_cluster_whole_test(_Config) ->
    {atomic, ok} = mnesia:delete_table(queue_migration_meta),
    ok = meck:new(rabbit_table, [no_link]),
    ok = meck:expect(rabbit_table, create, fun(_, _) -> ok end),
    ok = meck:expect(rabbit_table, ensure_table_copy, fun(_, _, _) -> ok end),
    ok = meck:expect(rabbit_table, wait, fun(_) -> ok end),
    ok = meck:new(rabbit_nodes, [passthrough, no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node()] end),
    ok = meck:new(rabbit_mnesia, [no_link]),
    ok = meck:expect(rabbit_mnesia, cluster_nodes, fun(disc) -> [node()] end),
    ok = meck:new(rqm_checks, [passthrough, no_link]),
    ok = meck:new(rqm_checks_cluster, [passthrough, no_link]),
    ok = meck:expect(rqm_checks_cluster, check_cluster_partitions, fun() ->
        {error, partitions_detected}
    end),
    ok = meck:new(rqm_db, [passthrough, no_link]),
    ok = meck:expect(rqm_db, fail_unfinished_from_earlier_version, fun() -> {ok, already_done} end),
    {ok, Pid} = rqm_init_state:start_link(),
    try
        ?assertEqual(initializing, rqm_init_state:status()),
        ?assertNot(meck:called(rabbit_table, create, '_')),
        ?assertNot(meck:called(rqm_db, fail_unfinished_from_earlier_version, [])),
        ok = meck:expect(rqm_checks_cluster, check_cluster_partitions, fun() -> {ok, [node()]} end),
        rqm_init_state ! attempt,
        ?assertEqual(ready, rqm_init_state:status()),
        ?assert(meck:called(rabbit_table, create, [queue_migration_meta, '_']))
    after
        true = unlink(Pid),
        ok = gen_server:stop(Pid),
        {atomic, ok} = mnesia:create_table(queue_migration_meta, [
            {attributes, record_info(fields, queue_migration_meta)},
            {ram_copies, [node()]}
        ])
    end.

%% A restore of snapshots taken before the upgrade brings back the record
%% in_progress, and no marker, so the fix runs again and marks it failed. The
%% operator can still mark it rollback_completed, or rollback_skipped; any
%% other failed migration is finished, and gets 409.
earlier_version_fix_failed_can_end_rollback_test(_Config) ->
    ok = mock_local_plugin_status(ready),
    ok = clear_earlier_version_fix_tables(),
    ok = meck:new(cowboy_req, [passthrough, no_link]),
    ok = meck:expect(cowboy_req, read_body, fun(#{body := B} = R) -> {ok, B, R} end),
    ok = meck:expect(cowboy_req, set_resp_body, fun(B, R) -> R#{resp => B} end),
    ok = meck:expect(cowboy_req, reply, fun(Code, _Headers, R) -> R#{code => Code} end),
    ok = meck:new(rqm_lock, [passthrough, no_link]),
    ok = meck:expect(rqm_lock, migration_running, 0, false),
    ok = meck:expect(rqm_lock, status, 0, {ok, not_running}),
    cluster_healthy(true),
    Post = fun(Id, Status) ->
        Req = #{body => rabbit_json:encode(#{status => Status})},
        Reply =
            case rqm_mgmt:accept_status_update(rqm_util:format_migration_id(Id), Req, {s, ctx}) of
                {true, #{resp := Body}, _} -> {200, Body};
                {stop, #{code := Code, resp := Body}, _} -> {Code, Body}
            end,
        {element(1, Reply), rabbit_json:decode(element(2, Reply))}
    end,
    Detail = fun(Id) ->
        Context = #context{impl = {migration_id, Id}},
        {Json, _, _} = rqm_mgmt:to_json(req, {status_detail, Context}),
        maps:get(<<"migration">>, rabbit_json:decode(Json))
    end,
    Restored = earlier_version_record(1, in_progress, undefined, undefined),
    Kept = earlier_version_record(2, in_progress, undefined, undefined),
    Other = earlier_version_record(3, failed, os:timestamp(), <<"queue failed">>),
    _ = [ok = mnesia:dirty_write(M) || M <- [Restored, Kept, Other]],
    {ok, {failed, _}} = rqm_db:fail_unfinished_from_earlier_version(),
    RestoredId = Restored#queue_migration.id,
    KeptId = Kept#queue_migration.id,
    OtherId = Other#queue_migration.id,
    ?assertMatch(
        #{<<"status">> := <<"failed">>, <<"failed_by_earlier_version_fix">> := true},
        Detail(RestoredId)
    ),
    ?assertMatch(#{<<"failed_by_earlier_version_fix">> := false}, Detail(OtherId)),
    ?assertEqual(
        {ok, changed}, rqm:mark_rollback_completed(rqm_util:format_migration_id(RestoredId))
    ),
    ?assertEqual(rollback_completed, migration_status(RestoredId)),
    ?assertMatch(#{<<"failed_by_earlier_version_fix">> := false}, Detail(RestoredId)),
    ?assertMatch({200, #{<<"updated">> := true}}, Post(KeptId, <<"rollback_skipped">>)),
    ?assertEqual(rollback_skipped, migration_status(KeptId)),
    %% Any other failed migration is finished.
    {409, #{<<"status">> := <<"failed">>, <<"reason">> := Reason}} =
        Post(OtherId, <<"rollback_completed">>),
    ?assertNotEqual(nomatch, binary:match(Reason, <<"this version marked failed">>)),
    ?assertMatch({409, _}, Post(OtherId, <<"rollback_skipped">>)),
    ?assertEqual(
        {error, {conflict, failed}},
        rqm:mark_rollback_completed(rqm_util:format_migration_id(OtherId))
    ),
    ?assertEqual(failed, migration_status(OtherId)),
    %% A mark that read the marker just before the fix listed the migration is
    %% repeated once.
    Late = earlier_version_record(5, in_progress, undefined, undefined),
    ok = mnesia:dirty_write(Late),
    ok = mnesia:dirty_delete(queue_migration_meta, earlier_version_fix),
    {ok, {failed, [LateId]}} = rqm_db:fail_unfinished_from_earlier_version(),
    ok = meck:new(rqm_db, [passthrough, no_link]),
    ok = meck:expect(rqm_db, failed_by_earlier_version_fix, 1, meck:seq([false, true])),
    ?assertEqual({ok, changed}, rqm:mark_rollback_completed(rqm_util:format_migration_id(LateId))),
    ?assertEqual(rollback_completed, migration_status(LateId)),
    ok = meck:unload(rqm_db),
    %% Nor while a migration runs.
    Again = earlier_version_record(4, in_progress, undefined, undefined),
    ok = mnesia:dirty_write(Again),
    [#queue_migration_meta{value = Marker}] =
        mnesia:dirty_read(queue_migration_meta, earlier_version_fix),
    ok = mnesia:dirty_write(#queue_migration_meta{
        key = earlier_version_fix,
        value = Marker#{failed => [Again#queue_migration.id | maps:get(failed, Marker)]}
    }),
    ok = mnesia:dirty_write(Again#queue_migration{status = failed}),
    ok = meck:expect(rqm_lock, migration_running, 0, true),
    ?assertMatch({409, _}, Post(Again#queue_migration.id, <<"rollback_completed">>)),
    ?assertEqual(failed, migration_status(Again#queue_migration.id)).

%% ---------------------------------------------------------------------------
%% unsafe_mode group: the per-migration mode (#561)
%% ---------------------------------------------------------------------------

unsafe_mode_options_test(_Config) ->
    Parse = fun(Body) -> rqm_mgmt_options:parse_all_options(#{}, Body) end,
    ?assertMatch({ok, #{mode := unsafe}}, Parse(#{<<"mode">> => <<"unsafe">>})),
    ?assertMatch({ok, #{mode := safe}}, Parse(#{<<"mode">> => <<"safe">>})),
    ?assertMatch(
        {error, <<"Invalid value for option 'mode'", _/binary>>}, Parse(#{<<"mode">> => <<"yolo">>})
    ),
    ?assertMatch(
        {error, <<"Invalid value for option 'mode'", _/binary>>}, Parse(#{<<"mode">> => true})
    ),
    ?assertMatch(
        {error, <<"Invalid value for option 'tolerance'", _/binary>>},
        Parse(#{<<"mode">> => <<"unsafe">>, <<"tolerance">> => 5})
    ),
    ?assertMatch({ok, _}, Parse(#{<<"mode">> => <<"safe">>, <<"tolerance">> => 5})),
    %% rqm:start/1 options get the same check.
    ?assertMatch(
        {error, {invalid_option, _}},
        rqm_validation:validated_migration_opts(migration, #{mode => yolo})
    ),
    ?assertMatch(
        {error, {invalid_option, _}},
        rqm_validation:validated_migration_opts(migration, #{mode => unsafe, tolerance => 5.0})
    ),
    ?assertMatch(
        {ok, #migration_opts{migration_mode = unsafe, tolerance = undefined}},
        rqm_validation:validated_migration_opts(migration, #{
            mode => unsafe, allow_message_ttl => true
        })
    ),
    ?assertMatch(
        {ok, #migration_opts{migration_mode = safe}},
        rqm_validation:validated_migration_opts(migration, #{})
    ).

unsafe_mode_recorded_test(_Config) ->
    ok = clear_earlier_version_fix_tables(),
    Safe = {1700000000001, node()},
    Unsafe = {1700000000002, node()},
    NotStarted = {1700000000003, node()},
    {ok, _} = rqm_db:create_migration(Safe, <<"/">>, os:timestamp(), false, 0, undefined),
    {ok, _} = rqm_db:create_migration(Unsafe, <<"/">>, os:timestamp(), false, 0, undefined, unsafe),
    ok = rqm_db:create_not_started_migration(
        NotStarted, <<"/">>, false, undefined, <<"e">>, unsafe
    ),
    ?assertEqual(safe, rqm_db:migration_mode(Safe)),
    ?assertEqual(unsafe, rqm_db:migration_mode(Unsafe)),
    ?assertEqual(unsafe, rqm_db:migration_mode(NotStarted)),
    ?assertEqual(safe, rqm_db:migration_mode({1, node()})),
    %% A safe migration writes no row.
    ?assertEqual([], mnesia:dirty_read(queue_migration_meta, {migration_mode, Safe})),
    {ok, SafeRecord} = rqm_db:get_migration(Safe),
    {ok, UnsafeRecord} = rqm_db:get_migration(Unsafe),
    ?assertMatch(#{mode := safe}, rqm_mgmt_json:migration_to_json(SafeRecord)),
    ?assertMatch(#{mode := unsafe}, rqm_mgmt_json:migration_to_json(UnsafeRecord)).

unsafe_queue_failure_keeps_status_test(_Config) ->
    ok = clear_earlier_version_fix_tables(),
    Safe = {1700000000011, node()},
    Unsafe = {1700000000012, node()},
    {ok, _} = rqm_db:create_migration(Safe, <<"/">>, os:timestamp(), false, 0, undefined),
    {ok, _} = rqm_db:create_migration(Unsafe, <<"/">>, os:timestamp(), false, 0, undefined, unsafe),
    {ok, _} = rqm_db:update_migration_rollback_pending(Safe, <<"first">>),
    ?assertEqual(rollback_pending, migration_status(Safe)),
    %% The safety net: an unsafe migration keeps its status and first error.
    {ok, _} = rqm_db:update_migration_rollback_pending(Unsafe, <<"first">>),
    {ok, _} = rqm_db:update_migration_queue_failed(Unsafe, <<"second">>),
    ?assertMatch(
        {ok, #queue_migration{status = in_progress, error = <<"first">>}},
        rqm_db:get_migration(Unsafe)
    ).

unsafe_failed_migration_is_skipped_not_completed_test(_Config) ->
    ok = mock_local_plugin_status(ready),
    ok = clear_earlier_version_fix_tables(),
    ok = meck:new(rqm_lock, [passthrough, no_link]),
    ok = meck:expect(rqm_lock, migration_running, 0, false),
    cluster_healthy(true),
    Unsafe = {1700000000021, node()},
    Finished = {1700000000022, node()},
    Safe = {1700000000023, node()},
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    _ = [
        begin
            {ok, _} = rqm_db:create_migration(
                Id, <<"/">>, os:timestamp(), false, 0, undefined, Mode
            ),
            {ok, Status} = rqm_db:create_queue_status(Resource, Id),
            ok = mnesia:dirty_write(Status#queue_migration_status{status = QueueStatus}),
            {ok, _} = rqm_db:update_migration_status(Id, failed)
        end
     || {Id, Mode, QueueStatus} <- [
            {Unsafe, unsafe, failed}, {Finished, unsafe, completed}, {Safe, safe, failed}
        ]
    ],
    %% Only the unsafe migration that left a queue failed is unresolved.
    ?assertMatch([#queue_migration{id = Unsafe}], rqm_db:get_unresolved_unsafe_migrations()),
    %% It took no snapshots, so it is never rolled back.
    ?assertEqual(
        {error, {conflict, failed, unsafe}}, rqm_rollback:end_rollback(Unsafe, rollback_completed)
    ),
    ?assertMatch({ok, changed, _}, rqm_rollback:end_rollback(Unsafe, rollback_skipped)),
    ?assertEqual(rollback_skipped, migration_status(Unsafe)),
    ?assertEqual([], rqm_db:get_unresolved_unsafe_migrations()),
    %% A queue that fails after the mark, on a node still migrating, makes the
    %% migration failed again, and unresolved.
    {ok, _} = rqm_db:update_migration_queue_failed(Unsafe, <<"late">>),
    ?assertEqual(failed, migration_status(Unsafe)),
    ?assertMatch([#queue_migration{id = Unsafe}], rqm_db:get_unresolved_unsafe_migrations()),
    %% A safe failed migration is finished.
    ?assertMatch(
        {error, {conflict, failed, not_allowed}}, rqm_rollback:end_rollback(Safe, rollback_skipped)
    ).

unsafe_phase_rules_test(_Config) ->
    %% A phase goes on when its shovel finished, its source is empty, or a
    %% client accounts for what is left.
    ?assertEqual(go_on, rqm_unsafe:phase_verdict(finished, 10, false)),
    ?assertEqual(go_on, rqm_unsafe:phase_verdict(stalled, 0, false)),
    ?assertEqual(go_on, rqm_unsafe:phase_verdict(out_of_time, 0, false)),
    ?assertEqual(go_on, rqm_unsafe:phase_verdict(stalled, 10, true)),
    ?assertEqual(go_on, rqm_unsafe:phase_verdict(out_of_time, 10, true)),
    ?assertEqual(fail, rqm_unsafe:phase_verdict(stalled, 10, false)),
    ?assertEqual(fail, rqm_unsafe:phase_verdict(out_of_time, 10, false)),
    %% A shovel parameter cleared by something else, such as the coordinator
    %% for a lost node's queue, never lets the phase go on.
    ?assertEqual(fail, rqm_unsafe:phase_verdict(stopped, 0, true)),
    %% The stall timer restarts on progress and while paused.
    ?assertEqual(5, rqm_unsafe:progress_at(true, false, 5, 1)),
    ?assertEqual(5, rqm_unsafe:progress_at(false, true, 5, 1)),
    ?assertEqual(1, rqm_unsafe:progress_at(false, false, 5, 1)),
    %% Phase one gets half of what is left of the queue's time budget.
    Now = erlang:monotonic_time(millisecond),
    Deadline = rqm_unsafe:phase_one_deadline(#migration_opts{queue_deadline = Now + 100000}),
    ?assert(Deadline >= Now + 50000 andalso Deadline =< Now + 51000),
    Past = rqm_unsafe:phase_one_deadline(#migration_opts{queue_deadline = Now - 1000}),
    ?assert(Past >= Now andalso Past =< Now + 1000),
    %% A migration shovel's consumer, with the direct client's dummy user, is
    %% not a client; consumers that cannot be listed count as none.
    Consumer = fun(User) -> {self(), <<"ctag">>, true, 10, true, up, [], User} end,
    ?assertEqual(
        1, rqm_unsafe:clients_listed({ok, [Consumer(<<"none">>), Consumer(<<"guest">>)]})
    ),
    ?assertEqual(0, rqm_unsafe:clients_listed({ok, [Consumer(<<"none">>)]})),
    ?assertEqual(0, rqm_unsafe:clients_listed(timeout)),
    %% The stall timer pauses while the shovel is held by credit flow or a
    %% resource alarm, not when it runs or its status cannot be read.
    Status = fun(Blocked) -> {ok, [{info, {running, [{blocked_status, Blocked}]}}]} end,
    ?assert(rqm_unsafe:status_paused(Status(flow))),
    ?assert(rqm_unsafe:status_paused(Status(blocked))),
    ?assertNot(rqm_unsafe:status_paused(Status(running))),
    ?assertNot(rqm_unsafe:status_paused({ok, not_found})),
    ?assertNot(rqm_unsafe:status_paused({ok, [{info, starting}]})),
    ?assertNot(rqm_unsafe:status_paused(timeout)).

%% An unsafe migration suspends no listeners. Its lost coordinator, or its end,
%% refuses later dispatches and resumes nothing.
unsafe_lost_coordinator_refuses_work_test(_Config) ->
    Guard = start_listener_guard(),
    Lost = coordinator(),
    Ended = coordinator(),
    LostOwner = {Lost, migration_id(1)},
    EndedOwner = {Ended, migration_id(2)},
    ok = rqm_listener_guard:watch_unsafe(LostOwner),
    ok = rqm_listener_guard:watch_unsafe(EndedOwner),
    ?assertMatch({ok, _}, rqm_listener_guard:work_begin(LostOwner)),
    ok = stop_coordinator(Lost),
    _ = guard_state(),
    ?assertEqual({error, coordinator_lost}, rqm_listener_guard:work_begin(LostOwner)),
    ok = rqm_listener_guard:unsafe_done(EndedOwner),
    ?assertEqual({error, coordinator_lost}, rqm_listener_guard:work_begin(EndedOwner)),
    ok = assert_not_resumed(),
    ok = stop_coordinator(Ended),
    ok = stop_listener_guard(Guard).

%% Unsafe mode verifies no counts, so a count that cannot be read raises
%% rather than read 0, which would delete a source that holds messages.
unsafe_strict_message_count_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Gone = rabbit_misc:r(<<"/">>, queue, <<"gone">>),
    Q = amqqueue:new(Resource, self(), true, false, none, [], <<"/">>, #{}),
    ok = meck:new(rabbit_amqqueue, [passthrough, no_link]),
    ok = meck:expect(rabbit_amqqueue, lookup, fun
        (R) when R =:= Gone -> {error, not_found};
        (R) when R =:= Resource -> {ok, Q}
    end),
    ok = meck:new(delegate, [passthrough, no_link]),
    ok = meck:expect(
        delegate, invoke, 2, meck:seq([{ok, [{messages, 7}]}, {ok, []}, {error, nodedown}])
    ),
    ?assertEqual({ok, 7}, rqm_db:strict_message_count(Resource, 100)),
    ?assertError(
        {message_count_unavailable, Resource, []}, rqm_db:strict_message_count(Resource, 100)
    ),
    ?assertError(
        {message_count_unavailable, Resource, []}, rqm_db:strict_message_count(Resource, 100)
    ),
    ?assertError(
        {message_count_unavailable, Gone, not_found}, rqm_db:strict_message_count(Gone, 100)
    ).

%% A classic queue a client keeps declaring under the name is deleted twice,
%% then kept, and the queue fails. An empty queue's bindings, whose source is
%% already deleted, are then added to that queue.
unsafe_declare_keeps_client_queue_test(_Config) ->
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Classic = amqqueue:new(Resource, self(), true, false, none, [], <<"/">>, #{}),
    Quorum = amqqueue:new(
        Resource, self(), true, false, none, [], <<"/">>, #{}, rabbit_quorum_queue
    ),
    Binding = #binding{
        source = rabbit_misc:r(<<"/">>, exchange, <<"x">>), key = <<"k">>, destination = Resource
    },
    ok = meck:new(rqm_phases, [passthrough, no_link]),
    ok = meck:expect(rqm_phases, declare_quorum_queue, 2, {existing, Classic}),
    ok = meck:expect(rqm_phases, delete_source_queue, 2, ok),
    ok = meck:expect(rqm_phases, copy_bindings, 3, ok),
    ok = meck:new(rabbit_amqqueue, [passthrough, no_link]),
    ok = meck:expect(rabbit_amqqueue, lookup, 1, {ok, Classic}),
    ?assertError(
        {destination_name_taken, Resource},
        rqm_unsafe:declare_final_queue(Resource, [], [Binding])
    ),
    ?assertEqual(2, meck:num_calls(rqm_phases, delete_source_queue, '_')),
    ?assert(meck:called(rqm_phases, copy_bindings, [[Binding], Resource, Resource])),
    %% A quorum queue under the name is used.
    ok = meck:expect(rqm_phases, declare_quorum_queue, 2, {existing, Quorum}),
    ?assertEqual({existing, Quorum}, rqm_unsafe:declare_destination(Resource, [])).

%% A failed queue's temporary queue hands its bindings to the queue under the
%% name, if there is one, and keeps them otherwise. A safe migration does
%% nothing.
unsafe_failed_queue_bindings_moved_test(_Config) ->
    MigrationId = {1700000000000, node()},
    Resource = rabbit_misc:r(<<"/">>, queue, <<"q">>),
    Tmp = Resource#resource{name = rqm_queue_naming:add_temp_prefix(<<"q">>, MigrationId)},
    Bound = #binding{
        source = rabbit_misc:r(<<"/">>, exchange, <<"x">>), key = <<"k">>, destination = Tmp
    },
    Default = #binding{
        source = rabbit_misc:r(<<"/">>, exchange, <<"">>),
        key = Tmp#resource.name,
        destination = Tmp
    },
    ok = meck:new(rabbit_binding, [passthrough, no_link]),
    ok = meck:expect(rabbit_binding, list_for_destination, 1, [Default, Bound]),
    ok = meck:expect(rabbit_binding, remove, 2, ok),
    ok = meck:new(rqm_phases, [passthrough, no_link]),
    ok = meck:expect(rqm_phases, copy_bindings, 3, ok),
    ok = meck:new(rabbit_amqqueue, [passthrough, no_link]),
    ok = meck:expect(rabbit_amqqueue, lookup, 1, {ok, queue}),
    ok = rqm_unsafe:tidy_failed_queue(safe, Resource, MigrationId),
    ?assertEqual(0, meck:num_calls(rabbit_binding, list_for_destination, '_')),
    ok = rqm_unsafe:tidy_failed_queue(unsafe, Resource, MigrationId),
    ?assert(meck:called(rqm_phases, copy_bindings, [[Default, Bound], Tmp, Resource])),
    ?assert(meck:called(rabbit_binding, remove, [Bound, '_'])),
    ?assertEqual(1, meck:num_calls(rabbit_binding, remove, '_')),
    ok = meck:reset(rabbit_binding),
    ok = meck:expect(rabbit_amqqueue, lookup, 1, {error, not_found}),
    ok = rqm_unsafe:tidy_failed_queue(unsafe, Resource, MigrationId),
    ?assertEqual(0, meck:num_calls(rabbit_binding, remove, '_')).

%% An unsafe migration's second phase removes the temporary queue's bindings,
%% except its default exchange binding, once the final queue has them. The
%% first phase and a safe migration keep them.
unsafe_phase_two_unbinds_source_test(_Config) ->
    Tmp = rabbit_misc:r(<<"/">>, queue, <<"tmp_1700000000000_q">>),
    Bound = #binding{
        source = rabbit_misc:r(<<"/">>, exchange, <<"x">>), key = <<"k">>, destination = Tmp
    },
    Default = #binding{
        source = rabbit_misc:r(<<"/">>, exchange, <<"">>),
        key = Tmp#resource.name,
        destination = Tmp
    },
    Bindings = [Default, Bound],
    ok = meck:new(rabbit_binding, [passthrough, no_link]),
    ok = meck:expect(rabbit_binding, remove, 2, ok),
    ok = rqm_unsafe:unbind_phase_source(safe, phase_two, Bindings, Tmp),
    ok = rqm_unsafe:unbind_phase_source(unsafe, phase_one, Bindings, Tmp),
    ?assertEqual(0, meck:num_calls(rabbit_binding, remove, '_')),
    ok = rqm_unsafe:unbind_phase_source(unsafe, phase_two, Bindings, Tmp),
    ?assert(meck:called(rabbit_binding, remove, [Bound, '_'])),
    ?assertEqual(1, meck:num_calls(rabbit_binding, remove, '_')),
    %% A binding that cannot be removed is logged; the phase goes on.
    ok = meck:expect(rabbit_binding, remove, 2, {error, binding_not_found}),
    ok = rqm_unsafe:unbind_phase_source(unsafe, phase_two, Bindings, Tmp).

clear_earlier_version_fix_tables() ->
    {atomic, ok} = mnesia:clear_table(queue_migration),
    {atomic, ok} = mnesia:clear_table(queue_migration_meta),
    {atomic, ok} = mnesia:clear_table(queue_migration_status),
    ok.

earlier_version_record(N, Status, CompletedAt, Error) ->
    #queue_migration{
        id = {1700000000000 + N, 'rabbit@earlier'},
        vhost = <<"/">>,
        started_at = {1700, N, 0},
        completed_at = CompletedAt,
        total_queues = 10,
        completed_queues = 3,
        status = Status,
        error = Error,
        snapshots = []
    }.

%% ---------------------------------------------------------------------------
%% worker_pool group: rqm_pool with the real listener guard (#301)
%% ---------------------------------------------------------------------------

-define(REAL_POOL, rqm_test_real_pool).

%% Starts the pool, and its task supervisor if that is not running.
start_real_pool(Size) ->
    Tasks = rqm_pool:tasks_name(?REAL_POOL),
    _ =
        case whereis(Tasks) of
            undefined ->
                {ok, TasksPid} = rqm_pool_task_sup:start_link(Tasks),
                unlink(TasksPid);
            _ ->
                true
        end,
    {ok, Pid} = rqm_pool:start_link(?REAL_POOL, Size),
    true = unlink(Pid),
    Pid.

%% Stops the pool and its task supervisor, which ends the tasks left.
stop_real_pool() ->
    _ = [
        catch gen_server:stop(P)
     || P <- [?REAL_POOL, rqm_pool:tasks_name(?REAL_POOL)], whereis(P) =/= undefined
    ],
    ok.

%% Polls the guard's work count until it is N; the guard learns of a task's
%% exit through a monitor, which is not ordered with the test's calls.
await_work_count(N) ->
    await_work_count(N, erlang:monotonic_time(millisecond) + 5000).

await_work_count(N, Deadline) ->
    case rqm_listener_guard:work_count() of
        N ->
            ok;
        Other ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    timer:sleep(10),
                    await_work_count(N, Deadline);
                false ->
                    ct:fail({work_count, Other, expected, N})
            end
    end.

%% A task submitted through the guard to rqm_pool counts as this node's
%% migration work while it runs, and stops counting when it ends.
pool_counts_task_until_it_ends_test(_Config) ->
    Guard = start_listener_guard(),
    _ = start_real_pool(2),
    try
        ok = rqm_listener_guard:submit(?REAL_POOL, waiting_task()),
        Task =
            receive
                {started, P} -> P
            after 5000 -> ct:fail(task_not_started)
            end,
        ok = await_work_count(1),
        Task ! go,
        ok = await_work_count(0)
    after
        ok = stop_real_pool(),
        stop_listener_guard(Guard)
    end.

%% A task that crashes still ends its count, and the pool runs the next one.
pool_task_crash_ends_its_count_test(_Config) ->
    Guard = start_listener_guard(),
    _ = start_real_pool(1),
    Self = self(),
    try
        ok = rqm_listener_guard:submit(?REAL_POOL, fun() -> error(task_crashed) end),
        ok = rqm_listener_guard:submit(?REAL_POOL, fun() -> Self ! second_ran end),
        receive
            second_ran -> ok
        after 5000 -> ct:fail(second_task_not_run)
        end,
        ok = await_work_count(0)
    after
        ok = stop_real_pool(),
        stop_listener_guard(Guard)
    end.

%% A running task killed by another process ends its count, and the task
%% waiting behind it starts: nothing is lost while the pool stays up.
pool_task_killed_ends_its_count_test(_Config) ->
    Guard = start_listener_guard(),
    _ = start_real_pool(1),
    try
        ok = rqm_listener_guard:submit(?REAL_POOL, waiting_task()),
        ok = rqm_listener_guard:submit(?REAL_POOL, waiting_task()),
        First =
            receive
                {started, P1} -> P1
            after 5000 -> ct:fail(first_not_started)
            end,
        ok = await_work_count(2),
        true = exit(First, kill),
        Second =
            receive
                {started, P2} -> P2
            after 5000 -> ct:fail(second_not_started)
            end,
        ok = await_work_count(1),
        Second ! go,
        ok = await_work_count(0)
    after
        ok = stop_real_pool(),
        stop_listener_guard(Guard)
    end.

%% A crashed pool loses its waiting tasks: the guard stops counting them after
%% its grace period, the running task keeps its count until it ends, and a pool
%% started again adopts the running task and runs new work beside it.
pool_crash_drops_waiting_tasks_test(_Config) ->
    Guard = start_listener_guard(),
    PoolPid = start_real_pool(1),
    try
        ok = rqm_listener_guard:submit(?REAL_POOL, waiting_task()),
        ok = rqm_listener_guard:submit(?REAL_POOL, waiting_task()),
        Running =
            receive
                {started, P} -> P
            after 5000 -> ct:fail(task_not_started)
            end,
        PoolRef = erlang:monitor(process, PoolPid),
        ok = rqm_pool:crash(?REAL_POOL),
        receive
            {'DOWN', PoolRef, process, PoolPid, _} -> ok
        after 5000 -> ct:fail(pool_not_down)
        end,
        %% The waiting task is dropped; the running one still counts.
        ok = await_work_count(1),
        ?assertEqual(0, rqm_listener_guard:stranded_count()),
        _ = start_real_pool(2),
        ok = rqm_listener_guard:submit(?REAL_POOL, waiting_task()),
        Next =
            receive
                {started, N} -> N
            after 5000 -> ct:fail(next_not_started)
            end,
        ok = await_work_count(2),
        Running ! go,
        Next ! go,
        ok = await_work_count(0)
    after
        ok = stop_real_pool(),
        stop_listener_guard(Guard)
    end.

%% A supervisor shutting the pool down, and then its task supervisor, ends
%% the running tasks, and with them their count.
pool_shutdown_ends_running_tasks_test(_Config) ->
    Guard = start_listener_guard(),
    {ok, Sup} = supervisor:start_link(rqm_pool_tests_sup, rqm_pool:child_specs(?REAL_POOL, 2)),
    true = unlink(Sup),
    try
        ok = rqm_listener_guard:submit(?REAL_POOL, waiting_task()),
        Task =
            receive
                {started, P} -> P
            after 5000 -> ct:fail(task_not_started)
            end,
        ok = gen_server:stop(Sup),
        ?assertNot(is_process_alive(Task)),
        ok = await_work_count(0)
    after
        catch gen_server:stop(Sup),
        stop_listener_guard(Guard)
    end.

%% The node watch reports a node whose rqm_pool stops, as stop_app stops it.
watch_reports_stopped_rqm_pool_test(_Config) ->
    Tasks = rqm_pool:tasks_name(rqm_config:worker_pool_name()),
    {ok, TasksPid} = rqm_pool_task_sup:start_link(Tasks),
    true = unlink(TasksPid),
    {ok, Pool} = rqm_pool:start_link(rqm_config:worker_pool_name(), 1),
    true = unlink(Pool),
    G = gatherer_with(1, []),
    Watch = rqm_dispatch:start_node_watch([G], [node()]),
    try
        ok = gen_server:stop(Pool, shutdown, 5000),
        ?assertEqual({value, {error, {node_down, node()}}}, rqm_gatherer:out(G))
    after
        rqm_dispatch:stop_node_watch(Watch),
        stop_gatherers([G]),
        ok = gen_server:stop(TasksPid)
    end.

%% The plugin supervisor's last children are rqm_pool's task supervisor and
%% rqm_pool, registered under the pool name the rest of the plugin uses, so
%% that a shutdown stops the pool, then its tasks, then the listener guard.
plugin_supervisor_runs_rqm_pool_test(_Config) ->
    {ok, {_Flags, Children}} = rqm_sup:init([]),
    Pool = rqm_config:worker_pool_name(),
    Tasks = rqm_pool:tasks_name(Pool),
    ?assertEqual(
        [rqm_init_state, rqm_listener_guard, Tasks, Pool], [maps:get(id, C) || C <- Children]
    ),
    [#{start := TasksStart, type := supervisor}, #{start := Start}] = lists:nthtail(2, Children),
    ?assertEqual({rqm_pool_task_sup, start_link, [Tasks]}, TasksStart),
    ?assertMatch({rqm_pool, start_link, [Pool, Size]} when is_integer(Size), Start).

%% =============================================================================
%% Quorum queue message counts (#322)
%% =============================================================================

quorum_queue_for_count() ->
    QName = rabbit_misc:r(<<"/">>, queue, <<"tmp_q">>),
    Q0 = amqqueue:new(QName, none, true, false, none, [], <<"/">>, #{}, rabbit_quorum_queue),
    amqqueue:set_pid(Q0, {'%2F_tmp_q', node()}).

%% The count is ready plus checked out, not only ready, and leaves out
%% messages held for at-least-once dead lettering.
quorum_count_includes_checked_out_test(_Config) ->
    ok = meck:new(rabbit_fifo, [no_link, non_strict]),
    ok = meck:expect(rabbit_fifo, query_messages_ready, 1, 4),
    ok = meck:expect(rabbit_fifo, query_messages_checked_out, 1, 3),
    ok = meck:new(ra, [no_link, passthrough]),
    ok = meck:expect(ra, local_query, fun(_, Fun, _) ->
        {ok, {{1, 1}, Fun(fifo_state)}, {'%2F_tmp_q', node()}}
    end),
    ?assertEqual({ok, 7}, rqm_db:get_message_count(quorum_queue_for_count())).

%% A failed read is retried rather than read as 0.
quorum_count_read_retried_test(_Config) ->
    ok = meck:new(rabbit_amqqueue, [no_link, passthrough]),
    ok = meck:expect(rabbit_amqqueue, lookup, 1, {error, not_found}),
    ok = meck:new(ra, [no_link, passthrough]),
    ok = meck:expect(
        ra,
        local_query,
        3,
        meck:seq([
            {timeout, {'%2F_tmp_q', node()}},
            {error, noproc},
            {ok, {{1, 1}, 5}, {'%2F_tmp_q', node()}}
        ])
    ),
    ?assertEqual({ok, 5}, rqm_db:get_message_count(quorum_queue_for_count())),
    ?assertEqual(3, meck:num_calls(ra, local_query, '_')).

%% A retry asks the queue's current leader, which can have changed since the
%% caller read the queue's record.
quorum_count_retry_uses_current_leader_test(_Config) ->
    Moved = {'%2F_tmp_q', 'rabbit@elsewhere'},
    ok = meck:new(rabbit_amqqueue, [no_link, passthrough]),
    ok = meck:expect(rabbit_amqqueue, lookup, fun(_) ->
        {ok, amqqueue:set_pid(quorum_queue_for_count(), Moved)}
    end),
    ok = meck:new(ra, [no_link, passthrough]),
    ok = meck:expect(ra, local_query, fun
        (L, _, _) when L =:= Moved -> {ok, {{1, 1}, 2}, Moved};
        (_, _, _) -> {error, noproc}
    end),
    ?assertEqual({ok, 2}, rqm_db:get_message_count(quorum_queue_for_count())),
    ?assert(meck:called(ra, local_query, [Moved, '_', '_'])).

%% A read that keeps failing raises instead of reporting an empty queue.
quorum_count_read_failure_raises_test(_Config) ->
    ok = meck:new(rabbit_amqqueue, [no_link, passthrough]),
    ok = meck:expect(rabbit_amqqueue, lookup, 1, {error, not_found}),
    ok = meck:new(ra, [no_link, passthrough]),
    ok = meck:expect(ra, local_query, 3, {timeout, {'%2F_tmp_q', node()}}),
    ?assertError(
        {message_count_unavailable, #resource{name = <<"tmp_q">>}, {timeout, _}},
        rqm_db:get_message_count(quorum_queue_for_count())
    ),
    ?assertEqual(4, meck:num_calls(ra, local_query, '_')).

%% =============================================================================
%% Bounded classic queue info calls (#268)
%% =============================================================================

%% A classic queue whose process answers info calls with Reply, or, given
%% no_answer, never answers them.
classic_queue_answering(Name, Reply) ->
    Pid = spawn(fun() -> answer_info_calls(Reply) end),
    Q = amqqueue:new(
        rabbit_misc:r(<<"/">>, queue, Name), Pid, true, false, none, [], <<"/">>, #{}
    ),
    {Q, Pid}.

answer_info_calls(Reply) ->
    receive
        {'$gen_call', From, {info, _}} when Reply =/= no_answer ->
            gen_server2:reply(From, Reply),
            answer_info_calls(Reply);
        stop ->
            ok
    end.

classic_count_read_test(_Config) ->
    {Q, Pid} = classic_queue_answering(<<"q">>, {ok, [{messages, 3}]}),
    try
        ?assertEqual({ok, 3}, rqm_db:get_message_count(Q)),
        ?assertEqual({ok, 3}, rqm_db:get_message_count(Q, 100))
    after
        Pid ! stop
    end.

%% A queue that does not answer within the given time raises, as a quorum
%% queue whose count cannot be read does, instead of blocking its caller.
unanswered_classic_count_raises_test(_Config) ->
    {Q, Pid} = classic_queue_answering(<<"q">>, no_answer),
    try
        ?assertError(
            {message_count_unavailable, #resource{name = <<"q">>}, timeout},
            rqm_db:get_message_count(Q, 100)
        )
    after
        Pid ! stop
    end.

%% A queue that stops answering after the checks passed fails, and its worker
%% reports, before the worker starts its child.
unanswered_queue_fails_before_child_test(_Config) ->
    {Q, Pid} = classic_queue_answering(<<"q">>, no_answer),
    try
        mock_worker_db([no_link, passthrough]),
        ok = meck:expect(rqm_db, get_message_count, fun(R, T) -> meck:passthrough([R, T]) end),
        ok = meck:new(rabbit_amqqueue, [no_link, passthrough]),
        ok = meck:expect(rabbit_amqqueue, lookup, 1, {ok, Q}),
        Resource = amqqueue:get_name(Q),
        ?assertMatch(
            [{error, Resource, {error, {message_count_unavailable, Resource, timeout}, _}}],
            run_worker(Resource)
        ),
        ?assertEqual(1, meck:num_calls(rqm_db, update_queue_status_failed, '_')),
        ?assertEqual(0, meck:num_calls(rqm_db, update_queue_status_started, '_'))
    after
        Pid ! stop
    end.

%% A queue that does not report its size in time goes last when a batch is
%% ordered, in either order, rather than fail its node's dispatch.
unanswered_queue_sorted_last_test(_Config) ->
    {Unanswered, Pid1} = classic_queue_answering(<<"a">>, no_answer),
    {Small, Pid2} = classic_queue_answering(<<"b">>, {ok, [{message_bytes, 1}]}),
    {Large, Pid3} = classic_queue_answering(<<"c">>, {ok, [{message_bytes, 100}]}),
    Queues = [Unanswered, Large, Small],
    try
        ?assertEqual(
            [Small, Large, Unanswered], rqm_worker:sort_and_limit_queues(Queues, 3, smallest_first)
        ),
        ?assertEqual(
            [Large, Small, Unanswered], rqm_worker:sort_and_limit_queues(Queues, 3, largest_first)
        ),
        ?assertEqual([Small], rqm_worker:sort_and_limit_queues(Queues, 1, smallest_first))
    after
        [P ! stop || P <- [Pid1, Pid2, Pid3]]
    end.

%% =============================================================================
%% Disk, memory and boot readings (#315, #316)
%% =============================================================================

mock_local_node_only() ->
    ok = meck:new(rabbit_nodes, [no_link]),
    ok = meck:expect(rabbit_nodes, list_running, fun() -> [node()] end),
    ok = meck:expect(rabbit_nodes, list_members, fun() -> [node()] end).

%% A node whose disk reading fails is reported as unknown, not as short of
%% disk space.
failed_disk_reading_reported_as_unknown_test(_Config) ->
    mock_classic_queues([]),
    mock_local_node_only(),
    ok = meck:new(rabbit_disk_monitor, [non_strict, no_link]),
    ok = meck:expect(rabbit_disk_monitor, get_disk_free, fun() -> erlang:error(boom) end),
    ok = meck:expect(rabbit_disk_monitor, get_disk_free_limit, fun() -> 0 end),
    Result = rqm_checks_resources:check_disk_space(<<"/">>, undefined, []),
    ?assertMatch({error, {insufficient_disk_space, #{reason := disk_space_unknown}}}, Result),
    ?assertEqual(
        <<"Unable to determine free disk space on one or more cluster nodes.">>,
        rqm_checks_format:format_validation_error(Result)
    ).

%% A node whose memory reading fails is reported as unknown, naming it, not
%% as over the memory limit.
failed_memory_reading_reported_as_unknown_test(_Config) ->
    mock_local_node_only(),
    ok = meck:new(vm_memory_monitor, [non_strict, no_link]),
    ok = meck:expect(vm_memory_monitor, get_rss_memory, fun() -> erlang:error(boom) end),
    ok = meck:expect(vm_memory_monitor, get_total_memory, fun() -> 100 end),
    Result = rqm_checks_resources:check_memory_usage(),
    ?assertMatch({error, {memory_usage_unknown, #{nodes := [{_, {error, _}}]}}}, Result),
    Text = rqm_checks_format:format_validation_error(Result),
    ?assertMatch({match, _}, re:run(Text, "could not be read on 1 node\\(s\\)")),
    ?assertMatch({match, _}, re:run(Text, atom_to_list(node()))).

%% Usage over the limit is still reported as such.
memory_over_limit_reported_before_unknown_test(_Config) ->
    mock_local_node_only(),
    ok = meck:new(vm_memory_monitor, [non_strict, no_link]),
    ok = meck:expect(vm_memory_monitor, get_rss_memory, fun() -> 99 end),
    ok = meck:expect(vm_memory_monitor, get_total_memory, fun() -> 100 end),
    ?assertMatch(
        {error, {memory_usage_too_high, #{problematic_nodes := [{_, {ok, 99, 99, 100}}]}}},
        rqm_checks_resources:check_memory_usage()
    ).

%% A node whose boot state cannot be read counts as not booted.
failed_boot_answer_counts_as_not_booted_test(_Config) ->
    mock_local_node_only(),
    ok = meck:new(rabbit_node_monitor, [no_link, passthrough]),
    ok = meck:expect(rabbit_node_monitor, partitions, fun() -> [] end),
    ok = meck:new(rabbit, [no_link, passthrough]),
    ok = meck:expect(rabbit, is_booted, fun() -> erlang:error(boom) end),
    ?assertEqual({error, nodes_not_booted}, rqm_checks_cluster:check_cluster_partitions()).

%% =============================================================================
%% Preparation snapshots (#298, #335)
%% =============================================================================

-define(PREP_SNAPSHOT, {<<"snap-prep">>, <<"vol-1">>, <<"i-1">>}).

%% A migration record with these snapshots, as its coordinator wrote it.
prep_migration(N, Snapshots) ->
    ok = mnesia:dirty_write(#queue_migration{
        id = migration_id(N),
        vhost = <<"/">>,
        started_at = os:timestamp(),
        total_queues = 1,
        completed_queues = 0,
        status = in_progress,
        snapshots = Snapshots
    }).

prep_snapshots_of(N) ->
    {ok, #queue_migration{snapshots = Snapshots}} = rqm_db:get_migration(migration_id(N)),
    Snapshots.

%% Suspends for migration N of a new coordinator and registers its snapshot.
prep_suspend_and_register(N) ->
    Coordinator = coordinator(),
    Owner = {Coordinator, migration_id(N)},
    {ok, [l1], Token} = rqm_listener_guard:suspend(Owner),
    ok = rqm_listener_guard:snapshot_taken(Token, Owner, ?PREP_SNAPSHOT),
    {Coordinator, Owner, Token}.

assert_snapshot_deleted() ->
    meck:wait(rqm_snapshot, cleanup_snapshot, [<<"snap-prep">>], 5000).

assert_snapshot_not_deleted() ->
    ?assertError(timeout, meck:wait(rqm_snapshot, cleanup_snapshot, '_', 500)).

%% The guard handles a snapshot in a process of its own.
wait_for_listed(N, Expected) ->
    wait_for_listed(N, Expected, 50).

wait_for_listed(N, Expected, 0) ->
    ?assertEqual(Expected, prep_snapshots_of(N));
wait_for_listed(N, Expected, Tries) ->
    case prep_snapshots_of(N) of
        Expected ->
            ok;
        _ ->
            timer:sleep(50),
            wait_for_listed(N, Expected, Tries - 1)
    end.

prep_entry() ->
    {node(), <<"snap-prep">>, <<"vol-1">>, <<"i-1">>, preparation}.

%% A migration that fails before its queue work tells each node so, and the
%% node deletes the snapshot it took for it.
prep_snapshot_deleted_when_done_before_queue_work_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        ok = prep_migration(1, undefined),
        {_Coordinator, Owner, Token} = prep_suspend_and_register(1),
        ok = rqm_listener_guard:coordinator_done(Owner, false),
        assert_resumed([l1]),
        assert_snapshot_deleted(),
        ?assertEqual(handled, rqm_listener_guard:take_snapshot(Token)),
        ?assertEqual(undefined, prep_snapshots_of(1))
    after
        stop_listener_guard(Guard)
    end.

%% The post-migration restore takes its snapshot over from the guard before
%% it cleans it up, so the guard no longer holds it, and a later end of the
%% migration does not handle it a second time (#541).
restore_takes_snapshot_from_guard_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    ok = meck:new(rqm_dispatch, [passthrough, no_link]),
    ok = meck:expect(rqm_dispatch, submit_to_worker_pool, fun(F) ->
        F(),
        ok
    end),
    try
        {_Coordinator, Owner, Token} = prep_suspend_and_register(1),
        NodeState = #{
            connection_preparation_state => maps:get(
                connection_preparation_state, maps:get(node(), late_state(Token))
            ),
            ebs_snapshot_state => ?PREP_SNAPSHOT
        },
        {ok, Gatherer} = rqm_gatherer:start_link(),
        ok = rqm_gatherer:fork(Gatherer),
        ok = rqm_node_prepare:start_post_migration_restore_on_node(Gatherer, NodeState, <<"/">>),
        ?assertMatch({value, {ok, _}}, rqm_gatherer:out(Gatherer)),
        assert_resumed([l1]),
        ?assertEqual([<<"snap-prep">>], cleaned_up_snapshots()),
        ?assertEqual(handled, rqm_listener_guard:take_snapshot(Token)),
        ok = rqm_listener_guard:coordinator_done(Owner, false),
        assert_snapshot_not_deleted_again()
    after
        stop_listener_guard(Guard)
    end.

%% A failed preparation's late resume leaves the snapshot with the guard,
%% which deletes it when the migration ends before its queue work.
late_resume_leaves_snapshot_to_guard_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        {_Coordinator, Owner, Token} = prep_suspend_and_register(1),
        {ok, _} = rqm_node_prepare:resume_preparation_listeners(late_state(Token)),
        assert_resumed([l1]),
        ok = rqm_listener_guard:coordinator_done(Owner, false),
        assert_snapshot_deleted()
    after
        stop_listener_guard(Guard)
    end.

%% The guard handles a snapshot in a process of its own: give it time.
assert_snapshot_not_deleted_again() ->
    timer:sleep(500),
    ?assertEqual([<<"snap-prep">>], cleaned_up_snapshots()).

%% One whose queue work may have started keeps it, for a rollback.
prep_snapshot_kept_when_done_after_queue_work_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        {_, Owner1, Token1} = prep_suspend_and_register(1),
        ok = rqm_listener_guard:coordinator_done(Owner1, true),
        {_, Owner2, Token2} = prep_suspend_and_register(2),
        ok = rqm_listener_guard:coordinator_done(Owner2),
        assert_snapshot_not_deleted(),
        ?assertEqual(handled, rqm_listener_guard:take_snapshot(Token1)),
        ?assertEqual(handled, rqm_listener_guard:take_snapshot(Token2))
    after
        stop_listener_guard(Guard)
    end.

%% A coordinator that ends without saying is asked about through its node,
%% whose copy of the record shows whether queue work may have started.
prep_snapshot_checked_with_coordinator_node_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        ok = prep_migration(1, [{node(), <<"snap-prep">>, <<"vol-1">>, <<"i-1">>}]),
        {Coordinator1, _, _} = prep_suspend_and_register(1),
        ok = stop_coordinator(Coordinator1),
        assert_resumed([l1]),
        assert_snapshot_not_deleted(),
        ok = prep_migration(2, undefined),
        {Coordinator2, _, _} = prep_suspend_and_register(2),
        ok = stop_coordinator(Coordinator2),
        assert_resumed([l1]),
        assert_snapshot_deleted()
    after
        stop_listener_guard(Guard)
    end.

%% A node that lost its connection to the coordinator keeps its snapshot:
%% its own copy of the record may miss the coordinator's write.
prep_snapshot_kept_after_lost_connection_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        ok = prep_migration(1, undefined),
        {Coordinator, _, _} = prep_suspend_and_register(1),
        MRef = guard_monitor(),
        Guard ! {'DOWN', MRef, process, Coordinator, noconnection},
        ok = wait_for_new_guard_monitor(MRef, 50),
        ok = stop_coordinator(Coordinator),
        assert_resumed([l1]),
        assert_snapshot_not_deleted(),
        ?assertEqual(undefined, prep_snapshots_of(1))
    after
        stop_listener_guard(Guard)
    end.

%% A node that prepares after its migration failed deletes its snapshot,
%% which the coordinator no longer waits for (#335).
late_prep_snapshot_deleted_after_done_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        Coordinator = coordinator(),
        Owner = {Coordinator, migration_id(1)},
        {ok, [l1], Token} = rqm_listener_guard:suspend(Owner),
        ok = rqm_listener_guard:coordinator_done(Owner, false),
        assert_resumed([l1]),
        assert_snapshot_not_deleted(),
        ok = rqm_listener_guard:snapshot_taken(Token, Owner, ?PREP_SNAPSHOT),
        assert_snapshot_deleted()
    after
        stop_listener_guard(Guard)
    end.

%% A migration whose suspension a newer one replaced is no longer watched,
%% so a snapshot registered for it later is kept, until the migration says
%% that no queue work of it started.
superseded_prep_snapshot_kept_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        Coordinator = coordinator(),
        Owner = {Coordinator, migration_id(1)},
        {ok, [l1], Token} = rqm_listener_guard:suspend(Owner),
        {ok, [l1], _} = rqm_listener_guard:suspend({coordinator(), migration_id(2)}),
        ok = rqm_listener_guard:snapshot_taken(Token, Owner, ?PREP_SNAPSHOT),
        assert_snapshot_not_deleted(),
        ok = rqm_listener_guard:coordinator_done(Owner, false),
        assert_snapshot_deleted(),
        ?assertEqual(handled, rqm_listener_guard:take_snapshot(Token))
    after
        stop_listener_guard(Guard)
    end.

%% A snapshot the node fails to delete is listed in the migration's status.
failed_prep_snapshot_delete_listed_test(_Config) ->
    Guard = start_listener_guard(),
    ok = meck:new(rqm_snapshot, [passthrough, no_link]),
    ok = meck:expect(rqm_snapshot, cleanup_snapshot, fun(_) -> {error, refused} end),
    try
        ok = prep_migration(1, undefined),
        {_, Owner, _} = prep_suspend_and_register(1),
        ok = rqm_listener_guard:coordinator_done(Owner, false),
        ok = wait_for_listed(1, [prep_entry()]),
        ?assertNot(rqm_prep_snapshots:has_restorable_snapshots(prep_snapshots_of(1)))
    after
        stop_listener_guard(Guard)
    end.

%% So is one that cleanup_snapshots_on_success keeps.
prep_snapshot_kept_by_setting_listed_test(_Config) ->
    ok = application:set_env(rabbitmq_queue_migration, cleanup_snapshots_on_success, false),
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        ok = prep_migration(1, undefined),
        {_, Owner, _} = prep_suspend_and_register(1),
        ok = rqm_listener_guard:coordinator_done(Owner, false),
        ok = wait_for_listed(1, [prep_entry()]),
        assert_snapshot_not_deleted()
    after
        stop_listener_guard(Guard)
    end.

%% The coordinator's cleanup of a failed preparation takes the snapshot from
%% the guard, which then leaves it alone: only one of them deletes it.
prep_snapshot_handed_to_coordinator_cleanup_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        {_, Owner, Token} = prep_suspend_and_register(1),
        State = #{
            node() => #{
                ebs_snapshot_state => ?PREP_SNAPSHOT,
                connection_preparation_state => #{guard_token => Token}
            }
        },
        ?assertEqual(ok, rqm_node_prepare:clean_up_preparation_snapshot(State)),
        ?assertEqual(handled, rqm_listener_guard:take_snapshot(Token)),
        ok = rqm_listener_guard:coordinator_done(Owner, false),
        ?assertEqual(ok, rqm_node_prepare:clean_up_preparation_snapshot(State)),
        assert_resumed([l1]),
        timer:sleep(200),
        ?assertEqual([<<"snap-prep">>], cleaned_up_snapshots())
    after
        stop_listener_guard(Guard)
    end.

%% A migration that restored the listeners handles its snapshots itself.
released_prep_snapshot_unknown_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        {_, Owner, Token} = prep_suspend_and_register(1),
        ok = rqm_listener_guard:release(Token),
        ?assertEqual(unknown, rqm_listener_guard:take_snapshot(Token)),
        ok = rqm_listener_guard:coordinator_done(Owner, false),
        assert_snapshot_not_deleted()
    after
        stop_listener_guard(Guard)
    end.

%% The coordinator lists the snapshots its cleanup could not delete: a node
%% it can't reach, and one whose setting keeps them.
coordinator_cleanup_lists_kept_snapshots_test(_Config) ->
    ok = application:set_env(rabbitmq_queue_migration, cleanup_snapshots_on_success, false),
    mock_snapshot_cleanup(),
    ok = prep_migration(1, undefined),
    State = #{
        node() => #{ebs_snapshot_state => ?PREP_SNAPSHOT, migration_id => migration_id(1)},
        'nonode@nohost' => #{
            ebs_snapshot_state => {<<"snap-there">>, <<"v">>, <<"i">>},
            migration_id => migration_id(1)
        }
    },
    ok = rqm_prepare:clean_up_preparation_snapshots(State),
    ?assertEqual(
        lists:sort([
            prep_entry(), {'nonode@nohost', <<"snap-there">>, <<"v">>, <<"i">>, preparation}
        ]),
        lists:sort(prep_snapshots_of(1))
    ),
    %% Listed once, however often it is recorded.
    ok = rqm_prepare:clean_up_preparation_snapshots(State),
    ?assertEqual(2, length(prep_snapshots_of(1))),
    ?assertEqual(0, meck:num_calls(rqm_snapshot, cleanup_snapshot, '_')).

queue_work_may_have_started_test(_Config) ->
    ok = prep_migration(1, undefined),
    ?assertNot(rqm_prep_snapshots:queue_work_may_have_started(migration_id(1))),
    ok = prep_migration(2, [prep_entry()]),
    ?assertNot(rqm_prep_snapshots:queue_work_may_have_started(migration_id(2))),
    ok = prep_migration(3, [{node(), <<"none">>, <<"none">>, <<>>}]),
    ?assert(rqm_prep_snapshots:queue_work_may_have_started(migration_id(3))),
    ?assert(rqm_prep_snapshots:queue_work_may_have_started(migration_id(4))).

%% What a restarted node does with the snapshot it noted (#434).
pending_verdict_test(_Config) ->
    lists:foreach(
        fun(Alive) ->
            ?assertEqual(forget, rqm_prep_snapshots:pending_verdict(started, Alive)),
            ?assertEqual(forget, rqm_prep_snapshots:pending_verdict(listed, Alive)),
            ?assertMatch({keep, _}, rqm_prep_snapshots:pending_verdict(not_found, Alive)),
            ?assertMatch({keep, _}, rqm_prep_snapshots:pending_verdict(unknown, Alive))
        end,
        [true, false, unknown]
    ),
    ?assertEqual(delete, rqm_prep_snapshots:pending_verdict(not_started, false)),
    ?assertEqual(wait, rqm_prep_snapshots:pending_verdict(not_started, true)),
    ?assertMatch({keep, _}, rqm_prep_snapshots:pending_verdict(not_started, unknown)).

%% Notes a snapshot taken in the mode configured now.
save_note(File, Owner, SnapshotState) ->
    rqm_prep_snapshots:save_pending(File, Owner, rqm_config:snapshot_mode(), SnapshotState).

pending_file(Config) ->
    filename:join(?config(priv_dir, Config), "rqm_preparation_snapshot").

ended_coordinator() ->
    Pid = coordinator(),
    MRef = erlang:monitor(process, Pid),
    Pid ! stop,
    receive
        {'DOWN', MRef, process, Pid, _} -> Pid
    end.

%% A node restarted after its coordinator ended the migration before any
%% queue work deletes the snapshot it noted, and the note.
pending_snapshot_deleted_after_restart_test(Config) ->
    File = pending_file(Config),
    mock_snapshot_cleanup(),
    ok = prep_migration(1, undefined),
    ok = save_note(
        File, {ended_coordinator(), migration_id(1)}, ?PREP_SNAPSHOT
    ),
    ?assert(filelib:is_regular(File)),
    ok = rqm_prep_snapshots:recover_pending(File),
    ?assertEqual([<<"snap-prep">>], cleaned_up_snapshots()),
    ?assertNot(filelib:is_regular(File)),
    %% Nothing is left to do at the next start.
    ok = rqm_prep_snapshots:recover_pending(File),
    ?assertEqual(1, meck:num_calls(rqm_snapshot, cleanup_snapshot, '_')).

%% A snapshot the migration's record lists, for a rollback or as kept, is
%% left alone; only the note is removed.
pending_snapshot_forgotten_when_recorded_test(Config) ->
    File = pending_file(Config),
    mock_snapshot_cleanup(),
    ok = prep_migration(1, [{node(), <<"snap-prep">>, <<"vol-1">>, <<"i-1">>}]),
    ok = prep_migration(2, [prep_entry()]),
    lists:foreach(
        fun(N) ->
            Owner = {ended_coordinator(), migration_id(N)},
            ok = save_note(File, Owner, ?PREP_SNAPSHOT),
            ok = rqm_prep_snapshots:recover_pending(File),
            ?assertNot(filelib:is_regular(File))
        end,
        [1, 2]
    ),
    ?assertEqual(0, meck:num_calls(rqm_snapshot, cleanup_snapshot, '_')).

%% A migration whose coordinator still runs is still in preparation, and its
%% coordinator cleans up after it.
pending_snapshot_left_to_live_coordinator_test(Config) ->
    File = pending_file(Config),
    mock_snapshot_cleanup(),
    ok = prep_migration(1, undefined),
    Coordinator = coordinator(),
    try
        ok = save_note(File, {Coordinator, migration_id(1)}, ?PREP_SNAPSHOT),
        ok = rqm_prep_snapshots:recover_pending(File),
        ?assert(filelib:is_regular(File)),
        ?assertEqual(0, meck:num_calls(rqm_snapshot, cleanup_snapshot, '_'))
    after
        Coordinator ! stop,
        _ = file:delete(File)
    end.

%% A snapshot of a migration with no record is kept.
pending_snapshot_kept_without_record_test(Config) ->
    File = pending_file(Config),
    mock_snapshot_cleanup(),
    ok = mnesia:dirty_delete(queue_migration, migration_id(434)),
    Owner = {ended_coordinator(), migration_id(434)},
    ok = save_note(File, Owner, ?PREP_SNAPSHOT),
    ok = rqm_prep_snapshots:recover_pending(File),
    ?assertNot(filelib:is_regular(File)),
    ?assertEqual(0, meck:num_calls(rqm_snapshot, cleanup_snapshot, '_')).

%% One that cleanup_snapshots_on_success keeps is listed in the status.
pending_snapshot_kept_by_setting_listed_test(Config) ->
    ok = application:set_env(rabbitmq_queue_migration, cleanup_snapshots_on_success, false),
    File = pending_file(Config),
    mock_snapshot_cleanup(),
    ok = prep_migration(1, undefined),
    Owner = {ended_coordinator(), migration_id(1)},
    ok = save_note(File, Owner, ?PREP_SNAPSHOT),
    ok = rqm_prep_snapshots:recover_pending(File),
    ?assertEqual([prep_entry()], prep_snapshots_of(1)),
    ?assertNot(filelib:is_regular(File)),
    ?assertEqual(0, meck:num_calls(rqm_snapshot, cleanup_snapshot, '_')).

%% A snapshot taken in another snapshot mode than the one configured now is
%% kept, and listed: deleting it in this mode would delete nothing.
pending_snapshot_of_other_mode_kept_test(Config) ->
    File = pending_file(Config),
    mock_snapshot_cleanup(),
    ok = prep_migration(1, undefined),
    Owner = {ended_coordinator(), migration_id(1)},
    ok = rqm_prep_snapshots:save_pending(File, Owner, ebs, ?PREP_SNAPSHOT),
    ok = application:set_env(rabbitmq_queue_migration, snapshot_mode, tar),
    ok = rqm_prep_snapshots:recover_pending(File),
    ?assertEqual([prep_entry()], prep_snapshots_of(1)),
    ?assertNot(filelib:is_regular(File)),
    ?assertEqual(0, meck:num_calls(rqm_snapshot, cleanup_snapshot, '_')).

%% A note preparation cannot remove fails the preparation.
pending_note_not_removed_fails_test(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "note-dir"),
    ok = filelib:ensure_dir(filename:join([Dir, "rqm_preparation_snapshot", "x"])),
    ok = application:set_env(rabbit, data_dir, Dir),
    try
        ?assertMatch(
            {error, {preparation_note_not_removed, _, _}}, rqm_prep_snapshots:clear_pending()
        )
    after
        application:unset_env(rabbit, data_dir)
    end.

%% Deleting a snapshot removes its note, but not another snapshot's.
pending_note_cleared_by_delete_test(Config) ->
    ok = application:set_env(rabbit, data_dir, ?config(priv_dir, Config)),
    File = pending_file(Config),
    mock_snapshot_cleanup(),
    Owner = {ended_coordinator(), migration_id(1)},
    try
        ok = rqm_prep_snapshots:save_pending(Owner, {<<"snap-other">>, <<"v">>, <<"i">>}),
        ok = rqm_prep_snapshots:delete(?PREP_SNAPSHOT),
        ?assert(filelib:is_regular(File)),
        ok = rqm_prep_snapshots:save_pending(Owner, ?PREP_SNAPSHOT),
        ok = rqm_prep_snapshots:delete(?PREP_SNAPSHOT),
        ?assertNot(filelib:is_regular(File))
    after
        ok = rqm_prep_snapshots:clear_pending(),
        application:unset_env(rabbit, data_dir)
    end.

%% A snapshot kept after preparation is shown as such, and is not one a
%% rollback restores from.
kept_prep_snapshots_not_restorable_test(_Config) ->
    Entry = prep_entry(),
    ?assertNot(rqm_prep_snapshots:has_restorable_snapshots([Entry])),
    ?assert(
        rqm_prep_snapshots:has_restorable_snapshots([
            Entry, {node(), <<"snap-1">>, <<"v">>, <<"i">>}
        ])
    ),
    ok = prep_migration(1, [Entry]),
    #{snapshots := [Formatted]} = rqm_mgmt_json:migration_to_json_detail(
        element(2, rqm_db:get_migration(migration_id(1)))
    ),
    ?assertMatch(#{snapshot_id := <<"snap-prep">>, kept_after_preparation := true}, Formatted).

%% A snapshot the guard kept, because its node lost the connection to the
%% coordinator, is still handed to the cleanup of the failed preparation,
%% which runs only when no queue work started.
kept_prep_snapshot_handed_to_cleanup_test(_Config) ->
    Guard = start_listener_guard(),
    mock_snapshot_cleanup(),
    try
        ok = prep_migration(1, undefined),
        {Coordinator, _, Token} = prep_suspend_and_register(1),
        MRef = guard_monitor(),
        Guard ! {'DOWN', MRef, process, Coordinator, noconnection},
        ok = wait_for_new_guard_monitor(MRef, 50),
        ok = stop_coordinator(Coordinator),
        assert_resumed([l1]),
        assert_snapshot_not_deleted(),
        State = #{
            node() => #{
                ebs_snapshot_state => ?PREP_SNAPSHOT,
                connection_preparation_state => #{guard_token => Token}
            }
        },
        ?assertEqual(ok, rqm_node_prepare:clean_up_preparation_snapshot(State)),
        assert_snapshot_deleted(),
        ?assertEqual(unknown, rqm_listener_guard:take_snapshot(Token))
    after
        stop_listener_guard(Guard)
    end.

%% =============================================================================
%% Length limits only the quorum queue would get (#427)
%% =============================================================================

set_test_policies(Policies, OpPolicies) ->
    persistent_term:put(?TEST_POLICIES_KEY, {Policies, OpPolicies}).

%% The policies rabbit_policy reads, for the suitability check of a quorum
%% queue (#427): none, unless a test sets them with set_test_policies/2.
mock_test_policies() ->
    case lists:member(rabbit_runtime_parameters, meck:mocked()) of
        true ->
            ok;
        false ->
            ok = meck:new(rabbit_runtime_parameters, [passthrough, no_link]),
            ok = meck:expect(rabbit_runtime_parameters, list, fun(_VHost, Component) ->
                {Policies, OpPolicies} = persistent_term:get(?TEST_POLICIES_KEY, {[], []}),
                case Component of
                    <<"policy">> -> Policies;
                    <<"operator_policy">> -> OpPolicies
                end
            end)
    end.

test_policy(Name, Pattern, ApplyTo, Priority, Definition) ->
    [
        {vhost, <<"/">>},
        {name, Name},
        {value, [
            {<<"pattern">>, Pattern},
            {<<"apply-to">>, ApplyTo},
            {<<"priority">>, Priority},
            {<<"definition">>, Definition}
        ]}
    ].

ha_test_policy() ->
    test_policy(<<"ha">>, <<"^q">>, <<"queues">>, 0, [{<<"ha-mode">>, <<"all">>}]).

%% A mirrored classic queue with the policy RabbitMQ would give it.
limited_queue(Name, Args) ->
    ok = mock_test_policies(),
    rabbit_policy:set(scope_queue(Name, #{args => Args, mirrored => false})).

length_limit_issues(Queue) ->
    mock_classic_queues([Queue]),
    case rqm_checks_suitability:check_queue_suitability(<<"/">>, #{}) of
        ok ->
            [];
        {error, {unsuitable_queues, #{problematic_queues := Issues}}} ->
            [D || #unsuitable_queue{reason = quorum_length_limit, details = D} <- Issues]
    end.

%% The ha-mode policy does not apply to a quorum queue, so a lower-priority
%% policy for quorum queues only gives it a limit the classic queue lacks.
quorum_only_policy_limit_unsuitable_test(_Config) ->
    set_test_policies(
        [
            ha_test_policy(),
            test_policy(<<"qq">>, <<"^q">>, <<"quorum_queues">>, -1, [{<<"max-length">>, 5}])
        ],
        []
    ),
    ?assertEqual(
        [#{limits => [#{limit => <<"max-length">>, value => 5}]}],
        length_limit_issues(limited_queue(<<"q1">>, []))
    ).

%% A classic queue whose own limit is the same or lower is not refused; a
%% higher one is.
classic_limit_covers_quorum_limit_test(_Config) ->
    set_test_policies(
        [
            ha_test_policy(),
            test_policy(<<"qq">>, <<"^q">>, <<"quorum_queues">>, -1, [{<<"max-length">>, 5}])
        ],
        []
    ),
    ?assertEqual([], length_limit_issues(limited_queue(<<"q1">>, [{<<"x-max-length">>, long, 5}]))),
    meck:unload(),
    ?assertEqual([], length_limit_issues(limited_queue(<<"q1">>, [{<<"x-max-length">>, long, 3}]))),
    meck:unload(),
    ?assertMatch(
        [#{limits := [#{limit := <<"max-length">>, value := 5}]}],
        length_limit_issues(limited_queue(<<"q1">>, [{<<"x-max-length">>, long, 10}]))
    ).

%% The temporary quorum queue, tmp_<timestamp>_<name>, is checked too.
temporary_queue_limit_unsuitable_test(_Config) ->
    set_test_policies(
        [
            ha_test_policy(),
            test_policy(
                <<"tmp">>, <<"^tmp_">>, <<"quorum_queues">>, 0, [{<<"max-length-bytes">>, 100}]
            )
        ],
        []
    ),
    ?assertEqual(
        [#{limits => [#{limit => <<"max-length-bytes">>, value => 100}]}],
        length_limit_issues(limited_queue(<<"q1">>, []))
    ).

%% An operator policy's limit counts as well.
operator_policy_limit_unsuitable_test(_Config) ->
    set_test_policies(
        [ha_test_policy()],
        [test_policy(<<"op">>, <<"^q">>, <<"quorum_queues">>, 0, [{<<"max-length">>, 7}])]
    ),
    ?assertEqual(
        [#{limits => [#{limit => <<"max-length">>, value => 7}]}],
        length_limit_issues(limited_queue(<<"q1">>, []))
    ).

quorum_length_limit_issue_message_test(_Config) ->
    set_test_policies(
        [
            ha_test_policy(),
            test_policy(<<"qq">>, <<"^q">>, <<"quorum_queues">>, -1, [{<<"max-length">>, 5}])
        ],
        []
    ),
    mock_classic_queues([limited_queue(<<"q1">>, [])]),
    {<<"/">>, [{_, {unsuitable, Issues}}], _} = rqm_compat_checker:check_vhost(<<"/">>),
    ?assertMatch([{quorum_length_limit, _}], Issues).

%% =============================================================================
%% More messages than the quorum queue's length limit (#436)
%% =============================================================================

%% Answers a classic queue's info call with these counts, until killed.
answer_queue_counts(Messages, Bytes) ->
    receive
        {'$gen_call', From, {info, _Items}} ->
            gen:reply(From, {ok, [{messages, Messages}, {message_bytes, Bytes}]}),
            answer_queue_counts(Messages, Bytes)
    end.

%% A reject-publish classic queue with these arguments, whose process answers
%% with these counts.
counted_queue(Name, Args, Messages, Bytes) ->
    Pid = spawn_link(fun() -> answer_queue_counts(Messages, Bytes) end),
    Queue = limited_queue(Name, [{<<"x-overflow">>, longstr, <<"reject-publish">>} | Args]),
    amqqueue:set_pid(Queue, Pid).

over_limit_issues(Queue) ->
    mock_classic_queues([Queue]),
    case rqm_checks_suitability:check_queue_suitability(<<"/">>, #{}) of
        ok ->
            [];
        {error, {unsuitable_queues, #{problematic_queues := Issues}}} ->
            [D || #unsuitable_queue{reason = over_quorum_length_limit, details = D} <- Issues]
    end.

%% A reject-publish queue can hold more messages than its own limit, which
%% the quorum queue keeps; one that holds no more is suitable.
over_quorum_max_length_unsuitable_test(_Config) ->
    set_test_policies([ha_test_policy()], []),
    Args = [{<<"x-max-length">>, long, 5}],
    ?assertEqual(
        [#{limits => [#{limit => <<"max-length">>, value => 5, current => 6}]}],
        over_limit_issues(counted_queue(<<"q1">>, Args, 6, 10))
    ),
    meck:unload(),
    ?assertEqual([], over_limit_issues(counted_queue(<<"q1">>, Args, 5, 10))).

%% The byte limit, here the lower of the argument and the quorum queue's
%% policy.
over_quorum_max_length_bytes_unsuitable_test(_Config) ->
    set_test_policies(
        [
            ha_test_policy(),
            test_policy(
                <<"qq">>, <<"^q">>, <<"quorum_queues">>, -1, [{<<"max-length-bytes">>, 300}]
            )
        ],
        []
    ),
    Args = [{<<"x-max-length-bytes">>, long, 100}],
    ?assertEqual(
        [#{limits => [#{limit => <<"max-length-bytes">>, value => 100, current => 150}]}],
        over_limit_issues(counted_queue(<<"q1">>, Args, 1, 150))
    ),
    meck:unload(),
    ?assertEqual([], over_limit_issues(counted_queue(<<"q1">>, Args, 1, 100))).

%% The temporary quorum queue's limit counts, the lower one if both get one.
over_temporary_queue_limit_unsuitable_test(_Config) ->
    set_test_policies(
        [
            ha_test_policy(),
            test_policy(<<"tmp">>, <<"^tmp_">>, <<"quorum_queues">>, 0, [{<<"max-length">>, 3}])
        ],
        []
    ),
    ?assertEqual(
        [#{limits => [#{limit => <<"max-length">>, value => 3, current => 4}]}],
        over_limit_issues(counted_queue(<<"q1">>, [{<<"x-max-length">>, long, 10}], 4, 10))
    ).

%% A queue whose quorum queue gets no limit is not asked for its counts.
no_quorum_limit_queue_not_asked_test(_Config) ->
    set_test_policies([ha_test_policy()], []),
    Queue = amqqueue:set_pid(limited_queue(<<"q1">>, []), self()),
    ?assertEqual([], over_limit_issues(Queue)),
    receive
        {'$gen_call', _, {info, _}} = Call -> ct:fail({queue_asked, Call})
    after 0 -> ok
    end.

%% A queue that cannot be asked is left to the disk check.
unanswered_queue_not_over_limit_test(_Config) ->
    set_test_policies([ha_test_policy()], []),
    {Pid, MRef} = spawn_monitor(fun() -> ok end),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    end,
    Queue = amqqueue:set_pid(limited_queue(<<"q1">>, [{<<"x-max-length">>, long, 5}]), Pid),
    ?assertEqual([], over_limit_issues(Queue)).

over_quorum_length_limit_issue_message_test(_Config) ->
    set_test_policies([ha_test_policy()], []),
    mock_classic_queues([counted_queue(<<"q1">>, [{<<"x-max-length">>, long, 5}], 6, 10)]),
    {<<"/">>, [{_, {unsuitable, Issues}}], _} = rqm_compat_checker:check_vhost(<<"/">>),
    ?assertMatch([{over_quorum_length_limit, _}], Issues).

%% The suitability check returns the queues with a limit that did not answer
%% in time, for the disk check; one that cannot be asked is not among them.
suitability_returns_timed_out_queues_test(_Config) ->
    set_test_policies([ha_test_policy()], []),
    Hung = spawn_link(fun() -> timer:sleep(infinity) end),
    Args = [{<<"x-max-length">>, long, 5}],
    HungQueue = amqqueue:set_pid(limited_queue(<<"q1">>, Args), Hung),
    GoneQueue = amqqueue:set_pid(limited_queue(<<"q2">>, Args), dead_pid()),
    Queues = [HungQueue, GoneQueue],
    mock_classic_queues(Queues),
    ?assertEqual(
        {ok, [amqqueue:get_name(HungQueue)]},
        rqm_checks_suitability:queue_suitability(<<"/">>, #{}, Queues)
    ),
    unlink(Hung),
    exit(Hung, kill).

%% The disk check counts a queue the suitability check timed out on as not
%% reporting its size, without asking it again.
disk_check_does_not_ask_timed_out_queues_test(_Config) ->
    Self = self(),
    Q = queue_with_pid(<<"m.a">>, Self),
    Name = amqqueue:get_name(Q),
    ?assertEqual(
        {error, {queue_size_unknown, [{Name, timeout}]}},
        from_other_process(fun() -> rqm_checks_resources:estimate_queues_disk_usage([Q], [Name]) end)
    ),
    receive
        {'$gen_call', _, {info, _}} = Call -> ct:fail({queue_asked, Call})
    after 0 -> ok
    end.

%% A start hands the queues the suitability check timed out on to the disk
%% check.
start_shares_timed_out_queues_with_disk_check_test(_Config) ->
    mock_validation_chain(),
    TimedOut = [rabbit_misc:r(<<"/">>, queue, <<"q1">>)],
    ok = meck:expect(rqm_checks_suitability, queue_suitability, 3, {ok, TimedOut}),
    ok = meck:expect(
        rqm_checks_resources, check_disk_space, 5, {error, {insufficient_disk_space, #{}}}
    ),
    _ = rqm:validate_migration(#{vhost => <<"/">>}),
    ?assert(meck:called(rqm_checks_resources, check_disk_space, ['_', '_', '_', '_', TimedOut])).

%% So does /check.
check_shares_timed_out_queues_with_disk_check_test(_Config) ->
    Q = amqqueue:set_pid(
        scope_queue(<<"m.a">>, #{}), spawn_link(fun() -> answer_queue_size(10) end)
    ),
    mock_classic_queues([Q]),
    ok = mock_disk_space(1 bsl 40, 0),
    ClusterResults = maps:from_list([
        {K, #{check_type => K, status => passed}}
     || K <- [
            migration_not_running,
            shovel_plugin,
            khepri_disabled,
            no_rollback_pending,
            relaxed_checks_setting,
            active_alarms,
            memory_usage,
            snapshot_not_in_progress,
            plugin_ready_on_all_nodes,
            snapshot_permitted,
            cluster_partitions
        ]
    ]),
    Checks = from_other_process(fun() ->
        rqm_checks:check_system_migration_readiness(
            <<"/">>, #{}, ClusterResults, {ok, ok, [amqqueue:get_name(Q)]}, [Q]
        )
    end),
    ?assertMatch(
        [#{status := failed}], [C || #{check_type := disk_space} = C <- Checks]
    ).

%% One decoder reads a node's snapshot state for both cleanup and the
%% migration record: an EBS snapshot and a tar archive are three-tuples,
%% snapshot mode none is its placeholder entry, and no snapshot or an
%% unknown shape is none (#166).
node_snapshot_shapes_test(_Config) ->
    Ebs = {<<"snap-1">>, <<"vol-1">>, <<"i-1">>},
    Tar = {<<"/tmp/a/n.tar.gz">>, <<"/tmp/a/">>, <<"host">>},
    ?assertEqual(Ebs, rqm_node_prepare:node_snapshot(#{ebs_snapshot_state => Ebs})),
    ?assertEqual(Tar, rqm_node_prepare:node_snapshot(#{ebs_snapshot_state => Tar})),
    ?assertEqual(
        {<<"none">>, <<"none">>, <<>>},
        rqm_node_prepare:node_snapshot(#{ebs_snapshot_state => <<"none">>})
    ),
    ?assertEqual(none, rqm_node_prepare:node_snapshot(#{})),
    ?assertEqual(
        none, rqm_node_prepare:node_snapshot(#{ebs_snapshot_state => {<<"snap-1">>, <<"vol-1">>}})
    ),
    ?assertEqual(
        none,
        rqm_node_prepare:node_snapshot(#{ebs_snapshot_state => {<<"snap-1">>, undefined, <<"i-1">>}})
    ).

%% Preparation syncs Mnesia's transaction log by asking the log itself: a
%% synced log returns ok, and a log that does not answer in time, or one
%% that is not open, fails the preparation instead of blocking it (#539).
transaction_log_sync_test(Config) ->
    Log = rqm_test_transaction_log,
    File = filename:join(?config(priv_dir, Config), "rqm_test_transaction_log.LOG"),
    {ok, Log} = disk_log:open([{name, Log}, {file, File}]),
    try
        ok = disk_log:alog(Log, record),
        ?assertEqual(ok, rqm_node_prepare:sync_disk_log(Log, 5000)),
        ok = disk_log:block(Log, true),
        ?assertError(
            {transaction_log_sync_failed, timeout},
            rqm_node_prepare:sync_disk_log(Log, 200)
        ),
        ok = disk_log:unblock(Log)
    after
        ok = disk_log:close(Log)
    end,
    ?assertError(
        {transaction_log_sync_failed, no_such_log},
        rqm_node_prepare:sync_disk_log(Log, 5000)
    ).

%% In snapshot mode none, the migration record lists the placeholder entry
%% for each node, as before, so that it shows that queue work may have
%% started (#166).
none_mode_snapshot_entries_test(_Config) ->
    Ebs = {<<"snap-1">>, <<"vol-1">>, <<"i-1">>},
    ?assertEqual(
        [{'a@host', <<"none">>, <<"none">>, <<>>}],
        rqm_node_prepare:extract_snapshots_from_preparation_state(#{
            'a@host' => #{ebs_snapshot_state => <<"none">>}
        })
    ),
    ?assertEqual(
        [{'a@host', <<"snap-1">>, <<"vol-1">>, <<"i-1">>}],
        rqm_node_prepare:extract_snapshots_from_preparation_state(#{
            'a@host' => #{ebs_snapshot_state => Ebs},
            'b@host' => #{}
        })
    ).

%% A failed migration's error names the queue whose record was marked failed
%% first, even when it reported after another one, as a timed-out queue does
%% while its shovels are cleared (#552).
failed_run_names_first_queue_marked_failed_test(_Config) ->
    Id = real_id_migration('failure_order@host'),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"failed">>),
    Early = rabbit_misc:r(<<"/">>, queue, <<"q.early">>),
    Late = rabbit_misc:r(<<"/">>, queue, <<"q.late">>),
    Unrecorded = rabbit_misc:r(<<"/">>, queue, <<"q.unrecorded">>),
    ok = failed_queue_record(Early, Id, {1, 0, 0}),
    ok = failed_queue_record(Late, Id, {2, 0, 0}),
    LateError = {error, Late, message_count_mismatch},
    EarlyError = {error, Early, timeout},
    UnrecordedError = {error, Unrecorded, boom},
    ?assertError(
        {migration_failed_rollback_pending, {errors, [EarlyError, LateError, ok, UnrecordedError]}},
        rqm_coordinator:handle_migration_result(
            {error, [LateError, ok, UnrecordedError, EarlyError]}, Id, erlang:system_time(second)
        )
    ).

%% The order only chooses the error's first queue: a result it cannot order
%% leaves the results as they came, and the run still raises as a
%% rollback_pending failure (#552).
failed_run_with_unordered_result_stays_rollback_pending_test(_Config) ->
    Id = real_id_migration('failure_order_fallback@host'),
    {ok, _} = rqm_db:update_migration_rollback_pending(Id, <<"failed">>),
    Late = rabbit_misc:r(<<"/">>, queue, <<"q.late">>),
    Early = rabbit_misc:r(<<"/">>, queue, <<"q.early">>),
    ok = failed_queue_record(Late, Id, {2, 0, 0}),
    ok = failed_queue_record(Early, Id, {1, 0, 0}),
    Results = [{error, Late, timeout}, {value, unexpected}, {error, Early, timeout}],
    ?assertError(
        {migration_failed_rollback_pending, {errors, Results}},
        rqm_coordinator:handle_migration_result({error, Results}, Id, erlang:system_time(second))
    ).

failed_queue_record(Resource, Id, FailedAt) ->
    mnesia:dirty_write(#queue_migration_status{
        key = {Resource, Id},
        queue_resource = Resource,
        migration_id = Id,
        total_messages = 0,
        migrated_messages = 0,
        status = failed,
        completed_at = FailedAt
    }).

%% When a migration ends interrupted, a queue its worker had started keeps
%% its message count, arguments and bindings, a queue its worker already
%% recorded as skipped, or completed, is kept as it is, and one still pending
%% is marked skipped with what it holds (#553).
interrupted_queue_keeps_its_record_test(_Config) ->
    Id = real_id_migration('interrupted_keep@host'),
    Started = rabbit_misc:r(<<"/">>, queue, <<"q.started">>),
    {ok, _} = rqm_db:create_queue_status(Started, Id),
    {ok, _} = rqm_db:store_original_queue_metadata(Started, Id, [{<<"x-a">>, longstr, <<"1">>}], [b]),
    {ok, _} = rqm_db:update_queue_status_started(Started, Id, 500),
    Recorded = rabbit_misc:r(<<"/">>, queue, <<"q.recorded">>),
    {ok, _} = rqm_db:create_queue_status(Recorded, Id),
    {ok, skipped} = rqm_db:skip_unstarted_queue(Recorded, Id, interrupted),
    [RecordedBefore] = mnesia:dirty_read(queue_migration_status, {Recorded, Id}),
    Pending = rabbit_misc:r(<<"/">>, queue, <<"q.pending">>),
    {ok, _} = rqm_db:create_queue_status(Pending, Id),
    {ok, _} = rqm_db:store_original_queue_metadata(Pending, Id, [], [p]),
    Completed = rabbit_misc:r(<<"/">>, queue, <<"q.completed">>),
    {ok, _} = rqm_db:create_queue_status(Completed, Id),
    {ok, _} = rqm_db:update_queue_status_completed(Completed, Id),
    [CompletedBefore] = mnesia:dirty_read(queue_migration_status, {Completed, Id}),
    {ok, _, interrupted} = rqm_coordinator:handle_migration_result(
        {interrupted, [
            {aborted, Started, interrupted},
            {aborted, Recorded, interrupted},
            {aborted, Pending, interrupted},
            {aborted, Completed, interrupted}
        ]},
        Id,
        erlang:system_time(second)
    ),
    ?assertMatch(
        [
            #queue_migration_status{
                status = skipped,
                error = [interrupted],
                total_messages = 500,
                original_queue_args = [{<<"x-a">>, longstr, <<"1">>}],
                original_bindings = [b]
            }
        ],
        mnesia:dirty_read(queue_migration_status, {Started, Id})
    ),
    ?assertEqual([RecordedBefore], mnesia:dirty_read(queue_migration_status, {Recorded, Id})),
    ?assertMatch(
        [
            #queue_migration_status{
                status = skipped, error = [interrupted], original_bindings = [p]
            }
        ],
        mnesia:dirty_read(queue_migration_status, {Pending, Id})
    ),
    ?assertEqual([CompletedBefore], mnesia:dirty_read(queue_migration_status, {Completed, Id})),
    ?assertMatch({ok, #queue_migration{skipped_queues = 3}}, rqm_db:get_migration(Id)).

%% A queue an interrupt stopped is skipped with a list of reasons, as every
%% other skipped queue is, and its status still reports interrupted (#166).
interrupted_skip_reason_is_a_list_test(_Config) ->
    Id = real_id_migration('interrupted_list@host'),
    Q = rabbit_misc:r(<<"/">>, queue, <<"q.interrupted">>),
    {ok, _, interrupted} = rqm_coordinator:handle_migration_result(
        {interrupted, [{aborted, Q, interrupted}]}, Id, erlang:system_time(second)
    ),
    [#queue_migration_status{status = skipped, error = Error}] =
        mnesia:dirty_read(queue_migration_status, {Q, Id}),
    ?assertEqual([interrupted], Error).
