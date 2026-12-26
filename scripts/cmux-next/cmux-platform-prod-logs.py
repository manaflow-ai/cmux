#!/usr/bin/env python3
"""cmux-platform Workers Logs for one UTC window and one exact machine or team, stored only in private HQ.

Nobody could read cmux-platform production logs: cmux-platform's own worker-log-read.yml got HTTP 403 on every
Workers Logs query against cmux-platform-production (its deploy credential has no observability read). The
cmux-platform Workers live in the same account as cmux-api (cmux-platform-production binds cmux-api's Durable
Objects by script name), so this reads them with cmux-api-prod-logs.yml's credential and its private store.

The run log is PUBLIC: stdout contains only row_count and a private HQ comment pointer, as in cmux-api-prod-logs.py,
whose private-store writer, hashing and typed projection this reuses. On top of it:
- The service is one of SERVICES, exactly. Anything else refuses before a credential is read.
- The id is one exact `vm_...` (a machine) or `team_...` (a team), else nothing is queried. An event belongs to it
  only when its parsed log line names that id in every identity field of that kind (ID_KEYS) and names it at
  least once: a missing, duplicate, non-string or conflicting identity drops the event, before counting. A URL or
  search term never proves ownership.
- `team_of:vm_...` first reads that machine's own lines and then reads the one team they name (TEAM_OF); when they
  name none or several, the machine's own lines are the read (its header counts the teams in `team_of_teams`).
  A machine read's header lists its lines' team tags (`teams`).
- Needles are required and only refine the kept rows; the private header says only whether any row was kept.
- A Worker console line keeps its fields only when its `msg` is exactly one of PLATFORM_MSGS, the constant msg
  literals of cmux-platform's src/server; ids print as `h:` plus a sha256 prefix.
- Service, id and needles come from the dispatch event file, never from step env (echoed in the public log).
- The id `window` reads no one's lines: it counts the whole window's events by minute, kind, entrypoint, outcome,
  method, route, status, script version (hashed) and allowlisted msg with its typed token fields, every id dropped.
  An id-scoped read keeps nothing when the platform's own request events name no id (most do not): cmux-platform#1442,
  2026-11-16, ten scoped reads kept 0 of 105-208 events while journeys failed with 503 owner.unreachable, 502
  vm_unavailable and ECONNRESET, and only the window's outcomes could say which side failed.
- The id `count` walks 1-7 whole days (`days`, from `start` or `days` ago) in one run, each needle one of the reader's
  own msg literals read server-side chunk by chunk, and keeps only counts by UTC day and fixed fields, ints summed:
  no id, no time finer than a day. A window is capped at 60 minutes, so a 7-day count took about 168 dispatches.
- The id `after` (needle `after`) says what became of the teams whose VM account was not ready: how many had a machine
  within 10 minutes, within a day, later or never, by cause and first day, and the lines of each hour. No id leaves.
- The id `cause` (needle `cause`) reads one line of the cmux-api beside the chosen platform Worker: why it gives a
  personal team no VM account, as lines and teams by cause and day. No id and no sentence of the line leaves.
- The id `taken` (needle `taken`) says how many spares chats took in each hour, and how many of them were paused within
  10 and within 15 minutes of it. No id leaves.

  python3 -I cmux-platform-prod-logs.py --from 2026-11-11T13:20:00Z --minutes 30 --from-event "$GITHUB_EVENT_PATH" < token
  python3 -I cmux-platform-prod-logs.py --from ... --service cmux-platform-production --id vm_x --needles "spare" < token

stdin: one line, a Cloudflare API token that may read Workers observability. Never printed.
"""
import argparse
import datetime
import importlib.util
import itertools
import json
import math
import os
import re
import statistics
import sys
import time
import urllib.error
import urllib.request

_spec = importlib.util.spec_from_file_location(
    "cmux_api_prod_logs", os.path.join(os.path.dirname(os.path.abspath(__file__)), "cmux-api-prod-logs.py"))
base = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base)

# cmux-vm's Workers (workers/cmux-vm, the VM API in front of the VM provider) live in the same account: the platform
# binds cmux-vm-staging by script name. cmux-platform#1442: the platform logged `cloud provider call failed` in bursts
# and only cmux-vm's own lines say which provider operation failed with which status. Its lines name no machine or
# team, so a cmux-vm service reads only `window`.
VM_SERVICES = ("cmux-vm-production", "cmux-vm-staging")
# cmux-platform-development lives in the same account: its never_bound and bind_late lines (bind_probe) are the guest
# facts a Cloud lane reads after a fresh create, and cmux-platform's worker-log-read.yml gets 403 on it too.
SERVICES = ("cmux-platform-production", "cmux-platform-staging", "cmux-platform-development") + VM_SERVICES
PAGES = base.PAGES
MAX_ROWS = base.MAX_ROWS
# `m_...` is a Cloud v2 machine (cmux-platform workers/cmux-cloud-v2, mounted in the platform Worker, so its lines are
# in the same Workers Logs): it names itself in `machine`, as a vm_ line does.
ID_INPUT = re.compile(r"^(vm|team|m)_[A-Za-z0-9_-]{1,64}$")
# `team_of:vm_...` reads the team that the machine's own lines name. A team read needs the platform's team id, and the
# id a caller holds can be another namespace's: run 46158958288 (staging, 2026-11-28 15:16Z) read team_968c... and
# scanned 0 events (hq#37691) while vm_f53516...'s own lines named a different team (h:b32ab6f3bd99, hq#37638), so the
# 1877 test_reaped lines of that window could not be tied to the machine's owner object.
TEAM_OF = re.compile(r"^team_of:(vm_[A-Za-z0-9_-]{1,64})$")
# The parsed fields that name a machine or a team on a cmux-platform log line (src/server writes `machine` and
# `team` most, and machineId / vmId / teamId on some lines). Every one present must equal the id.
ID_KEYS = {"vm": ("machine", "machineId", "machine_id", "vm", "vmId", "vm_id"),
           "team": ("team", "teamId", "team_id")}
ALL_ID_KEYS = frozenset(k for keys in ID_KEYS.values() for k in keys)

# Exact msg literals in cmux-platform src/server (non-test .ts, `msg: "..."`), as of main 1c9f9328 (2026-11-26).
# Refreshed from dbba2c7 (2026-11-15): 142 literals the platform added since were dropped as `unlisted`, among them
# cloud.machine.edge_dns (cmux-platform#2242), so a read of the 2026-11-26 21:46Z signed-out machine could not say
# whether its edge DNS check ran. A read's header now names each dropped msg that is a plain token (unlisted_msgs).
# A template or computed msg is never here; add one only when it is a literal written by our code.
# cloud.pass.slow, cloud.verify.slow and cloud.divergence.slow (CloudCore.ts boundedWait) name the machine whose
# alarm pass outran PASS_WAIT_MS; read at 2026-11-27 10:38Z they were dropped while the drill team's object was overloaded.
PLATFORM_MSGS = frozenset({
    "after-response work failed",
    "alarm time not finite",
    "approval post failed",
    "billing.margin.stripe_failed",
    "billing.margin.stripe_live_key_refused",
    "cloud acpmux",
    "cloud approval answer ignored",
    "cloud approval redelivery not admitted",
    "cloud approval run past its in-flight bound",
    "cloud approval settle pending",
    "cloud coderouter edge",
    "cloud environment build failed",
    "cloud environment setup did not start",
    "cloud git egress",
    "cloud github api egress",
    "cloud guest exec failed",
    "cloud late-VM lookup failed",
    "cloud legacy seed capture not deleted",
    "cloud machine autosize",
    "cloud machine guest call",
    "cloud machine guest rpc failed",
    "cloud mesh acl",
    "cloud mesh attach",
    "cloud mesh creation",
    "cloud mesh maintenance",
    "cloud mesh read",
    "cloud platform edge",
    "cloud provider call failed",
    "cloud provider route",
    "cloud router route",
    "cloud sccache",
    "cloud slow call failed",
    "cloud usage facts failed",
    "cloud usage ledger fact refused",
    "cloud usage ledger refused a whole batch",
    "cloud vm api capture unconfirmed at its deadline",
    "cloud vm api snapshot capture refused",
    "cloud vm api snapshot capture unconfirmed",
    "cloud.allotment.admit",
    "cloud.allotment.admit_failed",
    "cloud.approval.gate",
    # cmux-platform#2614: each platform machine delete, its carrier site and the frames that asked (callers).
    "cloud.carrier.delete",
    "cloud.approval.run",
    "cloud.billing.checkout",
    "cloud.bind.rpc",
    "cloud.call.abandoned",
    "cloud.census.first_replies_failed",
    "cloud.census.first_turn_failed",
    "cloud.census.put_failed",
    "cloud.census.settle_failed",
    "cloud.census.start_gaps_failed",
    "cloud.census.starts_failed",
    "cloud.census.sweep_failed",
    "cloud.census.wake_echo_failed",
    "cloud.claim_fence_failed",
    "cloud.claim_fence_retry_alarm_failed",
    "cloud.claim_fence_retry_read_failed",
    "cloud.claim_fence_retry_reset_failed",
    "cloud.claim_fence_retry_write_failed",
    "cloud.commit_probe.size",
    "cloud.connect.read",
    "cloud.create.adopted",
    "cloud.create.approved",
    "cloud.create.attach_after_bind",
    "cloud.create.image_refollowed",
    "cloud.create.submit",
    "cloud.create.trace",
    "cloud.create.trace_unsent",
    "cloud.divergence.read",
    "cloud.divergence.read_failed",
    "cloud.divergence.slow",
    "cloud.egress.failed",
    "cloud.egress.org_invalid",
    "cloud.egress.read",
    "cloud.entitlement.no_stack_user",
    "cloud.entitlement.paid_read_unavailable",
    "cloud.entitlement.profile_heal_failed",
    "cloud.entitlement.read_failed",
    "cloud.flight_join.long",
    "cloud.fold.parked",
    "cloud.fold.read",
    "cloud.fold.read_failed",
    "cloud.fold.skipped",
    "cloud.fork_snapshot_delete_failed",
    "cloud.guest.up",
    "cloud.idle.kept",
    "cloud.idle.pause_not_sent",
    "cloud.idle.policy_read_failed",
    "cloud.image.cache.failed",
    "cloud.image.follow",
    "cloud.image.follow.read_failed",
    "cloud.image.follow.seeded",
    "cloud.machine.bind",
    # A machine list page whose meter and view work passed SLOW_LIST_MS (cmux-platform#2870 CloudCore.ts logSlowList):
    # how many machines and the meter/views split, so a slow list reads as in-object work or as waiting before it.
    "cloud.machine.list.slow",
    # A Cloud read of 250 ms or more, timed by the Worker across its RPC (cmux-platform#3038 ReadTiming.ts): the wait
    # before the object (input gate), its awaited work, and the reply, since the object's own clock reads 0.
    "cloud.read.slow",
    # A guest still unbound two minutes into its create, read and maybe restarted (cmux-platform CloudCore
    # nudgeLateBinds): kept with its bind_probe projection and `kicked`.
    "cloud.machine.bind_late",
    # The edge name check after a bind or claim (cmux-platform CloudCore.ts checkEdgeDns): resolved, flushed, kicked,
    # unresolved, no_answer, failed or no_route, its exit and why (bind or claim); dns_upstream is dropped, and an
    # unresolved line's guest DNS facts keep only counts and flags (edge_dns_guest).
    "cloud.machine.edge_dns",
    "cloud.machine.exec_wake",
    "cloud.machine.ledger_wake",
    "cloud.machine.mesh_enroll",
    "cloud.machine.mesh_unenrolled",
    "cloud.machine.pausing_failed",
    "cloud.machine.pausing_told",
    "cloud.machine.person_pause_rewoken",
    "cloud.machine.power_overdue",
    "cloud.machine.scaler_pause_held",
    "cloud.machine.size_read_failed",
    "cloud.machine.start_overdue",
    "cloud.machine.turn_cancelled",
    "cloud.machine.turn_release_failed",
    "cloud.machine.turn_sleep",
    "cloud.machine.turn_sleep_breaker",
    "cloud.machine.turn_sleep_guard",
    "cloud.machine.turn_wake_gave_up",
    "cloud.machine.verify_failed",
    # A read of a machine in an unsettled state that answered and settled nothing (cmux-platform CloudCore.ts
    # noteUnsettled), about one line an hour: the record's status and the VM's own (`vm`, one of VM_STATES or none).
    "cloud.machine.verify_unsettled",
    "cloud.machine.woken_behind_ledger",
    "cloud.machine.woken_watch_failed",
    "cloud.machine_request",
    "cloud.machine_request.consent_failed",
    "cloud.member_removed.paused",
    # A machine's hour of awake time nobody asked for is used up for the day: from here its minutes count again.
    "cloud.meter.unused_wake_limit",
    "cloud.migration.classic_admitted",
    "cloud.mutations.orphan_resolved",
    "cloud.mutations.pre_fence",
    "cloud.ops.create",
    "cloud.parked_wake",
    "cloud.parked_wake_failed",
    "cloud.pass.abandoned",
    "cloud.pass.slow",
    # The machine's agent could not be told of a pause (cmux-platform#5209): `outcome` is the kind of error.
    "cloud.pause.agent_signal",
    "cloud.pause.page_cache",
    "cloud.pause.trace",
    "cloud.pause.watchdog_hold",
    "cloud.person_layer.expired",
    "cloud.platform_stop_allocations_failed",
    "cloud.pool.cleared",
    "cloud.pool.paused",
    "cloud.pool.refused",
    "cloud.pool.spend_limit_set",
    "cloud.pool.warning",
    "cloud.prune_probe.long",
    "cloud.quota.vm_limit",
    "cloud.record.reconcile_failed",
    "cloud.rows.scan_large",
    "cloud.record.stale",
    "cloud.record.unknown",
    "cloud.room.failed",
    "cloud.spare.claimed",
    "cloud.spare.gateway_read",
    "cloud.spare.hold_refused",
    # cmux-platform#2882 (CloudDO.ts claimSpareCreate): a create no spare shape fits (pre_no_shape), with only the
    # size it asked and how many of cpu/memory/disk it named, so the misses can be counted by shape.
    "cloud.spare.no_shape",
    "cloud.spare.promotion_failed",
    "cloud.spare.ready_failed",
    "cloud.spare.ready_told",
    "cloud.spare.replay_failed",
    "cloud.spare.restarting",
    "cloud.spare.room_failed",
    "cloud.spare.room_ledger_failed",
    "cloud.spare.snapshot_failed",
    "cloud.spare.unrouted",
    "cloud.spend_cap.alert",
    "cloud.spend_cap.cleared",
    "cloud.spend_cap.paused",
    "cloud.spend_cap.read_failed",
    "cloud.spend_cap.record_failed",
    "cloud.spend_cap.warning",
    "cloud.start.first_reply",
    "cloud.start.submit",
    "cloud.start.trace",
    "cloud.start_trace.unwritten",
    "cloud.submit.cut_off",
    "cloud.usage.report_failed",
    "cloud.usage.reported",
    # A Cloud v2 wake's split (cmux-platform#3676): the platform's ownerResume (CloudV2Platform.ts, the carrier's read,
    # join, call and wait to running) and the cloud-v2 driver's (platform.ts PlatformDriver.resume: the call, the exec
    # wait, the install exec). Production 2026-12-10 had wakes with 5 s and 1.9 s that no trace held.
    # A create refused for a taken key and what the key's first create left (CloudCore.ts createOnce); a lost create the
    # Scaler's sweep asked again and was refused (Scaler.ts refusedForGood): fixed words and a count.
    "cloud.create.conflict",
    # A Cloud machine's refused edge sign-in: why, and whether its install key is refused too (MachineEdgeSigninRoute.ts).
    "cloud.edge_signin.refused",
    "machines.alarm.failed",
    "machines.sweep.intent_refused",
    "machines.sweep.intent_ended",
    # Why the platform made no Cloud v2 machine, for a chat or for a spare (platform.ts createRefused): fixed words.
    "cloud.v2.create_refused",
    "cloud.v2.idle_pause",
    "cloud.v2.owner_resume",
    "cloud.v2.resume",
    # A machine started ahead of time that never connected, and who waited for it (cloud-ts control.ts spareLink).
    "cloud.v2.spare_silent",
    "cloud.v2.woken_not_told",
    "cloud.v2.woken_unknown",
    "cloud.verify.slow",
    "cloud.wake_echo.note_failed",
    "cloud.wake_served.note_failed",
    "cloud.wake_probe.long",
    "cloud.work_machine.failed",
    "cloud.work_machine.not_ready",
    "cloud.work_machine.ready",
    "cloud.work_machine.skipped",
    "cloud.work_machine.started",
    "cloud_environment.secret_changed",
    "cloud_environment.vault_edge_grants",
    "config.team_id_kind",
    "connector.repo_token.requested",
    "dep_cache.read",
    "dep_cache.write",
    "environment builder lookup gave up",
    "environment builder not deleted yet",
    "environment encryption configuration is invalid; secrets are refused",
    "environment.activity.failed",
    "error",
    # One line per request the Worker answers (cmux-platform RequestLog.ts): its method, route shape and status.
    "http.request",
    "extensions.crawl",
    "extensions.link_deferred",
    "grant check",
    "hub.call",
    "hub.linked",
    "hub.unlinked",
    "inference.call_ledger",
    "inference.call_shared",
    "inference.config_invalid",
    "inference.finish_failed",
    # cmux-platform#2648 (InferenceGatewayRoute.ts staleTokenRetry): a machine token just past its expiry, answered 503
    # and retried instead of 401; the line says which route and how many seconds stale.
    "inference.gateway_token_stale",
    "inference.request",
    "inference.settle_failed",
    "inference.spend.read_failed",
    "inference.spend_guard.settle_failed",
    "inference.spend_guard.skipped",
    "inference_gateway.spares_remade",
    "install_counts.additions",
    "install_counts.upload",
    "install_keys.jwks_load_failed",
    "late environment builder not deleted",
    "machine autosize",
    "machine autosize arm failed",
    "machine autosize event failed",
    "machine autosize press failed",
    "machine autosize tick failed",
    "machine create refused, falling back",
    "machine github token",
    "machine github token refused",
    "machine legacy provider",
    "machine placement",
    "machine placement unavailable",
    "machine provider census",
    "machine reservation release failed",
    "machine state put failed",
    "machine turn standby not deleted",
    "machine.access_copy_failed",
    "machine.child_join_minted",
    "machine.device_delete_pending",
    "machine.device_session",
    "machine.egress_mismatch_destroy_failed",
    "machine.github_revoke_failed",
    "machine.guests_revoked",
    "machine.join_minted_by_enrollment",
    "machine.join_minted_for_pairing",
    "machine.mesh_purge_failed",
    "machine.mesh_retire_failed",
    "machine.node_fence_failed",
    "machine.phantom_check_failed",
    "machine.phantom_dropped",
    "machine.reap_deferred",
    "machine.reap_protected",
    "machine.reaped",
    # Reaper.ts strandedHold: an expired machine the reaper held (or, in warn mode, would hold) because work was left.
    "machine.reap_stranded",
    "machine.rejoin_retire_failed",
    "machine.repo_fetch",
    "machine.resize.guest_shape",
    "machine.revoked_with_server",
    "machine.rotation_retire_failed",
    "machine.self_capabilities",
    "machine.self_capabilities_refused",
    "machine.self_revoked",
    "machine.vault_edges_kept",
    "machine.vault_edges_retry_stopped",
    "machine.vault_edges_retry_unarmed",
    "machine.vault_grant",
    "machine.wg_key_rotate",
    "machines.admission.leak_settled",
    "machines.cloud.adopt",
    "machines.create.write_back_refused",
    "machines.gate.wait",
    "machines.lease.ended",
    "machines.lease.idle_pause",
    "machines.lease.machine_deleted",
    "machines.lease.pruned",
    "machines.lease.rows",
    "machines.lease.rows_failed",
    "machines.lease.side_state_pruned",
    "machines.lease.store_large",
    "machines.lease.wake",
    "machines.outbox.unknown_op",
    "machines.parked_prune_failed",
    "machines.spare.claim",
    "machines.spare.cut_failed",
    "machines.spare.fill",
    "machines.spare.fill_diagnostic_unavailable",
    "machines.spare.finish",
    "machines.spare.finish_resend",
    "machines.spare.hold_failed",
    "machines.spare.ledger_failed",
    "machines.spare.passes_failed",
    "machines.spare.refill_put_failed",
    "machines.spare.refresh",
    "machines.spare.remade",
    "machines.spare.remake_failed",
    "machines.spare.reserve",
    "machines.spare.room_unread",
    "machines.spare.running",
    "machines.spare.settle",
    "machines.spare.warm",
    "machines.spare.wedged",
    "machines.spare.wedged_release_failed",
    "mcp connector install untracked",
    "mcp connector revoke pending",
    "mcp_servers.added",
    "mcp_servers.connect_started",
    "mcp_servers.oauth_failed",
    "mcp_servers.removed",
    "memory.error",
    "mesh.device.delete_pending",
    "mesh.device.delete_refused",
    "mesh.device.enrolled",
    "mesh.device.intent_pending",
    "mesh.device.mesh_unknown",
    "mesh.device.unavailable",
    "mesh.authority.unavailable",
    "mesh.hub.slow",
    "mesh.hub.unavailable",
    "mesh.node.detached",
    # Mesh.ts: a control message its sender may not send, by `code` and the operation's fixed name (`op`).
    "mesh.send.refused",
    "native network target",
    "outbox dead letters replayed",
    "outbox delivery failed",
    "outbox projection dropped",
    "outbox row dead-lettered",
    "owner state full",
    "owner wake failed",
    "owner_tokens.jwks_load_failed",
    "platform machine call",
    "platform machine operation waiting",
    "registered.slot_gone_revoke_failed",
    "scim.failed",
    "scim.user.create",
    "scim.user.delete",
    "scim.user.update",
    "security mail dropped",
    "session_moves.recorded",
    "sign-in policy unreachable",
    "socket frame failed",
    "stack keys unreachable",
    "started",
    "sync.gc.step_failed",
    "sync.stored_facts.failed",
    "system op refused",
    "team machine audit write failed",
    "team selection unreachable",
    "team.member_access_ended",
    "team.member_access_unended",
    "team_import.failed",
    "team_import.plan",
    "team_import.retry",
    "team_import.start",
    "team_import.undo",
    "team_import.undo_retry",
    "team_scim.token_revoked",
    "team_scim.token_rotated",
    "team_sso.jit",
    "team_sso.jit_reverted",
    "team_usage.read",
    "token.spend_cap",
    "tokens.failed",
    "tokens.leaked",
    "turn checkpoints pruned",
    "turn machine deleted",
    "turn rewind",
    "turn rewind restores again at the machine limit",
    "turn rewind source cleanup failed",
    "turn standby alarm",
    "turn standby alarm pass failed",
    "turn standby delete failed",
    "turn standby evicted",
    "turn standby not cooled",
    "turn standby resumed",
    "turn standby skipped",
    "usage fact unpriced",
    "usage.audit",
    "usage.delete",
    "usage.export",
    "usage.level",
    "usage.policy",
    "usage.seat_days_failed",
    "usage.upload",
    "vault.alert_feed_failed",
    "vault.edge_rule_untracked",
    "vault.env_deleted",
    "vault.env_migrated",
    "vault.env_policy",
    "vault.env_written",
    "vault.erased",
    "vault.grant_expired",
    "vault.grant_removed",
    "vault.grant_written",
    "vault.machine_read",
    "vault.migrate_failed",
    "vault.open_failed",
    "vault.read_alert",
    "vault.save_undo_failed",
    "vault.secret_unverified",
    "vault.tailnet_holder_claimed",
    "vault.tailnet_holder_released",
    "vault.tailnet_node_deleted",
    "vault.tailnet_node_open_failed",
    "vault.tailnet_node_read",
    "vault.tailnet_node_written",
    "vault.upstream_read",
    "vault.user_key_created",
    "vault.user_key_open_failed",
    "vault.user_key_rewrapped",
    "vm api tenant not ready",
    "vm install revoke failed",
    "webhooks.created",
    "webhooks.deleted",
    "webhooks.emit_failed",
    "webhooks.rotated",
    "workspace environment watch failed",
    "workspace machine: carrier workspace mark not written",
    "workspace machine: extra machine not deleted",
    "workspace machine: machine with internet for an offline chat not deleted",
    "workspace machine: platform scope not written",
    # Added from cmux-platform main d5621a0b (2026-12-07): these 84 were dropped as `unlisted`, among them
    # cloud.machine.inbound_repause_confirmed, so a read of a spare that never turned ready (production 2026-12-06
    # 06:02Z) dropped 10 lines about that team's machines.
    "breakglass",
    "cloud exec direct grant failed",
    "cloud machine credential",
    "cloud ssh endpoint",
    "cloud.abuse.hold",
    "cloud.abuse.hold.refused",
    "cloud.abuse.release",
    "cloud.billing.classic_link_failed",
    "cloud.census.capacity_fallback_failed",
    "cloud.census.running_builds_failed",
    "cloud.census.running_updaters_failed",
    "cloud.census.transitional_failed",
    "cloud.create.claim_threw",
    "cloud.create.edge_rule_remake",
    "cloud.create.rules_reused",
    "cloud.create.threw",
    "cloud.create.unanswered",
    "cloud.create.unanswered_settled",
    "cloud.egress.limit.over",
    "cloud.egress.limit.refused",
    "cloud.idle.alarm_failed",
    "cloud.idle.pause_update_answered",
    "cloud.idle.pause_update_check",
    "cloud.idle_backstop.applied",
    "cloud.image.follow.handed",
    "cloud.lockdown.read_failed",
    "cloud.machine.delete_retried",
    "cloud.machine.edge_dns_gave_up",
    "cloud.machine.inbound_repause_confirmed",
    "cloud.machine.person_repause_held",
    "cloud.machine.provider_reconciled",
    "cloud.machine.rollout_ring",
    "cloud.machine.running_seconds.failed",
    "cloud.machine.ssh_carrier_no_wake",
    "cloud.machine.vm_deleted",
    "cloud.machine_resize",
    "cloud.network.observe",
    "cloud.paid_dry_run.set",
    "cloud.pause.disk_clean",
    "cloud.pause.stranded",
    "cloud.pool.credit_minutes",
    "cloud.prewarm_wake",
    "cloud.prewarm_wake_failed",
    "cloud.route_test.refused",
    "cloud.snapshot.watchdog_hold",
    "cloud.spare.prestart",
    "cloud.spare.prestart_failed",
    "cloud.spare.prestart_skip",
    "cloud.start.waited_pausing",
    "cloud.transitional.overdue",
    "cloud.wake_echo.sockets",
    "hub.stripe_oauth_refresh_failed",
    "hub.vault_revoke_failed",
    "hub.vault_revoke_skipped",
    "inference.credits.checkout_failed",
    "inference.credits.refund_failed",
    "inference.credits.spend_failed",
    "inference.gateway_busy",
    "inference.gateway_token_lapsed",
    "inference.provider.balance_empty",
    "machine autosize note failed",
    "machine.exec",
    "machine.exec.other_token",
    "machine.join_store_retried",
    "machine.join_store_unavailable",
    "machine.message.undelivered",
    "machines.spare.fill_hedge_failed",
    "machines.spare.kept_image",
    "machines.spare.pending",
    "machines.spare.resume_hedged",
    "mesh device evicted",
    "mesh.carrier.stale_answer",
    "mesh.device.enroll_wait",
    "mesh.device.intent_stuck_revoked",
    "scim.roles_synced",
    "team vm retire sync failed",
    "team_scim.roles_set",
    "tokens.leak_mail",
    "triggers.email",
    "turn rewind restore mismatch",
    "vault.chat_value_kept",
    "vault.launch_value_kept",
    "web session",
    "workspace_machine.ensure",
})

