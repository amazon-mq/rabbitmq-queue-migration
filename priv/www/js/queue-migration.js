// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0
// vim:ft=javascript:
// -*- mode: javascript; -*-

dispatcher_add(function(sammy) {
    sammy.get('#/queue-migration/status', function() {
        rqm_with_req('GET', '/queue-migration/status', null, function(/* resp */) {
            render({queue_migration_status: '/queue-migration/status', vhosts: '/vhosts'},
                   'queue-migration-status', '#/queue-migration/status');
        });
    });

    sammy.get('#/queue-migration/status/:migration_id', function() {
        var migrationPath = '/queue-migration/status/' + esc(this.params['migration_id']);
        rqm_with_req('GET', migrationPath, null, function(/* resp */) {
            render({queue_migration_detail_status: migrationPath},
                   'queue-migration-detail-status', '#/queue-migration/status');
        });
    });

    sammy.post('#/queue-migration/check', function() {
        var vhost = rqm_selected_vhost();
        if (vhost === null) {
            return false;
        }
        var requestBody = rqm_migration_options();
        if (requestBody === null) {
            // Results of a check run with other options would mislead.
            $('#compatibility-results').empty();
            return false;
        }

        rqm_with_req('POST', '/queue-migration/check/' + encodeURIComponent(vhost), JSON.stringify(requestBody), function(resp) {
            var data = JSON.parse(resp.responseText);
            var html = format('queue-migration-check-results', {compatibility_results: data});
            $('#compatibility-results').html(html);
        });

        return false;
    });

});

NAVIGATION['Admin'][0]['Queue Migration'] = ['#/queue-migration/status', "monitoring"];

// rqm_with_req: variant of with_req that intercepts 503 responses carrying
// the queue migration plugin's init-state JSON and renders a custom banner
// instead of letting check_bad_response show the management plugin's
// generic "Proxy: could not connect" error.
function rqm_with_req(method, path, body, ok_fun) {
    if (typeof has_auth_credentials === 'function' && !has_auth_credentials()) {
        location.reload();
        return;
    }

    var req = xmlHttpRequest();
    req.open(method, 'api' + path, true);
    var header = authorization_header();
    if (header !== null) {
        req.setRequestHeader('authorization', header);
    }
    req.setRequestHeader('x-vhost', current_vhost);
    req.onreadystatechange = function() {
        if (req.readyState !== 4) return;
        if (req.status === 503 && rqm_render_init_status_if_applicable(req)) {
            return;
        }
        if (req.status === 409 && rqm_show_conflict(req)) {
            return;
        }
        if (check_bad_response(req, true)) {
            ok_fun(req);
        }
    };
    req.send(body);
}

// A 409 means the migration's status changed before the request reached the
// server, for example an interrupt sent just after the migration finished.
// The management plugin's check_bad_response does not handle 409 and would
// stop the page's refresh timer, so show the reason and refresh instead.
// Returns false if the body is not the plugin's conflict JSON.
function rqm_show_conflict(req) {
    try {
        var data = JSON.parse(req.responseText);
        if (data && data.error === 'conflict' && typeof data.reason === 'string') {
            show_popup('warn', fmt_escape_html(data.reason));
            update();
            // update() stops the refresh timer and skips the refresh while
            // another request is in flight, so restart the timer here.
            reset_timer();
            return true;
        }
    } catch (e) {
        // Not the plugin's conflict JSON; fall through to check_bad_response.
    }
    return false;
}

// Returns true if the response was a 503 from the queue migration plugin's
// init-state gate AND the corresponding banner has been rendered. Returns
// false otherwise (e.g. 503 from elsewhere, or a body that does not parse
// as our JSON shape), in which case the caller falls through to standard
// management-plugin error handling.
function rqm_render_init_status_if_applicable(req) {
    try {
        var data = JSON.parse(req.responseText);
        if (data && (data.status === 'initializing' || data.status === 'unavailable' ||
                     data.status === 'failed')) {
            var html = format('queue-migration-init-status', data);
            replace_content('main', html);
            if (data.status !== 'failed') {
                // Re-run the route every 5 seconds while the plugin is
                // initialising. Skip the refresh if the user has navigated
                // away to a different page. Setting the same hash again
                // would not re-run it.
                var hash = window.location.hash;
                setTimeout(function() {
                    if (window.location.hash === hash &&
                        hash.indexOf('#/queue-migration/status') === 0) {
                        app.refresh();
                    }
                }, 5000);
            }
            return true;
        }
    } catch (e) {
        // Not the queue migration plugin's 503 JSON shape; let the caller
        // fall through to check_bad_response.
    }
    return false;
}