INT, TOKEN, ID = base.INT, base.TOKEN, base.ID
MESH_BUDGET_OK = re.compile(r"^[A-Za-z][A-Za-z0-9_.]{0,63}$")
# Typed fields a kept line may keep; everything else on the line is dropped.
PUBLIC_FIELDS = {"team": ID, "teamId": ID, "machine": ID, "machineId": ID, "vm": ID, "vmId": ID, "user": ID,
                 "outcome": TOKEN, "code": TOKEN, "type": TOKEN, "step": TOKEN, "op": TOKEN, "kind": TOKEN,
                 "site": TOKEN, "phase": TOKEN, "status": INT, "attempts": INT, "fails": INT, "ms": INT,
                 "spares": INT, "wanted": INT, "live": INT, "total": INT, "failure": TOKEN, "reason": TOKEN,
                 "mode": TOKEN, "attempt": INT, "total_ms": INT, "path": TOKEN, "fallback": TOKEN, "behind": INT,
                 "paused_for_ms": INT, "why": TOKEN, "exit": INT,
                 # cloud.machine.mesh_enroll (cmux-platform MeshEnroll.ts): a real join says whether the guest's daemon
                 # restarted (restarted, deferred, restart_failed) and how many older credentials it revoked; an
                 # already-joined machine logs the same outcome "joined" with neither, so these two tell them apart.
                 "restart": TOKEN, "superseded": INT,
                 # cloud.approval.run's split (cmux-platform#2295): queued, re-admission, delivery and the run itself.
                 "queued_ms": INT, "admit_ms": INT, "delivery_ms": INT, "run_ms": INT,
                 # machines.spare.fill's refill timing (cmux-platform lane/spare-fill-log-timing, hq#31487): the create
                 # call, claim to fill start, the fill's age; and how many spares a claim could take.
                 "reserve_ms": INT, "claim_to_fill_ms": INT, "fill_age_ms": INT, "claimable": INT,
                 # machines.alarm.failed and machines.lease.store_large: how many leases one object keeps, how they
                 # stand, and the size of the one value that holds them.
                 "leases": INT, "released": INT, "failed": INT, "bound": INT, "kib": INT,
                 # machines.lease.machine_deleted (cmux-platform#5125): bound leases ended because their machine was
                 # deleted (`leases`), machines nobody has a record of, and leases still to ask about.
                 "unknown": INT, "left": INT,
                 # machines.lease.rows (cmux-platform#5095): bound leases copied to rows of their own, and where the
                 # list and a row disagree.
                 "copied": INT, "differs": INT, "row_only": INT, "where": TOKEN,
                 # cloud.prune_probe.long (cmux-platform#2391): ledger rows pruneAt walked on one commit, and how many abandoned.
                 "walked": INT, "abandoned": INT,
                 # cmux-platform#2407's busy-object probe: cloud.commit_probe.size (state and last event's sizes, commits
                 # in the minute), cloud.wake_probe.long (an alarm run split drain/onWake), cloud.flight_join.long.
                 "state_bytes": INT, "effects_bytes": INT, "commits": INT, "drain_ms": INT, "wake_ms": INT,
                 "waited_ms": INT,
                 # cloud.rows.scan_large (cmux-platform#2511, AllRows.ts eachRow): the table a scan walked, rows it
                 # read and kept; its `at` frames are kept only as function names (scan_callers). cmux-platform#2546
                 # adds the call site (the shared `site` above) and the pages it read.
                 "table": TOKEN, "rows": INT, "yielded": INT, "pages": INT,
                 # cloud.machine.exec_wake (cmux-platform#2791, CloudDO.ts execWake): the wake's budget, the machine's
                 # status before and after, and where it ended (running, a refusal step, or timeout:STEP).
                 "budget_ms": INT, "from": TOKEN, "to": TOKEN, "ended": TOKEN,
                 # cloud.machine.list.slow (cmux-platform#2870): the page's machine count and its meter and view time.
                 "machines": INT, "meter_ms": INT, "views_ms": INT,
                 # cloud.read.slow (cmux-platform#3038): the wait before CloudDO, its work, and the reply.
                 "wait_ms": INT, "in_ms": INT, "back_ms": INT,
                 # inference.gateway_token_stale (cmux-platform#2648): seconds past the token's expiry.
                 "stale_s": INT,
                 # "cloud mesh acl" (cmux-platform vmapi/Network.ts): a 429 backoff's member count, the VM API's budget
                 # tag and its retry-after, and a kept or adopted ACL's version and the members it leaves unreached, so
                 # a mesh whose every pass is refused names the limit it hits.
                 "vms": INT, "retry_after_s": INT, "acl_version": INT, "unreached": INT,
                 "carried": INT,
                 # cloud.spare.no_shape (cmux-platform#2882): the size a create no spare shape fits asked for.
                 "cpu": INT, "memory_mb": INT, "disk_mb": INT, "named": INT,
                 # "cloud machine guest call" (cmux-platform MachineGuest.ts GuestTiming): the route's sign-in, the
                 # CloudDO or direct-exec call, and inside it the membership check, fence, wake, guest-ready hold,
                 # driver setup, VM lookup and the VM API exec; then cmux-vm's own steps on that exec's answer (its
                 # Server-Timing: own = rate limit and ownership read side by side, connect inside read, upstream the
                 # provider). Before this the line read only total_ms and wake_ms (staging 2026-12-04: a 647 ms exec
                 # with nothing to say where it went).
                 "auth_ms": INT, "rpc_ms": INT, "member_ms": INT, "fence_ms": INT, "guest_wait_ms": INT,
                 "driver_ms": INT, "find_ms": INT, "exec_ms": INT, "calls": INT, "reused": INT, "own_ms": INT,
                 "rate_ms": INT, "read_ms": INT, "connect_ms": INT, "upstream_ms": INT,
                 # cloud.guest.up (cmux-platform GuestReach.ts): the came-up probe's tries until the guest answered.
                 "tries": INT,
                 # cloud.v2.owner_resume and cloud.v2.resume (cmux-platform#3676): a wake's steps, each in ms.
                 "call_ms": INT, "join_ms": INT, "bind_ms": INT, "vm_api_ms": INT, "provider_ms": INT}
# Booleans a kept line may keep, only as true or false (cloud.spare.gateway_read, cmux-platform#1629: what a spare
# claim's gateway check read: the shared route, a gateway host here, and whether the team's creates lack a rule;
# cloud.machine.start_overdue and power_overdue: whether the machine's create or call was still running).
# cloud coderouter edge / cloud platform edge no_rule (cmux-platform#2662): `kept`, whether the machine stays on the
# refresh schedule (rechecked every 5 min for 2 h) or was forgotten.
# cloud.pause.watchdog_hold `rehold` (a retry's second hold); cloud.guest.up `resumed` and `answered`.
# mesh.hub.unavailable `retried`: the first of two tries (cmux-platform Mesh.ts hubCallRetried), not a refusal.
PUBLIC_BOOLS = ("retried", "lacks", "shared", "host", "create_running", "call_running", "recycled", "found", "ok", "kept",
                "rehold", "resumed", "answered",
                # cloud.v2.resume: the wake was asked again after a draw of credits.
                "credits",
                # machines.lease.rows: the copy of every bound lease is marked as complete.
                "marked")
# How a pause's signal to the machine's agent went (cmux-platform PauseWatchdogHold.ts agentSignalCommand), on every
# cloud.pause.watchdog_hold line whose guest said it. Any other word reads `unknown`.
# cloud.transitional.overdue (cmux-platform Transitional.ts TRANSITIONAL_STATES): the line names how many of the team's
# machines are past their deadline per state. The reader kept only `total`, so a day of such lines could not say whether
# a person's machine would not start or one they had deleted was not gone yet. Kept as fixed words: the states, joined
# in this order, and how long the oldest is past its deadline, as a step.
OVERDUE_STATES = ("provisioning", "starting", "pausing", "deleting", "failed_counted", "paused_counted")
OVERDUE_STEPS = ((3600_000, "under_1h"), (6 * 3600_000, "1h_to_6h"), (24 * 3600_000, "6h_to_24h"))


def overdue_words(j):
    """{"states": "a+b", "oldest": step} of one cloud.transitional.overdue line; a part it does not say is left out."""
    states = [s for s in OVERDUE_STATES if isinstance(j.get(s), int) and not isinstance(j.get(s), bool) and j[s] > 0]
    ms = j.get("oldest_ms")
    known = isinstance(ms, (int, float)) and not isinstance(ms, bool) and ms >= 0
    return {**({"states": "+".join(states)} if states else {}),
            **({"oldest": next((w for bound, w in OVERDUE_STEPS if ms < bound), "over_24h")} if known else {})}


AGENT_SIGNALS = frozenset({"ok", "no_unit", "not_running", "denied", "no_bus", "other", "none"})
# inference.gateway_token_stale's route (InferenceGatewayRoute.ts staleTokenRetry); any other word reads `other`.
STALE_TOKEN_ROUTES = frozenset({"gateway", "provider", "router"})

# The step names a create or start trace marks (cmux-platform CloudCore.ts `trace.mark("...")`), each kept with its
# ms. Any other name is dropped, so a step a newer platform adds prints nothing until it is listed here.
# cloud.approval.run (cmux-platform#2295) carries an approved create's value.timings steps the same way.
TRACE_MSGS = frozenset({"cloud.create.submit", "cloud.create.trace", "cloud.start.submit", "cloud.start.trace",
                        "cloud.approval.run", "cloud.pause.trace"})
TRACE_STEPS = frozenset({
    "adopt", "answer", "attach_network", "bind_committed", "bind_file", "bind_wait", "budget", "carrier", "claim_prep",
    "driver", "edge", "ensure", "entitlements", "images", "needs_rule", "network", "plan_read", "power",
    "pre_steps", "prepare_network", "principal", "provider", "rate_limit", "real_state", "resources", "scaler", "setup", "spare_claim",
    "stale_submit", "submit", "vm_api",
})


# machines.spare.claim and machines.spare.finish (cmux-platform Scaler.ts claimSpare): `skipped`, each fixed reason a
# claim passed a spare over for (warming, paused, gateway_rule, generation, lost_*, ...) with its count, and `ms`, the
# cumulative ms per fixed step. Without them a claim that saw a spare and still created reads only `spares: 1`
# (production 2026-11-26 16:09Z and 16:46Z, hq#29939, hq#29940). A key that is not a plain token, or a count that is
# not an int, is dropped; an id-like key is hashed (base.typed TOKEN).
SPARE_COUNT_MSGS = frozenset({"machines.spare.claim", "machines.spare.finish"})
SPARE_COUNTS_MAX = 24
# workspace_machine.ensure (cmux-platform WorkspaceMachines.ts): `ms`, the cumulative ms per step after a machine is
# asked for, and `boot`, what it came from. Without these, the row doesn't say which step took the time. Fixed names
# only; a step a newer platform adds is dropped until it is listed here.
ENSURE_STEPS = ("spare_bound", "created", "workspace_bound", "provision", "mark", "read", "scope", "inject", "setup")
ENSURE_BOOTS = frozenset({"spare", "reserved", "snapshot", "environment", "base"})


def token_counts(counts):
    """{token: int} from a dict of fixed words to counts or ms; anything else is dropped. None when nothing is left."""
    if not isinstance(counts, dict):
        return None
    out = {}
    for k, v in counts.items():
        key, n = base.typed(TOKEN, k), base.typed(INT, v)
        if key is not None and n is not None and len(out) < SPARE_COUNTS_MAX:
            out[key] = n
    return dict(sorted(out.items())) or None


def ensure_split(j):
    """{ms, boot} from a workspace_machine.ensure line: listed steps with int ms and a listed boot, else nothing."""
    out, ms = {}, j.get("ms")
    if isinstance(ms, dict):
        kept = {k: ms[k] for k in ENSURE_STEPS if base.typed(INT, ms.get(k)) is not None}
        if kept:
            out["ms"] = kept
    if isinstance(j.get("boot"), str) and j["boot"] in ENSURE_BOOTS:
        out["boot"] = j["boot"]
    return out


def trace_steps(steps):
    """A trace's steps as {listed step: ms}; a non-int or unlisted step is dropped."""
    if not isinstance(steps, dict):
        return None
    out = {k: v for k, v in steps.items() if k in TRACE_STEPS and base.typed(INT, v) is not None}
    return dict(sorted(out.items(), key=lambda kv: kv[1]))


# A start trace's power call split (cmux-platform CloudCore.ts createTrace `power`, GuardedCloudDriver.power): `find`,
# `call` and `verify` are our VM API calls' wall time, `provider` the provider's own ms when the VM API names it. Without
# it a slow start reads only `power` (production 2026-11-26 22:42-23:42Z: 121058, 36714 and 32351 ms, all `power`), and
# whether cmux-vm or the provider held the time cannot be told apart.
# cmux-vm's own steps inside the call (cmux-platform Driver.ts PowerTiming own_ms, rate_ms, read_ms, connect_ms,
# admit_ms) are kept too: a start whose call took 428-926 ms with the provider at 75-446 ms (staging 2026-12-04) could
# not say whether the rest was cmux-vm's rate limit, its ownership read or its admission.
POWER_SPLIT = ("find_ms", "call_ms", "verify_ms", "provider_ms", "own_ms", "rate_ms", "read_ms", "connect_ms",
               "admit_ms")


# A start trace's `kind`, who the start was for (cmux-platform CloudCore.ts startKind: a person's, CLOUD_SPARE_RUNNING_MS's
# window resume, the channel refresh's, a warm's), and `before`, the VM's state before the call (Driver.ts powerBefore).
# hq#31259 (2026-11-26): a paused VM's start p50 6.6 s, max 121 s, and the slow ones matched no person's submit or
# claim; only these say which spare wake they were. Each is kept only as one of its fixed words, any other dropped.
START_KINDS = frozenset({"person", "window", "refresh", "warm"})
START_BEFORE = frozenset({"paused", "stopped", "pausing", "starting", "running", "other"})
# A create trace's `kind`, why the create ran (cmux-platform#2507 CloudCore.ts createKind): an unclaimed spare's, a
# restore's or fork's, else a start kind. cmux-vm's create queue is 3 slots, shared by development and staging, and
# 2026-11-28 01:36-01:48Z it refused 61 of 69 creates; only this says who filled it. Fixed words only, as above.
# `chat_spare` is a Cloud v2 standby, made ahead of a chat that has not come: nobody waits for it, so it is no person's.
CREATE_KINDS = START_KINDS | {"spare", "restore", "chat_spare"}
# A line's `team_tag` (cmux-platform TeamTag.ts): already one way, so a count reads how many teams and never which.
TEAM_TAG_OK = re.compile(r"t[0-9a-f]{10}")


def team_tag(j):
    """{"team_tag": tag} when the line carries a well-formed one, else {}."""
    v = j.get("team_tag")
    return {"team_tag": v} if isinstance(v, str) and TEAM_TAG_OK.fullmatch(v) else {}


# cloud.start.first_reply (cmux-platform StartTrace.ts firstReplyOf): `steps`, each hop's ms of one real chat's start
# (StartTrace.ts HOPS, hopDurations), `first`, the hop that opened its trace, and `cold`, the agent_start span's cold
# flag. Without them a 140-180 s create reads only `ms` and `path` (production 2026-11-27 05:15-06:50Z, hq#32155,
# hq#32203): boot, agent start and the model's own wait cannot be told apart. A hop not listed here is dropped.
FIRST_REPLY_HOPS = ("click", "send", "api", "carrier", "placement", "provider_create", "restore", "wake", "boot",
                    "network", "agent_auth", "agent_start", "model_request", "first_token")


def first_reply_split(j):
    """{steps, first, cold} from a first_reply line: listed hops with int ms, in HOPS order; anything else dropped."""
    out = {}
    steps = j.get("steps")
    if isinstance(steps, dict):
        kept = {h: steps[h] for h in FIRST_REPLY_HOPS if base.typed(INT, steps.get(h)) is not None}
        if kept:
            out["steps"] = kept
    if j.get("first") in FIRST_REPLY_HOPS:
        out["first"] = j["first"]
    cold = base.typed(INT, j.get("cold"))
    if cold is not None:
        out["cold"] = cold
    return out


def power_split(power):
    """{listed key: ms} from a trace's power split; a non-int or unlisted key is dropped. None when nothing is left."""
    if not isinstance(power, dict):
        return None
    out = {k: power[k] for k in POWER_SPLIT if base.typed(INT, power.get(k)) is not None}
    return out or None


# cloud.machine.start_overdue's bind_probe (cmux-platform NeverBoundProbe.ts): the guest's own read of why it never
# bound. Its `out` holds addresses, hosts and curl's words, so only typed facts leave: whether the bind file is there,
# an uptime band, whether the API host and the coderouter edge resolved, and each HTTPS try's status or curl error.
BIND_PROBE_OUTCOMES = frozenset({"ran", "failed", "bound", "no_route"})
UPTIME_BANDS = ((60, "lt60s"), (300, "60s-300s"), (900, "300s-900s"))
CURL_ERROR = re.compile(r"curl: \((\d{1,3})\)")
HTTP_CODE = re.compile(r"(?:^|\s)http=(\d{3})(?:\s|$)")
# The bind agent's own state (cmux-platform#2182 NeverBoundProbe.ts guestAgentLines): fixed tokens only.
# The class of the bind agent's last cloud or updater line when it logged no bind line (cmux-platform#2332
# NeverBoundProbe agent_last): which bind_now step held it. Only these fixed tokens leave; anything else reads "other".
AGENT_LAST = frozenset({
    "bind_line", "install_key_failed", "wireguard_key_failed", "waiting_bind_file", "bound_file_unreadable",
    "updater", "no_line", "cloud_other",
    # cmux-platform NeverBoundProbe updaterClasses: which updater line it was.
    "updater_flipped", "updater_channel_timeout", "updater_gate_refused", "updater_gate_unreadable",
    "updater_failed", "updater_updating", "updater_current", "updater_connect_hold", "updater_busy", "updater_off",
    "updater_exec_failed", "updater_first_ready", "updater_other",
})
AGENT_BIND = re.compile(r"^(no_line|none|noise_key_wait|noise_key_gave_up|restart_gate|daemon_info_failed|"
                        r"retry_http_\d{3}|retry_other|refused_[a-z._]{1,40}|invalid|bound|other)$")
HOST_SERVICE = frozenset({"active", "activating", "inactive", "failed", "deactivating", "reloading", "unknown"})
BIND_LATE_KICKED = frozenset({"yes", "no", "failed"})


def probe_facts(out):
    """The typed facts of a bind probe's out text, in NeverBoundProbe.ts's order: dns api then edge, https api then
    edge. Every value is a fixed word, a band or a small int."""
    facts = {}
    dns, https = [], []
    for raw in out.splitlines():
        ln = raw.strip()
        if ln in ("bind_file=present", "bind_file=missing"):
            facts["bind_file"] = ln.split("=", 1)[1]
        elif ln.startswith("uptime_s="):
            try:
                up = float(ln.split("=", 1)[1])
            except ValueError:
                continue
            if up >= 0:
                facts["uptime"] = next((band for limit, band in UPTIME_BANDS if up < limit), "ge900s")
        elif ln.startswith("nameservers="):
            facts["nameservers"] = len([n for n in ln.split("=", 1)[1].split(",") if n])
        elif ln.startswith("route="):
            facts["route"] = "default" if ln.split("=", 1)[1].strip() else "none"
        elif ln.startswith("dns ") and "=" in ln:
            dns.append("unresolved" if ln.rsplit("=", 1)[1].strip() in ("", "unresolved") else "resolved")
        elif ln.startswith("https "):
            err = CURL_ERROR.search(ln)
            code = HTTP_CODE.search(ln)
            if err:
                https.append(f"curl_{int(err.group(1))}")
            elif code and code.group(1) != "000":
                https.append(int(code.group(1)))
            else:
                https.append("no_answer")
        elif ln == "curl=absent":
            https = ["curl_absent", "curl_absent"]
        elif ln in ("bound_file=present", "bound_file=missing"):
            facts["bound_file"] = ln.split("=", 1)[1]
        elif ln.startswith("host_service="):
            v = ln.split("=", 1)[1]
            facts["host_service"] = v if v in HOST_SERVICE else ("none" if not v else "other")
        elif ln.startswith("noise_identity=") and ln.split("=", 1)[1].isdigit():
            facts["noise_identity"] = min(999, int(ln.split("=", 1)[1]))
        elif ln.startswith("agent_bind_lines=") and ln.split("=", 1)[1].isdigit():
            facts["agent_bind_lines"] = min(999_999, int(ln.split("=", 1)[1]))
        elif ln.startswith("agent_journal_lines=") and ln.split("=", 1)[1].isdigit():
            facts["agent_journal_lines"] = min(999_999, int(ln.split("=", 1)[1]))
        elif ln.startswith("agent_flips=") and ln.split("=", 1)[1].isdigit():
            facts["agent_flips"] = min(999_999, int(ln.split("=", 1)[1]))
        elif ln.startswith("agent_cloud_last="):
            v = ln.split("=", 1)[1]
            facts["agent_cloud_last"] = v if v in AGENT_LAST else "other"
        elif ln.startswith("agent_last="):
            v = ln.split("=", 1)[1]
            facts["agent_last"] = v if v in AGENT_LAST else "other"
        elif ln.startswith("agent_bind="):
            v = ln.split("=", 1)[1]
            facts["agent_bind"] = v if AGENT_BIND.match(v) else "other"
        elif ln == "journal=absent":
            facts["journal"] = "absent"
    for name, got in (("dns", dns), ("https", https)):
        for target, v in zip(("api", "edge"), got):
            facts[f"{name}_{target}"] = v
    return facts


# "cloud provider call failed" (cmux-platform src/server/cloud/CloudCore.ts) carries the DriverError's message, which
# the platform builds from its own literals (vmapi/CloudProvider.ts unavailable("...")) or "HTTP <status>" plus
# cmux-vm's error. Only the class leaves the line: an exact platform phrase (whole, or before ": " or " ("), the
# leading HTTP status, or "other"; never the text after it. A create that failed final at attempt 1 (live-fork copy,
# production 2026-11-27 00:09Z) otherwise read only `"error": true`, which said nothing of which check refused it.
PROVIDER_ERROR_PHRASES = frozenset({
    "VM discovery page limit", "ambiguous VM name", "ambiguous snapshot name",
    "an egress allowlist needs publicEgress false", "create VM: HTTP 409 and no VM under the name",
    "create VM: wrong VM answer", "find VM: invalid answer", "find VM: wrong VM answer", "invalid VM cursor",
    "invalid VM id", "invalid VM list", "invalid VM name", "invalid VM resources", "invalid restore snapshot",
    "invalid snapshot cursor", "invalid snapshot list", "invalid snapshot name", "list VMs: invalid answer",
    "network routing is not configured", "no readable answer", "read VM: unreadable resources",
    "read VM: wrong VM answer", "read snapshot: wrong answer", "restore snapshot is missing",
    "snapshot discovery page limit", "snapshot source is missing", "snapshot: no boot disk on the VM",
    "the VM this machine's first create made is not there yet",
    "the VM this machine's first create made was deleted; its key cannot make another",
    "the creation receipt names another VM", "this machine's first create cannot be resolved",
    "this machine's first create is not confirmed yet",
    "this machine's first create made another VM than it asks for", "this machine's first create was cancelled",
    "unconfirmed VM ownership", "unconfirmed VM selector", "unconfirmed create", "unconfirmed growth",
    "unconfirmed restore", "unconfirmed snapshot selector", "unconfirmed snapshot source",
    "unreadable HTTPS proxies", "unreadable public egress", "unsupported HTTPS proxy", "wrong Cloud team",
    "wrong VM answer", "HTTP 404 (the team's mesh is not found)",
    # vmapi/Network.ts: the team mesh a create prepares alongside the VM (CloudCore preparePinnedNetwork).
    "invalid report selector", "invalid stored mesh creation", "invalid stored mesh creation body",
    "invalid stored target", "mesh creation HTTP 404", "mesh creation belongs to another owner route",
    "no readable mesh ACL answer", "no readable mesh creation answer", "no readable member answer",
    "no readable attachment answer", "stored target belongs to another owner route",
    "the Cloud mesh cannot be retargeted", "the Cloud mesh changed", "the creation or owner route is no longer active",
    "the member owner route changed", "the owner route changed", "unconfirmed VM attachment owner",
    "unconfirmed attachment identity", "unconfirmed member identity", "unconfirmed member owner",
    "unconfirmed mesh ACL", "unconfirmed mesh ACL apply", "unconfirmed mesh ACL target", "unconfirmed mesh creation",
    "unconfirmed proxy replacement", "unconfirmed member answer", "unconfirmed attachment",
    "unreadable answer", "exec answer has no exit status",
    # Driver.ts, DriverWiring.ts, OwnerRpc.ts, CoderouterEdge.ts: unprefixed platform phrases.
    "the VM's internet access could not be read", "write bind file: the VM is not there yet",
    "the VM's internet access did not change as asked", "the machine network is unavailable",
    "the personal VM tenant is still being confirmed", "TeamDO's tenant read did not answer; retry",
    "the team's gateway mode could not be read", "recorded transport is unavailable",
    "an orphan-report transport is unavailable", "no transport for the census",
})
PROVIDER_HTTP = re.compile(r"^HTTP ([1-5][0-9]{2})(?![0-9])")
# The fixed refusal cmux-platform vmapi/CloudProvider.ts transientCause appends to a transient "HTTP <status>": the VM
# API's error tag and its budget or dependency name, both matched there by the same shapes as here (QUOTA_BUDGET,
# UNAVAILABLE_DEPENDENCY). Staging 2026-11-29: creates failed "VM API: HTTP 429" and "HTTP 503" and the class could
# not say whether the 429 was the team's write rate or the provider's capacity, nor which dependency the 503 named.
PROVIDER_REFUSAL = re.compile(
    r"^: (?:QuotaExceeded(?: \(([a-zA-Z][a-zA-Z0-9.]{0,40})\))?"
    r"|ServiceUnavailable(?: \(([a-zA-Z][a-zA-Z0-9._-]{0,63}(?: \((?:HTTP [0-9]{3}|no response)\))?)\))?"
    r"|ForkIncomplete)$")
# The same for a 409 (vmapi/CloudProvider.ts vmApiError): "VM API: HTTP 409: Conflict (<name>)", the name one of the
# platform's own fixed ones (its KNOWN_REFUSALS). Production 2026-12-25 12:33Z: one machine's create was refused four
# times and the class read only "VM API: HTTP 409", so nobody could tell a create that still ran from a full provider.
# A name not listed here is dropped, as is everything after the name.
PROVIDER_CONFLICTS = frozenset({
    "a create under this key is still running", "this create's key was used elsewhere", "this create was cancelled",
    "no capacity for a new VM right now", "the team's private network is full", "the image's revision changed",
    "this create's key refuses it for good",
})
PROVIDER_CONFLICT = re.compile(r"^: Conflict(?: \(([^()]{1,80})\))?")
# Every provider module prefixes its messages with its name (vmapi/CloudProvider.ts unavailable: "VM API: ...",
# vmapi/Network.ts "VM API network: ...", gce "GCE: ...", ownhost "own-host: "); the class keeps the prefix.
PROVIDER_SOURCES = ("VM API network: ", "VM API: ", "GCE: ", "own-host: ")
# A step's HTTP status: "file write HTTP 500", "mesh ACL apply HTTP 400 ...", gce "<step>: HTTP 503 ...".
PROVIDER_STEP_HTTP = re.compile(r"^(file write|mesh ACL apply|mesh ACL read|mesh creation):? HTTP ([1-5][0-9]{2})(?![0-9])")
# CloudCore wraps a thrown non-DriverError as String(e): only its JS error name is kept.
PROVIDER_JS_ERROR = re.compile(r"^(Error|TypeError|RangeError|SyntaxError|ReferenceError|AbortError|TimeoutError)(?=:|$)")


# cmux-platform src/server/cloud/ownhost/CloudProvider.ts: every call names its step ("find VM", "create VM",
# `${verb} VM`), then a fixed tail. Dev 2026-11-27 12:26Z: twelve creates in a row read only "own-host: other" while
# the host's origin no longer resolved, so the class never said whether the daemon answered at all.
OWN_HOST_STEPS = frozenset({"create VM", "delete VM", "exec", "find VM", "list VMs", "power VM", "read VM",
                            "resume VM", "pause VM", "write file"})
OWN_HOST_TAILS = frozenset({
    "no readable answer", "no VM in the answer", "no VM state in the answer", "no receipt in the answer",
    "the receipt names another request", "the receipt names another VM", "the host answered refused",
    "the host answered failed", "wrong VM answer", "no such VM", "invalid answer", "unreadable resources",
    "HTTP 409 and no VM under the name", "the VM is failed", "the VM is deleted", "invalid path or mode",
    "unconfirmed write", "invalid timeout",
})
OWN_HOST_WHOLE = frozenset({
    "invalid VM id", "invalid VM name", "invalid report selector", "no snapshots", "no resize", "no TLS edge rules",
    "no machine without internet", "only the configured template boots", "no disk-depth pause",
})
# A step's daemon status and its safe error code (codeOf: the daemon's own token, never its message).
OWN_HOST_HTTP = re.compile(r"^HTTP ([1-5][0-9]{2})(?: \(([a-z][a-z0-9_.]{0,63})\))?$")


def _own_host_class(rest):
    if rest in OWN_HOST_WHOLE:
        return rest
    step, sep, tail = rest.partition(": ")
    if not sep or step not in OWN_HOST_STEPS:
        return "other"
    if tail in OWN_HOST_TAILS:
        return f"{step}: {tail}"
    m = OWN_HOST_HTTP.match(tail)
    if m:
        return f"{step}: HTTP {m.group(1)}" + (f" ({m.group(2)})" if m.group(2) else "")
    return f"{step}: other"


def provider_error_class(message):
    """A fixed class for a provider call's error message: its source prefix (PROVIDER_SOURCES) and then a
    PROVIDER_ERROR_PHRASES phrase, "HTTP <status>", "<step> HTTP <status>", "boot image is not listed yet", a JS
    error name, or other. An own-host message keeps its step and fixed tail (OWN_HOST_*). No text past a known
    phrase is ever kept."""
    if not isinstance(message, str):
        return "other"
    source = next((p for p in PROVIDER_SOURCES if message.startswith(p)), "")
    rest = message[len(source):]
    if source == "own-host: ":
        return source + _own_host_class(rest)
    return source + _provider_phrase_class(rest) if source else _provider_phrase_class(rest)


def _provider_phrase_class(message):
    if message in PROVIDER_ERROR_PHRASES:
        return message
    heads = [p for p in PROVIDER_ERROR_PHRASES if message.startswith(p + ": ") or message.startswith(p + " (")]
    if heads:
        return max(heads, key=len)
    if message.startswith("boot image ") and message.endswith(" is not listed yet"):
        return "boot image is not listed yet"
    m = PROVIDER_HTTP.match(message)
    if m:
        refusal = PROVIDER_REFUSAL.match(message[m.end():])
        conflict = PROVIDER_CONFLICT.match(message[m.end():]) if m.group(1) == "409" else None
        if conflict:
            name = conflict.group(1)
            return "HTTP 409: Conflict" + (f" ({name})" if name in PROVIDER_CONFLICTS else "")
        return f"HTTP {m.group(1)}" + (message[m.end():] if refusal else "")
    m = PROVIDER_STEP_HTTP.match(message)
    if m:
        return f"{m.group(1)} HTTP {m.group(2)}"
    m = PROVIDER_JS_ERROR.match(message)
    return m.group(1) if m else "other"


def bind_probe(p):
    """bind_probe's typed projection: outcome, ms, exit, truncated, the provider error code and probe_facts."""
    if not isinstance(p, dict):
        return None
    out = {"outcome": p.get("outcome") if p.get("outcome") in BIND_PROBE_OUTCOMES else "other"}
    for k in ("ms", "exit"):
        v = base.typed(INT, p.get(k))
        if v is not None:
            out[k] = v
    if isinstance(p.get("truncated"), bool):
        out["truncated"] = p["truncated"]
    if "error" in p:
        out["error"] = base.typed(TOKEN, p["error"]) or True
    if isinstance(p.get("out"), str):
        out.update(probe_facts(p["out"]))
    return out


# cloud.idle.kept's reasons (IdleKept.ts idleKept, first match); anything else prints as "other".
IDLE_KEPT_WHY = frozenset({"not_allowed", "changing", "no_report", "no_activity", "held", "sessions", "workload",
                           "no_turns", "recent", "owner_clock"})
# With `owner_clock` (a Cloud chat's machine, paused only by its chat's own clock), what that clock last said keeps it
# (AwakeWhy.ts AWAKE_REASONS): `turn` is a chat at work, an empty list is no word lately.
IDLE_KEPT_CLOCK = frozenset("turn owner_window recent_activity standby state state_check changed woke rate_limited "
                            "refused pause_failed sessions workload keep_warm person update rewoken not_allowed "
                            "changing warm exec recent".split())
# cmux#54889: every image since cmux#50074 (2026-11-22) installs cmux-chief-update.timer disabled, and the guest's
# workload reader counted it as the person's work, so a machine whose only workload was that timer never paused idle.
CHIEF_UPDATE_TIMERS = frozenset({"systemd:cmux-chief-update.timer", "cmux-chief-update.timer"})
# A daemon version: digits first, then version characters. Anything hex-like prints hashed, as a token does.
DAEMON_VERSION = re.compile(r"^[0-9][0-9A-Za-z.+_-]{0,47}$")
# How long the machine had run since its last power when the line was written: a coarse band, never the number.
RUNNING_BANDS = ((3600, "lt1h"), (6 * 3600, "1h-6h"), (24 * 3600, "6h-24h"))
# cloud.idle.kept `workload` process names (the guest's 15-character `comm`, cmux-host workload.rs) that are a
# published program's own name, never a tenant's word: the image's tools and daemons, the package manager, the
# shells and runtimes, the agent CLIs and the probe's `(network)` for a transfer above its rate. A machine that never
# paused idle (2026-11-27, `workload` then `recent` every 3-5 min with no client) printed no name, so which of these
# woke it could not be read. Any other name prints only as a count.
KNOWN_WORKLOAD_NAMES = frozenset({
    "(network)", "cmux", "cmux-host", "cmux-dns-check", "cmux-machine-he", "acpmux", "claude", "codex", "opencode",
    "gemini", "pi", "sh", "bash", "dash", "zsh", "sleep", "env", "timeout", "sudo", "su", "systemctl", "resolvectl",
    "journalctl", "curl", "wget", "tar", "gzip", "xz", "zstd", "unzip", "sha256sum", "git", "ssh", "python3",
    "python", "node", "npm", "npx", "bun", "deno", "uv", "pip", "apt", "apt-get", "apt-check", "dpkg", "http",
    "https", "store", "gpgv", "snapd", "snap", "packagekitd", "udisksd", "ModemManager", "networkd-dispat",
    "systemd-hostnam", "systemd-machine", "systemd-timedat", "systemd-tmpfile", "cloud-init", "qemu-ga",
    "fwupd", "fwupdmgr", "update-notifier", "ubuntu-advantag", "landscape-sysi", "motd-news", "man-db",
})
# On a machine nobody has taken yet (IdleKept.ts keptOwner) a busy program the list above lacks is named too, if it reads
# as a program's name; everywhere else it is still only counted.
IDLE_KEPT_NOBODYS = ("unclaimed_spare", "standby")
PROGRAM_NAME = re.compile(r"^[A-Za-z(][A-Za-z0-9_.:()+-]{0,14}$")
# cloud.idle.kept `recent`'s `active_at` (IdleKept.ts: the newest idle-clock time) and its age, in coarse bands.
IDLE_ACTIVE_AT = frozenset({"input", "agent", "busy", "power", "update"})
ACTIVE_BANDS = ((60, "lt1m"), (300, "1m-5m"), (900, "5m-15m"), (3600, "15m-1h"))


# cloud.machine.edge_dns's `guest` (cmux-platform#2293 NeverBoundProbe.ts edgeDnsGuestFacts): the guest's own DNS facts
# when coderouter.cmux.internal stays unresolved after every kick, each one raw text with its lines joined by `|`:
# hosts (the /etc/hosts lines naming the edge), confd (the resolved.conf.d drop-ins, `path:` before each), status
# (`resolvectl status`) and journal (systemd-resolved's tail). The journal and status can name hosts a tenant's
# machine looked up, so no text leaves: only counts, flags, the drop-ins' own file names and the kind of address the
# hosts line points at.
EDGE_DNS_JOURNAL = (
    ("timed_out", re.compile(r"timed out|timeout", re.I)),
    ("degraded", re.compile(r"degraded feature set", re.I)),
    ("servfail", re.compile(r"SERVFAIL")),
    ("refused", re.compile(r"REFUSED|connection refused", re.I)),
    ("no_servers", re.compile(r"no (appropriate )?(name|dns) servers?", re.I)),
    ("started", re.compile(r"Started .*Name Resolution|Starting .*Name Resolution", re.I)),
    ("stopped", re.compile(r"Stopped .*Name Resolution|Stopping .*Name Resolution", re.I)),
)
EDGE_DNS_CONFD_FILE = re.compile(r"(?:^|\|)(/(?:etc|run)/systemd/resolved\.conf\.d/([0-9A-Za-z._-]{1,64}\.conf)):")
EDGE_DNS_IPV4 = re.compile(r"\b(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\b")


def edge_dns_addr_kind(text):
    """The kind of the first IPv4 address in `text`: loopback, private, link_local, cgnat, public, or none."""
    m = EDGE_DNS_IPV4.search(text)
    if not m:
        return "none"
    a, b = int(m.group(1)), int(m.group(2))
    if a == 127:
        return "loopback"
    if a == 10 or (a == 172 and 16 <= b <= 31) or (a == 192 and b == 168):
        return "private"
    if a == 169 and b == 254:
        return "link_local"
    if a == 100 and 64 <= b <= 127:
        return "cgnat"
    return "public"


# guest.resolv (cmux-platform#2777 NeverBoundProbe.ts edge_dns_resolv): `link:TARGET` or `file`, then /etc/resolv.conf's
# nameserver, search and options lines, joined by `|`. Only which known resolv.conf owner the link points at, the
# nameservers' count and address kinds, and flags leave; the search and options words stay on the machine.
EDGE_DNS_RESOLV_LINKS = (
    ("stub", "/run/systemd/resolve/stub-resolv.conf"),
    ("uplink", "/run/systemd/resolve/resolv.conf"),
    ("resolvconf", "/run/resolvconf/resolv.conf"),
    ("networkmanager", "/run/NetworkManager/resolv.conf"),
)


def edge_dns_resolv(text):
    """guest.resolv's typed projection: the link kind, nameserver count and kinds, and search/options flags."""
    lines = [x.strip() for x in text.split("|") if x.strip()]
    head = lines[0] if lines else ""
    if head == "file":
        link = "file"
    elif head.startswith("link:"):
        target = head[5:].strip()
        link = next((k for k, t in EDGE_DNS_RESOLV_LINKS if target.endswith(t.lstrip("/")) or target == t), "other")
    else:
        link = "none"
    servers = [x.split()[1] for x in lines if x.startswith("nameserver") and len(x.split()) > 1]
    search = " ".join(x for x in lines if x.startswith("search"))
    return {
        "link": link,
        "nameservers": len(servers),
        "nameserver_kinds": sorted({edge_dns_addr_kind(x) for x in servers})[:6],
        "search_internal": "cmux.internal" in search,
        "options_lines": sum(1 for x in lines if x.startswith("options")),
    }


def edge_dns_guest(g):
    """cloud.machine.edge_dns `guest`'s typed projection: counts and flags, never the guest's text."""
    out = {}
    hosts = g.get("hosts")
    if isinstance(hosts, str):
        lines = [x for x in hosts.split("|") if x.strip()]
        out["hosts_lines"] = len(lines)
        out["hosts_addr"] = edge_dns_addr_kind(lines[0]) if lines else "none"
    confd = g.get("confd")
    if isinstance(confd, str):
        out["confd_files"] = sorted({m.group(2) for m in EDGE_DNS_CONFD_FILE.finditer(confd)})[:8]
        out["confd_internal"] = "cmux.internal" in confd
        out["confd_dns_lines"] = sum(1 for x in confd.split("|") if x.strip().startswith("DNS="))
    status = g.get("status")
    if isinstance(status, str):
        lines = status.split("|")
        out["status_links"] = sum(1 for x in lines if re.match(r"\s*Link \d+ \(", x))
        out["status_internal_scope"] = "~cmux.internal" in status
        out["status_current_server"] = any("Current DNS Server:" in x for x in lines)
        out["status_servers"] = len(EDGE_DNS_IPV4.findall(" ".join(x for x in lines if "DNS Servers:" in x)))
    resolv = g.get("resolv")
    if isinstance(resolv, str):
        out["resolv"] = edge_dns_resolv(resolv)
    journal = g.get("journal")
    if isinstance(journal, str):
        lines = [x for x in journal.split("|") if x.strip()]
        counts = {"lines": len(lines)}
        for name, rx in EDGE_DNS_JOURNAL:
            n = sum(1 for x in lines if rx.search(x))
            if n:
                counts[name] = n
        out["journal"] = counts
    return out


# cloud.idle.kept's `rule` (whose idle window the machine has), `made` (what made it) and the owner window's bands.
IDLE_KEPT_RULE = frozenset("never never_no_backstop owner_window deployment".split())
IDLE_KEPT_MADE = frozenset(
    "platform fleet standby unclaimed_spare claimed_spare workflow lane agent person app fork cloud_v2 unsaid".split())
WINDOW_BANDS = ((900, "lt15m"), (3_601, "le1h"), (86_401, "le24h"))


def idle_kept(j):
    """cloud.idle.kept's typed projection: why, a timer_only flag for `workload`, the daemon version and a running
    band. The line's team and machine are ids and its process, port and timer names are the guest's own words: only
    whether the names were exactly cmux-chief-update.timer leaves the line, with `workload`'s busy and listening
    counts and the process names that are a published program's (KNOWN_WORKLOAD_NAMES; any other is only counted,
    except on a machine nobody has taken yet: IDLE_KEPT_NOBODYS),
    and `recent`'s active_at and its age band."""
    why = j.get("why")
    out = {"msg": "cloud.idle.kept", "why": why if why in IDLE_KEPT_WHY else "other"}
    for k in ("team", "machine"):
        v = base.typed(ID, j.get(k))
        if v is not None:
            out[k] = v
    w = j.get("workload")
    if why == "workload" and isinstance(w, dict):
        names = w.get("timer_names")
        quiet = all(not w.get(k) for k in ("busy", "listening", "process_names", "ports"))
        out["timer_only"] = bool(quiet and isinstance(names, list) and names
                                 and all(isinstance(n, str) and n in CHIEF_UPDATE_TIMERS for n in names))
        for k in ("busy", "listening"):
            v = w.get(k)
            if isinstance(v, int) and not isinstance(v, bool) and v >= 0:
                out[k] = min(v, 100)
        procs = w.get("process_names")
        if isinstance(procs, list):
            known = sorted({n for n in procs if isinstance(n, str) and n in KNOWN_WORKLOAD_NAMES})[:8]
            out["names"] = known
            out["names_other"] = sum(1 for n in procs if not (isinstance(n, str) and n in KNOWN_WORKLOAD_NAMES))
            if j.get("made") in IDLE_KEPT_NOBODYS:
                out["names_nobodys"] = sorted({n for n in procs if isinstance(n, str) and n not in KNOWN_WORKLOAD_NAMES
                                               and PROGRAM_NAME.match(n) and not base.ID_LIKE.search(n)})[:8]
    if why == "owner_clock" and isinstance(j.get("clock"), list):
        out["clock"] = [c if isinstance(c, str) and c in IDLE_KEPT_CLOCK else "other" for c in j["clock"][:4]]
    if why == "recent":
        at = j.get("active_at")
        if isinstance(at, str) and at in IDLE_ACTIVE_AT:
            out["active_at"] = at
        a = j.get("active_s")
        if isinstance(a, int) and not isinstance(a, bool) and a >= 0:
            out["active"] = next((band for limit, band in ACTIVE_BANDS if a < limit), "ge1h")
    for k, words in (("rule", IDLE_KEPT_RULE), ("made", IDLE_KEPT_MADE)):
        if k in j:
            out[k] = j[k] if isinstance(j[k], str) and j[k] in words else "other"
    w = j.get("window_s")
    if isinstance(w, int) and not isinstance(w, bool) and w > 0:
        out["window"] = next((band for limit, band in WINDOW_BANDS if w < limit), "gt24h")
    d = j.get("daemon")
    if isinstance(d, str) and DAEMON_VERSION.match(d):
        out["daemon"] = base.tag(d) if base.ID_LIKE.search(d) else d
    elif d is None and "daemon" in j:
        out["daemon"] = "null"
    s = j.get("running_s")
    if isinstance(s, int) and not isinstance(s, bool) and s >= 0:
        out["running"] = next((band for limit, band in RUNNING_BANDS if s < limit), "ge24h")
    return out