// Preserve batch size form state across page refreshes
$(document).ready(function() {
    // Save each option as it changes, and only that option: saving the whole
    // form would write a stale tab's values over options saved from another
    // tab. Batch Size and Tolerance are saved on input too, because a refresh
    // can re-render the form while a value is being typed.
    $(document).on('change input', 'input[name="batch_mode"], #batch_size, #migration-vhost, #skip_unsuitable_queues, #allow_message_ttl, #batch_order, #tolerance, #set_default_queue_type', function() {
        switch (this.id) {
        case 'migration-vhost':
            // Keep the saved vhost while none is selected
            if ($(this).val()) {
                localStorage.setItem('rqm_vhost', $(this).val());
            }
            break;
        case 'skip_unsuitable_queues':
            localStorage.setItem('rqm_skip_unsuitable', $(this).is(':checked'));
            break;
        case 'allow_message_ttl':
            localStorage.setItem('rqm_allow_message_ttl', $(this).is(':checked'));
            break;
        case 'batch_limited':
        case 'batch_all':
            localStorage.setItem('rqm_batch_mode', $('input[name="batch_mode"]:checked').val() || 'limited');
            break;
        case 'batch_size':
            localStorage.setItem('rqm_batch_size', $(this).val() || '10');
            break;
        case 'batch_order':
            localStorage.setItem('rqm_batch_order', $(this).val() || 'smallest_first');
            break;
        case 'tolerance':
            localStorage.setItem('rqm_tolerance', $(this).val() || '');
            break;
        case 'set_default_queue_type':
            localStorage.setItem('rqm_set_default_queue_type', $(this).val() || '');
            break;
        }
    });

    // Restore state when the form is rendered (use MutationObserver to detect
    // DOM changes). Restore each rendered form only once: the management UI's
    // periodic refresh also changes the DOM, and restoring again would
    // overwrite a value being typed.
    var restore = function() {
        var vhostSelect = $('#migration-vhost');
        if (vhostSelect.length > 0 && !vhostSelect.data('rqm-restored')) {
            vhostSelect.data('rqm-restored', true);
            var savedMode = localStorage.getItem('rqm_batch_mode') || 'limited';
            var savedSize = localStorage.getItem('rqm_batch_size') || '10';
            var savedVhost = localStorage.getItem('rqm_vhost');
            var savedSkip = localStorage.getItem('rqm_skip_unsuitable') === 'true';
            var savedOrder = localStorage.getItem('rqm_batch_order') || 'smallest_first';
            var savedTolerance = localStorage.getItem('rqm_tolerance') || '';
            var savedAllowTtl = localStorage.getItem('rqm_allow_message_ttl') === 'true';
            var savedDefaultType = localStorage.getItem('rqm_set_default_queue_type') || '';

            if (savedMode === 'all') {
                $('#batch_all').prop('checked', true);
            } else {
                $('#batch_limited').prop('checked', true);
            }
            $('#batch_size').val(savedSize);
            // Select the saved vhost, or / when none is saved, if it is listed.
            // Otherwise select no vhost, so that checking or starting asks the
            // user to pick one rather than using a vhost they did not choose:
            // a saved vhost may have been deleted since, and so may /.
            var wantedVhost = savedVhost === null ? '/' : savedVhost;
            var vhostOption = $('#migration-vhost').find('option').filter(function() {
                return this.value === wantedVhost;
            });
            if (vhostOption.length > 0) {
                $('#migration-vhost').val(wantedVhost).removeData('rqm-missing-vhost');
            } else if (savedVhost !== null) {
                $('#migration-vhost').prop('selectedIndex', -1)
                    .data('rqm-missing-vhost', savedVhost);
            } else {
                $('#migration-vhost').prop('selectedIndex', -1);
            }
            $('#skip_unsuitable_queues').prop('checked', savedSkip);
            $('#batch_order').val(savedOrder);
            $('#tolerance').val(savedTolerance);
            $('#allow_message_ttl').prop('checked', savedAllowTtl);
            $('#allow-message-ttl-warning').toggle(savedAllowTtl);
            // The mode is kept only for the page's lifetime, so a re-render
            // keeps it and every page load starts at safe (#561).
            $('#migration_mode').val(rqm_migration_mode);
            rqm_update_tolerance_state();
            $('#set_default_queue_type').val(savedDefaultType);

            // Update input disabled state based on radio selection
            $('#batch_size').prop('disabled', $('#batch_all').is(':checked'));
        }
    };

    new MutationObserver(restore).observe(document.body, { childList: true, subtree: true });
    // The form may have been rendered before the observer was attached.
    restore();
});