# cloud.work_machine.*'s typed fields (CloudDO.ts): `work` is the work VM's id; the rest are sizes and timings.
WORK_MACHINE_FIELDS = {"team": ID, "machine": ID, "work": ID, "cpu": INT, "memory_mb": INT, "ms": INT,
                       "create_ms": INT, "history": INT}
# A skip's reasons; a failure's `why` is the create answer's code, kept as a token. Anything else prints as "other".
WORK_MACHINE_SKIPPED = frozenset({"no_plan", "agent_is_enough", "max_active", "max_machines", "rate", "budget"})
# PausePolicy.ts PAUSE_POLICY_NAMES, plus "deployment" when the policy write was refused.
WORK_MACHINE_POLICIES = frozenset({"current", "aggressive", "turn_end", "deployment"})


# cmux-platform Authority.ts authorityCall: the TeamDO/DomainDO call a mesh.authority.unavailable names. "member_role"
# reads as an id (the `member_` prefix) to base.typed, so the op prints only as one of these fixed words.
MESH_AUTHORITY_OPS = frozenset({"member_role", "sign_in_rules", "sso_session", "domain_owner"})
# memory.error op: the request method when the credential or membership check failed (upper case, so TOKEN
# drops it), else the store route that failed.
MEMORY_ERROR_OPS = frozenset({"GET", "PUT", "POST", "DELETE", "HEAD", "tree", "watch", "batch", "history", "file"})


def work_machine(j):
    """cloud.work_machine.*'s typed projection: ids hashed, sizes and timings as ints, a fixed why and pause policy."""
    msg = j["msg"]
    out = {"msg": msg}
    for k, kind in WORK_MACHINE_FIELDS.items():
        v = base.typed(kind, j.get(k)) if k in j else None
        if v is not None:
            out[k] = v
    why = j.get("why")
    if isinstance(why, str):
        if msg == "cloud.work_machine.skipped":
            out["why"] = why if why in WORK_MACHINE_SKIPPED else "other"
        else:
            out["why"] = base.typed(TOKEN, why) or "other"
    p = j.get("pause_policy")
    if isinstance(p, str):
        out["pause_policy"] = p if p in WORK_MACHINE_POLICIES else "other"
    return out


# cmux-vm's timed JSON lines (workers/cmux-vm src/lib/timing.ts logTimedEvent: `{"event": ..., ...phases}`), one per
# create that reached the provider (handlers/vms.ts vmCreateLine). A kept line keeps its event, its booleans, its
# phases' ms and providerTimingsMs's {fixed word: ms}; the VM's id and the mesh's id are dropped. Without it a
# snapshot boot that stalled at the provider read as no line at all (cmux-platform live-fork create_overdue,
# cmuxterm-hq run 45883744191: 3076 cmux-vm events scanned, the copy's create invisible).
#
# The provider create queue (workers/cmux-vm src/limits/create-admission.ts, cmux#61073) adds its wait and the queue it
# met (admitWaitMs, admitQueueMs, admitInFlight, admitQueued), and on a refusal its fixed reason and estimated wait;
# vm_create_admission_unavailable is the line of a create sent without the queue because the queue could not be
# reached. Without them a staging burst after the deploy could not say whether the queue held creates back at all.
#
# vm_start (handlers/vms.ts timedStart) is a start's or resume's line: startMs, the provider's start call, and totalMs,
# the handler's whole time with its caller gate, ownership read and audit. totalMs - startMs is cmux-vm's own share of a
# start; the platform's power call_ms minus totalMs is the hop. wake-echo run 46000366770: call_ms minus provider_ms
# was 1-2 s a start, and without this line no read could say which side held it.
#
# vm_create_over_limit (workers/cmux-vm src/handlers/over-service-creations.ts) is a service create refused at its
# team's VM limit: the limit, the live VMs, the slots unfinished creates hold and how many of those are over.
VM_EVENTS = frozenset({"vm_create", "vm_create_admission_unavailable", "vm_create_over_limit", "vm_start"})
VM_EVENT_MS = ("preMs", "recoverMs", "verifyImageMs", "createMs", "recoverAfterMs", "resizeMs", "recordMs", "memberMs",
               "providerTotalMs", "totalMs", "admitWaitMs", "admitQueueMs", "admitRetryAfterMs", "admitInFlight",
               "admitQueued", "readMs", "startMs", "ownMs", "gateMs", "rateMs", "ownReadMs", "dbConnectMs",
               "admitMs", "reattachMs", "vmLimit", "vmLive", "heldCreates", "overCreates", "oldestHeldMin")
# vm_start's fixed words: its route, and the VM's state before and after (workers/cmux-vm src/api.ts VmState).
VM_START_ROUTES = ("start", "resume")
VM_STATES = ("starting", "running", "pausing", "paused", "stopped", "unknown")
VM_EVENT_BOOLS = ("ok", "recovered", "oversized", "meshAtCreate", "meshJoined", "createCut")
VM_ADMISSION_REASONS = ("queue_full", "wait_expired")
# vm_create's cause of a provider send (cmux#65221 live-http.ts CallTrail): what the provider answered the create POST
# (sendStatus, an HTTP status or "none"; sendError, "timeout" or "network" when nothing answered; sendMs), and for a 202
# its background polls. failStatus/failKind/createCut are set only when the send failed. Without them a 45 s createMs
# could not say whether the provider held the POST, accepted it and never finished, or refused it (cmuxterm-hq#37692).
VM_SEND_INTS = ("sendMs", "polls", "pollFails", "lastPollStatus")
VM_SEND_ERRORS = ("timeout", "network")
VM_FAIL_KINDS = ("capacity_overloaded",)
# vm_create's failedStep (handlers/vms.ts createFailureOf): an UpstreamError operation ("vm-provider.createVm",
# "createSendUncertain", "persistCreateIntent: <reason>") or an error _tag. Only the name before any ":" is kept, and
# only when it is a short identifier: the fast create 503s carried their step, but the reader dropped it.
VM_FAILED_STEP = re.compile(r"^[A-Za-z][A-Za-z0-9_.-]{0,63}$")


def vm_failed_step(v):
    """failedStep's operation name (text before any ":"), or None when it is not a short identifier."""
    if not isinstance(v, str):
        return None
    name = v.split(":", 1)[0].strip()
    return name if VM_FAILED_STEP.match(name) else None


def http_status_or_none(v):
    """An HTTP status (100-599), or the word "none"; anything else is dropped."""
    if v == "none":
        return v
    n = base.typed(INT, v)
    return n if n is not None and 100 <= n <= 599 else None


def vm_send(send):
    """vm_create's send block with only its fixed keys and bounded values; None when nothing is left."""
    if not isinstance(send, dict):
        return None
    out = {}
    status = http_status_or_none(send.get("sendStatus"))
    if status is not None:
        out["sendStatus"] = status
    if send.get("sendError") in VM_SEND_ERRORS:
        out["sendError"] = send["sendError"]
    for k in VM_SEND_INTS:
        v = base.typed(INT, send.get(k))
        if v is not None:
            out[k] = v
    return out or None


def vm_event(j):
    """The kept fields of a VM_EVENTS line: only fixed names, booleans and ints."""
    out = {"event": j["event"]}
    for k in VM_EVENT_BOOLS:
        if isinstance(j.get(k), bool):
            out[k] = j[k]
    for k in VM_EVENT_MS:
        v = base.typed(INT, j.get(k))
        if v is not None:
            out[k] = v
    variant = j.get("imageVariant")
    if variant in ("large", "base", "unlisted"):
        out["imageVariant"] = variant
    if j.get("admission") in VM_ADMISSION_REASONS:
        out["admission"] = j["admission"]
    if j.get("route") in VM_START_ROUTES:
        out["route"] = j["route"]
    for k in ("stateBefore", "stateAfter"):
        if j.get(k) in VM_STATES:
            out[k] = j[k]
    timings = token_counts(j.get("providerTimingsMs"))
    if timings is not None:
        out["providerTimingsMs"] = timings
    send = vm_send(j.get("send"))
    if send is not None:
        out["send"] = send
    fail_status = http_status_or_none(j.get("failStatus"))
    if fail_status is not None:
        out["failStatus"] = fail_status
    if j.get("failKind") in VM_FAIL_KINDS:
        out["failKind"] = j["failKind"]
    step = vm_failed_step(j.get("failedStep"))
    if step is not None:
        out["failedStep"] = step
    if "failedStep" in j:
        failed_status = http_status_or_none("none" if j.get("failedStatus") is None else j.get("failedStatus"))
        if failed_status is not None:
            out["failedStatus"] = failed_status
    return out


def vm_event_line(e):
    """The event's cmux-vm timed JSON line (`{"event": ...}`, no `msg`), if it has one: base.console_line reads only
    lines with a `msg`, so these were neither kept nor counted as dropped."""
    for cand in (base.dig(e, "$metadata", "message"), base.dig(e, "message"), base.dig(e, "source")):
        j = cand
        if isinstance(cand, str):
            try:
                j = json.loads(cand)
            except ValueError:
                continue
        if isinstance(j, dict) and "msg" not in j and isinstance(j.get("event"), str):
            return j
    return None


# The forum Worker's failure rows (cmux-platform src/server/forum/Forum.ts, #2946 and #2965): `{"forum": "unavailable",
# "leg": "auth" | "store" | "store 5NN", "cause": ...}` when a post answers 503 forum.unavailable, and
# `{"forum": "auth_retry", "cause": ...}` when its auth leg threw once and was retried. They carry neither `msg` nor
# `event`, so they were neither kept nor counted. The cause is an Error message or a JSON-encoded value: only its
# leading plain words are kept (FORUM_CAUSE_WORD, stopping at the first word that is not one, at an id or a run of
# hex/digits), with a hash tag of the whole cause so the same cause groups across rows.
FORUM_ROWS = frozenset({"unavailable", "auth_retry"})
FORUM_LEG = re.compile(r"^(?:auth|store|store [1-5]\d\d)$")
FORUM_CAUSE_WORD = re.compile(r"^[A-Za-z][A-Za-z0-9'.,:;()_/-]{0,31}$|^\d{1,5}[.,:;)]?$")
FORUM_CAUSE_WORDS_MAX = 16
FORUM_CAUSE_CHARS_MAX = 160


def forum_line(e):
    """The event's forum failure row (`{"forum": "unavailable" | "auth_retry", ...}`, no `msg` or `event`), if any."""
    for cand in (base.dig(e, "$metadata", "message"), base.dig(e, "message"), base.dig(e, "source")):
        j = cand
        if isinstance(cand, str):
            try:
                j = json.loads(cand)
            except ValueError:
                continue
        if isinstance(j, dict) and "msg" not in j and "event" not in j and j.get("forum") in FORUM_ROWS:
            return j
    return None


def forum_cause(cause):
    """The cause's leading plain words (never an id, a hex or digit run, a URL or a quoted value), or None."""
    if not isinstance(cause, str):
        return None
    words = []
    for word in cause.split()[:FORUM_CAUSE_WORDS_MAX]:
        if not FORUM_CAUSE_WORD.match(word) or base.ID_LIKE.search(word):
            break
        if len(" ".join(words + [word])) > FORUM_CAUSE_CHARS_MAX:
            break
        words.append(word)
    return " ".join(words) or None


def forum_row(j):
    out = {"forum": j["forum"]}
    leg = j.get("leg")
    if leg is not None:
        out["leg"] = leg if isinstance(leg, str) and FORUM_LEG.match(leg) else "other"
    cause = j.get("cause")
    if cause is None:
        out["cause"] = None
    else:
        text = forum_cause(cause)
        if text is not None:
            out["cause"] = text
        out["cause_tag"] = base.tag(cause)
    return out


# cloud.spare.promotion_failed (cmux-platform#2318 CloudDO.spareFailedPromotion): a spare taken out of its person's pool
# because its bind's edge name check stayed unresolved, with the image it booted. Only the image's build revision (its
# first run of 8 lowercase hex, a cmux commit such as 2d3eba54) is kept, so the cold-start tables count bad spares per
# image; the rest of the image's name is dropped.
IMAGE_REV = re.compile(r"(?<![0-9a-f])([0-9a-f]{8})(?:[0-9a-f]*)(?![0-9a-z])")


def image_rev(image):
    if not isinstance(image, str) or len(image) > 96:
        return None
    m = IMAGE_REV.search(image)
    return m.group(1) if m else None


# cloud.rows.scan_large's `at` is three V8 stack frames joined by " < " ("at CloudDO.approvalAhead (index.js:9:1)").
# Only each frame's function name is kept, when it is a plain identifier path of our code; file, line, column and any
# other text are dropped. The 2026-11-28 04:40-05:06Z staging read kept 0 rows because the msg was unlisted.
SCAN_FRAME = re.compile(r"^at (?:async )?([A-Za-z_$][A-Za-z0-9_$.]{0,63})(?: \[as [A-Za-z0-9_$]{1,32}\])? \(")


def scan_callers(at):
    if not isinstance(at, str):
        return None
    names = []
    for frame in at.split(" < ")[:3]:
        m = SCAN_FRAME.match(frame.strip())
        if m and not base.ID_LIKE.search(m.group(1)):
            names.append(m.group(1))
    return names or None


# The hourly sweep's snapshot reaper (cmux-platform src/server/cloud/Sweep.ts reapSnapshots, on in development since
# cmux-platform#2532) and its sweep's failure write `{"event": ...}` lines, no `msg`, so a read dropped them all as
# unlisted: run 46141895410 (development, 11-28 09:30-11:40Z) scanned 2428 events and kept 0 while the probe team still
# hit cloud.quota.exceeded. The census says what holds a team's snapshot budget: listed, outside our prefix (foreign),
# named by a record, or unnamed and old enough to reap. Only its counts, flags and mode are kept; a reaped or failed
# snapshot's line keeps only its event name and whether it had a machine, never its id, slug, time or error text.
SNAPSHOT_EVENTS = frozenset({"cloud.snapshot.census", "cloud.snapshot.reaped", "cloud.snapshot.would_reap",
                             "cloud.snapshot.reap_failed", "cloud.snapshot.reap_list_failed",
                             "cloud.orphan.sweep_failed", "cloud.orphan.sweep_unfinished", "cloud.orphan.suspect",
                             "cloud.orphan.would_reap"})
# The hourly orphan search (Sweep.ts OrphanSweep). A failed one said only its code, and one code covers a missing
# provider connection, an unanswered tenant read and every provider refusal, so nobody could tell which. Its line now
# keeps the error's fixed class and the team as a tag; a suspect or would-be delete keeps its reason (SuspectReason).
SUSPECT_REASONS = frozenset({"unknown", "deleted", "create_failed", "delete_failed", "create_cancelled",
                             "abandoned_create", "metadata_mismatch", "deleting", "paused_provider_running",
                             "paused_provider_unverified"})
SNAPSHOT_COUNTS = ("listed", "foreign", "named", "unnamed", "unnamed_due", "oldest_unnamed_h", "age_h")
REAP_MODES = ("off", "warn", "on")
SWEEP_CODE = re.compile(r"^[a-z][a-z_]{0,31}(?:\.[a-z][a-z_]{0,31}){0,4}$")


# cmux-vm's address census (workers/cmux-vm src/upstream/address-census.ts censusLogLines, cmux#66133): every 5 minutes
# `cmux_vm_address_census` counts the provider account's VMs by state, splits the address holders into ours and
# customers' (paused apart), and lists every private network's held addresses against its usable size;
# `cmux_vm_address_alert` is one network at or over 80%. Unlisted, a read kept 0 rows (cmux run 46220753998,
# production 11-29 03:01-03:41Z), so nobody could say how full any network was. Kept: counts, ratios, flags, the
# environment word, and a network's CIDR only when it is a private IPv4 block; a network's provider id and slug never.
CENSUS_EVENTS = frozenset({"cmux_vm_address_census", "cmux_vm_address_alert", "cmux_vm_address_census_failed"})
CENSUS_ACCOUNT = ("total", "running", "starting", "paused", "pausing", "stopped", "holding")
CENSUS_OWNERS = ("internal", "customer", "internalPaused", "customerPaused", "listed")
CENSUS_ALERT_INTS = ("held", "capacity", "internal", "customer", "internal_paused", "customer_paused")
CENSUS_ENVIRONMENTS = ("production", "staging", "development", "preview")
CENSUS_NETWORKS_MAX = 400
PRIVATE_CIDR = re.compile(r"^(?:10\.(?:25[0-5]|2[0-4]\d|1?\d?\d)|172\.(?:1[6-9]|2\d|3[01])|192\.168)"
                          r"(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){2}/(?:[89]|[12]\d|3[0-2])$")


def census_ratio(v):
    """A fill ratio 0..2 rounded to 3 places, else None."""
    if isinstance(v, bool) or not isinstance(v, (int, float)) or not 0 <= v <= 2:
        return None
    return round(float(v), 3)


def census_cidr(v):
    """A private IPv4 CIDR block, else None: 10/8, 172.16/12 or 192.168/16, prefix /8-/32."""
    if not isinstance(v, str):
        return None
    return v if PRIVATE_CIDR.match(v) else None


def census_ints(src, keys):
    out = {}
    if isinstance(src, dict):
        for k in keys:
            v = base.typed(INT, src.get(k))
            if v is not None:
                out[k] = v
    return out


def census_network(n):
    """One network's use: CIDR (private only), held, capacity, ratio; `default` named as such; never its id or slug."""
    if not isinstance(n, dict):
        return None
    out = census_ints(n, ("held", "capacity"))
    cidr = census_cidr(n.get("cidr"))
    if cidr is not None:
        out["cidr"] = cidr
    if n.get("id") == "default":
        out["default"] = True
    ratio = census_ratio(n.get("ratio"))
    if ratio is not None:
        out["ratio"] = ratio
    return out or None


def census_event(j):
    """The kept fields of a CENSUS_EVENTS line: counts, ratios, flags, fixed words and private CIDRs only."""
    out = {"event": j["event"]}
    if j.get("environment") in CENSUS_ENVIRONMENTS:
        out["environment"] = j["environment"]
    account = census_ints(j.get("account"), CENSUS_ACCOUNT)
    if account:
        out["account"] = account
    owners = census_ints(j.get("owners"), CENSUS_OWNERS)
    if isinstance(j.get("owners"), dict) and isinstance(j["owners"].get("complete"), bool):
        owners["complete"] = j["owners"]["complete"]
    if owners:
        out["owners"] = owners
    networks = j.get("networks")
    if isinstance(networks, list):
        kept = [x for x in (census_network(n) for n in networks[:CENSUS_NETWORKS_MAX]) if x is not None]
        out["networks"] = sorted(kept, key=lambda x: (-x.get("ratio", 0), x.get("cidr", "")))
    if isinstance(j.get("networksComplete"), bool):
        out["networksComplete"] = j["networksComplete"]
    alerts = base.typed(INT, j.get("alerts"))
    if alerts is not None:
        out["alerts"] = alerts
    out.update(census_ints(j, CENSUS_ALERT_INTS))
    cidr = census_cidr(j.get("cidr"))
    if cidr is not None:
        out["cidr"] = cidr
    if j.get("network") == "default":
        out["default"] = True
    for k in ("ratio", "threshold"):
        v = census_ratio(j.get(k))
        if v is not None:
            out[k] = v
    return out


def snapshot_event(j):
    """The kept fields of a SNAPSHOT_EVENTS line: its event, counts, flags and fixed words only."""
    out = {"event": j["event"]}
    for k in SNAPSHOT_COUNTS:
        v = base.typed(INT, j.get(k))
        if v is not None:
            out[k] = v
    if isinstance(j.get("complete"), bool):
        out["complete"] = j["complete"]
    if j.get("mode") in REAP_MODES:
        out["mode"] = j["mode"]
    if "machine" in j:
        out["has_machine"] = j["machine"] is not None
    code = j.get("code")
    if isinstance(code, str) and SWEEP_CODE.match(code):
        out["code"] = code
    if j["event"].startswith("cloud.orphan."):
        if isinstance(j.get("team"), str):
            out["team"] = base.tag(j["team"])
        if j["event"] == "cloud.orphan.sweep_failed":
            out["why"] = provider_error_class(j.get("error"))
        elif j.get("reason") in SUSPECT_REASONS:
            out["reason"] = j["reason"]
    return out


# A machine object's own cleanup lines (cmux-platform src/server/cloud/CloudCore.ts) write `{"event": ...}`, no `msg`,
# so a read dropped them all as unlisted: staging run 46197588168 (team_of:vm_f53516..., 2026-11-28 15:14Z, 16 min)
# named the owner team and scanned 1332 of its events, then kept 0 rows while its header counted 433 test_reaped and
# 435 test_reap_due among the dropped. Each line keeps its event, the machine and team as tags, its object's stream
# (`cloud:<team>`, the Durable Object the alarm ran in) as a tag, and fixed words and ints. A machine's name, its
# origin label and every time (created_at, expires_at, deleted_at, evict_at) are dropped.
MACHINE_EVENTS = frozenset({"cloud.machine.test_reaped", "cloud.machine.test_reap_due", "cloud.machine.purged",
                            "cloud.machine.evict_due", "cloud.machine.evicted"})
MACHINE_EVENT_FIELDS = {"team": ID, "machine": ID, "reason": TOKEN, "status": TOKEN, "refused": TOKEN, "hours": INT}
# Whose machine the line is about, no id (cmux-platform CloudCore.ownerKind): `ours` (a test machine, a spare, or one a
# company-grant account made: our fleet, lanes and tests) or `user` (a customer's). The interim coordinator,
# 2026-11-29: split each 7-day delete count into our machines and customers', with no ids; another word reads `other`.
OWNER_KINDS = frozenset({"ours", "user"})
# Who asked a carrier delete, when a client named itself (cmux-platform Cloud.ts DELETE_REQUESTERS, sent as
# /v1/machines/{id}?requested_by=): `cli_stuck_start` is the CLI deleting a machine whose start never came up. The
# reader dropped the field, so a 7-day count could not tell that path from a person's delete; another word reads `other`.
DELETE_REQUESTERS = frozenset({"cli_stuck_start"})


# machine.reap_stranded (cmux-platform Reaper.ts strandedHold): the guest's stranded count and its split into git work
# and session-history files, as ints and has_* flags, so a `count` reads how many held VMs had each with no id. In
# warn mode the reaper deletes right after the line, so each line is one VM. The paths (file names) are dropped.
# Leo, 2026-11-25: "what if data gets stranded?" (RFD 0218 rollout step 1: VMs with count>0, git vs histories).
REAP_STRANDED_FIELDS = {"team": ID, "machine": ID, "vm": ID, "mode": TOKEN, "why": TOKEN}
REAP_STRANDED_COUNTS = ("count", "git", "histories")