// Enable/disable batch size input based on radio button selection
$(document).on('change', 'input[name="batch_mode"]', function() {
    $('#batch_size').prop('disabled', $('#batch_all').is(':checked'));
});

// allow_message_ttl forces the tolerance to 100%, and an unsafe migration
// verifies no counts (#561), so the tolerance field has no effect with either.
function rqm_update_tolerance_state() {
    var unsafe = $('#migration_mode').val() === 'unsafe';
    $('#unsafe-mode-warning').toggle(unsafe);
    $('#tolerance').prop('disabled', $('#allow_message_ttl').is(':checked') || unsafe);
}

$(document).on('change', '#allow_message_ttl', function() {
    $('#allow-message-ttl-warning').toggle($(this).is(':checked'));
    rqm_update_tolerance_state();
});

// The selected mode, which survives the form's re-renders but not a page load.
var rqm_migration_mode = 'safe';

$(document).on('change', '#migration_mode', function() {
    rqm_migration_mode = $(this).val();
    rqm_update_tolerance_state();
});

// The vhost selected in the Virtual Host list, or null after telling the user
// to select one. Checking or starting must never fall back to a vhost the user
// did not choose.
function rqm_selected_vhost() {
    var select = $('#migration-vhost');
    var vhost = select.val();
    if (!vhost) {
        var missing = select.data('rqm-missing-vhost');
        if (select.find('option').length === 0) {
            show_popup('warn', 'No virtual host is available to check or migrate.');
        } else if (typeof missing === 'string') {
            show_popup('warn', 'The saved virtual host ' + fmt_escape_html(missing) +
                       ' is not in the list. Select a virtual host.');
        } else {
            show_popup('warn', 'Select a virtual host.');
        }
        return null;
    }
    return vhost;
}

// The options a migration start sends. The compatibility check sends the
// same ones, so it passes or fails as the start would. Returns null after
// telling the user when no batch is selected, a limited batch has no valid
// size, or the tolerance cannot be read or is outside 0-100: leaving either
// out would apply a default the user did not choose, and no batch_size
// migrates every queue.
function rqm_migration_options() {
    var requestBody = {};
    if ($('#migration_mode').val() === 'unsafe') {
        requestBody.mode = 'unsafe';
    }
    if ($('#skip_unsuitable_queues').is(':checked')) {
        requestBody.skip_unsuitable_queues = true;
    }
    if ($('#allow_message_ttl').is(':checked')) {
        requestBody.allow_message_ttl = true;
    }
    if ($('#batch_limited').length > 0 &&
        !$('#batch_limited').is(':checked') && !$('#batch_all').is(':checked')) {
        show_popup('warn', 'Select a Batch Size or All.');
        return null;
    }
    if ($('#batch_limited').is(':checked')) {
        var batchSizeText = String($('#batch_size').val() || '').trim();
        var batchSize = parseInt(batchSizeText, 10);
        if (!/^[0-9]+$/.test(batchSizeText) || batchSize < 1) {
            show_popup('warn', 'Batch Size must be a whole number of at least 1, or select All.');
            return null;
        }
        // Larger numbers are rounded, and JSON writes 1e21 and up as 1e+21.
        if (!Number.isSafeInteger(batchSize)) {
            show_popup('warn', 'Batch Size must be at most ' + Number.MAX_SAFE_INTEGER + ', or select All.');
            return null;
        }
        requestBody.batch_size = batchSize;
    }
    var batchOrder = $('#batch_order').val();
    if (batchOrder) {
        requestBody.batch_order = batchOrder;
    }
    // A number input reports text it cannot parse as an empty value, which
    // would otherwise mean "use the server's tolerance".
    // A number outside 0-100 is refused too: the server would refuse it.
    var toleranceInput = $('#tolerance').get(0);
    var tolerance = parseFloat($('#tolerance').val());
    if (toleranceInput && !toleranceInput.disabled &&
        ((toleranceInput.validity && toleranceInput.validity.badInput) ||
         (!isNaN(tolerance) && !(tolerance >= 0 && tolerance <= 100)))) {
        show_popup('warn', 'Message Count Tolerance must be a number from 0 to 100, or empty.');
        return null;
    }
    if (!$('#tolerance').prop('disabled') && !isNaN(tolerance)) {
        requestBody.tolerance = tolerance;
    }
    var defaultQueueType = $('#set_default_queue_type').val();
    if (defaultQueueType) {
        requestBody.set_default_queue_type = defaultQueueType;
    }
    return requestBody;
}

$(document).on('click', '#start-migration-btn', function() {
    var vhost = rqm_selected_vhost();
    if (vhost === null) {
        return;
    }
    var requestBody = rqm_migration_options();
    if (requestBody === null) {
        return;
    }
    if (requestBody.mode === 'unsafe' &&
        !confirm('Start an unsafe migration?\n\nClients stay connected, no snapshots are ' +
                 'taken and no rollback is possible. Messages of the queues being migrated are ' +
                 'lost or duplicated unless every publisher and consumer of them is stopped first.')) {
        return;
    }

    rqm_with_req('POST', '/queue-migration/start/' + encodeURIComponent(vhost), JSON.stringify(requestBody), function(req) {
        var data = null;
        try {
            data = JSON.parse(req.responseText);
        } catch (e) {
            data = null;
        }
        $('#migration-started-message').show();
        $('#migration-controls').hide();
        $('#migration-in-progress').show();
        // Give the migration time to write its record before reading it, and
        // open it only if the user is still on the migration list.
        setTimeout(function() {
            if (data && data.migration_id &&
                window.location.hash === '#/queue-migration/status') {
                window.location.hash = '#/queue-migration/status/' + encodeURIComponent(data.migration_id);
            } else {
                update();
            }
        }, 3000);
    });
});

$(document).on('click', '.interrupt-migration-btn', function() {
    var migrationId = $(this).data('migration-id');
    rqm_with_req('POST', '/queue-migration/interrupt/' + encodeURIComponent(migrationId), null, function(resp) {
        update();
        reset_timer();
    });
});

// Keep the cluster as a failed migration left it, instead of restoring it
// from the migration's snapshots. Until then, no other migration can start.
$(document).on('click', '.skip-rollback-btn', function() {
    var migrationId = $(this).data('migration-id');
    var hasSnapshots = String($(this).data('has-snapshots')) === 'true';
    var orphaned = String($(this).data('orphaned')) === 'true';
    var message = hasSnapshots ?
        'Keep the cluster as this migration left it, without restoring it from ' +
        'its snapshots?\n\nAfter this, restoring from this migration\'s snapshots would ' +
        'undo any later migration.\n\n' :
        'Keep the cluster as this migration left it?\n\n';
    // An orphan's queues at risk are those it did not finish (#294).
    message += orphaned ?
        'A new migration does not recover the queues this one did not finish: ' +
        'a queue still in progress or failed may have its messages in a temporary queue named ' +
        'tmp_<timestamp>_<queue name>, and its classic queue may already be deleted. ' +
        'Wait until its queues stop changing, then check each one and recover its messages by hand.' :
        'A new migration does not recover the failed queues: ' +
        'a queue that failed may have its messages in a temporary queue named ' +
        'tmp_<timestamp>_<queue name>, and its classic queue may already be deleted. ' +
        'Check each failed queue and recover its messages by hand.';
    if (!confirm(message)) {
        return;
    }
    rqm_with_req('POST', '/queue-migration/status/' + encodeURIComponent(migrationId),
                 JSON.stringify({status: 'rollback_skipped'}), function(resp) {
        update();
        // update() stops the refresh timer and skips the refresh while
        // another request is in flight, so restart the timer here.
        reset_timer();
    });
});

// Poll for migration status changes to toggle UI sections
setInterval(function() {
    if ($('#migration-in-progress').length === 0) return;

    rqm_with_req('GET', '/queue-migration/status', null, function(resp) {
        var data = JSON.parse(resp.responseText);
        var inProgress = data.status === 'in_progress';
        if (inProgress) {
            $('#migration-controls').hide();
            $('#migration-in-progress').show();
            update();
        } else {
            $('#migration-controls').show();
            $('#migration-in-progress').hide();
            $('#migration-started-message').hide();
        }
    });
}, 5000);

// An orphaned migration is in_progress, or interrupted, but its coordinator
// stopped, so it will not finish (#294).
function fmt_migration_status(status, orphaned) {
    if (orphaned === true) {
        return '<span class="status-red">Coordinator Stopped</span>';
    } else if (status === 'in_progress') {
        return '<span class="status-blue">In Progress</span>';
    } else if (status === 'completed') {
        return '<span class="status-green">Completed</span>';
    } else if (status === 'interrupted') {
        return '<span class="status-yellow">Interrupted</span>';
    } else if (status === 'failed') {
        return '<span class="status-red">Failed</span>';
    } else if (status === 'rollback_pending') {
        return '<span class="status-red">Rollback Pending</span>';
    } else if (status === 'rollback_skipped') {
        return '<span class="status-yellow">Rollback Skipped</span>';
    } else if (status === 'rollback_completed') {
        return '<span class="status-green">Rollback Completed</span>';
    } else {
        return '<span>' + status + '</span>';
    }
}