def reap_stranded(j):
    """machine.reap_stranded's typed projection: tagged ids, mode, why, the three counts and a flag for each > 0."""
    out = {"msg": "machine.reap_stranded"}
    for k, kind in REAP_STRANDED_FIELDS.items():
        v = base.typed(kind, j.get(k))
        if v is not None:
            out[k] = v
    for k in REAP_STRANDED_COUNTS:
        v = base.typed(INT, j.get(k))
        if v is not None:
            out[k] = v
            out[f"has_{k}"] = v > 0
    return out


def machine_event(j):
    """The kept fields of a MACHINE_EVENTS line: its event, tagged ids, fixed words and ints only."""
    out = {"event": j["event"]}
    for k, kind in MACHINE_EVENT_FIELDS.items():
        v = base.typed(kind, j.get(k))
        if v is not None:
            out[k] = v
    stream = j.get("stream")
    if isinstance(stream, str) and 0 < len(stream) <= 96:
        out["stream"] = base.tag(stream)
    if j.get("mode") in REAP_MODES:
        out["mode"] = j["mode"]
    if "owner_kind" in j:
        out["owner_kind"] = j["owner_kind"] if j["owner_kind"] in OWNER_KINDS else "other"
    if "expires_at" in j:
        out["has_expiry"] = j["expires_at"] is not None
    return out


# Cloud v2's own JSON lines (cmux-platform workers/cmux-cloud-v2): the model route probe of a chat start
# (modelAccess.ts: `cv2.model_access.refused` when its route never answered, `cv2.model_access.edge_kick` when it
# kicked the guest's resolver) and the durable idle sweep (idlePause.ts: `cv2.idle.*`). Nobody could read them: a
# move's first codex start was refused team-unreachable while the second passed (cloud-move-matrix run 48778368226),
# and a claimed machine stayed up 360 s with no pause, and only these lines say how long the route took or what held it.
CV2_EVENTS = frozenset({"cv2.model_access.refused", "cv2.model_access.edge_kick", "cv2.idle.held", "cv2.idle.paused",
                        "cv2.idle.error", "cv2.before_session", "cv2.wake.left", "cv2.chat.sent_again"})
# cv2.wake.left (wakeLeft.ts): a wake or a pause that a restart of the chat's controller cut off, its state and age.
# cv2.chat.sent_again (sentAgain.ts): what a person did in a chat went to the machine again, its kind and which send.
CV2_INTS = ("waited_ms", "retry_s", "idle_s", "failures", "ms", "limit_s", "age_s", "sends")
CV2_TOKENS = ("agent", "reason", "kick", "outcome", "code", "feature", "state", "op")
CV2_DIGITS = re.compile(r"^[0-9]{1,6}$")
CV2_WHY_MAX = 8


def cv2_host_kind(host):
    """Which kind of name the route's host is: none, the platform's internal edge name, or another; never the name."""
    if not isinstance(host, str) or host in ("", "none"):
        return "none"
    return "cmux_internal" if host.endswith(".cmux.internal") else "other"


def cv2_event(j):
    """A Cloud v2 line: its event, the machine hashed, typed counters and tokens, and the route host's facts as kinds."""
    out = {"event": j["event"]}
    machine = base.typed(ID, j.get("machine"))
    if machine is not None:
        out["machine"] = machine
    for k in CV2_INTS:
        v = base.typed(INT, j.get(k))
        if v is not None:
            out[k] = v
    for k in CV2_TOKENS:
        v = base.typed(TOKEN, j.get(k))
        if v is not None:
            out[k] = v
    # cv2.idle.paused of a machine a packet had woken, which the chat's own clock paused again (cmux-platform#4728).
    if j.get("woken") is True:
        out["woken"] = True
    why = j.get("why")
    if isinstance(why, str):
        words = [base.typed(TOKEN, w) for w in why.split(",")[:CV2_WHY_MAX]]
        if words and all(w is not None for w in words):
            out["why"] = words
    # The guest's view of the route's host (modelAccess.ts readEdge: host, addr, curl, hosts, up as strings): kinds and
    # numbers leave, the name and the address stay on the machine.
    if "host" in j:
        out["host_kind"] = cv2_host_kind(j.get("host"))
    if isinstance(j.get("addr"), str):
        out["addr_kind"] = edge_dns_addr_kind(j["addr"])
    for k, name in (("curl", "curl"), ("hosts", "hosts_lines"), ("up", "up_s")):
        v = j.get(k)
        if isinstance(v, str) and CV2_DIGITS.match(v):
            out[name] = int(v)
    return out


# RequestLog.ts routeOf: the platform's own route words, any other segment ":", and "…" past its last kept segment.
HTTP_ROUTE = re.compile(r"/|(?:/(?:[a-z0-9_.-]{1,48}|:|…)){1,13}")


def http_request(j):
    """http.request's typed projection: the method, status and route shape of a refused or failed request (400 and up),
    and only `ok` for any other, so an hour's rows stay few while the total still counts every request. `ms` differs on
    every line and would split the counts; a route off the platform's shape, or one with an id in it, reads "other"."""
    out = {"msg": "http.request"}
    status = j.get("status")
    if isinstance(status, bool) or not isinstance(status, int) or not 100 <= status <= 599:
        return {**out, "refused": "unknown"}
    if status < 400:
        return {**out, "refused": "no"}
    route, method = j.get("route"), j.get("method")
    ok = isinstance(route, str) and HTTP_ROUTE.fullmatch(route) and not any(base.ID_LIKE.search(seg) for seg in route.split("/"))
    out.update(refused="yes", http=str(status), method=method if method in base.METHODS else "OTHER",
               route=route if ok else "other")
    if j.get("threw") is True:
        out["threw"] = True
    return out


# cloud.v2.create_refused's `code`: the refusals a machine's create answers (cmux-platform Refusals.ts CLOUD_REFUSALS),
# the sign-in's, and the caller's own word for no answer.
CREATE_REFUSED_CODES = frozenset("""
    auth.required auth.unauthenticated auth.unauthorized auth.denied auth.forbidden auth.sso_required
    team.not_member team.roles_required policy.denied
    approval.denied approval.pending cloud.plan.required cloud.quota.exceeded cloud.quota.vm_limit cloud.rate_limited
    cloud.size.locked cloud.spend_cap.reached cloud.member_budget.reached cloud.agent_budget.reached
    cloud.intro.week_used cloud.intro.used cloud.intro.usage_unknown cloud.pool.used cloud.pool.week_used
    cloud.no_snapshot_configured cloud.provider.image_withdrawn cloud.provider.refused cloud.provider.unavailable
    cloud.machine.unavailable cloud.machine.create_in_flight cloud.capacity.unavailable machine.placement_unavailable
    machine.provider_unavailable workspace_machine.machine_gone validation.invalid idempotency.conflict
    mutation.indeterminate owner.unreachable platform.unreachable
    cloud_v2.boot_failed cloud_v2.agent_install_failed cloud_v2.machine_failed
""".split())
# Its `cause` (cmux-platform#4945): the code of what failed under a general one. The outages Refusals.ts answers as
# "placement could not finish", what a provider or placement throws, and the Worker's words for one not given or unknown.
CREATE_REFUSED_CAUSES = CREATE_REFUSED_CODES | frozenset("""
    cloud.provider.power_unconfirmed cloud.provider.call_overdue cloud.provider.vm_missing cloud.provider.name_conflict
    cloud.provider.conflict cloud.provider.unsupported cloud.machine.companion_missing cloud.machine.pause_unconfirmed
    cloud.machine.idle_pause_settling cloud.machine.shape_unknown cloud.machine.not_found cloud.machine.not_running
    cloud.platform.pause_pending cloud.carrier_pending cloud.snapshot.failed cloud.snapshot.capture_unconfirmed
    cloud.environment.secrets_unavailable cloud.network.private_unavailable cloud.network.access_unavailable
    machine.restore_not_ready machine.restore_cleanup_pending
    invalid unavailable conflict unknown unsaid Error TypeError AbortError TimeoutError
""".split())


def create_refused(j):
    """cloud.v2.create_refused's typed projection: what the machine was for, the refusal's code and the cause under it,
    each from a fixed list ("other" for any other), and whether the platform called it retryable."""
    out = {"msg": "cloud.v2.create_refused"}
    for k, words in (("for", ("spare", "chat")), ("code", CREATE_REFUSED_CODES)):
        out[k] = j[k] if isinstance(j.get(k), str) and j[k] in words else "other"
    if "cause" in j:
        out["cause"] = j["cause"] if isinstance(j["cause"], str) and j["cause"] in CREATE_REFUSED_CAUSES else "other"
    if isinstance(j.get("retryable"), bool):
        out["retryable"] = j["retryable"]
    return out


def spare_silent(j):
    """cloud.v2.spare_silent's typed projection: who waited (a new chat or a move), and how long in whole seconds."""
    out = {"msg": "cloud.v2.spare_silent", "for": j["for"] if j.get("for") in ("chat", "move") else "other"}
    ms = j.get("waited_ms")
    if isinstance(ms, (int, float)) and not isinstance(ms, bool) and 0 <= ms < 600_000:
        out["waited_s"] = round(ms / 1000)
    return out


# cloud.create.conflict's `left`: a machine row's status, "deleted" (its tombstone) or "none".
CONFLICT_LEFT = ("provisioning", "starting", "running", "pausing", "paused", "deleting", "failed", "deleted", "none")


EDGE_SIGNIN_WHY = frozenset("""
    no_token invalid expired team_off no_machine not_running not_bound no_edge no_grant token api unknown
""".split())


def edge_signin_refused(j):
    """cloud.edge_signin.refused's typed projection: why, from a fixed list, whether the machine's install key is
    refused too, and the machine as a hash (window_totals counts the distinct ones and prints none)."""
    why = j.get("why")
    out = {"msg": "cloud.edge_signin.refused",
           "why": why if isinstance(why, str) and why in EDGE_SIGNIN_WHY else "other"}
    if isinstance(j.get("key_refused"), bool):
        out["key_refused"] = j["key_refused"]
    if isinstance(j.get("machine"), str):
        out["machine"] = base.tag(j["machine"])
    return out


def create_conflict(j):
    """cloud.create.conflict's typed projection: who asked, why the key is taken and what its first create left, each
    from a fixed list ("other" for any other)."""
    out = {"msg": "cloud.create.conflict"}
    for k, words in (("asked", ("platform", "client")), ("key", ("reused", "other_params")), ("left", CONFLICT_LEFT)):
        out[k] = j[k] if isinstance(j.get(k), str) and j[k] in words else "other"
    return out


# The sweep's own codes beside a refusal's (SpareFill.ts spareFillError, Scaler.ts sweepEach), and what it read that the
# lost create left (CreateLeft.ts).
SWEEP_CODES = CREATE_REFUSED_CODES | {"create.indeterminate", "create.failed", "read.failed", "none"}
SWEEP_LEFT = ("none", "deleted", "running", "present", "unknown")


def sweep_intent(j):
    """machines.sweep.intent_refused's and intent_ended's typed projection: the code and what the create left, each from
    a fixed list, how many refusals in a row, and the one-way team tag."""
    code, left = j.get("code"), j.get("left")
    out = {"msg": j["msg"], "code": code if isinstance(code, str) and code in SWEEP_CODES else "other", **team_tag(j)}
    if "left" in j:
        out["left"] = left if isinstance(left, str) and left in SWEEP_LEFT else "other"
    if type(j.get("refusals")) is int and 0 < j["refusals"] < 100_000:
        out["refusals"] = j["refusals"]
    return out


def public_log(j):
    """(fields, why): fields only for an allowlisted platform msg or cmux-vm event, else None and the drop reason."""
    if any(k in j for k in base.TENANT_KEYS):
        return None, "tenant"
    if "msg" not in j and j.get("event") in VM_EVENTS:
        return vm_event(j), None
    if "msg" not in j and j.get("event") in SNAPSHOT_EVENTS:
        return snapshot_event(j), None
    if "msg" not in j and j.get("event") in MACHINE_EVENTS:
        return machine_event(j), None
    if "msg" not in j and j.get("event") in CENSUS_EVENTS:
        return census_event(j), None
    if "msg" not in j and j.get("event") in CV2_EVENTS:
        return cv2_event(j), None
    if "msg" not in j and "event" not in j and j.get("forum") in FORUM_ROWS:
        return forum_row(j), None
    msg = j.get("msg")
    if not isinstance(msg, str) or msg not in PLATFORM_MSGS:
        return None, "unlisted"
    if msg == "cloud.idle.kept":
        return idle_kept(j), None
    if msg == "http.request":
        return http_request(j), None
    if msg == "cloud.v2.create_refused":
        return create_refused(j), None
    if msg == "cloud.v2.spare_silent":
        return spare_silent(j), None
    if msg == "cloud.edge_signin.refused":
        return edge_signin_refused(j), None
    if msg == "cloud.create.conflict":
        return create_conflict(j), None
    if msg in ("machines.sweep.intent_refused", "machines.sweep.intent_ended"):
        return sweep_intent(j), None
    if msg.startswith("cloud.work_machine."):
        return work_machine(j), None
    if msg == "machine.reap_stranded":
        return reap_stranded(j), None
    out = {"msg": msg}
    for k, kind in PUBLIC_FIELDS.items():
        if k in j:
            v = base.typed(kind, j[k])
            if v is not None:
                out[k] = v
    for k in PUBLIC_BOOLS:
        if isinstance(j.get(k), bool):
            out[k] = j[k]
    if msg == "cloud.machine.woken_behind_ledger":
        for k in ("quick_wakes", "held_ms"):
            v = base.typed(INT, j.get(k))
            if v is not None:
                out[k] = v
    # The VM API's budget tag on a mesh ACL 429 (e.g. firewallRule.perMesh): camelCase, so not a TOKEN.
    if msg == "cloud mesh acl" and isinstance(j.get("budget"), str) and MESH_BUDGET_OK.match(j["budget"]):
        out["budget"] = j["budget"]
    # A gateway mode the claim could not read is null on the line; kept as "null", told apart from no field.
    if msg == "cloud.spare.gateway_read" and "mode" in j and j["mode"] is None:
        out["mode"] = "null"
    if msg in TRACE_MSGS:
        steps = trace_steps(j.get("steps"))
        if steps is not None:
            out["steps"] = steps
        power = power_split(j.get("power"))
        if power is not None:
            out["power"] = power
    if msg == "mesh.authority.unavailable" and "op" in j:
        out["op"] = j["op"] if isinstance(j["op"], str) and j["op"] in MESH_AUTHORITY_OPS else "other"
    if msg == "memory.error" and "op" in j:
        out["op"] = j["op"] if isinstance(j["op"], str) and j["op"] in MEMORY_ERROR_OPS else "other"
    if msg == "cloud.create.trace":
        out.pop("kind", None)
        if j.get("kind") in CREATE_KINDS:
            out["kind"] = j["kind"]
        out.update(team_tag(j))
    if msg == "cloud.start.trace":
        out.pop("kind", None)
        if j.get("kind") in START_KINDS:
            out["kind"] = j["kind"]
        if j.get("before") in START_BEFORE:
            out["before"] = j["before"]
    if msg == "cloud.start.first_reply":
        out.update(first_reply_split(j))
    if msg == "cloud.spare.promotion_failed":
        rev = image_rev(j.get("image"))
        if rev is not None:
            out["image_rev"] = rev
    if msg in ("cloud.rows.scan_large", "cloud.carrier.delete"):
        callers = scan_callers(j.get("at"))
        if callers:
            out["callers"] = callers
    # cmux-platform lane/reap-carrier-owner-kind: whose machine a carrier delete or a reapOne deleted, ours or a user's
    # (no id); a word outside the two reads `other`, so nothing the line carries passes through unread.
    if msg in ("cloud.carrier.delete", "machine.reaped") and "owner_kind" in j:
        out["owner_kind"] = j["owner_kind"] if j["owner_kind"] in OWNER_KINDS else "other"
    if msg == "cloud.carrier.delete" and "requested_by" in j:
        out["requested_by"] = j["requested_by"] if j["requested_by"] in DELETE_REQUESTERS else "other"
    if msg == "inference.gateway_token_stale" and "route" in j:
        out["route"] = j["route"] if j["route"] in STALE_TOKEN_ROUTES else "other"
    if msg == "cloud.machine.bind_late" and j.get("kicked") in BIND_LATE_KICKED:
        out["kicked"] = j["kicked"]
    if msg == "workspace_machine.ensure":
        out.update(ensure_split(j))
    if msg in SPARE_COUNT_MSGS:
        for k in ("skipped", "ms"):
            counts = token_counts(j.get(k))
            if counts is not None:
                out[k] = counts
    if msg in ("cloud.machine.start_overdue", "cloud.machine.bind_late") and "bind_probe" in j:
        probe = bind_probe(j["bind_probe"])
        if probe is not None:
            out["bind_probe"] = probe
    if msg == "cloud.transitional.overdue":
        out.update(overdue_words(j))
    if msg == "cloud.machine.verify_unsettled":
        vm = j.get("vm")
        out["vm_state"] = vm if isinstance(vm, str) and vm in (*VM_STATES, "none") else "other"
        out["status"] = j["status"] if j.get("status") in ("running", "paused", "starting", "pausing") else "other"
    if msg == "cloud.pause.watchdog_hold" and isinstance(j.get("guest"), dict) and "agent_signal" in j["guest"]:
        said = j["guest"]["agent_signal"]
        out["agent_signal"] = said if isinstance(said, str) and said in AGENT_SIGNALS else "unknown"
    if msg == "cloud.machine.edge_dns":
        if isinstance(j.get("exit"), int) and not isinstance(j.get("exit"), bool):
            out["exit"] = j["exit"]
        if j.get("why") in ("bind", "claim"):
            out["why"] = j["why"]
        if out.get("outcome") == "unresolved" and isinstance(j.get("guest"), dict):
            facts = edge_dns_guest(j["guest"])
            if facts:
                out["guest"] = facts
    if "error" in j:
        out["error"] = True
        if msg == "cloud provider call failed":
            out["error_class"] = provider_error_class(j["error"])
    return out, None


# cmux-vm logs through Effect's default logger, one text line per call (workers/cmux-vm src/upstream/live.ts):
#   timestamp=2026-11-16T13:55:01.000Z level=WARN fiber=#12 message="cmux-vm upstream call failed" operation=startVm status=503
# VM_MSGS are its exact `Effect.logWarning("...")` literals in workers/cmux-vm/src. A kept line keeps only its msg,
# level, operation (a code-defined camelCase name), status (an HTTP status, or `none`: no answer, a timeout or a
# dropped connection) and code; every other key, a cause included, is dropped.
VM_MSGS = frozenset({
    "cmux-vm dependency unavailable",
    "cmux-vm store query failed",
    "cmux-vm upstream call failed",
    "cmux-vm upstream response unreadable",
    # The agent-key reaper's run report (workers/cmux-vm src/agents/reaper.ts runAgentReaper): VMs it deleted for keys
    # that expired or were revoked. A user's machine that vanished could be one of them, and no read counted them.
    "cmux-vm agent reaper",
    # A person's start the 1 s hedge sent again (workers/cmux-vm src/upstream/live.ts hedgedStart): with its VM state and
    # resend count, a slow resume reads as a resent start or as one slow provider call. Before, the line was dropped.
    "cmux-vm start resent: the first start is unanswered and the VM has not started",
    # A delete the provider failed, read once (src/upstream/live.ts deleteVm): the state a machine nobody can delete is in.
    "cmux-vm delete failed and the VM is still there",
})
VM_DELETE_STATES = frozenset({"running", "paused", "stopped", "starting", "pausing", "unknown"})
# The resent start's VM state (the provider's fixed state words) and its resend number.
VM_START_STATES = frozenset({"paused", "stopped", "starting", "pausing"})
# The agent reaper report's counts (ReapReport), kept as ints.
VM_REAPER_COUNTS = ("agentKeys", "vmsDeleted", "identitiesRevoked", "failures")
VM_LEVELS = frozenset({"DEBUG", "INFO", "WARN", "ERROR", "FATAL"})
VM_OPERATION = re.compile(r"^[A-Za-z][A-Za-z0-9_.]{0,47}$")
VM_STATUS = re.compile(r"^[1-5][0-9]{2}$")
# A store failure's `code` (workers/cmux-vm/src/db/sql.ts failureCode): a SQLSTATE such as 53300, a driver code such
# as CONNECTION_CLOSED, or an error class name such as PostgresError; failureCode already lets nothing else through.
# base.TOKEN wants a lowercase first letter, so it dropped every one of them (2026-11-28 21:02Z production store
# failures read with no SQLSTATE).
VM_STORE_CODE = re.compile(r"^(?:[0-9A-Z]{5}|[A-Z][A-Z0-9_]{1,39}|[A-Z][A-Za-z]{1,39}|unknown)$")
LOGFMT_PAIR = re.compile(r'(?:^|\s)([A-Za-z][A-Za-z0-9_]{0,31})=("(?:[^"\\]|\\.)*"|[^\s"=]*)')
# Fixed route words of cmux-vm's paths (workers/cmux-vm/openapi.json) that base.ROUTE_SEGMENTS lacks, so
# `/v1/vms/*/pause` counts as that route and not as `/v1/vms/*/*`. Any other segment still prints hashed.
VM_ROUTE_SEGMENTS = frozenset({
    "acl", "address", "agent-keys", "api-keys", "cancel", "client-sessions", "device-enrollments", "device-intents",
    "enrollment-codes", "fork", "healthz", "https-proxies", "mesh-creations", "overlay-server-enrollments", "pause",
    "peers", "public-egress", "receiver-policy", "resize", "resume", "revoke", "rotate-key", "snapshot-creations",
    "snapshots", "stop", "terminal", "terminals", "tunnel", "tunnels", "vm-images",
})


def public_path(url):
    """base.public_path, with VM_ROUTE_SEGMENTS printed as route words too."""
    p = base.public_path(url)
    if p is None:
        return None
    raw = re.match(r"^[a-z]+://[^/?#]+(/[^?#]*)", url) if isinstance(url, str) else None
    raw_segs = (raw.group(1) if raw else url.split("?")[0].split("#")[0]).split("/")[1:][:12]
    segs = p.split("/")[1:]
    return "/" + "/".join(r if r in VM_ROUTE_SEGMENTS else s for s, r in zip(segs, raw_segs))


def vm_text_line(e):
    """The event's Effect text line (`... message=...`), if it has one."""
    for cand in (base.dig(e, "$metadata", "message"), base.dig(e, "message"), base.dig(e, "source", "message"),
                 base.dig(e, "source")):
        if isinstance(cand, str) and " message=" in cand:
            return cand
    return None


def vm_log(text):
    """(fields, why) for a cmux-vm Effect text line: fields only for a VM_MSGS msg, else None and the drop reason."""
    pairs = {}
    for key, value in LOGFMT_PAIR.findall(text):
        if key in pairs:
            return None, "ambiguous"
        pairs[key] = re.sub(r"\\(.)", r"\1", value[1:-1]) if value.startswith('"') else value
    msg = pairs.get("message")
    if msg not in VM_MSGS:
        return None, "unlisted"
    out = {"msg": msg}
    if pairs.get("level") in VM_LEVELS:
        out["level"] = pairs["level"].lower()
    operation = pairs.get("operation")
    if operation is not None and VM_OPERATION.match(operation) and not base.ID_LIKE.search(operation):
        out["operation"] = operation
    status = pairs.get("status")
    if status == "none":
        out["status"] = "none"
    elif status is not None and VM_STATUS.match(status):
        out["status"] = int(status)
    code = base.typed(TOKEN, pairs.get("code"))
    if code is None and isinstance(pairs.get("code"), str) and VM_STORE_CODE.match(pairs["code"]):
        code = pairs["code"]
    if code is not None:
        out["code"] = code
    # Why a dependency call threw, as one of workers/cmux-vm/src/handlers/common.ts failureClass's fixed words.
    if pairs.get("cause_class") in VM_CAUSE_CLASSES:
        out["cause_class"] = pairs["cause_class"]
    if msg.startswith("cmux-vm start resent"):
        if pairs.get("state") in VM_START_STATES:
            out["state"] = pairs["state"]
        if re.fullmatch(r"[0-9]", pairs.get("resend") or ""):
            out["resend"] = int(pairs["resend"])
    if msg == "cmux-vm delete failed and the VM is still there" and pairs.get("state"):
        out["state"] = pairs["state"] if pairs["state"] in VM_DELETE_STATES else "other"
    if msg == "cmux-vm agent reaper":
        for k in VM_REAPER_COUNTS:
            if re.fullmatch(r"[0-9]{1,6}", pairs.get(k) or ""):
                out[k] = int(pairs[k])
    return out, None


VM_CAUSE_CLASSES = frozenset({
    "overloaded", "memory_limit", "cpu_limit", "connection_lost", "object_reset", "timeout", "write_unconfirmed",
    "retryable", "other", "unknown",
})

# cloud-ts server/control/src/features/model-route.ts payerOf: whose plan paid an answered model call on the included
# models. A plain text line with one fixed word and nothing else; only that whole line is read, only the word leaves.
INCLUDED_PAID = "model route: included call paid by"
INCLUDED_PAID_LINE = re.compile(re.escape(INCLUDED_PAID) + r": (own|owner's|unknown)")


def included_paid(e):
    """The included-call payer line's fields, or None for any other event."""
    for cand in (base.dig(e, "$metadata", "message"), base.dig(e, "message"), base.dig(e, "source", "message"),
                 base.dig(e, "source")):
        m = INCLUDED_PAID_LINE.fullmatch(cand) if isinstance(cand, str) else None
        if m:
            return {"msg": INCLUDED_PAID, "paid_by": m.group(1)}
    return None


# cloud-ts server/control/src/control.ts termCaughtUp: a terminal's client came back and lacked output. How many bytes,
# how many of them had gone into its dead connection (`dead`: any at all; they were missing for good before cmux#89465),
# and whether all of it was sent again. Only that whole line is read, only its numbers and the fixed words leave.
TERM_BACK = "terminal client back"
TERM_BACK_LINE = re.compile(re.escape(TERM_BACK) + r": (\d{1,12}) bytes behind, (\d{1,12}) lost in its dead connection, "
                            r"(all|not all) sent again", re.A)


def term_back(e):
    """The returning terminal client's line, or None for any other event."""
    for cand in (base.dig(e, "$metadata", "message"), base.dig(e, "message"), base.dig(e, "source", "message"),
                 base.dig(e, "source")):
        m = TERM_BACK_LINE.fullmatch(cand) if isinstance(cand, str) else None
        if m:
            return {"msg": TERM_BACK, "dead": int(m.group(2)) > 0, "whole": m.group(3) == "all",
                    "behind": int(m.group(1)), "lost": int(m.group(2))}
    return None


# Cloudflare's own words when a Durable Object is reset because its isolate is out of memory: everybody connected to it is
# cut off, and the request under way answers 500. Staging said so on 2026-12-26 at a machine's create. It names no one;
# only that it happened, and in which class, leaves.
MEMORY_OUT = "isolate exceeded its memory limit"


def memory_out(e):
    """An event whose error is Cloudflare's own out-of-memory reset, or None for any other event."""
    said = (base.dig(e, "$metadata", "error"), base.dig(e, "$metadata", "message"), base.dig(e, "message"),
            base.dig(e, "source", "message"), base.dig(e, "source", "error"), base.dig(e, "source"))
    if not any(isinstance(x, str) and MEMORY_OUT in x for x in said):
        return None
    entry = base.dig(e, "$workers", "entrypoint")
    known = isinstance(entry, str) and RPC_METHOD.fullmatch(entry) and not base.ID_LIKE.search(entry)
    return {"msg": MEMORY_OUT, "in": entry if known else "other"}


# cmux-platform workers/cmux-cloud-v2 platform.ts bind: putting the agent on a chat machine answered a non-zero exit and
# is tried once more. A text line whose end is the machine's own stderr, so only fixed words leave: the exit code, the
# line of our install script its ERR trap names, that line's command word and our own file it touches, and one class of
# the system's error. Everything else of the text is dropped.
BIND_EXIT = "cloud v2 bind: install exec exit"
BIND_EXIT_LINE = re.compile(re.escape(BIND_EXIT) + r" (\d{1,3}), trying again: (.*)", re.S)
BIND_EXIT_AT = re.compile(r"cv2-install failed \(exit \d{1,3}\) at line (\d{1,4}): (.*)", re.S)
BIND_EXIT_COMMANDS = frozenset({"mkdir", "chmod", "mv", "rm", "sed", "tr", "printf", "curl", "sha256sum", "cut", "cmp",
                                "cat", "sudo", "systemctl", "date", "bash", "umask", "hostname", "id"})
BIND_EXIT_FILES = ("boot.json", "agent.js", "adapters.sh", "claude-acp", "codex-acp", "launch.sh", ".installed", "warm",
                   "/etc/systemd/system")
BIND_EXIT_WHY = (("No space left on device", "disk_full"), ("Read-only file system", "read_only"),
                 ("Permission denied", "permission"), ("Operation not permitted", "permission"),
                 ("a password is required", "sudo_password"), ("No such file or directory", "no_file"),
                 ("command not found", "no_command"), ("Transport endpoint", "mount_gone"),
                 ("Input/output error", "io_error"), ("Cannot allocate memory", "no_memory"),
                 ("Could not resolve host", "dns"), ("Failed to connect", "connect"), ("timed out", "timeout"),
                 ("requested URL returned error", "http_error"), ("Failed to connect to bus", "systemd_bus"))


def bind_exit(e):
    """The failed agent install's fields, or None for any other event."""
    for cand in (base.dig(e, "$metadata", "message"), base.dig(e, "message"), base.dig(e, "source", "message"),
                 base.dig(e, "source")):
        m = BIND_EXIT_LINE.fullmatch(cand) if isinstance(cand, str) else None
        if not m:
            continue
        out, words = {"msg": BIND_EXIT, "exit": int(m.group(1))}, m.group(2)
        at = BIND_EXIT_AT.search(words)
        if at:
            command = at.group(2)
            out["at_line"] = int(at.group(1))
            first = re.match(r"[a-z0-9]+", command)
            out["step"] = first.group(0) if first and first.group(0) in BIND_EXIT_COMMANDS else "other"
            touched = next((name for name in BIND_EXIT_FILES if name in command), None)
            if touched:
                out["file"] = touched
        # The last class that fits: "Failed to connect to bus" is systemd's, not the network's.
        why = [word for text, word in BIND_EXIT_WHY if text in words]
        out["why"] = why[-1] if why else "no_output" if words.strip() == "no output" else "other"
        return out
    return None


# The same bind when it came through: its wait until the machine took the command, how many asks that took, the time of
# the command (both tries together when the first failed) and of its steps on the machine. Numbers and one fixed word.
# `slow` sets apart an install of 20 s or more, so that a count, which only sums, still shows it by itself.
BIND_DONE = "cloud v2 bind: wait"
BIND_DONE_LINE = re.compile(re.escape(BIND_DONE) + r"=(\d{1,7})ms tries=(\d{1,4}) exec=(\d{1,7})ms "
                            r"(?:unread|(installed|started|running) files=(\d{1,7})ms agent=(\d{1,7})ms unit=(\d{1,7})ms)")
BIND_SLOW_MS = 20_000


def bind_done(e):
    """A finished agent install's times, or None for any other event."""
    for cand in (base.dig(e, "$metadata", "message"), base.dig(e, "message"), base.dig(e, "source", "message"),
                 base.dig(e, "source")):
        m = BIND_DONE_LINE.fullmatch(cand) if isinstance(cand, str) else None
        if not m:
            continue
        out = {"msg": BIND_DONE, "did": m.group(4) or "unread", "slow": int(m.group(3)) >= BIND_SLOW_MS,
               "wait_ms": int(m.group(1)), "tries": int(m.group(2)), "exec_ms": int(m.group(3))}
        if m.group(4):
            out.update(files_ms=int(m.group(5)), agent_ms=int(m.group(6)), unit_ms=int(m.group(7)))
        return out
    return None


# cmux-platform workers/cmux-cloud-v2 turnCensus.ts: the count of how a person's turns end broke in one object (it stops
# there until the object starts anew), or the census did not take one day's put (sent again with the next event). The
# error behind it is free text, so only one fixed word for it leaves.
TURNS_OFF = "turns are not counted any more"
TURNS_NOT_TAKEN = "the census did not take"
TURNS_LINES = ((TURNS_OFF, re.compile(r"cloud v2: this object's turns are not counted any more: (.*)", re.S)),
               (TURNS_NOT_TAKEN, re.compile(r"cloud v2: the census did not take this object's turns: (.*)", re.S)))
TURNS_WHY = (("too big", "too_big"), ("no such", "no_table"), ("constraint", "constraint"), ("SQLITE", "sql"),
             ("JSON", "json"), ("Cannot read properties", "type"), ("is not a function", "type"),
             ("is not iterable", "type"), ("overloaded", "overloaded"), ("code was updated", "code_updated"),
             ("connection lost", "connection_lost"))


def turns_off(e):
    """The turn count's fault as its line and one word for the cause, or None for any other event."""
    for cand in (base.dig(e, "$metadata", "message"), base.dig(e, "message"), base.dig(e, "source", "message"),
                 base.dig(e, "source")):
        for msg, pattern in TURNS_LINES:
            m = pattern.fullmatch(cand) if isinstance(cand, str) else None
            if m:
                words = m.group(1).lower()
                return {"msg": msg, "why": next((word for text, word in TURNS_WHY if text.lower() in words), "other")}
    return None


UNLISTED_NAMED_MAX = 24


def line(e, counts=None):
    """One private row for an event: only typed, allowlisted values; never raw event text."""
    counts = counts if counts is not None else {}
    dig = base.dig
    ts = dig(e, "timestamp") or dig(e, "$metadata", "timestamp")
    ts = ts if isinstance(ts, (int, float)) and not isinstance(ts, bool) else 0
    when = datetime.datetime.fromtimestamp(ts / 1000, datetime.timezone.utc).strftime("%H:%M:%S.%f")[:-4] + "Z" if ts else "?"
    rec = {"_ts": ts, "t": when}
    for k, v in (("kind", dig(e, "$metadata", "type") or dig(e, "$workers", "eventType")),
                 ("outcome", dig(e, "$workers", "outcome"))):
        v = base.typed(TOKEN, v)
        if v is not None:
            rec[k] = v
    # An entrypoint is a class name (CloudDO, CloudCore): TOKEN's lowercase rule dropped every Durable Object's.
    entry = dig(e, "$workers", "entrypoint")
    if isinstance(entry, str) and RPC_METHOD.fullmatch(entry) and not base.ID_LIKE.search(entry):
        rec["entry"] = entry
    ev = dig(e, "$workers", "event")
    # A Durable Object RPC call names its method here (a fetch has none): the window ranks CloudDO CPU by it.
    rpc = dig(ev, "rpcMethod")
    if isinstance(rpc, str) and RPC_METHOD.fullmatch(rpc) and not base.ID_LIKE.search(rpc):
        rec["rpc"] = rpc
    for k, field in (("_cpu", "cpuTimeMs"), ("_wall", "wallTimeMs")):
        v = dig(e, "$workers", field)
        if isinstance(v, (int, float)) and not isinstance(v, bool) and 0 <= v < 10_000_000:
            rec[k] = v
    req = dig(ev, "request")
    if isinstance(req, dict):
        if req.get("method") in base.METHODS:
            rec["method"] = req["method"]
        p = public_path(req.get("url"))
        if p:
            rec["path"] = p
    status = base.typed(INT, dig(ev, "response", "status"))
    if status is not None:
        rec["status"] = status
    j = base.console_line(e)
    if j is None:
        j = vm_event_line(e)
    if j is None:
        j = forum_line(e)
    # Asked before the console line: our own error line may quote it, and its fields say nothing of it.
    out = memory_out(e)
    if out is not None:
        rec["log"] = out
        return rec
    paid = (included_paid(e) or term_back(e) or turns_off(e) or bind_exit(e) or bind_done(e)) if j is None else None
    if paid is not None:
        rec["log"] = paid
        return rec
    text = vm_text_line(e) if j is None else None
    if j is not None or text is not None:
        log, why = public_log(j) if j is not None else vm_log(text)
        if log is not None:
            rec["log"] = log
        else:
            counts[f"logs_dropped_{why}"] = counts.get(f"logs_dropped_{why}", 0) + 1
            name = (j.get("msg") or j.get("event")) if j is not None and why == "unlisted" else None
            # A dropped msg that is a plain token (never an id, never free text) is named, so a platform msg this list
            # lacks shows in the read that needed it instead of only as a count.
            if isinstance(name, str) and base.typed(TOKEN, name) == name:
                named = counts.setdefault("unlisted_msgs", {})
                if name in named or len(named) < UNLISTED_NAMED_MAX:
                    named[name] = named.get(name, 0) + 1
    return rec


def unique_identity_fields(pairs):
    """A JSON object naming any identity field twice is ambiguous: refuse it instead of keeping the last copy."""
    result = {}
    for key, value in pairs:
        if key in ALL_ID_KEYS and key in result:
            raise ValueError("duplicate identity")
        result[key] = value
    return result


def id_kind(ident):
    m = ID_INPUT.fullmatch(ident) if isinstance(ident, str) else None
    # A Cloud v2 machine (m_...) is a machine read: its lines name it in the machine fields.
    return ("vm" if m.group(1) == "m" else m.group(1)) if m else None


def identity_values(event, keys):
    """Every value the event's parsed sources give for `keys`, or None when a source names an identity twice."""
    found = []
    for candidate in (event, base.dig(event, "$metadata", "message"), base.dig(event, "message"), base.dig(event, "source")):
        if isinstance(candidate, str):
            try:
                candidate = json.loads(candidate, object_pairs_hook=unique_identity_fields)
            except json.JSONDecodeError:
                # Workers Logs puts a JSON line's msg text in $metadata.message and the parsed line in source: plain
                # text names no identity, as console_line skips it. Before this every production id read kept 0.
                continue
            except ValueError:
                return None
        if isinstance(candidate, dict):
            found.extend(candidate[k] for k in keys if k in candidate)
    return found


def belongs_to(event, ident):
    """True only when every parsed source names `ident` in each identity field of its kind, at least once."""
    kind = id_kind(ident)
    if kind is None:
        return False
    found = identity_values(event, ID_KEYS[kind])
    return bool(found) and all(isinstance(v, str) and v == ident for v in found)


def machine_teams(events, machine):
    """The team ids that `machine`'s own lines name, from events that belong to it; a line whose team fields disagree
    or are not team ids names none."""
    teams = set()
    for e in events:
        if not belongs_to(e, machine):
            continue
        found = identity_values(e, ID_KEYS["team"]) or []
        if found and all(isinstance(v, str) and id_kind(v) == "team" for v in found) and len(set(found)) == 1:
            teams.add(found[0])
    return teams


def publish(events, needles, ident):
    """(header, rows) for the private store: scope first, then projection, then needles over the projected rows."""
    if not needles:
        raise ValueError("needles: at least one search term is required")
    scanned = len(events)
    events = [e for e in events if belongs_to(e, ident)]
    # A machine read names its owner team only as tags, so a team read's id can be checked against it.
    teams = sorted(base.tag(t) for t in machine_teams(events, ident)) if id_kind(ident) == "vm" else []
    counts = {}
    rows = [line(e, counts) for e in events]
    rows.sort(key=lambda r: r.pop("_ts", 0))
    rows = [r for r in rows if base.matches(r, needles)]
    # events_scanned: the events the query returned for the id (its needle) before the exact id filter;
    # events_in_window: the ones this id owns.
    head = {"needles": [base.tag(n) for n in needles], "events_scanned": scanned, "events_in_window": len(events),
            "kept_any": bool(rows),
            "rows_cut": len(rows) > MAX_ROWS, **({"teams": teams} if teams else {}), **counts}
    return head, rows[:MAX_ROWS]


WINDOW = "window"
# The fields a window total groups by: no id, no time finer than a minute, no free text.
TOTAL_KEYS = ("kind", "entry", "rpc", "outcome", "method", "path", "status")
# Shapes ranked by summed CPU in a window read's header (minute and log dropped): staging CloudDO answered "Durable
# Object is overloaded" and "exceeded its CPU time limit" in drill windows, and only per-shape CPU names the hot path.
CPU_TOP = 40
# A JS method name (camelCase, so TOKEN's lowercase rule would drop it); one that looks like an id is dropped.
RPC_METHOD = re.compile(r"[A-Za-z_$][A-Za-z0-9_$]{0,63}")


def window_totals(events, needles):
    """(header, rows) for the private store: counts of the window's events by minute and typed shape, ids dropped."""
    if not needles:
        raise ValueError("needles: at least one search term is required")
    counts = {}
    totals = {}
    cpu = {}
    shapes = {}
    machines = {}
    teams = {}
    for e in events:
        rec = line(e, counts)
        when = rec.get("t", "?")
        key = {"m": when[:5] if when != "?" else "?"}
        for k in TOTAL_KEYS:
            if k in rec:
                key[k] = rec[k]
        if "path" in key:
            # A hashed segment (an id) groups as `*`: the route counts, never whose it was.
            key["path"] = "/".join("*" if seg.startswith("h:") else seg for seg in key["path"].split("/"))
        version = base.dig(e, "$workers", "scriptVersion", "id")
        if isinstance(version, str) and version:
            key["version"] = base.tag(version)
        log = rec.get("log")
        if log is not None:
            key["log"] = {k: v for k, v in log.items()
                          if PUBLIC_FIELDS.get(k) != ID and WORK_MACHINE_FIELDS.get(k) != ID}
            if isinstance(log.get("machine"), str):
                machines.setdefault(json.dumps(key["log"], sort_keys=True), set()).add(log["machine"])
            elif isinstance(log.get("team"), str):
                teams.setdefault(json.dumps(key["log"], sort_keys=True), set()).add(log["team"])
        k = json.dumps(key, sort_keys=True)
        totals[k] = totals.get(k, 0) + 1
        spent = cpu.setdefault(k, [0.0, 0.0, 0.0])
        shape = json.dumps({x: key[x] for x in TOTAL_KEYS if x in key}, sort_keys=True)
        ranked = shapes.setdefault(shape, [0, 0.0, 0.0, 0.0])
        ranked[0] += 1
        if "_cpu" in rec:
            spent[0] += rec["_cpu"]
            spent[2] = max(spent[2], rec["_cpu"])
            ranked[1] += rec["_cpu"]
            ranked[3] = max(ranked[3], rec["_cpu"])
        if "_wall" in rec:
            spent[1] += rec["_wall"]
            ranked[2] += rec["_wall"]
    rows = [{**json.loads(k), "n": n, "cpu_ms": round(cpu[k][0]), "wall_ms": round(cpu[k][1]),
             "cpu_max_ms": round(cpu[k][2])} for k, n in sorted(totals.items())]
    top = sorted(shapes.items(), key=lambda kv: -kv[1][1])[:CPU_TOP]
    counts["cpu_by_shape"] = [{**json.loads(k), "n": v[0], "cpu_ms": round(v[1]), "wall_ms": round(v[2]),
                               "cpu_max_ms": round(v[3])} for k, v in top]
    rows = [r for r in rows if base.matches(r, needles)]
    head = {"needles": [base.tag(n) for n in needles], "events_scanned": len(events), "kept_any": bool(rows),
            "rows_cut": len(rows) > MAX_ROWS, **counts}
    # How many different machines each kind of line came from over the whole window: the number only.
    distinct = [{"log": json.loads(k), "machines": len(v)} for k, v in sorted(machines.items())]
    distinct = [r for r in distinct if base.matches(r, needles)]
    if distinct:
        head["distinct_machines"] = distinct[:MAX_ROWS]
    # The same for a line that names a team and no machine (a plan read): how many teams, never which.
    distinct = [{"log": json.loads(k), "teams": len(v)} for k, v in sorted(teams.items())]
    distinct = [r for r in distinct if base.matches(r, needles)]
    if distinct:
        head["distinct_teams"] = distinct[:MAX_ROWS]
    return head, rows[:MAX_ROWS]


# The shortest piece of one of the reader's own error phrases a window read sends to the query as its needle.
PHRASE_NEEDLE_MIN = 12


def window_needle(needles):
    """A window read asks the query for one msg's events when its only needle is an allowlisted platform msg literal:
    a busy production hour holds more events than PAGES pages, and cloud.idle.kept is a few of them (cmux#54889).
    A piece of one of the reader's own error phrases (PROVIDER_ERROR_PHRASES) is asked the same way: matched only
    after the page cap, staging "tenant read did not answer" read 0 in four 15-minute windows of 20,000 events each,
    a sampled zero, not a count (cmuxterm-hq#41390-41393, 2026-11-29). The phrase input cannot carry its apostrophe
    or semicolon, so a piece of at least PHRASE_NEEDLE_MIN characters is enough. The literal is our own constant,
    never a tenant's word; any other needle filters only the rows, as before."""
    if len(needles) != 1:
        return None
    needle = needles[0]
    if (needle in PLATFORM_MSGS or needle in VM_EVENTS or needle in SNAPSHOT_EVENTS or needle in MACHINE_EVENTS
            or needle in CENSUS_EVENTS or needle in CV2_EVENTS or needle in FORUM_ROWS
            or needle in (TERM_BACK, TURNS_OFF, TURNS_NOT_TAKEN, BIND_EXIT, BIND_DONE, MEMORY_OUT)):
        return needle
    if len(needle) >= PHRASE_NEEDLE_MIN and any(needle in phrase for phrase in PROVIDER_ERROR_PHRASES):
        return needle
    return None


COUNT = "count"
# Workers Logs keep 7 days, so a count reads at most that far back.
COUNT_DAYS_MAX = 7
COUNT_NEEDLES_MAX = 8
# A count walks its days in chunks of COUNT_CHUNK_MINUTES and halves a chunk whose read filled PAGES pages, down to
# COUNT_SPLIT_MIN_MINUTES (then that chunk counts as cut). A window read is capped at 60 minutes, so a 7-day count of
# the machines each delete path removed (2026-11-29, Leo: "we cant be having machines vanish esp from users")
# needed about 168 dispatches per msg.
COUNT_CHUNK_MINUTES = 360
COUNT_SPLIT_MIN_MINUTES = 5
# After Cloudflare gave up on a query, before the halves of its period are asked for. 2026-12-26: four reads of one day in
# a row ended at the first HTTP 504, and nothing of what they had read was kept.
TOO_SLOW_WAIT_S = 5


# Routes a count may ask for by name. A window leaves out the route of every call that worked (their number would hide
# the refusals), so "does anyone still call this route" had no answer. Fixed route shapes only, never a caller's text.
COUNT_ROUTES = frozenset({"/v1/homes"})


def route_call(e, route):
    """One http.request line of exactly this route as its method and status, or None for any other line."""
    j = base.console_line(e)
    if not isinstance(j, dict) or j.get("msg") != "http.request" or j.get("route") != route:
        return None
    method, status = j.get("method"), j.get("status")
    known = isinstance(status, int) and not isinstance(status, bool) and 100 <= status <= 599
    return {"msg": "http.request", "route": route, "method": method if method in base.METHODS else "OTHER",
            "http": str(status) if known else "unknown"}


def count_needle_ok(needle):
    """A count asks the query for each needle's events, so each must be one of the reader's own msg or route literals."""
    return (needle in COUNT_ROUTES or needle in PLATFORM_MSGS or needle in VM_EVENTS or needle in SNAPSHOT_EVENTS or needle in MACHINE_EVENTS
            or needle in CENSUS_EVENTS or needle in CV2_EVENTS or needle in VM_MSGS or needle in FORUM_ROWS
            or needle in (INCLUDED_PAID, TERM_BACK, TURNS_OFF, TURNS_NOT_TAKEN, BIND_EXIT, BIND_DONE, MEMORY_OUT))