function fmt_system_status(status) {
    if (status === 'in_progress') {
        return 'In Progress';
    } else if (status === 'not_running') {
        return 'Idle';
    } else {
        return status;
    }
}

function fmt_queue_status(status) {
    if (status === 'pending') {
        return '<span class="status-yellow">Pending</span>';
    } else if (status === 'in_progress') {
        return '<span class="status-blue">In Progress</span>';
    } else if (status === 'completed') {
        return '<span class="status-green">Completed</span>';
    } else if (status === 'failed') {
        return '<span class="status-red">Failed</span>';
    } else if (status === 'skipped') {
        return '<span class="status-yellow">Skipped</span>';
    } else {
        return '<span>' + status + '</span>';
    }
}

// The progress_percentage the API returns.
function fmt_progress_bar(percent) {
    return '<div class="progress-bar"><div class="progress" style="width: ' + percent + '%"></div></div> ' + percent + '%';
}

// The plugin version, linked to its release when it is a release tag.
function fmt_rqm_version(version) {
    if (!version) return '';
    if (/^\d+\.\d+\.\d+$/.test(version)) {
        return '&nbsp;|&nbsp; <a rel="noopener noreferrer" href="https://github.com/amazon-mq/rabbitmq-queue-migration/releases/tag/' +
            fmt_string(version) + '" target="_blank">Version ' + fmt_string(version) + ' ↗</a>';
    }
    return '&nbsp;|&nbsp; <span title="This build was not produced from a release tag">Version ' +
        fmt_string(version) + ' (dev build)</span>';
}

function fmt_queue_resource(resource) {
    if (!resource) return '';

    // Try to use link_queue if available, otherwise fallback to plain text
    try {
        if (typeof link_queue === 'function') {
            return link_queue(resource.vhost, resource.name);
        } else {
            // Fallback: just show the queue name as plain text
            return resource.name;
        }
    } catch (e) {
        // If link_queue fails, fallback to plain text
        return resource.name;
    }
}

// Custom sort function for migration tables that defaults to descending order
function fmt_sort_desc_by_default(display, sort) {
    var prefix = '';
    if (current_sort == sort) {
        prefix = '<span class="arrow">' +
            (current_sort_reverse ? '&#9650; ' : '&#9660; ') +
            '</span>';
    }
    return '<a class="sort" sort="' + sort + '">' + prefix + display + '</a>';
}

// Compatibility check formatters

function fmt_check_type_name(checkType) {
    var nameMap = {
        'migration_not_running': 'No Migration Running',
        'shovel_plugin': 'Shovel Plugin',
        'khepri_disabled': 'Khepri Disabled',
        'no_rollback_pending': 'No Rollback Pending',
        'relaxed_checks_setting': 'Relaxed Checks Setting',
        'leader_balance': 'Queue Leader Balance',
        'queue_synchronization': 'Queue Synchronization',
        'queue_suitability': 'Queue Suitability',
        'disk_space': 'Disk Space',
        'queue_count': 'Queue Count',
        'active_alarms': 'Active Alarms',
        'memory_usage': 'Memory Usage',
        'snapshot_not_in_progress': 'EBS Snapshot Status',
        'plugin_ready_on_all_nodes': 'Plugin Ready on All Nodes',
        'snapshot_permitted': 'Snapshot Permitted',
        'cluster_partitions': 'Cluster Partitions'
    };
    return nameMap[checkType] || checkType;
}

function fmt_compatibility_status(compatible) {
    return compatible ?
        '<span class="status-green">Compatible</span>' :
        '<span class="status-red">Unsuitable</span>';
}

function fmt_issue_type(type) {
    var typeMap = {
        'unsuitable_overflow': 'Unsuitable Overflow',
        'unsynchronized': 'Unsynchronized Mirrors',
        'queue_expires': 'Queue Expiry',
        'message_ttl': 'Message TTL',
        'quorum_length_limit': 'Quorum Queue Length Limit',
        'over_quorum_length_limit': 'Over Quorum Queue Length Limit',
        'name_too_long': 'Name Too Long',
        'interrupted': 'Interrupted',
        'migration_failed': 'Migration Failed'
    };
    return typeMap[type] || type;
}

function toggle_issue_details(queueName) {
    $('#issues-' + queueName).toggle();
}