def count_chunks(frm, to, minutes=COUNT_CHUNK_MINUTES):
    """[frm, to) as consecutive (start, end) millisecond chunks of at most `minutes`."""
    step = minutes * 60_000
    return [(a, min(a + step, to)) for a in range(frm, to, step)]


def fetch_split(read, frm, to, needle, min_ms=COUNT_SPLIT_MIN_MINUTES * 60_000):
    """(events, reads, cut): one chunk's events, halving a chunk whose read was not complete, down to min_ms."""
    events, complete = read(frm, to, needle)
    if complete or to - frm <= min_ms:
        return events, 1, 0 if complete else 1
    mid = frm + (to - frm) // 2
    left = fetch_split(read, frm, mid, needle, min_ms)
    right = fetch_split(read, mid, to, needle, min_ms)
    return left[0] + right[0], 1 + left[1] + right[1], left[2] + right[2]


def count_key(log):
    """A kept line's grouping fields (fixed words, booleans, caller names) and its int fields to sum; ids dropped."""
    key, sums = {}, {}
    for k, v in log.items():
        if PUBLIC_FIELDS.get(k) == ID or WORK_MACHINE_FIELDS.get(k) == ID:
            continue
        if isinstance(v, str) and v.startswith("h:"):
            # A tagged value (a machine object's stream) would split the count per object.
            continue
        if isinstance(v, (bool, str)):
            key[k] = v
        elif isinstance(v, int):
            sums[k] = v
        elif isinstance(v, list) and all(isinstance(x, str) for x in v):
            key[k] = " < ".join(v)
    return key, sums


def count_totals(by_needle, days):
    """(header, rows): each needle's events by UTC day and fixed fields, ids and times dropped, ints summed."""
    rows, per_needle, distinct = {}, {}, {}
    for needle, (events, reads, cut) in by_needle.items():
        seen, kept, other, teams = set(), 0, 0, set()
        for e in events:
            # Adjacent chunks may both return an event on their shared edge: count it once.
            eid = base.dig(e, "$metadata", "id")
            if isinstance(eid, str):
                if eid in seen:
                    continue
                seen.add(eid)
            rec = line(e)
            log = (route_call(e, needle) if needle in COUNT_ROUTES else rec.get("log")) or {}
            if needle not in (log.get("msg"), log.get("event"), log.get("route")):
                # The needle matched another line's text (a longer msg that contains it): not this msg's event.
                other += 1
                continue
            kept += 1
            if isinstance(log.get("team"), str):
                teams.add(log["team"])
            day = (datetime.datetime.fromtimestamp(rec["_ts"] / 1000, datetime.timezone.utc).strftime("%Y-%m-%d")
                   if rec.get("_ts") else "?")
            fields, sums = count_key(log)
            row = rows.setdefault(json.dumps({**fields, "day": day, "needle": needle}, sort_keys=True),
                                  {"n": 0, "sums": {}})
            row["n"] += 1
            for s, v in sums.items():
                row["sums"][s] = row["sums"].get(s, 0) + v
        per_needle[needle] = {"events": kept, "other_text": other, "reads": reads, "chunks_cut": cut}
        if teams:
            # How many different teams the needle's lines name over the whole count: the number only.
            distinct[needle] = len(teams)
    out = [{**json.loads(k), "n": r["n"], **({"sums": r["sums"]} if r["sums"] else {})}
           for k, r in sorted(rows.items())]
    by_day = {}
    for r in out:
        day = by_day.setdefault(r["needle"], {})
        day[r["day"]] = day.get(r["day"], 0) + r["n"]
    head = {"days": days, "per_needle": per_needle, "by_day": by_day, "kept_any": bool(out),
            "rows_cut": len(out) > MAX_ROWS, **({"distinct_teams": distinct} if distinct else {})}
    return head, out[:MAX_ROWS]


WITHOUT_TEAMS_MAX = 20
# Sets the creates and claims of the days before apart from the run's own events of the same msg.
WHOSE = "whose:"


def without_teams(text):
    """The teams a count leaves out (our own test teams), from the dispatch's input; a bad one is refused, never echoed."""
    teams = {t.strip() for t in text.split(",") if t.strip()}
    if len(teams) > WITHOUT_TEAMS_MAX or any(id_kind(t) != "team" for t in teams):
        sys.exit(f"without_teams: at most {WITHOUT_TEAMS_MAX} exact team_ ids, comma-separated")
    return teams


def leave_out(by_needle, teams):
    """(the events of nobody in `teams`, how many were left out): every line of theirs, and of a machine any line of the
    run gives to them."""
    def named(e, kind):
        return {v for v in identity_values(e, ID_KEYS[kind]) or () if isinstance(v, str)}
    machines = {m for events, _, _ in by_needle.values() for e in events if named(e, "team") & teams
                for m in named(e, "vm")}
    kept = {needle: ([e for e in events if not (named(e, "team") & teams or named(e, "vm") & machines)], reads, cut)
            for needle, (events, reads, cut) in by_needle.items()}
    return kept, sum(len(v[0]) for v in by_needle.values()) - sum(len(v[0]) for v in kept.values())


def count_main(args, service, needles, gaps=False, without=frozenset(), after=False, cause=False,
               taken=False):
    """`count`: each needle's events over whole days, by UTC day and fixed fields, in one run."""
    raw = args.days if args.days is not None else base.event_input(args.from_event, "days") if args.from_event else ""
    try:
        days = int(raw or COUNT_DAYS_MAX)
    except (TypeError, ValueError):
        sys.exit(f"days: 1-{COUNT_DAYS_MAX}")
    if not 1 <= days <= COUNT_DAYS_MAX:
        sys.exit(f"days: 1-{COUNT_DAYS_MAX}")
    now = int(time.time()) // 60 * 60_000
    # The workflow fills an empty start with 30 minutes ago for a window; a count's empty start means `days` ago.
    given_start = base.event_input(args.from_event, "start") if args.from_event else args.frm
    if given_start:
        start = datetime.datetime.strptime(given_start, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
        frm = int(start.timestamp() * 1000)
    else:
        frm = now - days * 86_400_000
    to = min(frm + days * 86_400_000, now)
    if to <= frm:
        sys.exit("logs: the count's start is in the future")
    private_token = base.private_destination()
    token = sys.stdin.readline().strip()

    def read(a, b, needle):
        return fetch(token, service, a, b, needle, splits=True)

    if gaps:
        needles = [*GAP_KINDS, GAP_MADE]
    if after:
        needles = [AFTER_FAILED, AFTER_PLACED, *AFTER_MADE, *AFTER_SEEN]
    if cause:
        needles, service = [CAUSE_MSG], CAUSE_SERVICE[service]
    if taken:
        needles = [TAKEN_MSG, TAKEN_PAUSED]
    by_needle = {}
    for needle in needles:
        events, reads, cut = [], 0, 0
        for a, b in count_chunks(frm, to):
            got, n, c = fetch_split(read, a, b, needle)
            events += got
            reads += n
            cut += c
        by_needle[needle] = (events, reads, cut)
    whose = {}
    if gaps:
        # Whose a machine is was said when it was made or taken: as far back as Workers Logs keep.
        for needle in GAP_WHOSE:
            events, reads, cut = [], 0, 0
            for a, b in count_chunks(max(now - COUNT_DAYS_MAX * 86_400_000, 0), to):
                got, n, c = fetch_split(read, a, b, needle)
                events, reads, cut = events + got, reads + n, cut + c
            whose[f"{WHOSE}{needle}"] = (events, reads, cut)
    left = {}
    if without:
        kept, dropped = leave_out({**by_needle, **whose}, without)
        by_needle, whose = {n: kept[n] for n in by_needle}, {n: kept[n] for n in whose}
        left = {"without_teams": len(without), "events_left_out": dropped}
    if gaps:
        per, rows, hours = gap_rows(by_needle, frm)
        head = {"days": days, "per_needle": per, "machines": len({r["m"] for r in rows}), "by_hour": hours,
                "unasked": gap_unasked(by_needle, gap_whose({n.removeprefix(WHOSE): v for n, v in whose.items()})),
                "whose_cut": sum(v[2] for v in whose.values()),
                "kept_any": bool(rows), "rows_cut": False}
    elif after:
        head, rows = after_rows(by_needle, now)
        head = {"days": days, **head, "kept_any": bool(rows), "rows_cut": False}
    elif cause:
        head, rows = cause_rows(by_needle)
        head = {"days": days, **head, "kept_any": bool(rows), "rows_cut": False}
    elif taken:
        head, rows = taken_rows(by_needle, now)
        head = {"days": days, **head, "kept_any": bool(rows), "rows_cut": False}
    else:
        head, rows = count_totals(by_needle, days)
    kind = GAPS if gaps else AFTER if after else CAUSE if cause else TAKEN if taken else COUNT
    started = datetime.datetime.fromtimestamp(frm / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    pointer = base.private_upload(private_token, {
        "service": service, "id_kind": kind, "id": kind, "range_utc": [started, days],
        "truncated": any(v[2] for v in by_needle.values()), **left, **head}, rows)
    print(json.dumps({"row_count": len(rows), "pointer": pointer}))
    return 0


AFTER = "after"
# `after`: what became of the teams whose VM account was not ready (cmux-platform VmApiTenant.ts), as numbers only. No
# read could say whether such a team had a machine a minute later or never got one. A team is counted once for each
# cause it met (`timeout`: cmux-api gave no answer in time; `no_account`: it answered and there is no account to use, or
# the line's own `reason` word), from its first such line.
AFTER_FAILED = "vm api tenant not ready"
# The line stands for one offer asked, not one create: placement then asks its fallback provider, and says in its own
# line, right after, which provider it chose, or none.
AFTER_PLACED = "machine placement"
AFTER_PLACED_MS = 30_000
# The team has a machine: the chat-machine route answered one, a platform create did, or a chat took a spare.
AFTER_MADE = ("workspace_machine.ensure", "platform machine call", "cloud.spare.claimed")
# workspace_machine.ensure is also written for a machine that failed or stopped while its start ran.
AFTER_ALIVE = frozenset({"running", "starting", "waking"})
# A machine of the team was paused, so it had one, made in a way that writes none of the lines above or before the read.
AFTER_SEEN = ("cloud.machine.pausing_told", "cloud.v2.idle_pause")
AFTER_SOON_MS, AFTER_DAY_MS = 10 * 60_000, 86_400_000
AFTER_BUSIEST = 5


def after_event(e):
    """(team, ms, message, line) of one event whose sources agree on one team and that has a time, else None."""
    j = base.console_line(e)
    if not isinstance(j, dict) or not isinstance(j.get("msg"), str):
        return None
    named = identity_values(e, ID_KEYS["team"])
    if not named or any(v != named[0] for v in named) or not isinstance(named[0], str) or id_kind(named[0]) != "team":
        return None
    ts = base.dig(e, "timestamp")
    if ts is None:
        ts = base.dig(e, "$metadata", "timestamp")
    if not isinstance(ts, (int, float)) or isinstance(ts, bool) or not math.isfinite(ts) or ts < 0:
        return None
    return named[0], ts, j["msg"], j


def after_cause(j):
    reason = base.typed(TOKEN, j.get("reason"))
    return reason or ("timeout" if j.get("code") == "timeout" else "no_account")


def after_made(msg, j):
    """Whether the line says the team has a machine: never one that only says a create was asked for or refused."""
    if msg == "workspace_machine.ensure":
        return j.get("state") in AFTER_ALIVE
    if msg == "platform machine call":
        return j.get("op") == "create" and j.get("ok") is True
    return msg == "cloud.spare.claimed"


def ask_rhythm(times):
    """When a team's sorted lines start and end, in how many hours they fall, and the usual wait between two."""
    waits = sorted((b - a) / 1000 for a, b in zip(times, times[1:]))
    return {"first": _utc(times[0], "%Y-%m-%dT%H:%MZ"), "last": _utc(times[-1], "%Y-%m-%dT%H:%MZ"),
            "hours_with_lines": len({_utc(t, "%Y-%m-%dT%H") for t in times}),
            "hours_of_day": len({_utc(t, "%H") for t in times}),
            "wait_s_p10_p50_p90": [round(waits[int(q * (len(waits) - 1))]) for q in (0.1, 0.5, 0.9)] if waits else []}


def after_rows(by_needle, now):
    """(header, rows): per cause and first day, how many teams had a machine before, and when they had one after, with
    what placement chose after each line; the lines and teams of each hour; and how the teams with most lines ask. No
    id leaves: a team is only ever a member of a counted set, or a rank. `reads_cut` stands beside every `never`: with
    a read that was cut, a machine may have been missed."""
    failed, made, seen, placed, unread = {}, {}, {}, {}, 0
    hours, known = {}, set()
    for events, _, _ in by_needle.values():
        for e in events:
            eid = base.dig(e, "$metadata", "id")
            if isinstance(eid, str):
                # Adjacent chunks may both return an event on their shared edge: count it once.
                if eid in known:
                    continue
                known.add(eid)
            got = after_event(e)
            if got is None:
                unread += 1
                continue
            team, ts, msg, j = got
            if msg == AFTER_FAILED:
                cause = after_cause(j)
                failed.setdefault((cause, team), []).append(ts)
                hour = hours.setdefault((_utc(ts, "%Y-%m-%dT%HZ"), cause), [0, set()])
                hour[0] += 1
                hour[1].add(team)
            elif msg == AFTER_PLACED:
                placed.setdefault(team, []).append((ts, base.typed(TOKEN, j.get("chosen")) or "none"))
            elif msg in AFTER_SEEN:
                seen.setdefault(team, []).append(ts)
            elif after_made(msg, j):
                made.setdefault(team, []).append(ts)
    cut = sum(v[2] for v in by_needle.values())
    out, ends = {}, {}
    for (cause, team), times in failed.items():
        first = min(times)
        later = min((t for t in made.get(team, ()) if t >= first), default=None)
        if later is not None:
            wait = later - first
            end = "within_10_min" if wait <= AFTER_SOON_MS else "within_a_day" if wait <= AFTER_DAY_MS else "later"
        elif any(t >= first for t in seen.get(team, ())):
            end = "had_one_paused_later"
        else:
            # A team first refused less than a day ago has not had its day yet: never is said only after one.
            end = "never" if now - first > AFTER_DAY_MS else "not_yet"
        ends[(cause, team)] = end
        row = out.setdefault((_utc(first, "%Y-%m-%d"), cause),
                             {"teams": 0, "lines": 0, "had_one_before": 0, "tried_once": 0, "reads_cut": cut,
                              "placed": {}})
        row["teams"] += 1
        row["lines"] += len(times)
        row["had_one_before"] += any(t < first for t in (*made.get(team, ()), *seen.get(team, ())))
        row["tried_once"] += len(times) == 1
        row[end] = row.get(end, 0) + 1
        for t in times:
            chosen = min(((at, c) for at, c in placed.get(team, ()) if 0 <= at - t <= AFTER_PLACED_MS),
                         default=(0, "no_placement"))[1]
            row["placed"][chosen] = row["placed"].get(chosen, 0) + 1
    busiest = []
    for (cause, team), times in sorted(failed.items(), key=lambda kv: -len(kv[1]))[:AFTER_BUSIEST]:
        busiest.append({"cause": cause, "lines": len(times), **ask_rhythm(sorted(times)), "end": ends[(cause, team)]})
    causes = {}
    for cause, team in failed:
        causes[cause] = causes.get(cause, 0) + 1
    head = {"teams": len({team for _, team in failed}), "teams_by_cause": causes, "reads_cut": cut,
            "lines_without_one_team": unread, "busiest": busiest,
            "by_hour": [{"hour": h, "cause": c, "lines": n, "teams": len(t)} for (h, c), (n, t) in sorted(hours.items())]}
    return head, [{"first_day": d, "cause": c, **row} for (d, c), row in sorted(out.items())]


def _utc(ms, shape):
    return datetime.datetime.fromtimestamp(ms / 1000, datetime.timezone.utc).strftime(shape)


CAUSE = "cause"
# `cause`: why cmux-api gives a personal team no VM account, from its own line (backend/apps/api/src
# team-vm-api-personal.ts). cmux-api-prod-logs.py reads that line only for a team id the caller holds, and
# cmux-platform's line for the same refusal has one word, `other`, for several of these. Numbers only, like `after`.
CAUSE_MSG = "personal vm api tenant not ready"
CAUSE_SERVICE = {"cmux-platform-production": "cmux-api", "cmux-platform-staging": "cmux-api-staging"}
# The line's `reason` is a sentence, some with a number or an error's text behind it: each start maps to one word, and
# any other sentence is `unlisted`, never printed.
CAUSE_WORDS = (
    ("no personal owner", "no_personal_owner"),
    ("owner's Stack user missing or mismatched", "stack_user_mismatch"),
    ("ledger unreadable", "ledger_unreadable"),
    ("ledger names another owner or project", "ledger_other_owner"),
    ("no Stack server key", "no_server_key"),
    ("no intent and not asked to create", "not_asked"),
    # Said once the account exists (team-do.ts vmApiTenant), about cmux's own team record and the sign-in provider's.
    ("no personal team record", "no_team_record"),
    ("team is deleted", "team_deleted"),
    ("team has no member", "record_no_member"),
    ("team has more than one member", "record_more_members"),
    ("team's one member is not its owner", "record_not_owner"),
    ("Stack team is this team", "stack_team_is_this"),
    ("Stack team is deleted", "stack_team_deleted"),
    ("Stack team's mirror is invalid", "stack_mirror_invalid"),
    ("Stack team's marker does not match", "marker_mismatch"),
    ("owner changed", "owner_changed"),
    ("sent create not found yet", "create_not_found_yet"),
    ("backing off after a failed create", "backing_off"),
    ("prepared, waiting for an explicit create", "prepared"),
    ("Stack create failed", "create_failed"),
    ("Stack call failed", "call_failed"),
)
CAUSE_MEMBERS = re.compile(r"Stack team has (\d+) members, not only the owner")
CAUSE_COPIES = re.compile(r"\d+ Stack teams carry this marker")


def cause_word(j):
    """The line's reason as one fixed word, with the failed Stack call's name and status when it has one."""
    reason = j.get("reason") if isinstance(j.get("reason"), str) else ""
    members = CAUSE_MEMBERS.fullmatch(reason)
    if members:
        # One member that is not the owner reads as `other_member`: the owner left, or was replaced.
        return {"0": "no_members", "1": "other_member"}.get(members.group(1), "more_members")
    if CAUSE_COPIES.fullmatch(reason):
        return "marker_twice"
    word = next((w for start, w in CAUSE_WORDS if reason.startswith(start)), "unlisted")
    failure = j.get("stack") if isinstance(j.get("stack"), dict) else {}
    if failure.get("call") in ("find", "create", "join", "members"):
        word += f".{failure['call']}"
        status = failure.get("status")
        if isinstance(status, int) and not isinstance(status, bool) and 100 <= status <= 599:
            word += f".{status}"
    return word


def cause_rows(by_needle):
    """(header, rows): lines and teams by cause and day, and the teams with most lines by rank: which causes, since
    when, and how often. No id leaves."""
    days, teams, unread, known = {}, {}, 0, set()
    for events, _, _ in by_needle.values():
        for e in events:
            eid = base.dig(e, "$metadata", "id")
            if isinstance(eid, str):
                if eid in known:
                    continue
                known.add(eid)
            got = after_event(e)
            if got is None or got[2] != CAUSE_MSG:
                unread += 1
                continue
            team, ts, _, j = got
            word = cause_word(j)
            status = j["status"] if j.get("status") in ("pending", "unavailable") else "?"
            row = days.setdefault((_utc(ts, "%Y-%m-%d"), word, status), [0, set()])
            row[0] += 1
            row[1].add(team)
            teams.setdefault(team, []).append((ts, word))
    busiest = []
    for lines in sorted(teams.values(), key=len, reverse=True)[:AFTER_BUSIEST]:
        lines = sorted(lines)
        by = {}
        for ts, word in lines:
            by.setdefault(word, []).append(ts)
        busiest.append({"lines": len(lines), **ask_rhythm([ts for ts, _ in lines]),
                        "causes": [{"cause": w, "lines": len(t), "first": _utc(min(t), "%Y-%m-%dT%H:%MZ"),
                                    "last": _utc(max(t), "%Y-%m-%dT%H:%MZ")} for w, t in by.items()]})
    head = {"teams": len(teams), "lines_unread": unread, "reads_cut": sum(v[2] for v in by_needle.values()),
            "busiest": busiest}
    return head, [{"day": d, "cause": w, "status": st, "lines": n, "teams": len(t)}
                  for (d, w, st), (n, t) in sorted(days.items())]


TAKEN = "taken"
# `taken`: how soon a spare a chat took is paused again, by the hour it was taken. Its person's first message comes in
# these minutes, so a pause in them is one that person may wait for.
TAKEN_MSG = "machines.spare.claim"
TAKEN_PAUSED = "cloud.machine.pausing_told"
TAKEN_SOON_MS, TAKEN_LATE_MS = 10 * 60_000, 15 * 60_000


def taken_rows(by_needle, now):
    """(header, rows): per hour, the spares taken, how many of them were paused within 10 and within 15 minutes, and how
    many were taken too recently to say. A machine counts once, from when it was first taken."""
    taken, paused, teams = {}, {}, set()
    for needle, (events, _, _) in by_needle.items():
        for e in events:
            got, vm = after_event(e), identity_values(e, ID_KEYS["vm"])
            if got is None or got[2] != needle or not vm or any(v != vm[0] for v in vm) or not isinstance(vm[0], str):
                continue
            team, ts, _, _ = got
            if needle == TAKEN_MSG:
                taken[vm[0]] = min(taken.get(vm[0], ts), ts)
                teams.add(team)
            else:
                paused.setdefault(vm[0], []).append(ts)
    hours = {}
    for machine, ts in taken.items():
        row = hours.setdefault(_utc(ts, "%Y-%m-%dT%HZ"), {"taken": 0, "paused_10m": 0, "paused_15m": 0, "too_recent": 0})
        row["taken"] += 1
        wait = min((p - ts for p in paused.get(machine, ()) if p >= ts), default=None)
        row["paused_10m"] += wait is not None and wait <= TAKEN_SOON_MS
        row["paused_15m"] += wait is not None and wait <= TAKEN_LATE_MS
        row["too_recent"] += (wait is None or wait > TAKEN_LATE_MS) and now - ts < TAKEN_LATE_MS
    head = {"taken": len(taken), "teams": len(teams), "reads_cut": sum(v[2] for v in by_needle.values())}
    return head, [{"hour": h, **row} for h, row in sorted(hours.items())]


GAPS = "gaps"
# `gaps`: each machine's pauses and wakes over whole days, for the RFD 0017 pause-policy replay (Leo, 2026-12-04: "say
# like some sort of exponential or whtaever good timing heuristics for how paused and how resumed things go"). Each
# machine is a row named only by its index in the run; its events are seconds since the previous one and a one-letter
# kind, so no id, team or clock time leaves the run with a machine; totals over all machines
# come per hour since the start (`by_hour`), to set a change in how machines pause and wake beside a deploy. A wake with `paused_for_ms` uses that logged pause duration even
# when failed starts were interleaved. The needles are fixed: every pause (CloudCore tells its pausing notice before
# each pause call), each wake the platform logs with the machine, a person's first reply after a start, and the
# provider's failed start calls (a capacity refusal is one).
GAP_KINDS = {
    "cloud.machine.pausing_told": "p",
    "cloud.machine.woken_behind_ledger": "i",
    "cloud.machine.ledger_wake": "l",
    "cloud.machine.exec_wake": "e",
    "cloud.parked_wake": "k",
    "cloud.parked_wake_failed": "K",
    "cloud.start.first_reply": "s",
    "cloud.machine.person_pause_rewoken": "r",
    "cloud provider call failed": "f",
}
# What made a machine (`cloud.create.trace`'s kind), read beside the events above: a spare nobody has yet, or a person's.
GAP_MADE = "cloud.create.trace"
# Why the platform paused a machine a packet then woke (cmux-platform Cloud.ts IdlePauseReason): fixed words.
PAUSE_REASONS = frozenset({"idle", "no_report", "room", "turn_sleep", "spend_cap", "pool", "lease"})
GAPS_EVENTS_PER_ROW = 2500
CAPACITY_TEXT = re.compile(
    r"capacity|HTTP\s+429|QueueFull|queue[ _-]*full|no[ _-]+room|provider[._ -]+unavailable|"
    r"startVm\s+\(\s*no response\s*\)", re.IGNORECASE)


def gap_event(e, needle):
    """(machine id, ms, kind, pause_ms) of one event, or None when it is ambiguous or malformed."""
    j = base.console_line(e)
    if not isinstance(j, dict) or j.get("msg") != needle:
        return None
    machine_values = identity_values(e, ID_KEYS["vm"])
    if (not machine_values or any(value != machine_values[0] for value in machine_values[1:]) or
            not isinstance(machine_values[0], str) or id_kind(machine_values[0]) != "vm"):
        return None
    machine = machine_values[0]
    ts = base.dig(e, "timestamp")
    if ts is None:
        ts = base.dig(e, "$metadata", "timestamp")
    if (not isinstance(ts, (int, float)) or isinstance(ts, bool) or not math.isfinite(ts) or ts < 0):
        return None
    kind = GAP_KINDS[needle]
    pause_ms = None
    if kind == "f":
        if j.get("op") != "start":
            return None
        # A capacity refusal is `F` (cmux-vm's 429, a full create queue, no room, or a start the provider did not
        # answer: production 2026-11-27..12-04 logged these as cloud.provider.unavailable with that text); any other
        # failed start call is `f`.
        code, error = j.get("code"), j.get("error")
        text = f"{code if isinstance(code, str) else ''} {error if isinstance(error, str) else ''}"
        kind = "F" if CAPACITY_TEXT.search(text) else "f"
    elif kind in ("i", "l", "e", "k") and j.get("ok") is False:
        kind = kind.upper()
    if kind == "i":
        value = j.get("paused_for_ms")
        if (isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) and value >= 0):
            pause_ms = int(value)
    return machine, int(ts), kind, pause_ms


# Who heard a machine's pausing notice (`pausing_told`'s `by`, cmux-platform WokenSource.ts clientKindOf): fixed words.
TOLD_KINDS = frozenset({"mac", "ios", "web", "cli", "daemon", "session"})
# A machine paused this often in one hour, at least half of its pauses ended by the same kind of wake, is in a loop.
GAP_LOOP_PAUSES = 10
GAP_CREST_MACHINES = 5
HOUR_MS = 3_600_000


def gap_pause_failed(e, needle):
    """True for a line of the provider's failed pause call; the machine's own events leave it out."""
    line = base.console_line(e)
    ts = base.dig(e, "timestamp")
    return (needle == "cloud provider call failed" and isinstance(line, dict) and line.get("msg") == needle
            and line.get("op") == "pause" and isinstance(ts, (int, float)) and not isinstance(ts, bool)
            and math.isfinite(ts) and ts >= 0)


def gap_told(e):
    """The client kinds that heard one pause, `none` when nobody did; empty when the line does not say."""
    line = base.console_line(e) or {}
    by = line.get("by")
    if not isinstance(by, dict):
        # Workers Logs hands a line back without its empty objects, so the pause nobody heard has no `by` (all 28,710
        # pauses of one day, 2026-12-25): the line's own count of sockets says which it was.
        sockets = line.get("sockets")
        if not isinstance(sockets, int) or isinstance(sockets, bool):
            return set()
        return {"other"} if sockets > 0 else {"none"}
    heard = {k if k in TOLD_KINDS else "other" for k, n in by.items()
             if isinstance(n, int) and not isinstance(n, bool) and n > 0}
    return heard or {"none"}


def gap_made(e):
    """(machine id, ms, what made it) of a create's trace, or None."""
    j = base.console_line(e)
    ids = identity_values(e, ID_KEYS["vm"])
    if (not isinstance(j, dict) or j.get("msg") != GAP_MADE or not ids or any(v != ids[0] for v in ids[1:])
            or not isinstance(ids[0], str) or id_kind(ids[0]) != "vm"):
        return None
    ts, kind = base.dig(e, "timestamp"), j.get("kind")
    if not isinstance(ts, (int, float)) or isinstance(ts, bool) or not math.isfinite(ts) or ts < 0:
        return None
    return ids[0], int(ts), kind if isinstance(kind, str) and kind in CREATE_KINDS else "other"


def gap_awake(evs, frm):
    """(seconds each packet or put-back wake kept the machine awake, those seconds by hour) as {kind: [s]} and
    {(hour, kind): s}. A machine not paused again in the run counts nowhere: nothing says when it stopped."""
    lengths, by_hour, since = {}, {}, None
    for ts, kind, _ in sorted(evs, key=lambda e: e[0]):
        if kind == "p":
            if since and since[1] in "ir":
                a, woke = since
                lengths.setdefault(woke, []).append((a, (ts - a) / 1000))
                while a < ts:
                    hour = (a - frm) // HOUR_MS
                    end = min(ts, frm + (hour + 1) * HOUR_MS)
                    by_hour[hour, woke] = by_hour.get((hour, woke), 0) + (end - a) / 1000
                    a = end
            since = None
        elif kind in "ilekr" and since is None:
            since = (ts, kind)
    return lengths, by_hour


# The awake time nobody asked for that cmux-platform leaves free, per machine and day from its first such wake
# (UnusedWake.ts UNUSED_WAKE_FREE_MS, UNUSED_WAKE_WINDOW_MS).
UNASKED_FREE_MS = HOUR_MS
UNASKED_WINDOW_MS = 24 * HOUR_MS
# A person's create or chat took a spare: from here on it is theirs (CloudDO.ts).
GAP_CLAIMED = "cloud.spare.claimed"
GAP_WHOSE = (GAP_MADE, GAP_CLAIMED)


def gap_whose(by_needle):
    """{machine: (what made it, when a person took it)} from the creates' traces and the claims."""
    made, claimed = {}, {}
    for e in by_needle.get(GAP_MADE, ((), 0, 0))[0]:
        fact = gap_made(e)
        if fact:
            made[fact[0]] = min(made.get(fact[0], fact[1:]), fact[1:])
    for e in by_needle.get(GAP_CLAIMED, ((), 0, 0))[0]:
        ids, ts, j = identity_values(e, ID_KEYS["vm"]), base.dig(e, "timestamp"), base.console_line(e)
        if (ids and all(v == ids[0] for v in ids) and isinstance(ids[0], str) and isinstance(ts, (int, float))
                and isinstance(j, dict) and j.get("msg") == GAP_CLAIMED):
            claimed[ids[0]] = min(claimed.get(ids[0], ts), ts)
    return {m: (made[m][1] if m in made else None, claimed.get(m)) for m in made.keys() | claimed.keys()}


def gap_unasked(by_needle, whose=None):
    """What wakes nobody asked for come to, by UTC day and whose machine it was then, none of them named: `person` (made
    for one, or a spare one had taken), `spare` (nobody's yet: billed to nobody) or `unclear` (no line of the days read
    says, or a chat's spare, whose taking has no line). How many machines, the minutes they ran until a pause or a
    person's wake, claim or reply; and beyond the free hour how many machines, of how many teams, and how many minutes.
    The hour runs as billing counts it: a day from the first wake, and a spare's use of it stays with the machine.
    Too high where a person used the machine without a line of these. A machine not paused again in the run counts
    nowhere."""
    timelines, team_of = {}, {}
    for needle, (events, _, _) in by_needle.items():
        for e in events:
            g = gap_event(e, needle) if needle in GAP_KINDS else None
            if g is None:
                continue
            timelines.setdefault(g[0], {})[base.dig(e, "$metadata", "id") or len(timelines)] = (g[1], g[2])
            for team in identity_values(e, ID_KEYS["team"]) or ():
                if isinstance(team, str):
                    team_of[g[0]] = team
    days = {}

    def add(what, whom, machine, a, b):
        while a < b:
            day = a // 86_400_000
            end = min(b, (day + 1) * 86_400_000)
            sums = days.setdefault((day, whom), {"awake": {}, "over": {}})[what]
            sums[machine] = sums.get(machine, 0) + end - a
            a = end
    for machine, evs in timelines.items():
        made, claimed = (whose or {}).get(machine, (None, None))
        since, person, window, used = None, False, None, 0
        for ts, kind in sorted([*evs.values(), *([(claimed, "c")] if claimed is not None else [])]):
            if kind == "i":
                since = ts if since is None and not person else since
            elif kind in "pleksc":
                if since is not None and since < ts:
                    whom = ("person" if (claimed is not None and claimed <= since) or made not in (None, "spare", "chat_spare", "other")
                            else "spare" if made == "spare" or claimed is not None else "unclear")
                    if window is None or since - window >= UNASKED_WINDOW_MS:
                        window, used = since, 0
                    paid = min(ts, since + UNASKED_FREE_MS - used)
                    used += paid - since
                    add("awake", whom, machine, since, ts)
                    add("over", whom, machine, paid, ts)
                since, person = None, kind != "p"
    return [{"day": datetime.datetime.fromtimestamp(day * 86_400, datetime.timezone.utc).strftime("%Y-%m-%d"),
             "whose": whom, "machines": len(v["awake"]), "awake_min": round(sum(v["awake"].values()) / 60_000),
             "over_machines": len(v["over"]), "over_teams": len({team_of.get(m, m) for m in v["over"]}),
             "over_min": round(sum(v["over"].values()) / 60_000)} for (day, whom), v in sorted(days.items())]


def gap_hours(timelines, frm, pause_failed=()):
    """Totals per hour since `frm` over all machines, none of them named. `loop` counts the machines an inbound packet
    woke again and again, `person_loop` those whose person's pause had to be put back again and again. `inbound_awake_s`
    is the time machines ran in that hour because a packet woke them, `inbound_awake_p50_s` how long one such wake kept
    its machine running, `pause_failed` the provider's failed pause calls. `crest` follows the machines that loop in the
    run's worst hour through every other hour: what the same packets did to them before."""
    hours, awake, stays = {}, {}, {}
    for machine, evs in timelines.items():
        for ts, kind, _ in evs:
            if ts >= frm:
                kinds = hours.setdefault((ts - frm) // HOUR_MS, {}).setdefault(machine, {})
                kinds[kind] = kinds.get(kind, 0) + 1
        lengths, by_hour = gap_awake([e for e in evs if e[0] >= frm], frm)
        for a, s in lengths.get("i", ()):
            stays.setdefault((a - frm) // HOUR_MS, []).append(s)
        for (hour, kind), s in by_hour.items():
            awake.setdefault((hour, kind), {})[machine] = s
    failed = {}
    for ts in pause_failed:
        if ts >= frm:
            failed[(ts - frm) // HOUR_MS] = failed.get((ts - frm) // HOUR_MS, 0) + 1
    out, looping = [], {}
    for hour in sorted(set(hours) | set(failed) | {h for h, _ in awake}):
        machines = hours.get(hour, {})
        row = {"hour": hour, "machines": len(machines), "pauses": 0, "inbound": 0, "rewoken": 0, "failed": 0,
               "pause_failed": failed.get(hour, 0),
               "inbound_awake_s": round(sum(awake.get((hour, "i"), {}).values())),
               "inbound_awake_p50_s": round(statistics.median(stays[hour])) if hour in stays else None,
               "rewoken_awake_s": round(sum(awake.get((hour, "r"), {}).values())),
               "loop": 0, "loop_pauses": 0, "person_loop": 0, "person_loop_pauses": 0}
        for machine, kinds in machines.items():
            pauses, inbound, rewoken = (kinds.get(k, 0) for k in ("p", "i", "r"))
            row["pauses"] += pauses
            row["inbound"] += inbound
            row["rewoken"] += rewoken
            row["failed"] += sum(n for k, n in kinds.items() if k == "f" or k.isupper())
            if pauses < GAP_LOOP_PAUSES:
                continue
            loop = "loop" if 2 * inbound >= pauses else "person_loop" if 2 * rewoken >= pauses else None
            if loop:
                row[loop] += 1
                row[f"{loop}_pauses"] += pauses
            if loop == "loop":
                looping.setdefault(hour, set()).add(machine)
        out.append(row)
    crest = max(looping.values(), key=len, default=set())
    # Fewer machines would tell the hours of single ones.
    if len(crest) >= GAP_CREST_MACHINES:
        for row in out:
            seen = {m: k for m, k in hours.get(row["hour"], {}).items() if m in crest}
            row["crest"] = {
                "machines": len(seen), "pauses": sum(k.get("p", 0) for k in seen.values()),
                "inbound": sum(k.get("i", 0) for k in seen.values()),
                "inbound_awake_s": round(sum(s for m, s in awake.get((row["hour"], "i"), {}).items() if m in crest)),
                "loop": len(crest & looping.get(row["hour"], set()))}
    return out


def gap_rows(by_needle, frm=0):
    """(per-needle counts, rows, totals per hour since `frm`). A row is one machine's events in time order, as
    `<seconds since previous><kind>` tokens, how many of its pauses each kind of client heard (`told`), what made it
    (`made`, absent when that was before the run) and why it was paused before each packet that woke it (`why`)."""
    per, seen, timelines, told, pause_failed, made, why = {}, set(), {}, {}, [], {}, {}
    for needle, (events, reads, cut) in by_needle.items():
        kept = 0
        for e in events:
            eid = base.dig(e, "$metadata", "id")
            if isinstance(eid, str):
                if eid in seen:
                    continue
                seen.add(eid)
            if needle == GAP_MADE:
                fact = gap_made(e)
                if fact:
                    kept += 1
                    # A create tried again keeps its first kind: a spare claimed meanwhile was still made as one.
                    made[fact[0]] = min(made.get(fact[0], fact[1:]), fact[1:])
                continue
            g = gap_event(e, needle)
            if g is None and gap_pause_failed(e, needle):
                pause_failed.append(int(e["timestamp"]))
            if g is None:
                continue
            kept += 1
            timelines.setdefault(g[0], []).append((g[1], g[2], g[3]))
            if g[2] == "i":
                reason = (base.console_line(e) or {}).get("pause_reason")
                reason = reason if isinstance(reason, str) and reason in PAUSE_REASONS else "other"
                counts = why.setdefault(g[0], {})
                counts[reason] = counts.get(reason, 0) + 1
            if g[2] == "p":
                heard = told.setdefault(g[0], {})
                for k in gap_told(e):
                    heard[k] = heard.get(k, 0) + 1
        per[needle] = {"events": kept, "reads": reads, "chunks_cut": cut}
    rows = []
    for index, (machine, evs) in enumerate(sorted(timelines.items(), key=lambda kv: min(t for t, _, _ in kv[1]))):
        evs.sort()
        prev, toks = evs[0][0], []
        for t, k, pause_ms in evs:
            delta = pause_ms if pause_ms is not None else t - prev
            toks.append(f"{delta // 1000}{k}")
            prev = t
        for part in range(0, len(toks), GAPS_EVENTS_PER_ROW):
            rows.append({"m": index, "part": part // GAPS_EVENTS_PER_ROW, "e": " ".join(toks[part:part + GAPS_EVENTS_PER_ROW])})
            if part == 0 and told.get(machine):
                rows[-1]["told"] = dict(sorted(told[machine].items()))
            if part == 0 and machine in made:
                rows[-1]["made"] = made[machine][1]
            if part == 0 and machine in why:
                rows[-1]["why"] = dict(sorted(why[machine].items()))
    return per, rows, gap_hours(timelines, frm, pause_failed)


class TooSlow(Exception):
    """Cloudflare gave up on one query (HTTP 502, 503 or 504): too much for one read, or a bad moment."""


# How many minutes one query waits for the rate limit before the read gives up. The job itself ends after 45.
RATE_LIMIT_MINUTES = 15


def query(token, service, frm, to, offset=None, needle=None):
    body = {"queryId": f"cmux-platform-prod-logs-{int(time.time())}", "timeframe": {"from": frm, "to": to},
            "view": "events", "limit": 1000,
            "parameters": {"filters": [{"key": "$metadata.service", "operation": "eq", "type": "string", "value": service}]}}
    if needle:
        # The id itself, matched server-side: a service-only read of a busy hour fills PAGES pages with other
        # ids' lines and never reaches this one's (hq#13055, hq#13057: 20000 scanned, 0 in window).
        body["parameters"]["needle"] = {"value": needle, "isRegex": False, "matchCase": True}
    if offset:
        body["offset"] = offset
    req = urllib.request.Request(
        f"https://api.cloudflare.com/client/v4/accounts/{base.ACCOUNT}/workers/observability/telemetry/query",
        data=json.dumps(body).encode(), method="POST",
        headers={"authorization": f"Bearer {token}", "content-type": "application/json",
                 "user-agent": "cmux-platform-prod-logs/1"})
    # A 7-day count is dozens of queries in a row and ran into the API's rate limit after 18 s (cmux run 51826429397).
    # Every read shares the limit, so another run can hold it for minutes. The answer says how long to wait, but often
    # only seconds: 17 such waits were over after four minutes, and the count lost all it had read (run 51942040892).
    # So it goes on until RATE_LIMIT_MINUTES have been waited, a minute at a time or longer if told so.
    waited = 0
    for least in itertools.chain((15, 30), itertools.repeat(60)):
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            if e.code in (502, 503, 504):
                raise TooSlow(f"telemetry query refused: HTTP {e.code}") from None
            if e.code != 429 or waited >= RATE_LIMIT_MINUTES * 60:
                # The refusal body is not printed: only the status.
                sys.exit(f"telemetry query refused: HTTP {e.code}")
            said = (e.headers.get("retry-after") or "").strip()
            told = min(int(said), 300) if said.isdigit() else least
            # Only the first refusal's word may be shorter than ours.
            wait = told if least == 15 else max(told, least)
            time.sleep(wait)
            waited += wait


def fetch(token, service, frm, to, needle, splits=False):
    """(events, complete): up to PAGES pages of the window's events for one query needle. `splits`: the caller reads a
    period again in halves when it is not complete, so one Cloudflare gave up on counts as that. Any other read ends."""
    events, offset, pages = [], None, 0
    while pages < PAGES:
        try:
            answer = query(token, service, frm, to, offset, needle=needle)
        except TooSlow as e:
            if not splits:
                sys.exit(str(e))
            time.sleep(TOO_SLOW_WAIT_S)
            return [], False
        got = base.dig(answer, "result", "events", "events") or []
        events += got
        pages += 1
        if len(got) < 1000:
            return events, True
        offset = base.dig(got[-1], "$metadata", "id")
        if not offset:
            return events, True
    return events, False


def main():
    if os.environ.get("GITHUB_EVENT_NAME") not in (None, "workflow_dispatch"):
        sys.exit("logs: only workflow_dispatch may query")
    ap = argparse.ArgumentParser()
    ap.add_argument("--from", dest="frm", default="", help="UTC start, e.g. 2026-11-11T13:20:00Z")
    ap.add_argument("--minutes", type=int, default=30)
    ap.add_argument("--days", type=int, default=None, help="count only: days to walk from --from (1-7)")
    ap.add_argument("--from-event", default="", help="read inputs.service, inputs.id and inputs.needles from this event file")
    ap.add_argument("--service", default=None)
    ap.add_argument("--id", dest="ident", default=None)
    ap.add_argument("--needles", default=None)
    ap.add_argument("--without-teams", default=None)
    args = ap.parse_args()

    def given(value, key):
        if value is not None:
            return value
        return base.event_input(args.from_event, key) if args.from_event else ""

    service = given(args.service, "service")
    if service not in SERVICES:
        sys.exit("service: one of " + ", ".join(SERVICES))
    ident = given(args.ident, "id")
    team_of = TEAM_OF.fullmatch(ident) if isinstance(ident, str) else None
    resolve_from = team_of.group(1) if team_of else None
    needles = [n.strip() for n in given(args.needles, "needles").split(",") if n.strip()]
    if not needles:
        sys.exit("needles: at least one search term is required")
    if any(not base.NEEDLE_OK.match(n) for n in needles):
        sys.exit("needles: each 3-80 chars of letters, digits, _ . / : - and space")
    without = without_teams(given(args.without_teams, "without_teams"))
    if without and ident not in (GAPS, COUNT, AFTER, CAUSE, TAKEN):
        sys.exit("without_teams: only for `count`, `gaps`, `after`, `cause` and `taken`")
    if ident == TAKEN:
        if service in VM_SERVICES:
            sys.exit("id: `taken` reads cmux-platform's own lines")
        if needles != [TAKEN]:
            sys.exit("needles: `taken` requires the fixed literal `taken`")
        return count_main(args, service, [], without=without, taken=True)
    if ident == CAUSE:
        if service not in CAUSE_SERVICE:
            sys.exit("id: `cause` reads the cmux-api beside cmux-platform-production or cmux-platform-staging")
        if needles != [CAUSE]:
            sys.exit("needles: `cause` requires the fixed literal `cause`")
        return count_main(args, service, [], without=without, cause=True)
    if ident == AFTER:
        if service in VM_SERVICES:
            sys.exit("id: `after` reads cmux-platform's own lines")
        if needles != [AFTER]:
            sys.exit("needles: `after` requires the fixed literal `after`")
        return count_main(args, service, [], without=without, after=True)
    if ident == GAPS:
        if service in VM_SERVICES:
            sys.exit("id: `gaps` reads cmux-platform's own lines")
        if needles != [GAPS]:
            sys.exit("needles: `gaps` requires the fixed literal `gaps`")
        return count_main(args, service, [], gaps=True, without=without)
    kind = WINDOW if ident == WINDOW else COUNT if ident == COUNT else "team" if team_of else id_kind(ident)
    if service in VM_SERVICES and kind not in (WINDOW, COUNT):
        sys.exit("id: cmux-vm's lines name no machine or team; read it with `window` or `count`")
    if kind is None:
        sys.exit("id: an exact vm_, m_ or team_ id, team_of:vm_..., `window` or `count`, is required")
    if kind == COUNT:
        if len(needles) > COUNT_NEEDLES_MAX or not all(count_needle_ok(n) for n in needles):
            sys.exit(f"needles: a count takes 1-{COUNT_NEEDLES_MAX} of the reader's own msg literals")
        return count_main(args, service, needles, without=without)
    if not args.frm:
        sys.exit("logs: --from is required")
    start = datetime.datetime.strptime(args.frm, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    minutes = max(1, min(60, args.minutes))
    frm = int(start.timestamp() * 1000)
    to = frm + minutes * 60_000
    private_token = base.private_destination()
    token = sys.stdin.readline().strip()
    resolved = {}
    fetched = None
    if resolve_from:
        fetched = fetch(token, service, frm, to, resolve_from)
        teams = machine_teams(fetched[0], resolve_from)
        if len(teams) == 1:
            ident, fetched = teams.pop(), None
            resolved = {"team_of": base.tag(resolve_from)}
        else:
            # The machine's lines name no one team in this window: publish them as the vm read the old refusal told the
            # caller to rerun by hand (run 46216484085, 2026-11-29, a 1-minute window named 0 teams and failed the run,
            # which NOW then listed as a base red). The private header says how many teams were named.
            ident, kind = resolve_from, "vm"
            resolved = {"team_of": base.tag(resolve_from), "team_of_teams": len(teams)}
            print(f"id: the machine's own lines name {len(teams)} teams in this window, not one; publishing the vm read",
                  file=sys.stderr)
    events, complete = fetched or fetch(token, service, frm, to, window_needle(needles) if kind == WINDOW else ident)
    head, rows = window_totals(events, needles) if kind == WINDOW else publish(events, needles, ident)
    pointer = base.private_upload(private_token, {
        "service": service, "id_kind": kind, "id": WINDOW if kind == WINDOW else base.tag(ident), **resolved,
        "window_utc": [args.frm, minutes], "truncated": not complete, **head}, rows)
    print(json.dumps({"row_count": len(rows), "pointer": pointer}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
