//! remote_term_backend — host-backed `TermRuntimeBackend`(P2 계약의 원격 구현) — P3-e3-2.
//!
//! `app.InProcessTermBackend`의 형제다: 같은 `TermRuntimeBackend` vtable을 구현하되, 로컬 PTY를 소유하는 대신 client
//! RPC로 별도 host(`maru-sessiond`)에 runtime을 띄우고(그래야 GUI가 죽어도 PTY 생존) host가 push하는 화면 stream을
//! `RemoteRuntime`(조립기+원격-backed Surface)으로 조립한다. GUI는 이 backend를 in-process와 **똑같은 계약으로** 다뤄
//! spawn/attach/pump/입력/resize/close 한다 — 그래서 app_session의 spawn 체인·teardown은 backend가 로컬인지 원격인지
//! 모른다(§13 seam, e3-4 배선이 `termBackend()`가 이걸 반환하게 한다).
//!
//! 매핑: spawn→`RemoteRuntime.spawn`(runtime.spawn+attach+첫 snapshot)이 원격-backed Surface를 만들어 반환, pump→
//! `RuntimeEventPump.initRemote`(delta stream을 `DrainSummary`로 소비, e3-1), write_input→`sendInput`, resize→
//! `runtime.resize` RPC, close/remove→host terminate + client-side 회수. handle(u64)↔`RemoteRuntime`를 map으로 잇는다.
//!
//! metadata observation(cwd/title/SSH/foreground process/mode/size)은 host full-state event+fresh barrier로 읽는다.
//! focus/config/prompt command는 `runtime_core_command_v1`로 host reader에 보내며, 일반 key의
//! DECCKM/DECKPAM/kitty mode, DECSET 1003 motion과 selection autoscroll parity도 같은 원격 owner 경계를
//! 사용한다. macOS 전용(client·Surface·app 계약).

const array_repeat = @import("array_repeat");

const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const client_mod = @import("client.zig");
const framing = @import("framing.zig");
const protocol = @import("protocol.zig");
const remote_runtime = @import("remote_runtime.zig");
const notification_delivery = @import("notification_delivery.zig");
const close_authority = @import("remote_close_authority.zig");
const close_contract = @import("remote_close_contract.zig");
const event_pump_contract = @import("remote_event_pump_contract.zig");
const process_seal = @import("process_seal_service.zig");
const pending_event_owner = @import("pending_event_owner.zig");
const core_command_wire = @import("core_command_wire.zig");
const host_pool_mod = @import("host_pool.zig");
const host_adapter_mod = @import("host_adapter.zig");
const client_slot_mod = @import("client_slot.zig");
const shutdown_attempt = @import("shutdown_attempt_authority.zig");
const shutdown_connector = @import("shutdown_admin_connector.zig");
const shutdown_current_admin = @import("shutdown_current_admin.zig");
const client_deadline = @import("client_deadline.zig");
const attach_phase_deadline = @import("attach_phase_deadline.zig");
const catchup_stage_contract = @import("catchup_stage_contract.zig");
const generation_attachment_mod = @import("generation_attachment.zig");
const host_connect = @import("host_connect.zig");
const discovery = @import("discovery.zig");
const host_manifest = @import("host_manifest.zig");
const short_endpoint = @import("short_endpoint.zig");
const reconnect_admission_owner = @import("reconnect_admission_owner.zig");
const reconnect_resident_budget = @import("reconnect_resident_budget.zig");
const reconnect_mutation_seal = @import("reconnect_mutation_seal.zig");
const reconnect_reducer = @import("reconnect_reducer.zig");
const reconnect_worker_owner = @import("reconnect_worker_owner.zig");
const host_reconnect_runtime_ledger = @import("host_reconnect_runtime_ledger.zig");
const host_reconnect_runtime_transaction = @import("host_reconnect_runtime_transaction.zig");
const host_reconnect_window_transaction = @import("host_reconnect_window_transaction.zig");
const term_close_deferral = @import("term_close_deferral.zig");
const user_action_queue = @import("user_action_queue.zig");
const core_command = maru.session.core_command; // §6a 원격 스크롤 명령 라우팅

const Surface = maru.session.Surface;
const term_backend = maru.app.term_runtime_backend;
const TermRuntimeBackend = term_backend.TermRuntimeBackend;
const InputOwnerVTable = maru.app.input_owner.VTable;
const RuntimeHandle = term_backend.RuntimeHandle;
const SpawnParams = term_backend.SpawnParams;
const RuntimeLink = maru.app.RuntimeLink;
const SurfaceRuntime = maru.app.SurfaceRuntime;
const PtyIo = maru.app.runtime.PtyIo;
const runtime_pump = maru.app.runtime_pump;
const RuntimeEventPump = runtime_pump.RuntimeEventPump;
const client_idle_pump_evidence = @import("client_idle_pump_evidence.zig");
const DrainSummary = runtime_pump.DrainSummary;
const CoreCommand = maru.session.core_command.CoreCommand;
const ForegroundProcessName = maru.pty.types.ForegroundProcessName;
const nonblocking_input_chunk: usize = 16 * 1024;
const RemoteRuntime = remote_runtime.RemoteRuntime;
const HostAdapter = host_adapter_mod.HostAdapter;
const AdapterPool = host_pool_mod.HostPool(HostAdapter);
pub const max_remote_backend_runtimes: usize = protocol.max_inventory_runtimes;

fn boundedNotificationLabel(label: []const u8) []const u8 {
    if (!std.unicode.utf8ValidateSlice(label)) return "";
    if (label.len <= notification_delivery.max_display_label_bytes) return label;
    var end = notification_delivery.max_display_label_bytes;
    while (end > 0 and (label[end] & 0xc0) == 0x80) end -= 1;
    return label[0..end];
}

pub const ReconnectDrainResult = enum { idle, started, retry_later, discarded_stale };

pub const DirectReleaseTarget = struct {
    runtime_handle: RuntimeHandle = 0,
    runtime_generation: u64 = 0,
    projection: remote_runtime.DirectReleaseProjection = .{},
};

pub const CloseTransitionTarget = struct {
    runtime_handle: RuntimeHandle = 0,
    runtime_generation: u64 = 0,
    runtime_id: [32]u8 = @as([32]u8, @splat(0)),
    projection: remote_runtime.CloseTransitionProjection = .{},
};

/// AppSession owns Window/topology identity while the backend owns runtime generation and the
/// terminal host-job rows.  The draft deliberately omits runtime_generation so callers cannot
/// manufacture that half of a CR5d binding.
pub const WindowBindingDraft = struct {
    window_addr: u64 = 0,
    app_session_generation: u64 = 0,
    graph_generation: u64 = 0,
    runtime_handle: RuntimeHandle = 0,
    surface_id: u64 = 0,
};

const WindowTransactionProjection = struct {
    summary: host_reconnect_runtime_ledger.TerminalSummary,
    rows: []const host_reconnect_runtime_ledger.RuntimeRow,
    binding_count: usize,
};

const ActualReconnectFixtureData = struct {
    cache_base: []const u8,
    host_id: u128,
    host_adapter_generation: u64,
    connection_generation: u64,
};

const B5TestState = if (builtin.is_test) struct {
    threadlocal var scan_hook: ?*const fn (*RemoteTermBackend) void = null;
    threadlocal var skip_destroy: bool = false;
    threadlocal var event_pump_hook: ?*const fn (RuntimeHandle, *RemoteRuntime) DrainSummary = null;
    threadlocal var app_quit_routing_target_count: usize = 0;
    threadlocal var app_quit_runtime_count_at_terminalize: usize = 0;
    threadlocal var app_quit_runtime_count_at_owner_settlement: usize = 0;
    threadlocal var app_quit_pending_idle_count: usize = 0;
    threadlocal var app_quit_source_zero_count: usize = 0;
    threadlocal var cr4c_publication_drift: bool = false;
    threadlocal var cr5b_before_connect_hook: ?*const fn (*RemoteTermBackend, *const HostReconnectJob) void = null;
    threadlocal var cr5b_before_connect_seen: bool = false;
    threadlocal var cr5b_before_connect_valid: bool = false;
    threadlocal var cr5b_before_connect_row_count: u32 = 0;
    threadlocal var cr5b2b_runtime_commit_count: usize = 0;
    threadlocal var cr5b2b_retired_counts: [3]usize = @splat(0);
    threadlocal var cr5d2_window_hook: ?*const fn (*RemoteTermBackend) anyerror!void = null;
    threadlocal var reconnect_coordinator_hook: ?*const fn (
        *RemoteTermBackend,
        ActualReconnectFixtureData,
    ) anyerror!void = null;
} else struct {};

pub const RemoteBackendSingletonLifecycle = enum(u8) {
    pristine = 0,
    claimed = 1,
    released = 2,
};

pub const RemoteBackendSingletonOwner = struct {
    pid: u32 = 0,
    process_nonce: u64 = 0,
    thread_id: u64 = 0,
    backend_addr: u64 = 0,
    owner_generation: u64 = 0,
    lifecycle_raw: u8 = 0,
    seal: process_seal.CleanupSeal = @as([32]u8, @splat(0)),
};

const HostReconnectJobState = enum(u8) {
    idle = 0,
    connected = 1,
    replacement_published = 2,
    replacement_failed = 3,
    candidate_staged = 4,
    candidate_failed = 5,
    candidate_rejected = 6,
    mutation_sealed = 7,
    controller_evidenced = 8,
    authority_conflict = 9,
    takeover_sent_unknown = 10,
    pre_takeover_failed = 11,
    controller_promoted = 12,
    preparing = 13,
    retirements_prepared = 14,
    shared_replacement_reserved = 15,
    shared_replacement_published = 16,
    runtime_transactions_complete = 17,
    host_failure_complete = 18,
    runtime_transactions_retained = 19,
    candidate_ended = 20,
};

pub const HostReconnectStart = union(enum) {
    connected,
    failed: host_connect.FailureReason,
    busy,
    invalid_authority,
};

pub const HostReconnectFrameProgress = enum(u8) {
    advanced,
    retry_later,
    completed_ready,
    retained_terminal_ready,
};

pub const HostReconnectTerminalKind = enum(u8) { completed, retained_terminal };

const CandidatePrepareFailure = union(enum) {
    rejected_usable,
    confirmed_ended,
    terminal: @import("client_poison.zig").ConnectionReason,
};

fn classifyCandidatePrepareFailure(err: anyerror) CandidatePrepareFailure {
    return switch (err) {
        error.ObserverRuntimeNotFound => .confirmed_ended,
        error.ObserverAttachRejected => .rejected_usable,
        error.OutOfMemory, error.ResourceExhausted => .{ .terminal = .local_resource_exhausted },
        error.DeadlineExceeded => .{ .terminal = .read_timeout },
        error.ObserverAttachProtocolFailed,
        error.ProtocolError,
        error.CapabilityViolation,
        => .{ .terminal = .peer_contract_violation },
        error.ObserverAttachConnectionFailed, error.ConnectionClosed => .{ .terminal = .transport_read_failure },
        else => .{ .terminal = .local_invariant_violation },
    };
}

/// CR4 actual issuer가 만든 fresh Client의 유일한 임시 owner다. Client를 AppSession이나 개별 runtime으로
/// 흘리지 않고 backend의 final address에 붙잡아 두어, 후속 same-adapter replacement가 이 job만 소비하게 한다.
const HostReconnectJob = struct {
    self_addr: u64 = 0,
    backend_addr: u64 = 0,
    backend_generation: u64 = 0,
    pid: u32 = 0,
    process_nonce: u64 = 0,
    thread_id: u64 = 0,
    job_generation: u64 = 0,
    host_id: u128 = 0,
    adapter_addr: u64 = 0,
    adapter_generation: u64 = 0,
    expected_connection_generation: u64 = 0,
    deadline: ?attach_phase_deadline.PhaseDeadline = null,
    client: ?client_mod.Client = null,
    runtime_row_count: u32 = 0,
    runtime_rows: [host_reconnect_runtime_ledger.max_runtime_rows]host_reconnect_runtime_ledger.RuntimeRow = undefined,
    runtime_rows_digest: process_seal.CleanupSeal = @as([32]u8, @splat(0)),
    runtime_cursor: host_reconnect_runtime_transaction.Cursor = .{},
    terminal_summary: ?host_reconnect_runtime_ledger.TerminalSummary = null,
    runtime_handle: RuntimeHandle = 0,
    runtime_addr: u64 = 0,
    runtime_generation: u64 = 0,
    shared_admission: client_slot_mod.PreparedAdmissionClose = .{},
    shared_cleanup: client_slot_mod.PreparedRetirementCleanup = .{},
    replacement: client_slot_mod.PreparedClientReplacement = .{},
    request_nonce: u128 = 0,
    candidate_failure_reason_raw: u8 = 0,
    reconnect: remote_runtime.PreparedReconnect = .{},
    stage: ?*const catchup_stage_contract.PreparedStage = null,
    mutation_digest: process_seal.CleanupSeal = @as([32]u8, @splat(0)),
    controller_generation: u64 = 0,
    state_raw: u8 = @backingInt(HostReconnectJobState.idle),
    seal: process_seal.CleanupSeal = @as([32]u8, @splat(0)),

    fn hashInt(hasher: *std.crypto.hash.sha2.Sha256, comptime T: type, value: T) void {
        var bytes: [@divExact(@typeInfo(T).int.bits, 8)]u8 = undefined;
        std.mem.writeInt(T, &bytes, value, .little);
        hasher.update(&bytes);
    }

    fn clientIdentityDigest(value: *const client_mod.Client) process_seal.CleanupSeal {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hashInt(&hasher, u128, value.host_id);
        hashInt(&hasher, u64, value.upgrade_epoch);
        hashInt(&hasher, u64, value.authority_generation);
        hashInt(&hasher, u16, value.wire_major);
        hashInt(&hasher, u16, value.screen_codec_version);
        hashInt(&hasher, u8, @intFromBool(value.host_manifest_v1));
        hashInt(&hasher, u8, @intFromBool(value.runtime_catchup_barrier_v1));
        hashInt(&hasher, u8, if (value.connection_profile) |profile| @backingInt(profile) else std.math.maxInt(u8));
        const build_id = value.build_id orelse &.{};
        hashInt(&hasher, u64, @intCast(build_id.len));
        hasher.update(build_id);
        hashInt(&hasher, u64, @intCast(value.lifecycle.len));
        hasher.update(value.lifecycle);
        var result: process_seal.CleanupSeal = undefined;
        hasher.final(&result);
        return result;
    }

    fn stageDigest(stage: *const catchup_stage_contract.PreparedStage) process_seal.CleanupSeal {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hashInt(&hasher, u64, @intCast(stage.self_addr));
        hashInt(&hasher, u64, @intCast(stage.attachment_addr));
        hashInt(&hasher, u64, @intCast(stage.client_slot_addr));
        hashInt(&hasher, u64, stage.slot_incarnation);
        hashInt(&hasher, u64, stage.node_incarnation);
        hashInt(&hasher, u64, stage.connection_generation);
        hashInt(&hasher, u64, stage.transport_incarnation);
        hashInt(&hasher, u32, stage.pid);
        hashInt(&hasher, u64, stage.process_nonce);
        hashInt(&hasher, u64, @intCast(stage.owner_thread_id));
        hashInt(&hasher, u64, stage.stream_id);
        hashInt(&hasher, u64, stage.owner_generation);
        hashInt(&hasher, u64, stage.identity.subscription.value);
        hashInt(&hasher, u128, stage.identity.runtime_id);
        hashInt(&hasher, u64, stage.identity.connection.monotonic_id);
        hashInt(&hasher, u64, stage.identity.connection.slot_generation);
        hashInt(&hasher, u128, stage.identity.host_id);
        hashInt(&hasher, u128, stage.identity.request_nonce);
        hashInt(&hasher, u64, stage.snapshot.generation);
        hashInt(&hasher, u64, stage.snapshot.sequence);
        hashInt(&hasher, u64, stage.target.generation);
        hashInt(&hasher, u64, stage.target.sequence);
        hashInt(&hasher, u64, stage.accounting.batches);
        hashInt(&hasher, u64, stage.accounting.encoded_bytes);
        hashInt(&hasher, u64, stage.accounting.decoded_cells);
        hashInt(&hasher, u128, @bitCast(stage.deadline_expires_at_ns));
        hashInt(&hasher, u8, @as(*const u8, @ptrCast(&stage.lifecycle)).*);
        var result: process_seal.CleanupSeal = undefined;
        hasher.final(&result);
        return result;
    }

    fn runtimeSetJobIdentity(self: *const HostReconnectJob) host_reconnect_runtime_ledger.HostJobIdentity {
        return .{
            .job_generation = self.job_generation,
            .host_id = self.host_id,
            .pool_membership_generation = self.adapter_generation,
            .expected_connection_generation = self.expected_connection_generation,
        };
    }

    fn runtimeRowsSlice(self: *const HostReconnectJob) ?[]const host_reconnect_runtime_ledger.RuntimeRow {
        const count = std.math.cast(usize, self.runtime_row_count) orelse return null;
        if (count == 0 or count > self.runtime_rows.len) return null;
        return self.runtime_rows[0..count];
    }

    fn runtimeRowsDigest(rows: []const host_reconnect_runtime_ledger.RuntimeRow) process_seal.CleanupSeal {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hashInt(&hasher, u64, @intCast(rows.len));
        for (rows) |row| {
            hashInt(&hasher, u64, row.identity.job.job_generation);
            hashInt(&hasher, u128, row.identity.job.host_id);
            hashInt(&hasher, u64, row.identity.job.pool_membership_generation);
            hashInt(&hasher, u64, row.identity.job.expected_connection_generation);
            hashInt(&hasher, u64, row.identity.runtime_handle);
            hashInt(&hasher, u64, row.identity.runtime_addr);
            hashInt(&hasher, u64, row.identity.runtime_generation);
            hashInt(&hasher, u128, row.identity.runtime_id);
            hashInt(&hasher, u64, row.identity.shell_generation);
            hashInt(&hasher, u8, row.ledger_raw);
            hashInt(&hasher, u8, row.local_raw);
            hashInt(&hasher, u8, row.mutation_raw);
        }
        var result: process_seal.CleanupSeal = undefined;
        hasher.final(&result);
        return result;
    }

    fn terminalSummaryDigest(
        summary: ?host_reconnect_runtime_ledger.TerminalSummary,
    ) process_seal.CleanupSeal {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hashInt(&hasher, u8, @intFromBool(summary != null));
        if (summary) |value| {
            hashInt(&hasher, u64, value.job_generation);
            hashInt(&hasher, u128, value.host_id);
            hashInt(&hasher, u64, value.pool_membership_generation);
            hashInt(&hasher, u64, value.expected_connection_generation);
            hashInt(&hasher, u32, value.total);
            hashInt(&hasher, u32, value.published_old);
            hashInt(&hasher, u32, value.published_new);
            hashInt(&hasher, u32, value.frozen_unavailable);
            hashInt(&hasher, u32, value.ended);
            hashInt(&hasher, u32, value.retry_reserved);
        }
        var result: process_seal.CleanupSeal = undefined;
        hasher.final(&result);
        return result;
    }

    fn lessRuntimeRow(
        _: void,
        lhs: host_reconnect_runtime_ledger.RuntimeRow,
        rhs: host_reconnect_runtime_ledger.RuntimeRow,
    ) bool {
        return lhs.identity.runtime_handle < rhs.identity.runtime_handle;
    }

    fn stateRawValid(self: *const HostReconnectJob) bool {
        return switch (self.state_raw) {
            @backingInt(HostReconnectJobState.idle),
            @backingInt(HostReconnectJobState.connected),
            @backingInt(HostReconnectJobState.replacement_published),
            @backingInt(HostReconnectJobState.replacement_failed),
            @backingInt(HostReconnectJobState.candidate_staged),
            @backingInt(HostReconnectJobState.candidate_failed),
            @backingInt(HostReconnectJobState.candidate_rejected),
            @backingInt(HostReconnectJobState.candidate_ended),
            @backingInt(HostReconnectJobState.mutation_sealed),
            @backingInt(HostReconnectJobState.controller_evidenced),
            @backingInt(HostReconnectJobState.authority_conflict),
            @backingInt(HostReconnectJobState.takeover_sent_unknown),
            @backingInt(HostReconnectJobState.pre_takeover_failed),
            @backingInt(HostReconnectJobState.controller_promoted),
            @backingInt(HostReconnectJobState.preparing),
            @backingInt(HostReconnectJobState.retirements_prepared),
            @backingInt(HostReconnectJobState.shared_replacement_reserved),
            @backingInt(HostReconnectJobState.shared_replacement_published),
            @backingInt(HostReconnectJobState.runtime_transactions_complete),
            @backingInt(HostReconnectJobState.host_failure_complete),
            @backingInt(HostReconnectJobState.runtime_transactions_retained),
            => true,
            else => false,
        };
    }

    fn pristine(self: *const HostReconnectJob) bool {
        return self.state_raw == @backingInt(HostReconnectJobState.idle) and
            self.self_addr == 0 and self.backend_addr == 0 and self.backend_generation == 0 and
            self.pid == 0 and self.process_nonce == 0 and self.thread_id == 0 and
            self.job_generation == 0 and self.host_id == 0 and self.adapter_addr == 0 and
            self.adapter_generation == 0 and self.expected_connection_generation == 0 and
            self.deadline == null and self.client == null and
            self.runtime_row_count == 0 and std.mem.allEqual(u8, &self.runtime_rows_digest, 0) and
            self.runtime_cursor.pristine() and self.terminal_summary == null and
            self.runtime_handle == 0 and self.runtime_addr == 0 and self.runtime_generation == 0 and
            std.meta.eql(self.shared_admission, client_slot_mod.PreparedAdmissionClose{}) and
            std.meta.eql(self.shared_cleanup, client_slot_mod.PreparedRetirementCleanup{}) and
            std.meta.eql(self.replacement, client_slot_mod.PreparedClientReplacement{}) and
            self.request_nonce == 0 and self.candidate_failure_reason_raw == 0 and
            std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) and
            self.stage == null and
            std.mem.allEqual(u8, &self.mutation_digest, 0) and
            self.controller_generation == 0 and
            std.mem.allEqual(u8, &self.seal, 0);
    }

    fn replacementLifecycleRaw(self: *const HostReconnectJob) u8 {
        return @as(*const u8, @ptrCast(&self.replacement.lifecycle)).*;
    }

    fn sharedAdmissionLifecycleRaw(self: *const HostReconnectJob) u8 {
        return @as(*const u8, @ptrCast(&self.shared_admission.lifecycle)).*;
    }

    fn sharedCleanupLifecycleRaw(self: *const HostReconnectJob) u8 {
        return @as(*const u8, @ptrCast(&self.shared_cleanup.lifecycle)).*;
    }

    fn reconnectLifecycleRaw(self: *const HostReconnectJob) u8 {
        return @as(*const u8, @ptrCast(&self.reconnect.lifecycle)).*;
    }

    fn candidateFailureReason(self: *const HostReconnectJob) ?@import("client_poison.zig").ConnectionReason {
        if (self.candidate_failure_reason_raw == 0) return null;
        return std.enums.fromInt(
            @import("client_poison.zig").ConnectionReason,
            self.candidate_failure_reason_raw - 1,
        );
    }

    fn sealInput(self: *const HostReconnectJob) ?process_seal.HostReconnectJobSealInput {
        if (self.deadline == null) return null;
        const deadline_bits: u128 = @bitCast(self.deadline.?.absolute.expires_at_ns);
        const client_addr: u64 = if (self.client != null) @intFromPtr(&self.client.?) else 0;
        const client_fd: i32 = if (self.client) |*client| @intCast(client.fd) else -1;
        const client_owner_digest: process_seal.CleanupSeal = if (self.client) |*client|
            client.clientProjectionAuthorityDigest()
        else
            @as([32]u8, @splat(0));
        const client_identity_digest: process_seal.CleanupSeal = if (self.client) |*client|
            clientIdentityDigest(client)
        else
            @as([32]u8, @splat(0));
        return .{
            .self_addr = self.self_addr,
            .backend_addr = self.backend_addr,
            .backend_generation = self.backend_generation,
            .thread_id = self.thread_id,
            .job_generation = self.job_generation,
            .host_id = self.host_id,
            .adapter_addr = self.adapter_addr,
            .adapter_generation = self.adapter_generation,
            .expected_connection_generation = self.expected_connection_generation,
            .deadline_ns_low = @truncate(deadline_bits),
            .deadline_ns_high = @truncate(deadline_bits >> 64),
            .client_addr = client_addr,
            .client_fd = client_fd,
            .client_owner_digest = client_owner_digest,
            .client_identity_digest = client_identity_digest,
            .runtime_row_count = self.runtime_row_count,
            .runtime_rows_addr = @intFromPtr(&self.runtime_rows),
            .runtime_rows_digest = self.runtime_rows_digest,
            .runtime_cursor_next_index = self.runtime_cursor.next_index,
            .runtime_cursor_terminal_count = self.runtime_cursor.terminal_count,
            .runtime_cursor_failed_raw = self.runtime_cursor.failed_raw,
            .terminal_summary_digest = terminalSummaryDigest(self.terminal_summary),
            .runtime_handle = self.runtime_handle,
            .runtime_addr = self.runtime_addr,
            .runtime_generation = self.runtime_generation,
            .shared_admission_addr = @intFromPtr(&self.shared_admission),
            .shared_admission_lifecycle_raw = self.sharedAdmissionLifecycleRaw(),
            .shared_admission_seal = self.shared_admission.seal,
            .shared_cleanup_addr = @intFromPtr(&self.shared_cleanup),
            .shared_cleanup_lifecycle_raw = self.sharedCleanupLifecycleRaw(),
            .shared_cleanup_seal = self.shared_cleanup.seal,
            .replacement_addr = @intFromPtr(&self.replacement),
            .replacement_slot_addr = @intCast(self.replacement.slot_addr),
            .replacement_old_node_addr = @intCast(self.replacement.old_node_addr),
            .replacement_new_node_addr = @intCast(self.replacement.new_node_addr),
            .replacement_expected_connection_generation = self.replacement.expected_connection_generation,
            .replacement_next_connection_generation = self.replacement.next_connection_generation,
            .replacement_lifecycle_raw = self.replacementLifecycleRaw(),
            .replacement_seal = self.replacement.seal,
            .request_nonce = self.request_nonce,
            .candidate_failure_reason_raw = self.candidate_failure_reason_raw,
            .reconnect_addr = @intFromPtr(&self.reconnect),
            .reconnect_owner_addr = @intCast(self.reconnect.owner_addr),
            .reconnect_lifecycle_raw = self.reconnectLifecycleRaw(),
            .candidate_addr = @intCast(self.reconnect.candidate.self_addr),
            .candidate_slot_addr = @intCast(self.reconnect.candidate.slot_addr),
            .candidate_node_addr = @intCast(self.reconnect.candidate.node_addr),
            .candidate_generation = self.reconnect.candidate.generation,
            .candidate_active = @intFromBool(self.reconnect.candidate.active),
            .stage_addr = if (self.stage) |stage| @intFromPtr(stage) else 0,
            .stage_digest = if (self.stage) |stage| stageDigest(stage) else @as([32]u8, @splat(0)),
            .mutation_digest = self.mutation_digest,
            .controller_generation = self.controller_generation,
            .state_raw = self.state_raw,
        };
    }

    fn valid(self: *const HostReconnectJob, backend: *const RemoteTermBackend) bool {
        if (!self.stateRawValid() or self.state_raw == @backingInt(HostReconnectJobState.idle) or
            self.self_addr != @intFromPtr(self) or self.backend_addr != @intFromPtr(backend) or
            self.backend_generation == 0 or self.backend_generation != backend.singleton_owner.owner_generation or
            self.job_generation == 0 or self.job_generation != backend.next_host_reconnect_job_generation or
            self.host_id == 0 or self.adapter_addr == 0 or
            self.adapter_generation == 0 or self.expected_connection_generation == 0 or
            self.thread_id != @as(u64, @intCast(std.Thread.getCurrentId()))) return false;
        if (backend.host_reconnect_job != self) return false;
        const ready = process_seal.currentReadyIdentity() catch return false;
        if (self.pid != ready.pid or self.process_nonce != ready.process_nonce) return false;
        const pool = backend.host_pool orelse return false;
        const adapter = pool.get(self.host_id) orelse return false;
        if (@intFromPtr(adapter) != self.adapter_addr or
            pool.adapterGeneration(self.host_id) != self.adapter_generation) return false;
        if (!self.validateRuntimeSet(backend)) return false;
        const multi_runtime = !self.runtime_cursor.pristine();
        if (self.state_raw != @backingInt(HostReconnectJobState.runtime_transactions_complete) and
            self.state_raw != @backingInt(HostReconnectJobState.host_failure_complete) and
            self.state_raw != @backingInt(HostReconnectJobState.runtime_transactions_retained) and
            self.terminal_summary != null) return false;
        if ((self.state_raw == @backingInt(HostReconnectJobState.preparing) or
            self.state_raw == @backingInt(HostReconnectJobState.connected) or
            self.state_raw == @backingInt(HostReconnectJobState.retirements_prepared) or
            self.state_raw == @backingInt(HostReconnectJobState.replacement_failed)) and
            multi_runtime) return false;
        if (self.state_raw != @backingInt(HostReconnectJobState.shared_replacement_reserved) and
            (!std.meta.eql(self.shared_admission, client_slot_mod.PreparedAdmissionClose{}) or
                !std.meta.eql(self.shared_cleanup, client_slot_mod.PreparedRetirementCleanup{})))
            return false;
        switch (self.state_raw) {
            @backingInt(HostReconnectJobState.preparing) => {
                if (self.client != null or adapter.connectionGeneration() != self.expected_connection_generation or
                    self.runtime_handle != 0 or self.runtime_addr != 0 or self.runtime_generation != 0 or
                    !std.meta.eql(self.replacement, client_slot_mod.PreparedClientReplacement{}) or
                    self.request_nonce != 0 or self.candidate_failure_reason_raw != 0 or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or !std.mem.allEqual(u8, &self.mutation_digest, 0) or
                    self.controller_generation != 0) return false;
            },
            @backingInt(HostReconnectJobState.connected) => {
                if (self.client == null or self.client.?.fd < 0 or self.client.?.host_id != self.host_id or
                    !self.client.?.runtime_catchup_barrier_v1 or self.client.?.connection_profile != .gui or
                    adapter.connectionGeneration() != self.expected_connection_generation or
                    self.runtime_handle != 0 or self.runtime_addr != 0 or self.runtime_generation != 0 or
                    !std.meta.eql(self.replacement, client_slot_mod.PreparedClientReplacement{}) or
                    self.request_nonce != 0 or self.candidate_failure_reason_raw != 0 or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or !std.mem.allEqual(u8, &self.mutation_digest, 0) or
                    self.controller_generation != 0) return false;
            },
            @backingInt(HostReconnectJobState.retirements_prepared) => {
                if (self.client == null or self.client.?.fd < 0 or self.client.?.host_id != self.host_id or
                    !self.client.?.runtime_catchup_barrier_v1 or self.client.?.connection_profile != .gui or
                    adapter.connectionGeneration() != self.expected_connection_generation or
                    self.runtime_handle != 0 or self.runtime_addr != 0 or self.runtime_generation != 0 or
                    !std.meta.eql(self.replacement, client_slot_mod.PreparedClientReplacement{}) or
                    self.request_nonce != 0 or self.candidate_failure_reason_raw != 0 or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or !std.mem.allEqual(u8, &self.mutation_digest, 0) or
                    self.controller_generation != 0) return false;
                for (self.runtimeRowsSlice() orelse return false) |row| {
                    const entry = backend.runtimes.get(row.identity.runtime_handle) orelse return false;
                    if (!RemoteRuntime.backend_api.hostWideRetirementPreparedExact(
                        entry.runtime,
                        adapter,
                        @intFromPtr(self),
                        self.job_generation,
                    )) return false;
                }
            },
            @backingInt(HostReconnectJobState.shared_replacement_reserved) => {
                if (self.client == null or self.client.?.fd < 0 or self.client.?.host_id != self.host_id or
                    !self.client.?.runtime_catchup_barrier_v1 or self.client.?.connection_profile != .gui or
                    adapter.connectionGeneration() != self.expected_connection_generation or
                    self.runtime_handle != 0 or self.runtime_addr != 0 or self.runtime_generation != 0 or
                    self.replacementLifecycleRaw() !=
                        @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.reserved) or
                    self.request_nonce != 0 or self.candidate_failure_reason_raw != 0 or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or !std.mem.allEqual(u8, &self.mutation_digest, 0) or
                    self.controller_generation != 0) return false;
                if (!self.runtime_cursor.valid(self.runtimeRowsSlice() orelse return false) or
                    self.runtime_cursor.next_index != 0 or self.runtime_cursor.failed_raw != 0 or
                    self.terminal_summary != null) return false;
                adapter.preflightRetirementCleanupBeforeAdmissionClose(
                    &self.shared_admission,
                    &self.shared_cleanup,
                    self.replacement.next_connection_generation,
                ) catch return false;
                adapter.preflightRetirementDetachBeforeAdmissionClose(
                    &self.shared_admission,
                    self.expected_connection_generation,
                    self.replacement.next_connection_generation,
                ) catch return false;
                adapter.preflightReservedClientReplacementNode(
                    &self.shared_cleanup,
                    &self.client.?,
                    &self.replacement,
                ) catch return false;
                for (self.runtimeRowsSlice() orelse return false) |row| {
                    const entry = backend.runtimes.get(row.identity.runtime_handle) orelse return false;
                    if (!RemoteRuntime.backend_api.hostWideRetirementPreparedExact(
                        entry.runtime,
                        adapter,
                        @intFromPtr(self),
                        self.job_generation,
                    )) return false;
                }
            },
            @backingInt(HostReconnectJobState.shared_replacement_published) => {
                if (self.client != null or self.runtime_handle != 0 or self.runtime_addr != 0 or
                    self.runtime_generation != 0 or self.replacementLifecycleRaw() !=
                    @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.published) or
                    self.request_nonce != 0 or self.candidate_failure_reason_raw != 0 or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or !std.mem.allEqual(u8, &self.mutation_digest, 0) or
                    self.controller_generation != 0 or
                    adapter.connectionGeneration() != self.replacement.next_connection_generation or
                    self.replacement.expected_connection_generation != self.expected_connection_generation)
                    return false;
                if (!self.runtime_cursor.valid(self.runtimeRowsSlice() orelse return false) or
                    self.terminal_summary != null) return false;
                adapter.preflightPublishedClientReplacement(&self.replacement) catch return false;
                for (self.runtimeRowsSlice() orelse return false) |row| {
                    const entry = backend.runtimes.get(row.identity.runtime_handle) orelse return false;
                    const local = std.enums.fromInt(
                        host_reconnect_runtime_ledger.LocalState,
                        row.local_raw,
                    ) orelse return false;
                    const expected_shell_generation = if (local == .published_new)
                        std.math.add(u64, row.identity.shell_generation, 1) catch return false
                    else
                        row.identity.shell_generation;
                    if (!RemoteRuntime.backend_api.hostReconnectTerminalIdentityExact(
                        entry.runtime,
                        row.identity.runtime_id,
                        expected_shell_generation,
                    )) return false;
                    switch (local) {
                        .published_old, .frozen_unavailable => if (!RemoteRuntime.backend_api
                            .hostWideRetirementCommittedExact(entry.runtime, adapter)) return false,
                        .published_new => if (!RemoteRuntime.backend_api.hostReconnectPublishedNewExact(
                            entry.runtime,
                            adapter,
                        )) return false,
                        .ended => if (!RemoteRuntime.backend_api.confirmedRuntimeGone(entry.runtime)) return false,
                    }
                }
            },
            @backingInt(HostReconnectJobState.replacement_published) => {
                if (self.client != null or self.runtime_handle == 0 or self.runtime_addr == 0 or
                    self.runtime_generation == 0 or self.replacementLifecycleRaw() !=
                    @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.published) or
                    self.request_nonce != 0 or self.candidate_failure_reason_raw != 0 or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or !std.mem.allEqual(u8, &self.mutation_digest, 0) or
                    self.controller_generation != 0) return false;
                const entry = backend.runtimes.get(self.runtime_handle) orelse return false;
                if (@intFromPtr(entry.runtime) != self.runtime_addr or
                    entry.runtime_generation != self.runtime_generation or entry.host_id != self.host_id or
                    entry.host_adapter_generation != self.adapter_generation or
                    adapter.connectionGeneration() != self.replacement.next_connection_generation or
                    self.replacement.expected_connection_generation != self.expected_connection_generation)
                    return false;
                adapter.preflightPublishedClientReplacement(&self.replacement) catch return false;
                if (multi_runtime) {
                    const active = self.runtime_cursor.activeRow(
                        self.runtimeRowsSlice() orelse return false,
                    ) orelse return false;
                    if (active.runtime_handle != self.runtime_handle or
                        active.runtime_addr != self.runtime_addr or
                        active.runtime_generation != self.runtime_generation) return false;
                }
            },
            @backingInt(HostReconnectJobState.replacement_failed) => {
                if (self.client == null or self.client.?.fd < 0 or self.client.?.host_id != self.host_id or
                    !self.client.?.runtime_catchup_barrier_v1 or self.client.?.connection_profile != .gui or
                    self.runtime_handle == 0 or self.runtime_addr == 0 or self.runtime_generation == 0 or
                    !std.meta.eql(self.replacement, client_slot_mod.PreparedClientReplacement{}) or
                    self.request_nonce != 0 or self.candidate_failure_reason_raw != 0 or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or !std.mem.allEqual(u8, &self.mutation_digest, 0) or
                    self.controller_generation != 0) return false;
                const entry = backend.runtimes.get(self.runtime_handle) orelse return false;
                if (@intFromPtr(entry.runtime) != self.runtime_addr or
                    entry.runtime_generation != self.runtime_generation or entry.host_id != self.host_id or
                    entry.host_adapter_generation != self.adapter_generation or
                    adapter.connectionGeneration() != self.expected_connection_generation)
                    return false;
                RemoteRuntime.backend_api.preflightReconnectClientReplacementFailure(
                    entry.runtime,
                    adapter,
                    self.expected_connection_generation,
                ) catch return false;
            },
            @backingInt(HostReconnectJobState.candidate_staged),
            @backingInt(HostReconnectJobState.mutation_sealed),
            => {
                if (self.client != null or self.runtime_handle == 0 or self.runtime_addr == 0 or
                    self.runtime_generation == 0 or self.replacementLifecycleRaw() !=
                    @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.published) or
                    self.request_nonce == 0 or self.candidate_failure_reason_raw != 0 or self.stage == null)
                    return false;
                const entry = backend.runtimes.get(self.runtime_handle) orelse return false;
                if (@intFromPtr(entry.runtime) != self.runtime_addr or
                    entry.runtime_generation != self.runtime_generation or entry.host_id != self.host_id or
                    entry.host_adapter_generation != self.adapter_generation or
                    adapter.connectionGeneration() != self.replacement.next_connection_generation or
                    self.replacement.expected_connection_generation != self.expected_connection_generation)
                    return false;
                adapter.preflightPublishedClientReplacement(&self.replacement) catch return false;
                if (!RemoteRuntime.backend_api.validateReconnectObserverStageForCleanup(
                    entry.runtime,
                    adapter,
                    &self.replacement,
                    @constCast(&self.reconnect),
                    self.stage.?,
                    self.deadline.?.absolute,
                )) return false;
                const actual_mutation = RemoteRuntime.backend_api.reconnectMutationSealDigest(entry.runtime);
                if (self.state_raw == @backingInt(HostReconnectJobState.candidate_staged)) {
                    if (!std.mem.allEqual(u8, &self.mutation_digest, 0) or actual_mutation != null or
                        self.controller_generation != 0)
                        return false;
                } else {
                    if (actual_mutation == null or !std.crypto.timing_safe.eql(
                        process_seal.CleanupSeal,
                        actual_mutation.?,
                        self.mutation_digest,
                    ) or self.controller_generation != 0) return false;
                }
            },
            @backingInt(HostReconnectJobState.controller_evidenced),
            @backingInt(HostReconnectJobState.controller_promoted),
            => {
                if (self.client != null or self.runtime_handle == 0 or self.runtime_addr == 0 or
                    self.runtime_generation == 0 or self.replacementLifecycleRaw() !=
                    @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.published) or
                    self.request_nonce == 0 or self.candidate_failure_reason_raw != 0 or
                    self.stage == null or self.controller_generation == 0)
                    return false;
                const entry = backend.runtimes.get(self.runtime_handle) orelse return false;
                if (@intFromPtr(entry.runtime) != self.runtime_addr or
                    entry.runtime_generation != self.runtime_generation or entry.host_id != self.host_id or
                    entry.host_adapter_generation != self.adapter_generation or
                    adapter.connectionGeneration() != self.replacement.next_connection_generation or
                    self.replacement.expected_connection_generation != self.expected_connection_generation)
                    return false;
                adapter.preflightPublishedClientReplacement(&self.replacement) catch return false;
                const actual_mutation = RemoteRuntime.backend_api.reconnectMutationSealDigest(entry.runtime) orelse
                    return false;
                if (!std.crypto.timing_safe.eql(
                    process_seal.CleanupSeal,
                    actual_mutation,
                    self.mutation_digest,
                )) return false;
                if (self.state_raw == @backingInt(HostReconnectJobState.controller_evidenced)) {
                    if (!RemoteRuntime.backend_api.validateReconnectControllerEvidence(
                        entry.runtime,
                        adapter,
                        &self.replacement,
                        @constCast(&self.reconnect),
                        self.stage.?,
                        self.controller_generation,
                    )) return false;
                } else if (!RemoteRuntime.backend_api.validateReconnectPromotedController(
                    entry.runtime,
                    adapter,
                    &self.replacement,
                    @constCast(&self.reconnect),
                    self.stage.?,
                    self.controller_generation,
                )) return false;
            },
            @backingInt(HostReconnectJobState.authority_conflict),
            @backingInt(HostReconnectJobState.takeover_sent_unknown),
            @backingInt(HostReconnectJobState.pre_takeover_failed),
            => {
                if (self.client != null or self.runtime_handle == 0 or self.runtime_addr == 0 or
                    self.runtime_generation == 0 or self.replacementLifecycleRaw() !=
                    @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.published) or
                    self.request_nonce == 0 or !std.meta.eql(
                    self.reconnect,
                    remote_runtime.PreparedReconnect{},
                ) or self.stage != null or self.controller_generation != 0)
                    return false;
                const entry = backend.runtimes.get(self.runtime_handle) orelse return false;
                if (@intFromPtr(entry.runtime) != self.runtime_addr or
                    entry.runtime_generation != self.runtime_generation or entry.host_id != self.host_id or
                    entry.host_adapter_generation != self.adapter_generation or
                    adapter.connectionGeneration() != self.replacement.next_connection_generation or
                    self.replacement.expected_connection_generation != self.expected_connection_generation)
                    return false;
                adapter.preflightPublishedClientReplacement(&self.replacement) catch return false;
                const actual_mutation = RemoteRuntime.backend_api.reconnectMutationSealDigest(entry.runtime) orelse
                    return false;
                if (!std.crypto.timing_safe.eql(
                    process_seal.CleanupSeal,
                    actual_mutation,
                    self.mutation_digest,
                )) return false;
                if (self.state_raw == @backingInt(HostReconnectJobState.authority_conflict)) {
                    if (self.candidate_failure_reason_raw != 0) return false;
                    adapter.preflightAttachmentConnectionUsable() catch return false;
                } else {
                    const reason = self.candidateFailureReason() orelse return false;
                    adapter.preflightAttachmentConnectionFailedClosed(reason) catch return false;
                }
            },
            @backingInt(HostReconnectJobState.candidate_failed) => {
                if (self.client != null or self.runtime_handle == 0 or self.runtime_addr == 0 or
                    self.runtime_generation == 0 or self.replacementLifecycleRaw() !=
                    @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.published) or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or self.controller_generation != 0)
                    return false;
                const failure_reason = self.candidateFailureReason() orelse return false;
                const entry = backend.runtimes.get(self.runtime_handle) orelse return false;
                if (@intFromPtr(entry.runtime) != self.runtime_addr or
                    entry.runtime_generation != self.runtime_generation or entry.host_id != self.host_id or
                    entry.host_adapter_generation != self.adapter_generation or
                    adapter.connectionGeneration() != self.replacement.next_connection_generation or
                    self.replacement.expected_connection_generation != self.expected_connection_generation)
                    return false;
                adapter.preflightPublishedClientReplacement(&self.replacement) catch return false;
                adapter.preflightAttachmentConnectionFailedClosed(failure_reason) catch return false;
                if (!std.mem.allEqual(u8, &self.mutation_digest, 0)) {
                    const actual_mutation = RemoteRuntime.backend_api.reconnectMutationSealDigest(entry.runtime) orelse
                        return false;
                    if (!std.crypto.timing_safe.eql(
                        process_seal.CleanupSeal,
                        actual_mutation,
                        self.mutation_digest,
                    )) return false;
                }
            },
            @backingInt(HostReconnectJobState.candidate_rejected), @backingInt(HostReconnectJobState.candidate_ended) => {
                if (self.client != null or self.runtime_handle == 0 or self.runtime_addr == 0 or
                    self.runtime_generation == 0 or self.replacementLifecycleRaw() !=
                    @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.published) or
                    self.request_nonce == 0 or self.candidate_failure_reason_raw != 0 or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or self.stage != null or
                    !std.mem.allEqual(u8, &self.mutation_digest, 0))
                    return false;
                const entry = backend.runtimes.get(self.runtime_handle) orelse return false;
                if (@intFromPtr(entry.runtime) != self.runtime_addr or
                    entry.runtime_generation != self.runtime_generation or entry.host_id != self.host_id or
                    entry.host_adapter_generation != self.adapter_generation or
                    adapter.connectionGeneration() != self.replacement.next_connection_generation or
                    self.replacement.expected_connection_generation != self.expected_connection_generation)
                    return false;
                adapter.preflightPublishedClientReplacement(&self.replacement) catch return false;
                adapter.preflightAttachmentConnectionUsable() catch return false;
            },
            @backingInt(HostReconnectJobState.runtime_transactions_complete), @backingInt(HostReconnectJobState.runtime_transactions_retained) => {
                if (!multi_runtime or self.client != null or self.runtime_handle != 0 or
                    self.runtime_addr != 0 or self.runtime_generation != 0 or
                    self.request_nonce != 0 or self.candidate_failure_reason_raw != 0 or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or !std.mem.allEqual(u8, &self.mutation_digest, 0) or
                    self.controller_generation != 0 or self.terminal_summary == null or
                    !self.terminal_summary.?.valid() or
                    !self.runtime_cursor.valid(self.runtimeRowsSlice() orelse return false) or
                    self.runtime_cursor.next_index != self.runtime_row_count)
                    return false;
                const expected_summary = host_reconnect_runtime_ledger.summarizeTerminalRows(
                    self.runtimeSetJobIdentity(),
                    self.runtimeRowsSlice() orelse return false,
                ) catch return false;
                if (!std.meta.eql(expected_summary, self.terminal_summary.?)) return false;
                if (expected_summary.frozen_unavailable == 0 and
                    self.state_raw != @backingInt(HostReconnectJobState.runtime_transactions_retained))
                {
                    if (!std.meta.eql(self.replacement, client_slot_mod.PreparedClientReplacement{}) or
                        adapter.slot.retiredClientCount() != 0) return false;
                } else {
                    if (self.replacementLifecycleRaw() !=
                        @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.published) or
                        adapter.slot.retiredClientCount() != 1) return false;
                    adapter.preflightPublishedClientReplacement(&self.replacement) catch return false;
                }
                for (self.runtimeRowsSlice() orelse return false) |row| {
                    const entry = backend.runtimes.get(row.identity.runtime_handle) orelse return false;
                    const local = std.enums.fromInt(
                        host_reconnect_runtime_ledger.LocalState,
                        row.local_raw,
                    ) orelse return false;
                    const expected_shell_generation = if (local == .published_new)
                        std.math.add(u64, row.identity.shell_generation, 1) catch return false
                    else
                        row.identity.shell_generation;
                    if (!RemoteRuntime.backend_api.hostReconnectTerminalIdentityExact(
                        entry.runtime,
                        row.identity.runtime_id,
                        expected_shell_generation,
                    )) return false;
                    switch (local) {
                        .published_new => if (!RemoteRuntime.backend_api.hostReconnectPublishedNewExact(
                            entry.runtime,
                            adapter,
                        )) return false,
                        .frozen_unavailable => if (!RemoteRuntime.backend_api
                            .hostWideRetirementCommittedExact(entry.runtime, adapter)) return false,
                        .ended => if (!RemoteRuntime.backend_api.confirmedRuntimeGone(entry.runtime)) return false,
                        .published_old => return false,
                    }
                }
            },
            @backingInt(HostReconnectJobState.host_failure_complete) => {
                if (!multi_runtime or self.client != null or self.runtime_handle != 0 or
                    self.runtime_addr != 0 or self.runtime_generation != 0 or self.request_nonce != 0 or
                    self.candidateFailureReason() == null or
                    !std.meta.eql(self.reconnect, remote_runtime.PreparedReconnect{}) or
                    self.stage != null or !std.mem.allEqual(u8, &self.mutation_digest, 0) or
                    self.controller_generation != 0 or self.terminal_summary == null or
                    !self.terminal_summary.?.valid() or self.terminal_summary.?.published_new != 0 or
                    !self.runtime_cursor.valid(self.runtimeRowsSlice() orelse return false) or
                    self.runtime_cursor.next_index != self.runtime_row_count or
                    self.replacementLifecycleRaw() !=
                        @backingInt(client_slot_mod.PreparedClientReplacement.Lifecycle.published) or
                    adapter.slot.retiredClientCount() != 1)
                    return false;
                adapter.preflightPublishedClientReplacement(&self.replacement) catch return false;
                adapter.preflightAttachmentConnectionFailedClosed(
                    self.candidateFailureReason().?,
                ) catch return false;
                const expected_summary = host_reconnect_runtime_ledger.summarizeTerminalRows(
                    self.runtimeSetJobIdentity(),
                    self.runtimeRowsSlice() orelse return false,
                ) catch return false;
                if (!std.meta.eql(expected_summary, self.terminal_summary.?)) return false;
                for (self.runtimeRowsSlice() orelse return false) |row| {
                    const entry = backend.runtimes.get(row.identity.runtime_handle) orelse return false;
                    const ledger = std.enums.fromInt(
                        host_reconnect_runtime_ledger.RuntimeLedger,
                        row.ledger_raw,
                    ) orelse return false;
                    const expected_shell_generation = if (ledger == .new_controller_evidenced)
                        std.math.add(u64, row.identity.shell_generation, 1) catch return false
                    else
                        row.identity.shell_generation;
                    if (!RemoteRuntime.backend_api.hostReconnectTerminalIdentityExact(
                        entry.runtime,
                        row.identity.runtime_id,
                        expected_shell_generation,
                    )) return false;
                    if (row.local_raw != @backingInt(host_reconnect_runtime_ledger.LocalState.ended) and
                        !RemoteRuntime.backend_api.hostWideRetirementCommittedExact(entry.runtime, adapter)) return false;
                }
            },
            else => return false,
        }
        if (multi_runtime and self.state_raw != @backingInt(HostReconnectJobState.shared_replacement_reserved) and
            self.state_raw != @backingInt(HostReconnectJobState.shared_replacement_published) and
            self.state_raw != @backingInt(HostReconnectJobState.runtime_transactions_complete) and
            self.state_raw != @backingInt(HostReconnectJobState.host_failure_complete) and
            self.state_raw != @backingInt(HostReconnectJobState.runtime_transactions_retained))
        {
            const active = self.runtime_cursor.activeRow(
                self.runtimeRowsSlice() orelse return false,
            ) orelse return false;
            if (active.runtime_handle != self.runtime_handle or active.runtime_addr != self.runtime_addr or
                active.runtime_generation != self.runtime_generation) return false;
        }
        const input = self.sealInput() orelse return false;
        const expected = process_seal.hostReconnectJobSeal(self.pid, self.process_nonce, input) catch return false;
        return std.crypto.timing_safe.eql(process_seal.CleanupSeal, expected, self.seal);
    }

    fn validateRuntimeSet(self: *const HostReconnectJob, backend: *const RemoteTermBackend) bool {
        const rows = self.runtimeRowsSlice() orelse return false;
        const identity = self.runtimeSetJobIdentity();
        if (!host_reconnect_runtime_ledger.validateCanonicalRows(identity, rows) or
            !std.crypto.timing_safe.eql(
                process_seal.CleanupSeal,
                runtimeRowsDigest(rows),
                self.runtime_rows_digest,
            )) return false;
        for (rows) |row| {
            const runtime_entry = backend.runtimes.get(row.identity.runtime_handle) orelse return false;
            if (runtime_entry.host_id != self.host_id or
                runtime_entry.host_adapter_generation != self.adapter_generation or
                @intFromPtr(runtime_entry.runtime) != row.identity.runtime_addr or
                runtime_entry.runtime_generation != row.identity.runtime_generation) return false;
            // The shared publication suffix terminalizes every old attachment. At that point the
            // ordinary runtime-operation admission used by the live runtime projection is
            // intentionally closed; the captured row plus the state-specific committed oracle
            // below remain the canonical authority instead of reopening the dead generation.
            if (self.runtime_cursor.pristine()) {
                const projection = RemoteRuntime.backend_api.reconnectRuntimeSetIdentity(
                    runtime_entry.runtime,
                ) catch return false;
                if (projection.runtime_id != row.identity.runtime_id or
                    projection.shell_generation != row.identity.shell_generation) return false;
            }
        }
        var same_host_count: usize = 0;
        for (rows) |row| {
            const runtime = backend.runtimes.get(row.identity.runtime_handle).?.runtime;
            const ended = row.local_raw == @backingInt(host_reconnect_runtime_ledger.LocalState.ended);
            if (RemoteRuntime.backend_api.confirmedRuntimeGone(runtime) != ended) return false;
            if (ended) same_host_count += 1;
        }
        var iterator = backend.runtimes.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.host_id == self.host_id and
                entry.value_ptr.host_adapter_generation == self.adapter_generation and
                !RemoteRuntime.backend_api.confirmedRuntimeGone(entry.value_ptr.runtime))
                same_host_count += 1;
        }
        return same_host_count == rows.len;
    }

    fn prepareForConnect(
        self: *HostReconnectJob,
        backend: *RemoteTermBackend,
        host_id: u128,
        phase: attach_phase_deadline.PhaseDeadline,
    ) !void {
        if (backend.host_reconnect_job != self or !self.pristine() or host_id == 0 or
            phase.kind != .connect_hello or phase.absolute.remainingNs() <= 0) return error.InvalidAuthority;
        errdefer self.* = .{};
        const ready = try process_seal.currentReadyIdentity();
        const pool = backend.host_pool orelse return error.InvalidAuthority;
        const adapter = pool.get(host_id) orelse return error.InvalidAuthority;
        const adapter_generation = pool.adapterGeneration(host_id) orelse return error.InvalidAuthority;
        const connection_generation = adapter.connectionGeneration();
        const generation = std.math.add(u64, backend.next_host_reconnect_job_generation, 1) catch
            return error.InvalidAuthority;
        if (adapter_generation == 0 or connection_generation == 0 or generation == 0)
            return error.InvalidAuthority;
        self.self_addr = @intFromPtr(self);
        self.backend_addr = @intFromPtr(backend);
        self.backend_generation = backend.singleton_owner.owner_generation;
        self.pid = ready.pid;
        self.process_nonce = ready.process_nonce;
        self.thread_id = @intCast(std.Thread.getCurrentId());
        self.job_generation = generation;
        self.host_id = host_id;
        self.adapter_addr = @intFromPtr(adapter);
        self.adapter_generation = adapter_generation;
        self.expected_connection_generation = connection_generation;
        self.deadline = phase;

        const identity = self.runtimeSetJobIdentity();
        var iterator = backend.runtimes.iterator();
        var count: usize = 0;
        while (iterator.next()) |entry| {
            const runtime_entry = entry.value_ptr.*;
            if (runtime_entry.host_id != host_id or
                runtime_entry.host_adapter_generation != adapter_generation) continue;
            if (RemoteRuntime.backend_api.confirmedRuntimeGone(runtime_entry.runtime)) continue;
            if (count >= self.runtime_rows.len) return error.InvalidAuthority;
            const projection = try RemoteRuntime.backend_api.reconnectRuntimeSetIdentity(runtime_entry.runtime);
            self.runtime_rows[count] = host_reconnect_runtime_ledger.RuntimeRow.init(.{
                .job = identity,
                .runtime_handle = entry.key_ptr.*,
                .runtime_addr = @intFromPtr(runtime_entry.runtime),
                .runtime_generation = runtime_entry.runtime_generation,
                .runtime_id = projection.runtime_id,
                .shell_generation = projection.shell_generation,
            }, .old_valid, .published_old, .open);
            count += 1;
        }
        if (count == 0) return error.InvalidAuthority;
        std.mem.sort(
            host_reconnect_runtime_ledger.RuntimeRow,
            self.runtime_rows[0..count],
            {},
            lessRuntimeRow,
        );
        if (!host_reconnect_runtime_ledger.validateCanonicalRows(identity, self.runtime_rows[0..count]))
            return error.InvalidAuthority;
        self.runtime_row_count = @intCast(count);
        self.runtime_rows_digest = runtimeRowsDigest(self.runtime_rows[0..count]);
        self.state_raw = @backingInt(HostReconnectJobState.preparing);
        const previous_job_generation = backend.next_host_reconnect_job_generation;
        backend.next_host_reconnect_job_generation = generation;
        errdefer backend.next_host_reconnect_job_generation = previous_job_generation;
        self.seal = try process_seal.hostReconnectJobSeal(self.pid, self.process_nonce, self.sealInput() orelse
            return error.InvalidAuthority);
        if (!self.valid(backend)) return error.InvalidAuthority;
    }

    fn adoptConnected(
        self: *HostReconnectJob,
        backend: *RemoteTermBackend,
        host_id: u128,
        phase: attach_phase_deadline.PhaseDeadline,
        source: *client_mod.Client,
    ) HostReconnectStart {
        if (backend.host_reconnect_job != self or !self.valid(backend) or
            self.state_raw != @backingInt(HostReconnectJobState.preparing)) return .busy;
        if (phase.kind != .connect_hello or phase.absolute.remainingNs() <= 0 or
            source.fd < 0 or source.host_id != host_id or host_id != self.host_id or
            !source.runtime_catchup_barrier_v1 or source.connection_profile != .gui) return .invalid_authority;
        const pool = backend.host_pool orelse return .invalid_authority;
        const adapter = pool.get(host_id) orelse return .invalid_authority;
        if (@intFromPtr(adapter) != self.adapter_addr or
            pool.adapterGeneration(host_id) != self.adapter_generation or
            adapter.connectionGeneration() != self.expected_connection_generation or
            !std.meta.eql(phase, self.deadline.?)) return .invalid_authority;
        self.client = source.*;
        self.state_raw = @backingInt(HostReconnectJobState.connected);
        source.* = undefined;
        self.seal = process_seal.hostReconnectJobSeal(
            self.pid,
            self.process_nonce,
            self.sealInput() orelse {
                self.client.?.deinit();
                self.client = null;
                self.state_raw = @backingInt(HostReconnectJobState.preparing);
                return .invalid_authority;
            },
        ) catch {
            self.client.?.deinit();
            self.client = null;
            self.state_raw = @backingInt(HostReconnectJobState.preparing);
            return .invalid_authority;
        };
        if (!self.valid(backend)) {
            self.client.?.deinit();
            self.client = null;
            self.state_raw = @backingInt(HostReconnectJobState.preparing);
            return .invalid_authority;
        }
        return .connected;
    }

    fn abort(self: *HostReconnectJob, backend: *RemoteTermBackend) !void {
        if (!self.valid(backend)) return error.InvalidHostReconnectJob;
        if (self.state_raw == @backingInt(HostReconnectJobState.shared_replacement_reserved)) {
            const pool = backend.host_pool orelse return error.InvalidHostReconnectJob;
            const adapter = pool.get(self.host_id) orelse return error.InvalidHostReconnectJob;
            adapter.abortReservedClientReplacementNode(
                &self.shared_cleanup,
                &self.client.?,
                &self.replacement,
            ) catch process_seal.fatalIntegrity(.proof_loss);
            adapter.abortRetirementCleanup(&self.shared_cleanup) catch
                process_seal.fatalIntegrity(.proof_loss);
            adapter.cancelAdmissionClose(&self.shared_admission) catch
                process_seal.fatalIntegrity(.proof_loss);
            self.shared_admission = .{};
            self.shared_cleanup = .{};
            self.replacement = .{};
            self.runtime_cursor = .{};
            self.terminal_summary = null;
            self.state_raw = @backingInt(HostReconnectJobState.retirements_prepared);
            self.seal = process_seal.hostReconnectJobSeal(
                self.pid,
                self.process_nonce,
                self.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
            ) catch process_seal.fatalIntegrity(.proof_loss);
        }
        if (self.state_raw == @backingInt(HostReconnectJobState.retirements_prepared)) {
            const pool = backend.host_pool orelse return error.InvalidHostReconnectJob;
            const adapter = pool.get(self.host_id) orelse return error.InvalidHostReconnectJob;
            var index = @as(usize, self.runtime_row_count);
            while (index > 0) {
                index -= 1;
                const row = self.runtime_rows[index];
                const entry = backend.runtimes.get(row.identity.runtime_handle) orelse
                    process_seal.fatalIntegrity(.proof_loss);
                RemoteRuntime.backend_api.abortHostWideRetirement(
                    entry.runtime,
                    adapter,
                    @intFromPtr(self),
                    self.job_generation,
                ) catch process_seal.fatalIntegrity(.proof_loss);
            }
            self.state_raw = @backingInt(HostReconnectJobState.connected);
            self.seal = process_seal.hostReconnectJobSeal(
                self.pid,
                self.process_nonce,
                self.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
            ) catch process_seal.fatalIntegrity(.proof_loss);
        }
        if (self.state_raw != @backingInt(HostReconnectJobState.connected)) return error.Busy;
        var owned = self.client;
        self.client = null;
        self.state_raw = @backingInt(HostReconnectJobState.idle);
        self.seal = @as([32]u8, @splat(0));
        self.* = .{};
        if (owned) |*client| client.deinit();
    }
};

var remote_backend_singleton_mutex: std.atomic.Mutex = .unlocked;
var remote_backend_singleton_addr: u64 = 0;
var remote_backend_singleton_generation: u64 = 0;

pub const RuntimeAdmissionReservation = struct {
    self_addr: u64 = 0,
    backend_addr: u64 = 0,
    pid: u32 = 0,
    process_nonce: u64 = 0,
    thread_id: u64 = 0,
    request_generation: u64 = 0,
    state_raw: u8 = 0,
    seal: process_seal.CleanupSeal = @as([32]u8, @splat(0)),
};

pub const WindowCloseTicketReservation = struct {
    self_addr: u64 = 0,
    backend_addr: u64 = 0,
    pid: u32 = 0,
    process_nonce: u64 = 0,
    thread_id: u64 = 0,
    first_ticket: u64 = 0,
    last_ticket: u64 = 0,
    target_count: u32 = 0,
    target_digest: process_seal.CleanupSeal = @as([32]u8, @splat(0)),
    state_raw: u8 = 0,
    seal: process_seal.CleanupSeal = @as([32]u8, @splat(0)),
};

pub const CloseMaintenanceStats = struct {
    visited_count: usize = 0,
    selected_count: usize = 0,
    removed_count: usize = 0,
};

/// 한 host connection 위의 원격 term backend. legacy 단일-host 모드의 `client`는 borrowed이고 pool 모드는
/// `host_pool`만 권위로 사용한다. **`RemoteRuntime`은 self-referential**(surface.remote가 자기 조립기를 가리킴)이라
/// heap에 개별 할당해 안정 주소를 주며, map value가 runtime과 host lease identity를 한 단위로 소유한다.
pub const RemoteTermBackend = struct {
    pub const WakeSource = struct {
        fd: std.c.fd_t,
        host_id: u128,
        connection_generation: u64,
    };

    const HostProbe = struct {
        host_id: u128,
        runtime: *RemoteRuntime,
    };

    /// tick 이 host 마다 본 「이미지 채널 없음」 관측을 하나로 모은다(이미지 채널 §3.2, IC6b). 하나라도 없으면 없음이다. 없음을
    /// 못 봤는데 모르는(바쁜) host 가 있으면 모름(null)이다 — 「있음」으로 읽으면 안내가 다시 무장된다. 모두 있으면 있음이다.
    const ImageChannelTally = struct {
        unavailable: bool = false,
        unknown: bool = false,

        fn add(self: *ImageChannelTally, observed: ?bool) void {
            const unavailable = observed orelse {
                self.unknown = true;
                return;
            };
            if (unavailable) self.unavailable = true;
        }

        fn verdict(self: ImageChannelTally) ?bool {
            if (self.unavailable) return true;
            if (self.unknown) return null;
            return false;
        }
    };

    fn hostProbeLessThan(_: void, lhs: HostProbe, rhs: HostProbe) bool {
        return lhs.host_id < rhs.host_id;
    }

    fn sortedHostsContain(hosts: []const u128, target: u128) bool {
        var low: usize = 0;
        var high = hosts.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (hosts[middle] < target) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        return low < hosts.len and hosts[low] == target;
    }

    const Mode = enum {
        spawn_and_attach,
        attach_only,
    };

    const RuntimeEntry = struct {
        runtime: *RemoteRuntime,
        host_id: u128,
        host_adapter_generation: u64 = 0,
        runtime_generation: u64,
        /// **이 runtime 에 마지막으로 보낸 세대.** host 는 `records.getPtr(runtime_id)` 로 꺼낸 **그 runtime
        /// 레코드하고만** 비교한다(`notification_delivery`: `next.config_generation <= record.config_generation`
        /// → `stale_config`). 즉 세대는 **runtime 별 축**이면 충분하다.
        notification_config_applied_generation: u64 = 0,
        /// 전역 토글(`notifications.osc`)을 **어느 세대까지 반영했나**. 라벨 변경은 이 값을 안 건드린다 —
        /// 그것이 증폭을 끊는 지점이다.
        notification_osc_applied_generation: u64 = 0,
        notification_display_label: [notification_delivery.max_display_label_bytes]u8 =
            @as([notification_delivery.max_display_label_bytes]u8, @splat(0)),
        notification_display_label_len: u16 = 0,

        fn notificationDisplayLabel(self: *const RuntimeEntry) []const u8 {
            return self.notification_display_label[0..self.notification_display_label_len];
        }
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    client: ?*client_mod.Client,
    host_pool: ?*AdapterPool = null,
    mode: Mode = .spawn_and_attach,
    // 앱의 in-process 라우팅 표(borrowed — 소유는 AppRuntime). attach가 원격 Term을 여기에 **원격 PtyIo**로 등록해,
    // GUI 입력 hot path(self.runtime.writeInput/resize/enqueueCoreCommand, surface.id 라우팅)가 in-process와 똑같이
    // 원격 Term에 도달하게 한다 — sink만 write_queue→client.sendInput/resize RPC로 갈린다(app_session hot path 무변경).
    // in-process Term은 write_queue PtyIo로 등록되는 것과 대칭. `remove`가 뗀다.
    surface_runtime: *SurfaceRuntime,
    runtimes: std.AutoHashMapUnmanaged(RuntimeHandle, RuntimeEntry) = .empty,
    next_runtime_generation: u64 = 0,
    next_admission_generation: u64 = 0,
    reserved_runtime_count: usize = 0,
    close_ticket_issuer: close_contract.CloseTicketIssuer = .{},
    close_operation_owner: close_authority.CloseOperationOwner = .{},
    close_sweep: close_contract.CloseSweep = .inactive,
    event_pump_cursor: usize = 0,
    /// **live 가 아니라 건너뛴 런타임이 오래 지속되는지** 센다.
    ///
    /// 재접속 창에서 몇 프레임 건너뛰는 것은 정상이라 매번 남기면 시끄럽다. 그런데 교체본이 끝내
    /// 안 오면 그 pane 은 **아무 말 없이 갱신을 멈춘다** — 크래시는 스택이라도 남겼지만 이쪽은 아무
    /// 것도 안 남아 「왜 이 탭만 안 움직이지」가 된다. 그래서 같은 런타임이 계속 걸릴 때만 한 줄 남긴다.
    not_live_skip_handle: RuntimeHandle = 0,
    not_live_skip_ticks: u32 = 0,
    not_live_skip_reported: bool = false,
    /// 지난 유지보수 tick 에 「이미지 채널 없음」(이미지 채널 §3.2)인 host 연결이 있었는가. 없다가 생기는 순간에만 안내를
    /// 올린다 — 매 tick 알리지 않는다. 채널이 돌아오면(재접속) 내려가 다음에 다시 없어지면 또 알린다.
    image_channel_unavailable_seen: bool = false,
    /// 앱이 아직 띄우지 않은 「이미지 채널 없음」 안내(IC6b). 앱 tick 이 모달이 없을 때 꺼낸다.
    image_channel_notice_pending: bool = false,
    singleton_owner: RemoteBackendSingletonOwner = .{},
    host_reconnect_job: ?*HostReconnectJob = null,
    /// 사용자가 Term 을 닫았지만 진행 중인 재접속 job 이 runtime 을 붙들어 닫기·제거를 미룬 handle
    /// (`term_close_deferral`). AppSession 의 Term 은 이미 풀렸다 — 그 뒤의 창 닫기·창 합치기·Session teardown 과
    /// 무관하게 backend 가 job 이 놓은 뒤 마저 닫는다(`advanceReconnectDeferredCloses`).
    reconnect_deferred_closes: std.ArrayList(RuntimeHandle) = .empty,
    host_reconnect_preparing: bool = false,
    next_host_reconnect_job_generation: u64 = 0,
    shutdown_reclaim_host_id: u128 = 0,
    host_reconnect_window_owner: host_reconnect_window_transaction.Owner = .{},
    host_reconnect_window_transaction: host_reconnect_window_transaction.Transaction = .{},
    next_host_reconnect_window_action_generation: u64 = 0,
    paused_paste_budget: reconnect_mutation_seal.GlobalPasteBudget = .{},
    app_quit_routing_tombstoned: bool = false,
    app_quit_connections_terminalized: bool = false,
    app_quit_owner_graphs_settled: bool = false,
    app_quit_shutdown_started_at_ns: u64 = 0,
    app_quit_shutdown_deadline_ns: u64 = 0,
    app_quit_first_ticket: u64 = 0,
    app_quit_target_count: u32 = 0,
    next_shutdown_connection_identity: u64 = 0,

    /// **제품 경로는 `init*` 이 부팅 후 경과 밀리초로 덮어쓴다.** 이 기본값 1 은 구조체 리터럴을 직접
    /// 만드는 테스트만을 위한 것이다 — 이유는 `initialNotificationConfigGeneration` 주석에 적었다.
    notification_config_generation: u64 = 1,
    notifications_osc: bool = false,
    /// 알림 설정 RPC 를 **왜** 보냈는지 세는 카운터(진단 전용 — 동작에 영향 없음).
    /// 분류의 의미는 아래 `notificationRpcCounters` 주석에 있다.
    notify_rpc_label_changed: u64 = 0,
    notify_rpc_generation_stale: u64 = 0,
    notify_rpc_failed: u64 = 0,
    notify_rpc_last_error: ?[]const u8 = null,

    const vtable = term_backend.VTable{
        .input_owner = &input_vtable,
        .spawn = spawn,
        .attach = attach,
        .pump = pump,
        .write_input = writeInput,
        .write_input_nonblocking = writeInputNonBlocking,
        .enqueue_core_command = enqueueCoreCommand,
        .resize = resize,
        .close_and_detach = closeAndDetach,
        .close = close,
        .finish_after_termination = finishAfterTermination,
        .remove = remove,
        .foreground_process_group = foregroundProcessGroup,
        .session_leader_pid = sessionLeaderPid,
        .resource_samples = resourceSamples,
        .foreground_process_names = foregroundProcessNames,
        .process_cwd = processCwd,
        .read_observation = readObservation,
        .refresh_observation = refreshObservation,
        .dump_recent_text = dumpRecentText,
        .capture_text = captureText,
    };

    pub const ReconnectProductSnapshot = struct {
        job_present: bool,
        preparing: bool,
        job_state_raw: u8,
        runtime_count: usize,
    };

    pub fn reconnectProductSnapshot(self: *const RemoteTermBackend) ReconnectProductSnapshot {
        return .{
            .job_present = self.host_reconnect_job != null,
            .preparing = self.host_reconnect_preparing,
            .job_state_raw = if (self.host_reconnect_job) |job| job.state_raw else 0,
            .runtime_count = self.runtimes.count(),
        };
    }

    const input_vtable = InputOwnerVTable{
        .write = writeInput,
        .write_nonblocking = writeInputNonBlocking,
        .enqueue_core_command = enqueueCoreCommand,
        .enqueue_batch = enqueueInputBatch,
    };

    /// Borrowed host socket identities for native read sources. Client/ClientSlot still own and
    /// close every descriptor; callers must replace a source whenever its identity tuple changes.
    /// 이 host 연결을 실제로 pump 하는 runtime 이 있는가. 없으면 그 fd 를 읽을 주체가 없다.
    fn hasRuntimeForHost(self: *RemoteTermBackend, host_id: u128) bool {
        var it = self.runtimes.iterator();
        while (it.next()) |row| {
            if (row.value_ptr.host_id == host_id) return true;
        }
        return false;
    }

    pub fn wakeSources(self: *RemoteTermBackend, out: []WakeSource) usize {
        if (self.host_pool) |pool| {
            var adapters: [max_remote_backend_runtimes]AdapterPool.AdapterSnapshot = undefined;
            const adapter_count = pool.adapterSnapshots(&adapters);
            if (adapter_count > adapters.len) process_seal.fatalIntegrity(.proof_loss);
            var count: usize = 0;
            for (adapters[0..adapter_count]) |snapshot| {
                const source = snapshot.adapter.wakeSource() orelse continue;
                // 읽는 주체가 없는 연결은 감시하지 않는다. `DispatchSourceRead` 는 레벨 트리거라
                // 핸들러가 소비하지 않으면 무한 재발화한다(Apple: "schedules its event handler
                // repeatedly while there is still data to read"). pump 는 `self.runtimes` 만 도므로
                // runtime 이 없는 adapter 의 fd 는 영원히 안 읽히고 그대로 폭주가 된다.
                if (!self.hasRuntimeForHost(source.host_id)) continue;
                if (count < out.len) out[count] = .{
                    .fd = source.fd,
                    .host_id = source.host_id,
                    .connection_generation = source.connection_generation,
                };
                count += 1;
            }
            return count;
        }
        const client = self.client orelse return 0;
        if (client.fd < 0 or client.host_id == 0) return 0;
        if (out.len != 0) out[0] = .{
            .fd = client.fd,
            .host_id = client.host_id,
            .connection_generation = 1,
        };
        return 1;
    }

    /// `config_generation` 의 시작값. **앱 프로세스보다 host 가 오래 산다**는 사실 하나가 이 함수의 전부다.
    ///
    /// host 는 exec 업그레이드를 넘어 살아남으며 runtime 마다 `record.config_generation` 을 보존한다
    /// (`notification_delivery.MetadataStore`). 그런데 이 카운터를 앱이 뜰 때마다 1 로 되돌리면, 재접속한
    /// 앱이 보내는 값은 그 보존된 값보다 **작거나 같다**. host 는 그것을 `stale_config` 로 거절하는데,
    /// wire 에서는 `stale_controller` 와 함께 `invalid_generation` 한 코드로 접혀 온다. 앱은 구분할 수단이
    /// 없어 controller_generation 경합으로 읽고 재시도하지만, 그 값은 controller 승격에서만 바뀌므로
    /// **재시도로는 절대 수렴하지 않는다.** 바깥 루프가 실패한 entry 를 0 으로 되돌려 매 frame 다시 태우니
    /// 앱이 사는 내내 같은 RPC 가 돈다.
    ///
    /// 2026-09-02 실측: 앱 세션 3 개가 각각 같은 runtime 에 1119·1140·2893 회 반복했고, 유휴여야 할 앱이
    /// 수천 번 왕복하다 sleep/DarkWake 구간에 걸린 한 건이 `read_timeout` 으로 연결을 끊었다.
    ///
    /// **부팅 후 경과 밀리초**(`Clock.awake`)에서 시작한다. 이 시계를 고른 이유는 그 수명이 host record 의
    /// 수명과 정확히 같기 때문이다 — record 는 host 프로세스의 메모리에 살고, host 는 재부팅을 넘기지
    /// 못한다(문서상 non-goal). `awake` 도 재부팅에서 0 으로 돌아가므로 둘은 언제나 같은 부팅 세션을 센다.
    /// 그 안에서는 단조 증가하니 앱이 몇 번을 다시 뜨든 이전 프로세스가 남긴 값보다 항상 크다.
    ///
    /// `Clock.real`(벽시계)은 쓰지 않는다. NTP 가 시계를 뒤로 돌리면 그 폭만큼 다시 갇히기 때문이다.
    /// generation 은 순서만 뜻하므로 값의 크기 자체에는 의미가 없다.
    fn initialNotificationConfigGeneration(io: std.Io) u64 {
        const ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms);
        return if (ms > 0) @intCast(ms) else 1;
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, client: *client_mod.Client, surface_runtime: *SurfaceRuntime) RemoteTermBackend {
        return .{
            .allocator = allocator,
            .io = io,
            .client = client,
            .surface_runtime = surface_runtime,
            .notification_config_generation = initialNotificationConfigGeneration(io),
        };
    }

    pub fn initWithPool(allocator: std.mem.Allocator, io: std.Io, pool: *AdapterPool, surface_runtime: *SurfaceRuntime) !RemoteTermBackend {
        _ = pool.spawnHost() orelse return error.SpawnHostUnavailable;
        var result = initAttachOnlyWithPool(allocator, io, pool, surface_runtime);
        result.mode = .spawn_and_attach;
        return result;
    }

    /// current host bootstrap이 실패해도 saved N-1 runtime에는 attach할 수 있다. 이 모드는 spawn host가 없음을
    /// 명시적으로 허용하며, 새 Term spawn은 `spawn()`의 `spawnHost()` gate에서 실패한다.
    pub fn initAttachOnlyWithPool(allocator: std.mem.Allocator, io: std.Io, pool: *AdapterPool, surface_runtime: *SurfaceRuntime) RemoteTermBackend {
        return .{
            .allocator = allocator,
            .io = io,
            .client = null,
            .host_pool = pool,
            .mode = .attach_only,
            .surface_runtime = surface_runtime,
            .notification_config_generation = initialNotificationConfigGeneration(io),
        };
    }

    /// **알림 설정 RPC 를 «왜» 보냈는지 센다.** 2026-09-10, 프레임 루프의 33% 가 이 경로였는데
    /// (가중 프로파일) 두 가지가 구분되지 않았다.
    ///
    ///   - `label_changed`  : GUI 라벨이 실제로 바뀌어 그 runtime 완전본을 보냄.
    ///   - `generation_stale`: 전역 OSC 토글 세대를 아직 반영하지 못한 runtime 완전본을 보냄.
    ///   - `failed`         : RPC 가 실패했다. 성공하지 못한 entry 의 OSC 적용 축만 retryable 0 으로
    ///                        남겨 다음 frame 의 완전본 전송이 수렴시킨다.
    ///
    /// 세기만 하고 **여기서 로그를 찍지 않는다** — 호출자(`app_session`)가 주기적으로 한 줄 남긴다.
    /// 위 카운터의 현재 값. 호출자가 델타를 내어 «초당 몇 건»을 만든다.
    pub fn notificationRpcCounters(self: *const RemoteTermBackend) struct {
        label_changed: u64,
        generation_stale: u64,
        failed: u64,
        last_error: ?[]const u8,
    } {
        return .{
            .label_changed = self.notify_rpc_label_changed,
            .generation_stale = self.notify_rpc_generation_stale,
            .failed = self.notify_rpc_failed,
            .last_error = self.notify_rpc_last_error,
        };
    }

    pub fn configureNotifications(self: *RemoteTermBackend, enabled: bool) client_mod.ClientError!void {
        if (self.notifications_osc != enabled) {
            const next_generation = std.math.add(u64, self.notification_config_generation, 1) catch
                return error.ProtocolError;
            self.notifications_osc = enabled;
            self.notification_config_generation = next_generation;
        }
        var values = self.runtimes.valueIterator();
        while (values.next()) |entry| {
            // **토글 축으로 비교한다.** 예전에는 라벨 전송 때도 움직이는 값을 전역 카운터와 비교해서,
            // 라벨 하나가 바뀌면 나머지 전원이 stale 이 됐다(실측 2026-09-11: `label_changed=41` 에
            // `generation_stale=646` — 약 16 배가 불필요한 재전송이었다).
            if (entry.notification_osc_applied_generation == self.notification_config_generation) continue;
            self.notify_rpc_generation_stale +%= 1;
            // 보내는 세대는 **그 runtime 의 다음 값**이다. host 가 runtime 별로 비교하므로 이걸로 충분하고,
            // 전역 카운터를 올리지 않으니 남의 entry 를 stale 로 만들지 않는다.
            const next_for_entry = std.math.add(u64, entry.notification_config_applied_generation, 1) catch
                return error.ProtocolError;
            entry.runtime.updateNotificationConfig(
                next_for_entry,
                self.notifications_osc,
                entry.notificationDisplayLabel(),
            ) catch |err| {
                self.notify_rpc_failed +%= 1;
                self.notify_rpc_last_error = @errorName(err);
                // Multi-runtime RPC는 분산 원자 commit이 아니다. 이미 적용된 entry는 완전본이고 그대로 두되,
                // 아직 target generation에 도달하지 못한 entry를 retryable 0으로 표시한다. AppSession의 매-frame
                // binding sync가 같은 label까지 포함한 완전본을 개별 재전송하므로 보상 RPC 자체가 실패해도
                // daemon 정책이 영구히 갈라지지 않는다.
                var retry_values = self.runtimes.valueIterator();
                while (retry_values.next()) |retry_entry| {
                    // **토글 축만** 되돌린다. 라벨 세대를 0 으로 낮추면 host 의 단조 검사에 걸려
                    // 다음 전송이 `stale_config` 로 거절된다.
                    if (retry_entry.notification_osc_applied_generation != self.notification_config_generation)
                        retry_entry.notification_osc_applied_generation = 0;
                }
                return err;
            };
            entry.notification_config_applied_generation = next_for_entry;
            entry.notification_osc_applied_generation = self.notification_config_generation;
        }
    }

    /// GUI의 현재 binding 표시 라벨을 daemon runtime metadata에 반영한다. 빈 라벨은 host의 runtime-ID fallback을
    /// 요청한다. 라벨은 UTF-8 codepoint를 자르지 않는 256-byte 상한으로 정규화하며, 같은 값은 RPC/generation을
    /// 만들지 않는다. generation은 runtime metadata별 축이므로 이 runtime만 전진해도 다른 runtime snapshot과 충돌하지
    /// 않는다. 이후 전역 notifications 토글은 각 entry가 보존한 라벨을 포함한 완전본을 다시 보낸다.
    pub fn configureNotificationBinding(
        self: *RemoteTermBackend,
        handle: RuntimeHandle,
        display_label: []const u8,
    ) client_mod.ClientError!void {
        const entry = self.runtimes.getPtr(handle) orelse return error.ProtocolError;
        const bounded = boundedNotificationLabel(display_label);
        if (std.mem.eql(u8, entry.notificationDisplayLabel(), bounded) and
            entry.notification_config_applied_generation != 0) return;
        // **전역 카운터를 올리지 않는다.** 이 runtime 의 세대만 전진시킨다 — 올리면 나머지 N-1 개가
        // stale 이 돼 다음 틱에 전원 재전송된다. 그것이 증폭의 원인이었다.
        const next_generation = std.math.add(u64, entry.notification_config_applied_generation, 1) catch
            return error.ProtocolError;
        self.notify_rpc_label_changed +%= 1;
        entry.runtime.updateNotificationConfig(next_generation, self.notifications_osc, bounded) catch |err| {
            self.notify_rpc_failed +%= 1;
            self.notify_rpc_last_error = @errorName(err);
            return err;
        };
        @memset(&entry.notification_display_label, 0);
        @memcpy(entry.notification_display_label[0..bounded.len], bounded);
        entry.notification_display_label_len = @intCast(bounded.len);
        entry.notification_config_applied_generation = next_generation;
    }

    /// restore-first attach-only backend가 같은 pool의 current host publication을 얻은 뒤 새 backend를 만들지 않고
    /// spawn owner로 승격한다. runtime map과 기존 N-1 lease는 그대로 유지한다.
    pub fn promoteToSpawnAndAttach(self: *RemoteTermBackend, pool: *AdapterPool) !void {
        if (self.host_pool != pool or pool.spawnHost() == null) return error.SpawnHostUnavailable;
        self.mode = .spawn_and_attach;
    }

    /// 남은 원격 runtime을 회수한다(각각 라우팅 표에서 detach + host terminate + client-side deinit). client connection과
    /// surface_runtime은 borrowed라 안 건드린다(소유는 caller).
    pub fn deinit(self: *RemoteTermBackend) void {
        if (self.host_reconnect_preparing) process_seal.fatalIntegrity(.proof_loss);
        if (self.host_reconnect_job != null) self.cancelHostReconnectForProcessShutdownNoFail();
        var it = self.runtimes.iterator();
        while (it.next()) |kv| {
            self.destroyRuntimeEntry(kv.key_ptr.*, kv.value_ptr.*, .terminate);
        }
        if (self.shutdown_reclaim_host_id != 0) {
            const pool = self.host_pool orelse process_seal.fatalIntegrity(.proof_loss);
            const adapter = pool.get(self.shutdown_reclaim_host_id) orelse
                process_seal.fatalIntegrity(.proof_loss);
            while (adapter.slot.retiredClientCount() != 0) {
                var reclaim: client_slot_mod.PreparedRetiredClientReclaim = .{};
                adapter.prepareRetiredClientReclaim(&reclaim) catch
                    process_seal.fatalIntegrity(.proof_loss);
                adapter.commitRetiredClientReclaimAtTickEndNoFail(&reclaim);
            }
            self.shutdown_reclaim_host_id = 0;
        }
        self.runtimes.deinit(self.allocator);
        // 미룬 닫기의 runtime 은 위 순회가 다른 runtime 과 함께 terminate·회수했다 — handle 목록만 남는다.
        self.reconnect_deferred_closes.deinit(self.allocator);
        if (self.reserved_runtime_count != 0 or self.close_operation_owner.active)
            process_seal.fatalIntegrity(.proof_loss);
        if (self.paused_paste_budget.initialized()) self.paused_paste_budget.deinit();
        self.releaseProductSingleton();
        self.* = undefined;
    }

    /// App Quit calls this while runtime entries still exist. It consumes every CR5 stage using
    /// the same state-specific cleanup as `deinit`, but defers retired Client reclamation until
    /// AppSession teardown has removed all runtime readers.
    pub fn cancelHostReconnectForProcessShutdownNoFail(self: *RemoteTermBackend) void {
        if (self.host_reconnect_preparing or self.shutdown_reclaim_host_id != 0)
            process_seal.fatalIntegrity(.proof_loss);
        const job = self.host_reconnect_job orelse process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
        if (job.state_raw == @backingInt(HostReconnectJobState.candidate_staged) or
            job.state_raw == @backingInt(HostReconnectJobState.mutation_sealed) or
            job.state_raw == @backingInt(HostReconnectJobState.controller_evidenced) or
            job.state_raw == @backingInt(HostReconnectJobState.controller_promoted))
        {
            const pool = self.host_pool orelse process_seal.fatalIntegrity(.proof_loss);
            const adapter = pool.get(job.host_id) orelse process_seal.fatalIntegrity(.proof_loss);
            const entry = self.runtimes.get(job.runtime_handle) orelse
                process_seal.fatalIntegrity(.proof_loss);
            if (job.state_raw == @backingInt(HostReconnectJobState.controller_evidenced)) {
                RemoteRuntime.backend_api.abortReconnectControllerEvidence(
                    entry.runtime,
                    adapter,
                    &job.replacement,
                    &job.reconnect,
                    job.stage.?,
                    job.controller_generation,
                ) catch process_seal.fatalIntegrity(.proof_loss);
            } else if (job.state_raw == @backingInt(HostReconnectJobState.controller_promoted)) {
                RemoteRuntime.backend_api.abortReconnectPromotedController(
                    entry.runtime,
                    adapter,
                    &job.replacement,
                    &job.reconnect,
                    job.stage.?,
                    job.controller_generation,
                ) catch process_seal.fatalIntegrity(.proof_loss);
            } else {
                RemoteRuntime.backend_api.abortReconnectObserverStage(
                    entry.runtime,
                    adapter,
                    &job.replacement,
                    &job.reconnect,
                    job.stage.?,
                    job.deadline.?.absolute,
                ) catch process_seal.fatalIntegrity(.proof_loss);
            }
            job.stage = null;
            self.shutdown_reclaim_host_id = job.host_id;
            job.state_raw = @backingInt(HostReconnectJobState.idle);
            job.seal = @as([32]u8, @splat(0));
            job.* = .{};
        } else if (job.state_raw == @backingInt(HostReconnectJobState.replacement_published) or
            job.state_raw == @backingInt(HostReconnectJobState.shared_replacement_published) or
            job.state_raw == @backingInt(HostReconnectJobState.runtime_transactions_complete) or
            job.state_raw == @backingInt(HostReconnectJobState.host_failure_complete) or
            job.state_raw == @backingInt(HostReconnectJobState.runtime_transactions_retained) or
            job.state_raw == @backingInt(HostReconnectJobState.candidate_failed) or
            job.state_raw == @backingInt(HostReconnectJobState.candidate_rejected) or
            job.state_raw == @backingInt(HostReconnectJobState.candidate_ended) or
            job.state_raw == @backingInt(HostReconnectJobState.authority_conflict) or
            job.state_raw == @backingInt(HostReconnectJobState.takeover_sent_unknown) or
            job.state_raw == @backingInt(HostReconnectJobState.pre_takeover_failed))
        {
            const pool = self.host_pool orelse process_seal.fatalIntegrity(.proof_loss);
            _ = pool.get(job.host_id) orelse process_seal.fatalIntegrity(.proof_loss);
            self.shutdown_reclaim_host_id = job.host_id;
            job.state_raw = @backingInt(HostReconnectJobState.idle);
            job.seal = @as([32]u8, @splat(0));
            job.* = .{};
        } else if (job.state_raw == @backingInt(HostReconnectJobState.replacement_failed)) {
            var owned = job.client;
            job.client = null;
            job.state_raw = @backingInt(HostReconnectJobState.idle);
            job.seal = @as([32]u8, @splat(0));
            job.* = .{};
            if (owned) |*client| client.deinit();
        } else {
            job.abort(self) catch process_seal.fatalIntegrity(.proof_loss);
        }
        self.host_reconnect_job = null;
        self.allocator.destroy(job);
    }

    /// AppHost의 process-global owner settlement는 남은 runtime을 terminate하는 일반 deinit을 준비 검사로 쓰지 않는다.
    /// 모든 AppSession이 자기 runtime을 이미 remove/detach했고 reservation/close operation도 없을 때만 true다.
    pub fn readyForProcessSettlement(self: *const RemoteTermBackend) bool {
        if (self.runtimes.count() != 0 or self.reserved_runtime_count != 0 or self.close_operation_owner.active or
            self.host_reconnect_preparing or self.host_reconnect_job != null)
            return false;
        return self.close_sweep == .inactive;
    }

    /// AppSession 전역 슬롯에 설치된 뒤에만 제품 singleton을 claim한다. 반환형 생성자 안에서 봉인하면
    /// 대입 이동이 final address를 바꾸므로, 이 호출의 exact 두 제품 caller가 설치와 publication 사이를 소유한다.
    pub fn claimProductSingleton(self: *RemoteTermBackend) !void {
        if (!std.meta.eql(self.singleton_owner, RemoteBackendSingletonOwner{})) return error.InvalidSingletonOwner;
        const ready = try process_seal.currentReadyIdentity();
        const thread_id: u64 = @intCast(std.Thread.getCurrentId());
        if (thread_id == 0) return error.InvalidSingletonOwner;
        while (!remote_backend_singleton_mutex.tryLock()) std.atomic.spinLoopHint();
        defer remote_backend_singleton_mutex.unlock();
        if (remote_backend_singleton_addr != 0) return error.RemoteBackendAlreadyClaimed;
        const generation = std.math.add(u64, remote_backend_singleton_generation, 1) catch
            return error.SingletonGenerationExhausted;
        self.singleton_owner = .{
            .pid = ready.pid,
            .process_nonce = ready.process_nonce,
            .thread_id = thread_id,
            .backend_addr = @intFromPtr(self),
            .owner_generation = generation,
            .lifecycle_raw = @backingInt(RemoteBackendSingletonLifecycle.claimed),
        };
        errdefer self.singleton_owner = .{};
        self.singleton_owner.seal = try remoteBackendSingletonSeal(&self.singleton_owner);
        if (!validRemoteBackendSingleton(&self.singleton_owner, @intFromPtr(self))) return error.InvalidSingletonOwner;
        try self.paused_paste_budget.initInPlace();
        errdefer self.paused_paste_budget = .{};
        remote_backend_singleton_generation = generation;
        remote_backend_singleton_addr = @intFromPtr(self);
    }

    /// Reconnect coordinator가 장기 backend pointer를 저장하지 않고 현재 canonical singleton을
    /// owner turn마다 다시 확인하는 좁은 projection gate다. runtime map은 읽거나 바꾸지 않는다.
    pub fn validateReconnectCoordinatorTarget(self: *RemoteTermBackend) !void {
        if (!validRemoteBackendSingleton(&self.singleton_owner, @intFromPtr(self)))
            return error.InvalidSingletonOwner;
        while (!remote_backend_singleton_mutex.tryLock()) std.atomic.spinLoopHint();
        defer remote_backend_singleton_mutex.unlock();
        if (remote_backend_singleton_addr != @intFromPtr(self) or
            remote_backend_singleton_generation != self.singleton_owner.owner_generation)
            return error.InvalidSingletonOwner;
    }

    pub fn singletonGenerationForCoordinator(self: *RemoteTermBackend) !u64 {
        try self.validateReconnectCoordinatorTarget();
        return self.singleton_owner.owner_generation;
    }

    /// Actual exact-host connect를 backend-owned job에 바로 이동한다. 성공 Client는 이 함수 밖으로 나오지 않으며,
    /// host pool의 같은 adapter가 후속 replacement를 수행할 때까지 job이 exact once 소유한다.
    pub fn beginHostReconnectConnect(
        self: *RemoteTermBackend,
        base_cache_dir: []const u8,
        host_id: u128,
        phase: attach_phase_deadline.PhaseDeadline,
    ) HostReconnectStart {
        self.validateReconnectCoordinatorTarget() catch return .invalid_authority;
        const pool = self.host_pool orelse return .invalid_authority;
        const adapter = pool.get(host_id) orelse return .invalid_authority;
        if (adapter.hostId() != host_id or phase.kind != .connect_hello or phase.absolute.remainingNs() <= 0)
            return .invalid_authority;
        if (self.app_quit_shutdown_deadline_ns != 0 or self.app_quit_routing_tombstoned or
            self.app_quit_connections_terminalized) return .invalid_authority;
        if (self.host_reconnect_preparing or self.host_reconnect_job != null) return .busy;
        self.host_reconnect_preparing = true;
        defer self.host_reconnect_preparing = false;
        const job = self.allocator.create(HostReconnectJob) catch return .{ .failed = .out_of_memory };
        var job_owned = true;
        defer if (job_owned) {
            self.host_reconnect_job = null;
            self.allocator.destroy(job);
        };
        job.* = .{};
        self.host_reconnect_job = job;
        job.prepareForConnect(self, host_id, phase) catch {
            job.* = .{};
            self.host_reconnect_job = null;
            return .invalid_authority;
        };
        if (builtin.is_test) if (B5TestState.cr5b_before_connect_hook) |hook| hook(self, job);
        var outcome = host_connect.connectExistingHostUntil(self.allocator, base_cache_dir, host_id, phase);
        const result: HostReconnectStart = switch (outcome) {
            .failed => |reason| .{ .failed = reason },
            .connected => |*connected| job.adoptConnected(self, host_id, phase, connected),
        };
        if (result != .connected) {
            self.host_reconnect_job = null;
            return result;
        }
        job_owned = false;
        logReconnectJobConnected(host_id, "connect");
        return .connected;
    }

    /// Adopts the c2 worker's already-connected Client without repeating connect/hello on the
    /// AppSession frame thread. Before allocation or ownership transfer, revalidate the exact
    /// pool generation, old connection generation, and every runtime's bound incident identity.
    /// Failure leaves `source` owned by the caller so the completion can abandon it exactly once.
    pub fn beginHostReconnectCandidate(
        self: *RemoteTermBackend,
        snapshot: reconnect_worker_owner.Snapshot,
        phase: attach_phase_deadline.PhaseDeadline,
        source: *client_mod.Client,
    ) HostReconnectStart {
        self.validateReconnectCoordinatorTarget() catch return .invalid_authority;
        const pool = self.host_pool orelse return .invalid_authority;
        const adapter = pool.get(snapshot.host_id) orelse return .invalid_authority;
        if (snapshot.host_id == 0 or snapshot.pool_membership_generation == 0 or
            snapshot.connection_generation == 0 or snapshot.incident_app_instance_nonce == 0 or
            snapshot.incident_sequence == 0 or snapshot.absolute_deadline_ns == 0 or
            pool.adapterGeneration(snapshot.host_id) != snapshot.pool_membership_generation or
            adapter.connectionGeneration() != snapshot.connection_generation or
            phase.kind != .connect_hello or phase.absolute.expires_at_ns != snapshot.absolute_deadline_ns or
            phase.absolute.remainingNs() <= 0 or source.fd < 0 or source.host_id != snapshot.host_id or
            !source.runtime_catchup_barrier_v1 or source.connection_profile != .gui)
            return .invalid_authority;
        if (self.app_quit_shutdown_deadline_ns != 0 or self.app_quit_routing_tombstoned or
            self.app_quit_connections_terminalized) return .invalid_authority;
        if (self.host_reconnect_preparing or self.host_reconnect_job != null) return .busy;

        var matching_count: usize = 0;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.host_id != snapshot.host_id) continue;
            if (RemoteRuntime.backend_api.confirmedRuntimeGone(entry.value_ptr.runtime) and
                !RemoteRuntime.backend_api.hasBoundReconnectAdmission(entry.value_ptr.runtime)) continue;
            if (entry.value_ptr.host_adapter_generation != snapshot.pool_membership_generation or
                !RemoteRuntime.backend_api.matchesBoundReconnectIdentity(
                    entry.value_ptr.runtime,
                    snapshot.host_id,
                    snapshot.pool_membership_generation,
                    snapshot.connection_generation,
                    snapshot.incident_app_instance_nonce,
                    snapshot.incident_sequence,
                )) return .invalid_authority;
            matching_count += 1;
        }
        if (matching_count == 0) return .invalid_authority;

        self.host_reconnect_preparing = true;
        defer self.host_reconnect_preparing = false;
        const job = self.allocator.create(HostReconnectJob) catch return .{ .failed = .out_of_memory };
        var job_owned = true;
        defer if (job_owned) {
            self.host_reconnect_job = null;
            self.allocator.destroy(job);
        };
        job.* = .{};
        self.host_reconnect_job = job;
        job.prepareForConnect(self, snapshot.host_id, phase) catch {
            job.* = .{};
            self.host_reconnect_job = null;
            return .invalid_authority;
        };
        const result = job.adoptConnected(self, snapshot.host_id, phase, source);
        if (result != .connected) {
            job.* = .{};
            self.host_reconnect_job = null;
            return result;
        }
        job_owned = false;
        logReconnectJobConnected(snapshot.host_id, "candidate");
        return .connected;
    }

    /// Coordinator facade: reconstructs the original absolute deadline from the sealed snapshot
    /// and moves the candidate into the existing CR5 job without exposing backend `io`.
    pub fn adoptReconnectCoordinatorCandidate(
        self: *RemoteTermBackend,
        snapshot: reconnect_worker_owner.Snapshot,
        source: *client_mod.Client,
    ) HostReconnectStart {
        const absolute = client_deadline.AbsoluteDeadline.fromAbsolute(
            self.io,
            snapshot.absolute_deadline_ns,
        ) catch return .invalid_authority;
        return self.beginHostReconnectCandidate(
            snapshot,
            attach_phase_deadline.PhaseDeadline.fromAbsolute(.connect_hello, absolute),
            source,
        );
    }

    pub fn abortHostReconnectConnect(self: *RemoteTermBackend) !void {
        try self.validateReconnectCoordinatorTarget();
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        try job.abort(self);
        self.host_reconnect_job = null;
        self.allocator.destroy(job);
    }

    /// 건너뜀이 **몇 틱 이어지면** 이상으로 보는가.
    ///
    /// 틱은 AppKit 타이머가 프레임마다 부르므로 **초로 환산하지 않는다** — 프레임률에 달렸고 앱이
    /// 놀 때는 더 느려진다. 기준은 시간이 아니라 전이 수다: 재접속 한 바퀴는 전이 8 단계이고 각 단계는
    /// 틱 하나를 쓰므로, 300 이면 정상 재접속보다 훨씬 길어 그 창에서는 안 걸린다.
    pub const not_live_skip_warn_ticks: u32 = 300;

    fn logNotLiveSkipStuck(handle: RuntimeHandle, ticks: u32) void {
        if (builtin.is_test) return;
        std.log.warn(
            "runtime attachment not live for {d} ticks: runtime_handle={x} — this pane stopped updating",
            .{ ticks, handle },
        );
    }

    fn logNotLiveSkipCleared(handle: RuntimeHandle, ticks: u32) void {
        if (builtin.is_test) return;
        std.log.info("runtime attachment live again after {d} ticks: runtime_handle={x}", .{ ticks, handle });
    }

    /// 재접속 job 이 **연결까지는 갔다**는 사실을 남긴다. `via` 는 새로 connect 했는지, 이미 잡아 둔
    /// candidate 를 채택했는지를 가른다.
    ///
    /// 이 줄이 없으면 incident 가 `disposition=reconnect` 로 남아도 admission→job 사슬 중 어디가 끊겼는지
    /// 가릴 수 없다. 2026-09-03 실측: 정지한 앱의 스택에서 `reconnect_product_tick` 이 19 샘플로 얕게만
    /// 돌았고(정상 재접속 중이면 그 아래 전이 프레임이 쌓인다) 활성 job 이 없었는데, job 이 **시작조차 안 된
    /// 것인지** 시작했다가 실패로 끝난 것인지 구분할 근거가 없었다.
    fn logReconnectJobConnected(host_id: u128, via: []const u8) void {
        if (builtin.is_test) return;
        std.log.info("reconnect job connected: host={x:0>32} via={s}", .{ host_id, via });
    }

    /// 재접속이 **어느 전이에서** 깨졌는지 남긴다. 실패 분기에서만 찍으므로 정상 경로에는 한 줄도 늘지 않는다.
    ///
    /// `state` 하나로 처방이 갈린다. `candidate_rejected`·`candidate_failed` 는 원장에서 `retry_old_valid`
    /// 로 접혀 다시 시도할 여지가 있지만, `takeover_sent_unknown`·`pre_takeover_failed` 는
    /// `takeover_sent_unknown` 으로 정착해 **의도적으로 재시도하지 않는다**(중복 takeover 방지). 앞의 것이면
    /// admission 재발급만으로 풀리고, 뒤의 것이면 `controller.status` 로 실제 소유를 먼저 확인하는 프로토콜
    /// 설계가 필요하다. `next_index` 는 몇 번째 runtime 에서 무너졌는지를, `runtime_handle` 은 그 대상을 짚는다.
    fn logReconnectRuntimeFailure(state: HostReconnectJobState, next_index: u32, runtime_handle: u64) void {
        if (builtin.is_test) return;
        std.log.err("reconnect runtime failed: state={s} next_index={d} runtime_handle={x}", .{
            @tagName(state), next_index, runtime_handle,
        });
    }

    /// 실패가 원장에서 **어떤 처분으로 접혔는지** 남긴다. `retry_reserved` 가 0 이 아니면 재시도 여지가 남은
    /// 것이고, 0 인 채 `frozen_unavailable` 만 늘었다면 그 runtime 들은 이 job 안에서 끝났다는 뜻이다.
    fn logReconnectTerminalSummary(summary: host_reconnect_runtime_ledger.TerminalSummary) void {
        if (builtin.is_test) return;
        std.log.err(
            "reconnect terminal: host={x:0>32} total={d} published_old={d} published_new={d} frozen={d} ended={d} retry_reserved={d}",
            .{
                summary.host_id,            summary.total, summary.published_old,  summary.published_new,
                summary.frozen_unavailable, summary.ended, summary.retry_reserved,
            },
        );
    }

    /// Advances exactly one existing CR5 closed-state transition. It never connects, waits, joins,
    /// or loops over multiple state-machine stages in one frame turn.
    pub fn progressHostReconnectOne(self: *RemoteTermBackend) !HostReconnectFrameProgress {
        try self.validateReconnectCoordinatorTarget();
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self)) return error.InvalidHostReconnectJob;
        const state = std.enums.fromInt(HostReconnectJobState, job.state_raw) orelse
            return error.InvalidHostReconnectJob;
        switch (state) {
            .connected => try self.prepareHostReconnectRuntimeRetirements(),
            .retirements_prepared => try self.prepareHostReconnectSharedReplacement(),
            .shared_replacement_reserved => try self.commitHostReconnectSharedReplacement(),
            .shared_replacement_published => {
                if (job.runtime_cursor.activeRow(job.runtimeRowsSlice() orelse
                    return error.InvalidHostReconnectJob) != null)
                {
                    _ = try self.beginNextHostReconnectRuntimeTransaction();
                } else {
                    _ = try self.completeHostReconnectRuntimeTransactions();
                }
            },
            .replacement_published => _ = self.prepareHostReconnectObserverStage(job.runtime_handle) catch |err| {
                // A sealed rejection/failure is progress: the next frame owns canonical settlement.
                // Unsealed errors still reach the coordinator's integrity boundary.
                if (job.valid(self) and
                    (job.state_raw == @backingInt(HostReconnectJobState.candidate_rejected) or
                        job.state_raw == @backingInt(HostReconnectJobState.candidate_ended) or
                        job.state_raw == @backingInt(HostReconnectJobState.candidate_failed)))
                    return .advanced;
                return err;
            },
            .candidate_staged => _ = try self.sealHostReconnectMutations(job.runtime_handle),
            .mutation_sealed => _ = self.executeHostReconnectTakeover(job.runtime_handle) catch |err| {
                if (job.valid(self) and job.state_raw != @backingInt(HostReconnectJobState.mutation_sealed))
                    return .advanced;
                return err;
            },
            .controller_evidenced => try self.promoteHostReconnectControllerBinding(job.runtime_handle),
            .controller_promoted => self.publishHostReconnectGeneration(job.runtime_handle) catch |err| {
                if (job.valid(self) and job.state_raw != @backingInt(HostReconnectJobState.controller_promoted))
                    return .advanced;
                return err;
            },
            .candidate_ended => try self.completeHostReconnectEndedRuntime(),
            .candidate_rejected, .authority_conflict, .takeover_sent_unknown, .pre_takeover_failed => {
                logReconnectRuntimeFailure(state, job.runtime_cursor.next_index, job.runtime_handle);
                _ = try self.failHostReconnectRuntimeTransactions();
            },
            .candidate_failed => {
                logReconnectRuntimeFailure(state, job.runtime_cursor.next_index, job.runtime_handle);
                if (job.runtime_cursor.next_index == 0) {
                    _ = try self.failHostReconnectRuntimeTransactions();
                } else {
                    _ = try self.failHostReconnectRuntimeTransactionsAfterSharedClientTerminal();
                }
            },
            .runtime_transactions_complete => {
                if (job.terminal_summary.?.retry_reserved == 0) return .completed_ready;
                // Failed rows still own the retired Client. Keep their sealed job until
                // Window close or runtime-first process shutdown consumes that obligation.
                job.state_raw = @backingInt(HostReconnectJobState.runtime_transactions_retained);
                job.seal = process_seal.hostReconnectJobSeal(job.pid, job.process_nonce, job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss)) catch
                    process_seal.fatalIntegrity(.proof_loss);
                if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
                return .retained_terminal_ready;
            },
            .host_failure_complete, .runtime_transactions_retained => return .retained_terminal_ready,
            .preparing, .replacement_failed, .idle => return error.InvalidHostReconnectJob,
        }
        return .advanced;
    }

    pub fn preflightHostReconnectTerminal(
        self: *RemoteTermBackend,
    ) !HostReconnectTerminalKind {
        try self.validateReconnectCoordinatorTarget();
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or job.terminal_summary == null or job.runtimeRowsSlice() == null)
            return error.InvalidHostReconnectJob;
        return switch (std.enums.fromInt(HostReconnectJobState, job.state_raw) orelse
            return error.InvalidHostReconnectJob) {
            .runtime_transactions_complete => if (job.terminal_summary.?.retry_reserved == 0) .completed else .retained_terminal,
            .host_failure_complete, .runtime_transactions_retained => .retained_terminal,
            else => error.InvalidHostReconnectJob,
        };
    }

    pub fn finalizeCompletedHostReconnectNoFail(self: *RemoteTermBackend) void {
        const job = self.host_reconnect_job orelse process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.runtime_transactions_complete) or
            job.terminal_summary == null or job.terminal_summary.?.retry_reserved != 0)
            process_seal.fatalIntegrity(.proof_loss);
        self.host_reconnect_job = null;
        job.* = .{};
        self.allocator.destroy(job);
    }

    /// CR5b-2a freezes every captured runtime before the shared Client is touched. A failure at
    /// row k releases rows 0..k-1 in reverse order and leaves the connected job reusable/abortable.
    pub fn prepareHostReconnectRuntimeRetirements(self: *RemoteTermBackend) anyerror!void {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or job.state_raw != @backingInt(HostReconnectJobState.connected))
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        if (@intFromPtr(adapter) != job.adapter_addr or
            adapter.connectionGeneration() != job.expected_connection_generation)
            return error.InvalidHostReconnectJob;

        var prepared_count: usize = 0;
        errdefer {
            var index = prepared_count;
            while (index > 0) {
                index -= 1;
                const row = job.runtime_rows[index];
                const entry = self.runtimes.get(row.identity.runtime_handle) orelse
                    process_seal.fatalIntegrity(.proof_loss);
                RemoteRuntime.backend_api.abortHostWideRetirement(
                    entry.runtime,
                    adapter,
                    @intFromPtr(job),
                    job.job_generation,
                ) catch process_seal.fatalIntegrity(.proof_loss);
            }
        }
        for (job.runtimeRowsSlice() orelse return error.InvalidHostReconnectJob) |row| {
            const entry = self.runtimes.get(row.identity.runtime_handle) orelse
                return error.InvalidHostReconnectJob;
            try RemoteRuntime.backend_api.prepareHostWideRetirement(
                entry.runtime,
                adapter,
                @intFromPtr(job),
                job.job_generation,
            );
            prepared_count += 1;
        }
        job.state_raw = @backingInt(HostReconnectJobState.retirements_prepared);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
    }

    /// CR5b-2b completes every fallible shared-Client preparation before the first runtime is
    /// changed. The reserved node has no Client payload; abort therefore preserves both Clients.
    pub fn prepareHostReconnectSharedReplacement(self: *RemoteTermBackend) anyerror!void {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.retirements_prepared))
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        if (@intFromPtr(adapter) != job.adapter_addr or
            adapter.connectionGeneration() != job.expected_connection_generation)
            return error.InvalidHostReconnectJob;
        const placeholder_generation = std.math.add(
            u64,
            job.expected_connection_generation,
            1,
        ) catch return error.InvalidHostReconnectJob;

        try adapter.prepareAdmissionClose(
            job.expected_connection_generation,
            &job.shared_admission,
        );
        var admission_prepared = true;
        errdefer if (admission_prepared)
            adapter.cancelAdmissionClose(&job.shared_admission) catch
                process_seal.fatalIntegrity(.proof_loss);
        try adapter.prepareRetirementCleanup(
            &job.shared_admission,
            placeholder_generation,
            &job.shared_cleanup,
        );
        var cleanup_prepared = true;
        errdefer if (cleanup_prepared)
            adapter.abortRetirementCleanup(&job.shared_cleanup) catch
                process_seal.fatalIntegrity(.proof_loss);
        try adapter.reserveClientReplacementNode(
            &job.shared_cleanup,
            &job.client.?,
            &job.replacement,
        );
        var replacement_reserved = true;
        errdefer if (replacement_reserved)
            adapter.abortReservedClientReplacementNode(
                &job.shared_cleanup,
                &job.client.?,
                &job.replacement,
            ) catch process_seal.fatalIntegrity(.proof_loss);

        job.runtime_cursor = try host_reconnect_runtime_transaction.Cursor.initial(
            job.runtimeSetJobIdentity(),
            job.runtimeRowsSlice() orelse return error.InvalidHostReconnectJob,
        );
        job.terminal_summary = null;

        job.state_raw = @backingInt(HostReconnectJobState.shared_replacement_reserved);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
        replacement_reserved = false;
        cleanup_prepared = false;
        admission_prepared = false;
    }

    pub fn commitHostReconnectSharedReplacement(self: *RemoteTermBackend) !void {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.shared_replacement_reserved))
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        if (@intFromPtr(adapter) != job.adapter_addr or
            adapter.connectionGeneration() != job.expected_connection_generation)
            return error.InvalidHostReconnectJob;

        // `job.valid` above is the last recoverable whole-set preflight. From the first runtime
        // transition onward every drift is common proof loss and no callback/allocation is allowed.
        for (job.runtimeRowsSlice() orelse process_seal.fatalIntegrity(.proof_loss)) |row| {
            const entry = self.runtimes.get(row.identity.runtime_handle) orelse
                process_seal.fatalIntegrity(.proof_loss);
            RemoteRuntime.backend_api.commitHostWideRetirementNoFail(
                entry.runtime,
                adapter,
                @intFromPtr(job),
                job.job_generation,
            );
            if (builtin.is_test and B5TestState.cr5b2b_runtime_commit_count <
                B5TestState.cr5b2b_retired_counts.len)
            {
                B5TestState.cr5b2b_retired_counts[B5TestState.cr5b2b_runtime_commit_count] =
                    adapter.slot.retiredClientCount();
                B5TestState.cr5b2b_runtime_commit_count += 1;
            }
        }
        adapter.commitAdmissionClose(&job.shared_admission) catch
            process_seal.fatalIntegrity(.proof_loss);
        adapter.preflightRetirementCleanup(
            &job.shared_admission,
            &job.shared_cleanup,
            job.replacement.next_connection_generation,
        ) catch process_seal.fatalIntegrity(.proof_loss);
        adapter.preflightRetirementDetach(
            &job.shared_admission,
            job.expected_connection_generation,
            job.replacement.next_connection_generation,
        ) catch process_seal.fatalIntegrity(.proof_loss);
        adapter.commitRetirementCleanupNoFail(
            &job.shared_admission,
            &job.shared_cleanup,
            job.replacement.next_connection_generation,
        );
        adapter.commitRetirementDetachNoFail(
            &job.shared_admission,
            job.expected_connection_generation,
            job.replacement.next_connection_generation,
        );
        adapter.finishRetirementCleanup(&job.shared_cleanup) catch
            process_seal.fatalIntegrity(.proof_loss);
        adapter.publishReservedClientReplacementAfterRetirementNoFail(
            &job.shared_cleanup,
            &job.client.?,
            &job.replacement,
        );
        job.client = null;
        job.shared_admission = .{};
        job.shared_cleanup = .{};
        job.state_raw = @backingInt(HostReconnectJobState.shared_replacement_published);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
    }

    /// Selects exactly the next sorted runtime row without replacing the shared Client again.
    /// The existing CR4 observer/takeover/publication entrypoints consume this one-row scratch.
    pub fn beginNextHostReconnectRuntimeTransaction(self: *RemoteTermBackend) !RuntimeHandle {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.shared_replacement_published))
            return error.InvalidHostReconnectJob;
        const rows = job.runtimeRowsSlice() orelse return error.InvalidHostReconnectJob;
        const identity = job.runtime_cursor.activeRow(rows) orelse return error.InvalidHostReconnectJob;
        const entry = self.runtimes.get(identity.runtime_handle) orelse return error.InvalidHostReconnectJob;
        if (@intFromPtr(entry.runtime) != identity.runtime_addr or
            entry.runtime_generation != identity.runtime_generation or entry.host_id != job.host_id or
            entry.host_adapter_generation != job.adapter_generation)
            return error.InvalidHostReconnectJob;
        job.runtime_handle = identity.runtime_handle;
        job.runtime_addr = identity.runtime_addr;
        job.runtime_generation = identity.runtime_generation;
        job.state_raw = @backingInt(HostReconnectJobState.replacement_published);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
        return identity.runtime_handle;
    }

    fn completeHostReconnectEndedRuntime(self: *RemoteTermBackend) !void {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or job.state_raw != @backingInt(HostReconnectJobState.candidate_ended))
            return error.InvalidHostReconnectJob;
        const rows = job.runtimeRowsSlice() orelse return error.InvalidHostReconnectJob;
        const identity = job.runtime_cursor.activeRow(rows) orelse return error.InvalidHostReconnectJob;
        if (identity.runtime_handle != job.runtime_handle) return error.InvalidHostReconnectJob;
        const entry = self.runtimes.get(identity.runtime_handle) orelse return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        try RemoteRuntime.backend_api.confirmObserverRuntimeGone(entry.runtime, adapter);
        job.runtime_cursor.commitEnded(job.runtime_rows[0..rows.len]) catch process_seal.fatalIntegrity(.proof_loss);
        job.runtime_rows_digest = HostReconnectJob.runtimeRowsDigest(rows);
        job.runtime_handle = 0;
        job.runtime_addr = 0;
        job.runtime_generation = 0;
        job.request_nonce = 0;
        job.candidate_failure_reason_raw = 0;
        job.reconnect = .{};
        job.stage = null;
        job.mutation_digest = @as([32]u8, @splat(0));
        job.controller_generation = 0;
        job.state_raw = @backingInt(HostReconnectJobState.shared_replacement_published);
        job.seal = process_seal.hostReconnectJobSeal(job.pid, job.process_nonce, job.sealInput() orelse
            process_seal.fatalIntegrity(.proof_loss)) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
    }

    /// After every runtime has either published its new generation or been forward-resolved, the
    /// shared retired Client can be reclaimed exactly once. Failure paths first release the active
    /// and untouched suffix generations; successful rows already released theirs at publication.
    fn settleHostReconnectSharedRetirementNoFail(
        self: *RemoteTermBackend,
        job: *HostReconnectJob,
        adapter: *host_adapter_mod.HostAdapter,
        first_unpublished_index: usize,
    ) void {
        const rows = job.runtimeRowsSlice() orelse process_seal.fatalIntegrity(.proof_loss);
        if (first_unpublished_index > rows.len) process_seal.fatalIntegrity(.proof_loss);
        for (rows[first_unpublished_index..]) |row| {
            const entry = self.runtimes.get(row.identity.runtime_handle) orelse
                process_seal.fatalIntegrity(.proof_loss);
            RemoteRuntime.backend_api.reclaimHostWideRetiringGenerationRetainingClient(
                entry.runtime,
                adapter,
            ) catch process_seal.fatalIntegrity(.proof_loss);
        }
        var client_reclaim: client_slot_mod.PreparedRetiredClientReclaim = .{};
        adapter.prepareRetiredClientReclaim(&client_reclaim) catch
            process_seal.fatalIntegrity(.proof_loss);
        adapter.commitRetiredClientReclaimAtTickEndNoFail(&client_reclaim);
        job.replacement = .{};
    }

    pub fn completeHostReconnectRuntimeTransactions(
        self: *RemoteTermBackend,
    ) !host_reconnect_runtime_ledger.TerminalSummary {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.shared_replacement_published))
            return error.InvalidHostReconnectJob;
        const summary = try job.runtime_cursor.finishSuccess(
            job.runtimeRowsSlice() orelse return error.InvalidHostReconnectJob,
        );
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        self.settleHostReconnectSharedRetirementNoFail(
            job,
            adapter,
            job.runtime_cursor.next_index,
        );
        job.terminal_summary = summary;
        logReconnectTerminalSummary(summary);
        job.state_raw = @backingInt(HostReconnectJobState.runtime_transactions_complete);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
        return summary;
    }

    /// Closes the active row and every untouched suffix after a typed post-publication failure.
    /// Earlier `published_new` rows are immutable: this transition only rewrites the active row
    /// and the still-pristine suffix, then tombstones the one-row CR4 scratch before sealing the
    /// allocation-free terminal summary.
    pub fn failHostReconnectRuntimeTransactions(
        self: *RemoteTermBackend,
    ) !host_reconnect_runtime_ledger.TerminalSummary {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or job.runtime_cursor.pristine())
            return error.InvalidHostReconnectJob;
        const failure_state = std.enums.fromInt(HostReconnectJobState, job.state_raw) orelse
            return error.InvalidHostReconnectJob;
        // A terminal shared-Client failure invalidates transport usability for every earlier
        // published row. Until the host-wide failure gate owns that all-row transition, never
        // seal those rows as `published_new/open`. A first-row failure has no earlier success and
        // can still close the whole set as frozen.
        if ((failure_state == .candidate_failed or failure_state == .takeover_sent_unknown or
            failure_state == .pre_takeover_failed) and job.runtime_cursor.next_index != 0)
            return error.InvalidHostReconnectJob;
        const disposition: host_reconnect_runtime_transaction.FailureDisposition = switch (failure_state) {
            .candidate_rejected, .candidate_failed => .retry_old_valid,
            .authority_conflict => .authority_conflict,
            .takeover_sent_unknown, .pre_takeover_failed => .takeover_sent_unknown,
            else => return error.InvalidHostReconnectJob,
        };
        const row_count = std.math.cast(usize, job.runtime_row_count) orelse
            return error.InvalidHostReconnectJob;
        const summary = try job.runtime_cursor.failAndResolveRemaining(
            job.runtime_rows[0..row_count],
            disposition,
        );
        job.runtime_rows_digest = HostReconnectJob.runtimeRowsDigest(
            job.runtimeRowsSlice() orelse process_seal.fatalIntegrity(.proof_loss),
        );
        job.runtime_handle = 0;
        job.runtime_addr = 0;
        job.runtime_generation = 0;
        job.request_nonce = 0;
        job.candidate_failure_reason_raw = 0;
        job.reconnect = .{};
        job.stage = null;
        job.mutation_digest = @as([32]u8, @splat(0));
        job.controller_generation = 0;
        job.terminal_summary = summary;
        job.state_raw = @backingInt(HostReconnectJobState.runtime_transactions_complete);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
        return summary;
    }

    /// A terminal shared transport invalidates every runtime on the connection, including rows
    /// that already published a new generation. Prepare all such rows first, publish unavailable
    /// in a no-fail suffix, then retain the terminal generations and retired Client under the retry
    /// job until runtime-first backend teardown can reclaim them in canonical order.
    pub fn failHostReconnectRuntimeTransactionsAfterSharedClientTerminal(
        self: *RemoteTermBackend,
    ) !host_reconnect_runtime_ledger.TerminalSummary {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or job.state_raw != @backingInt(HostReconnectJobState.candidate_failed) or
            job.runtime_cursor.next_index == 0)
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        const reason = job.candidateFailureReason() orelse return error.InvalidHostReconnectJob;
        try adapter.preflightAttachmentConnectionFailedClosed(reason);
        const rows = job.runtimeRowsSlice() orelse return error.InvalidHostReconnectJob;
        const published_count: usize = job.runtime_cursor.next_index;
        var prepared_count: usize = 0;
        errdefer for (rows[0..prepared_count]) |row| {
            if (row.local_raw == @backingInt(host_reconnect_runtime_ledger.LocalState.ended)) continue;
            const entry = self.runtimes.get(row.identity.runtime_handle) orelse
                process_seal.fatalIntegrity(.proof_loss);
            RemoteRuntime.backend_api.abortHostWideRetirement(
                entry.runtime,
                adapter,
                @intFromPtr(job),
                job.job_generation,
            ) catch process_seal.fatalIntegrity(.proof_loss);
        };
        for (rows[0..published_count], 0..) |row, index| {
            if (row.local_raw == @backingInt(host_reconnect_runtime_ledger.LocalState.ended)) {
                prepared_count = index + 1;
                continue;
            }
            const entry = self.runtimes.get(row.identity.runtime_handle) orelse
                return error.InvalidHostReconnectJob;
            try RemoteRuntime.backend_api.prepareHostWideRetirement(
                entry.runtime,
                adapter,
                @intFromPtr(job),
                job.job_generation,
            );
            prepared_count = index + 1;
        }
        for (rows[0..published_count]) |row| {
            if (row.local_raw == @backingInt(host_reconnect_runtime_ledger.LocalState.ended)) continue;
            const entry = self.runtimes.get(row.identity.runtime_handle) orelse
                process_seal.fatalIntegrity(.proof_loss);
            RemoteRuntime.backend_api.commitHostWideRetirementNoFail(
                entry.runtime,
                adapter,
                @intFromPtr(job),
                job.job_generation,
            );
        }
        prepared_count = 0;
        const summary = try job.runtime_cursor.failAllForTerminalConnection(
            job.runtime_rows[0..rows.len],
        );
        job.runtime_rows_digest = HostReconnectJob.runtimeRowsDigest(
            job.runtimeRowsSlice() orelse process_seal.fatalIntegrity(.proof_loss),
        );
        job.runtime_handle = 0;
        job.runtime_addr = 0;
        job.runtime_generation = 0;
        job.request_nonce = 0;
        job.reconnect = .{};
        job.stage = null;
        job.mutation_digest = @as([32]u8, @splat(0));
        job.controller_generation = 0;
        job.terminal_summary = summary;
        job.state_raw = @backingInt(HostReconnectJobState.host_failure_complete);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
        return summary;
    }

    /// Connected job의 fresh Client를 같은 HostAdapter의 next connection generation으로 exact once 게시한다.
    /// runtime의 old attachment/unavailable 전환과 ClientSlot publication은 RemoteRuntime owner leaf가 수행하고,
    /// published receipt는 후속 observer candidate가 소비할 수 있도록 job의 final address에 남긴다.
    pub fn publishHostReconnectReplacement(
        self: *RemoteTermBackend,
        runtime_handle: RuntimeHandle,
    ) anyerror!void {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or job.state_raw != @backingInt(HostReconnectJobState.connected))
            return error.InvalidHostReconnectJob;
        const entry = self.runtimes.get(runtime_handle) orelse return error.UnknownSurface;
        if (entry.host_id != job.host_id or entry.host_adapter_generation != job.adapter_generation)
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        if (@intFromPtr(adapter) != job.adapter_addr or
            adapter.connectionGeneration() != job.expected_connection_generation)
            return error.InvalidHostReconnectJob;

        const result = try RemoteRuntime.backend_api.publishReconnectClientReplacement(
            entry.runtime,
            adapter,
            &job.client.?,
            &job.replacement,
        );
        if (result == .forward_failed) {
            job.runtime_handle = runtime_handle;
            job.runtime_addr = @intFromPtr(entry.runtime);
            job.runtime_generation = entry.runtime_generation;
            job.state_raw = @backingInt(HostReconnectJobState.replacement_failed);
            job.seal = process_seal.hostReconnectJobSeal(
                job.pid,
                job.process_nonce,
                job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
            ) catch process_seal.fatalIntegrity(.proof_loss);
            if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
            return result.forward_failed;
        }
        job.client = null;
        job.runtime_handle = runtime_handle;
        job.runtime_addr = @intFromPtr(entry.runtime);
        job.runtime_generation = entry.runtime_generation;
        job.state_raw = @backingInt(HostReconnectJobState.replacement_published);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
    }

    /// Published replacement를 같은 job의 final-address observer candidate와 staged receipt로
    /// 확장한다. connect부터 이어진 absolute deadline을 재생성하지 않으며 성공·실패 모두 재시도를 닫는다.
    pub fn prepareHostReconnectObserverStage(
        self: *RemoteTermBackend,
        runtime_handle: RuntimeHandle,
    ) anyerror!*const catchup_stage_contract.PreparedStage {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.replacement_published) or
            runtime_handle != job.runtime_handle)
            return error.InvalidHostReconnectJob;
        const entry = self.runtimes.get(runtime_handle) orelse return error.UnknownSurface;
        if (@intFromPtr(entry.runtime) != job.runtime_addr or
            entry.runtime_generation != job.runtime_generation or entry.host_id != job.host_id or
            entry.host_adapter_generation != job.adapter_generation)
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        const deadline = job.deadline.?.absolute;
        self.host_reconnect_preparing = true;
        defer self.host_reconnect_preparing = false;
        if (deadline.remainingNs() <= 0) {
            self.sealHostReconnectCandidateFailure(job, adapter, 0, .read_timeout);
            return error.DeadlineExceeded;
        }
        var request_nonce: u128 = 0;
        self.io.randomSecure(std.mem.asBytes(&request_nonce)) catch |err| {
            self.sealHostReconnectCandidateFailure(job, adapter, 0, .local_resource_exhausted);
            return err;
        };
        if (request_nonce == 0) {
            self.sealHostReconnectCandidateFailure(job, adapter, 0, .local_invariant_violation);
            return error.InvalidHostReconnectJob;
        }
        const stage = RemoteRuntime.backend_api.prepareReconnectObserverStage(
            entry.runtime,
            adapter,
            &job.replacement,
            request_nonce,
            deadline,
            &job.reconnect,
        ) catch |err| {
            switch (classifyCandidatePrepareFailure(err)) {
                .rejected_usable => self.sealHostReconnectCandidateRejected(job, adapter, request_nonce),
                .confirmed_ended => {
                    self.sealHostReconnectCandidateRejected(job, adapter, request_nonce);
                    job.state_raw = @backingInt(HostReconnectJobState.candidate_ended);
                    job.seal = process_seal.hostReconnectJobSeal(job.pid, job.process_nonce, job.sealInput() orelse
                        process_seal.fatalIntegrity(.proof_loss)) catch process_seal.fatalIntegrity(.proof_loss);
                    if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
                },
                .terminal => |reason| self.sealHostReconnectCandidateFailure(job, adapter, request_nonce, reason),
            }
            return err;
        };
        job.request_nonce = request_nonce;
        job.candidate_failure_reason_raw = 0;
        job.stage = stage;
        job.state_raw = @backingInt(HostReconnectJobState.candidate_staged);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
        return stage;
    }

    /// Caught-up observer receipt 아래 stable queue를 exact once 동결한다. CR4a가 placeholder를
    /// 게시한 뒤 old mutation generation을 전진시키지 않았기 때문에 이 시점까지 새 mutation과
    /// queue pump는 0이고, 기존 payload만 metadata/paused-paste owner로 이동한다.
    pub fn sealHostReconnectMutations(
        self: *RemoteTermBackend,
        runtime_handle: RuntimeHandle,
    ) anyerror!reconnect_mutation_seal.SealResult {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.candidate_staged) or
            runtime_handle != job.runtime_handle)
            return error.InvalidHostReconnectJob;
        const entry = self.runtimes.get(runtime_handle) orelse return error.UnknownSurface;
        if (@intFromPtr(entry.runtime) != job.runtime_addr or
            entry.runtime_generation != job.runtime_generation or entry.host_id != job.host_id or
            entry.host_adapter_generation != job.adapter_generation)
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        if (!RemoteRuntime.backend_api.validateReconnectObserverStage(
            entry.runtime,
            adapter,
            &job.replacement,
            &job.reconnect,
            job.stage.?,
            job.deadline.?.absolute,
        )) return error.InvalidHostReconnectJob;
        const result = try RemoteRuntime.backend_api.sealReconnectMutations(
            entry.runtime,
            &self.paused_paste_budget,
        );
        job.mutation_digest = RemoteRuntime.backend_api.reconnectMutationSealDigest(entry.runtime) orelse
            process_seal.fatalIntegrity(.proof_loss);
        job.state_raw = @backingInt(HostReconnectJobState.mutation_sealed);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
        return result;
    }

    /// Stable mutation seal 뒤에만 status/CAS takeover를 한 번 실행한다. 어떤 closed outcome도
    /// mutation_sealed로 되돌아가지 않으므로 request 재시도 권위가 생기지 않는다.
    pub fn executeHostReconnectTakeover(
        self: *RemoteTermBackend,
        runtime_handle: RuntimeHandle,
    ) anyerror!generation_attachment_mod.GenerationAttachment.ControllerTransferOutcome {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.mutation_sealed) or
            runtime_handle != job.runtime_handle)
            return error.InvalidHostReconnectJob;
        const entry = self.runtimes.get(runtime_handle) orelse return error.UnknownSurface;
        if (@intFromPtr(entry.runtime) != job.runtime_addr or
            entry.runtime_generation != job.runtime_generation or entry.host_id != job.host_id or
            entry.host_adapter_generation != job.adapter_generation)
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        self.host_reconnect_preparing = true;
        defer self.host_reconnect_preparing = false;
        const outcome = try RemoteRuntime.backend_api.executeReconnectControllerTakeoverUntil(
            entry.runtime,
            adapter,
            &job.replacement,
            &job.reconnect,
            job.stage.?,
            job.deadline.?.absolute,
        );
        self.finishHostReconnectTakeoverOutcome(job, entry, adapter, outcome);
        return outcome;
    }

    /// CR4c C1 re-keys the already-evidenced observer candidate in place. It deliberately does
    /// not publish the RemoteGeneration, open the stable mutation owner, resize, or send input.
    pub fn promoteHostReconnectControllerBinding(
        self: *RemoteTermBackend,
        runtime_handle: RuntimeHandle,
    ) anyerror!void {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.controller_evidenced) or
            runtime_handle != job.runtime_handle)
            return error.InvalidHostReconnectJob;
        const entry = self.runtimes.get(runtime_handle) orelse return error.UnknownSurface;
        if (@intFromPtr(entry.runtime) != job.runtime_addr or
            entry.runtime_generation != job.runtime_generation or entry.host_id != job.host_id or
            entry.host_adapter_generation != job.adapter_generation)
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        self.host_reconnect_preparing = true;
        defer self.host_reconnect_preparing = false;
        try RemoteRuntime.backend_api.promoteReconnectControllerEvidence(
            entry.runtime,
            adapter,
            &job.replacement,
            &job.reconnect,
            job.stage.?,
            job.controller_generation,
        );
        job.state_raw = @backingInt(HostReconnectJobState.controller_promoted);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
    }

    /// CR4c C2: apply the local viewport to the unpublished controller candidate, then publish
    /// generation/screen, reopen only the new mutation epoch, and reclaim old generation/client
    /// in remote-first order. A successful return leaves no reconnect job behind.
    pub fn publishHostReconnectGeneration(
        self: *RemoteTermBackend,
        runtime_handle: RuntimeHandle,
    ) anyerror!void {
        try self.validateReconnectCoordinatorTarget();
        if (self.host_reconnect_preparing) return error.Busy;
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            job.state_raw != @backingInt(HostReconnectJobState.controller_promoted) or
            runtime_handle != job.runtime_handle)
            return error.InvalidHostReconnectJob;
        const entry = self.runtimes.get(runtime_handle) orelse return error.UnknownSurface;
        if (@intFromPtr(entry.runtime) != job.runtime_addr or
            entry.runtime_generation != job.runtime_generation or entry.host_id != job.host_id or
            entry.host_adapter_generation != job.adapter_generation)
            return error.InvalidHostReconnectJob;
        const pool = self.host_pool orelse return error.InvalidHostReconnectJob;
        const adapter = pool.get(job.host_id) orelse return error.InvalidHostReconnectJob;
        self.host_reconnect_preparing = true;
        defer self.host_reconnect_preparing = false;

        const size = RemoteRuntime.backend_api.forceReconnectCandidateResizeUntil(
            entry.runtime,
            adapter,
            &job.replacement,
            &job.reconnect,
            job.stage.?,
            job.controller_generation,
            job.deadline.?.absolute,
        ) catch |err| {
            const reason: @import("client_poison.zig").ConnectionReason = switch (err) {
                error.OutOfMemory, error.ResourceExhausted => .local_resource_exhausted,
                error.DeadlineExceeded => .read_timeout,
                else => .peer_contract_violation,
            };
            if (RemoteRuntime.backend_api.validateReconnectPromotedController(
                entry.runtime,
                adapter,
                &job.replacement,
                &job.reconnect,
                job.stage.?,
                job.controller_generation,
            )) {
                RemoteRuntime.backend_api.abortReconnectPromotedController(
                    entry.runtime,
                    adapter,
                    &job.replacement,
                    &job.reconnect,
                    job.stage.?,
                    job.controller_generation,
                ) catch process_seal.fatalIntegrity(.proof_loss);
            } else {
                RemoteRuntime.backend_api.abortReconnectPromotedControllerAfterTerminal(
                    entry.runtime,
                    adapter,
                    &job.replacement,
                    &job.reconnect,
                    job.stage.?,
                    job.controller_generation,
                ) catch process_seal.fatalIntegrity(.proof_loss);
            }
            const canonical_reason = adapter.failCloseAttachmentConnection(reason) catch
                process_seal.fatalIntegrity(.proof_loss);
            job.stage = null;
            job.controller_generation = 0;
            job.candidate_failure_reason_raw = @backingInt(canonical_reason) + 1;
            job.state_raw = @backingInt(HostReconnectJobState.candidate_failed);
            job.seal = process_seal.hostReconnectJobSeal(
                job.pid,
                job.process_nonce,
                job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
            ) catch process_seal.fatalIntegrity(.proof_loss);
            if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
            return err;
        };

        if (builtin.is_test and B5TestState.cr4c_publication_drift) {
            B5TestState.cr4c_publication_drift = false;
            job.controller_generation +%= 1;
        }

        const multi_runtime = !job.runtime_cursor.pristine();
        if (multi_runtime and job.runtime_cursor.activeRow(
            job.runtimeRowsSlice() orelse return error.InvalidHostReconnectJob,
        ) == null) return error.InvalidHostReconnectJob;
        if (multi_runtime) {
            RemoteRuntime.backend_api.publishReconnectPromotedCandidateRetainingSharedClient(
                entry.runtime,
                adapter,
                &job.replacement,
                &job.reconnect,
                job.stage.?,
                job.controller_generation,
                size,
            ) catch process_seal.fatalIntegrity(.proof_loss);
        } else {
            RemoteRuntime.backend_api.publishReconnectPromotedCandidate(
                entry.runtime,
                adapter,
                &job.replacement,
                &job.reconnect,
                job.stage.?,
                job.controller_generation,
                size,
            ) catch process_seal.fatalIntegrity(.proof_loss);
        }
        if (multi_runtime) {
            const row_count = std.math.cast(usize, job.runtime_row_count) orelse
                process_seal.fatalIntegrity(.proof_loss);
            job.runtime_cursor.commitPublishedNew(
                job.runtime_rows[0..row_count],
            ) catch process_seal.fatalIntegrity(.proof_loss);
            job.runtime_rows_digest = HostReconnectJob.runtimeRowsDigest(
                job.runtimeRowsSlice() orelse process_seal.fatalIntegrity(.proof_loss),
            );
            job.runtime_handle = 0;
            job.runtime_addr = 0;
            job.runtime_generation = 0;
            job.request_nonce = 0;
            job.candidate_failure_reason_raw = 0;
            job.reconnect = .{};
            job.stage = null;
            job.mutation_digest = @as([32]u8, @splat(0));
            job.controller_generation = 0;
            job.state_raw = @backingInt(HostReconnectJobState.shared_replacement_published);
            job.seal = process_seal.hostReconnectJobSeal(
                job.pid,
                job.process_nonce,
                job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
            ) catch process_seal.fatalIntegrity(.proof_loss);
            if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
            return;
        }
        job.stage = null;
        job.state_raw = @backingInt(HostReconnectJobState.idle);
        job.seal = @as([32]u8, @splat(0));
        job.* = .{};
        self.host_reconnect_job = null;
        self.allocator.destroy(job);
    }

    fn finishHostReconnectTakeoverOutcome(
        self: *RemoteTermBackend,
        job: *HostReconnectJob,
        entry: RuntimeEntry,
        adapter: *host_adapter_mod.HostAdapter,
        outcome: generation_attachment_mod.GenerationAttachment.ControllerTransferOutcome,
    ) void {
        if (self.host_reconnect_job != job or
            job.state_raw != @backingInt(HostReconnectJobState.mutation_sealed) or
            @intFromPtr(entry.runtime) != job.runtime_addr or
            entry.runtime_generation != job.runtime_generation or entry.host_id != job.host_id or
            entry.host_adapter_generation != job.adapter_generation or job.stage == null)
            process_seal.fatalIntegrity(.proof_loss);
        switch (outcome) {
            .new_controller_evidenced => |generation| {
                job.controller_generation = generation;
                job.state_raw = @backingInt(HostReconnectJobState.controller_evidenced);
            },
            .authority_conflict => {
                job.state_raw = @backingInt(HostReconnectJobState.authority_conflict);
            },
            .takeover_sent_unknown => {
                const reason = adapter.failCloseAttachmentConnection(.response_correlation_lost) catch
                    process_seal.fatalIntegrity(.proof_loss);
                job.candidate_failure_reason_raw = @backingInt(reason) + 1;
                job.state_raw = @backingInt(HostReconnectJobState.takeover_sent_unknown);
            },
            .pre_takeover_failed => {
                const reason = adapter.failCloseAttachmentConnection(.local_invariant_violation) catch
                    process_seal.fatalIntegrity(.proof_loss);
                job.candidate_failure_reason_raw = @backingInt(reason) + 1;
                job.state_raw = @backingInt(HostReconnectJobState.pre_takeover_failed);
            },
        }
        switch (outcome) {
            .new_controller_evidenced => {},
            .authority_conflict => {
                RemoteRuntime.backend_api.abortReconnectObserverStage(
                    entry.runtime,
                    adapter,
                    &job.replacement,
                    &job.reconnect,
                    job.stage.?,
                    job.deadline.?.absolute,
                ) catch process_seal.fatalIntegrity(.proof_loss);
                job.stage = null;
            },
            .takeover_sent_unknown, .pre_takeover_failed => {
                RemoteRuntime.backend_api.abortReconnectObserverStageForClosedOutcome(
                    entry.runtime,
                    adapter,
                    &job.replacement,
                    &job.reconnect,
                    job.stage.?,
                    job.deadline.?.absolute,
                ) catch process_seal.fatalIntegrity(.proof_loss);
                job.stage = null;
            },
        }
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
    }

    fn sealHostReconnectCandidateFailure(
        self: *RemoteTermBackend,
        job: *HostReconnectJob,
        adapter: *host_adapter_mod.HostAdapter,
        request_nonce: u128,
        reason: @import("client_poison.zig").ConnectionReason,
    ) void {
        if (self.host_reconnect_job != job or
            job.state_raw != @backingInt(HostReconnectJobState.replacement_published) or
            job.stage != null or !std.meta.eql(job.reconnect, remote_runtime.PreparedReconnect{}))
            process_seal.fatalIntegrity(.proof_loss);
        const canonical_reason = adapter.failCloseAttachmentConnection(reason) catch
            process_seal.fatalIntegrity(.proof_loss);
        job.request_nonce = request_nonce;
        job.candidate_failure_reason_raw = @backingInt(canonical_reason) + 1;
        job.state_raw = @backingInt(HostReconnectJobState.candidate_failed);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
    }

    fn sealHostReconnectCandidateRejected(
        self: *RemoteTermBackend,
        job: *HostReconnectJob,
        adapter: *host_adapter_mod.HostAdapter,
        request_nonce: u128,
    ) void {
        if (self.host_reconnect_job != job or request_nonce == 0 or
            job.state_raw != @backingInt(HostReconnectJobState.replacement_published) or
            job.stage != null or !std.meta.eql(job.reconnect, remote_runtime.PreparedReconnect{}))
            process_seal.fatalIntegrity(.proof_loss);
        adapter.preflightAttachmentConnectionUsable() catch process_seal.fatalIntegrity(.proof_loss);
        job.request_nonce = request_nonce;
        job.candidate_failure_reason_raw = 0;
        job.state_raw = @backingInt(HostReconnectJobState.candidate_rejected);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
    }

    pub fn directReleaseTarget(
        self: *RemoteTermBackend,
        runtime_handle: RuntimeHandle,
    ) !DirectReleaseTarget {
        try self.validateReconnectCoordinatorTarget();
        if (runtime_handle == 0) return error.UnknownSurface;
        const entry = self.runtimes.get(runtime_handle) orelse return error.UnknownSurface;
        const projection = try RemoteRuntime.backend_api.directReleaseProjection(entry.runtime);
        if (projection.host_id != entry.host_id or
            projection.host_adapter_generation != entry.host_adapter_generation)
            return error.StaleExternalEvent;
        return .{
            .runtime_handle = runtime_handle,
            .runtime_generation = entry.runtime_generation,
            .projection = projection,
        };
    }

    pub fn applyDirectReleaseTarget(self: *RemoteTermBackend, target: DirectReleaseTarget) !void {
        try self.validateReconnectCoordinatorTarget();
        const entry = self.runtimes.get(target.runtime_handle) orelse return error.UnknownSurface;
        if (entry.runtime_generation != target.runtime_generation or
            entry.host_id != target.projection.host_id or
            entry.host_adapter_generation != target.projection.host_adapter_generation)
            return error.StaleExternalEvent;
        try RemoteRuntime.backend_api.applyDirectReleaseProjection(entry.runtime, target.projection);
    }

    pub fn closeTransitionTarget(
        self: *RemoteTermBackend,
        runtime_handle: RuntimeHandle,
        event: remote_runtime.CloseEvent,
    ) !CloseTransitionTarget {
        try self.validateReconnectCoordinatorTarget();
        if (runtime_handle == 0) return error.UnknownSurface;
        const entry = self.runtimes.get(runtime_handle) orelse return error.UnknownSurface;
        return .{
            .runtime_handle = runtime_handle,
            .runtime_generation = entry.runtime_generation,
            .runtime_id = entry.runtime.appQuitRuntimeId(),
            .projection = try RemoteRuntime.backend_api.closeTransitionProjection(entry.runtime, event),
        };
    }

    pub fn applyCloseTransitionTarget(
        self: *RemoteTermBackend,
        target: CloseTransitionTarget,
    ) !void {
        try self.validateReconnectCoordinatorTarget();
        const entry = self.runtimes.get(target.runtime_handle) orelse return error.UnknownSurface;
        const runtime_id = entry.runtime.appQuitRuntimeId();
        if (entry.runtime_generation != target.runtime_generation or
            !std.mem.eql(u8, &runtime_id, &target.runtime_id))
            return error.StaleExternalEvent;
        // abort 계열 close 는 이 runtime 의 결속을 푼다. host 의 charge 를 쥔 anchor 라면 풀기 전에 형제에게 넘긴다.
        if (RemoteRuntime.backend_api.closeTransitionClearsBinding(target.projection))
            self.handOffReconnectChargeBeforeLeaveNoFail(entry.runtime, entry.host_id);
        try RemoteRuntime.backend_api.applyCloseTransitionProjection(entry.runtime, target.projection);
    }

    /// CR5d-2 bridge: the backend keeps the terminal summary/runtime rows private and supplies the
    /// canonical runtime generation for each AppSession-owned Window draft.  No topology mutation
    /// occurs here; the returned transaction is still consumed only by the AppSession coordinator.
    pub fn prepareHostReconnectWindowTransaction(
        self: *RemoteTermBackend,
        drafts: []const WindowBindingDraft,
        action: host_reconnect_window_transaction.ActionRequest,
        now_ns: u64,
    ) !*host_reconnect_window_transaction.Transaction {
        if (action.action_generation != 0) return error.InvalidHostReconnectJob;
        if (std.meta.eql(self.host_reconnect_window_owner, host_reconnect_window_transaction.Owner{}))
            try self.host_reconnect_window_owner.initInPlace(self.singleton_owner.owner_generation);
        if (!std.meta.eql(self.host_reconnect_window_transaction, host_reconnect_window_transaction.Transaction{}))
            try host_reconnect_window_transaction.recycleConsumed(
                &self.host_reconnect_window_owner,
                &self.host_reconnect_window_transaction,
            );
        var bindings: [host_reconnect_window_transaction.max_bindings]host_reconnect_window_transaction.WindowBinding = undefined;
        const projection = try self.fillWindowTransactionProjection(drafts, &bindings);
        var canonical_action = action;
        canonical_action.action_generation = std.math.add(
            u64,
            self.next_host_reconnect_window_action_generation,
            1,
        ) catch return error.InvalidHostReconnectJob;
        try host_reconnect_window_transaction.prepare(
            &self.host_reconnect_window_owner,
            &self.host_reconnect_window_transaction,
            projection.summary,
            projection.rows,
            bindings[0..projection.binding_count],
            canonical_action,
            now_ns,
        );
        self.next_host_reconnect_window_action_generation = canonical_action.action_generation;
        return &self.host_reconnect_window_transaction;
    }

    pub fn consumeHostReconnectWindowTransaction(
        self: *RemoteTermBackend,
        transaction: *host_reconnect_window_transaction.Transaction,
        drafts: []const WindowBindingDraft,
        now_ns: u64,
    ) !void {
        var bindings: [host_reconnect_window_transaction.max_bindings]host_reconnect_window_transaction.WindowBinding = undefined;
        const projection = try self.fillWindowTransactionProjection(drafts, &bindings);
        try host_reconnect_window_transaction.consume(
            &self.host_reconnect_window_owner,
            transaction,
            projection.summary,
            projection.rows,
            bindings[0..projection.binding_count],
            now_ns,
        );
    }

    /// The only CR5d close commit.  Both fallible authorities are checked before consuming the
    /// Window gesture; after consume, applying the already-projected reducer transition is a
    /// same-thread no-allocation suffix and any drift is common proof loss.
    pub fn commitHostReconnectWindowClose(
        self: *RemoteTermBackend,
        transaction: *host_reconnect_window_transaction.Transaction,
        drafts: []const WindowBindingDraft,
        now_ns: u64,
    ) !void {
        if (transaction.action.kind_raw != @backingInt(host_reconnect_window_transaction.ActionKind.close))
            return error.InvalidHostReconnectJob;
        const close_target = try self.closeTransitionTarget(
            transaction.action.target_runtime_handle,
            remote_runtime.CloseEvent.init(.abandon_to_inventory),
        );
        if (close_target.projection.decision_raw != @backingInt(reconnect_reducer.Decision.abandon_shell_to_inventory))
            return error.InvalidHostReconnectJob;
        try self.consumeHostReconnectWindowTransaction(transaction, drafts, now_ns);
        self.applyCloseTransitionTarget(close_target) catch process_seal.fatalIntegrity(.proof_loss);
    }

    /// Removes one Window-abandoned runtime from the terminal host-wide job and the client-side
    /// backend graph in one forward-only suffix. The host runtime is not terminated: discovery can
    /// admit it again from inventory, while the remaining Window bindings keep the same job.
    pub fn detachAbandonedWindowTerm(
        self: *RemoteTermBackend,
        runtime_handle: RuntimeHandle,
    ) void {
        self.validateReconnectCoordinatorTarget() catch process_seal.fatalIntegrity(.proof_loss);
        const transaction = &self.host_reconnect_window_transaction;
        const job = self.host_reconnect_job orelse process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self) or
            (job.state_raw != @backingInt(HostReconnectJobState.host_failure_complete) and
                job.state_raw != @backingInt(HostReconnectJobState.runtime_transactions_retained)) or
            !host_reconnect_window_transaction.consumedExact(
                &self.host_reconnect_window_owner,
                transaction,
            ) or
            transaction.action.target_runtime_handle != runtime_handle)
            process_seal.fatalIntegrity(.proof_loss);
        const rows = job.runtimeRowsSlice() orelse process_seal.fatalIntegrity(.proof_loss);
        if (rows.len <= 1) process_seal.fatalIntegrity(.proof_loss);

        var removed_index: ?usize = null;
        var next_rows: [host_reconnect_runtime_ledger.max_runtime_rows]host_reconnect_runtime_ledger.RuntimeRow = undefined;
        var next_count: usize = 0;
        for (rows, 0..) |row, index| {
            if (row.identity.runtime_handle == runtime_handle) {
                if (removed_index != null) process_seal.fatalIntegrity(.proof_loss);
                removed_index = index;
            } else {
                next_rows[next_count] = row;
                next_count += 1;
            }
        }
        _ = removed_index orelse process_seal.fatalIntegrity(.proof_loss);
        const entry = self.runtimes.get(runtime_handle) orelse
            process_seal.fatalIntegrity(.proof_loss);
        if (!RemoteRuntime.backend_api.hostReconnectAbandonedToInventoryExact(entry.runtime))
            process_seal.fatalIntegrity(.proof_loss);
        const next_summary = host_reconnect_runtime_ledger.summarizeTerminalRows(
            job.runtimeSetJobIdentity(),
            next_rows[0..next_count],
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (job.state_raw == @backingInt(HostReconnectJobState.host_failure_complete) and
            (next_summary.published_new != 0 or next_summary.frozen_unavailable != next_count))
            process_seal.fatalIntegrity(.proof_loss);

        @memcpy(job.runtime_rows[0..next_count], next_rows[0..next_count]);
        job.runtime_row_count = @intCast(next_count);
        job.runtime_cursor.next_index = @intCast(next_count);
        job.runtime_cursor.terminal_count = @intCast(next_count);
        job.runtime_rows_digest = HostReconnectJob.runtimeRowsDigest(job.runtime_rows[0..next_count]);
        job.terminal_summary = next_summary;
        self.surface_runtime.detachSurface(entry.runtime.surface.id);
        const removed = self.runtimes.fetchRemove(runtime_handle) orelse
            process_seal.fatalIntegrity(.proof_loss);
        if (removed.value.runtime != entry.runtime or removed.value.host_id != entry.host_id or
            removed.value.runtime_generation != entry.runtime_generation)
            process_seal.fatalIntegrity(.proof_loss);
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse process_seal.fatalIntegrity(.proof_loss),
        ) catch process_seal.fatalIntegrity(.proof_loss);
        if (!job.valid(self)) process_seal.fatalIntegrity(.proof_loss);
        // Only resource callbacks remain. The authoritative job/map projection above is already
        // fully committed, so reentry cannot observe a half-removed runtime row.
        self.handOffReconnectChargeBeforeLeaveNoFail(removed.value.runtime, removed.value.host_id);
        removed.value.runtime.detachClientSide();
        self.allocator.destroy(removed.value.runtime);
        if (self.host_pool) |pool| pool.release(removed.value.host_id);
    }

    pub fn revokeStaleHostReconnectWindowTransaction(
        self: *RemoteTermBackend,
        transaction: *host_reconnect_window_transaction.Transaction,
    ) !void {
        if (transaction != &self.host_reconnect_window_transaction) return error.InvalidHostReconnectJob;
        try host_reconnect_window_transaction.revokeStale(
            &self.host_reconnect_window_owner,
            transaction,
        );
    }

    fn fillWindowTransactionProjection(
        self: *RemoteTermBackend,
        drafts: []const WindowBindingDraft,
        bindings: *[host_reconnect_window_transaction.max_bindings]host_reconnect_window_transaction.WindowBinding,
    ) !WindowTransactionProjection {
        try self.validateReconnectCoordinatorTarget();
        const job = self.host_reconnect_job orelse return error.InvalidHostReconnectJob;
        if (!job.valid(self) or
            (job.state_raw != @backingInt(HostReconnectJobState.host_failure_complete) and
                job.state_raw != @backingInt(HostReconnectJobState.runtime_transactions_retained)))
            return error.InvalidHostReconnectJob;
        const rows = job.runtimeRowsSlice() orelse return error.InvalidHostReconnectJob;
        const summary = job.terminal_summary orelse return error.InvalidHostReconnectJob;
        if (drafts.len > host_reconnect_window_transaction.max_bindings)
            return error.InvalidHostReconnectJob;
        for (drafts, 0..) |draft, index| {
            if (draft.window_addr == 0 or draft.app_session_generation == 0 or
                draft.graph_generation == 0 or draft.runtime_handle == 0 or draft.surface_id == 0 or
                (index != 0 and drafts[index - 1].runtime_handle >= draft.runtime_handle))
                return error.InvalidHostReconnectJob;
        }
        // A pair of Windows may also contain remote Terms from another host.  The backend job is
        // the authority for this host's exact runtime set, so select its sorted rows from the
        // broader sorted Window projection instead of requiring every remote Term to belong to
        // this job.  Missing or duplicate matching bindings remain a closed rejection.
        var draft_index: usize = 0;
        for (rows, 0..) |row, index| {
            while (draft_index < drafts.len and
                drafts[draft_index].runtime_handle < row.identity.runtime_handle) : (draft_index += 1)
            {}
            if (draft_index == drafts.len or
                drafts[draft_index].runtime_handle != row.identity.runtime_handle)
                return error.InvalidHostReconnectJob;
            const draft = drafts[draft_index];
            if (draft_index + 1 < drafts.len and
                drafts[draft_index + 1].runtime_handle == draft.runtime_handle)
                return error.InvalidHostReconnectJob;
            const entry = self.runtimes.get(draft.runtime_handle) orelse return error.InvalidHostReconnectJob;
            if (entry.runtime_generation != row.identity.runtime_generation or
                @intFromPtr(entry.runtime) != row.identity.runtime_addr)
                return error.InvalidHostReconnectJob;
            bindings[index] = .{
                .window_addr = draft.window_addr,
                .app_session_generation = draft.app_session_generation,
                .graph_generation = draft.graph_generation,
                .runtime_handle = draft.runtime_handle,
                .runtime_generation = row.identity.runtime_generation,
                .surface_id = draft.surface_id,
            };
            draft_index += 1;
        }
        return .{ .summary = summary, .rows = rows, .binding_count = rows.len };
    }

    fn releaseProductSingleton(self: *RemoteTermBackend) void {
        if (std.meta.eql(self.singleton_owner, RemoteBackendSingletonOwner{})) return;
        if (!validRemoteBackendSingleton(&self.singleton_owner, @intFromPtr(self)))
            process_seal.fatalIntegrity(.proof_loss);
        while (!remote_backend_singleton_mutex.tryLock()) std.atomic.spinLoopHint();
        defer remote_backend_singleton_mutex.unlock();
        if (remote_backend_singleton_addr != @intFromPtr(self) or
            remote_backend_singleton_generation != self.singleton_owner.owner_generation)
            process_seal.fatalIntegrity(.proof_loss);
        self.singleton_owner.lifecycle_raw = @backingInt(RemoteBackendSingletonLifecycle.released);
        self.singleton_owner.seal = remoteBackendSingletonSeal(&self.singleton_owner) catch
            process_seal.fatalIntegrity(.proof_loss);
        remote_backend_singleton_addr = 0;
    }

    const DestroyMode = enum { terminate, detach };

    /// 떠나는 runtime 이 host admission 의 resident charge 를 쥐고 있으면, 떠나기 **전에** 같은 admission 의
    /// identity-only 형제(handle 최솟값)에게 넘긴다. 형제가 없으면 떠나는 runtime 의 teardown 이 직접
    /// 돌려준다. 이것이 없으면 anchor 탭을 닫은 뒤 남은 형제가 charge 0 으로 재접속을 계속한다.
    ///
    /// `leaving` 은 map 에 남아 있어도 되고(detach 경로) 이미 빠져 있어도 된다(close 경로) — 형제 후보에서
    /// 포인터로 제외한다. backend `deinit` 루프는 앞서 파괴한 항목이 map 에 남아 있으므로 부르지 않는다.
    fn handOffReconnectChargeBeforeLeaveNoFail(self: *RemoteTermBackend, leaving: *RemoteRuntime, host_id: u128) void {
        if (!RemoteRuntime.backend_api.boundReconnectCharged(leaving)) return;
        var heir: ?SelectedReconnectRuntime = null;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |row| {
            if (row.value_ptr.host_id != host_id or row.value_ptr.runtime == leaving) continue;
            RemoteRuntime.backend_api.preflightReconnectResidentChargeHandOff(leaving, row.value_ptr.runtime) catch continue;
            if (heir == null or row.key_ptr.* < heir.?.handle)
                heir = .{ .handle = row.key_ptr.*, .runtime = row.value_ptr.runtime };
        }
        const target = heir orelse return;
        RemoteRuntime.backend_api.handOffReconnectResidentChargeNoFail(leaving, target.runtime);
    }

    fn destroyRuntimeEntry(self: *RemoteTermBackend, handle: RuntimeHandle, entry: RuntimeEntry, mode: DestroyMode) void {
        if (builtin.is_test and B5TestState.skip_destroy) return;
        self.surface_runtime.detachSurface(handle);
        switch (mode) {
            .terminate => entry.runtime.deinit(),
            .detach => entry.runtime.detachClientSide(),
        }
        self.allocator.destroy(entry.runtime);
        if (self.host_pool) |pool| pool.release(entry.host_id);
    }

    /// GUI가 쓰는 계약 값(in-process와 동일 표면). ctx는 heap-pin된 backend를 가리켜야 한다(caller가 안정 주소 보장).
    pub fn backend(self: *RemoteTermBackend) TermRuntimeBackend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    pub fn reserveRuntimeAdmission(self: *RemoteTermBackend, out: *RuntimeAdmissionReservation) !void {
        if (!std.meta.eql(out.*, RuntimeAdmissionReservation{})) return error.InvalidReservation;
        if (self.runtimes.count() + self.reserved_runtime_count >= max_remote_backend_runtimes)
            return error.ResourceExhausted;
        self.next_admission_generation = std.math.add(u64, self.next_admission_generation, 1) catch
            return error.AdmissionGenerationExhausted;
        const ready = try process_seal.currentReadyIdentity();
        errdefer out.* = .{};
        out.* = .{
            .self_addr = @intFromPtr(out),
            .backend_addr = @intFromPtr(self),
            .pid = ready.pid,
            .process_nonce = ready.process_nonce,
            .thread_id = @intCast(std.Thread.getCurrentId()),
            .request_generation = self.next_admission_generation,
            .state_raw = 1,
        };
        out.seal = try runtimeAdmissionSeal(out);
        self.reserved_runtime_count += 1;
    }

    pub fn abortRuntimeAdmission(self: *RemoteTermBackend, reservation: *RuntimeAdmissionReservation) void {
        if (!self.validRuntimeAdmission(reservation) or self.reserved_runtime_count == 0)
            process_seal.fatalIntegrity(.proof_loss);
        self.reserved_runtime_count -= 1;
        reservation.state_raw = 3;
        reservation.seal = @as([32]u8, @splat(0));
    }

    fn consumeRuntimeAdmission(self: *RemoteTermBackend, reservation: *RuntimeAdmissionReservation) void {
        if (!self.validRuntimeAdmission(reservation) or self.reserved_runtime_count == 0)
            process_seal.fatalIntegrity(.proof_loss);
        self.reserved_runtime_count -= 1;
        reservation.state_raw = 2;
        reservation.seal = @as([32]u8, @splat(0));
    }

    fn validRuntimeAdmission(self: *const RemoteTermBackend, reservation: *const RuntimeAdmissionReservation) bool {
        const expected_seal = runtimeAdmissionSeal(reservation) catch return false;
        return reservation.self_addr == @intFromPtr(reservation) and reservation.backend_addr == @intFromPtr(self) and
            reservation.pid == process_seal.currentProcessId() and
            reservation.thread_id == @as(u64, @intCast(std.Thread.getCurrentId())) and
            reservation.request_generation != 0 and reservation.state_raw == 1 and
            std.crypto.timing_safe.eql(process_seal.CleanupSeal, expected_seal, reservation.seal);
    }

    fn runtimeAdmissionSeal(reservation: *const RuntimeAdmissionReservation) process_seal.ReadyError!process_seal.CleanupSeal {
        return process_seal.runtimeAdmissionSeal(reservation.pid, reservation.process_nonce, .{
            .self_addr = @intFromPtr(reservation),
            .backend_addr = reservation.backend_addr,
            .thread_id = reservation.thread_id,
            .request_generation = reservation.request_generation,
            .state_raw = reservation.state_raw,
        });
    }

    fn issueRuntimeGeneration(self: *RemoteTermBackend) !u64 {
        self.next_runtime_generation = std.math.add(u64, self.next_runtime_generation, 1) catch
            return error.RuntimeGenerationExhausted;
        if (self.next_runtime_generation == 0) return error.RuntimeGenerationExhausted;
        return self.next_runtime_generation;
    }

    pub fn maintenanceCloseTick(self: *RemoteTermBackend) CloseMaintenanceStats {
        var stats: CloseMaintenanceStats = .{};
        var receipts: [max_remote_backend_runtimes]close_contract.CloseScanReceipt = undefined;
        var receipt_count: usize = 0;
        {
            var iterator = self.runtimes.iterator();
            while (iterator.next()) |row| {
                stats.visited_count += 1;
                const authority = &row.value_ptr.runtime.close_authority;
                if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.pristine)) continue;
                if (!close_authority.valid(authority)) process_seal.fatalIntegrity(.proof_loss);
                receipts[receipt_count] = .{
                    .handle = row.key_ptr.*,
                    .runtime_generation = row.value_ptr.runtime_generation,
                    .close_request_generation = authority.close_request_generation,
                    .close_schedule_ticket = authority.close_schedule_ticket,
                };
                receipt_count += 1;
            }
        }
        if (builtin.is_test) {
            if (B5TestState.scan_hook) |hook| hook(self);
        }
        var selected: [16]close_contract.CloseScanReceipt = undefined;
        const selected_count = close_contract.selectCloseSweep(&self.close_sweep, receipts[0..receipt_count], &selected);
        stats.selected_count = selected_count;
        for (selected[0..selected_count]) |receipt| {
            const row = self.runtimes.get(receipt.handle) orelse continue;
            const authority = &row.runtime.close_authority;
            if (row.runtime_generation != receipt.runtime_generation or
                authority.close_request_generation != receipt.close_request_generation or
                authority.close_schedule_ticket != receipt.close_schedule_ticket) continue;
            if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.ready_remove)) {
                if (remove(self, receipt.handle) == .removed) stats.removed_count += 1;
                continue;
            }
            const kind: close_authority.CloseRequestKind = switch (authority.request_kind_raw) {
                1...3 => @fromBackingInt(@intCast(authority.request_kind_raw)),
                else => process_seal.fatalIntegrity(.proof_loss),
            };
            const disposition: close_authority.CloseDisposition = switch (authority.disposition_raw) {
                1...2 => @fromBackingInt(@intCast(authority.disposition_raw)),
                else => process_seal.fatalIntegrity(.proof_loss),
            };
            _ = self.requestRuntimeClose(receipt.handle, kind, disposition);
        }
        return stats;
    }

    /// AppSession frame이 모든 Term pump를 부르기 전에 원격 owner를 최대 16개만 선택한다.
    /// 각 Term pump는 여기서 준비한 summary를 소비하므로 같은 frame의 Busy owner를 다시 실행하지 않는다.
    /// 같은 런타임이 **몇 프레임째** live 가 아닌지 세고, 오래가면 한 줄 남긴다.
    ///
    /// 재접속 창의 짧은 건너뜀은 정상이라 안 남긴다 — 매 프레임 찍으면 그 줄이 쓸모를 잃는다.
    /// 상한을 넘겨 한 번 남긴 뒤에는 **회복할 때까지 다시 안 남긴다**(`noteIdleTurn` 과 같은 규칙:
    /// 정지가 이어지는 동안은 조용하고 전이 순간에만 남는다). 회복도 한 줄 남겨야 「그래서 풀렸나」를
    /// 로그만으로 답할 수 있다.
    fn noteNotLiveSkip(
        self: *RemoteTermBackend,
        skipped_min: RuntimeHandle,
        tracked_still_skipped: bool,
    ) void {
        // 쫓던 런타임이 **여전히** 건너뛰어지고 있으면 계속 센다 — 그 사이 다른 런타임이 같이 걸리든
        // 말든 상관없다. 이래야 여러 개가 걸린 상황에서도 하나가 붙박이로 멈춘 것을 잡아낸다.
        if (tracked_still_skipped) {
            self.not_live_skip_ticks +|= 1;
            if (self.not_live_skip_reported or self.not_live_skip_ticks < not_live_skip_warn_ticks) return;
            self.not_live_skip_reported = true;
            logNotLiveSkipStuck(self.not_live_skip_handle, self.not_live_skip_ticks);
            return;
        }
        if (self.not_live_skip_reported)
            logNotLiveSkipCleared(self.not_live_skip_handle, self.not_live_skip_ticks);
        self.not_live_skip_handle = skipped_min;
        self.not_live_skip_ticks = if (skipped_min == 0) 0 else 1;
        self.not_live_skip_reported = false;
    }

    fn orderRuntimeHandle(key: RuntimeHandle, item: RuntimeHandle) std.math.Order {
        return std.math.order(key, item);
    }

    /// 이번 tick 의 「이미지 채널 없음」 관측을 반영한다 — 없다가 생긴 순간에만 안내를 올린다(이미지 채널 §3.2, IC6b). null 은
    /// 이번 tick 에 「없음」을 못 봤고 바쁜 연결이 있어 「있음」도 확정하지 못했다는 뜻이다 — 아무것도 바꾸지 않는다. 채널이 돌아온
    /// 것을 보면 아직 띄우지 못한 안내도 거둔다(돌아온 뒤에 「표시할 수 없다」고 알리지 않게).
    fn noteImageChannelAvailability(self: *RemoteTermBackend, observed: ?bool) void {
        const unavailable = observed orelse return;
        if (unavailable and !self.image_channel_unavailable_seen) self.image_channel_notice_pending = true;
        if (!unavailable) self.image_channel_notice_pending = false;
        self.image_channel_unavailable_seen = unavailable;
    }

    /// 앱이 띄울 「이미지 채널 없음」 안내를 꺼낸다(한 번). 모달이 열려 있으면 앱은 꺼내지 않고 다음 tick 에 다시 본다.
    pub fn takeImageChannelUnavailableNotice(self: *RemoteTermBackend) bool {
        const pending = self.image_channel_notice_pending;
        self.image_channel_notice_pending = false;
        return pending;
    }

    pub fn maintenanceEventTick(self: *RemoteTermBackend) void {
        // 프레임 도장을 올린다 — 이 tick 안에서 같은 host Client 에 두 번째 «비었나» 질문이 poll 을 건너뛴다(`client.zig`).
        client_mod.advanceUiFrameStamp();
        var pending_iterator = self.runtimes.iterator();
        while (pending_iterator.next()) |row| {
            // 여러 AppSession window가 같은 backend를 순서대로 tick해도 앞 window가 만든 frame을 덮지 않는다.
            if (RemoteRuntime.backend_api.frameSummaryReady(row.value_ptr.runtime)) return;
        }
        var handles: [max_remote_backend_runtimes]RuntimeHandle = undefined;
        var handle_count: usize = 0;
        var skipped_min: RuntimeHandle = 0;
        var tracked_still_skipped = false;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |row| {
            // **attachment 가 live 가 아닌 런타임은 이 프레임에서 건너뛴다.** 재접속은 여러 프레임에
            // 걸친 상태 기계라, 은퇴를 준비한 attachment 가 아직 `backend.runtimes` 에 남은 창이 있다.
            // 그 창에서 펌프하면 payload 접근이 abort 한다 — 판정 출처는 `GenerationAttachment.isLive`
            // 하나다(여기서 lifecycle 을 다시 보지 않는 이유).
            if (RemoteRuntime.backend_api.confirmedRuntimeGone(row.value_ptr.runtime)) continue;
            if (!RemoteRuntime.backend_api.attachmentLive(row.value_ptr.runtime)) {
                // **가장 작은 handle 을 고른다.** `runtimes` 는 `AutoHashMap` 이라 반복 순서가 규정돼
                // 있지 않다 — 「처음 걸린 것」을 쓰면 건너뛴 런타임이 둘 이상일 때 매 틱 대상이 바뀌어
                // 연속 계수가 리셋되고 경고가 영영 안 뜬다.
                if (skipped_min == 0 or row.key_ptr.* < skipped_min) skipped_min = row.key_ptr.*;
                if (row.key_ptr.* == self.not_live_skip_handle) tracked_still_skipped = true;
                continue;
            }
            RemoteRuntime.backend_api.prepareFrameSummary(row.value_ptr.runtime);
            handles[handle_count] = row.key_ptr.*;
            handle_count += 1;
        }
        self.noteNotLiveSkip(skipped_min, tracked_still_skipped);
        if (handle_count == 0) {
            self.event_pump_cursor = 0;
            return;
        }
        std.mem.sort(RuntimeHandle, handles[0..handle_count], {}, std.sort.asc(RuntimeHandle));
        if (self.event_pump_cursor >= handle_count) self.event_pump_cursor = 0;

        // The first round-robin owner is the connection probe. Its ordinary pump either consumes
        // its own batch or demultiplexes a sibling batch into the sealed canonical Client queue.
        // Only after that real read may the queue provide a routing hint for the remaining slots.
        const probe_handle = handles[self.event_pump_cursor];
        const probe_entry = self.runtimes.get(probe_handle) orelse
            process_seal.fatalIntegrity(.proof_loss);
        client_idle_pump_evidence.recordSelectedOwner();
        RemoteRuntime.backend_api.storeFrameSummary(
            probe_entry.runtime,
            if (builtin.is_test and B5TestState.event_pump_hook != null)
                B5TestState.event_pump_hook.?(probe_handle, probe_entry.runtime)
            else
                drainRemoteNow(probe_entry.runtime),
        );

        var host_probes: [max_remote_backend_runtimes]HostProbe = undefined;
        var ready_hosts: [max_remote_backend_runtimes]u128 = undefined;
        var ready_host_count: usize = 0;
        for (handles[0..handle_count], 0..) |handle, index| {
            const entry = self.runtimes.get(handle) orelse
                process_seal.fatalIntegrity(.proof_loss);
            host_probes[index] = .{ .host_id = entry.host_id, .runtime = entry.runtime };
        }
        std.mem.sort(HostProbe, host_probes[0..handle_count], {}, hostProbeLessThan);
        var image_channel: ImageChannelTally = .{};
        for (host_probes[0..handle_count], 0..) |probe, index| {
            if (index != 0 and host_probes[index - 1].host_id == probe.host_id) continue;
            // host 의 연결 하나에 이미지 채널 펌프 한 번(이미지 채널 §6) — 화면 배치가 없는 tick 에도 release 가 host 원장을 돌린다.
            RemoteRuntime.backend_api.pumpImageChannel(probe.runtime);
            // 펌프가 채널을 잃었으면 바로 여기서 보인다 — 연결 때 이미 없던 것도 같다(§3.2).
            image_channel.add(RemoteRuntime.backend_api.imageChannelUnavailable(probe.runtime));
            if (RemoteRuntime.backend_api.hasAnyBufferedFrameWork(probe.runtime) catch false) {
                ready_hosts[ready_host_count] = probe.host_id;
                ready_host_count += 1;
            }
        }
        self.noteImageChannelAvailability(image_channel.verdict());
        var priority = @as([max_remote_backend_runtimes]bool, @splat(false));
        for (handles[0..handle_count], 0..) |handle, index| {
            const entry = self.runtimes.get(handle) orelse
                process_seal.fatalIntegrity(.proof_loss);
            priority[index] = RemoteRuntime.backend_api.hasImmediateFrameWork(entry.runtime);
            const host_ready = sortedHostsContain(ready_hosts[0..ready_host_count], entry.host_id);
            if (host_ready)
                priority[index] = priority[index] or
                    (RemoteRuntime.backend_api.hasBufferedFrameWork(entry.runtime) catch false);
        }
        var selected: [event_pump_contract.max_owners_per_frame]RuntimeHandle = undefined;
        const selection = event_pump_contract.selectAfterProbe(
            handles[0..handle_count],
            self.event_pump_cursor,
            priority[0..handle_count],
            &selected,
        ) catch process_seal.fatalIntegrity(.proof_loss);
        const selected_count = selection.count;
        _ = event_pump_contract.frameBudget(
            selected_count,
            selected_count * event_pump_contract.retained_parts_per_owner * protocol.max_control_json,
        ) catch process_seal.fatalIntegrity(.proof_loss);
        for (selected[1..selected_count]) |handle| {
            const entry = self.runtimes.get(handle) orelse
                process_seal.fatalIntegrity(.proof_loss);
            client_idle_pump_evidence.recordSelectedOwner();
            // **할 일이 없다고 증명된 조용한 owner 는 펌프하지 않는다.** 선택과 round-robin 커서는 그대로 두고
            // (계약: 16-owner cap·quiet 진행), 결과만 idle 펌프와 같은 빈 요약으로 남긴다. probe 와 priority owner 는
            // 늘 펌프한다. 증명 조건은 `backend_api.quietPumpProven` 이 진다 — 모르면 펌프한다.
            const handle_index = std.sort.binarySearch(RuntimeHandle, handles[0..handle_count], handle, orderRuntimeHandle) orelse
                process_seal.fatalIntegrity(.proof_loss);
            const proven_quiet = !priority[handle_index] and
                !(builtin.is_test and B5TestState.event_pump_hook != null) and
                RemoteRuntime.backend_api.quietPumpProven(entry.runtime);
            if (proven_quiet) client_idle_pump_evidence.recordQuietPumpSkipped();
            RemoteRuntime.backend_api.storeFrameSummary(
                entry.runtime,
                if (proven_quiet)
                    .{}
                else if (builtin.is_test and B5TestState.event_pump_hook != null)
                    B5TestState.event_pump_hook.?(handle, entry.runtime)
                else
                    drainRemoteNow(entry.runtime),
            );
        }
        self.event_pump_cursor = event_pump_contract.nextCursor(
            self.event_pump_cursor,
            handle_count,
            selection.round_robin_advanced,
        ) catch process_seal.fatalIntegrity(.proof_loss);
    }

    /// Process-global admission queue의 첫 sealed row를 actual stable runtime에 넘기는 유일한
    /// drain leaf다. ResidentLimit은 row를 다시 admitted로 돌려 다음 frame이 같은 요청을 재시도한다.
    pub fn drainReconnectAdmission(
        self: *RemoteTermBackend,
        admissions: *reconnect_admission_owner.Owner,
        budget: *reconnect_resident_budget.ReconnectAdmissionBudget,
    ) !ReconnectDrainResult {
        var dispatch: reconnect_admission_owner.PreparedReconnectDispatch = .{};
        admissions.prepareDispatch(&dispatch) catch |err| switch (err) {
            error.NotFound => return .idle,
            else => return err,
        };
        const result = try self.bindPreparedReconnectAdmission(&dispatch, admissions, budget);
        if (result == .started) {
            const projection: reconnect_admission_owner.Projection = .{
                .slot_index = dispatch.slot_index,
                .slot_generation = dispatch.slot_generation,
                .host_id = dispatch.host_id,
                .host_adapter_generation = dispatch.host_adapter_generation,
                .connection_generation = dispatch.connection_generation,
                .incident_id = dispatch.incident_id,
            };
            admissions.consumeScheduled(projection) catch
                process_seal.fatalIntegrity(.incident_authority);
        }
        return result;
    }

    /// c3b2a variant of the existing drain suffix. The caller already owns the final-address
    /// dispatch and keeps a successful row scheduled until its c1 reservation is committed.
    pub fn bindPreparedReconnectAdmission(
        self: *RemoteTermBackend,
        dispatch: *reconnect_admission_owner.PreparedReconnectDispatch,
        admissions: *reconnect_admission_owner.Owner,
        budget: *reconnect_resident_budget.ReconnectAdmissionBudget,
    ) !ReconnectDrainResult {
        var dispatch_settled = false;
        defer if (!dispatch_settled) admissions.settleDispatch(dispatch, .retry_later) catch
            process_seal.fatalIntegrity(.incident_authority);
        const projection = try admissions.preparedProjection(dispatch);
        var selected: [max_remote_backend_runtimes]SelectedReconnectRuntime = undefined;
        var selected_count: usize = 0;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |row| {
            if (row.value_ptr.host_id != projection.host_id) continue;
            if (RemoteRuntime.backend_api.confirmedRuntimeGone(row.value_ptr.runtime)) continue;
            if (row.value_ptr.host_adapter_generation != projection.host_adapter_generation or
                !RemoteRuntime.backend_api.matchesReconnectAdmission(row.value_ptr.runtime, projection))
            {
                admissions.settleDispatch(dispatch, .discarded_stale) catch
                    process_seal.fatalIntegrity(.incident_authority);
                dispatch_settled = true;
                return .discarded_stale;
            }
            selected[selected_count] = .{ .handle = row.key_ptr.*, .runtime = row.value_ptr.runtime };
            selected_count += 1;
        }
        // HashMap 순회 순서는 결정적이지 않다 — anchor 를 handle 최솟값으로 고정한다.
        std.mem.sort(SelectedReconnectRuntime, selected[0..selected_count], {}, SelectedReconnectRuntime.lessThan);
        if (selected_count == 0) {
            admissions.settleDispatch(dispatch, .discarded_stale) catch
                process_seal.fatalIntegrity(.incident_authority);
            dispatch_settled = true;
            return .discarded_stale;
        }
        for (selected[0..selected_count]) |row|
            RemoteRuntime.backend_api.preflightReconnectAdmission(row.runtime, projection) catch |err| switch (err) {
                error.Busy => {
                    admissions.settleDispatch(dispatch, .retry_later) catch
                        process_seal.fatalIntegrity(.incident_authority);
                    dispatch_settled = true;
                    return .retry_later;
                },
                error.StaleAdmission, error.InvalidAuthority => {
                    admissions.settleDispatch(dispatch, .discarded_stale) catch
                        process_seal.fatalIntegrity(.incident_authority);
                    dispatch_settled = true;
                    return .discarded_stale;
                },
                else => return err,
            };
        // 🔥 **host admission 하나 = resident charge 하나.** host 전체 재접속 job 은 runtime 을 직렬로
        // 처리해(`HostReconnectJob.reconnect` 하나, backend 의 `host_reconnect_job` 하나) 동시에 살아 있는
        // candidate 가 하나뿐이다. 예전에는 runtime 마다 최악치를 batch 로 잡아(runtime 수 × `max_entry_bytes`)
        // 빈 예산으로도 7개까지만 들어갔고, runtime 8개 이상인 host 는 `.retry_later` 를 영원히 반복했다
        // (2026-09-29 실측: 13개 host 가 poison 뒤 3분간 재접속 0회, 앱 재시작으로만 복구).
        if (!try budget.canReserveBatch(1, reconnect_resident_budget.max_entry_bytes)) {
            noteReconnectBudgetWait(projection.host_id, selected_count, try budget.snapshot());
            admissions.settleDispatch(dispatch, .retry_later) catch
                process_seal.fatalIntegrity(.incident_authority);
            dispatch_settled = true;
            return .retry_later;
        }
        RemoteRuntime.backend_api.bindReconnectAdmission(
            selected[0].runtime,
            budget,
            projection,
            reconnect_resident_budget.max_entry_bytes,
        ) catch process_seal.fatalIntegrity(.proof_loss);
        for (selected[1..selected_count]) |row| {
            RemoteRuntime.backend_api.bindReconnectAdmissionIdentity(
                row.runtime,
                budget,
                projection,
            ) catch process_seal.fatalIntegrity(.proof_loss);
        }
        admissions.settleDispatch(dispatch, .scheduled) catch
            process_seal.fatalIntegrity(.incident_authority);
        dispatch_settled = true;
        return .started;
    }

    const SelectedReconnectRuntime = struct {
        handle: RuntimeHandle,
        runtime: *RemoteRuntime,

        fn lessThan(_: void, a: SelectedReconnectRuntime, b: SelectedReconnectRuntime) bool {
            return a.handle < b.handle;
        }
    };

    comptime {
        // 빈 예산에는 charge 하나가 **항상** 들어가야 한다 — 아니면 어떤 host 도 재접속을 시작하지 못한다.
        if (reconnect_resident_budget.max_entry_bytes > reconnect_resident_budget.max_policy_bytes or
            reconnect_resident_budget.max_active_entries < 1)
            @compileError("reconnect admission budget must always fit one host charge");
    }

    /// 예산이 다른 host 의 재접속으로 차서 기다리는 중임을 **값이 바뀔 때만** 한 줄 남긴다. `turnOne` 은
    /// `.retry_later` 를 진행으로 세어 idle 진단(`reconnect turn idle`)도 찍히지 않으므로, 이 줄이 없으면
    /// 기다리는 것과 멈춘 것을 로그로 가를 수 없다(2026-09-29 실측: 3분간 재접속 흔적 0줄).
    fn noteReconnectBudgetWait(host_id: u128, runtime_count: usize, snapshot: reconnect_resident_budget.Snapshot) void {
        if (builtin.is_test) return;
        const Last = struct {
            var host: u128 = 0;
            var live_entries: usize = std.math.maxInt(usize);
        };
        if (Last.host == host_id and Last.live_entries == snapshot.live_entries) return;
        Last.host = host_id;
        Last.live_entries = snapshot.live_entries;
        std.log.warn(
            "reconnect admission waiting for resident budget: host={x:0>32} runtimes={d} live_entries={d} live_bytes={d}",
            .{ host_id, runtime_count, snapshot.live_entries, snapshot.live_bytes },
        );
    }

    /// 끊겼는데 incident 로 게시되지 않은 host 연결 하나. 앱 전역 재접속 tick 이 게시해 admission 을 만든다.
    ///
    /// **진행 중인 재접속이 있으면 고르지 않는다.** 같은 host 의 admission 이 묶인 동안 새 incident 를 넣으면 coordinator 가 앞 job 에 합쳐
    /// 소비해 버리고, job 이 끝난 뒤에는 다시 붙일 근거가 남지 않는다. 끝난 job 이 남아 있는 동안(`.busy`)도 같다. 놓치는 것은 없다 —
    /// 게시되지 않은 채 남으므로 job 이 사라진 다음 tick 에 다시 고른다.
    pub fn unpublishedPoisonAdapter(self: *RemoteTermBackend) ?*host_adapter_mod.HostAdapter {
        if (self.app_quit_shutdown_deadline_ns != 0 or self.app_quit_routing_tombstoned or
            self.app_quit_connections_terminalized) return null;
        if (self.host_reconnect_preparing or self.host_reconnect_job != null) return null;
        const pool = self.host_pool orelse return null;
        // 매 frame 돈다. host 는 보통 하나이므로 같은 host 를 runtime 수만큼 다시 묻지 않는다.
        var checked_host: u128 = 0;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |row| {
            const host_id = row.value_ptr.host_id;
            if (host_id == checked_host) continue;
            checked_host = host_id;
            const adapter = pool.get(host_id) orelse continue;
            if (adapter.unpublishedPoisonReason() == null) continue;
            if (self.hostAcceptsReconnectAdmission(host_id, pool.adapterGeneration(host_id) orelse continue))
                return adapter;
        }
        return null;
    }

    /// 게시하면 `bindPreparedReconnectAdmission` 이 버리지 않고 받을 host 인가. 게시는 한 번뿐이라 버려질 때 하면 되돌릴 수 없다.
    fn hostAcceptsReconnectAdmission(self: *RemoteTermBackend, host_id: u128, adapter_generation: u64) bool {
        var live = false;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |row| {
            if (row.value_ptr.host_id != host_id) continue;
            if (RemoteRuntime.backend_api.hasBoundReconnectAdmission(row.value_ptr.runtime)) return false;
            if (RemoteRuntime.backend_api.confirmedRuntimeGone(row.value_ptr.runtime)) continue;
            if (row.value_ptr.host_adapter_generation != adapter_generation) return false;
            live = true;
        }
        return live;
    }

    /// Coalescing never binds a second resident lease. It is legal only while every same-host
    /// runtime still carries the first c1 snapshot's exact admission identity, and exactly one of
    /// them carries the host's single resident charge.
    pub fn validateBoundReconnectSnapshot(
        self: *RemoteTermBackend,
        snapshot: reconnect_worker_owner.Snapshot,
    ) !void {
        try self.validateReconnectCoordinatorTarget();
        var count: usize = 0;
        var charged: usize = 0;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |row| {
            if (row.value_ptr.host_id != snapshot.host_id) continue;
            if (RemoteRuntime.backend_api.confirmedRuntimeGone(row.value_ptr.runtime) and
                !RemoteRuntime.backend_api.hasBoundReconnectAdmission(row.value_ptr.runtime)) continue;
            if (row.value_ptr.host_adapter_generation != snapshot.pool_membership_generation or
                !RemoteRuntime.backend_api.matchesBoundReconnectIdentity(
                    row.value_ptr.runtime,
                    snapshot.host_id,
                    snapshot.pool_membership_generation,
                    snapshot.connection_generation,
                    snapshot.incident_app_instance_nonce,
                    snapshot.incident_sequence,
                ))
                return error.StaleAdmission;
            if (RemoteRuntime.backend_api.boundReconnectCharged(row.value_ptr.runtime)) charged += 1;
            count += 1;
        }
        if (count == 0) return error.StaleAdmission;
        if (charged != 1) return error.InvalidAuthority;
    }

    /// Preflight every same-host resident admission before the first lease release. This remains
    /// valid after CR5 changes the current connection generation because the stored admission and
    /// lease, rather than mutable connection state, are the terminal settlement authority.
    pub fn preflightBoundReconnectSnapshotSettlement(
        self: *RemoteTermBackend,
        snapshot: reconnect_worker_owner.Snapshot,
        budget: *reconnect_resident_budget.ReconnectAdmissionBudget,
    ) !void {
        try self.validateReconnectCoordinatorTarget();
        var count: usize = 0;
        var charged: usize = 0;
        var preflight = self.runtimes.iterator();
        while (preflight.next()) |row| {
            if (row.value_ptr.host_id != snapshot.host_id) continue;
            if (RemoteRuntime.backend_api.confirmedRuntimeGone(row.value_ptr.runtime) and
                !RemoteRuntime.backend_api.hasBoundReconnectAdmission(row.value_ptr.runtime)) continue;
            if (row.value_ptr.host_adapter_generation != snapshot.pool_membership_generation)
                return error.StaleAdmission;
            try RemoteRuntime.backend_api.preflightBoundReconnectSettlement(
                row.value_ptr.runtime,
                budget,
                snapshot.host_id,
                snapshot.pool_membership_generation,
                snapshot.connection_generation,
                snapshot.incident_app_instance_nonce,
                snapshot.incident_sequence,
            );
            if (RemoteRuntime.backend_api.boundReconnectCharged(row.value_ptr.runtime)) charged += 1;
            count += 1;
        }
        if (count == 0) return error.StaleAdmission;
        if (charged != 1) return error.InvalidAuthority;
    }

    pub fn settleBoundReconnectSnapshotNoFail(
        self: *RemoteTermBackend,
        snapshot: reconnect_worker_owner.Snapshot,
        budget: *reconnect_resident_budget.ReconnectAdmissionBudget,
    ) void {
        var settle = self.runtimes.iterator();
        while (settle.next()) |row| {
            if (row.value_ptr.host_id != snapshot.host_id) continue;
            if (RemoteRuntime.backend_api.confirmedRuntimeGone(row.value_ptr.runtime) and
                !RemoteRuntime.backend_api.hasBoundReconnectAdmission(row.value_ptr.runtime)) continue;
            RemoteRuntime.backend_api.settleBoundReconnectAdmissionNoFail(row.value_ptr.runtime, budget);
        }
    }

    pub fn settleBoundReconnectSnapshot(
        self: *RemoteTermBackend,
        snapshot: reconnect_worker_owner.Snapshot,
        budget: *reconnect_resident_budget.ReconnectAdmissionBudget,
    ) !void {
        try self.preflightBoundReconnectSnapshotSettlement(snapshot, budget);
        self.settleBoundReconnectSnapshotNoFail(snapshot, budget);
    }

    /// app-quit은 Runtime graph를 해제하기 전에 target host별 shared data connection을 한 번만 terminalize한다.
    /// 모든 host를 먼저 preflight하므로 한 host의 Busy가 앞 host fd만 닫는 partial suffix를 만들지 않는다.
    pub fn terminalizeSharedConnectionsNoDestroy(self: *RemoteTermBackend) bool {
        if (self.app_quit_connections_terminalized) return true;
        if (!self.app_quit_routing_tombstoned) return false;
        if (self.close_operation_owner.active) return false;
        if (builtin.is_test) B5TestState.app_quit_runtime_count_at_terminalize = self.runtimes.count();
        if (self.host_pool == null) {
            const client = self.client orelse {
                if (self.runtimes.count() != 0) return false;
                self.app_quit_connections_terminalized = true;
                return true;
            };
            if (!client.canTerminalizeSharedConnectionNoDestroy()) return false;
            if (!client.terminalizeSharedConnectionNoDestroy()) process_seal.fatalIntegrity(.proof_loss);
            self.app_quit_connections_terminalized = true;
            return true;
        }

        var host_ids: [max_remote_backend_runtimes]u128 = undefined;
        var host_count: usize = 0;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |entry| {
            const host_id = entry.value_ptr.host_id;
            var seen = false;
            for (host_ids[0..host_count]) |existing| if (existing == host_id) {
                seen = true;
                break;
            };
            if (seen) continue;
            host_ids[host_count] = host_id;
            host_count += 1;
        }
        for (host_ids[0..host_count]) |host_id| {
            const adapter = self.host_pool.?.get(host_id) orelse process_seal.fatalIntegrity(.proof_loss);
            if (!adapter.canTerminalizeSharedConnectionNoDestroy()) return false;
        }
        for (host_ids[0..host_count]) |host_id| {
            const adapter = self.host_pool.?.get(host_id) orelse process_seal.fatalIntegrity(.proof_loss);
            if (!adapter.terminalizeSharedConnectionNoDestroy()) process_seal.fatalIntegrity(.proof_loss);
        }
        self.app_quit_connections_terminalized = true;
        return true;
    }

    /// data fd가 닫힌 뒤 각 Runtime의 이미 게시된 Pending을 정산한다. 새 event를 take하지 않으며,
    /// 하나라도 아직 Busy이면 map과 Runtime을 그대로 둬 다음 owner-thread tick이 같은 graph를 재시도하게 한다.
    pub fn settlePendingOwnersForAppQuit(self: *RemoteTermBackend) bool {
        if (self.app_quit_owner_graphs_settled) return true;
        if (!self.app_quit_connections_terminalized) return false;

        var it = self.runtimes.valueIterator();
        while (it.next()) |entry| {
            if (entry.runtime.advancePendingEventForClose() != .complete) return false;
            if (builtin.is_test) {
                if (remote_runtime.testing_api.appQuitOwnerSnapshot(entry.runtime)) |snapshot| {
                    if (snapshot.pending_idle and snapshot.owner_pristine and snapshot.correlation_pristine and
                        snapshot.event_generation_mirror == 0)
                        B5TestState.app_quit_pending_idle_count += 1;
                } else |_| {}
            }
        }
        if (builtin.is_test) B5TestState.app_quit_runtime_count_at_owner_settlement = self.runtimes.count();
        self.app_quit_owner_graphs_settled = true;
        return true;
    }

    /// 첫 app-quit routing tombstone이 current와 previous target 모두가 공유할 절대 deadline을 한 번만 만든다.
    /// 후속 창 teardown은 같은 값을 재사용하며 target별 clock 재시작을 허용하지 않는다.
    pub fn beginAppQuitShutdown(self: *RemoteTermBackend, now_ns: i128) bool {
        if (self.app_quit_shutdown_deadline_ns != 0)
            return self.app_quit_shutdown_started_at_ns != 0;
        if (self.app_quit_routing_tombstoned or self.host_reconnect_preparing or
            self.host_reconnect_job != null or now_ns <= 0 or now_ns > std.math.maxInt(u64)) return false;
        const started_at_ns: u64 = @intCast(now_ns);
        const deadline_ns = std.math.add(u64, started_at_ns, 15 * std.time.ns_per_s) catch
            process_seal.fatalIntegrity(.proof_loss);
        self.app_quit_shutdown_started_at_ns = started_at_ns;
        self.app_quit_shutdown_deadline_ns = deadline_ns;
        return true;
    }

    /// shutdown connector와 target attempt authority는 이 값만 소비한다. target별 상대 timeout 계산은 금지한다.
    pub fn appQuitShutdownDeadline(self: *const RemoteTermBackend) ?u64 {
        return if (self.app_quit_shutdown_started_at_ns != 0 and self.app_quit_shutdown_deadline_ns != 0)
            self.app_quit_shutdown_deadline_ns
        else
            null;
    }

    /// end-all 확인은 모든 target을 먼저 검증한 뒤 close ticket, routing tombstone, shutdown authority를
    /// allocation/callback 없는 한 suffix에서 함께 게시한다. 반환한 개수가 AppSession cursor의 닫힌 범위다.
    /// 셸이 끝나 `finish_after_termination`으로 ready_remove에 이른 runtime은 target이 아니다 — 끝낼 것이 없고, 그
    /// Term의 창 teardown이 같은 finish(`term_ops.finishIfRequested`)와 `remove`로 거둔다. 전에는 이런 runtime 하나
    /// (시작 직후 종료로 유지한 창 · 다운로드로 숨겨 쥔 세션)만 있어도 pristine이 아니라 거부돼 exit 86이었다(2026-10-09
    /// 실측). 그 밖의 non-pristine은 지금처럼 거부한다. 끝난 runtime만 있으면 backend 상태(종료 deadline 등)를 건드리지
    /// 않고 0을 돌려준다 — 세워 두면 종료가 취소된 뒤 재접속이 막히고 다음 end-all이 낡은 deadline을 쓴다.
    pub fn prepareAppQuitEndAll(self: *RemoteTermBackend, now_ns: i128) !u32 {
        if (self.app_quit_target_count != 0 or self.app_quit_first_ticket != 0)
            return self.app_quit_target_count;
        if (self.runtimes.count() == 0) {
            if (!self.beginAppQuitShutdown(now_ns)) return error.InvalidAppQuitShutdown;
            return 0;
        }

        var handles: [max_remote_backend_runtimes]RuntimeHandle = undefined;
        var target_digests: [max_remote_backend_runtimes]process_seal.CleanupSeal = undefined;
        var count: usize = 0;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |row| {
            const runtime = row.value_ptr.runtime;
            if (!std.meta.eql(runtime.shutdown_attempt_authority, shutdown_attempt.ShutdownAttemptAuthority{}))
                return error.InvalidAppQuitShutdown;
            if (finishedAwaitingRemove(&runtime.close_authority)) continue;
            if (runtime.close_authority.lifecycle_raw != @backingInt(close_authority.Lifecycle.pristine))
                return error.InvalidAppQuitShutdown;
            handles[count] = row.key_ptr.*;
            target_digests[count] = appQuitTargetDigest(row.key_ptr.*, row.value_ptr.*);
            count += 1;
        }
        // 끝난 runtime만 있었다 — 예약할 ticket이 없다(빈 예약은 reserveWindowCloseTickets가 거부한다).
        if (count == 0) return 0;
        if (!self.beginAppQuitShutdown(now_ns)) return error.InvalidAppQuitShutdown;
        std.mem.sort(RuntimeHandle, handles[0..count], {}, std.sort.asc(RuntimeHandle));
        // 정렬 뒤 digest도 같은 target 순서로 다시 계산한다. HashMap 순서는 shutdown ordinal의 권위가 아니다.
        for (handles[0..count], 0..) |handle, index| {
            const row = self.runtimes.get(handle) orelse process_seal.fatalIntegrity(.proof_loss);
            target_digests[index] = appQuitTargetDigest(handle, row);
        }

        var reservation: WindowCloseTicketReservation = .{};
        try self.reserveWindowCloseTickets(handles[0..count], &reservation);
        const first_ticket = reservation.first_ticket;
        self.publishWindowCloseAuthoritiesNoFail(handles[0..count], &reservation);
        for (handles[0..count], 0..) |handle, index| {
            const row = self.runtimes.get(handle) orelse process_seal.fatalIntegrity(.proof_loss);
            shutdown_attempt.prepare(
                &row.runtime.shutdown_attempt_authority,
                first_ticket + @as(u64, @intCast(index)),
                target_digests[index],
                .terminate_host,
                self.app_quit_shutdown_deadline_ns,
            ) catch process_seal.fatalIntegrity(.proof_loss);
        }
        self.app_quit_first_ticket = first_ticket;
        self.app_quit_target_count = @intCast(count);
        return self.app_quit_target_count;
    }

    /// 셸이 끝나 finish 로 ready_remove 에 이르러 `remove`만 남은 close 권한인가.
    fn finishedAwaitingRemove(authority: *const close_authority.CloseAuthority) bool {
        return close_authority.valid(authority) and
            authority.request_kind_raw == @backingInt(close_authority.CloseRequestKind.finish_after_termination) and
            authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.ready_remove);
    }

    /// 이 runtime 의 close 권한이 finish 가 아닌 다른 요청(「종료 및 세션 끝내기」의 target, 끝나지 않은 탭·창 닫기)으로
    /// 이미 봉인됐는가. 그렇다면 셸의 끝을 본 tick 이 finish 를 보내면 종류 불일치로 `proof_loss`다 — 그 끝은 봉인한
    /// 요청이 거둔다. 살아 있는 셸 셋에 「종료 및 세션 끝내기」를 걸면 host 가 셸을 끝내는 사이 tick 이 그 끝을 보고
    /// finish 를 보내 exit 86 이었다(2026-10-09 실측 4/4). runtime 이 없으면 false(그 판정은 finish 가 한다).
    pub fn closeSealedByOtherRequest(self: *const RemoteTermBackend, handle: RuntimeHandle) bool {
        const entry = self.runtimes.get(handle) orelse return false;
        const authority = &entry.runtime.close_authority;
        if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.pristine)) return false;
        return authority.request_kind_raw != @backingInt(close_authority.CloseRequestKind.finish_after_termination);
    }

    fn appQuitTargetDigest(handle: RuntimeHandle, row: RuntimeEntry) process_seal.CleanupSeal {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("maru.app-quit.target.v1");
        var scalar: [8]u8 = undefined;
        std.mem.writeInt(u64, &scalar, handle, .little);
        hasher.update(&scalar);
        std.mem.writeInt(u64, &scalar, row.runtime_generation, .little);
        hasher.update(&scalar);
        var host: [16]u8 = undefined;
        std.mem.writeInt(u128, &host, row.host_id, .little);
        hasher.update(&host);
        hasher.update(&row.runtime.appQuitRuntimeId());
        if (row.runtime.appQuitShutdownManifest()) |manifest| {
            std.mem.writeInt(u128, &host, manifest.host_id, .little);
            hasher.update(&host);
            std.mem.writeInt(u64, &scalar, manifest.upgrade_epoch, .little);
            hasher.update(&scalar);
            std.mem.writeInt(u64, &scalar, manifest.protocol_major, .little);
            hasher.update(&scalar);
            std.mem.writeInt(u64, &scalar, manifest.screen_codec_version, .little);
            hasher.update(&scalar);
            hasher.update(&.{@backingInt(manifest.lifecycle)});
            std.mem.writeInt(u64, &scalar, manifest.build_id.len, .little);
            hasher.update(&scalar);
            hasher.update(manifest.build_id);
            std.mem.writeInt(u64, &scalar, manifest.endpoint.len, .little);
            hasher.update(&scalar);
            hasher.update(manifest.endpoint);
        } else {
            hasher.update("manifest-unavailable");
        }
        return hasher.finalResult();
    }

    /// frame tick 하나는 현재 ordinal의 admin 상태를 한 단계만 진행한다. confirmed/bounded terminal 뒤에도
    /// Pending owner가 source-zero가 될 때까지 같은 ordinal을 유지해 AppSession graph가 먼저 파괴되지 않게 한다.
    pub fn advanceAppQuitEndAllTarget(self: *RemoteTermBackend, ordinal: u32, now_ns: u64) bool {
        if (self.app_quit_target_count == 0 or ordinal >= self.app_quit_target_count or
            self.app_quit_first_ticket == 0 or self.app_quit_shutdown_deadline_ns == 0)
            process_seal.fatalIntegrity(.proof_loss);
        const ticket = self.app_quit_first_ticket + ordinal;
        const row = self.appQuitRowForTicket(ticket) orelse process_seal.fatalIntegrity(.proof_loss);
        const authority = &row.runtime.shutdown_attempt_authority;
        if (!shutdown_attempt.valid(authority) or authority.close_request_generation != ticket)
            process_seal.fatalIntegrity(.proof_loss);

        if (authority.lifecycle_raw != @backingInt(shutdown_attempt.Lifecycle.terminal)) {
            if (now_ns >= self.app_quit_shutdown_deadline_ns) {
                shutdown_attempt.publishOutcome(authority, shutdown_attempt.key(authority), shutdownOutcomeDigest(authority, 1)) catch
                    process_seal.fatalIntegrity(.proof_loss);
            } else if (row.runtime.appQuitShutdownManifest()) |manifest| {
                if (manifest.protocol_major == protocol.version_major) {
                    self.advanceCurrentShutdownTarget(row.runtime, manifest, now_ns);
                } else if (shutdown_connector.exactPreviousManifestEligible(manifest)) {
                    self.advancePreviousShutdownTarget(row.runtime, manifest, now_ns);
                } else {
                    shutdown_attempt.publishOutcome(authority, shutdown_attempt.key(authority), shutdownOutcomeDigest(authority, 2)) catch
                        process_seal.fatalIntegrity(.proof_loss);
                }
            } else {
                shutdown_attempt.publishOutcome(authority, shutdown_attempt.key(authority), shutdownOutcomeDigest(authority, 3)) catch
                    process_seal.fatalIntegrity(.proof_loss);
            }
        }
        if (authority.lifecycle_raw != @backingInt(shutdown_attempt.Lifecycle.terminal)) return false;

        const close_owner = &row.runtime.close_authority;
        if (close_owner.lifecycle_raw == @backingInt(close_authority.Lifecycle.routing_tombstoned))
            close_authority.advance(close_owner, .routing_tombstoned, .settling) catch
                process_seal.fatalIntegrity(.proof_loss);
        if (close_owner.lifecycle_raw == @backingInt(close_authority.Lifecycle.settling)) {
            const readiness = row.runtime.advancePendingEventForClose();
            const ready = close_authority.publishReadyRemove(close_owner, readiness == .complete) catch
                process_seal.fatalIntegrity(.proof_loss);
            if (!ready) return false;
        }
        return close_owner.lifecycle_raw == @backingInt(close_authority.Lifecycle.ready_remove);
    }

    fn advanceCurrentShutdownTarget(
        self: *RemoteTermBackend,
        runtime: *RemoteRuntime,
        manifest: @import("host_manifest.zig").Descriptor,
        now_ns: u64,
    ) void {
        const authority = &runtime.shutdown_attempt_authority;
        const coordinator = &runtime.shutdown_current_admin;
        const deadline = client_deadline.AbsoluteDeadline.fromInjected(.{
            .context = self,
            .now_ns = appQuitClockNow,
        }, self.app_quit_shutdown_deadline_ns);
        switch (coordinator.phase) {
            .ready => {
                var admin = switch (shutdown_connector.connectExactCurrentUntil(self.allocator, manifest, deadline)) {
                    .connected => |client| client,
                    .unavailable => return,
                };
                defer admin.deinit();
                var params_buf: [64]u8 = undefined;
                const runtime_id = runtime.appQuitRuntimeId();
                const params = std.fmt.bufPrint(&params_buf, "{{\"runtime_id\":\"{s}\"}}", .{&runtime_id}) catch
                    process_seal.fatalIntegrity(.proof_loss);
                var storage: client_mod.PreparedBlockingRpcStorage = .{};
                _ = admin.prepareBlockingRpcStorage(&storage, "runtime.terminate", params) catch return;
                var receipt: maru.app.shutdown_wire_contract.ShutdownConnectionReceipt = .{};
                coordinator.beginTerminate(authority, &receipt, now_ns, self.issueShutdownConnectionIdentity()) catch return;
                switch (admin.executePreparedBlockingRpcStorageUntil(&storage, self.allocator, deadline)) {
                    .accepted => |accepted| {
                        defer accepted.payload_allocator.free(accepted.payload);
                        if (std.mem.indexOf(u8, accepted.payload, "\"terminated\":true") != null)
                            coordinator.terminateConfirmed(authority, &receipt) catch
                                process_seal.fatalIntegrity(.proof_loss)
                        else
                            coordinator.terminateAmbiguous(authority, &receipt) catch
                                process_seal.fatalIntegrity(.proof_loss);
                    },
                    .not_executed => {
                        admin.abortPreparedBlockingRpcStorage(&storage) catch {};
                        coordinator.terminateNotExecuted(authority, &receipt) catch
                            process_seal.fatalIntegrity(.proof_loss);
                    },
                    .uncertain => coordinator.terminateAmbiguous(authority, &receipt) catch
                        process_seal.fatalIntegrity(.proof_loss),
                }
            },
            .awaiting_barrier => {
                var admin = switch (shutdown_connector.connectExactCurrentUntil(self.allocator, manifest, deadline)) {
                    .connected => |client| client,
                    .unavailable => return,
                };
                defer admin.deinit();
                var receipt: maru.app.shutdown_wire_contract.ShutdownConnectionReceipt = .{};
                coordinator.beginInventory(authority, &receipt, now_ns, self.issueShutdownConnectionIdentity(), true) catch return;
                switch (admin.runtimeInventoryUntil(deadline)) {
                    .inventory => |inventory_value| switch (inventory_value) {
                        .unavailable => coordinator.inventoryInvalid(authority, &receipt) catch
                            process_seal.fatalIntegrity(.proof_loss),
                        .complete => |complete_value| {
                            var complete = complete_value;
                            defer complete.deinit(self.allocator);
                            const runtime_id = runtime.appQuitRuntimeId();
                            const runtime_value = std.fmt.parseInt(u128, &runtime_id, 16) catch
                                process_seal.fatalIntegrity(.proof_loss);
                            var membership: shutdown_current_admin.Membership = .absent;
                            for (complete.runtime_ids) |candidate| if (candidate == runtime_value) {
                                membership = .present;
                                break;
                            };
                            coordinator.inventoryConfirmed(authority, &receipt, membership) catch
                                process_seal.fatalIntegrity(.proof_loss);
                        },
                    },
                    .not_executed => coordinator.inventoryInvalid(authority, &receipt) catch
                        process_seal.fatalIntegrity(.proof_loss),
                    .uncertain => {
                        _ = coordinator.inventoryAmbiguous(authority, &receipt) catch
                            process_seal.fatalIntegrity(.proof_loss);
                    },
                }
            },
            .terminate_live, .inventory_live => process_seal.fatalIntegrity(.proof_loss),
            .terminal => {},
        }
    }

    fn advancePreviousShutdownTarget(
        self: *RemoteTermBackend,
        runtime: *RemoteRuntime,
        manifest: @import("host_manifest.zig").Descriptor,
        now_ns: u64,
    ) void {
        const deadline = client_deadline.AbsoluteDeadline.fromInjected(.{
            .context = self,
            .now_ns = appQuitClockNow,
        }, self.app_quit_shutdown_deadline_ns);
        const runtime_id = runtime.appQuitRuntimeId();
        _ = shutdown_connector.terminateExactPreviousUntil(
            self.allocator,
            &runtime.shutdown_attempt_authority,
            manifest,
            &runtime_id,
            now_ns,
            self.issueShutdownConnectionIdentity(),
            deadline,
        );
    }

    fn appQuitRowForTicket(self: *RemoteTermBackend, ticket: u64) ?*RuntimeEntry {
        var iterator = self.runtimes.valueIterator();
        while (iterator.next()) |row| if (row.runtime.close_authority.close_schedule_ticket == ticket) return row;
        return null;
    }

    fn issueShutdownConnectionIdentity(self: *RemoteTermBackend) u64 {
        self.next_shutdown_connection_identity = std.math.add(u64, self.next_shutdown_connection_identity, 1) catch
            process_seal.fatalIntegrity(.proof_loss);
        if (self.next_shutdown_connection_identity == 0) process_seal.fatalIntegrity(.proof_loss);
        return self.next_shutdown_connection_identity;
    }

    fn appQuitClockNow(context: *anyopaque) i128 {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(context));
        return std.Io.Clock.awake.now(self.io).nanoseconds;
    }

    fn shutdownOutcomeDigest(authority: *const shutdown_attempt.ShutdownAttemptAuthority, reason: u8) process_seal.CleanupSeal {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("maru.app-quit.shutdown-outcome.v1");
        hasher.update(&authority.target_digest);
        hasher.update(&.{reason});
        return hasher.finalResult();
    }

    /// detach-preserve app quit은 어느 Runtime도 free하기 전에 모든 GUI routing을 먼저 끊는다.
    pub fn tombstoneAllRoutingForAppQuit(self: *RemoteTermBackend) bool {
        if (self.app_quit_routing_tombstoned) return true;
        if (self.app_quit_shutdown_deadline_ns == 0 or self.close_operation_owner.active or
            self.app_quit_connections_terminalized) return false;
        var iterator = self.runtimes.iterator();
        while (iterator.next()) |entry| {
            const handle = entry.key_ptr.*;
            const runtime = entry.value_ptr.runtime;
            if (!self.surface_runtime.linkMatches(handle, &runtime.surface, handle, runtime)) return false;
        }
        iterator = self.runtimes.iterator();
        while (iterator.next()) |entry| self.surface_runtime.detachSurface(entry.key_ptr.*);
        if (builtin.is_test) B5TestState.app_quit_routing_target_count = self.runtimes.count();
        self.app_quit_routing_tombstoned = true;
        return true;
    }

    pub const testing_api = if (builtin.is_test) struct {
        pub const EvidenceAdapterPool = AdapterPool;

        pub fn evidenceAddOwnedClient(
            pool: *EvidenceAdapterPool,
            allocator: std.mem.Allocator,
            source: *client_mod.Client,
        ) !u128 {
            return addOwnedClient(pool, allocator, source);
        }

        pub fn runtimeUsesGenerationAttachment(
            remote_backend: *RemoteTermBackend,
            handle: RuntimeHandle,
        ) bool {
            const entry = remote_backend.runtimes.get(handle) orelse return false;
            return entry.runtime.usesGenerationAttachment();
        }

        pub fn cr5d2WindowSurface(
            remote_backend: *RemoteTermBackend,
            handle: RuntimeHandle,
        ) ?*Surface {
            const entry = remote_backend.runtimes.get(handle) orelse return null;
            return &entry.runtime.surface;
        }

        pub fn cr5d2WindowRuntime(
            remote_backend: *RemoteTermBackend,
            handle: RuntimeHandle,
        ) ?*RemoteRuntime {
            return (remote_backend.runtimes.get(handle) orelse return null).runtime;
        }

        pub fn cr5d2SetWindowSurfaceId(
            remote_backend: *RemoteTermBackend,
            handle: RuntimeHandle,
            surface_id: u64,
        ) !void {
            if (surface_id == 0) return error.InvalidTestState;
            const entry = remote_backend.runtimes.get(handle) orelse return error.InvalidTestState;
            entry.runtime.surface.id = surface_id;
        }

        pub fn cr5d2MakeTerminationUnconfirmed(
            remote_backend: *RemoteTermBackend,
            handle: RuntimeHandle,
        ) !void {
            const job = remote_backend.host_reconnect_job orelse return error.InvalidTestState;
            const rows = job.runtimeRowsSlice() orelse return error.InvalidTestState;
            const row = for (rows) |candidate| {
                if (candidate.identity.runtime_handle == handle) break candidate;
            } else return error.InvalidTestState;
            var target = try remote_backend.closeTransitionTarget(handle, .{
                .tag_raw = @backingInt(remote_runtime.CloseEventTag.termination_requested),
                .intent_generation = 1,
                .shell_generation = row.identity.shell_generation,
                .deadline_ns = 100,
            });
            try remote_backend.applyCloseTransitionTarget(target);
            target = try remote_backend.closeTransitionTarget(handle, .{
                .tag_raw = @backingInt(remote_runtime.CloseEventTag.termination_timed_out),
                .now_ns = 100,
            });
            try remote_backend.applyCloseTransitionTarget(target);
        }

        pub fn runCr5d2WindowFixture(
            hook: *const fn (*RemoteTermBackend) anyerror!void,
        ) !void {
            if (B5TestState.cr5d2_window_hook != null) return error.InvalidTestState;
            B5TestState.cr5d2_window_hook = hook;
            defer B5TestState.cr5d2_window_hook = null;
            try runCr4aActualIssuerReplacementStage(.multi_runtime_terminal_after_success);
        }

        pub const ActualReconnectFixture = ActualReconnectFixtureData;

        /// CR6e-c3b2b actual-daemon fixture. The caller drives the coordinator while this helper
        /// retains the daemon, pool, backend, and live runtime at their product addresses.
        pub fn runActualReconnectCoordinatorFixture(
            hook: *const fn (*RemoteTermBackend, ActualReconnectFixture) anyerror!void,
        ) !void {
            if (B5TestState.reconnect_coordinator_hook != null) return error.InvalidTestState;
            B5TestState.reconnect_coordinator_hook = hook;
            defer B5TestState.reconnect_coordinator_hook = null;
            try runCr4aActualIssuerReplacementStage(.coordinator_success);
        }

        /// CR2d3 AppSession routing fixture. `runtime`은 caller 소유이며 두 값이 scope를 벗어나기 전에
        /// 반드시 remove해야 한다. 제품 runtime admission은 이 test-only 경로를 보지 않는다.
        pub fn installEventCursorRuntime(
            remote_backend: *RemoteTermBackend,
            handle: RuntimeHandle,
            runtime: *RemoteRuntime,
        ) !void {
            if (handle == 0 or remote_backend.runtimes.contains(handle)) return error.InvalidTestState;
            try remote_backend.runtimes.put(remote_backend.allocator, handle, .{
                .runtime = runtime,
                .host_id = 1,
                .runtime_generation = 1,
            });
        }

        pub fn installReconnectRuntime(
            remote_backend: *RemoteTermBackend,
            handle: RuntimeHandle,
            runtime: *RemoteRuntime,
            runtime_generation: u64,
            host_adapter_generation: u64,
        ) !void {
            if (handle == 0 or runtime_generation == 0 or host_adapter_generation == 0 or
                remote_backend.runtimes.contains(handle))
                return error.InvalidTestState;
            try remote_backend.runtimes.put(remote_backend.allocator, handle, .{
                .runtime = runtime,
                .host_id = 1,
                .host_adapter_generation = host_adapter_generation,
                .runtime_generation = runtime_generation,
            });
        }

        pub fn initReconnectCoordinatorBackend(
            out: *RemoteTermBackend,
            allocator: std.mem.Allocator,
        ) !void {
            out.* = b5TestBackend(allocator);
            try out.claimProductSingleton();
        }

        pub fn removeEventCursorRuntime(remote_backend: *RemoteTermBackend, handle: RuntimeHandle) bool {
            return remote_backend.runtimes.remove(handle);
        }

        pub const SettlementBlocker = enum {
            runtime,
            reservation,
            close_operation,
            close_sweep,
        };

        /// AppHost settlement의 closed preflight 네 항을 제품 필드에서 각각 실행한다. 테스트가 끝나기 전
        /// `clearProcessSettlementBlocker`로 원복해야 일반 deinit의 proof-loss guard를 건드리지 않는다.
        pub fn setProcessSettlementBlocker(remote_backend: *RemoteTermBackend, blocker: SettlementBlocker) !void {
            if (remote_backend.runtimes.count() != 0 or remote_backend.reserved_runtime_count != 0 or
                remote_backend.close_operation_owner.active or remote_backend.close_sweep != .inactive)
                return error.InvalidTestState;
            switch (blocker) {
                .runtime => try remote_backend.runtimes.put(remote_backend.allocator, 1, .{
                    .runtime = @ptrFromInt(@alignOf(RemoteRuntime)),
                    .host_id = 1,
                    .runtime_generation = 1,
                }),
                .reservation => remote_backend.reserved_runtime_count = 1,
                .close_operation => remote_backend.close_operation_owner.active = true,
                .close_sweep => remote_backend.close_sweep = .{ .active = .{ .max_ticket = 1, .cursor_after_ticket = 0 } },
            }
        }

        pub fn clearProcessSettlementBlocker(remote_backend: *RemoteTermBackend, blocker: SettlementBlocker) void {
            switch (blocker) {
                .runtime => _ = remote_backend.runtimes.remove(1),
                .reservation => remote_backend.reserved_runtime_count = 0,
                .close_operation => remote_backend.close_operation_owner = .{},
                .close_sweep => remote_backend.close_sweep = .inactive,
            }
        }

        pub const AppQuitSnapshot = struct {
            routing_tombstoned: bool,
            connections_terminalized: bool,
            routing_target_count: usize,
            runtime_count_at_terminalize: usize,
            runtime_count_at_owner_settlement: usize,
            owner_graphs_settled: bool,
            pending_idle_count: usize,
            source_zero_count: usize,
            remaining_runtime_count: usize,
            shutdown_started_at_ns: u64,
            shutdown_deadline_ns: u64,
        };

        pub fn appQuitSnapshot(remote_backend: *const RemoteTermBackend) AppQuitSnapshot {
            return .{
                .routing_tombstoned = remote_backend.app_quit_routing_tombstoned,
                .connections_terminalized = remote_backend.app_quit_connections_terminalized,
                .routing_target_count = B5TestState.app_quit_routing_target_count,
                .runtime_count_at_terminalize = B5TestState.app_quit_runtime_count_at_terminalize,
                .runtime_count_at_owner_settlement = B5TestState.app_quit_runtime_count_at_owner_settlement,
                .owner_graphs_settled = remote_backend.app_quit_owner_graphs_settled,
                .pending_idle_count = B5TestState.app_quit_pending_idle_count,
                .source_zero_count = B5TestState.app_quit_source_zero_count,
                .remaining_runtime_count = remote_backend.runtimes.count(),
                .shutdown_started_at_ns = remote_backend.app_quit_shutdown_started_at_ns,
                .shutdown_deadline_ns = remote_backend.app_quit_shutdown_deadline_ns,
            };
        }

        pub fn appQuitTargetDeadline(remote_backend: *const RemoteTermBackend, kind: host_adapter_mod.Kind) ?u64 {
            _ = kind;
            if (remote_backend.app_quit_shutdown_started_at_ns == 0 or remote_backend.app_quit_shutdown_deadline_ns == 0)
                return null;
            return remote_backend.app_quit_shutdown_deadline_ns;
        }

        pub fn resetAppQuitSnapshot() void {
            B5TestState.app_quit_routing_target_count = 0;
            B5TestState.app_quit_runtime_count_at_terminalize = 0;
            B5TestState.app_quit_runtime_count_at_owner_settlement = 0;
            B5TestState.app_quit_pending_idle_count = 0;
            B5TestState.app_quit_source_zero_count = 0;
        }

        pub fn preparePendingOwnerForAppQuit(
            remote_backend: *RemoteTermBackend,
            handle: RuntimeHandle,
            payload: []const u8,
        ) !void {
            const entry = remote_backend.runtimes.get(handle) orelse return error.InvalidHandle;
            try remote_runtime.testing_api.preparePendingEventForClose(entry.runtime, payload);
        }
    } else struct {};

    /// **이미 host에 있는 runtime에 재접속**해 원격-backed Surface를 만든다(§7 GUI 재접속, e3-5). spawn과 달리 새 runtime을
    /// 안 띄우고 저장된 `runtime_id_hex`에 붙는다. runtime이 없으면(host 재시작 등) attachExisting이 error를 내고
    /// app_session restore는 동일 세션인 척 fresh spawn하지 않고 fail-closed한다. **vtable 밖 — host 전용**이라
    /// app_session이 restore 경로에서 직접 부른다. spawn과 동일하게 반환 뒤 `attach`(vtable)로 원격 PtyIo를
    /// 라우팅 표에 등록해야 입력이 흐른다.
    pub fn attachTerm(self: *RemoteTermBackend, handle: RuntimeHandle, runtime_id_hex: [32]u8, size: maru.terminal.Size) anyerror!*Surface {
        const host_id = if (self.host_pool) |pool|
            pool.spawnHostId() orelse return error.SpawnHostUnavailable
        else
            (self.client orelse return error.HostNotFound).host_id;
        return self.attachTermOnHost(host_id, handle, runtime_id_hex, size);
    }

    pub fn attachTermOnHost(
        self: *RemoteTermBackend,
        host_id: u128,
        handle: RuntimeHandle,
        runtime_id_hex: [32]u8,
        size: maru.terminal.Size,
    ) anyerror!*Surface {
        if (self.runtimes.contains(handle)) return error.RuntimeAlreadyRegistered;
        var admission: RuntimeAdmissionReservation = .{};
        try self.reserveRuntimeAdmission(&admission);
        errdefer self.abortRuntimeAdmission(&admission);
        var retained = false;
        errdefer if (retained) self.host_pool.?.release(host_id);
        var selected_adapter: ?*HostAdapter = null;
        const selected_client = if (self.host_pool) |pool| blk: {
            const adapter = try pool.retain(host_id);
            retained = true;
            if (adapter.hostId() != host_id) return error.HostIdentityMismatch;
            selected_adapter = adapter;
            break :blk null;
        } else if ((self.client orelse return error.HostNotFound).host_id == host_id)
            self.client.?
        else
            return error.HostNotFound;
        const rr = try self.allocator.create(RemoteRuntime);
        errdefer self.allocator.destroy(rr);
        if (selected_adapter) |adapter|
            try rr.attachExistingWithAdapter(adapter, self.allocator, self.io, handle, runtime_id_hex, size)
        else
            try rr.attachExisting(selected_client.?, self.allocator, self.io, handle, runtime_id_hex, size);
        // 재접속은 **기존** host runtime이라 이후 단계(map put)가 실패해도 terminate 금지(§7 attach는 terminate 안 함) —
        // client-side(surface/screen)만 회수한다. spawn 경로는 방금 우리가 띄운 runtime이라 deinit(terminate)이 맞지만
        // attach는 남의 runtime이므로 detachClientSide로 되돌려야 재접속 실패가 세션을 죽이지 않는다.
        errdefer rr.detachClientSide();
        // attach 대상은 이전 GUI가 남긴 snapshot을 갖고 있을 수 있다. 현재 앱의 complete snapshot을 map publication 전에
        // 확인해야 복원 직후 GUI 0으로 돌아가도 stale 알림 정책으로 동작하지 않는다. 실제 binding label은 AppSession이
        // Term을 layout에 결속한 직후 configureNotificationBinding으로 덮고, 이 단계는 안전한 runtime-ID fallback이다.
        // 이 호출의 실패는 **attach 를 막을 이유가 아니다.** 위 주석대로 여기서 넣는 label 은 안전한
        // runtime-ID fallback 이고 실제 값은 곧 binding 단계가 덮는다. 반면 여기서 error 를 올리면 창
        // 복원이 통째로 버려진다 — 복원은 탭을 전부 빌드한 뒤 swap 하므로 surface 하나가 실패하면 그
        // 창의 나머지도 함께 정리된다.
        //
        // 2026-08-30 실측: 재접속 복원에서 host 가 `invalid_generation` 으로 2 건을 거절했고, 그것만으로
        // 창 두 개(탭 10 개·surface 22 개)가 전부 열리지 않았다. 이어서 종료 시 그 부분 상태가 workspace
        // checkpoint 를 덮어써 배치까지 잃었다. controller_generation 은 attach 로 오르고 rollback/revoke 로
        // 내려가므로 왕복 중 어긋나는 것은 CAS 실패와 같은 정상 경합이고, 재시도해도 로컬 값이 갱신되지
        // 않아 수렴하지 않는다. 그래서 「거절되면 label 만 포기한다」가 맞는 처리다.
        var notification_config_applied = true;
        rr.updateNotificationConfig(self.notification_config_generation, self.notifications_osc, "") catch |err| {
            if (err == error.OutOfMemory) return err;
            notification_config_applied = false;
            std.log.warn("attach kept despite notification config fallback failure: error={s}", .{@errorName(err)});
        };
        try self.runtimes.put(self.allocator, handle, .{
            .runtime = rr,
            .host_id = host_id,
            .host_adapter_generation = if (self.host_pool) |pool|
                pool.adapterGeneration(host_id) orelse return error.HostIdentityMismatch
            else
                0,
            .runtime_generation = try self.issueRuntimeGeneration(),
            .notification_config_applied_generation = if (notification_config_applied)
                self.notification_config_generation
            else
                0,
            .notification_osc_applied_generation = if (notification_config_applied)
                self.notification_config_generation
            else
                0,
        });
        self.consumeRuntimeAdmission(&admission);
        return &rr.surface;
    }

    /// Read the selected spawn owner's negotiated capability without a new RPC.
    pub fn supportsHookLogFormatForSpawn(self: *RemoteTermBackend) bool {
        if (self.mode == .attach_only) return false;
        if (self.host_pool) |pool| {
            const adapter = pool.spawnHost() orelse return false;
            return adapter.generationCapabilities().agent_log_format;
        }
        const client = self.client orelse return false;
        return client.attachment_capabilities.peer_agent_log_format;
    }

    /// Confirmed immutable hook profile; null for an unregistered runtime.
    pub fn runtimeHookLogProfile(self: *RemoteTermBackend, handle: RuntimeHandle) ?maru.session.agent_log_profile.Profile {
        const entry = self.runtimes.get(handle) orelse return null;
        return entry.runtime.hook_log_profile;
    }

    pub fn runtimeIdFor(self: *RemoteTermBackend, handle: RuntimeHandle) ?[32]u8 {
        const entry = self.runtimes.get(handle) orelse return null;
        return entry.runtime.runtimeIdHex();
    }

    /// CR6d 관측이 같은 published screen generation을 결속하기 위한 read-only projection.
    pub fn screenGenerationFor(self: *RemoteTermBackend, handle: RuntimeHandle) ?u64 {
        const entry = self.runtimes.get(handle) orelse return null;
        return entry.runtime.generation_owner.currentGeneration() catch null;
    }

    pub fn runtimeHostId(self: *RemoteTermBackend, handle: RuntimeHandle) ?u128 {
        const entry = self.runtimes.get(handle) orelse return null;
        return entry.host_id;
    }

    pub const NotificationContinuityIdentity = struct {
        connection_generation: u64,
        host_pid: i32,
        child_pid: i32,
    };

    /// Release-only continuity observation for the exact already-attached runtime. Identity is
    /// returned as one value so AppSession cannot accidentally combine a route from one entry,
    /// a generation from another adapter, and cached PIDs from a stale observation.
    pub fn notificationContinuityIdentity(
        self: *RemoteTermBackend,
        handle: RuntimeHandle,
        expected_host_id: u128,
        expected_runtime_id: u128,
    ) ?NotificationContinuityIdentity {
        if (expected_host_id == 0 or expected_runtime_id == 0) return null;
        const entry = self.runtimes.get(handle) orelse return null;
        if (entry.host_id != expected_host_id or !self.currentAttachmentLive(handle) or
            self.attachedAsObserver(handle)) return null;
        const runtime_id_hex = entry.runtime.runtimeIdHex();
        const runtime_id = std.fmt.parseInt(u128, &runtime_id_hex, 16) catch return null;
        if (runtime_id != expected_runtime_id) return null;
        const generation = RemoteRuntime.backend_api.connectionGeneration(entry.runtime);
        const identity = RemoteRuntime.backend_api.processIdentity(entry.runtime);
        if (generation == 0 or identity.host_pid <= 0 or identity.child_pid <= 0) return null;
        return .{
            .connection_generation = generation,
            .host_pid = identity.host_pid,
            .child_pid = identity.child_pid,
        };
    }

    /// Captures the immutable routing identity before a user action admits an async observation
    /// request. Completion must compare the whole tuple again; a recycled handle or same runtime
    /// ID on a newer backend generation is not the original drop target.
    pub fn userActionProbeIdentity(
        self: *RemoteTermBackend,
        handle: RuntimeHandle,
        surface_id: u64,
    ) ?user_action_queue.TargetIdentity {
        const entry = self.runtimes.get(handle) orelse return null;
        if (surface_id == 0 or entry.host_id == 0 or entry.runtime_generation == 0) return null;
        return .{
            .surface_id = surface_id,
            .runtime_handle = handle,
            .host_id = entry.host_id,
            .runtime_id = entry.runtime.runtimeIdHex(),
            .runtime_generation = entry.runtime_generation,
        };
    }

    pub const ObservationProbeAdmission = RemoteRuntime.ObservationProbeAdmission;
    pub const ObservationProbePoll = RemoteRuntime.ObservationProbePoll;

    /// Starts a response-free freshness barrier on the runtime's existing managed connection.
    /// AppSession owns the action payload and deadline; this facade owns only exact handle routing.
    pub fn requestUserActionObservationProbe(
        self: *RemoteTermBackend,
        handle: RuntimeHandle,
        nonce: u64,
    ) !ObservationProbeAdmission {
        const entry = self.runtimes.get(handle) orelse return error.UnknownSurface;
        return entry.runtime.requestObservationProbe(nonce);
    }

    /// Polls one exact correlation without blocking or consuming a different action's result.
    pub fn pollUserActionObservationProbe(
        self: *RemoteTermBackend,
        handle: RuntimeHandle,
        nonce: u64,
    ) ObservationProbePoll {
        const entry = self.runtimes.get(handle) orelse return .stale;
        return entry.runtime.pollObservationProbe(nonce);
    }

    pub fn abandonUserActionObservationProbe(
        self: *RemoteTermBackend,
        handle: RuntimeHandle,
        nonce: u64,
    ) bool {
        const entry = self.runtimes.get(handle) orelse return false;
        return entry.runtime.abandonObservationProbe(nonce);
    }

    /// 이 handle이 controller를 못 얻고 observer로 붙었는가(§9 — 두 번째 controller는 조용히 강등된다).
    /// host-backed가 아니면 false다. GUI가 "화면은 나오는데 입력이 안 된다"를 사용자에게 설명하는 근거다.
    pub fn attachedAsObserver(self: *RemoteTermBackend, handle: RuntimeHandle) bool {
        const entry = self.runtimes.get(handle) orelse return false;
        return entry.runtime.attachedAsObserver();
    }

    pub fn currentAttachmentLive(self: *RemoteTermBackend, handle: RuntimeHandle) bool {
        const entry = self.runtimes.get(handle) orelse return false;
        return entry.runtime.currentAttachmentLive();
    }

    /// host-backed Term(handle)의 대기 OSC 9/777 데스크톱 알림을 host에서 pull한다(§6.32 GUI surfacing). 없거나 연결 오류면
    /// null(**best-effort** — 알림은 부가 기능이라 오류를 세션에 전파하지 않는다). 반환 `Notification.title/body`는 이 backend의
    /// allocator 소유(caller가 `deinit`). host core가 파싱한 알림(placeholder client core엔 없음)을 app_session 알림 경로에 잇는다.
    pub fn takeNotificationFor(self: *RemoteTermBackend, handle: RuntimeHandle) ?remote_runtime.Notification {
        const entry = self.runtimes.get(handle) orelse return null;
        return entry.runtime.takeNotification() catch return null;
    }

    /// host-backed Term(handle)의 현재 뷰포트 선택 텍스트를 host에서 뽑는다(§6b — host의 `extractSelection` 재사용). 없거나
    /// 연결 오류면 null(best-effort — 복사는 부가라 세션에 전파 않음). caller가 free. 선택 span은 placeholder core가 렌더용으로
    /// 든 것을 app_session이 넘긴다(하이라이트=client 좌표, 복사 콘텐츠=host 해석).
    pub fn selectedTextFor(self: *RemoteTermBackend, handle: RuntimeHandle, span: ?maru.terminal.SelectionSpan) ?[]u8 {
        const entry = self.runtimes.get(handle) orelse return null;
        return (entry.runtime.selectedTextCurrent(span) catch return null) orelse null;
    }

    /// host-backed Term(handle)의 (row,col)에 있는 링크를 host가 추출·검증해 돌려준다(원격 Cmd+클릭 열기).
    /// 없거나 연결 오류/구 host면 null(best-effort — 링크 열기가 실패해도 세션에 전파하지 않는다). caller가 `.text`를 free.
    /// 열 대상 판정(soft-wrap 이음·cwd resolve·존재 stat)은 콘텐츠와 FS를 가진 host가 SSOT다.
    pub fn linkAtFor(self: *RemoteTermBackend, handle: RuntimeHandle, row: u16, col: u16, scopes: u8) ?remote_runtime.RemoteRuntime.RemoteLink {
        const entry = self.runtimes.get(handle) orelse return null;
        return (entry.runtime.linkAt(row, col, scopes) catch return null) orelse null;
    }

    /// host-backed Term(handle)의 대기 중 OSC 52 write 텍스트를 host에서 가져온다(없거나 구 host면 null).
    /// caller가 free. 정책 판정과 실제 NSPasteboard 쓰기는 client(app_session/Swift)가 한다.
    /// **삼킨 오류를 남긴다.** 이 `catch return null` 이 2026-08-29 에 OSC 52 가 host-backed 에서만
    /// 조용히 죽는 결함을 진단 불가로 만들었다 — 퀵 터미널(in-process)은 되는데 일반 탭은 안 되고,
    /// 로그가 한 줄도 없어 코드만 읽어서는 어느 관문이 막았는지 가릴 수 없었다. best-effort 동작은
    /// 그대로 두고(실패가 세션에 전파되지 않는다) 사실만 기록한다.
    var last_clipboard_error: []const u8 = "";
    pub fn clipboardWriteFor(self: *RemoteTermBackend, handle: RuntimeHandle) ?remote_runtime.RemoteRuntime.ClipboardWrite {
        const entry = self.runtimes.get(handle) orelse return null;
        return (entry.runtime.clipboardWrite() catch |err| {
            // 같은 오류가 tick 마다 쌓이지 않게 종류가 바뀔 때만 찍는다.
            const name = @errorName(err);
            if (!builtin.is_test and !std.mem.eql(u8, last_clipboard_error, name)) {
                last_clipboard_error = name;
                std.log.warn("host clipboard write fetch failed: error={s}", .{name});
            }
            return null;
        }) orelse null;
    }

    pub fn takeBellFor(self: *RemoteTermBackend, handle: RuntimeHandle) bool {
        const entry = self.runtimes.get(handle) orelse return false;
        return entry.runtime.takeBellEvent();
    }

    pub fn takeClipboardReadFor(self: *RemoteTermBackend, handle: RuntimeHandle) ?[]u8 {
        const entry = self.runtimes.get(handle) orelse return null;
        return entry.runtime.takeClipboardReadTarget(self.allocator) catch null;
    }

    /// host-backed Term(handle)에서 검색어 매치를 host가 찾게 하고(§6c — `findMatches` 재사용) 보이는 매치 뷰포트 span을
    /// `out_spans`에 채운다. 전체 매치 수를 돌려준다. 없거나 오류면 null(best-effort). 검색 의미론은 host core 단일 출처.
    pub fn findFor(self: *RemoteTermBackend, handle: RuntimeHandle, query: []const u8, cur_index: u32, scroll: bool, out_spans: *std.ArrayList(maru.terminal.SelectionSpan)) ?remote_runtime.RemoteRuntime.FindResult {
        return self.findForWithMode(handle, query, cur_index, scroll, false, out_spans);
    }

    pub fn findForWithMode(self: *RemoteTermBackend, handle: RuntimeHandle, query: []const u8, cur_index: u32, scroll: bool, regex: bool, out_spans: *std.ArrayList(maru.terminal.SelectionSpan)) ?remote_runtime.RemoteRuntime.FindResult {
        const entry = self.runtimes.get(handle) orelse return null;
        return entry.runtime.find(query, cur_index, scroll, regex, out_spans) catch null;
    }

    fn spawn(ctx: *anyopaque, params: SpawnParams) anyerror!*Surface {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        if (self.mode == .attach_only) return error.SpawnHostUnavailable;
        if (self.runtimes.contains(params.handle)) return error.RuntimeAlreadyRegistered;
        var admission: RuntimeAdmissionReservation = .{};
        try self.reserveRuntimeAdmission(&admission);
        errdefer self.abortRuntimeAdmission(&admission);
        var selected_host_id: u128 = 0;
        var retained = false;
        errdefer if (retained) self.host_pool.?.release(selected_host_id);
        var selected_adapter: ?*HostAdapter = null;
        const selected_client = if (self.host_pool) |pool| blk: {
            selected_host_id = pool.spawnHostId() orelse return error.SpawnHostUnavailable;
            const adapter = try pool.retain(selected_host_id);
            retained = true;
            if (adapter.hostId() != selected_host_id) return error.HostIdentityMismatch;
            selected_adapter = adapter;
            break :blk null;
        } else blk: {
            const client = self.client orelse return error.HostNotFound;
            selected_host_id = client.host_id;
            break :blk client;
        };
        const rr = try self.allocator.create(RemoteRuntime);
        errdefer self.allocator.destroy(rr);
        const request = persistentSpawnRequest(params.request);
        const notification: remote_runtime.NotificationBootstrap = .{
            .config_generation = self.notification_config_generation,
            .notifications_osc = self.notifications_osc,
            .display_label = "",
        };
        if (selected_adapter) |adapter|
            try rr.spawnWithAdapterAndNotification(adapter, self.allocator, self.io, params.handle, request, params.size, params.initial_config, notification)
        else
            try rr.spawnWithConfigAndNotification(selected_client.?, self.allocator, self.io, params.handle, request, params.size, params.initial_config, notification);
        errdefer rr.deinit(); // spawn 성공 후 map 삽입이 실패하면 방금 띄운 host runtime을 회수한다(orphan 방지).
        try self.runtimes.put(self.allocator, params.handle, .{
            .runtime = rr,
            .host_id = selected_host_id,
            .host_adapter_generation = if (self.host_pool) |pool|
                pool.adapterGeneration(selected_host_id) orelse return error.HostIdentityMismatch
            else
                0,
            .runtime_generation = try self.issueRuntimeGeneration(),
            .notification_config_applied_generation = self.notification_config_generation,
            .notification_osc_applied_generation = self.notification_config_generation,
        });
        self.consumeRuntimeAdmission(&admission);
        return &rr.surface;
    }

    fn attach(ctx: *anyopaque, handle: RuntimeHandle, process_in_reader: bool) anyerror!RuntimeLink {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        _ = process_in_reader; // 원격은 spawn이 이미 host에 controller attach했다(output은 host가 처리, 로컬 reader 없음).
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        // 원격 Term을 앱 라우팅 표에 **원격 PtyIo**로 등록한다(in-process가 write_queue PtyIo로 등록되는 것과 대칭).
        // 이후 self.runtime.writeInput/resize/enqueueCoreCommand(handle)가 이 PtyIo로 갈려 sendInput/resize RPC로 간다 —
        // GUI 입력 hot path는 로컬/원격을 모른다. handle=surface_id=pty_id라 라우팅 키 변환이 없다.
        return self.surface_runtime.attach(&rr.surface, handle, remotePtyIo(rr));
    }

    fn pump(ctx: *anyopaque, handle: RuntimeHandle) anyerror!RuntimeEventPump {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        // 원격 pump: frame loop의 drainAvailable이 delta stream을 소비하도록 vtable을 심는다(e3-1). ctx=이 RemoteRuntime.
        return RuntimeEventPump.initRemote(self.allocator, .{ .ctx = rr, .drain = drainRemote });
    }

    /// `RemotePump.drain` — 원격 delta stream을 논블로킹으로 다 비워 `DrainSummary`를 만든다(로컬 큐 drain과 같은 의미).
    /// 적용된 배치 수만큼 output_events(→ metal_dirty), wire/apply 오류는 error로 던지지 않고 ended(read_error)로 바꿔
    /// frame loop가 surface를 exited로 표시하게 한다(로컬 read_error 계약과 동형 — host 연결 끊김 = 세션 종료).
    fn drainRemote(ctx: *anyopaque) DrainSummary {
        const rr: *RemoteRuntime = @ptrCast(@alignCast(ctx));
        if (RemoteRuntime.backend_api.takeFrameSummary(rr)) |summary| return summary;
        return drainRemoteNow(rr);
    }

    fn drainRemoteNow(rr: *RemoteRuntime) DrainSummary {
        var summary: DrainSummary = .{};
        if (RemoteRuntime.backend_api.pumpEnded(rr)) return summary;
        while (true) {
            const result = rr.pumpDelta() catch |err| {
                switch (err) {
                    // 복구 가능 desync(§9 — 조립기가 "reject-and-request-fresh"로 표시): host에 fresh snapshot을 재요청한다.
                    // 다음 tick에 snapshot_chunk가 와 applySnapshot이 generation을 리셋해 복구한다. read_error로 종료하지 **않는다**
                    // (예전엔 여기서 read_error로 뭉개 터미널이 영구 멈췄다 — code-review #7). resync 실패(연결 죽음)는 무시하되,
                    // 다음 pumpDelta가 그 연결 오류를 read_error로 잡아 세션을 정상 종료시킨다.
                    error.GenerationGap, error.MalformedRow => {
                        rr.requestResync() catch {};
                        break;
                    },
                    // 그 외(연결 끊김·codec DecodeError 등)는 세션 종료로 본다(로컬 read_error 계약과 동형). @errorName은 정적
                    // 문자열이라 DrainSummary.ended가 소비될 때까지 산다(runtime_pump.Termination 계약).
                    else => {
                        // remote pump는 local RuntimeEventPump.applyQueuedEvent를 거치지 않으므로 여기서 surface를 직접
                        // latch해야 SurfaceRuntime 입력 gate가 죽은 PtyIo로 재전송하지 않는다. runtime별 one-shot으로
                        // 올려 shared connection 실패가 매 frame 같은 read_error를 재발행하는 것도 막는다.
                        RemoteRuntime.backend_api.markPumpEnded(rr);
                        rr.surface.process_state = .exited;
                        summary.ended = .{ .read_error = @errorName(err) };
                        break;
                    },
                }
            };
            switch (result) {
                .idle => break,
                .event_pending => break,
                .metadata => {
                    client_idle_pump_evidence.recordMetadataEvent();
                    continue;
                },
                .screen => {
                    client_idle_pump_evidence.recordScreenEvent();
                    summary.output_events += 1;
                },
                .ended => {
                    client_idle_pump_evidence.recordEndedEvent();
                    RemoteRuntime.backend_api.markPumpEnded(rr);
                    rr.surface.process_state = .exited;
                    // Registry membership proves lifecycle end but no tombstone carries the child
                    // wait status. Preserve that uncertainty instead of fabricating exit code 0.
                    summary.ended = .{ .exited = .{ .unknown = 0 } };
                    summary.exit_events = 1;
                    break;
                },
            }
        }
        return summary;
    }

    test "remote transport failure latches surface exited exactly once" {
        const allocator = std.testing.allocator;
        var client = client_mod.Client{
            .allocator = allocator,
            .fd = -1,
            .host_id = 1,
            .parser = framing.FrameParser.init(allocator),
        };
        defer client.deinit();
        client.poison(.local_invariant_violation);

        var rr: RemoteRuntime = undefined;
        remote_runtime.testing_api.initializeLegacyConnection(&rr, &client);
        try remote_runtime.testing_api.initializePendingOwners(&rr);
        rr.allocator = allocator;
        rr.io = std.testing.io;
        rr.runtime_id_hex = "00000000000000000000000000000001".*;
        remote_runtime.testing_api.generation(&rr).attachment = .init(testing.allocator, .{ .runtime_id = 1, .stream_id = 7, .role = .controller, .controller_generation = 1 });
        remote_runtime.testing_api.generation(&rr).resize_seq = 0;
        rr.direct_input = .empty;
        defer rr.direct_input.deinit(allocator);
        rr.input_batches = .{};
        defer rr.input_batches.deinit(allocator);
        try rr.mutation_owner.initInPlace(
            try rr.generation_owner.slot.currentGeneration(),
            rr.input_batches.epoch,
        );
        rr.direct_input_offset = 0;
        rr.pending_controls = .empty;
        defer rr.pending_controls.deinit(allocator);
        rr.blocking_flush_active = false;
        remote_runtime.testing_api.generation(&rr).pump_ended = false;
        remote_runtime.testing_api.generation(&rr).resync_needed = false;
        remote_runtime.testing_api.generation(&rr).observation = .{};
        defer remote_runtime.testing_api.generation(&rr).observation.deinit(allocator);
        remote_runtime.testing_api.generation(&rr).event_generation_tracking = .tracked;
        remote_runtime.testing_api.generation(&rr).resize_generation = 0;
        remote_runtime.testing_api.generation(&rr).resize_baseline_present = false;
        rr.surface = try Surface.init(allocator, 77, .{ .cols = 20, .rows = 3 });
        defer rr.surface.deinit();
        rr.surface.process_state = .running;

        const first = drainRemote(&rr);
        try std.testing.expect(first.ended != null);
        try std.testing.expect(rr.surface.process_state == .exited);
        const second = drainRemote(&rr);
        try std.testing.expect(second.ended == null);
        try std.testing.expectEqual(@as(usize, 0), second.output_events);
    }

    test "typed runtime end projects unknown status and exits surface exactly once" {
        const allocator = std.testing.allocator;
        var client = client_mod.Client{
            .allocator = allocator,
            .fd = -1,
            .host_id = 1,
            .parser = framing.FrameParser.init(allocator),
        };
        defer client.deinit();
        var ended = client_mod.BufferedEvent{
            .header = .{ .kind = .event, .stream_id = 7 },
            .payload = try allocator.dupe(u8, "{\"event\":\"runtime.ended\"}"),
        };
        ended.header.payload_len = @intCast(ended.payload.len);
        try client.pending_events.append(allocator, ended);
        client.pending_event_bytes = ended.payload.len;

        var rr: RemoteRuntime = undefined;
        remote_runtime.testing_api.initializeLegacyConnection(&rr, &client);
        try remote_runtime.testing_api.initializePendingOwners(&rr);
        rr.allocator = allocator;
        rr.io = std.testing.io;
        rr.runtime_id_hex = "00000000000000000000000000000001".*;
        remote_runtime.testing_api.generation(&rr).attachment = .init(testing.allocator, .{ .runtime_id = 1, .stream_id = 7, .role = .controller, .controller_generation = 1 });
        remote_runtime.testing_api.generation(&rr).resize_seq = 0;
        rr.direct_input = .empty;
        defer rr.direct_input.deinit(allocator);
        rr.input_batches = .{};
        defer rr.input_batches.deinit(allocator);
        rr.direct_input_offset = 0;
        rr.pending_controls = .empty;
        defer rr.pending_controls.deinit(allocator);
        rr.blocking_flush_active = false;
        remote_runtime.testing_api.generation(&rr).pump_ended = false;
        remote_runtime.testing_api.generation(&rr).resync_needed = false;
        remote_runtime.testing_api.generation(&rr).observation = .{};
        defer remote_runtime.testing_api.generation(&rr).observation.deinit(allocator);
        remote_runtime.testing_api.generation(&rr).event_generation_tracking = .tracked;
        remote_runtime.testing_api.generation(&rr).resize_generation = 0;
        remote_runtime.testing_api.generation(&rr).resize_baseline_present = false;
        rr.surface = try Surface.init(allocator, 77, .{ .cols = 20, .rows = 3 });
        defer rr.surface.deinit();
        rr.surface.process_state = .running;

        const first = drainRemote(&rr);
        try std.testing.expectEqual(@as(usize, 1), first.exit_events);
        switch (first.ended.?) {
            .exited => |status| try std.testing.expectEqual(
                maru.pty.ExitStatus{ .unknown = 0 },
                status,
            ),
            .read_error => return error.TestUnexpectedResult,
        }
        try std.testing.expect(rr.surface.process_state == .exited);
        const second = drainRemote(&rr);
        try std.testing.expect(second.ended == null);
        try std.testing.expectEqual(@as(usize, 0), second.exit_events);
    }

    fn writeInput(ctx: *anyopaque, handle: RuntimeHandle, bytes: []const u8) anyerror!void {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        return rr.sendInput(bytes);
    }

    fn writeInputNonBlocking(ctx: *anyopaque, handle: RuntimeHandle, bytes: []const u8) anyerror!usize {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        return writeInputChunk(rr, bytes);
    }

    fn enqueueCoreCommand(ctx: *anyopaque, handle: RuntimeHandle, cmd: CoreCommand, io: std.Io) anyerror!void {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        _ = io;
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        return routeCoreCommand(rr, cmd);
    }

    fn enqueueInputBatch(
        ctx: *anyopaque,
        handle: RuntimeHandle,
        batch: maru.app.input_owner.InputBatch,
    ) anyerror!maru.app.input_owner.BatchAdmission {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        try rr.enqueueInputBatch(batch);
        return .backend_owned;
    }

    fn resize(ctx: *anyopaque, handle: RuntimeHandle, size: maru.terminal.Size, io: std.Io) anyerror!void {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        _ = io;
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        return rr.resize(size.cols, size.rows);
    }

    fn closeAndDetach(ctx: *anyopaque, handle: RuntimeHandle) maru.app.term_runtime_backend.CloseProgress {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        return self.requestRuntimeClose(handle, .close_and_detach, .terminate_host);
    }

    fn close(ctx: *anyopaque, handle: RuntimeHandle) maru.app.term_runtime_backend.CloseProgress {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        return self.requestRuntimeClose(handle, .close_without_routing, .terminate_host);
    }

    fn finishAfterTermination(ctx: *anyopaque, handle: RuntimeHandle) maru.app.term_runtime_backend.CloseProgress {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        return self.requestRuntimeClose(handle, .finish_after_termination, .terminate_host);
    }

    fn remove(ctx: *anyopaque, handle: RuntimeHandle) maru.app.term_runtime_backend.RemoveProgress {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        // 진행 중인 재접속 job 이 이 행을 붙들었으면 맵에서 빼지 않는다 — 빼면 job 의 다음 전이가 proof loss 다.
        if (self.reconnectJobHoldsRuntime(handle)) return .event_pending;
        if (self.close_operation_owner.active) return .event_pending;
        const entry = self.runtimes.get(handle) orelse process_seal.fatalIntegrity(.close_runtime_absent);
        if (!close_authority.valid(&entry.runtime.close_authority))
            process_seal.fatalIntegrity(.proof_loss);
        if (entry.runtime.close_authority.lifecycle_raw != @backingInt(close_authority.Lifecycle.ready_remove))
            return .event_pending;
        var pin: close_authority.CloseOperationPin = .{};
        close_authority.acquirePin(&self.close_operation_owner, &pin, @intFromPtr(self), &entry.runtime.close_authority) catch
            process_seal.fatalIntegrity(.proof_loss);
        close_authority.advance(&entry.runtime.close_authority, .ready_remove, .consumed) catch
            process_seal.fatalIntegrity(.proof_loss);
        var closing_receipt: close_contract.ClosingReceipt = .{ .scan = .{
            .handle = handle,
            .runtime_generation = entry.runtime_generation,
            .close_request_generation = entry.runtime.close_authority.close_request_generation,
            .close_schedule_ticket = entry.runtime.close_authority.close_schedule_ticket,
        } };
        close_authority.consumePin(&self.close_operation_owner, &pin, &entry.runtime.close_authority) catch
            process_seal.fatalIntegrity(.proof_loss);
        const removed = self.runtimes.fetchRemove(handle) orelse process_seal.fatalIntegrity(.close_runtime_absent);
        if (removed.value.runtime != entry.runtime or removed.value.runtime_generation != entry.runtime_generation)
            process_seal.fatalIntegrity(.close_runtime_absent);
        if (!close_contract.consumeClosingReceipt(&closing_receipt, closing_receipt.scan, self.runtimes.contains(handle)))
            process_seal.fatalIntegrity(.proof_loss);
        self.handOffReconnectChargeBeforeLeaveNoFail(removed.value.runtime, removed.value.host_id);
        self.destroyRuntimeEntry(handle, removed.value, .terminate);
        return .removed;
    }

    /// 진행 중인 재접속 job 이 이 runtime 을 행으로 붙들었는가(`term_close_deferral.holdsRuntime`).
    ///
    /// 붙든 동안 runtime 을 닫거나 맵에서 빼면 앱이 끝난다 — 얼림 구간에는 attachment `deinit` 이 abort 하고, 커밋 뒤에는
    /// job 의 다음 전이가 proof loss 다. 실패로 끝나 보관된 job(`host_failure_complete`)은 더 전이하지 않으므로 붙든
    /// 것으로 치지 않는다.
    pub fn reconnectJobHoldsRuntime(self: *const RemoteTermBackend, handle: RuntimeHandle) bool {
        const job = self.host_reconnect_job orelse return false;
        const phase: term_close_deferral.JobPhase =
            if (job.state_raw == @backingInt(HostReconnectJobState.idle))
                .none
            else if (job.state_raw == @backingInt(HostReconnectJobState.host_failure_complete) or
            job.state_raw == @backingInt(HostReconnectJobState.runtime_transactions_retained))
                .retained_terminal
            else
                .in_flight;
        const rows = job.runtimeRowsSlice() orelse return false;
        var in_rows = false;
        for (rows) |row| {
            if (row.identity.runtime_handle == handle) {
                in_rows = true;
                break;
            }
        }
        return term_close_deferral.holdsRuntime(phase, in_rows);
    }

    /// Term 이 사라진 뒤 job 이 놓으면 닫을 runtime 을 맡는다. 같은 handle 은 한 번만 담는다.
    pub fn closeRuntimeAfterReconnect(self: *RemoteTermBackend, handle: RuntimeHandle) void {
        if (!self.runtimes.contains(handle)) process_seal.fatalIntegrity(.close_runtime_absent);
        for (self.reconnect_deferred_closes.items) |queued| if (queued == handle) return;
        self.reconnect_deferred_closes.append(self.allocator, handle) catch
            process_seal.fatalIntegrity(.proof_loss);
        std.log.info("remote runtime close deferred: reconnect job holds handle={d} pending={d}", .{
            handle,
            self.reconnect_deferred_closes.items.len,
        });
    }

    /// 미룬 닫기를 한 번씩 다시 묻는다(앱 전역 재접속 tick — 창이 0 개여도 돈다 — 와 Session teardown 첫머리). job 이 아직 붙들었거나 정산이 「아직」이면
    /// 목록에 둔다. 다 닫힌 handle 만 뺀다. 이미 맵에 없는 handle(다른 경로가 회수했다)은 그냥 뺀다.
    pub fn advanceReconnectDeferredCloses(self: *RemoteTermBackend) void {
        // 앱 quit 의 shutdown 이 시작되면 남은 runtime 은 quit 이 소유한다(`term_close_deferral.queueMayAdvance`).
        if (!term_close_deferral.queueMayAdvance(self.app_quit_shutdown_deadline_ns != 0)) return;
        var index: usize = 0;
        while (index < self.reconnect_deferred_closes.items.len) {
            const handle = self.reconnect_deferred_closes.items[index];
            const entry = self.runtimes.get(handle) orelse {
                _ = self.reconnect_deferred_closes.orderedRemove(index);
                continue;
            };
            if (term_close_deferral.admit(self.reconnectJobHoldsRuntime(handle)) == .defer_teardown) {
                index += 1;
                continue;
            }
            // 이미 시작된 close 가 있으면 그 종류 그대로 잇는다 — 다른 종류로 다시 부르면 authority 가 proof loss 다.
            const authority = &entry.runtime.close_authority;
            const pristine = authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.pristine);
            const kind: close_authority.CloseRequestKind = if (pristine) .close_and_detach else switch (authority.request_kind_raw) {
                1...3 => @fromBackingInt(@intCast(authority.request_kind_raw)),
                else => process_seal.fatalIntegrity(.proof_loss),
            };
            const disposition: close_authority.CloseDisposition = if (pristine) .terminate_host else switch (authority.disposition_raw) {
                1...2 => @fromBackingInt(@intCast(authority.disposition_raw)),
                else => process_seal.fatalIntegrity(.proof_loss),
            };
            if (term_close_deferral.afterClose(.retry, self.requestRuntimeClose(handle, kind, disposition) == .complete) ==
                .defer_teardown)
            {
                index += 1;
                continue;
            }
            if (term_close_deferral.afterRemove(.retry, remove(self, handle) == .removed) != .finish) {
                index += 1;
                continue;
            }
            _ = self.reconnect_deferred_closes.orderedRemove(index);
            std.log.info("remote runtime close resumed: handle={d} pending={d}", .{
                handle,
                self.reconnect_deferred_closes.items.len,
            });
        }
    }

    fn requestRuntimeClose(
        self: *RemoteTermBackend,
        handle: RuntimeHandle,
        kind: close_authority.CloseRequestKind,
        disposition: close_authority.CloseDisposition,
    ) term_backend.CloseProgress {
        // 진행 중인 재접속 job 이 이 행을 붙들었으면 close authority 를 한 칸도 움직이지 않는다 — routing tombstone·
        // terminate·settle 모두 job 이 끝난 뒤에 처음부터 한다(창 닫기·exit reap 은 이 「아직」을 tick 마다 다시 묻는다).
        if (self.reconnectJobHoldsRuntime(handle)) return .event_pending;
        if (self.close_operation_owner.active) return .event_pending;
        const entry = self.runtimes.get(handle) orelse process_seal.fatalIntegrity(.close_runtime_absent);
        const authority = &entry.runtime.close_authority;
        if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.pristine)) {
            const ticket = self.close_ticket_issuer.issue() orelse
                process_seal.fatalIntegrity(.close_ticket_exhausted);
            close_authority.prepareCurrent(authority, .{
                .runtime_addr = @intFromPtr(entry.runtime),
                .handle = handle,
                .runtime_generation = entry.runtime_generation,
                .host_id = entry.host_id,
                .close_request_generation = ticket,
                .close_schedule_ticket = ticket,
                .request_kind = kind,
                .disposition = disposition,
            }) catch process_seal.fatalIntegrity(.proof_loss);
        }
        if (!close_authority.valid(authority) or authority.handle != handle or
            authority.runtime_generation != entry.runtime_generation or authority.request_kind_raw != @backingInt(kind))
            process_seal.fatalIntegrity(.proof_loss);
        var pin: close_authority.CloseOperationPin = .{};
        close_authority.acquirePin(&self.close_operation_owner, &pin, @intFromPtr(self), authority) catch |err| switch (err) {
            error.Busy => return .event_pending,
            else => process_seal.fatalIntegrity(.proof_loss),
        };
        defer close_authority.consumePin(&self.close_operation_owner, &pin, authority) catch
            process_seal.fatalIntegrity(.proof_loss);

        if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.open)) {
            if (kind == .close_and_detach) self.surface_runtime.detachSurface(handle);
            close_authority.advance(authority, .open, .routing_tombstoned) catch
                process_seal.fatalIntegrity(.proof_loss);
        }
        if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.routing_tombstoned)) {
            if (kind != .finish_after_termination) entry.runtime.terminate();
            close_authority.advance(authority, .routing_tombstoned, .settling) catch
                process_seal.fatalIntegrity(.proof_loss);
        }
        if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.settling)) {
            const readiness = entry.runtime.advancePendingEventForClose();
            const ready_remove = close_authority.publishReadyRemove(authority, readiness == .complete) catch
                process_seal.fatalIntegrity(.proof_loss);
            if (!ready_remove) return .event_pending;
        }
        return if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.ready_remove))
            .complete
        else
            .event_pending;
    }

    /// window graph가 어떤 target도 변경하기 전에 모든 remote runtime의 event readiness를 읽는다.
    /// 실제 authority/ticket/routing publication은 이 read-only 통과 뒤 AppSession의 commit suffix만 수행한다.
    pub fn windowCloseReadiness(self: *const RemoteTermBackend, handle: RuntimeHandle) term_backend.CloseProgress {
        if (self.reconnectJobHoldsRuntime(handle)) return .event_pending;
        if (self.close_operation_owner.active) return .event_pending;
        const entry = self.runtimes.get(handle) orelse process_seal.fatalIntegrity(.close_runtime_absent);
        const authority = &entry.runtime.close_authority;
        if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.pristine))
            return pending_event_owner.closeReadiness(&entry.runtime.pending_event_owner);
        if (!close_authority.valid(authority) or authority.handle != handle or authority.runtime_generation != entry.runtime_generation)
            process_seal.fatalIntegrity(.proof_loss);
        return if (authority.lifecycle_raw == @backingInt(close_authority.Lifecycle.ready_remove)) .complete else .event_pending;
    }

    /// 모든 target의 authority identity와 ticket 범위를 먼저 고정한다. 이 호출이 성공한 뒤에는 caller가
    /// AppSession graph destination을 봉인하고 `publishWindowCloseAuthoritiesNoFail`만 호출해야 한다.
    pub fn reserveWindowCloseTickets(
        self: *RemoteTermBackend,
        handles: []const RuntimeHandle,
        out: *WindowCloseTicketReservation,
    ) !void {
        if (!std.meta.eql(out.*, WindowCloseTicketReservation{}) or handles.len == 0 or
            handles.len > std.math.maxInt(u32) or self.close_operation_owner.active)
            return error.InvalidReservation;
        const digest = self.windowCloseTargetDigest(handles) orelse return error.InvalidReservation;
        const count: u64 = @intCast(handles.len);
        if (self.close_ticket_issuer.terminal or count > std.math.maxInt(u64) - self.close_ticket_issuer.last_issued)
            process_seal.fatalIntegrity(.close_ticket_exhausted);
        const first = self.close_ticket_issuer.last_issued + 1;
        const last = self.close_ticket_issuer.last_issued + count;
        const ready = try process_seal.currentReadyIdentity();
        out.* = .{
            .self_addr = @intFromPtr(out),
            .backend_addr = @intFromPtr(self),
            .pid = ready.pid,
            .process_nonce = ready.process_nonce,
            .thread_id = @intCast(std.Thread.getCurrentId()),
            .first_ticket = first,
            .last_ticket = last,
            .target_count = @intCast(handles.len),
            .target_digest = digest,
            .state_raw = 1,
        };
        errdefer out.* = .{};
        out.seal = try windowCloseTicketReservationSeal(out);
        self.close_ticket_issuer.last_issued = last;
        self.close_ticket_issuer.terminal = last == std.math.maxInt(u64);
    }

    /// ticket reservation 뒤에는 실패 가능한 작업을 두지 않는다. 모든 authority와 routing tombstone을 같은
    /// callback/allocation 0 suffix에서 게시하고 reservation을 exact once 소비한다.
    pub fn publishWindowCloseAuthoritiesNoFail(
        self: *RemoteTermBackend,
        handles: []const RuntimeHandle,
        reservation: *WindowCloseTicketReservation,
    ) void {
        if (!self.validWindowCloseTicketReservation(handles, reservation))
            process_seal.fatalIntegrity(.proof_loss);
        for (handles, 0..) |handle, index| {
            const entry = self.runtimes.get(handle) orelse process_seal.fatalIntegrity(.close_runtime_absent);
            const ticket = reservation.first_ticket + @as(u64, @intCast(index));
            close_authority.prepareCurrent(&entry.runtime.close_authority, .{
                .runtime_addr = @intFromPtr(entry.runtime),
                .handle = handle,
                .runtime_generation = entry.runtime_generation,
                .host_id = entry.host_id,
                .close_request_generation = ticket,
                .close_schedule_ticket = ticket,
                .request_kind = .close_and_detach,
                .disposition = .terminate_host,
            }) catch process_seal.fatalIntegrity(.proof_loss);
            self.surface_runtime.detachSurface(handle);
            close_authority.advance(&entry.runtime.close_authority, .open, .routing_tombstoned) catch
                process_seal.fatalIntegrity(.proof_loss);
        }
        reservation.state_raw = 2;
        reservation.seal = @as([32]u8, @splat(0));
    }

    fn validWindowCloseTicketReservation(
        self: *const RemoteTermBackend,
        handles: []const RuntimeHandle,
        reservation: *const WindowCloseTicketReservation,
    ) bool {
        const digest = self.windowCloseTargetDigest(handles) orelse return false;
        const expected = windowCloseTicketReservationSeal(reservation) catch return false;
        return reservation.self_addr == @intFromPtr(reservation) and reservation.backend_addr == @intFromPtr(self) and
            reservation.pid == process_seal.currentProcessId() and
            reservation.thread_id == @as(u64, @intCast(std.Thread.getCurrentId())) and reservation.state_raw == 1 and
            reservation.target_count == handles.len and reservation.first_ticket != 0 and
            reservation.last_ticket == reservation.first_ticket + handles.len - 1 and
            reservation.last_ticket == self.close_ticket_issuer.last_issued and
            std.mem.eql(u8, &reservation.target_digest, &digest) and
            std.crypto.timing_safe.eql(process_seal.CleanupSeal, expected, reservation.seal);
    }

    fn windowCloseTargetDigest(self: *const RemoteTermBackend, handles: []const RuntimeHandle) ?process_seal.CleanupSeal {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hashWindowCloseInt(&hasher, u32, @intCast(handles.len));
        for (handles, 0..) |handle, index| {
            const entry = self.runtimes.get(handle) orelse return null;
            if (entry.runtime.close_authority.lifecycle_raw != @backingInt(close_authority.Lifecycle.pristine)) return null;
            _ = pending_event_owner.closeReadiness(&entry.runtime.pending_event_owner);
            if (!self.surface_runtime.linkMatches(handle, &entry.runtime.surface, handle, entry.runtime)) return null;
            for (handles[0..index]) |previous| if (previous == handle) return null;
            hashWindowCloseInt(&hasher, u64, handle);
            hashWindowCloseInt(&hasher, u64, @intFromPtr(entry.runtime));
            hashWindowCloseInt(&hasher, u64, entry.runtime_generation);
            hashWindowCloseInt(&hasher, u128, entry.host_id);
        }
        return hasher.finalResult();
    }

    /// 원격 Term을 **terminate 없이** 회수한다(§6 app-quit=detach, e3-6). `remove`와 대칭이되 host `runtime.terminate`를 안
    /// 보낸다 — 라우팅 link를 떼고 client-side rr만 free하므로 runtime이 host에 남아 재접속 대상이 된다(연결이 닫히면 host가
    /// controller를 detach로 처리해 유지). 앱 quit 시 host-backed Term에 쓴다(윈도우/탭 명시 close는 `remove`=terminate).
    /// **vtable 밖** — app_session deinit이 app_quitting일 때 직접 부른다.
    pub fn detachTerm(self: *RemoteTermBackend, handle: RuntimeHandle) void {
        if (!self.runtimes.contains(handle)) return;
        if ((self.app_quit_routing_tombstoned or self.app_quit_connections_terminalized) and
            !self.app_quit_owner_graphs_settled)
            process_seal.fatalIntegrity(.proof_loss);

        self.detachTermClientSideNoFail(handle);
    }

    fn detachTermClientSideNoFail(self: *RemoteTermBackend, handle: RuntimeHandle) void {
        const entry = self.runtimes.get(handle) orelse process_seal.fatalIntegrity(.proof_loss);
        // Runtime owner와 attachment graph를 map membership이 살아 있는 동안 먼저 닫는다. 이 호출 뒤에는 callback과
        // fallible 작업이 없으며, exact row를 제거한 다음 allocation과 host lease만 마지막으로 회수한다.
        const generation_adapter = if (builtin.is_test)
            remote_runtime.testing_api.generationAdapter(entry.runtime)
        else
            null;
        self.surface_runtime.detachSurface(handle);
        self.handOffReconnectChargeBeforeLeaveNoFail(entry.runtime, entry.host_id);
        if (self.app_quit_connections_terminalized) {
            if (!self.app_quit_owner_graphs_settled) process_seal.fatalIntegrity(.proof_loss);
            entry.runtime.detachClientSideAfterSharedConnectionTerminalized();
        } else {
            entry.runtime.detachClientSide();
        }
        if (builtin.is_test) {
            if (generation_adapter) |adapter| {
                if (remote_runtime.testing_api.appQuitSourceZero(adapter))
                    B5TestState.app_quit_source_zero_count += 1;
            }
        }
        const removed = self.runtimes.fetchRemove(handle) orelse process_seal.fatalIntegrity(.proof_loss);
        if (removed.value.runtime != entry.runtime or removed.value.host_id != entry.host_id or
            removed.value.runtime_generation != entry.runtime_generation)
            process_seal.fatalIntegrity(.proof_loss);
        self.allocator.destroy(removed.value.runtime);
        if (self.host_pool) |pool| pool.release(removed.value.host_id);
    }

    fn foregroundProcessGroup(ctx: *anyopaque, handle: RuntimeHandle) ?i32 {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        const rr = (self.runtimes.get(handle) orelse return null).runtime;
        return RemoteRuntime.backend_api.foregroundProcessGroup(rr);
    }

    /// host 가 관측에 실어 보낸 뿌리(`login`) pid — 셸의 세션 번호(구 host 거나 아직 안 왔으면 null).
    fn sessionLeaderPid(ctx: *anyopaque, handle: RuntimeHandle) ?i32 {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        const rr = (self.runtimes.get(handle) orelse return null).runtime;
        const root = RemoteRuntime.backend_api.processIdentity(rr).child_pid;
        return if (root > 1) root else null;
    }

    /// host-backed 터미널의 자원 표본. PTY가 host 프로세스 안에 살아 **앱의 트리 walk가 자기 자식에서
    /// 출발해서는 못 닿지만**, 뿌리 pid만 알면 닿는다 — libproc은 같은 uid면 자손이 아닌 프로세스도
    /// 열거·조회하게 해 준다(실측: 비-자손 pid에서 `proc_listchildpids` 자식 5개, `proc_pid_rusage` rc=0.
    /// 다른 uid면 rc=-1). 그 뿌리를 host가 관측에 실어 보낸다(docs/status-bar.md §4.1).
    ///
    /// 예전 판은 무조건 0을 돌려줬고, 그래서 keep-alive를 켠 사용자에게는 모든 탭이 `—`였다.
    /// **호스트 데몬 자신은 여기서 안 센다** — 자식 트리와 겹치지 않게 별도 "모든 창 공유" 행이 갖는다
    /// (`hostProcessSamples`).
    fn resourceSamples(ctx: *anyopaque, handle: RuntimeHandle, out: []maru.session.resource_usage.Sample) usize {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        if (out.len == 0) return 0;
        const rr = (self.runtimes.get(handle) orelse return 0).runtime;
        const root = RemoteRuntime.backend_api.processIdentity(rr).child_pid;
        if (root <= 0) return 0; // 구 host이거나 관측이 아직 안 왔다 — 0을 그리지 않고 항목이 `—`로 남는다.
        var raw: [max_resource_samples]maru.pty.types.ProcessResourceSample = undefined;
        const room = @min(raw.len, out.len);
        const n = maru.pty.processTreeSamples(root, raw[0..room]);
        for (raw[0..n], 0..) |sample, i| out[i] = .{
            .pid = sample.pid,
            .footprint_bytes = sample.footprint_bytes,
            .cpu_ns = sample.cpu_ns,
        };
        return n;
    }

    /// 이 backend가 붙어 있는 **session host 데몬 프로세스 자신**의 표본(중복 제거). 트리를 훑지 **않는다** —
    /// 그 자식들은 위 `resourceSamples`가 탭별로 이미 세므로, 여기서 트리를 훑으면 같은 바이트를 두 번 센다.
    ///
    /// backend는 앱 전역이라(창마다가 아니다) 어느 창에서 물어도 같은 답이고, 그래서 상태바는 이 값을
    /// 앱 자신과 같은 **"모든 창 공유"** 행으로 낸다(docs/status-bar.md §4.1 "앱 자신은 센다"와 같은 규율).
    /// host가 여럿일 수 있어(업그레이드 중 구/신 host 공존) pid로 중복을 거른다.
    pub fn hostProcessSamples(self: *RemoteTermBackend, out: []maru.session.resource_usage.Sample) usize {
        var n: usize = 0;
        var it = self.runtimes.valueIterator();
        while (it.next()) |entry| {
            if (n >= out.len) break;
            const pid = RemoteRuntime.backend_api.processIdentity(entry.runtime).host_pid;
            if (pid <= 0) continue;
            var seen = false;
            for (out[0..n]) |prev| {
                if (prev.pid == pid) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            const sample = maru.pty.processResourceSample(pid) orelse continue;
            out[n] = .{
                .pid = sample.pid,
                .footprint_bytes = sample.footprint_bytes,
                .cpu_ns = sample.cpu_ns,
            };
            n += 1;
        }
        return n;
    }

    /// 한 host-backed Term 트리에서 가져올 표본 상한. in-process backend의 같은 이름 상수와 같은 근거다
    /// (폭주 방어 — fork 폭탄이나 깊은 트리가 tick을 붙잡지 않게).
    const max_resource_samples: usize = 64;

    /// **원격 runtime은 커널 cwd 폴백이 없다.** PTY와 그 자식 프로세스가 host 데몬 프로세스에 살아서 GUI
    /// 프로세스의 `proc_pidinfo`가 닿지 않는다(pid 네임스페이스가 아니라 소유 프로세스가 다른 문제다).
    /// 그래서 원격 Term은 GUI process tree를 다시 훑지 않고 host가 observation에 넣은 paired cwd를 단독 출처로 쓴다.
    /// OSC 7이 없을 때의 kernel fallback도 PTY를 소유한 host에서 측정해 같은 observation으로 온다. 여기서 별도
    /// fallback을 열면 SSH 억제·authority·cadence가 둘로 갈리므로 계속 null이다.
    fn processCwd(ctx: *anyopaque, handle: RuntimeHandle, out: []u8) ?[]const u8 {
        _ = ctx;
        _ = handle;
        _ = out;
        return null;
    }

    fn foregroundProcessNames(ctx: *anyopaque, handle: RuntimeHandle, out: []ForegroundProcessName) usize {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        const rr = (self.runtimes.get(handle) orelse return 0).runtime;
        return RemoteRuntime.backend_api.copyForegroundProcessNames(rr, out);
    }

    fn readObservation(ctx: *anyopaque, handle: RuntimeHandle, allocator: std.mem.Allocator, out: *term_backend.RuntimeObservation, include_foreground: bool) anyerror!void {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        _ = include_foreground; // host event가 bounded cadence로 foreground까지 coherent하게 갱신한다.
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        if (RemoteRuntime.backend_api.observationMatches(rr, out)) return;
        try RemoteRuntime.backend_api.copyObservation(rr, allocator, out);
    }

    fn refreshObservation(ctx: *anyopaque, handle: RuntimeHandle, allocator: std.mem.Allocator, out: *term_backend.RuntimeObservation, include_foreground: bool) anyerror!void {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        _ = include_foreground;
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        try rr.refreshObservation();
        try RemoteRuntime.backend_api.copyObservation(rr, allocator, out);
    }

    fn dumpRecentText(ctx: *anyopaque, handle: RuntimeHandle, allocator: std.mem.Allocator, max_rows: usize, max_bytes: usize) anyerror![]u8 {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        return RemoteRuntime.backend_api.dumpRecentText(rr, allocator, self.io, max_rows, max_bytes);
    }
    fn captureText(ctx: *anyopaque, handle: RuntimeHandle, allocator: std.mem.Allocator, options: @import("maru").app.term_runtime_backend.CaptureOptions) anyerror!@import("maru").app.term_runtime_backend.TextCapture {
        const self: *RemoteTermBackend = @ptrCast(@alignCast(ctx));
        const rr = (self.runtimes.get(handle) orelse return error.UnknownSurface).runtime;
        return RemoteRuntime.backend_api.captureText(rr, allocator, self.io, options);
    }

    // ── 원격 PtyIo(SurfaceRuntime link의 input/resize sink) ─────────────────────────
    //
    // in-process는 link의 PtyIo가 live_pty write_queue를 가리키지만, 원격은 여기 세 함수가 그 자리를 채워 sendInput/
    // resize RPC로 보낸다. ctx=*RemoteRuntime. `enqueue_command`는 `ioEnqueueCommand`로 연결해 스크롤·선택·
    // 마우스의 구현된 subset을 host/placeholder에 명시적으로 라우팅한다. 그 밖의 config/focus는 아직 drop한다.
    // `write_input_nb`는 채운다(paste 논블로킹 계약 — socket write는 전량 전송으로 본다).

    fn remotePtyIo(rr: *RemoteRuntime) PtyIo {
        return .{
            .ctx = rr,
            .write_input = ioWriteInput,
            .resize_fn = ioResize,
            .write_input_nb = ioWriteInputNonBlocking,
            .enqueue_command = ioEnqueueCommand, // host-authoritative command는 exhaustive router로 전달.
            .resize_with_cell_fn = ioResizeWithCell, // 글꼴 크기 변경 — host 코어가 격자와 셀 픽셀을 한 번에(2048 통지 한 번)
        };
    }

    /// SurfaceRuntime이 host-backed Term에 보내는 명령의 공용 진입점. host 소유 명령은 wire로, attachment-local 선택
    /// 하이라이트는 placeholder로 분류한다. IME marked text는 CoreCommand가 아니라 Surface의 client-local overlay라 이
    /// 경로에 들어오지 않으며, 확정 바이트만 write_input 경로를 탄다.
    fn ioEnqueueCommand(ctx: *anyopaque, cmd: core_command.CoreCommand) anyerror!void {
        const rr: *RemoteRuntime = @ptrCast(@alignCast(ctx));
        return routeCoreCommand(rr, cmd);
    }

    /// local/remote backend의 공용 `CoreCommand` 계약을 원격 소유권에 따라 완전 분류한다. `else`를 두지 않아
    /// 새 variant가 추가되면 조용히 유실되지 않고 이 switch가 컴파일 오류로 routing 결정을 요구한다.
    fn routeCoreCommand(rr: *RemoteRuntime, cmd: core_command.CoreCommand) anyerror!void {
        switch (cmd) {
            .scroll => |delta| try rr.queueCoreCommand(.{ .scroll = std.math.cast(i64, delta) orelse return error.InvalidCommand }),
            // IME/key callback에서 호출될 수 있으므로 request/response RPC를 기다리지 않는다. stream-local
            // sticky intent + Client bounded outbound frame이 다음 input보다 앞선 wire 순서를 보존한다.
            .scroll_to_bottom => try rr.requestScrollToBottom(),
            .scroll_to_abs => |row| try rr.queueCoreCommand(.{ .scroll_to_abs = @intCast(row) }),
            .scroll_to_offset => |offset| try rr.queueCoreCommand(.{ .scroll_to_offset = @intCast(offset) }),
            .report_focus => |gained| try rr.queueCoreCommand(.{ .report_focus = gained }),
            .set_cell_metrics => |metrics| {
                rr.noteLayoutCell(metrics.width, metrics.height); // 재연결 강제 resize 가 최신 셀 픽셀을 싣게(`noteLayoutCell`)
                try rr.queueCoreCommand(.{ .set_cell_metrics = .{
                    .width = metrics.width,
                    .height = metrics.height,
                } });
            },
            .set_default_colors => |colors| try rr.queueCoreCommand(.{ .set_default_colors = .{
                .foreground = rgbToWire(colors.foreground),
                .background = rgbToWire(colors.background),
            } }),
            .set_config_palette => |palette| try rr.queueCoreCommand(.{ .set_config_palette = paletteToWire(palette) }),
            .set_max_scrollback => |lines| try rr.queueCoreCommand(.{ .set_max_scrollback = @intCast(lines) }),
            .set_ambiguous_wide => |wide| try rr.queueCoreCommand(.{ .set_ambiguous_wide = wide }),
            .set_emoji_wide => |wide| try rr.queueCoreCommand(.{ .set_emoji_wide = wide }),
            // cursor.shape reload — 기본 모양은 host core가 소유하므로(DECSCUSR 0/RIS 복귀 지점) 원격에 위임한다.
            .set_default_cursor_shape => |shape| try rr.queueCoreCommand(.{ .set_default_cursor_shape = @backingInt(shape) }),
            .set_runtime_config => |config| {
                if (config.cell_metrics) |metrics| rr.noteLayoutCell(metrics.width, metrics.height);
                try rr.queueCoreCommand(.{ .set_runtime_config = .{
                    .max_scrollback = @intCast(config.max_scrollback),
                    .ambiguous_wide = config.ambiguous_wide,
                    .emoji_wide = config.emoji_wide,
                    .palette = paletteToWire(config.palette),
                    .default_colors = .{
                        .foreground = rgbToWire(config.default_colors.foreground),
                        .background = rgbToWire(config.default_colors.background),
                    },
                    .cell_metrics = if (config.cell_metrics) |metrics| .{
                        .width = metrics.width,
                        .height = metrics.height,
                    } else null,
                    .cursor_shape = @backingInt(config.default_cursor_shape),
                } });
            },
            .jump_to_prompt => |direction| try rr.queueCoreCommand(.{ .jump_to_prompt = direction }),
            .clear_screen => try rr.queueCoreCommand(.clear_screen),
            .reset_input_modes => try rr.queueCoreCommand(.reset_input_modes),
            // §6b-1 드래그 선택: 하이라이트 span은 client 좌표라 **placeholder core에 적용해 즉시** 반영한다(렌더가 이미
            // surface.core.selectionViewportSpan을 읽음 — 새 렌더 배선/span-push 불요, 왕복 지연 없음). 복사(콘텐츠 연산)는
            // app_session.copyText가 이 span을 host로 보내 host의 extractSelection으로 한다(선택 의미론=host 단일 출처).
            // 콘텐츠 인지 경계(word/line/all)는 빈 placeholder에선 부정확하므로 host가 계산한다. negotiated selection-state는
            // 같은 start/extend/clear를 응답 없는 FIFO로 host에도 미러링해 화면 밖 자동스크롤 선택을 보존한다.
            .select_start => |point| {
                rr.clearSelectAllIntent();
                _ = core_command.apply(&rr.surface.core, cmd);
                try rr.mirrorSelectionCommand(.{ .selection_start = .{ .row = point.row, .col = point.col, .block = point.block } });
            },
            .select_extend => |point| {
                rr.clearSelectAllIntent();
                _ = core_command.apply(&rr.surface.core, cmd);
                try rr.mirrorSelectionCommand(.{ .selection_extend = .{ .row = point.row, .col = point.col } });
            },
            .select_extend_or_collapse => |point| {
                rr.clearSelectAllIntent();
                _ = core_command.apply(&rr.surface.core, cmd);
                try rr.mirrorSelectionCommand(.{ .selection_extend_or_collapse = .{ .row = point.row, .col = point.col } });
            },
            .select_clear => {
                rr.clearSelectAllIntent();
                _ = core_command.apply(&rr.surface.core, cmd);
                try rr.mirrorSelectionCommand(.selection_clear);
            },
            .select_all => {
                rr.clearSelectAllIntent();
                if (rr.selectContentAware("all", 0, 0, "") catch null) |span| {
                    rr.surface.core.selectionStart(span.start.row, span.start.col);
                    rr.surface.core.selectionExtend(span.end.row, span.end.col);
                } else {
                    // same-major 구 host는 all op를 모르므로 현재 viewport 선택으로만 안전하게 degraded된다.
                    _ = core_command.apply(&rr.surface.core, cmd);
                }
            },
            // §6b-2 단어/줄 선택: 콘텐츠 인지 경계는 빈 placeholder가 모르므로 **host가 계산해 span을 돌려준다**(selectContentAware).
            // word는 CoreCommand에 복사된 현재 config separator까지 bounded request에 복사해 reload 수명과 wire 수명을 분리한다.
            // 그 span을 placeholder에 적용해 하이라이트(렌더가 selectionViewportSpan을 읽음). 복사는 #6b-1이 그 span으로 host 추출.
            .select_word => |s| {
                rr.clearSelectAllIntent();
                if (rr.selectContentAware("word", s.row, s.col, s.separators[0..s.sep_len]) catch null) |span| {
                    rr.surface.core.selectionStart(span.start.row, span.start.col);
                    rr.surface.core.selectionExtend(span.end.row, span.end.col);
                }
            },
            .select_line => |row| {
                rr.clearSelectAllIntent();
                if (rr.selectContentAware("line", row, 0, "") catch null) |span| {
                    rr.surface.core.selectionStart(span.start.row, span.start.col);
                    rr.surface.core.selectionExtend(span.end.row, span.end.col);
                }
            },
            .scroll_and_extend => |step| {
                // same-major 구 host는 권위 anchor/head를 소유하지 못한다. client만 스크롤하면 host viewport와
                // 복사 좌표가 갈라지므로, capability가 없을 때는 종전처럼 전체 transaction을 no-op으로 낮춘다.
                if (!rr.supportsSelectionState()) return;
                const delta = std.math.cast(i8, step.delta) orelse return error.InvalidCommand;
                _ = core_command.apply(&rr.surface.core, cmd);
                try rr.mirrorSelectionCommand(.{ .selection_scroll_and_extend = .{
                    .delta = delta,
                    .row = step.row,
                    .col = step.col,
                } });
            },
            // §입력 패리티: 마우스 리포트는 host core가 자기 mouse_tracking/format으로 인코딩·PTY 주입해야 하므로
            // (인코딩 모드가 host에만 있음) raw 이벤트를 host로 보낸다(방식 B). placeholder core에 적용하면 응답이
            // client PTY로 안 가고(빈 placeholder) 인코딩 모드도 없어 무효다.
            .report_mouse => |m| try rr.sendMouseReport(m),
        }
    }

    fn rgbToWire(rgb: maru.terminal.Rgb) u32 {
        return (@as(u32, rgb.r) << 16) | (@as(u32, rgb.g) << 8) | rgb.b;
    }

    fn paletteToWire(palette: [16]?maru.terminal.Rgb) core_command_wire.Command.Palette {
        var wire_palette: core_command_wire.Command.Palette = @splat(null);
        for (palette, 0..) |maybe_rgb, index| {
            wire_palette[index] = if (maybe_rgb) |rgb| rgbToWire(rgb) else null;
        }
        return wire_palette;
    }

    fn ioWriteInput(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const rr: *RemoteRuntime = @ptrCast(@alignCast(ctx));
        return rr.sendInput(bytes);
    }

    fn ioWriteInputNonBlocking(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
        const rr: *RemoteRuntime = @ptrCast(@alignCast(ctx));
        return writeInputChunk(rr, bytes);
    }

    fn ioResize(ctx: *anyopaque, size: maru.terminal.Size) anyerror!void {
        const rr: *RemoteRuntime = @ptrCast(@alignCast(ctx));
        return rr.resize(size.cols, size.rows);
    }

    fn ioResizeWithCell(ctx: *anyopaque, size: maru.terminal.Size, cell: maru.session.core_command.CellMetrics) anyerror!void {
        const rr: *RemoteRuntime = @ptrCast(@alignCast(ctx));
        return rr.resizeWithCell(size.cols, size.rows, cell.width, cell.height);
    }
};

fn persistentSpawnRequest(request_in: maru.pty.SpawnRequest) maru.pty.SpawnRequest {
    var request = request_in;
    // MARU_PANE_ID는 GUI process-local surface id라 재실행 후 같은 persistent child 안에서 stale selector가 된다.
    // runtime↔새 surface rebinding 프로토콜 전에는 주입하지 않아 잘못된 다른 pane을 self로 선택하는 것보다 fail-closed한다.
    request.pane_id = null;
    // **훅 로그 경로의 두 칸도 같이 뗀다**(docs/agent-hooks.md §4). GUI 가 채운 값은 **GUI 프로세스**와
    // 그 프로세스의 surface 번호를 가리키는데, 이 자식은 host 가 띄우고 GUI 보다 오래 산다 — 실으면 재실행
    // 뒤 남의(또는 죽은) 칸에 쓴다. 떼면 훅이 조용히 나가 아무것도 안 남긴다(fail-closed).
    //
    // 여기서 뗀 자리는 **host 가 자기 신원으로 다시 채운다**(`formatHostInstance`/`formatRuntimePane` —
    // host_id 와 runtime_id 는 GUI 재실행을 넘어 살아 있는 유일한 이름이다). 그 배선은 host 쪽 슬라이스다.
    request.hook_instance = null;
    request.hook_pane = null;
    // The format is a spawn contract, not GUI-local identity. RemoteRuntime
    // rejects v2 before RPC if the target cannot confirm this contract.
    return request;
}

test "원격 PtyIo 는 셀 픽셀을 싣는 resize 를 받는다 — 글꼴 크기 변경이 host 코어에 격자와 함께 한 번에 닿도록" {
    // 이 슬롯이 비면 `SurfaceRuntime.resizeWithCell` 이 격자만 보내고, host 코어는 다음 tick 의 `set_cell_metrics` 에서야 셀 픽셀을
    // 받아 DECSET 2048 통지가 «새 격자 × 옛 픽셀» 을 거친다. 실제 바이트는 `control_response_wire`·`client_slot` 판정자가 본다.
    // `remotePtyIo` 는 포인터를 ctx 로 담기만 한다(역참조 없음) — 정렬된 가짜 주소면 된다.
    const unused: *RemoteRuntime = @ptrFromInt(@alignOf(RemoteRuntime));
    const io = RemoteTermBackend.remotePtyIo(unused);
    try std.testing.expect(io.resize_with_cell_fn != null);
}

test "P4 N2b1 remote backend binding은 UTF-8 display label을 256-byte 경계에서만 자른다" {
    try std.testing.expectEqual(@as(usize, 256), boundedNotificationLabel(array_repeat.repeat("x", 300)).len);
    const split = (array_repeat.repeat("x", 255)) ++ "한";
    try std.testing.expectEqual(@as(usize, 255), boundedNotificationLabel(split).len);
    try std.testing.expectEqualStrings("", boundedNotificationLabel("\xff"));

    var backend = b5TestBackend(testing.allocator);
    defer backend.runtimes.deinit(testing.allocator);
    backend.notification_config_generation = std.math.maxInt(u64);
    try testing.expectError(error.ProtocolError, backend.configureNotifications(true));
    try testing.expect(!backend.notifications_osc);
    try testing.expectEqual(std.math.maxInt(u64), backend.notification_config_generation);
}

test "persistent spawn preserves requested format for capability-checked RPC" {
    const request: maru.pty.SpawnRequest = .{ .command = "/bin/sh", .hook_log_profile = .v2 };
    try std.testing.expectEqual(maru.session.agent_log_profile.Profile.v2, persistentSpawnRequest(request).hook_log_profile);
    try std.testing.expectEqual(maru.session.agent_log_profile.Profile.v2, request.hook_log_profile);
}

test "persistent spawn omits process-local MARU_PANE_ID without mutating local fallback request" {
    const local: maru.pty.SpawnRequest = .{
        .command = "/bin/zsh",
        .pane_id = 42,
        .hook_instance = "4242",
        .hook_pane = "42",
    };
    const persistent = persistentSpawnRequest(local);
    try std.testing.expectEqual(@as(?u64, 42), local.pane_id);
    try std.testing.expectEqual(@as(?u64, null), persistent.pane_id);
    // 훅 경로의 두 칸도 같이 떨어진다 — 남기면 재실행 뒤 남의 칸에 쓴다.
    try std.testing.expectEqualStrings("4242", local.hook_instance.?);
    try std.testing.expectEqualStrings("42", local.hook_pane.?);
    try std.testing.expectEqual(@as(?[]const u8, null), persistent.hook_instance);
    try std.testing.expectEqual(@as(?[]const u8, null), persistent.hook_pane);
}

/// vtable 직접 호출과 SurfaceRuntime의 PtyIo 호출이 공유하는 paste 정책점. Client의 연결별 pending frame + DONTWAIT
/// flush를 쓰되, 한 UI tick이 새로 맡길 payload도 고정 상한으로 제한한다. 반환 길이 뒤의 나머지만 caller가 다음 tick에
/// 이어 보내며, pending에 수락된 prefix는 partial socket write여도 다시 보내지 않는다.
fn writeInputChunk(rr: *RemoteRuntime, bytes: []const u8) anyerror!usize {
    const chunk = bytes[0..boundedInputLen(bytes.len)];
    return rr.sendInputNonBlocking(chunk);
}

fn boundedInputLen(len: usize) usize {
    return @min(len, nonblocking_input_chunk);
}

test "remote nonblocking input policy consumes at most one bounded chunk per tick" {
    try std.testing.expectEqual(@as(usize, 0), boundedInputLen(0));
    try std.testing.expectEqual(nonblocking_input_chunk, boundedInputLen(nonblocking_input_chunk));
    try std.testing.expectEqual(nonblocking_input_chunk, boundedInputLen(nonblocking_input_chunk + 1));
}

test "CR2c remote InputOwner는 기존 UnknownSurface와 partial 의미를 그대로 쓴다" {
    const allocator = std.testing.allocator;
    var surface_runtime = SurfaceRuntime.init(allocator);
    defer surface_runtime.deinit();
    const unused_client: *client_mod.Client = @ptrFromInt(4096);
    var backend_impl = RemoteTermBackend.init(allocator, std.testing.io, unused_client, &surface_runtime);
    defer backend_impl.deinit();
    const owner = backend_impl.backend().inputOwner(0xC203);
    try std.testing.expectError(error.UnknownSurface, owner.write("late"));
    try std.testing.expectError(error.UnknownSurface, owner.writeNonBlocking("late"));
    try std.testing.expectError(error.UnknownSurface, owner.enqueueCoreCommand(.scroll_to_bottom, std.testing.io));
}

test "CR2d1 remote InputOwner batch는 unknown handle을 backend ownership으로 laundering하지 않는다" {
    const allocator = std.testing.allocator;
    var surface_runtime = SurfaceRuntime.init(allocator);
    defer surface_runtime.deinit();
    const unused_client: *client_mod.Client = @ptrFromInt(4096);
    var backend_impl = RemoteTermBackend.init(allocator, std.testing.io, unused_client, &surface_runtime);
    defer backend_impl.deinit();
    const owner = backend_impl.backend().inputOwner(0xD102);
    try std.testing.expectError(
        error.UnknownSurface,
        owner.enqueueBatch(.{ .kind = .osc52_response, .first = "late" }),
    );
}

test "CR2e-e3b2 admission drain은 resident cap에서 sealed row를 보존하고 release 뒤 actual runtime에 결속한다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();
    const identity = HostAdapter.publicationProcessIdentity() orelse return error.TestUnexpectedResult;
    var fixtures: [2]remote_runtime.testing_api.SemanticFixture = undefined;
    try fixtures[0].initInPlace();
    defer fixtures[0].deinit();
    try fixtures[1].initInPlace();
    defer fixtures[1].deinit();
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    for (&fixtures, 1..) |*fixture, handle| {
        try backend_value.runtimes.put(testing.allocator, handle, .{
            .runtime = &fixture.runtime,
            .host_id = 1,
            .host_adapter_generation = 3,
            .runtime_generation = 1,
        });
    }
    var admissions: reconnect_admission_owner.Owner = .{};
    try admissions.initInPlace(identity.process_nonce);
    const publication = @import("maru").observability.incident_publication_contract;
    const incident = @import("maru").observability.connection_incident;
    const input: publication.IncidentInput = .{
        .timestamp_ns = 1,
        .host_id = 1,
        .host_adapter_generation = 3,
        .connection_generation = fixtures[0].adapter.connectionGeneration(),
        .wire_major = 1,
        .reason_raw = @backingInt(incident.ConnectionReason.connection_eof),
        .scope_raw = @backingInt(incident.Scope.connection),
        .disposition_raw = @backingInt(incident.Disposition.reconnect),
        .source_site_raw = @backingInt(incident.SourceSite.client_read),
        .host_class_raw = @backingInt(incident.HostClass.current),
        .parser_phase_raw = @backingInt(incident.ParserPhase.idle),
        .outbound_phase_raw = @backingInt(incident.OutboundPhase.idle),
    };
    try admissions.admit(.{
        .publication = .{
            .incident_id = .{ .app_instance_nonce = (@as(u128, 1) << 96) | 1, .sequence = 1 },
            .detail_present = true,
            .detail_slot = 0,
            .aggregate_slot = 0,
            .aggregate_generation = 1,
        },
        .wake = .queued,
        .kind_raw = @backingInt(publication.PublicationKind.first),
    }, input);
    var budget: reconnect_resident_budget.ReconnectAdmissionBudget = .{};
    try budget.initInPlace(identity.process_nonce);
    try testing.expectEqual(
        fixtures[0].adapter.connectionGeneration(),
        fixtures[1].adapter.connectionGeneration(),
    );
    var incumbents: [7]reconnect_resident_budget.Lease = @splat(.{});
    for (&incumbents) |*lease| try budget.reserve(lease, reconnect_resident_budget.max_entry_bytes, .candidate);
    const queued = (try admissions.peek()).?;
    try testing.expectEqual(
        ReconnectDrainResult.retry_later,
        try backend_value.drainReconnectAdmission(&admissions, &budget),
    );
    try testing.expectEqualDeep(queued, (try admissions.peek()).?);
    try testing.expectEqual(@as(u8, 1), admissions.count);
    try testing.expectEqual(@as(usize, 7), (try budget.snapshot()).live_entries);
    for (&fixtures) |*fixture| {
        try testing.expect(!remote_runtime.testing_api.hasChargedReconnectAdmission(&fixture.runtime));
    }
    try budget.release(&incumbents[0], .candidate);
    try budget.release(&incumbents[1], .candidate);
    try testing.expectEqual(
        ReconnectDrainResult.started,
        try backend_value.drainReconnectAdmission(&admissions, &budget),
    );
    try testing.expectEqual(@as(u8, 0), admissions.count);
    // host admission 하나는 charge 하나다(CR6e-c3b2c) — incumbent 5 + host 1.
    try testing.expectEqual(@as(usize, 6), (try budget.snapshot()).live_entries);
    // anchor 는 handle 최솟값(1 = fixtures[0])이고 형제는 identity-only 다.
    try testing.expect(remote_runtime.testing_api.hasChargedReconnectAdmission(&fixtures[0].runtime));
    try testing.expect(!remote_runtime.testing_api.hasChargedReconnectAdmission(&fixtures[1].runtime));
    for (&fixtures) |*fixture| {
        try testing.expect(RemoteRuntime.backend_api.matchesBoundReconnectIdentity(
            &fixture.runtime,
            1,
            3,
            input.connection_generation,
            (@as(u128, 1) << 96) | 1,
            1,
        ));
        try testing.expect(!RemoteRuntime.backend_api.matchesBoundReconnectIdentity(
            &fixture.runtime,
            1,
            3,
            input.connection_generation,
            1,
            1,
        ));
        try remote_runtime.testing_api.releaseBoundReconnectAdmission(&fixture.runtime, &budget);
    }
    for (incumbents[2..]) |*lease| try budget.release(lease, .candidate);
    try budget.deinit();
}

/// CR6e-c3b2c host 단위 resident charge 판정자들이 공유하는 한 host·N runtime 무대.
///
/// **왜 N 을 바꿔 가며 재는가**(2026-09-29 실측): runtime 13개 host 가 read_timeout 으로 poison 된 뒤
/// admission 은 게시됐지만 재접속 job 이 3분 동안 한 번도 시작되지 않았다. 예전 bind 는 host 의 runtime
/// **전부**에 최악치 charge(`max_entry_bytes`)를 한꺼번에 잡아서, 빈 예산으로도 7개까지만 들어갔다 —
/// 8개 이상인 host 는 `.retry_later` 를 영원히 반복했다. 7(예전에도 통과하던 대조군)·8(첫 실패)·13(실측)을 잰다.
const HostChargeScenario = enum {
    /// 빈 예산 — N 과 무관하게 첫 drain 에 시작하고 charge 는 하나다.
    empty_budget,
    /// 다른 host 들의 charge 가 byte cap 을 채우고 있으면 기다렸다가, 하나가 풀리면 시작한다(gate 는 살아 있다).
    wait_then_release,
    /// anchor 가 재접속 도중 떠나도 host 의 charge 는 남은 형제 중 handle 최솟값에게 넘어가 하나로 남는다.
    /// 제품 close 경로(`remove` vtable: ready_remove → fetchRemove → 이전 → destroy)를 그대로 탄다.
    anchor_teardown,
    /// backend `deinit` 처럼 정산 없이 모든 runtime 을 teardown 해도(anchor 먼저) charge 는 정확히 0 으로
    /// 돌아온다 — 살아남는 형제가 없으므로 이전이 필요 없다.
    teardown_without_settle,
    /// 같은 host 에 charged 가 0개·2개인 결속은 결속 검증과 정산 preflight 둘 다 InvalidAuthority 로 거부된다.
    charge_count_violation,
};

fn runHostChargeScenario(comptime runtime_count: usize, comptime scenario: HostChargeScenario) !void {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();
    const identity = HostAdapter.publicationProcessIdentity() orelse return error.TestUnexpectedResult;
    var budget: reconnect_resident_budget.ReconnectAdmissionBudget = .{};
    try budget.initInPlace(identity.process_nonce);
    defer budget.deinit() catch {};
    const fixtures = try testing.allocator.alloc(remote_runtime.testing_api.SemanticFixture, runtime_count);
    defer testing.allocator.free(fixtures);
    var initialized: usize = 0;
    defer for (fixtures[0..initialized]) |*fixture| fixture.deinit();
    for (fixtures) |*fixture| {
        try fixture.initInPlace();
        initialized += 1;
    }
    var backend_value = b5TestBackend(testing.allocator);
    try backend_value.claimProductSingleton();
    defer {
        backend_value.runtimes.clearRetainingCapacity();
        backend_value.deinit();
    }
    // HashMap 순회 순서는 삽입 순서가 아니다 — handle 을 거꾸로 넣어 «첫 순회 = anchor» 우연을 막는다.
    var reverse = runtime_count;
    while (reverse > 0) : (reverse -= 1) {
        try backend_value.runtimes.put(testing.allocator, reverse, .{
            .runtime = &fixtures[reverse - 1].runtime,
            .host_id = 1,
            .host_adapter_generation = 3,
            .runtime_generation = 1,
        });
    }
    var admissions: reconnect_admission_owner.Owner = .{};
    try admissions.initInPlace(identity.process_nonce);
    const publication = @import("maru").observability.incident_publication_contract;
    const incident = @import("maru").observability.connection_incident;
    const input: publication.IncidentInput = .{
        .timestamp_ns = 1,
        .host_id = 1,
        .host_adapter_generation = 3,
        .connection_generation = fixtures[0].adapter.connectionGeneration(),
        .wire_major = 1,
        .reason_raw = @backingInt(incident.ConnectionReason.read_timeout),
        .scope_raw = @backingInt(incident.Scope.connection),
        .disposition_raw = @backingInt(incident.Disposition.reconnect),
        .source_site_raw = @backingInt(incident.SourceSite.client_read),
        .host_class_raw = @backingInt(incident.HostClass.current),
        .parser_phase_raw = @backingInt(incident.ParserPhase.idle),
        .outbound_phase_raw = @backingInt(incident.OutboundPhase.idle),
    };
    const incident_nonce: u128 = (@as(u128, 1) << 96) | 1;
    try admissions.admit(.{
        .publication = .{
            .incident_id = .{ .app_instance_nonce = incident_nonce, .sequence = 1 },
            .detail_present = true,
            .detail_slot = 0,
            .aggregate_slot = 0,
            .aggregate_generation = 1,
        },
        .wake = .queued,
        .kind_raw = @backingInt(publication.PublicationKind.first),
    }, input);
    const snapshot: reconnect_worker_owner.Snapshot = .{
        .host_id = 1,
        .pool_membership_generation = 3,
        .connection_generation = input.connection_generation,
        .incident_app_instance_nonce = incident_nonce,
        .incident_sequence = 1,
        .absolute_deadline_ns = 1,
    };

    // 다른 host 들의 재접속이 byte cap 을 채운 상태(최악치 7개 = 7 × 16.25 MiB, 하나 더면 128 MiB 초과).
    var incumbents: [7]reconnect_resident_budget.Lease = @splat(.{});
    var incumbent_count: usize = 0;
    defer for (incumbents[0..incumbent_count]) |*lease| {
        if (lease.active) budget.release(lease, .candidate) catch {};
    };
    if (scenario == .wait_then_release) {
        for (&incumbents) |*lease| {
            try budget.reserve(lease, reconnect_resident_budget.max_entry_bytes, .candidate);
            incumbent_count += 1;
        }
        for (0..3) |_| try testing.expectEqual(
            ReconnectDrainResult.retry_later,
            try backend_value.drainReconnectAdmission(&admissions, &budget),
        );
        // 기다리는 동안 admission 은 보존되고 어떤 runtime 도 결속되지 않는다.
        try testing.expectEqual(@as(u8, 1), admissions.count);
        for (fixtures) |*fixture| try testing.expect(!RemoteRuntime.backend_api.matchesBoundReconnectIdentity(
            &fixture.runtime,
            1,
            3,
            input.connection_generation,
            incident_nonce,
            1,
        ));
        try budget.release(&incumbents[0], .candidate);
    }
    const live_before = (try budget.snapshot()).live_entries;

    // 한 frame 에 한 번 drain 한다. 예전 결함은 «잠깐 기다리면 풀리는» 것이 아니라 영원히 안 풀렸으므로
    // 여러 번 돌려도 `.started` 가 안 나오면 livelock 이다.
    var result: ReconnectDrainResult = .idle;
    for (0..3) |_| {
        result = try backend_value.drainReconnectAdmission(&admissions, &budget);
        if (result == .started) break;
    }
    try testing.expectEqual(ReconnectDrainResult.started, result);
    try testing.expectEqual(@as(u8, 0), admissions.count);
    for (fixtures) |*fixture| try testing.expect(RemoteRuntime.backend_api.matchesBoundReconnectIdentity(
        &fixture.runtime,
        1,
        3,
        input.connection_generation,
        incident_nonce,
        1,
    ));
    // host 하나 = charge 하나. anchor 는 handle 최솟값(1 = fixtures[0])이고 형제는 identity-only 다.
    try testing.expectEqual(live_before + 1, (try budget.snapshot()).live_entries);
    try testing.expect(remote_runtime.testing_api.hasChargedReconnectAdmission(&fixtures[0].runtime));
    for (fixtures[1..]) |*fixture|
        try testing.expect(!remote_runtime.testing_api.hasChargedReconnectAdmission(&fixture.runtime));
    try backend_value.validateBoundReconnectSnapshot(snapshot);

    var settled_from: usize = 0;
    if (scenario == .charge_count_violation) {
        const projection = remote_runtime.testing_api.boundReconnectProjection(&fixtures[1].runtime) orelse
            return error.TestUnexpectedResult;
        // charged 2개: 형제 하나를 lease 포함 결속으로 바꾼다.
        try remote_runtime.testing_api.releaseBoundReconnectAdmission(&fixtures[1].runtime, &budget);
        try RemoteRuntime.backend_api.bindReconnectAdmission(
            &fixtures[1].runtime,
            &budget,
            projection,
            reconnect_resident_budget.max_entry_bytes,
        );
        try testing.expectError(error.InvalidAuthority, backend_value.validateBoundReconnectSnapshot(snapshot));
        try testing.expectError(
            error.InvalidAuthority,
            backend_value.preflightBoundReconnectSnapshotSettlement(snapshot, &budget),
        );
        // charged 0개: 형제를 identity-only 로 되돌리고 anchor 의 charge 도 뺀다.
        try remote_runtime.testing_api.releaseBoundReconnectAdmission(&fixtures[1].runtime, &budget);
        try RemoteRuntime.backend_api.bindReconnectAdmissionIdentity(&fixtures[1].runtime, &budget, projection);
        try remote_runtime.testing_api.releaseBoundReconnectAdmission(&fixtures[0].runtime, &budget);
        try RemoteRuntime.backend_api.bindReconnectAdmissionIdentity(&fixtures[0].runtime, &budget, projection);
        try testing.expectEqual(live_before, (try budget.snapshot()).live_entries);
        try testing.expectError(error.InvalidAuthority, backend_value.validateBoundReconnectSnapshot(snapshot));
        try testing.expectError(
            error.InvalidAuthority,
            backend_value.preflightBoundReconnectSnapshotSettlement(snapshot, &budget),
        );
        // 대조군: charge 하나로 되돌리면 다시 통과하고 정상 정산된다.
        try remote_runtime.testing_api.releaseBoundReconnectAdmission(&fixtures[0].runtime, &budget);
        try RemoteRuntime.backend_api.bindReconnectAdmission(
            &fixtures[0].runtime,
            &budget,
            projection,
            reconnect_resident_budget.max_entry_bytes,
        );
        try backend_value.validateBoundReconnectSnapshot(snapshot);
    }
    if (scenario == .teardown_without_settle) {
        // backend `deinit` 의 destroy 루프는 runtime 마다 `executor.deinit` 을 부른다. 순서는 map 순서라
        // anchor 가 먼저 갈 수 있다 — 그 최악 순서로 teardown 한다(fixture 의 deinit 이 그 leaf 를 부른다).
        for (fixtures) |*fixture| fixture.deinit();
        initialized = 0;
        backend_value.runtimes.clearRetainingCapacity();
        try testing.expectEqual(live_before, (try budget.snapshot()).live_entries);
        try testing.expectEqual(@as(usize, 0), (try budget.snapshot()).live_bytes);
        return;
    }
    if (scenario == .anchor_teardown) {
        // anchor(handle 1)를 제품 close 경로로 뗀다: close authority 를 ready_remove 까지 올리고 vtable
        // `remove` 를 부른다. `skip_destroy` 는 fixture 가 소유한 runtime 의 free 만 막는다 — 이전은 그 앞이다.
        const anchor = &fixtures[0].runtime;
        try close_authority.prepareCurrent(&anchor.close_authority, .{
            .runtime_addr = @intFromPtr(anchor),
            .handle = 1,
            .runtime_generation = 1,
            .host_id = 1,
            .close_request_generation = 1,
            .close_schedule_ticket = 1,
            .request_kind = .finish_after_termination,
            .disposition = .terminate_host,
        });
        try close_authority.advance(&anchor.close_authority, .open, .routing_tombstoned);
        try close_authority.advance(&anchor.close_authority, .routing_tombstoned, .settling);
        try testing.expect(try close_authority.publishReadyRemove(&anchor.close_authority, true));
        B5TestState.skip_destroy = true;
        defer B5TestState.skip_destroy = false;
        try testing.expectEqual(term_backend.RemoveProgress.removed, RemoteTermBackend.remove(&backend_value, 1));
        try testing.expect(!backend_value.runtimes.contains(1));
        try testing.expectEqual(live_before + 1, (try budget.snapshot()).live_entries);
        try testing.expect(!remote_runtime.testing_api.hasChargedReconnectAdmission(&fixtures[0].runtime));
        // 다음 상속자는 남은 것 중 handle 최솟값(2 = fixtures[1])이다.
        try testing.expect(remote_runtime.testing_api.hasChargedReconnectAdmission(&fixtures[1].runtime));
        for (fixtures[2..]) |*fixture|
            try testing.expect(!remote_runtime.testing_api.hasChargedReconnectAdmission(&fixture.runtime));
        try backend_value.validateBoundReconnectSnapshot(snapshot);
        // 떠난 anchor 는 identity-only 로 남아 자기 teardown 이 lease 없이 결속만 푼다.
        try remote_runtime.testing_api.releaseBoundReconnectAdmission(&fixtures[0].runtime, &budget);
        try testing.expectEqual(live_before + 1, (try budget.snapshot()).live_entries);
        settled_from = 1;
    }
    try backend_value.settleBoundReconnectSnapshot(snapshot, &budget);
    try testing.expectEqual(live_before, (try budget.snapshot()).live_entries);
    for (fixtures[settled_from..]) |*fixture| try testing.expect(!RemoteRuntime.backend_api.matchesBoundReconnectIdentity(
        &fixture.runtime,
        1,
        3,
        input.connection_generation,
        incident_nonce,
        1,
    ));
}

test "CR6e-c3b2c host charge: runtime 7개 host 는 빈 예산에서 재접속을 시작한다" {
    try runHostChargeScenario(7, .empty_budget);
}

test "CR6e-c3b2c host charge: runtime 8개 host 도 빈 예산에서 재접속을 시작한다" {
    try runHostChargeScenario(8, .empty_budget);
}

test "CR6e-c3b2c host charge: runtime 13개 host 도 빈 예산에서 재접속을 시작한다" {
    try runHostChargeScenario(13, .empty_budget);
}

test "CR6e-c3b2c host charge: 예산이 차 있으면 13개 host 도 기다렸다가 하나가 풀리면 시작한다" {
    try runHostChargeScenario(13, .wait_then_release);
}

test "CR6e-c3b2c host charge: anchor 가 떠나면 charge 는 남은 형제에게 넘어가 하나로 남는다" {
    try runHostChargeScenario(8, .anchor_teardown);
}

test "CR6e-c3b2c host charge: 정산 없이 anchor 부터 teardown 해도 charge 는 0 으로 돌아온다" {
    try runHostChargeScenario(8, .teardown_without_settle);
}

test "CR6e-c3b2c host charge: 같은 host 에 charged 가 0개나 2개면 결속 검증과 정산이 거부한다" {
    try runHostChargeScenario(8, .charge_count_violation);
}

// ─────────────────────────────────────────────────────────────────────────────
// process smoke (실 macOS: fork된 host에 TermRuntimeBackend **계약으로** 원격 runtime을 몬다)
//
// 이 테스트가 증명하는 것(그리고 왜 e3에서 중요한가): GUI는 backend가 로컬인지 원격인지 모르고 `TermRuntimeBackend`
// 계약만 부른다. 그 계약(spawn→attach→pump→writeInput→close/remove)이 실 host runtime을 실제로 구동하고, pump가
// delta stream을 drainAvailable로 소비해 Surface에 입력 echo가 반영되는지 고정한다 — 즉 app_session이 이 backend를
// 꽂기만 하면(e3-4) host-backed 터미널이 in-process와 같은 코드로 도는지 검증. 실 forkpty·socket이라 macOS opt-in.
// ─────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const c = std.c;
const posix = std.posix;
const daemon = @import("daemon.zig");

extern "c" fn usleep(usec: c_uint) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn addOwnedClient(pool: *AdapterPool, allocator: std.mem.Allocator, source: *client_mod.Client) !u128 {
    errdefer source.deinit();
    const adapter = try allocator.create(HostAdapter);
    errdefer allocator.destroy(adapter);
    try HostAdapter.initInPlace(adapter, allocator, source);
    errdefer adapter.deinit();
    const host_id = adapter.hostId();
    try pool.addOwned(host_id, adapter);
    return host_id;
}

/// 제품(`publishManagedRemoteAdapter`)처럼 incident 바인딩을 가진 연결을 등록한다. 바인딩이 없으면 끊김을 게시할 수 없다.
fn addManagedClient(pool: *AdapterPool, allocator: std.mem.Allocator, source: *client_mod.Client) !u128 {
    errdefer source.deinit();
    const host_id = source.host_id;
    const adapter = try allocator.create(HostAdapter);
    var pool_owns = false;
    errdefer if (!pool_owns) allocator.destroy(adapter);
    var permit: maru.observability.incident_binding_contract.PreparedHostPublication = .{};
    try pool.prepareOwnedPublication(host_id, adapter, &permit);
    try HostAdapter.initManagedInPlace(adapter, allocator, source, &permit);
    pool.commitOwnedPublication(adapter, &permit);
    pool_owns = true;
    return host_id;
}

fn b5TestBackend(allocator: std.mem.Allocator) RemoteTermBackend {
    return .{
        .allocator = allocator,
        .io = testing.io,
        .client = null,
        .surface_runtime = @ptrFromInt(@alignOf(SurfaceRuntime)),
    };
}

fn cr5bBeforeConnectProbe(backend: *RemoteTermBackend, job: *const HostReconnectJob) void {
    B5TestState.cr5b_before_connect_seen = true;
    B5TestState.cr5b_before_connect_valid = job.valid(backend) and
        job.state_raw == @backingInt(HostReconnectJobState.preparing) and
        job.runtime_row_count == 3 and
        job.runtime_rows[0].identity.runtime_handle == 10 and
        job.runtime_rows[1].identity.runtime_handle == 20 and
        job.runtime_rows[2].identity.runtime_handle == 30;
    B5TestState.cr5b_before_connect_row_count = job.runtime_row_count;
}

fn putCr5bRuntime(
    backend: *RemoteTermBackend,
    handle: RuntimeHandle,
    fixture: *remote_runtime.testing_api.SemanticFixture,
    host_id: u128,
    adapter_generation: u64,
    runtime_generation: u64,
    runtime_id_hex: [32]u8,
) !void {
    fixture.runtime.runtime_id_hex = runtime_id_hex;
    try backend.runtimes.put(testing.allocator, handle, .{
        .runtime = &fixture.runtime,
        .host_id = host_id,
        .host_adapter_generation = adapter_generation,
        .runtime_generation = runtime_generation,
    });
}

test "CR4a actual issuer job은 connected Client를 final address에서 exact once 소유한다" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();

    var current_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &current_fds));
    defer _ = c.close(current_fds[1]);
    var current: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = current_fds[0],
        .host_id = 91,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    var pool = AdapterPool.init(testing.allocator);
    defer pool.deinit();
    try testing.expectEqual(@as(u128, 91), try addOwnedClient(&pool, testing.allocator, &current));
    var backend_value = RemoteTermBackend.initAttachOnlyWithPool(
        testing.allocator,
        testing.io,
        &pool,
        @ptrFromInt(@alignOf(SurfaceRuntime)),
    );
    try backend_value.claimProductSingleton();
    defer backend_value.deinit();
    var runtime_fixture: remote_runtime.testing_api.SemanticFixture = undefined;
    try runtime_fixture.initInPlace();
    defer {
        _ = backend_value.runtimes.remove(1);
        runtime_fixture.deinit();
    }
    try backend_value.runtimes.put(testing.allocator, 1, .{
        .runtime = &runtime_fixture.runtime,
        .host_id = 91,
        .host_adapter_generation = pool.adapterGeneration(91).?,
        .runtime_generation = 1,
    });

    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds));
    defer _ = c.close(fds[1]);
    var source: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = fds[0],
        .host_id = 91,
        .runtime_catchup_barrier_v1 = true,
        .connection_profile = .gui,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    var clock = struct {
        now_ns: i128 = 10,

        fn read(context: *anyopaque) i128 {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.now_ns;
        }
    }{};
    const phase = attach_phase_deadline.PhaseDeadline.fromAbsolute(.connect_hello, .fromInjected(
        .{ .context = &clock, .now_ns = @TypeOf(clock).read },
        100,
    ));
    clock.now_ns = 100;
    try testing.expectEqual(
        HostReconnectStart.invalid_authority,
        backend_value.beginHostReconnectConnect("/tmp/maru-cr4a-expired-must-not-connect", 91, phase),
    );
    try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
    try testing.expect(!backend_value.host_reconnect_preparing);
    clock.now_ns = 10;
    if (builtin.os.tag == .macos) {
        const failed = backend_value.beginHostReconnectConnect(
            "/tmp/maru-cr4a-actual-issuer-missing-base",
            91,
            phase,
        );
        try testing.expectEqual(host_connect.FailureReason.invalid_manifest, failed.failed);
        try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
        try testing.expect(!backend_value.host_reconnect_preparing);
        try testing.expectEqual(@as(u64, 1), backend_value.next_host_reconnect_job_generation);
    }
    const generation_before_oom = backend_value.next_host_reconnect_job_generation;
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    backend_value.allocator = failing.allocator();
    const oom = backend_value.beginHostReconnectConnect(
        "/tmp/maru-cr4a-job-allocation-must-fail-first",
        91,
        phase,
    );
    try testing.expectEqual(host_connect.FailureReason.out_of_memory, oom.failed);
    try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
    try testing.expect(!backend_value.host_reconnect_preparing);
    try testing.expectEqual(generation_before_oom, backend_value.next_host_reconnect_job_generation);
    backend_value.allocator = testing.allocator;
    const job = try testing.allocator.create(HostReconnectJob);
    job.* = .{};
    backend_value.host_reconnect_job = job;
    var job_owned = true;
    errdefer if (job_owned) {
        if (job.client) |*owned| owned.deinit();
        backend_value.host_reconnect_job = null;
        testing.allocator.destroy(job);
    };
    try job.prepareForConnect(&backend_value, 91, phase);
    source.runtime_catchup_barrier_v1 = false;
    try testing.expectEqual(
        HostReconnectStart.invalid_authority,
        job.adoptConnected(&backend_value, 91, phase, &source),
    );
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(@backingInt(HostReconnectJobState.preparing), job.state_raw);
    try testing.expectEqual(@as(c.fd_t, fds[0]), source.fd);
    source.runtime_catchup_barrier_v1 = true;
    try testing.expectEqual(
        HostReconnectStart.connected,
        job.adoptConnected(&backend_value, 91, phase, &source),
    );
    try testing.expect(job.valid(&backend_value));
    try testing.expect(!backend_value.host_reconnect_preparing);
    try testing.expect(!backend_value.beginAppQuitShutdown(1));
    try testing.expectEqual(generation_before_oom + 1, backend_value.next_host_reconnect_job_generation);
    try testing.expectEqual(@as(c.fd_t, fds[0]), job.client.?.fd);

    const copied = job.*;
    try testing.expect(!copied.valid(&backend_value));
    const canonical_before = job.*;
    job.host_id = 92;
    try testing.expect(!job.valid(&backend_value));
    job.* = canonical_before;
    job.client.?.upgrade_epoch += 1;
    try testing.expect(!job.valid(&backend_value));
    job.* = canonical_before;
    job.deadline.?.absolute.expires_at_ns += 1;
    try testing.expect(!job.valid(&backend_value));
    job.* = canonical_before;
    job.backend_generation += 1;
    try testing.expect(!job.valid(&backend_value));
    job.* = canonical_before;
    job.pid +%= 1;
    try testing.expect(!job.valid(&backend_value));
    job.* = canonical_before;
    job.process_nonce +%= 1;
    try testing.expect(!job.valid(&backend_value));
    job.* = canonical_before;
    job.adapter_generation += 1;
    try testing.expect(!job.valid(&backend_value));
    job.* = canonical_before;
    job.expected_connection_generation += 1;
    try testing.expect(!job.valid(&backend_value));
    job.* = canonical_before;
    var invalid_state: u16 = 2;
    while (invalid_state <= std.math.maxInt(u8)) : (invalid_state += 1) {
        job.state_raw = @intCast(invalid_state);
        try testing.expect(!job.valid(&backend_value));
        job.* = canonical_before;
    }
    try testing.expect(job.valid(&backend_value));

    var second_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &second_fds));
    defer _ = c.close(second_fds[1]);
    var second: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = second_fds[0],
        .host_id = 91,
        .runtime_catchup_barrier_v1 = true,
        .connection_profile = .gui,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    defer second.deinit();
    try testing.expectEqual(
        HostReconnectStart.busy,
        job.adoptConnected(&backend_value, 91, phase, &second),
    );
    try testing.expectEqualDeep(canonical_before, job.*);
    try testing.expectEqual(
        HostReconnectStart.busy,
        backend_value.beginHostReconnectConnect("/tmp/maru-cr4a-busy-must-not-connect", 91, phase),
    );
    try testing.expectEqualDeep(canonical_before, job.*);

    try backend_value.abortHostReconnectConnect();
    job_owned = false;
    try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
    try testing.expectError(error.InvalidHostReconnectJob, backend_value.abortHostReconnectConnect());
}

test "CR5b-1 host job은 actual connect 전에 same-host runtime set을 final address에 봉인한다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try testing.expect(@sizeOf(HostReconnectJob) <= 512 * 1024);
    try HostAdapter.initializeProcessRuntime();

    var current_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &current_fds));
    defer _ = c.close(current_fds[1]);
    var current: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = current_fds[0],
        .host_id = 91,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    var sibling_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &sibling_fds));
    defer _ = c.close(sibling_fds[1]);
    var sibling: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = sibling_fds[0],
        .host_id = 92,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    var pool = AdapterPool.init(testing.allocator);
    defer pool.deinit();
    try testing.expectEqual(@as(u128, 91), try addOwnedClient(&pool, testing.allocator, &current));
    try testing.expectEqual(@as(u128, 92), try addOwnedClient(&pool, testing.allocator, &sibling));
    var backend_value = RemoteTermBackend.initAttachOnlyWithPool(
        testing.allocator,
        testing.io,
        &pool,
        @ptrFromInt(@alignOf(SurfaceRuntime)),
    );
    try backend_value.claimProductSingleton();
    defer backend_value.deinit();

    var fixtures: [4]remote_runtime.testing_api.SemanticFixture = undefined;
    for (&fixtures) |*fixture| try fixture.initInPlace();
    defer for (&fixtures) |*fixture| fixture.deinit();
    defer {
        _ = backend_value.runtimes.remove(10);
        _ = backend_value.runtimes.remove(20);
        _ = backend_value.runtimes.remove(30);
        _ = backend_value.runtimes.remove(40);
    }
    const host_generation = pool.adapterGeneration(91).?;
    try putCr5bRuntime(&backend_value, 30, &fixtures[0], 91, host_generation, 3, "000000000000000000000000000000a3".*);
    try putCr5bRuntime(&backend_value, 10, &fixtures[1], 91, host_generation, 1, "000000000000000000000000000000a1".*);
    try putCr5bRuntime(&backend_value, 20, &fixtures[2], 91, host_generation, 2, "000000000000000000000000000000a2".*);
    try putCr5bRuntime(
        &backend_value,
        40,
        &fixtures[3],
        92,
        pool.adapterGeneration(92).?,
        4,
        "000000000000000000000000000000b1".*,
    );

    var clock = struct {
        now_ns: i128 = 10,
        fn read(context: *anyopaque) i128 {
            return @as(*@This(), @ptrCast(@alignCast(context))).now_ns;
        }
    }{};
    const phase = attach_phase_deadline.PhaseDeadline.fromAbsolute(.connect_hello, .fromInjected(
        .{ .context = &clock, .now_ns = @TypeOf(clock).read },
        100,
    ));
    B5TestState.cr5b_before_connect_seen = false;
    B5TestState.cr5b_before_connect_valid = false;
    B5TestState.cr5b_before_connect_row_count = 0;
    B5TestState.cr5b_before_connect_hook = cr5bBeforeConnectProbe;
    defer B5TestState.cr5b_before_connect_hook = null;
    const result = backend_value.beginHostReconnectConnect(
        "/tmp/maru-cr5b1-missing-manifest-must-run-after-capture",
        91,
        phase,
    );
    try testing.expectEqual(host_connect.FailureReason.invalid_manifest, result.failed);
    try testing.expect(B5TestState.cr5b_before_connect_seen);
    try testing.expect(B5TestState.cr5b_before_connect_valid);
    try testing.expectEqual(@as(u32, 3), B5TestState.cr5b_before_connect_row_count);
    try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
    try testing.expectEqual(@as(u64, 1), backend_value.next_host_reconnect_job_generation);
    try testing.expectEqual(@as(usize, 4), backend_value.runtimes.count());
    try testing.expectEqual(@as(u64, 1), pool.get(91).?.connectionGeneration());
}

test "CR5b-1 host job runtime set은 copy membership identity drift와 empty를 mutation 없이 거부한다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();

    var current_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &current_fds));
    defer _ = c.close(current_fds[1]);
    var current: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = current_fds[0],
        .host_id = 91,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    var pool = AdapterPool.init(testing.allocator);
    defer pool.deinit();
    try testing.expectEqual(@as(u128, 91), try addOwnedClient(&pool, testing.allocator, &current));
    var backend_value = RemoteTermBackend.initAttachOnlyWithPool(
        testing.allocator,
        testing.io,
        &pool,
        @ptrFromInt(@alignOf(SurfaceRuntime)),
    );
    try backend_value.claimProductSingleton();
    defer backend_value.deinit();
    var fixtures: [4]remote_runtime.testing_api.SemanticFixture = undefined;
    for (&fixtures) |*fixture| try fixture.initInPlace();
    defer for (&fixtures) |*fixture| fixture.deinit();
    defer {
        _ = backend_value.runtimes.remove(10);
        _ = backend_value.runtimes.remove(20);
        _ = backend_value.runtimes.remove(30);
        _ = backend_value.runtimes.remove(40);
    }
    const adapter_generation = pool.adapterGeneration(91).?;
    try putCr5bRuntime(&backend_value, 10, &fixtures[0], 91, adapter_generation, 1, "000000000000000000000000000000c1".*);
    try putCr5bRuntime(&backend_value, 20, &fixtures[1], 91, adapter_generation, 2, "000000000000000000000000000000c2".*);
    try putCr5bRuntime(&backend_value, 30, &fixtures[2], 91, adapter_generation, 3, "000000000000000000000000000000c3".*);
    try putCr5bRuntime(&backend_value, 40, &fixtures[3], 92, 7, 4, "000000000000000000000000000000d1".*);
    var clock = struct {
        now_ns: i128 = 10,
        fn read(context: *anyopaque) i128 {
            return @as(*@This(), @ptrCast(@alignCast(context))).now_ns;
        }
    }{};
    const phase = attach_phase_deadline.PhaseDeadline.fromAbsolute(.connect_hello, .fromInjected(
        .{ .context = &clock, .now_ns = @TypeOf(clock).read },
        100,
    ));
    const job = try testing.allocator.create(HostReconnectJob);
    job.* = .{};
    backend_value.host_reconnect_job = job;
    defer {
        backend_value.host_reconnect_job = null;
        testing.allocator.destroy(job);
    }
    try job.prepareForConnect(&backend_value, 91, phase);
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(@as(u32, 3), job.runtime_row_count);

    const copied = try testing.allocator.create(HostReconnectJob);
    defer testing.allocator.destroy(copied);
    copied.* = job.*;
    try testing.expect(!copied.valid(&backend_value));
    try testing.expect(job.valid(&backend_value));

    job.runtime_rows[1].identity.runtime_id +%= 1;
    try testing.expect(!job.valid(&backend_value));
    job.runtime_rows[1].identity.runtime_id -%= 1;
    try testing.expect(job.valid(&backend_value));
    job.runtime_rows_digest[0] ^= 0x01;
    try testing.expect(!job.valid(&backend_value));
    job.runtime_rows_digest[0] ^= 0x01;
    try testing.expect(job.valid(&backend_value));
    job.runtime_row_count -= 1;
    try testing.expect(!job.valid(&backend_value));
    job.runtime_row_count += 1;
    try testing.expect(job.valid(&backend_value));

    const entry20 = backend_value.runtimes.getPtr(20).?;
    entry20.runtime_generation += 1;
    try testing.expect(!job.valid(&backend_value));
    entry20.runtime_generation -= 1;
    try testing.expect(job.valid(&backend_value));
    const runtime20_id = fixtures[1].runtime.runtime_id_hex;
    fixtures[1].runtime.runtime_id_hex = "000000000000000000000000000000ef".*;
    try testing.expect(!job.valid(&backend_value));
    fixtures[1].runtime.runtime_id_hex = runtime20_id;
    try testing.expect(job.valid(&backend_value));
    const runtime20 = entry20.runtime;
    entry20.runtime = &fixtures[0].runtime;
    try testing.expect(!job.valid(&backend_value));
    entry20.runtime = runtime20;
    try testing.expect(job.valid(&backend_value));
    const removed30 = backend_value.runtimes.fetchRemove(30).?;
    try testing.expect(!job.valid(&backend_value));
    try backend_value.runtimes.put(testing.allocator, removed30.key, removed30.value);
    try testing.expect(job.valid(&backend_value));
    const sibling_entry = backend_value.runtimes.getPtr(40).?;
    sibling_entry.host_id = 91;
    sibling_entry.host_adapter_generation = adapter_generation;
    try testing.expect(!job.valid(&backend_value));
    sibling_entry.host_id = 92;
    sibling_entry.host_adapter_generation = 7;
    try testing.expect(job.valid(&backend_value));

    job.* = .{};
    backend_value.host_reconnect_job = null;
    _ = backend_value.runtimes.remove(10);
    _ = backend_value.runtimes.remove(20);
    _ = backend_value.runtimes.remove(30);
    const empty = try testing.allocator.create(HostReconnectJob);
    defer testing.allocator.destroy(empty);
    empty.* = .{};
    backend_value.host_reconnect_job = empty;
    try testing.expectError(error.InvalidAuthority, empty.prepareForConnect(&backend_value, 91, phase));
    try testing.expect(empty.pristine());
    try testing.expectEqual(@as(u64, 1), backend_value.next_host_reconnect_job_generation);
    backend_value.host_reconnect_job = null;
}

test "재접속 은퇴 창: 유지보수 틱은 live 가 아닌 attachment 를 펌프하지 않는다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();

    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds));
    var client: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = fds[0],
        .host_id = 91,
        .parser = framing.FrameParser.init(testing.allocator),
        .attachment_capabilities = .{ .peer_attach_generation = true },
        .metadata_support = .supported,
        .compatibility_profile = @import("compatibility.zig").profileForMajor(protocol.version_major).?,
    };
    var peer = try std.Thread.spawn(
        .{},
        remote_runtime.testing_api.serveSemanticAttachPeers,
        .{ fds[1], @as(usize, 1) },
    );
    var peer_joined = false;
    defer if (!peer_joined) peer.join();

    var pool = AdapterPool.init(testing.allocator);
    defer pool.deinit();
    try testing.expectEqual(@as(u128, 91), try addOwnedClient(&pool, testing.allocator, &client));
    const adapter = pool.get(91).?;
    const adapter_generation = pool.adapterGeneration(91).?;

    var backend_value = RemoteTermBackend.initAttachOnlyWithPool(
        testing.allocator,
        testing.io,
        &pool,
        @ptrFromInt(@alignOf(SurfaceRuntime)),
    );
    try backend_value.claimProductSingleton();
    defer backend_value.deinit();

    var runtime: RemoteRuntime = undefined;
    try remote_runtime.testing_api.initSemanticRuntimeOnAdapter(
        &runtime,
        adapter,
        testing.allocator,
        "000000000000000000000000000000c3".*,
        1,
    );
    peer.join();
    peer_joined = true;
    defer remote_runtime.testing_api.deinitSemanticRuntimeOnAdapter(&runtime);
    try backend_value.runtimes.put(testing.allocator, 1, .{
        .runtime = &runtime,
        .host_id = 91,
        .host_adapter_generation = adapter_generation,
        .runtime_generation = 1,
    });
    defer _ = backend_value.runtimes.remove(1);

    const attachment = &remote_runtime.testing_api.generation(&runtime).attachment.generation;
    B5TestState.event_pump_hook = B4PumpProbe.run;
    defer B5TestState.event_pump_hook = null;

    // **정상 대조.** attached 인 런타임은 실제로 펌프된다. 이게 없으면 뒤의 0 이 「항상 0」으로 공허해진다.
    try testing.expect(attachment.isLive());
    B4PumpProbe.reset();
    backend_value.maintenanceEventTick();
    try testing.expect(B4PumpProbe.count > 0);

    // 재접속이 하는 일: attachment 를 은퇴로 민다. **런타임은 `runtimes` 에 그대로 남는다** —
    // 은퇴 준비는 맵에서 빼지 않는다 — 재접속의 은퇴 준비 단계가 그 자리를 다시 조회한다.
    try attachment.prepareHostRetirement(adapter, @intFromPtr(&backend_value), 1);
    try testing.expect(!attachment.isLive());
    try testing.expect(backend_value.runtimes.get(1) != null);

    // 결함이었던 자리: 그 창에서 펌프하면 payload 접근이 abort 했다(실측: 재접속이 연결까지 간 5회 중 4회
    // 패닉, 재접속 없는 ~25회는 0회). 이제는 고르지 않는다.
    B4PumpProbe.reset();
    remote_runtime.testing_api.generation(&runtime).frame_summary_ready = false;
    backend_value.maintenanceEventTick();
    try testing.expectEqual(@as(usize, 0), B4PumpProbe.count);

    // **건너뛴 것이 둘 이상이어도 계수가 리셋되면 안 된다.** `runtimes` 는 `AutoHashMap` 이라 반복
    // 순서가 규정돼 있지 않다 — 「처음 걸린 것」을 쫓으면 대상이 매 틱 바뀌어 경고가 영영 안 뜬다.
    // 같은 런타임을 두 handle 로 넣어 그 상황을 만든다(둘 다 은퇴 상태라 둘 다 건너뛰어진다).
    try backend_value.runtimes.put(testing.allocator, 2, .{
        .runtime = &runtime,
        .host_id = 91,
        .host_adapter_generation = adapter_generation,
        .runtime_generation = 1,
    });
    backend_value.not_live_skip_handle = 0;
    backend_value.not_live_skip_ticks = 0;
    for (0..8) |_| {
        remote_runtime.testing_api.generation(&runtime).frame_summary_ready = false;
        backend_value.maintenanceEventTick();
    }
    try testing.expectEqual(@as(RuntimeHandle, 1), backend_value.not_live_skip_handle);
    try testing.expectEqual(@as(u32, 8), backend_value.not_live_skip_ticks);
    _ = backend_value.runtimes.remove(2);
    backend_value.not_live_skip_handle = 1;
    backend_value.not_live_skip_ticks = 1;
    backend_value.not_live_skip_reported = false;

    // **짧은 건너뜀은 조용해야 한다.** 재접속 창은 몇 프레임이면 지나가고, 그때마다 경고를 남기면
    // 그 줄이 쓸모를 잃는다. 상한 직전까지는 보고하지 않는다.
    try testing.expect(!backend_value.not_live_skip_reported);
    while (backend_value.not_live_skip_ticks < RemoteTermBackend.not_live_skip_warn_ticks - 1) {
        remote_runtime.testing_api.generation(&runtime).frame_summary_ready = false;
        backend_value.maintenanceEventTick();
    }
    try testing.expect(!backend_value.not_live_skip_reported);

    // **오래가면 남긴다.** 아무 말 없이 멈춘 pane 을 로그로 찾을 수 있어야 한다.
    remote_runtime.testing_api.generation(&runtime).frame_summary_ready = false;
    backend_value.maintenanceEventTick();
    try testing.expect(backend_value.not_live_skip_reported);
    try testing.expectEqual(@as(RuntimeHandle, 1), backend_value.not_live_skip_handle);

    // 은퇴를 되돌려 평소 해체 경로로 돌려놓는다 — 준비 상태로 두면 teardown 불변식이 걸린다.
    try attachment.abortHostRetirement(adapter, @intFromPtr(&backend_value), 1);

    // **회복하면 풀린다.** 안 풀면 한 번 걸린 런타임이 영원히 「멈춰 있다」로 남는다.
    try testing.expect(attachment.isLive());
    B4PumpProbe.reset();
    remote_runtime.testing_api.generation(&runtime).frame_summary_ready = false;
    backend_value.maintenanceEventTick();
    try testing.expect(!backend_value.not_live_skip_reported);
    try testing.expectEqual(@as(u32, 0), backend_value.not_live_skip_ticks);
    try testing.expect(B4PumpProbe.count > 0);
}

test "CR6e-c3 main owner adopts only the exact bound worker candidate" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();
    const identity = HostAdapter.publicationProcessIdentity() orelse return error.TestUnexpectedResult;

    var current_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &current_fds));
    var current: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = current_fds[0],
        .host_id = 91,
        .parser = framing.FrameParser.init(testing.allocator),
        .attachment_capabilities = .{ .peer_attach_generation = true },
        .metadata_support = .supported,
        .compatibility_profile = @import("compatibility.zig").profileForMajor(protocol.version_major).?,
    };
    var attach_peer = try std.Thread.spawn(
        .{},
        remote_runtime.testing_api.serveSemanticAttachPeers,
        .{ current_fds[1], @as(usize, 1) },
    );
    var attach_peer_joined = false;
    defer if (!attach_peer_joined) attach_peer.join();

    var pool = AdapterPool.init(testing.allocator);
    defer pool.deinit();
    try testing.expectEqual(@as(u128, 91), try addOwnedClient(&pool, testing.allocator, &current));
    const adapter = pool.get(91).?;
    const adapter_generation = pool.adapterGeneration(91).?;
    const connection_generation = adapter.connectionGeneration();
    var backend_value = RemoteTermBackend.initAttachOnlyWithPool(
        testing.allocator,
        testing.io,
        &pool,
        @ptrFromInt(@alignOf(SurfaceRuntime)),
    );
    try backend_value.claimProductSingleton();
    defer backend_value.deinit();
    var runtime: RemoteRuntime = undefined;
    try remote_runtime.testing_api.initSemanticRuntimeOnAdapter(
        &runtime,
        adapter,
        testing.allocator,
        "000000000000000000000000000000c3".*,
        1,
    );
    attach_peer.join();
    attach_peer_joined = true;
    defer remote_runtime.testing_api.deinitSemanticRuntimeOnAdapter(&runtime);
    try backend_value.runtimes.put(testing.allocator, 1, .{
        .runtime = &runtime,
        .host_id = 91,
        .host_adapter_generation = adapter_generation,
        .runtime_generation = 1,
    });
    defer _ = backend_value.runtimes.remove(1);

    const incident_nonce = (@as(u128, 1) << 96) | 0xC3;
    const projection: reconnect_admission_owner.Projection = .{
        .slot_index = 0,
        .slot_generation = 1,
        .host_id = 91,
        .host_adapter_generation = adapter_generation,
        .connection_generation = connection_generation,
        .incident_id = .{ .app_instance_nonce = incident_nonce, .sequence = 7 },
    };
    var budget: reconnect_resident_budget.ReconnectAdmissionBudget = .{};
    try budget.initInPlace(identity.process_nonce);
    try RemoteRuntime.backend_api.bindReconnectAdmission(
        &runtime,
        &budget,
        projection,
        reconnect_resident_budget.max_entry_bytes,
    );
    defer {
        remote_runtime.testing_api.releaseBoundReconnectAdmission(&runtime, &budget) catch unreachable;
        budget.deinit() catch unreachable;
    }

    var fresh_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fresh_fds));
    defer _ = c.close(fresh_fds[1]);
    var fresh: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = fresh_fds[0],
        .host_id = 91,
        .runtime_catchup_barrier_v1 = true,
        .connection_profile = .gui,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    var fresh_owned = true;
    defer if (fresh_owned) fresh.deinit();
    var clock = struct {
        now_ns: i128 = 10,
        fn read(context: *anyopaque) i128 {
            return @as(*@This(), @ptrCast(@alignCast(context))).now_ns;
        }
    }{};
    const deadline_ns: u64 = 100;
    const phase = attach_phase_deadline.PhaseDeadline.fromAbsolute(.connect_hello, .fromInjected(
        .{ .context = &clock, .now_ns = @TypeOf(clock).read },
        deadline_ns,
    ));
    const snapshot: reconnect_worker_owner.Snapshot = .{
        .host_id = 91,
        .pool_membership_generation = adapter_generation,
        .connection_generation = connection_generation,
        .incident_app_instance_nonce = incident_nonce,
        .incident_sequence = 7,
        .absolute_deadline_ns = deadline_ns,
    };
    var stale = snapshot;
    stale.incident_app_instance_nonce = 1;
    try testing.expectEqual(
        HostReconnectStart.invalid_authority,
        backend_value.beginHostReconnectCandidate(stale, phase, &fresh),
    );
    try testing.expectEqual(@as(c.fd_t, fresh_fds[0]), fresh.fd);
    try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
    stale = snapshot;
    stale.incident_sequence += 1;
    try testing.expectEqual(
        HostReconnectStart.invalid_authority,
        backend_value.beginHostReconnectCandidate(stale, phase, &fresh),
    );
    stale = snapshot;
    stale.connection_generation += 1;
    try testing.expectEqual(
        HostReconnectStart.invalid_authority,
        backend_value.beginHostReconnectCandidate(stale, phase, &fresh),
    );
    stale = snapshot;
    stale.pool_membership_generation += 1;
    try testing.expectEqual(
        HostReconnectStart.invalid_authority,
        backend_value.beginHostReconnectCandidate(stale, phase, &fresh),
    );
    stale = snapshot;
    stale.absolute_deadline_ns += 1;
    try testing.expectEqual(
        HostReconnectStart.invalid_authority,
        backend_value.beginHostReconnectCandidate(stale, phase, &fresh),
    );
    try testing.expectEqual(@as(c.fd_t, fresh_fds[0]), fresh.fd);
    try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
    try testing.expectEqual(
        HostReconnectStart.connected,
        backend_value.beginHostReconnectCandidate(snapshot, phase, &fresh),
    );
    fresh_owned = false;
    try testing.expectEqual(@as(c.fd_t, fresh_fds[0]), backend_value.host_reconnect_job.?.client.?.fd);
    try backend_value.abortHostReconnectConnect();
}

test "CR5b-2a host job은 three-runtime retirement를 모두 준비한 뒤 mutation 없이 abort한다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();

    var current_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &current_fds));
    var current: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = current_fds[0],
        .host_id = 91,
        .parser = framing.FrameParser.init(testing.allocator),
        .attachment_capabilities = .{ .peer_attach_generation = true },
        .metadata_support = .supported,
        .compatibility_profile = @import("compatibility.zig").profileForMajor(protocol.version_major).?,
    };
    var attach_peer = try std.Thread.spawn(
        .{},
        remote_runtime.testing_api.serveSemanticAttachPeers,
        .{ current_fds[1], @as(usize, 3) },
    );
    var attach_peer_joined = false;
    defer if (!attach_peer_joined) attach_peer.join();

    var pool = AdapterPool.init(testing.allocator);
    defer pool.deinit();
    try testing.expectEqual(@as(u128, 91), try addOwnedClient(&pool, testing.allocator, &current));
    const adapter = pool.get(91).?;
    const adapter_generation = pool.adapterGeneration(91).?;
    const connection_generation_before = adapter.connectionGeneration();
    var backend_value = RemoteTermBackend.initAttachOnlyWithPool(
        testing.allocator,
        testing.io,
        &pool,
        @ptrFromInt(@alignOf(SurfaceRuntime)),
    );
    try backend_value.claimProductSingleton();
    defer backend_value.deinit();
    var runtimes: [3]RemoteRuntime = undefined;
    var initialized: usize = 0;
    defer {
        var index = initialized;
        while (index > 0) {
            index -= 1;
            remote_runtime.testing_api.deinitSemanticRuntimeOnAdapter(&runtimes[index]);
        }
    }
    const ids = [_][32]u8{
        "000000000000000000000000000000a1".*,
        "000000000000000000000000000000a2".*,
        "000000000000000000000000000000a3".*,
    };
    for (&runtimes, 0..) |*runtime, index| {
        try remote_runtime.testing_api.initSemanticRuntimeOnAdapter(
            runtime,
            adapter,
            testing.allocator,
            ids[index],
            @intCast(index + 1),
        );
        initialized += 1;
        try backend_value.runtimes.put(testing.allocator, @intCast((index + 1) * 10), .{
            .runtime = runtime,
            .host_id = 91,
            .host_adapter_generation = adapter_generation,
            .runtime_generation = @intCast(index + 1),
        });
    }
    attach_peer.join();
    attach_peer_joined = true;
    defer {
        _ = backend_value.runtimes.remove(10);
        _ = backend_value.runtimes.remove(20);
        _ = backend_value.runtimes.remove(30);
    }

    var fresh_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fresh_fds));
    defer _ = c.close(fresh_fds[1]);
    var fresh: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = fresh_fds[0],
        .host_id = 91,
        .runtime_catchup_barrier_v1 = true,
        .connection_profile = .gui,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    var clock = struct {
        now_ns: i128 = 10,
        fn read(context: *anyopaque) i128 {
            return @as(*@This(), @ptrCast(@alignCast(context))).now_ns;
        }
    }{};
    const phase = attach_phase_deadline.PhaseDeadline.fromAbsolute(.connect_hello, .fromInjected(
        .{ .context = &clock, .now_ns = @TypeOf(clock).read },
        100,
    ));
    const job = try testing.allocator.create(HostReconnectJob);
    job.* = .{};
    backend_value.host_reconnect_job = job;
    var job_owned = true;
    defer if (job_owned) {
        if (job.client) |*owned| owned.deinit();
        backend_value.host_reconnect_job = null;
        testing.allocator.destroy(job);
    };
    try job.prepareForConnect(&backend_value, 91, phase);
    try testing.expectEqual(HostReconnectStart.connected, job.adoptConnected(
        &backend_value,
        91,
        phase,
        &fresh,
    ));
    const generations_before = [_]u64{
        (try RemoteRuntime.backend_api.reconnectRuntimeSetIdentity(&runtimes[0])).shell_generation,
        (try RemoteRuntime.backend_api.reconnectRuntimeSetIdentity(&runtimes[1])).shell_generation,
        (try RemoteRuntime.backend_api.reconnectRuntimeSetIdentity(&runtimes[2])).shell_generation,
    };

    for (0..runtimes.len) |busy_index| {
        remote_runtime.testing_api.setHostRetirementBusy(&runtimes[busy_index], true);
        try testing.expectError(error.Busy, backend_value.prepareHostReconnectRuntimeRetirements());
        remote_runtime.testing_api.setHostRetirementBusy(&runtimes[busy_index], false);
        try testing.expect(job.valid(&backend_value));
        try testing.expectEqual(@backingInt(HostReconnectJobState.connected), job.state_raw);
        try testing.expectEqual(connection_generation_before, adapter.connectionGeneration());
        for (&runtimes, 0..) |*runtime, index| {
            try testing.expectEqual(
                generations_before[index],
                (try RemoteRuntime.backend_api.reconnectRuntimeSetIdentity(runtime)).shell_generation,
            );
            try testing.expect(!RemoteRuntime.backend_api.hostWideRetirementPreparedExact(
                runtime,
                adapter,
                @intFromPtr(job),
                job.job_generation,
            ));
            try testing.expect(remote_runtime.testing_api.hostRetirementPristine(runtime));
        }
    }

    for (0..runtimes.len) |corrupt_index| {
        const previous = remote_runtime.testing_api.setHostRetirementLifecycleRaw(
            &runtimes[corrupt_index],
            0xff,
        );
        try testing.expectError(
            error.InvalidOwner,
            backend_value.prepareHostReconnectRuntimeRetirements(),
        );
        _ = remote_runtime.testing_api.setHostRetirementLifecycleRaw(
            &runtimes[corrupt_index],
            previous,
        );
        try testing.expect(job.valid(&backend_value));
        try testing.expectEqual(@backingInt(HostReconnectJobState.connected), job.state_raw);
        try testing.expectEqual(connection_generation_before, adapter.connectionGeneration());
        for (&runtimes, 0..) |*runtime, index| {
            try testing.expectEqual(
                generations_before[index],
                (try RemoteRuntime.backend_api.reconnectRuntimeSetIdentity(runtime)).shell_generation,
            );
            try testing.expect(remote_runtime.testing_api.hostRetirementPristine(runtime));
        }
    }

    for (0..runtimes.len) |corrupt_index| {
        const previous = remote_runtime.testing_api.setHostRetirementPayloadReleaseStateRaw(
            &runtimes[corrupt_index],
            0xff,
        );
        try testing.expectError(
            error.InvalidOwner,
            backend_value.prepareHostReconnectRuntimeRetirements(),
        );
        _ = remote_runtime.testing_api.setHostRetirementPayloadReleaseStateRaw(
            &runtimes[corrupt_index],
            previous,
        );
        try testing.expect(job.valid(&backend_value));
        try testing.expectEqual(@backingInt(HostReconnectJobState.connected), job.state_raw);
        try testing.expectEqual(connection_generation_before, adapter.connectionGeneration());
        for (&runtimes) |*runtime| try testing.expect(
            remote_runtime.testing_api.hostRetirementPristine(runtime),
        );
    }

    const drift_entry = backend_value.runtimes.getPtr(20).?;
    drift_entry.runtime_generation += 1;
    try testing.expectError(
        error.InvalidHostReconnectJob,
        backend_value.prepareHostReconnectRuntimeRetirements(),
    );
    drift_entry.runtime_generation -= 1;
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(connection_generation_before, adapter.connectionGeneration());
    for (&runtimes) |*runtime| try testing.expect(
        remote_runtime.testing_api.hostRetirementPristine(runtime),
    );

    try backend_value.prepareHostReconnectRuntimeRetirements();
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(@backingInt(HostReconnectJobState.retirements_prepared), job.state_raw);
    for (&runtimes) |*runtime| try testing.expect(
        RemoteRuntime.backend_api.hostWideRetirementPreparedExact(
            runtime,
            adapter,
            @intFromPtr(job),
            job.job_generation,
        ),
    );
    var copied_job = job.*;
    try testing.expect(!copied_job.valid(&backend_value));
    try testing.expectEqual(connection_generation_before, adapter.connectionGeneration());

    try backend_value.abortHostReconnectConnect();
    job_owned = false;
    try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
    try testing.expectEqual(connection_generation_before, adapter.connectionGeneration());
    for (&runtimes, 0..) |*runtime, index| {
        try testing.expectEqual(
            generations_before[index],
            (try RemoteRuntime.backend_api.reconnectRuntimeSetIdentity(runtime)).shell_generation,
        );
        try testing.expect(remote_runtime.testing_api.hostRetirementPristine(runtime));
    }
}

test "CR5b-2b host job은 three-runtime을 unavailable로 만든 뒤 shared Client를 exact once 교체한다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();

    var current_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &current_fds));
    var current: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = current_fds[0],
        .host_id = 91,
        .parser = framing.FrameParser.init(testing.allocator),
        .attachment_capabilities = .{ .peer_attach_generation = true },
        .metadata_support = .supported,
        .compatibility_profile = @import("compatibility.zig").profileForMajor(protocol.version_major).?,
    };
    var attach_peer = try std.Thread.spawn(
        .{},
        remote_runtime.testing_api.serveSemanticAttachPeers,
        .{ current_fds[1], @as(usize, 3) },
    );
    var attach_peer_joined = false;
    defer if (!attach_peer_joined) attach_peer.join();

    var pool = AdapterPool.init(testing.allocator);
    defer pool.deinit();
    try testing.expectEqual(@as(u128, 91), try addOwnedClient(&pool, testing.allocator, &current));
    const adapter = pool.get(91).?;
    const adapter_generation = pool.adapterGeneration(91).?;
    const connection_generation_before = adapter.connectionGeneration();
    var backend_value = RemoteTermBackend.initAttachOnlyWithPool(
        testing.allocator,
        testing.io,
        &pool,
        @ptrFromInt(@alignOf(SurfaceRuntime)),
    );
    try backend_value.claimProductSingleton();
    defer backend_value.deinit();
    defer while (adapter.slot.retiredClientCount() != 0) {
        var reclaim: client_slot_mod.PreparedRetiredClientReclaim = .{};
        adapter.prepareRetiredClientReclaim(&reclaim) catch
            process_seal.fatalIntegrity(.proof_loss);
        adapter.commitRetiredClientReclaimAtTickEndNoFail(&reclaim);
    };

    var runtimes: [3]RemoteRuntime = undefined;
    var initialized: usize = 0;
    defer {
        var index = initialized;
        while (index > 0) {
            index -= 1;
            remote_runtime.testing_api.deinitSemanticRuntimeOnAdapter(&runtimes[index]);
        }
    }
    const ids = [_][32]u8{
        "000000000000000000000000000000b1".*,
        "000000000000000000000000000000b2".*,
        "000000000000000000000000000000b3".*,
    };
    for (&runtimes, 0..) |*runtime, index| {
        try remote_runtime.testing_api.initSemanticRuntimeOnAdapter(
            runtime,
            adapter,
            testing.allocator,
            ids[index],
            @intCast(index + 1),
        );
        initialized += 1;
        try backend_value.runtimes.put(testing.allocator, @intCast((index + 1) * 10), .{
            .runtime = runtime,
            .host_id = 91,
            .host_adapter_generation = adapter_generation,
            .runtime_generation = @intCast(index + 1),
        });
    }
    attach_peer.join();
    attach_peer_joined = true;
    defer {
        _ = backend_value.runtimes.remove(10);
        _ = backend_value.runtimes.remove(20);
        _ = backend_value.runtimes.remove(30);
    }

    var fresh_fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fresh_fds));
    defer _ = c.close(fresh_fds[1]);
    var fresh: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = fresh_fds[0],
        .host_id = 91,
        .runtime_catchup_barrier_v1 = true,
        .connection_profile = .gui,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    var clock = struct {
        now_ns: i128 = 10,
        fn read(context: *anyopaque) i128 {
            return @as(*@This(), @ptrCast(@alignCast(context))).now_ns;
        }
    }{};
    const phase = attach_phase_deadline.PhaseDeadline.fromAbsolute(.connect_hello, .fromInjected(
        .{ .context = &clock, .now_ns = @TypeOf(clock).read },
        100,
    ));
    const job = try testing.allocator.create(HostReconnectJob);
    job.* = .{};
    backend_value.host_reconnect_job = job;
    defer {
        if (backend_value.host_reconnect_job) |active_job| {
            if (active_job.state_raw == @backingInt(HostReconnectJobState.shared_replacement_published)) {
                active_job.state_raw = @backingInt(HostReconnectJobState.idle);
                active_job.seal = @as([32]u8, @splat(0));
                active_job.* = .{};
                backend_value.host_reconnect_job = null;
                testing.allocator.destroy(active_job);
            } else {
                backend_value.abortHostReconnectConnect() catch
                    process_seal.fatalIntegrity(.proof_loss);
            }
        }
    }
    try job.prepareForConnect(&backend_value, 91, phase);
    try testing.expectEqual(HostReconnectStart.connected, job.adoptConnected(
        &backend_value,
        91,
        phase,
        &fresh,
    ));
    try backend_value.prepareHostReconnectRuntimeRetirements();
    // CR5 advances this prepared state and the shared-replacement state on separate AppKit
    // frames. An ordinary surface read between them must neither block nor invalidate the sealed
    // job; this is the product ordering that exposed the retained stable-screen writer gate.
    for (&runtimes) |*runtime| {
        runtime.surface.lockCore(testing.io);
        _ = runtime.surface.renderSnapshot();
        runtime.surface.unlockCore(testing.io);
    }
    try testing.expect(job.valid(&backend_value));
    try backend_value.prepareHostReconnectSharedReplacement();
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(
        @backingInt(HostReconnectJobState.shared_replacement_reserved),
        job.state_raw,
    );
    try testing.expectEqual(connection_generation_before, adapter.connectionGeneration());
    try testing.expectEqual(@as(usize, 0), adapter.slot.retiredClientCount());
    for (&runtimes) |*runtime| try testing.expect(
        RemoteRuntime.backend_api.hostWideRetirementPreparedExact(
            runtime,
            adapter,
            @intFromPtr(job),
            job.job_generation,
        ),
    );

    var copied_job = job.*;
    try testing.expect(!copied_job.valid(&backend_value));
    backend_value.host_reconnect_job = &copied_job;
    try testing.expectError(
        error.InvalidHostReconnectJob,
        backend_value.commitHostReconnectSharedReplacement(),
    );
    backend_value.host_reconnect_job = job;
    try testing.expect(job.valid(&backend_value));
    job.replacement.slot_incarnation +%= 1;
    try testing.expect(!job.valid(&backend_value));
    try testing.expectError(
        error.InvalidHostReconnectJob,
        backend_value.commitHostReconnectSharedReplacement(),
    );
    job.replacement.slot_incarnation -%= 1;
    try testing.expect(job.valid(&backend_value));
    job.job_generation +%= 1;
    try testing.expect(!job.valid(&backend_value));
    try testing.expectError(
        error.InvalidHostReconnectJob,
        backend_value.commitHostReconnectSharedReplacement(),
    );
    job.job_generation -%= 1;
    try testing.expect(job.valid(&backend_value));
    job.replacement.old_node_incarnation +%= 1;
    try testing.expect(!job.valid(&backend_value));
    try testing.expectError(
        error.InvalidHostReconnectJob,
        backend_value.commitHostReconnectSharedReplacement(),
    );
    job.replacement.old_node_incarnation -%= 1;
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(connection_generation_before, adapter.connectionGeneration());
    for (&runtimes) |*runtime| try testing.expect(
        RemoteRuntime.backend_api.hostWideRetirementPreparedExact(
            runtime,
            adapter,
            @intFromPtr(job),
            job.job_generation,
        ),
    );

    B5TestState.cr5b2b_runtime_commit_count = 0;
    B5TestState.cr5b2b_retired_counts = @splat(0);
    try backend_value.commitHostReconnectSharedReplacement();
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(
        @backingInt(HostReconnectJobState.shared_replacement_published),
        job.state_raw,
    );
    try testing.expectEqual(connection_generation_before + 1, adapter.connectionGeneration());
    try testing.expectEqual(@as(usize, 1), adapter.slot.retiredClientCount());
    try testing.expectEqual(@as(usize, 3), B5TestState.cr5b2b_runtime_commit_count);
    try testing.expectEqual([3]usize{ 0, 0, 0 }, B5TestState.cr5b2b_retired_counts);
    try testing.expectEqual(@as(?client_mod.Client, null), job.client);
    for (&runtimes) |*runtime| try testing.expect(
        RemoteRuntime.backend_api.hostWideRetirementCommittedExact(runtime, adapter),
    );
    try testing.expectError(
        error.InvalidHostReconnectJob,
        backend_value.commitHostReconnectSharedReplacement(),
    );
}

const Cr4aActualIssuerCandidateCase = enum {
    success,
    expired,
    rejected,
    mutation_sealed,
    controller_evidenced,
    controller_promoted,
    controller_published,
    controller_publish_expired,
    controller_publication_proof_loss,
    controller_conflict_ledger,
    controller_unknown_ledger,
    controller_pre_failed_ledger,
    multi_runtime_success,
    multi_runtime_ended_1,
    multi_runtime_ended_2,
    multi_runtime_ended_3,
    multi_runtime_all_ended,
    multi_runtime_ended_then_terminal,
    driver_multi_runtime_success,
    driver_runtime_ended,
    driver_expired,
    coordinator_success,
    multi_runtime_conflict_1,
    multi_runtime_conflict_2,
    multi_runtime_conflict_3,
    multi_runtime_terminal_after_success,
};

fn cr5b2cEndedIndex(selected: Cr4aActualIssuerCandidateCase) ?usize {
    return switch (selected) {
        .multi_runtime_ended_1, .multi_runtime_ended_then_terminal => 0,
        .multi_runtime_ended_2 => 1,
        .multi_runtime_ended_3 => 2,
        else => null,
    };
}

fn cr5b2cFailureIndex(selected: Cr4aActualIssuerCandidateCase) ?usize {
    return switch (selected) {
        .multi_runtime_conflict_1 => 0,
        .multi_runtime_conflict_2 => 1,
        .multi_runtime_conflict_3 => 2,
        .multi_runtime_terminal_after_success => 1,
        else => null,
    };
}

fn runCr4aActualIssuerReplacementStage(selected: Cr4aActualIssuerCandidateCase) !void {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();
    const allocator = testing.allocator;
    const io = testing.io;
    const ClockFixture = struct {
        now_ns: i128 = 0,

        fn now(context: *anyopaque) i128 {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.now_ns;
        }
    };
    var deadline_clock: ClockFixture = .{};
    const deadline_expires_at_ns: i128 = 10 * std.time.ns_per_s;

    var base_buf: [160]u8 = undefined;
    const base = std.fmt.bufPrintSentinel(&base_buf, "/tmp/maru-sh-cr4-job-{d}", .{c.getpid()}, 0) catch
        return error.SkipZigTest;
    _ = c.mkdir(base.ptr, 0o700);
    var dir_buf: [256]u8 = undefined;
    const dir = discovery.sessionHostDirPath(&dir_buf, base) catch return error.SkipZigTest;
    _ = c.mkdir(dir.ptr, 0o700);
    const host_id: u128 = (@as(u128, @intCast(c.getpid())) << 64) | 0x4352344A4F42;
    try short_endpoint.prepareCurrentUserNamespace();
    var socket_buf: [128]u8 = undefined;
    const socket = try short_endpoint.currentSocketPathIn(&socket_buf, host_id);
    // An interrupted fixture can leave the pathname behind after its daemon has gone. Do not let
    // that stale readiness observation send the next run into a blocking hello on the wrong cut.
    _ = c.unlink(socket.ptr);

    const child = c.fork();
    if (child < 0) return error.SkipZigTest;
    if (child == 0) {
        if (selected != .controller_publication_proof_loss) _ = c.setsid();
        _ = unsetenv("MARU_SESSION_HOST_TEST_ONESHOT");
        daemon.runSessionHostWithIdentity(std.heap.page_allocator, io, dir, socket, host_id) catch {};
        c._exit(0);
    }
    defer {
        _ = c.kill(child, posix.SIG.TERM);
        var status: c_int = undefined;
        _ = c.waitpid(child, &status, 0);
        _ = c.unlink(socket.ptr);
        var path_buf: [832]u8 = undefined;
        if (host_manifest.manifestPathIn(&path_buf, dir, host_id)) |path| _ = c.unlink(path.ptr) else |_| {}
        if (host_manifest.ownerLockPathIn(&path_buf, dir, host_id)) |path| _ = c.unlink(path.ptr) else |_| {}
        var host_dir_buf: [768]u8 = undefined;
        if (host_manifest.hostDirPathIn(&host_dir_buf, dir, host_id)) |path| _ = c.rmdir(path.ptr) else |_| {}
        var hosts_buf: [640]u8 = undefined;
        if (host_manifest.hostsRootPathIn(&hosts_buf, dir)) |path| _ = c.rmdir(path.ptr) else |_| {}
        _ = c.rmdir(dir.ptr);
        std.Io.Dir.cwd().deleteTree(io, base) catch {}; // 루트 통째로 — daemon 잔재가 남아 rmdir 은 실패한다
    }

    // SocketServer binds before the daemon finishes manifest/rollback preparation. A plain
    // blocking connect can therefore complete at the kernel backlog and then wait forever for
    // hello_ack while the daemon is still preparing (or has failed). Poll only for endpoint
    // publication, then bound connect readiness + the complete hello exchange with one deadline.
    var attempts: usize = 0;
    while (attempts < 200 and c.access(socket.ptr, c.F_OK) != 0) : (attempts += 1)
        _ = usleep(20 * 1000);
    try testing.expect(c.access(socket.ptr, c.F_OK) == 0);
    const initial_connect_deadline = try client_deadline.AbsoluteDeadline.after(
        io,
        30 * std.time.ns_per_s,
    );
    // **같은 예산 안에서 `EndpointAbsent` 는 다시 시도한다**(2026-10-04). `SocketServer.bind` 는 bind(파일 생성) → chmod →
    // listen 순서라, 그 틈에 들어간 connect 는 ECONNREFUSED(= EndpointAbsent)다 — 16 중 병렬에서 48 번 중 2 번이 그랬다.
    // 제품 클라이언트도 이것을 일시적 실패로 보고 다시 시도한다(`admin_client` 의 `.transient`).
    var initial = while (true) {
        break client_mod.Client.connectUntil(
            allocator,
            socket,
            .gui,
            protocol.version_major,
            initial_connect_deadline,
        ) catch |err| switch (err) {
            error.EndpointAbsent => {
                if (initial_connect_deadline.remainingNs() <= 0) return err;
                _ = usleep(20 * 1000);
                continue;
            },
            else => return err,
        };
    };
    var pool = AdapterPool.init(allocator);
    defer pool.deinit();
    try testing.expectEqual(host_id, if (selected == .coordinator_success)
        try addManagedClient(&pool, allocator, &initial)
    else
        try addOwnedClient(&pool, allocator, &initial));
    try pool.setSpawnHost(host_id);

    var surface_runtime = SurfaceRuntime.init(allocator);
    defer surface_runtime.deinit();
    var backend_value = try RemoteTermBackend.initWithPool(
        allocator,
        io,
        &pool,
        &surface_runtime,
    );
    try backend_value.claimProductSingleton();
    var backend_owned = true;
    defer if (backend_owned) backend_value.deinit();
    const size = maru.terminal.Size{ .cols = 80, .rows = 24 };
    const multi_runtime = selected == .multi_runtime_success or
        selected == .driver_multi_runtime_success or selected == .coordinator_success or
        cr5b2cFailureIndex(selected) != null or cr5b2cEndedIndex(selected) != null or
        selected == .multi_runtime_all_ended;
    const runtime_count: usize = if (multi_runtime) 3 else 1;
    for (0..runtime_count) |index| _ = try backend_value.backend().spawn(.{
        .handle = @intCast(index + 1),
        .request = .{ .command = "/bin/cat", .size = size },
        .size = size,
        .queue_capacity = 16,
    });
    try testing.expectEqual(runtime_count, backend_value.runtimes.count());
    const initial_connection_generation = pool.get(host_id).?.connectionGeneration();
    if (selected == .coordinator_success) {
        const hook = B5TestState.reconnect_coordinator_hook orelse return error.InvalidTestState;
        try hook(&backend_value, .{
            .cache_base = base,
            .host_id = host_id,
            .host_adapter_generation = pool.adapterGeneration(host_id) orelse
                return error.InvalidTestState,
            .connection_generation = initial_connection_generation,
        });
        return;
    }
    var ended_budget: reconnect_resident_budget.ReconnectAdmissionBudget = .{};
    const charge_ended = cr5b2cEndedIndex(selected) != null or selected == .multi_runtime_all_ended;
    const ended_snapshot: reconnect_worker_owner.Snapshot = .{
        .host_id = host_id,
        .pool_membership_generation = pool.adapterGeneration(host_id).?,
        .connection_generation = initial_connection_generation,
        .incident_app_instance_nonce = 123,
        .incident_sequence = 1,
        .absolute_deadline_ns = deadline_expires_at_ns,
    };
    if (charge_ended) {
        const identity = HostAdapter.publicationProcessIdentity() orelse return error.TestUnexpectedResult;
        try ended_budget.initInPlace(identity.process_nonce);
        for (0..runtime_count) |index| {
            const runtime = backend_value.runtimes.get(@intCast(index + 1)).?.runtime;
            const projection: reconnect_admission_owner.Projection = .{
                .slot_index = 0,
                .slot_generation = 1,
                .host_id = host_id,
                .host_adapter_generation = ended_snapshot.pool_membership_generation,
                .connection_generation = initial_connection_generation,
                .incident_id = .{ .app_instance_nonce = 123, .sequence = 1 },
            };
            if (index == 0)
                try RemoteRuntime.backend_api.bindReconnectAdmission(runtime, &ended_budget, projection, reconnect_resident_budget.max_entry_bytes)
            else
                try RemoteRuntime.backend_api.bindReconnectAdmissionIdentity(runtime, &ended_budget, projection);
        }
        try backend_value.validateBoundReconnectSnapshot(ended_snapshot);
    }
    defer if (charge_ended) {
        var runtime_iter = backend_value.runtimes.valueIterator();
        while (runtime_iter.next()) |entry| {
            if (RemoteRuntime.backend_api.hasBoundReconnectAdmission(entry.runtime))
                remote_runtime.testing_api.releaseBoundReconnectAdmission(entry.runtime, &ended_budget) catch unreachable;
        }
        ended_budget.deinit() catch unreachable;
    };
    const phase = attach_phase_deadline.PhaseDeadline.fromAbsolute(
        .connect_hello,
        client_deadline.AbsoluteDeadline.fromInjected(
            .{ .context = &deadline_clock, .now_ns = ClockFixture.now },
            deadline_expires_at_ns,
        ),
    );
    try testing.expectEqual(
        HostReconnectStart.connected,
        backend_value.beginHostReconnectConnect(base, host_id, phase),
    );
    const job = backend_value.host_reconnect_job.?;
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(host_id, job.client.?.host_id);
    try testing.expectEqual(@intFromPtr(pool.get(host_id).?), job.adapter_addr);
    try testing.expectEqual(pool.adapterGeneration(host_id).?, job.adapter_generation);
    try testing.expect(job.client.?.runtime_catchup_barrier_v1);
    try testing.expect(phase.absolute.remainingNs() > 0);
    const connected_seal = job.seal;
    try testing.expectError(error.UnknownSurface, backend_value.publishHostReconnectReplacement(999));
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(connected_seal, job.seal);
    try testing.expectEqual(initial_connection_generation, pool.get(host_id).?.connectionGeneration());
    if (selected == .driver_runtime_ended or selected == .driver_expired) {
        try backend_value.prepareHostReconnectRuntimeRetirements();
        try backend_value.prepareHostReconnectSharedReplacement();
        try backend_value.commitHostReconnectSharedReplacement();
        try testing.expectEqual(@as(RuntimeHandle, 1), try backend_value.beginNextHostReconnectRuntimeTransaction());
    }
    if (selected == .driver_multi_runtime_success) {
        var advanced: usize = 0;
        while (advanced < 64) : (advanced += 1) {
            const before = job.state_raw;
            switch (try backend_value.progressHostReconnectOne()) {
                .advanced => try testing.expect(before != job.state_raw),
                .retry_later => return error.TestUnexpectedResult,
                .retained_terminal_ready => return error.TestUnexpectedResult,
                .completed_ready => {
                    try testing.expectEqual(
                        HostReconnectTerminalKind.completed,
                        try backend_value.preflightHostReconnectTerminal(),
                    );
                    backend_value.finalizeCompletedHostReconnectNoFail();
                    try testing.expect(backend_value.host_reconnect_job == null);
                    try testing.expectEqual(@as(usize, 0), pool.get(host_id).?.slot.retiredClientCount());
                    return;
                },
            }
        }
        return error.TestUnexpectedResult;
    }
    if (multi_runtime) {
        try backend_value.prepareHostReconnectRuntimeRetirements();
        try backend_value.prepareHostReconnectSharedReplacement();
        try backend_value.commitHostReconnectSharedReplacement();
        try testing.expectEqual(
            @backingInt(HostReconnectJobState.shared_replacement_published),
            job.state_raw,
        );
        try testing.expectEqual(
            initial_connection_generation + 1,
            pool.get(host_id).?.connectionGeneration(),
        );
        const failure_index = cr5b2cFailureIndex(selected);
        var published_shell_generations = @as([3]u64, @splat(0));
        var published_input_epochs = @as([3]u64, @splat(0));
        for (0..runtime_count) |index| {
            const handle: RuntimeHandle = @intCast(index + 1);
            try testing.expectEqual(handle, try backend_value.beginNextHostReconnectRuntimeTransaction());
            if (selected == .multi_runtime_all_ended or
                (cr5b2cEndedIndex(selected) != null and cr5b2cEndedIndex(selected).? == index))
            {
                const ended_runtime = backend_value.runtimes.get(handle).?.runtime;
                var params_buf: [96]u8 = undefined;
                const params = try std.fmt.bufPrint(&params_buf, "{{\"runtime_id\":\"{s}\"}}", .{ended_runtime.runtime_id_hex});
                const response = try host_adapter_mod.HostAdapter.testing.rawClient(pool.get(host_id).?).call("runtime.terminate", params);
                defer allocator.free(response);
                try testing.expect(std.mem.indexOf(u8, response, "terminated") != null);
                try testing.expectError(error.ObserverRuntimeNotFound, backend_value.prepareHostReconnectObserverStage(handle));
                const before: [3]host_reconnect_runtime_ledger.RuntimeRow = job.runtime_rows[0..3].*;
                try testing.expectEqual(HostReconnectFrameProgress.advanced, try backend_value.progressHostReconnectOne());
                for (0..runtime_count) |other| if (other != index)
                    try testing.expectEqual(before[other], job.runtime_rows[other]);
                try testing.expect(RemoteRuntime.backend_api.confirmedRuntimeGone(ended_runtime));
                try testing.expect(job.valid(&backend_value));
                continue;
            }
            if (selected == .multi_runtime_ended_then_terminal and index == 1) {
                deadline_clock.now_ns = deadline_expires_at_ns;
                try testing.expectError(error.DeadlineExceeded, backend_value.prepareHostReconnectObserverStage(handle));
                const summary = try backend_value.failHostReconnectRuntimeTransactionsAfterSharedClientTerminal();
                try testing.expectEqual(@as(u32, 1), summary.ended);
                try testing.expectEqual(@as(u32, 2), summary.frozen_unavailable);
                try testing.expect(job.valid(&backend_value));
                try testing.expect(RemoteRuntime.backend_api.confirmedRuntimeGone(backend_value.runtimes.get(1).?.runtime));
                return;
            }
            if (failure_index != null and failure_index.? == index) {
                if (selected == .multi_runtime_terminal_after_success) {
                    deadline_clock.now_ns = deadline_expires_at_ns;
                    try testing.expectError(
                        error.DeadlineExceeded,
                        backend_value.prepareHostReconnectObserverStage(handle),
                    );
                    try testing.expectEqual(
                        @backingInt(HostReconnectJobState.candidate_failed),
                        job.state_raw,
                    );
                    try testing.expect(job.valid(&backend_value));
                    // Remove the second runtime from the backend map after the first publication.
                    // The host-wide preflight must unwind the first row and preserve the job
                    // before restoring the exact row allows a later clean retry to commit.
                    const adapter = pool.get(host_id).?;
                    const first_published = backend_value.runtimes.get(job.runtime_rows[0].identity.runtime_handle).?;
                    const missing_handle = job.runtime_rows[1].identity.runtime_handle;
                    const missing_entry = backend_value.runtimes.get(missing_handle).?;
                    try testing.expect(backend_value.runtimes.remove(missing_handle));
                    const job_before_preflight_reject = job.*;
                    try testing.expectError(
                        error.InvalidHostReconnectJob,
                        backend_value.failHostReconnectRuntimeTransactionsAfterSharedClientTerminal(),
                    );
                    try testing.expectEqualDeep(job_before_preflight_reject, job.*);
                    try testing.expect(!RemoteRuntime.backend_api.hostWideRetirementPreparedExact(
                        first_published.runtime,
                        adapter,
                        @intFromPtr(job),
                        job.job_generation,
                    ));
                    try backend_value.runtimes.put(allocator, missing_handle, missing_entry);
                    const summary = try backend_value
                        .failHostReconnectRuntimeTransactionsAfterSharedClientTerminal();
                    try testing.expect(job.valid(&backend_value));
                    try testing.expectEqual(@as(u32, 0), summary.published_new);
                    try testing.expectEqual(@as(u32, 3), summary.frozen_unavailable);
                    try testing.expectEqual(@as(u32, 3), summary.retry_reserved);
                    try testing.expectEqual(
                        @backingInt(HostReconnectJobState.host_failure_complete),
                        job.state_raw,
                    );
                    try testing.expectEqual(@as(u32, 3), job.runtime_cursor.next_index);
                    try testing.expectEqual(@as(i32, -1), host_adapter_mod.HostAdapter.testing.rawClient(
                        pool.get(host_id).?,
                    ).fd);
                    try testing.expectEqual(@as(usize, 1), pool.get(host_id).?.slot.retiredClientCount());
                    try testing.expectEqual(
                        client_slot_mod.PreparedClientReplacement.Lifecycle.published,
                        job.replacement.lifecycle,
                    );
                    for (job.runtime_rows[0..runtime_count], 0..) |row, row_index| {
                        try testing.expectEqual(
                            @backingInt(host_reconnect_runtime_ledger.LocalState.frozen_unavailable),
                            row.local_raw,
                        );
                        try testing.expectEqual(
                            @backingInt(host_reconnect_runtime_ledger.MutationState.closed),
                            row.mutation_raw,
                        );
                        try testing.expectEqual(
                            @backingInt(if (row_index == 0)
                                host_reconnect_runtime_ledger.RuntimeLedger.new_controller_evidenced
                            else
                                host_reconnect_runtime_ledger.RuntimeLedger.old_valid),
                            row.ledger_raw,
                        );
                    }
                    if (B5TestState.cr5d2_window_hook) |hook| {
                        try hook(&backend_value);
                        return;
                    }
                    try testing.expectError(
                        error.InvalidHostReconnectJob,
                        backend_value.failHostReconnectRuntimeTransactionsAfterSharedClientTerminal(),
                    );
                    return;
                }
                _ = try backend_value.prepareHostReconnectObserverStage(handle);
                try testing.expectEqual(
                    reconnect_mutation_seal.SealResult.sealed_clean,
                    try backend_value.sealHostReconnectMutations(handle),
                );
                backend_value.finishHostReconnectTakeoverOutcome(
                    job,
                    backend_value.runtimes.get(handle).?,
                    pool.get(host_id).?,
                    .authority_conflict,
                );
                try pool.get(host_id).?.preflightAttachmentConnectionUsable();
                const summary = try backend_value.failHostReconnectRuntimeTransactions();
                try testing.expectEqual(@as(u32, @intCast(index)), summary.published_new);
                try testing.expectEqual(@as(u32, @intCast(runtime_count - index)), summary.frozen_unavailable);
                try testing.expectEqual(@as(u32, 0), summary.published_old);
                try testing.expectEqual(
                    @backingInt(HostReconnectJobState.runtime_transactions_complete),
                    job.state_raw,
                );
                try testing.expect(job.valid(&backend_value));
                try testing.expectEqual(@as(usize, 1), pool.get(host_id).?.slot.retiredClientCount());
                try testing.expectEqual(
                    client_slot_mod.PreparedClientReplacement.Lifecycle.published,
                    job.replacement.lifecycle,
                );
                try pool.get(host_id).?.preflightAttachmentConnectionUsable();
                for (job.runtime_rows[0..runtime_count], 0..) |row, row_index| {
                    const expected_ledger: host_reconnect_runtime_ledger.RuntimeLedger =
                        if (row_index < index)
                            .new_controller_evidenced
                        else if (row_index == index)
                            .authority_conflict
                        else
                            .old_valid;
                    try testing.expectEqual(@backingInt(expected_ledger), row.ledger_raw);
                }
                for (0..index) |published_index| {
                    const published_runtime = backend_value.runtimes.get(
                        @intCast(published_index + 1),
                    ).?.runtime;
                    try testing.expectEqual(
                        published_shell_generations[published_index],
                        (try RemoteRuntime.backend_api.reconnectRuntimeSetIdentity(
                            published_runtime,
                        )).shell_generation,
                    );
                    try testing.expectEqual(
                        published_input_epochs[published_index],
                        published_runtime.input_batches.epoch,
                    );
                }
                var copied_terminal = job.*;
                try testing.expect(!copied_terminal.valid(&backend_value));
                const terminal_row = job.runtime_rows[0];
                job.runtime_rows[0].local_raw = @backingInt(
                    host_reconnect_runtime_ledger.LocalState.published_old,
                );
                try testing.expect(!job.valid(&backend_value));
                job.runtime_rows[0] = terminal_row;
                try testing.expect(job.valid(&backend_value));
                const identity_runtime = backend_value.runtimes.get(1).?.runtime;
                const runtime_id_before = identity_runtime.runtime_id_hex;
                identity_runtime.runtime_id_hex[0] = if (runtime_id_before[0] == '0') '1' else '0';
                try testing.expect(!job.valid(&backend_value));
                identity_runtime.runtime_id_hex = runtime_id_before;
                try testing.expect(job.valid(&backend_value));
                try testing.expectError(
                    error.InvalidHostReconnectJob,
                    backend_value.failHostReconnectRuntimeTransactions(),
                );
                // k=1/2/3 must all keep failure obligations, including earlier successful rows.
                try testing.expectEqual(HostReconnectFrameProgress.retained_terminal_ready, try backend_value.progressHostReconnectOne());
                try testing.expectEqual(HostReconnectTerminalKind.retained_terminal, try backend_value.preflightHostReconnectTerminal());
                try testing.expect(job.valid(&backend_value));
                try testing.expectEqual(@as(u32, @intCast(index)), job.terminal_summary.?.published_new);
                try testing.expectEqual(@as(usize, 1), pool.get(host_id).?.slot.retiredClientCount());
                const terminal_adapter = pool.get(host_id).?;
                backend_value.deinit();
                backend_owned = false;
                try testing.expectEqual(@as(usize, 0), terminal_adapter.slot.retiredClientCount());
                return;
            }
            _ = try backend_value.prepareHostReconnectObserverStage(handle);
            try testing.expectEqual(
                reconnect_mutation_seal.SealResult.sealed_clean,
                try backend_value.sealHostReconnectMutations(handle),
            );
            const outcome = try backend_value.executeHostReconnectTakeover(handle);
            switch (outcome) {
                .new_controller_evidenced => {},
                else => return error.TestUnexpectedResult,
            }
            try backend_value.promoteHostReconnectControllerBinding(handle);
            // Reproduce the old transport's latch independently of adoption order.
            // Publication must reopen the shared routing gate for every surviving row.
            const publishing_runtime = backend_value.runtimes.get(handle).?.runtime;
            publishing_runtime.surface.process_state = .exited;
            try backend_value.publishHostReconnectGeneration(handle);
            try testing.expectEqual(maru.session.ProcessState.running, publishing_runtime.surface.process_state);
            published_shell_generations[index] = (try RemoteRuntime.backend_api
                .reconnectRuntimeSetIdentity(backend_value.runtimes.get(handle).?.runtime)).shell_generation;
            published_input_epochs[index] = backend_value.runtimes.get(handle).?.runtime.input_batches.epoch;
            try testing.expectEqual(
                @backingInt(HostReconnectJobState.shared_replacement_published),
                job.state_raw,
            );
            try testing.expect(job.valid(&backend_value));
        }
        const summary = try backend_value.completeHostReconnectRuntimeTransactions();
        const ended_count: u32 = if (selected == .multi_runtime_all_ended) 3 else if (cr5b2cEndedIndex(selected) != null) 1 else 0;
        try testing.expectEqual(@as(u32, 3) - ended_count, summary.published_new);
        try testing.expectEqual(ended_count, summary.ended);
        try testing.expectEqual(@as(u32, 0), summary.published_old);
        try testing.expectEqual(@as(u32, 0), summary.frozen_unavailable);
        try testing.expectEqual(
            @backingInt(HostReconnectJobState.runtime_transactions_complete),
            job.state_raw,
        );
        try testing.expect(job.valid(&backend_value));
        try testing.expectEqual(@as(usize, 0), pool.get(host_id).?.slot.retiredClientCount());
        try testing.expect(std.meta.eql(
            job.replacement,
            client_slot_mod.PreparedClientReplacement{},
        ));
        var copied_terminal = job.*;
        try testing.expect(!copied_terminal.valid(&backend_value));
        const terminal_row = job.runtime_rows[0];
        job.runtime_rows[0].local_raw = @backingInt(
            host_reconnect_runtime_ledger.LocalState.published_old,
        );
        try testing.expect(!job.valid(&backend_value));
        job.runtime_rows[0] = terminal_row;
        try testing.expect(job.valid(&backend_value));
        const identity_runtime = backend_value.runtimes.get(1).?.runtime;
        const runtime_id_before = identity_runtime.runtime_id_hex;
        identity_runtime.runtime_id_hex[0] = if (runtime_id_before[0] == '0') '1' else '0';
        try testing.expect(!job.valid(&backend_value));
        identity_runtime.runtime_id_hex = runtime_id_before;
        try testing.expect(job.valid(&backend_value));
        try testing.expectError(
            error.InvalidHostReconnectJob,
            backend_value.completeHostReconnectRuntimeTransactions(),
        );
        if (ended_count != 0) {
            // Prove a recovered sibling can actually send input and project the PTY's echo.
            for (0..runtime_count) |index| {
                const runtime = backend_value.runtimes.get(@intCast(index + 1)).?.runtime;
                if (RemoteRuntime.backend_api.confirmedRuntimeGone(runtime)) continue;
                const marker = "CR5-SIBLING-CONTINUED";
                try runtime.sendInput(marker ++ "\n");
                var found = false;
                var echo_attempts: usize = 0;
                while (!found and echo_attempts < 200) : (echo_attempts += 1) {
                    _ = try runtime.pumpDelta();
                    runtime.surface.lockCore(io);
                    const snapshot = runtime.surface.renderSnapshot();
                    if (snapshot.cells.len >= marker.len) {
                        for (0..snapshot.cells.len - marker.len + 1) |offset| {
                            var matches = true;
                            for (marker, 0..) |ch, column| if (snapshot.cells[offset + column].codepoint != ch) {
                                matches = false;
                                break;
                            };
                            if (matches) {
                                found = true;
                                break;
                            }
                        }
                    }
                    runtime.surface.unlockCore(io);
                    if (!found) _ = usleep(10 * 1000);
                }
                try testing.expect(found);
            }
            try testing.expectEqual(@as(u8, 1), (try ended_budget.snapshot()).live_entries);
            try backend_value.preflightBoundReconnectSnapshotSettlement(ended_snapshot, &ended_budget);
            try backend_value.settleBoundReconnectSnapshot(ended_snapshot, &ended_budget);
            try testing.expectEqual(@as(u8, 0), (try ended_budget.snapshot()).live_entries);
            backend_value.finalizeCompletedHostReconnectNoFail();
            const next_start = backend_value.beginHostReconnectConnect(base, host_id, phase);
            if (ended_count == 3) {
                try testing.expectEqual(HostReconnectStart.invalid_authority, next_start);
                try testing.expect(backend_value.host_reconnect_job == null);
            } else {
                try testing.expectEqual(HostReconnectStart.connected, next_start);
                try testing.expectEqual(@as(u32, 2), backend_value.host_reconnect_job.?.runtime_row_count);
                var turns: usize = 0;
                while (turns < 64) : (turns += 1) {
                    if (try backend_value.progressHostReconnectOne() == .completed_ready) break;
                }
                try testing.expect(turns < 64);
                try testing.expectEqual(@as(u32, 2), backend_value.host_reconnect_job.?.terminal_summary.?.published_new);
                backend_value.finalizeCompletedHostReconnectNoFail();
            }
        }
        return;
    }
    if (selected == .driver_runtime_ended or selected == .driver_expired) {
        if (selected == .driver_runtime_ended) {
            // End the actual daemon runtime without rewriting the backend's frozen identity.
            const runtime = backend_value.runtimes.get(1).?.runtime;
            var params_buf: [96]u8 = undefined;
            const params = try std.fmt.bufPrint(&params_buf, "{{\"runtime_id\":\"{s}\"}}", .{runtime.runtime_id_hex});
            const response = try host_adapter_mod.HostAdapter.testing.rawClient(
                pool.get(host_id).?,
            ).call("runtime.terminate", params);
            defer allocator.free(response);
            try testing.expect(std.mem.indexOf(u8, response, "terminated") != null);
        } else {
            deadline_clock.now_ns = deadline_expires_at_ns;
        }
        try testing.expectEqual(HostReconnectFrameProgress.advanced, try backend_value.progressHostReconnectOne());
        const expected: HostReconnectJobState = if (selected == .driver_runtime_ended)
            .candidate_ended
        else
            .candidate_failed;
        try testing.expectEqual(@backingInt(expected), job.state_raw);
        try testing.expect(job.valid(&backend_value));
        // A damaged receipt must not be mistaken for a recoverable sealed failure.
        const sealed = job.seal;
        job.seal[0] ^= 1;
        try testing.expectError(error.InvalidHostReconnectJob, backend_value.progressHostReconnectOne());
        job.seal = sealed;
        try testing.expect(job.valid(&backend_value));
        if (selected == .driver_runtime_ended) {
            try testing.expectEqual(HostReconnectFrameProgress.advanced, try backend_value.progressHostReconnectOne());
            try testing.expectEqual(HostReconnectFrameProgress.advanced, try backend_value.progressHostReconnectOne());
            try testing.expectEqual(HostReconnectFrameProgress.completed_ready, try backend_value.progressHostReconnectOne());
            try testing.expectEqual(@as(u32, 1), job.terminal_summary.?.ended);
            try testing.expectEqual(@as(u32, 0), job.terminal_summary.?.retry_reserved);
            try testing.expectEqual(@as(usize, 0), pool.get(host_id).?.slot.retiredClientCount());
            const ended_runtime = backend_value.runtimes.get(1).?.runtime;
            try testing.expect(RemoteRuntime.backend_api.confirmedRuntimeGone(ended_runtime));
            const summary = RemoteRuntime.backend_api.takeFrameSummary(ended_runtime).?;
            try testing.expect(summary.ended != null);
            try testing.expect(RemoteRuntime.backend_api.takeFrameSummary(ended_runtime) == null);
            try testing.expectEqual(HostReconnectTerminalKind.completed, try backend_value.preflightHostReconnectTerminal());
            return;
        }
        try testing.expectEqual(HostReconnectFrameProgress.advanced, try backend_value.progressHostReconnectOne());
        try testing.expectEqual(HostReconnectFrameProgress.retained_terminal_ready, try backend_value.progressHostReconnectOne());
        try testing.expectEqual(HostReconnectTerminalKind.retained_terminal, try backend_value.preflightHostReconnectTerminal());
        try testing.expectEqual(job, backend_value.host_reconnect_job.?);
        const summary = job.terminal_summary.?;
        try testing.expectEqual(@as(u32, 1), summary.frozen_unavailable);
        try testing.expectEqual(@as(u32, 1), summary.retry_reserved);
        try testing.expectEqual(@as(u32, 0), summary.published_new);
        try testing.expectEqual(@as(u32, 0), summary.published_old);
        try testing.expectEqual(@backingInt(host_reconnect_runtime_ledger.MutationState.closed), job.runtime_rows[0].mutation_raw);
        return;
    }
    try backend_value.publishHostReconnectReplacement(1);
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(
        @backingInt(HostReconnectJobState.replacement_published),
        job.state_raw,
    );
    try testing.expect(job.client == null);
    try testing.expectEqual(@as(RuntimeHandle, 1), job.runtime_handle);
    try testing.expectEqual(
        initial_connection_generation + 1,
        pool.get(host_id).?.connectionGeneration(),
    );
    try testing.expectEqual(
        client_slot_mod.PreparedClientReplacement.Lifecycle.published,
        job.replacement.lifecycle,
    );
    try pool.get(host_id).?.preflightPublishedClientReplacement(&job.replacement);
    if (selected == .expired) {
        deadline_clock.now_ns = deadline_expires_at_ns;
        try testing.expectError(
            error.DeadlineExceeded,
            backend_value.prepareHostReconnectObserverStage(1),
        );
        try testing.expect(job.valid(&backend_value));
        try testing.expectEqual(
            @backingInt(HostReconnectJobState.candidate_failed),
            job.state_raw,
        );
        try testing.expectEqual(@as(u128, 0), job.request_nonce);
        try testing.expectEqual(
            @backingInt(@import("client_poison.zig").ConnectionReason.read_timeout) + 1,
            job.candidate_failure_reason_raw,
        );
        try testing.expect(job.stage == null);
        try testing.expect(std.meta.eql(job.reconnect, remote_runtime.PreparedReconnect{}));
        try testing.expectEqual(@as(i32, -1), host_adapter_mod.HostAdapter.testing.rawClient(
            pool.get(host_id).?,
        ).fd);
        const failure_reason_raw = job.candidate_failure_reason_raw;
        const failure_seal = job.seal;
        job.candidate_failure_reason_raw =
            @backingInt(@import("client_poison.zig").ConnectionReason.peer_contract_violation) + 1;
        job.seal = process_seal.hostReconnectJobSeal(
            job.pid,
            job.process_nonce,
            job.sealInput() orelse return error.TestUnexpectedResult,
        ) catch return error.TestUnexpectedResult;
        try testing.expect(!job.valid(&backend_value));
        job.candidate_failure_reason_raw = failure_reason_raw;
        job.seal = failure_seal;
        try testing.expect(job.valid(&backend_value));
        try testing.expectError(
            error.InvalidHostReconnectJob,
            backend_value.prepareHostReconnectObserverStage(1),
        );
        return;
    }
    if (selected == .rejected) {
        const request_nonce: u128 = 0x4352344152454A454354;
        switch (classifyCandidatePrepareFailure(error.ObserverAttachRejected)) {
            .rejected_usable => {},
            .terminal, .confirmed_ended => return error.TestUnexpectedResult,
        }
        backend_value.sealHostReconnectCandidateRejected(job, pool.get(host_id).?, request_nonce);
        try testing.expect(job.valid(&backend_value));
        try testing.expectEqual(
            @backingInt(HostReconnectJobState.candidate_rejected),
            job.state_raw,
        );
        try testing.expectEqual(request_nonce, job.request_nonce);
        try testing.expectEqual(@as(u8, 0), job.candidate_failure_reason_raw);
        try pool.get(host_id).?.preflightAttachmentConnectionUsable();
        try testing.expectError(
            error.InvalidHostReconnectJob,
            backend_value.prepareHostReconnectObserverStage(1),
        );
        return;
    }
    const stage = try backend_value.prepareHostReconnectObserverStage(1);
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(
        @backingInt(HostReconnectJobState.candidate_staged),
        job.state_raw,
    );
    try testing.expectEqual(stage, job.stage.?);
    try testing.expectEqual(job.request_nonce, stage.identity.request_nonce);
    try testing.expectEqual(host_id, stage.identity.host_id);
    try testing.expectEqual(stage.snapshot, stage.target);
    try testing.expectEqual(@as(u64, 0), stage.accounting.batches);
    try testing.expectEqual(phase.absolute.expires_at_ns, stage.deadline_expires_at_ns);
    var copied = job.*;
    try testing.expect(!copied.valid(&backend_value));
    const runtime_generation = job.runtime_generation;
    job.runtime_generation +%= 1;
    try testing.expect(!job.valid(&backend_value));
    job.runtime_generation = runtime_generation;
    const replacement_generation = job.replacement.next_connection_generation;
    job.replacement.next_connection_generation +%= 1;
    try testing.expect(!job.valid(&backend_value));
    job.replacement.next_connection_generation = replacement_generation;
    try testing.expect(job.valid(&backend_value));
    const mutable_stage = @constCast(stage);
    mutable_stage.identity.request_nonce +%= 1;
    try testing.expect(!job.valid(&backend_value));
    mutable_stage.identity.request_nonce -%= 1;
    try testing.expect(job.valid(&backend_value));
    const state_raw = job.state_raw;
    job.state_raw = @backingInt(HostReconnectJobState.mutation_sealed);
    try testing.expect(!job.valid(&backend_value));
    job.state_raw = state_raw;
    for (8..256) |raw| {
        job.state_raw = @intCast(raw);
        try testing.expect(!job.valid(&backend_value));
    }
    job.state_raw = state_raw;
    try testing.expect(job.valid(&backend_value));
    try testing.expectError(error.InvalidHostReconnectJob, backend_value.publishHostReconnectReplacement(1));
    try testing.expectError(error.InvalidHostReconnectJob, backend_value.prepareHostReconnectObserverStage(1));
    try testing.expectError(error.Busy, backend_value.abortHostReconnectConnect());
    try testing.expectEqual(job, backend_value.host_reconnect_job.?);
    if (selected == .mutation_sealed or selected == .controller_evidenced or
        selected == .controller_promoted or selected == .controller_published or
        selected == .controller_publish_expired or selected == .controller_publication_proof_loss or
        selected == .controller_conflict_ledger or selected == .controller_unknown_ledger or
        selected == .controller_pre_failed_ledger)
    {
        try testing.expectEqual(
            reconnect_mutation_seal.SealResult.sealed_clean,
            try backend_value.sealHostReconnectMutations(1),
        );
        try testing.expect(job.valid(&backend_value));
        try testing.expectEqual(
            @backingInt(HostReconnectJobState.mutation_sealed),
            job.state_raw,
        );
        try testing.expect(!std.mem.allEqual(u8, &job.mutation_digest, 0));
        try testing.expectError(
            error.InvalidHostReconnectJob,
            backend_value.sealHostReconnectMutations(1),
        );
        if (selected == .controller_evidenced or selected == .controller_promoted or
            selected == .controller_published or selected == .controller_publish_expired or
            selected == .controller_publication_proof_loss)
        {
            const outcome = try backend_value.executeHostReconnectTakeover(1);
            switch (outcome) {
                .new_controller_evidenced => |generation| {
                    try testing.expect(generation > 0);
                    try testing.expectEqual(generation, job.controller_generation);
                },
                else => return error.TestUnexpectedResult,
            }
            try testing.expect(job.valid(&backend_value));
            try testing.expectEqual(
                @backingInt(HostReconnectJobState.controller_evidenced),
                job.state_raw,
            );
            try testing.expectError(
                error.InvalidHostReconnectJob,
                backend_value.executeHostReconnectTakeover(1),
            );
            if (selected == .controller_promoted or selected == .controller_published or
                selected == .controller_publish_expired or selected == .controller_publication_proof_loss)
            {
                const mutation_before = job.mutation_digest;
                try backend_value.promoteHostReconnectControllerBinding(1);
                try testing.expect(job.valid(&backend_value));
                try testing.expectEqual(
                    @backingInt(HostReconnectJobState.controller_promoted),
                    job.state_raw,
                );
                try testing.expect(std.crypto.timing_safe.eql(
                    process_seal.CleanupSeal,
                    mutation_before,
                    job.mutation_digest,
                ));
                try testing.expect(job.reconnect.candidate.active);
                try testing.expectError(
                    error.Unauthorized,
                    backend_value.runtimes.get(1).?.runtime.sendInput("CR4c C1 must stay sealed"),
                );
                try testing.expectError(
                    error.InvalidHostReconnectJob,
                    backend_value.promoteHostReconnectControllerBinding(1),
                );
                if (selected == .controller_published or selected == .controller_publication_proof_loss) {
                    const runtime = backend_value.runtimes.get(1).?.runtime;
                    const old_generation = runtime.mutation_owner.shell_generation;
                    const old_epoch = runtime.input_batches.epoch;
                    if (selected == .controller_publication_proof_loss)
                        B5TestState.cr4c_publication_drift = true;
                    remote_runtime.testing_api.armOrderedReconnectReclaimTrace();
                    defer remote_runtime.testing_api.disarmOrderedReconnectReclaimTrace();
                    runtime.surface.process_state = .exited;
                    try backend_value.publishHostReconnectGeneration(1);
                    try testing.expectEqual(maru.session.ProcessState.running, runtime.surface.process_state);
                    try testing.expectEqual(
                        [_]u8{ 1, 2 },
                        remote_runtime.testing_api.orderedReconnectReclaimTrace(),
                    );
                    try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
                    try testing.expect(runtime.mutation_owner.shell_generation > old_generation);
                    try testing.expectEqual(old_epoch + 1, runtime.input_batches.epoch);
                    try testing.expectEqual(
                        reconnect_mutation_seal.MutationLifecycle.open,
                        runtime.mutation_owner.lifecycle,
                    );
                    try testing.expectEqual(@as(usize, 0), pool.get(host_id).?.slot.retiredClientCount());
                    try testing.expect(!(try runtime.generation_owner.slot.hasRetiring()));
                    try runtime.sendInput("CR4c C2 input\n");
                    return;
                }
                if (selected == .controller_publish_expired) {
                    const expired_runtime = backend_value.runtimes.get(1).?.runtime;
                    expired_runtime.surface.process_state = .exited;
                    deadline_clock.now_ns = deadline_expires_at_ns;
                    try testing.expectError(
                        error.DeadlineExceeded,
                        backend_value.publishHostReconnectGeneration(1),
                    );
                    try testing.expectEqual(maru.session.ProcessState.exited, expired_runtime.surface.process_state);
                    try testing.expect(job.valid(&backend_value));
                    try testing.expectEqual(
                        @backingInt(HostReconnectJobState.candidate_failed),
                        job.state_raw,
                    );
                    try testing.expect(job.stage == null);
                    try testing.expectEqual(@as(u64, 0), job.controller_generation);
                    try testing.expect(!std.mem.allEqual(u8, &job.mutation_digest, 0));
                    try testing.expectEqual(
                        @backingInt(@import("client_poison.zig").ConnectionReason.read_timeout) + 1,
                        job.candidate_failure_reason_raw,
                    );
                    try testing.expectEqual(@as(i32, -1), host_adapter_mod.HostAdapter.testing.rawClient(
                        pool.get(host_id).?,
                    ).fd);
                    const canonical_digest = job.mutation_digest;
                    const canonical_seal = job.seal;
                    job.mutation_digest[0] ^= 1;
                    job.seal = process_seal.hostReconnectJobSeal(
                        job.pid,
                        job.process_nonce,
                        job.sealInput() orelse return error.TestUnexpectedResult,
                    ) catch return error.TestUnexpectedResult;
                    try testing.expect(!job.valid(&backend_value));
                    job.mutation_digest = canonical_digest;
                    job.seal = canonical_seal;
                    try testing.expect(job.valid(&backend_value));
                    try testing.expectError(
                        error.InvalidHostReconnectJob,
                        backend_value.publishHostReconnectGeneration(1),
                    );
                    return;
                }
            }
        } else if (selected == .controller_conflict_ledger or
            selected == .controller_unknown_ledger or selected == .controller_pre_failed_ledger)
        {
            const injected: generation_attachment_mod.GenerationAttachment.ControllerTransferOutcome =
                if (selected == .controller_conflict_ledger)
                    .authority_conflict
                else if (selected == .controller_unknown_ledger)
                    .takeover_sent_unknown
                else
                    .pre_takeover_failed;
            backend_value.finishHostReconnectTakeoverOutcome(
                job,
                backend_value.runtimes.get(1).?,
                pool.get(host_id).?,
                injected,
            );
            try testing.expect(job.valid(&backend_value));
            try testing.expect(job.stage == null);
            try testing.expect(std.meta.eql(job.reconnect, remote_runtime.PreparedReconnect{}));
            try testing.expect(!std.mem.allEqual(u8, &job.mutation_digest, 0));
            try testing.expectEqual(@as(u64, 0), job.controller_generation);
            if (selected == .controller_conflict_ledger) {
                try testing.expectEqual(
                    @backingInt(HostReconnectJobState.authority_conflict),
                    job.state_raw,
                );
                try testing.expectEqual(@as(u8, 0), job.candidate_failure_reason_raw);
                try pool.get(host_id).?.preflightAttachmentConnectionUsable();
                const canonical_seal = job.seal;
                job.candidate_failure_reason_raw =
                    @backingInt(@import("client_poison.zig").ConnectionReason.peer_contract_violation) + 1;
                job.seal = process_seal.hostReconnectJobSeal(
                    job.pid,
                    job.process_nonce,
                    job.sealInput() orelse return error.TestUnexpectedResult,
                ) catch return error.TestUnexpectedResult;
                try testing.expect(!job.valid(&backend_value));
                job.candidate_failure_reason_raw = 0;
                job.seal = canonical_seal;
            } else {
                const expected_state = if (selected == .controller_unknown_ledger)
                    HostReconnectJobState.takeover_sent_unknown
                else
                    HostReconnectJobState.pre_takeover_failed;
                const expected_reason = if (selected == .controller_unknown_ledger)
                    @import("client_poison.zig").ConnectionReason.response_correlation_lost
                else
                    @import("client_poison.zig").ConnectionReason.local_invariant_violation;
                try testing.expectEqual(@backingInt(expected_state), job.state_raw);
                try testing.expectEqual(
                    @backingInt(expected_reason) + 1,
                    job.candidate_failure_reason_raw,
                );
                try pool.get(host_id).?.preflightAttachmentConnectionFailedClosed(expected_reason);
                const canonical_reason_raw = job.candidate_failure_reason_raw;
                const canonical_seal = job.seal;
                job.candidate_failure_reason_raw =
                    @backingInt(@import("client_poison.zig").ConnectionReason.peer_contract_violation) + 1;
                job.seal = process_seal.hostReconnectJobSeal(
                    job.pid,
                    job.process_nonce,
                    job.sealInput() orelse return error.TestUnexpectedResult,
                ) catch return error.TestUnexpectedResult;
                try testing.expect(!job.valid(&backend_value));
                job.candidate_failure_reason_raw = canonical_reason_raw;
                job.seal = canonical_seal;
            }
            try testing.expect(job.valid(&backend_value));
            try testing.expectError(
                error.InvalidHostReconnectJob,
                backend_value.executeHostReconnectTakeover(1),
            );
        }
        return;
    }
    deadline_clock.now_ns = deadline_expires_at_ns;
    try testing.expect(job.valid(&backend_value));
    try testing.expect(!RemoteRuntime.backend_api.validateReconnectObserverStage(
        backend_value.runtimes.get(1).?.runtime,
        pool.get(host_id).?,
        &job.replacement,
        &job.reconnect,
        job.stage.?,
        phase.absolute,
    ));
}

test "CR4a actual issuer job은 actual manifest socket Client를 same adapter replacement로 게시한다" {
    try runCr4aActualIssuerReplacementStage(.success);
}

test "CR4a actual issuer job은 expired shared deadline을 candidate 전에 fail close한다" {
    try runCr4aActualIssuerReplacementStage(.expired);
}

test "CR4a actual issuer job은 typed reject를 usable terminal state로 봉인한다" {
    try runCr4aActualIssuerReplacementStage(.rejected);
}

test "CR4b actual host job은 staged receipt 뒤 stable mutation을 exact once 봉인한다" {
    try runCr4aActualIssuerReplacementStage(.mutation_sealed);
}

test "CR4b actual host job은 status CAS takeover를 controller evidence로 exact once 봉인한다" {
    try runCr4aActualIssuerReplacementStage(.controller_evidenced);
}

test "CR4c C1 actual host job은 controller evidence binding을 unpublished candidate에서 승격한다" {
    try runCr4aActualIssuerReplacementStage(.controller_promoted);
}

test "CR4c C2 actual host job은 forced resize 뒤 generation을 게시하고 input과 ordered reclaim을 연다" {
    try runCr4aActualIssuerReplacementStage(.controller_published);
}

test "CR4c C2 actual host job은 expired forced resize를 fail close하고 sealed mutation을 보존한다" {
    try runCr4aActualIssuerReplacementStage(.controller_publish_expired);
}

fn cleanupCr4cPublicationProofLossArtifacts(child_pid: c.pid_t) void {
    var base_buf: [160]u8 = undefined;
    const base = std.fmt.bufPrintSentinel(&base_buf, "/tmp/maru-sh-cr4-job-{d}", .{child_pid}, 0) catch return;
    var dir_buf: [256]u8 = undefined;
    const dir = discovery.sessionHostDirPath(&dir_buf, base) catch return;
    const host_id: u128 = (@as(u128, @intCast(child_pid)) << 64) | 0x4352344A4F42;
    var socket_buf: [128]u8 = undefined;
    if (short_endpoint.currentSocketPathIn(&socket_buf, host_id)) |socket| _ = c.unlink(socket.ptr) else |_| {}
    var path_buf: [832]u8 = undefined;
    if (host_manifest.manifestPathIn(&path_buf, dir, host_id)) |path| _ = c.unlink(path.ptr) else |_| {}
    if (host_manifest.ownerLockPathIn(&path_buf, dir, host_id)) |path| _ = c.unlink(path.ptr) else |_| {}
    var host_dir_buf: [768]u8 = undefined;
    if (host_manifest.hostDirPathIn(&host_dir_buf, dir, host_id)) |path| _ = c.rmdir(path.ptr) else |_| {}
    var hosts_buf: [640]u8 = undefined;
    if (host_manifest.hostsRootPathIn(&hosts_buf, dir)) |path| _ = c.rmdir(path.ptr) else |_| {}
    _ = c.rmdir(dir.ptr);
    std.Io.Dir.cwd().deleteTree(testing.io, base) catch {}; // 루트 통째로 — daemon 잔재가 남아 rmdir 은 실패한다
}

test "CR4c C2 publication suffix authority drift는 actual host job에서 proof loss로 종료한다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    if (process_seal.currentReadyIdentity()) |_| return error.SkipZigTest else |err| switch (err) {
        error.NotReady => {},
        else => return err,
    }
    try short_endpoint.prepareCurrentUserNamespace();
    const child = c.fork();
    if (child < 0) return error.SkipZigTest;
    if (child == 0) {
        if (c.setsid() < 0) c._exit(124);
        runCr4aActualIssuerReplacementStage(.controller_publication_proof_loss) catch c._exit(125);
        c._exit(87);
    }
    var status: c_int = 0;
    var reaped = false;
    var attempts: usize = 0;
    while (attempts < 20_000) : (attempts += 1) {
        const waited = c.waitpid(child, &status, posix.W.NOHANG);
        if (waited == child) {
            reaped = true;
            break;
        }
        if (waited < 0 and std.posix.errno(waited) != .INTR) break;
        _ = usleep(1_000);
    }
    _ = c.kill(-child, posix.SIG.TERM);
    _ = usleep(20_000);
    if (!reaped) {
        _ = c.kill(-child, posix.SIG.KILL);
        _ = c.kill(child, posix.SIG.KILL);
        while (true) {
            const waited = c.waitpid(child, &status, 0);
            if (waited >= 0 or std.posix.errno(waited) != .INTR) break;
        }
    }
    cleanupCr4cPublicationProofLossArtifacts(child);
    try testing.expect(reaped);
    try testing.expectEqual(@as(c_int, 0), status & 0x7f);
    try testing.expectEqual(@as(c_int, 86), (status >> 8) & 0xff);
}

test "CR4b actual host job은 conflict unknown pre failure를 frozen ledger로 봉인한다" {
    try runCr4aActualIssuerReplacementStage(.controller_conflict_ledger);
    try runCr4aActualIssuerReplacementStage(.controller_unknown_ledger);
    try runCr4aActualIssuerReplacementStage(.controller_pre_failed_ledger);
}

test "CR5b-2c actual host job은 shared Client 하나로 three-runtime을 순서대로 게시한다" {
    for ([_]Cr4aActualIssuerCandidateCase{ .multi_runtime_success, .multi_runtime_ended_1, .multi_runtime_ended_2, .multi_runtime_ended_3, .multi_runtime_all_ended, .multi_runtime_ended_then_terminal }) |selected| try runCr4aActualIssuerReplacementStage(selected);
}

test "CR6e-c3b2b frame driver는 actual shared Client job을 한 closed state씩 끝낸다" {
    try runCr4aActualIssuerReplacementStage(.driver_multi_runtime_success);
}

test "CR5b-2c actual host job은 kth failure에서 앞선 publication을 보존하고 suffix를 닫는다" {
    try runCr4aActualIssuerReplacementStage(.multi_runtime_conflict_1);
    try runCr4aActualIssuerReplacementStage(.multi_runtime_conflict_2);
    try runCr4aActualIssuerReplacementStage(.multi_runtime_conflict_3);
}

test "CR5c actual host job은 shared Client terminal에서 앞선 publication까지 host-wide unavailable로 닫는다" {
    try runCr4aActualIssuerReplacementStage(.multi_runtime_terminal_after_success);
}

test "CR4a actual issuer job은 replacement OOM을 forward failed로 봉인한다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();
    const allocator = testing.allocator;
    const io = testing.io;

    var base_buf: [160]u8 = undefined;
    const base = std.fmt.bufPrintSentinel(&base_buf, "/tmp/maru-sh-cr4-job-oom-{d}", .{c.getpid()}, 0) catch
        return error.SkipZigTest;
    _ = c.mkdir(base.ptr, 0o700);
    var dir_buf: [256]u8 = undefined;
    const dir = discovery.sessionHostDirPath(&dir_buf, base) catch return error.SkipZigTest;
    _ = c.mkdir(dir.ptr, 0o700);
    const host_id: u128 = (@as(u128, @intCast(c.getpid())) << 64) | 0x4352344F4F4D;
    try short_endpoint.prepareCurrentUserNamespace();
    var socket_buf: [128]u8 = undefined;
    const socket = try short_endpoint.currentSocketPathIn(&socket_buf, host_id);

    const child = c.fork();
    if (child < 0) return error.SkipZigTest;
    if (child == 0) {
        _ = c.setsid();
        _ = unsetenv("MARU_SESSION_HOST_TEST_ONESHOT");
        daemon.runSessionHostWithIdentity(std.heap.page_allocator, io, dir, socket, host_id) catch {};
        c._exit(0);
    }
    defer {
        _ = c.kill(child, posix.SIG.TERM);
        var status: c_int = undefined;
        _ = c.waitpid(child, &status, 0);
        _ = c.unlink(socket.ptr);
        var path_buf: [832]u8 = undefined;
        if (host_manifest.manifestPathIn(&path_buf, dir, host_id)) |path| _ = c.unlink(path.ptr) else |_| {}
        if (host_manifest.ownerLockPathIn(&path_buf, dir, host_id)) |path| _ = c.unlink(path.ptr) else |_| {}
        var host_dir_buf: [768]u8 = undefined;
        if (host_manifest.hostDirPathIn(&host_dir_buf, dir, host_id)) |path| _ = c.rmdir(path.ptr) else |_| {}
        var hosts_buf: [640]u8 = undefined;
        if (host_manifest.hostsRootPathIn(&hosts_buf, dir)) |path| _ = c.rmdir(path.ptr) else |_| {}
        _ = c.rmdir(dir.ptr);
        std.Io.Dir.cwd().deleteTree(io, base) catch {}; // 루트 통째로 — daemon 잔재가 남아 rmdir 은 실패한다
    }

    var initial: client_mod.Client = blk: {
        var attempts: usize = 0;
        while (attempts < 200) : (attempts += 1) {
            if (client_mod.Client.connect(allocator, socket, .gui)) |connected| break :blk connected else |_| _ = usleep(20 * 1000);
        }
        return error.TestUnexpectedResult;
    };
    var pool = AdapterPool.init(allocator);
    defer pool.deinit();
    try testing.expectEqual(host_id, try addOwnedClient(&pool, allocator, &initial));
    try pool.setSpawnHost(host_id);
    var surface_runtime = SurfaceRuntime.init(allocator);
    defer surface_runtime.deinit();
    var backend_value = try RemoteTermBackend.initWithPool(allocator, io, &pool, &surface_runtime);
    try backend_value.claimProductSingleton();
    defer backend_value.deinit();
    const size = maru.terminal.Size{ .cols = 1, .rows = 1 };
    _ = try backend_value.backend().spawn(.{
        .handle = 1,
        .request = .{ .command = "/bin/cat", .size = size },
        .size = size,
        .queue_capacity = 16,
    });
    const adapter = pool.get(host_id).?;
    const initial_connection_generation = adapter.connectionGeneration();
    const phase = try attach_phase_deadline.PhaseDeadline.start(io, .connect_hello);
    try testing.expectEqual(
        HostReconnectStart.connected,
        backend_value.beginHostReconnectConnect(base, host_id, phase),
    );
    const job = backend_value.host_reconnect_job.?;
    const original_node_allocator = adapter.slot.node_allocator;
    var failing = testing.FailingAllocator.init(original_node_allocator, .{ .fail_index = 0 });
    adapter.slot.node_allocator = failing.allocator();
    const result = backend_value.publishHostReconnectReplacement(1);
    adapter.slot.node_allocator = original_node_allocator;
    try testing.expectError(error.OutOfMemory, result);
    try testing.expect(job.valid(&backend_value));
    try testing.expectEqual(
        @backingInt(HostReconnectJobState.replacement_failed),
        job.state_raw,
    );
    try testing.expect(job.client != null);
    try testing.expect(std.meta.eql(job.replacement, client_slot_mod.PreparedClientReplacement{}));
    try testing.expectEqual(initial_connection_generation, adapter.connectionGeneration());
    try RemoteRuntime.backend_api.preflightReconnectClientReplacementFailure(
        backend_value.runtimes.get(1).?.runtime,
        adapter,
        initial_connection_generation,
    );
    const failed_seal = job.seal;
    try testing.expectError(error.InvalidHostReconnectJob, backend_value.publishHostReconnectReplacement(1));
    try testing.expectEqual(failed_seal, job.seal);
    try testing.expectError(error.Busy, backend_value.abortHostReconnectConnect());
}

test "CR4a actual issuer job은 allocator fail-index 단계별 forward 경계와 final ledger zero를 보존한다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try HostAdapter.initializeProcessRuntime();
    const io = testing.io;

    var base_buf: [176]u8 = undefined;
    const base = std.fmt.bufPrintSentinel(&base_buf, "/tmp/maru-sh-cr4-job-fail-{d}", .{c.getpid()}, 0) catch
        return error.SkipZigTest;
    _ = c.mkdir(base.ptr, 0o700);
    var dir_buf: [272]u8 = undefined;
    const dir = discovery.sessionHostDirPath(&dir_buf, base) catch return error.SkipZigTest;
    _ = c.mkdir(dir.ptr, 0o700);
    const host_id: u128 = (@as(u128, @intCast(c.getpid())) << 64) | 0x4352344641494C;
    try short_endpoint.prepareCurrentUserNamespace();
    var socket_buf: [128]u8 = undefined;
    const socket = try short_endpoint.currentSocketPathIn(&socket_buf, host_id);

    const child = c.fork();
    if (child < 0) return error.SkipZigTest;
    if (child == 0) {
        _ = c.setsid();
        _ = unsetenv("MARU_SESSION_HOST_TEST_ONESHOT");
        daemon.runSessionHostWithIdentity(std.heap.page_allocator, io, dir, socket, host_id) catch {};
        c._exit(0);
    }
    defer {
        _ = c.kill(child, posix.SIG.TERM);
        var status: c_int = undefined;
        _ = c.waitpid(child, &status, 0);
        _ = c.unlink(socket.ptr);
        var path_buf: [832]u8 = undefined;
        if (host_manifest.manifestPathIn(&path_buf, dir, host_id)) |path| _ = c.unlink(path.ptr) else |_| {}
        if (host_manifest.ownerLockPathIn(&path_buf, dir, host_id)) |path| _ = c.unlink(path.ptr) else |_| {}
        var host_dir_buf: [768]u8 = undefined;
        if (host_manifest.hostDirPathIn(&host_dir_buf, dir, host_id)) |path| _ = c.rmdir(path.ptr) else |_| {}
        var hosts_buf: [640]u8 = undefined;
        if (host_manifest.hostsRootPathIn(&hosts_buf, dir)) |path| _ = c.rmdir(path.ptr) else |_| {}
        _ = c.rmdir(dir.ptr);
        std.Io.Dir.cwd().deleteTree(io, base) catch {}; // 루트 통째로 — daemon 잔재가 남아 rmdir 은 실패한다
    }

    var saw_connect_oom = false;
    var saw_replacement_preflight_oom = false;
    var saw_replacement_oom = false;
    var saw_candidate_oom = false;
    var first_success: ?usize = null;
    var fail_offset: usize = 0;
    while (fail_offset < 128) : (fail_offset += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        const allocator = failing.allocator();
        {
            var initial: client_mod.Client = blk: {
                var attempts: usize = 0;
                while (attempts < 200) : (attempts += 1) {
                    if (client_mod.Client.connect(allocator, socket, .gui)) |connected| break :blk connected else |_| _ = usleep(20 * 1000);
                }
                return error.TestUnexpectedResult;
            };
            var pool = AdapterPool.init(allocator);
            var pool_live = true;
            defer if (pool_live) pool.deinit();
            try testing.expectEqual(host_id, try addOwnedClient(&pool, allocator, &initial));
            try pool.setSpawnHost(host_id);

            var surface_runtime = SurfaceRuntime.init(allocator);
            var surface_live = true;
            defer if (surface_live) surface_runtime.deinit();
            var backend_value = try RemoteTermBackend.initWithPool(allocator, io, &pool, &surface_runtime);
            var backend_live = true;
            defer if (backend_live) backend_value.deinit();
            try backend_value.claimProductSingleton();
            const size = maru.terminal.Size{ .cols = 1, .rows = 1 };
            _ = try backend_value.backend().spawn(.{
                .handle = 1,
                .request = .{ .command = "/bin/cat", .size = size },
                .size = size,
                .queue_capacity = 16,
            });
            const adapter = pool.get(host_id).?;
            const initial_connection_generation = adapter.connectionGeneration();
            const allocation_baseline = failing.alloc_index;
            failing.fail_index = std.math.add(usize, allocation_baseline, fail_offset) catch
                return error.TestUnexpectedResult;
            defer failing.fail_index = std.math.maxInt(usize);

            var staged = false;
            const phase = try attach_phase_deadline.PhaseDeadline.start(io, .connect_hello);
            switch (backend_value.beginHostReconnectConnect(base, host_id, phase)) {
                .failed => |reason| {
                    try testing.expectEqual(host_connect.FailureReason.out_of_memory, reason);
                    try testing.expect(failing.has_induced_failure);
                    try testing.expectEqual(@as(?*HostReconnectJob, null), backend_value.host_reconnect_job);
                    try testing.expectEqual(initial_connection_generation, adapter.connectionGeneration());
                    try testing.expectEqual(@as(usize, 0), adapter.slot.retiredClientCount());
                    try adapter.preflightAttachmentConnectionUsable();
                    saw_connect_oom = true;
                },
                .connected => {
                    const job = backend_value.host_reconnect_job.?;
                    if (backend_value.publishHostReconnectReplacement(1)) |_| {
                        try testing.expectEqual(
                            @backingInt(HostReconnectJobState.replacement_published),
                            job.state_raw,
                        );
                        if (backend_value.prepareHostReconnectObserverStage(1)) |stage| {
                            try testing.expect(job.valid(&backend_value));
                            try testing.expectEqual(stage, job.stage.?);
                            try testing.expectEqual(
                                @backingInt(HostReconnectJobState.candidate_staged),
                                job.state_raw,
                            );
                            staged = true;
                        } else |err| {
                            try testing.expect(failing.has_induced_failure);
                            try testing.expect(job.valid(&backend_value));
                            try testing.expectEqual(
                                @backingInt(HostReconnectJobState.candidate_failed),
                                job.state_raw,
                            );
                            try testing.expect(job.stage == null);
                            try testing.expect(std.meta.eql(job.reconnect, remote_runtime.PreparedReconnect{}));
                            _ = switch (classifyCandidatePrepareFailure(err)) {
                                .terminal => |reason| reason,
                                .rejected_usable, .confirmed_ended => return error.TestUnexpectedResult,
                            };
                            const expected_reason = host_adapter_mod.HostAdapter.testing.rawClient(adapter)
                                .firstPoisonReason() orelse return error.TestUnexpectedResult;
                            try testing.expectEqual(
                                @backingInt(expected_reason) + 1,
                                job.candidate_failure_reason_raw,
                            );
                            try adapter.preflightAttachmentConnectionFailedClosed(expected_reason);
                            saw_candidate_oom = true;
                        }
                    } else |err| {
                        try testing.expectEqual(error.OutOfMemory, err);
                        try testing.expect(failing.has_induced_failure);
                        try testing.expect(job.valid(&backend_value));
                        switch (job.state_raw) {
                            @backingInt(HostReconnectJobState.connected) => {
                                try testing.expectEqual(initial_connection_generation, adapter.connectionGeneration());
                                try testing.expectEqual(@as(usize, 0), adapter.slot.retiredClientCount());
                                try adapter.preflightAttachmentConnectionUsable();
                                saw_replacement_preflight_oom = true;
                            },
                            @backingInt(HostReconnectJobState.replacement_failed) => {
                                try testing.expectEqual(initial_connection_generation, adapter.connectionGeneration());
                                try RemoteRuntime.backend_api.preflightReconnectClientReplacementFailure(
                                    backend_value.runtimes.get(1).?.runtime,
                                    adapter,
                                    initial_connection_generation,
                                );
                                saw_replacement_oom = true;
                            },
                            else => return error.TestUnexpectedResult,
                        }
                    }
                },
                .busy, .invalid_authority => return error.TestUnexpectedResult,
            }

            if (!failing.has_induced_failure) {
                try testing.expect(staged);
                if (first_success == null) {
                    first_success = fail_offset;
                } else {
                    try testing.expectEqual(first_success.? + 1, fail_offset);
                }
            }

            failing.fail_index = std.math.maxInt(usize);
            backend_value.deinit();
            backend_live = false;
            try testing.expectEqual(@as(usize, 0), adapter.slot.retiredClientCount());
            try testing.expectEqual(@as(usize, 0), adapter.slot.current.pin_owner.cleanup_pin_count);
            try testing.expectEqual(@as(usize, 0), try adapter.slot.current.cleanup_registry.count());
            try testing.expectEqual(@as(usize, 0), try adapter.slot.current.batch_registry.count());
            try testing.expectEqual(@as(usize, 0), adapter.slot.current.client.pending_catchup_barriers.items.len);
            surface_runtime.deinit();
            surface_live = false;
            pool.deinit();
            pool_live = false;
        }
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (first_success != null and fail_offset == first_success.? + 1) break;
    }
    try testing.expect(saw_connect_oom);
    try testing.expect(saw_replacement_preflight_oom);
    try testing.expect(saw_replacement_oom);
    try testing.expect(saw_candidate_oom);
    try testing.expect(first_success != null);
}

test "shared connection terminalize는 backend runtime map을 파괴하지 않는다" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[1]);
    var client: client_mod.Client = .{
        .allocator = testing.allocator,
        .fd = fds[0],
        .host_id = 1,
        .parser = framing.FrameParser.init(testing.allocator),
    };
    defer client.deinit();
    var backend_value = RemoteTermBackend.init(
        testing.allocator,
        testing.io,
        &client,
        @ptrFromInt(@alignOf(SurfaceRuntime)),
    );
    defer backend_value.runtimes.deinit(testing.allocator);
    try testing.expect(backend_value.beginAppQuitShutdown(1));
    try testing.expect(backend_value.tombstoneAllRoutingForAppQuit());
    try testing.expect(backend_value.terminalizeSharedConnectionsNoDestroy());
    try testing.expectEqual(@as(usize, 0), backend_value.runtimes.count());
    try testing.expect(client.unusable);
    try testing.expectEqual(@as(std.c.fd_t, -1), client.fd);
}

fn remoteBackendSingletonSeal(owner: *const RemoteBackendSingletonOwner) process_seal.ReadyError!process_seal.CleanupSeal {
    return process_seal.remoteBackendSingletonSeal(owner.pid, owner.process_nonce, .{
        .self_addr = @intFromPtr(owner),
        .backend_addr = owner.backend_addr,
        .thread_id = owner.thread_id,
        .owner_generation = owner.owner_generation,
        .lifecycle_raw = owner.lifecycle_raw,
    });
}

fn windowCloseTicketReservationSeal(
    reservation: *const WindowCloseTicketReservation,
) process_seal.ReadyError!process_seal.CleanupSeal {
    return process_seal.windowCloseTicketReservationSeal(reservation.pid, reservation.process_nonce, .{
        .self_addr = @intFromPtr(reservation),
        .backend_addr = reservation.backend_addr,
        .thread_id = reservation.thread_id,
        .first_ticket = reservation.first_ticket,
        .last_ticket = reservation.last_ticket,
        .target_count = reservation.target_count,
        .target_digest = reservation.target_digest,
        .state_raw = reservation.state_raw,
    });
}

fn hashWindowCloseInt(hasher: *std.crypto.hash.sha2.Sha256, comptime T: type, value: T) void {
    var encoded: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &encoded, value, .little);
    hasher.update(&encoded);
}

fn validRemoteBackendSingleton(owner: *const RemoteBackendSingletonOwner, backend_addr: u64) bool {
    if (backend_addr == 0 or owner.backend_addr != backend_addr or owner.owner_generation == 0 or
        owner.lifecycle_raw != @backingInt(RemoteBackendSingletonLifecycle.claimed) or
        owner.thread_id != @as(u64, @intCast(std.Thread.getCurrentId()))) return false;
    const ready = process_seal.currentReadyIdentity() catch return false;
    if (owner.pid != ready.pid or owner.process_nonce != ready.process_nonce) return false;
    const expected = remoteBackendSingletonSeal(owner) catch return false;
    return std.crypto.timing_safe.eql(process_seal.CleanupSeal, expected, owner.seal);
}

fn b5FillSyntheticRows(backend_value: *RemoteTermBackend, count_value: usize) !void {
    const runtime_ptr: *RemoteRuntime = @ptrFromInt(@alignOf(RemoteRuntime));
    for (0..count_value) |index| {
        try backend_value.runtimes.put(backend_value.allocator, @intCast(index + 1), .{
            .runtime = runtime_ptr,
            .host_id = if (index % 2 == 0) 11 else 22,
            .runtime_generation = @intCast(index + 1),
        });
    }
}

test "C3-3b5 remote backend는 두 host 합계 runtime 4096개만 허용한다" {
    try HostAdapter.initializeProcessRuntime();
    var first_singleton = b5TestBackend(testing.allocator);
    var second_singleton = b5TestBackend(testing.allocator);
    try first_singleton.claimProductSingleton();
    const first_generation = first_singleton.singleton_owner.owner_generation;
    const copied_owner = first_singleton.singleton_owner;
    try testing.expect(!validRemoteBackendSingleton(&copied_owner, @intFromPtr(&first_singleton)));
    try testing.expectError(error.RemoteBackendAlreadyClaimed, second_singleton.claimProductSingleton());
    first_singleton.releaseProductSingleton();
    try second_singleton.claimProductSingleton();
    try testing.expect(second_singleton.singleton_owner.owner_generation > first_generation);
    second_singleton.releaseProductSingleton();
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    try b5FillSyntheticRows(&backend_value, max_remote_backend_runtimes);
    try testing.expectEqual(@as(usize, max_remote_backend_runtimes), backend_value.runtimes.count());
    var reservation: RuntimeAdmissionReservation = .{};
    try testing.expectError(error.ResourceExhausted, backend_value.reserveRuntimeAdmission(&reservation));
    try testing.expectEqual(RuntimeAdmissionReservation{}, reservation);
}

test "C3-3b5 remote backend는 4097번째를 allocator와 host RPC 전에 거부한다" {
    try HostAdapter.initializeProcessRuntime();
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    try b5FillSyntheticRows(&backend_value, max_remote_backend_runtimes);
    const generation_before = backend_value.next_admission_generation;
    var reservation: RuntimeAdmissionReservation = .{};
    try testing.expectError(error.ResourceExhausted, backend_value.reserveRuntimeAdmission(&reservation));
    try testing.expectEqual(generation_before, backend_value.next_admission_generation);
    try testing.expectEqual(@as(usize, 0), backend_value.reserved_runtime_count);
}

test "C3-3b5 remote backend는 spawn 실패 reservation을 회수해 capacity를 재사용한다" {
    try HostAdapter.initializeProcessRuntime();
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    const size: maru.terminal.Size = .{ .cols = 10, .rows = 4 };
    try testing.expectError(error.HostNotFound, backend_value.backend().spawn(.{
        .handle = 1,
        .request = .{ .command = "/bin/true", .size = size },
        .size = size,
        .queue_capacity = 1,
    }));
    try testing.expectEqual(@as(usize, 0), backend_value.reserved_runtime_count);
    var reservation: RuntimeAdmissionReservation = .{};
    try backend_value.reserveRuntimeAdmission(&reservation);
    backend_value.abortRuntimeAdmission(&reservation);
}

test "C3-3b5 remote backend는 attach와 restore 실패 reservation을 회수해 capacity를 재사용한다" {
    try HostAdapter.initializeProcessRuntime();
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    try testing.expectError(error.HostNotFound, backend_value.attachTermOnHost(9, 1, @as([32]u8, @splat('0')), .{ .cols = 10, .rows = 4 }));
    try testing.expectEqual(@as(usize, 0), backend_value.reserved_runtime_count);
    var reservation: RuntimeAdmissionReservation = .{};
    try backend_value.reserveRuntimeAdmission(&reservation);
    backend_value.abortRuntimeAdmission(&reservation);
}

test "C3-3b5 remote backend scan scratch는 256 KiB 이하이고 callback allocation이 없다" {
    try testing.expect(@sizeOf(close_contract.CloseScanReceipt) * max_remote_backend_runtimes <= 256 * 1024);
    var fixed_storage: [1]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&fixed_storage);
    var backend_value = b5TestBackend(fixed.allocator());
    const before = fixed.end_index;
    const stats = backend_value.maintenanceCloseTick();
    try testing.expectEqual(before, fixed.end_index);
    try testing.expectEqual(CloseMaintenanceStats{}, stats);
}

test "C3-3b5 remote backend는 iterator를 닫은 뒤에만 relookup과 callback을 수행한다" {
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    const Hook = struct {
        fn run(target: *RemoteTermBackend) void {
            b5FillSyntheticRows(target, 1) catch @panic("scan hook insertion failed");
        }
    };
    B5TestState.scan_hook = Hook.run;
    defer B5TestState.scan_hook = null;
    const stats = backend_value.maintenanceCloseTick();
    try testing.expectEqual(@as(usize, 0), stats.visited_count);
    try testing.expectEqual(@as(usize, 1), backend_value.runtimes.count());
}

test "C3-3b5 remote backend는 active pin 제거를 보류하고 다음 tick에 exact once 회수한다" {
    try HostAdapter.initializeProcessRuntime();
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    const runtime_ptr = try testing.allocator.create(RemoteRuntime);
    defer testing.allocator.destroy(runtime_ptr);
    runtime_ptr.close_authority = .{};
    try close_authority.prepareCurrent(&runtime_ptr.close_authority, .{
        .runtime_addr = @intFromPtr(runtime_ptr),
        .handle = 7,
        .runtime_generation = 1,
        .host_id = 9,
        .close_request_generation = 1,
        .close_schedule_ticket = 1,
        .request_kind = .finish_after_termination,
        .disposition = .terminate_host,
    });
    try close_authority.advance(&runtime_ptr.close_authority, .open, .routing_tombstoned);
    try close_authority.advance(&runtime_ptr.close_authority, .routing_tombstoned, .settling);
    try testing.expect(try close_authority.publishReadyRemove(&runtime_ptr.close_authority, true));
    try backend_value.runtimes.put(testing.allocator, 7, .{ .runtime = runtime_ptr, .host_id = 9, .runtime_generation = 1 });
    backend_value.close_operation_owner.active = true;
    try testing.expectEqual(term_backend.CloseProgress.event_pending, backend_value.windowCloseReadiness(7));
    try testing.expectEqual(term_backend.RemoveProgress.event_pending, RemoteTermBackend.remove(&backend_value, 7));
    try testing.expect(backend_value.runtimes.contains(7));
    backend_value.close_operation_owner = .{};
    try testing.expectEqual(term_backend.CloseProgress.complete, backend_value.windowCloseReadiness(7));
    B5TestState.skip_destroy = true;
    defer B5TestState.skip_destroy = false;
    const stats = backend_value.maintenanceCloseTick();
    try testing.expectEqual(@as(usize, 1), stats.removed_count);
    try testing.expect(!backend_value.runtimes.contains(7));
    try testing.expectEqual(@as(usize, 0), backend_value.maintenanceCloseTick().removed_count);
}

/// close 권한만 채운 시험용 runtime — `kind` 로 봉인하고 `ready` 면 ready_remove 까지, 아니면 settling 에 둔다.
fn sealedRuntimeForEndAllTest(handle: RuntimeHandle, kind: close_authority.CloseRequestKind, ready: bool) !*RemoteRuntime {
    const runtime_ptr = try testing.allocator.create(RemoteRuntime);
    errdefer testing.allocator.destroy(runtime_ptr);
    runtime_ptr.close_authority = .{};
    runtime_ptr.shutdown_attempt_authority = .{};
    try close_authority.prepareCurrent(&runtime_ptr.close_authority, .{
        .runtime_addr = @intFromPtr(runtime_ptr),
        .handle = handle,
        .runtime_generation = 1,
        .host_id = 9,
        .close_request_generation = handle,
        .close_schedule_ticket = handle,
        .request_kind = kind,
        .disposition = .terminate_host,
    });
    try close_authority.advance(&runtime_ptr.close_authority, .open, .routing_tombstoned);
    try close_authority.advance(&runtime_ptr.close_authority, .routing_tombstoned, .settling);
    if (ready) try testing.expect(try close_authority.publishReadyRemove(&runtime_ptr.close_authority, true));
    return runtime_ptr;
}

test "셸이 끝나 finish 로 ready_remove 에 이른 runtime 은 「종료 및 세션 끝내기」의 대상이 아니다 — 전에는 거부돼 exit 86" {
    try HostAdapter.initializeProcessRuntime();
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    const runtime_ptr = try sealedRuntimeForEndAllTest(7, .finish_after_termination, true);
    defer testing.allocator.destroy(runtime_ptr);
    try backend_value.runtimes.put(testing.allocator, 7, .{ .runtime = runtime_ptr, .host_id = 9, .runtime_generation = 1 });
    const before = runtime_ptr.close_authority;
    // 끝난 runtime 만 있다 — 끝낼 target 이 없다(빈 ticket 예약을 하지 않는다). 종료 deadline 도 세우지 않는다 — 종료가
    // 취소되면 남은 deadline 이 재접속을 막고 다음 end-all 에 낡은 값으로 쓰인다.
    try testing.expectEqual(@as(u32, 0), try backend_value.prepareAppQuitEndAll(1_000_000));
    try testing.expectEqual(@as(u64, 0), backend_value.app_quit_shutdown_deadline_ns);
    try testing.expectEqual(@as(u64, 0), backend_value.app_quit_first_ticket);
    try testing.expect(std.meta.eql(before, runtime_ptr.close_authority));
    try testing.expect(std.meta.eql(runtime_ptr.shutdown_attempt_authority, shutdown_attempt.ShutdownAttemptAuthority{}));
    // 창 teardown 의 같은 finish 는 complete 로 그치고 remove 가 거둔다.
    try testing.expectEqual(term_backend.CloseProgress.complete, backend_value.backend().finishAfterTermination(7));
    B5TestState.skip_destroy = true;
    defer B5TestState.skip_destroy = false;
    try testing.expectEqual(term_backend.RemoveProgress.removed, RemoteTermBackend.remove(&backend_value, 7));
    try testing.expect(!backend_value.runtimes.contains(7));
}

test "「종료 및 세션 끝내기」는 finish 가 끝나지 않았거나 다른 요청이 봉인한 runtime 은 지금처럼 거부한다" {
    try HostAdapter.initializeProcessRuntime();
    const Case = struct { kind: close_authority.CloseRequestKind, ready: bool };
    for ([_]Case{
        .{ .kind = .finish_after_termination, .ready = false }, // finish 가 아직 settling
        .{ .kind = .close_and_detach, .ready = true }, // 다른 요청이 봉인
    }) |case| {
        var backend_value = b5TestBackend(testing.allocator);
        defer backend_value.runtimes.deinit(testing.allocator);
        const runtime_ptr = try sealedRuntimeForEndAllTest(7, case.kind, case.ready);
        defer testing.allocator.destroy(runtime_ptr);
        try backend_value.runtimes.put(testing.allocator, 7, .{ .runtime = runtime_ptr, .host_id = 9, .runtime_generation = 1 });
        try testing.expectError(error.InvalidAppQuitShutdown, backend_value.prepareAppQuitEndAll(1_000_000));
    }
    // 끝난 runtime 이라도 shutdown 권한이 이미 서 있으면(다른 end-all 이 맡았다) 거부한다.
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    const runtime_ptr = try sealedRuntimeForEndAllTest(7, .finish_after_termination, true);
    defer testing.allocator.destroy(runtime_ptr);
    runtime_ptr.shutdown_attempt_authority.close_request_generation = 1;
    try backend_value.runtimes.put(testing.allocator, 7, .{ .runtime = runtime_ptr, .host_id = 9, .runtime_generation = 1 });
    try testing.expectError(error.InvalidAppQuitShutdown, backend_value.prepareAppQuitEndAll(1_000_000));
}

test "다른 요청이 봉인한 runtime 에는 셸의 끝을 본 tick 이 finish 를 보내지 않는다 — closeSealedByOtherRequest" {
    try HostAdapter.initializeProcessRuntime();
    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    const pristine = try testing.allocator.create(RemoteRuntime);
    defer testing.allocator.destroy(pristine);
    pristine.close_authority = .{};
    const finishing = try sealedRuntimeForEndAllTest(8, .finish_after_termination, false);
    defer testing.allocator.destroy(finishing);
    const ending_all = try sealedRuntimeForEndAllTest(9, .close_and_detach, false);
    defer testing.allocator.destroy(ending_all);
    try backend_value.runtimes.put(testing.allocator, 7, .{ .runtime = pristine, .host_id = 9, .runtime_generation = 1 });
    try backend_value.runtimes.put(testing.allocator, 8, .{ .runtime = finishing, .host_id = 9, .runtime_generation = 1 });
    try backend_value.runtimes.put(testing.allocator, 9, .{ .runtime = ending_all, .host_id = 9, .runtime_generation = 1 });
    try testing.expect(!backend_value.closeSealedByOtherRequest(7)); // 아직 아무 요청도 없다 — finish 를 보낸다
    try testing.expect(!backend_value.closeSealedByOtherRequest(8)); // finish 가 진행 중 — 같은 finish 를 이어 보낸다
    try testing.expect(backend_value.closeSealedByOtherRequest(9)); // end-all·닫기가 봉인 — 그 요청이 거둔다
    try testing.expect(!backend_value.closeSealedByOtherRequest(10)); // 없음 — finish 가 판정한다
}

test "C3-3b4 async close parity는 prepared event를 다음 tick settlement 뒤 제거한다" {
    var fixture: remote_runtime.testing_api.SemanticFixture = undefined;
    try fixture.initInPlace();
    defer fixture.deinit();
    try fixture.prepareForClose(
        "{\"event\":\"runtime.metadata\",\"metadata_revision\":4,\"metadata\":{" ++
            "\"cwd\":\"/close\",\"window_title\":\"close\",\"ssh_remote_dest\":null," ++
            "\"semantic_state\":0,\"alt_active\":false,\"app_cursor_keys\":false," ++
            "\"alternate_scroll\":true,\"observer_generation\":1,\"title_generation\":1," ++
            "\"cols\":80,\"rows\":24,\"foreground_available\":false," ++
            "\"foreground_pgid\":null,\"processes\":[]}}",
    );

    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    try backend_value.runtimes.put(testing.allocator, 41, .{
        .runtime = &fixture.runtime,
        .host_id = 1,
        .runtime_generation = 1,
    });
    B5TestState.skip_destroy = true;
    defer B5TestState.skip_destroy = false;
    remote_runtime.testing_api.armSettlementContention(1);

    try testing.expectEqual(term_backend.CloseProgress.event_pending, backend_value.backend().finishAfterTermination(41));
    try testing.expectEqual(
        @backingInt(pending_event_owner.PendingLifecycle.prepared),
        fixture.runtime.pending_event_owner.lifecycle_raw,
    );
    try testing.expectEqual(term_backend.CloseProgress.complete, backend_value.backend().finishAfterTermination(41));
    try testing.expectEqual(
        @backingInt(pending_event_owner.PendingLifecycle.idle),
        fixture.runtime.pending_event_owner.lifecycle_raw,
    );
    try testing.expectEqual(term_backend.RemoveProgress.removed, RemoteTermBackend.remove(&backend_value, 41));
    try testing.expect(!backend_value.runtimes.contains(41));
}

const B4SemanticCleanupProbe = struct {
    parent: std.mem.Allocator,
    backend: ?*RemoteTermBackend = null,
    runtime: ?*RemoteRuntime = null,
    handle: RuntimeHandle = 0,
    target_addr: usize = 0,
    target_len: usize = 0,
    armed: bool = false,
    callback_count: usize = 0,
    saw_committed_cleanup: bool = false,
    reentrant_remove: ?term_backend.RemoveProgress = null,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.parent.rawAlloc(len, alignment, ra);
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.parent.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.parent.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.armed and @intFromPtr(memory.ptr) == self.target_addr and memory.len == self.target_len) {
            self.armed = false;
            self.callback_count += 1;
            const runtime = self.runtime orelse @panic("b4 semantic cleanup runtime가 없다");
            self.saw_committed_cleanup = runtime.pending_event_owner.lifecycle_raw ==
                @backingInt(pending_event_owner.PendingLifecycle.committed_cleanup);
            self.reentrant_remove = RemoteTermBackend.remove(
                self.backend orelse @panic("b4 semantic cleanup backend가 없다"),
                self.handle,
            );
        }
        self.parent.rawFree(memory, alignment, ra);
    }
};

test "C3-3b4 async close parity는 committed cleanup callback 뒤에만 제거한다" {
    var probe = B4SemanticCleanupProbe{ .parent = testing.allocator };
    var fixture: remote_runtime.testing_api.SemanticFixture = undefined;
    try fixture.initInPlaceWithAllocator(probe.allocator());
    defer fixture.deinit();
    _ = try fixture.publish(
        "{\"event\":\"runtime.metadata\",\"metadata_revision\":4,\"metadata\":{" ++
            "\"cwd\":\"/old-close-owner\",\"window_title\":\"old\",\"ssh_remote_dest\":null," ++
            "\"semantic_state\":0,\"alt_active\":false,\"app_cursor_keys\":false," ++
            "\"alternate_scroll\":true,\"observer_generation\":1,\"title_generation\":1," ++
            "\"cols\":80,\"rows\":24,\"foreground_available\":false," ++
            "\"foreground_pgid\":null,\"processes\":[]}}",
    );
    try fixture.prepareForClose(
        "{\"event\":\"runtime.metadata\",\"metadata_revision\":5,\"metadata\":{" ++
            "\"cwd\":\"/new-close-owner\",\"window_title\":\"new\",\"ssh_remote_dest\":null," ++
            "\"semantic_state\":0,\"alt_active\":false,\"app_cursor_keys\":false," ++
            "\"alternate_scroll\":true,\"observer_generation\":2,\"title_generation\":2," ++
            "\"cols\":80,\"rows\":24,\"foreground_available\":false," ++
            "\"foreground_pgid\":null,\"processes\":[]}}",
    );

    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    try backend_value.runtimes.put(testing.allocator, 42, .{
        .runtime = &fixture.runtime,
        .host_id = 1,
        .runtime_generation = 1,
    });
    B5TestState.skip_destroy = true;
    defer B5TestState.skip_destroy = false;
    probe.backend = &backend_value;
    probe.runtime = &fixture.runtime;
    probe.handle = 42;
    probe.target_addr = @intFromPtr(remote_runtime.testing_api.generation(&fixture.runtime).observation.cwd.items.ptr);
    probe.target_len = remote_runtime.testing_api.generation(&fixture.runtime).observation.cwd.items.len;
    probe.armed = true;

    const finish = backend_value.backend().finishAfterTermination(42);
    try testing.expectEqual(term_backend.CloseProgress.complete, finish);
    try testing.expectEqual(@as(usize, 1), probe.callback_count);
    try testing.expect(probe.saw_committed_cleanup);
    try testing.expectEqual(term_backend.RemoveProgress.event_pending, probe.reentrant_remove.?);
    try testing.expect(backend_value.runtimes.contains(42));
    try testing.expectEqual(term_backend.RemoveProgress.removed, RemoteTermBackend.remove(&backend_value, 42));
    try testing.expect(!backend_value.runtimes.contains(42));
}

test "P4 N2b1 remote backend binding은 실제 host runtime의 stable notification label을 갱신한다 (C3-3b4)" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    if (std.c.getenv("MARU_SESSION_HOST_REMOTE_BACKEND_REAL_HOST")) |raw| {
        if (std.mem.eql(u8, std.mem.span(raw), "skip-in-aggregate-v1")) return error.SkipZigTest;
    }
    try HostAdapter.initializeProcessRuntime();
    const allocator = testing.allocator;
    const io = testing.io;

    // Debug·ReleaseFast focused artifacts both launch a real daemon. Keep the same cross-process
    // fixture lock as the other actual-host backend tests: HostAdapter's process-global execution
    // runtime and forked socket fixture are deliberately exercised one artifact at a time.
    const fixture_lock_fd = c.open(
        "/tmp/maru-session-host-actual-fixture.lock",
        .{ .ACCMODE = .RDWR, .CREAT = true },
        @as(c.mode_t, 0o600),
    );
    if (fixture_lock_fd < 0) return error.TestUnexpectedResult;
    defer _ = c.close(fixture_lock_fd);
    if (c.flock(fixture_lock_fd, posix.LOCK.EX) != 0) return error.TestUnexpectedResult;

    var dir_buf: [256]u8 = undefined;
    const dir_path = std.fmt.bufPrintSentinel(&dir_buf, "/tmp/maru-sh-rtb-{d}", .{c.getpid()}, 0) catch return error.SkipZigTest;
    var sp_buf: [320]u8 = undefined;
    const socket_path = std.fmt.bufPrintSentinel(&sp_buf, "{s}/control.sock", .{dir_path}, 0) catch return error.SkipZigTest;

    const child = c.fork();
    if (child < 0) return error.SkipZigTest;
    if (child == 0) {
        _ = c.close(fixture_lock_fd);
        _ = c.setsid();
        // The test runner control pipe must not survive an unexpected parent abort, otherwise the
        // build waits forever on an orphaned daemon instead of reporting the failing assertion.
        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR });
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
            _ = c.dup2(devnull, 2);
            if (devnull > 2) _ = c.close(devnull);
        }
        var inherited_fd: c_int = 3;
        while (inherited_fd < 4096) : (inherited_fd += 1) _ = c.close(inherited_fd);
        daemon.runSessionHost(std.heap.page_allocator, io, dir_path, socket_path) catch {};
        std.c._exit(0);
    }
    defer {
        _ = c.kill(child, posix.SIG.TERM);
        var status: c_int = undefined;
        _ = c.waitpid(child, &status, 0);
        _ = c.unlink(socket_path.ptr);
        std.Io.Dir.cwd().deleteTree(io, dir_path) catch {}; // 루트 통째로 — daemon 잔재가 남아 rmdir 은 실패한다
    }

    var client_value: client_mod.Client = blk: {
        var attempts: usize = 0;
        while (attempts < 150) : (attempts += 1) {
            if (client_mod.Client.connect(allocator, socket_path, .gui)) |cl| break :blk cl else |_| _ = usleep(20 * 1000);
        }
        try testing.expect(false);
        return;
    };
    var pool = AdapterPool.init(allocator);
    defer pool.deinit();
    const host_id = try addOwnedClient(&pool, allocator, &client_value);
    try pool.setSpawnHost(host_id);

    // 앱 라우팅 표(GUI 입력 hot path가 쓰는 그 표). backend가 원격 Term을 여기 등록한다.
    var surface_runtime = maru.app.SurfaceRuntime.init(allocator);
    defer surface_runtime.deinit();

    var be_impl = try RemoteTermBackend.initWithPool(allocator, io, &pool, &surface_runtime);
    defer be_impl.deinit();
    const be = be_impl.backend();

    // 계약으로 원격 runtime을 띄운다: /bin/cat, 40x10. 반환 Surface는 원격-backed(surface.remote 세팅).
    const size = maru.terminal.Size{ .cols = 40, .rows = 10 };
    const surface = try be.spawn(.{
        .handle = 1,
        .request = .{ .command = "/bin/cat", .size = size },
        .size = size,
        .queue_capacity = 16,
    });
    try testing.expectError(error.RuntimeAlreadyRegistered, be.spawn(.{
        .handle = 1,
        .request = .{ .command = "/bin/cat", .size = size },
        .size = size,
        .queue_capacity = 16,
    }));
    const existing_runtime_id = be_impl.runtimeIdFor(1).?;
    const spawned_entry = be_impl.runtimes.get(1).?;
    try testing.expectEqual(
        be_impl.notification_config_generation,
        spawned_entry.notification_config_applied_generation,
    );
    try testing.expectEqual(
        be_impl.notification_config_generation,
        spawned_entry.notification_osc_applied_generation,
    );
    try testing.expect(be_impl.runtimes.get(1).?.runtime.usesGenerationAttachment());
    try testing.expectError(
        error.RuntimeAlreadyRegistered,
        be_impl.attachTermOnHost(host_id, 1, existing_runtime_id, size),
    );
    try testing.expectEqual(@as(usize, 1), be_impl.runtimes.count());
    try testing.expectError(error.HostInUse, pool.remove(host_id));

    // Surface가 원격 화면을 렌더한다(초기 cat 화면 = 빈 40x10).
    surface.lockCore(io);
    const cols0 = surface.renderSnapshot().size.cols;
    surface.unlockCore(io);
    try testing.expectEqual(@as(u16, 40), cols0);

    const link = try be.attach(1, true); // 원격 Term을 SurfaceRuntime에 원격 PtyIo로 등록한다(RuntimeLink 반환).
    try testing.expectEqual(@as(u64, 1), link.surface_id);

    // AppSession tick이 쓰는 backend API 그대로 현재 workspace/Term binding을 완전 snapshot으로 갱신한다. 이후 OSC가
    // 발화 시점의 owned label을 stable event에 싣는지 실제 PTY→host core→journal→GUI pull 왕복으로 증명한다.
    try be_impl.configureNotifications(true);
    const toggle_generation = be_impl.notification_config_generation;
    const after_toggle = be_impl.runtimes.get(1).?;
    try testing.expectEqual(toggle_generation, after_toggle.notification_config_applied_generation);
    try testing.expectEqual(toggle_generation, after_toggle.notification_osc_applied_generation);
    const stale_after_toggle = be_impl.notificationRpcCounters().generation_stale;
    try be_impl.configureNotificationBinding(1, "workspace › cat");
    const after_label = be_impl.runtimes.get(1).?;
    try testing.expectEqual(toggle_generation, be_impl.notification_config_generation);
    try testing.expectEqual(toggle_generation + 1, after_label.notification_config_applied_generation);
    try testing.expectEqual(toggle_generation, after_label.notification_osc_applied_generation);
    try be_impl.configureNotifications(true);
    try testing.expectEqual(stale_after_toggle, be_impl.notificationRpcCounters().generation_stale);
    try surface_runtime.writeInput(1, .{ .bytes = "\x1b]777;notify;Build;done\x1b\\\n" });
    var notification: ?remote_runtime.Notification = null;
    var attempts: usize = 0;
    while (attempts < 150 and notification == null) : (attempts += 1) {
        notification = be_impl.takeNotificationFor(1);
        if (notification == null) _ = usleep(20 * 1000);
    }
    var delivered = notification orelse {
        try testing.expect(false);
        return;
    };
    defer delivered.deinit(allocator);
    try testing.expectEqualStrings("workspace › cat", delivered.display_label.?);

    var frame_pump = try be.pump(1); // 원격 모드 RuntimeEventPump.

    // **핵심**: GUI 키 입력 hot path와 **똑같이** self.runtime.writeInput(surface.id, ...)로 보낸다 — 계약 vtable을 우회해도
    // 원격 PtyIo→client.sendInput→host로 라우팅된다(app_session 무변경으로 원격 입력이 도달함을 증명). host가 echo → delta →
    // pump.drainAvailable()(원격 drain)로 소비해 Surface에 "h"가 반영되는지 폴링(host delta tick ~20ms).
    try surface_runtime.writeInput(1, .{ .bytes = "hello\n" });
    var found = false;
    attempts = 0;
    while (attempts < 100 and !found) : (attempts += 1) {
        const ds = try frame_pump.drainAvailable();
        surface.lockCore(io);
        const snapshot = surface.renderSnapshot();
        var contains_h = false;
        for (snapshot.cells) |cell| {
            if (cell.codepoint == 'h') {
                contains_h = true;
                break;
            }
        }
        surface.unlockCore(io);
        if (contains_h) {
            found = true;
            try testing.expect(ds.output_events > 0); // 배치가 적용된 tick은 렌더 트리거를 낸다.
        } else _ = usleep(20 * 1000);
    }
    try testing.expect(found); // hot path(SurfaceRuntime)를 통한 원격 입력이 host를 거쳐 Surface에 반영됐다.

    // resize도 hot path(self.runtime.resize)로 원격 PtyIo→resize RPC에 도달한다(에러 없이 위임).
    try surface_runtime.resize(1, .{ .cols = 80, .rows = 24 }, io);

    // 두 runtime이 같은 backend의 전역 OSC 토글 축을 공유해도 라벨 세대는 서로 독립이다. sibling을 실제
    // daemon에 띄운 뒤 handle 1의 라벨만 바꾸고, handle 3의 두 세대와 다음 tick RPC 수가 그대로인지 잰다.
    _ = try be.spawn(.{
        .handle = 3,
        .request = .{ .command = "/bin/cat", .size = size },
        .size = size,
        .queue_capacity = 16,
    });
    _ = try be.attach(3, true);
    const sibling_before = be_impl.runtimes.get(3).?;
    const global_before_label = be_impl.notification_config_generation;
    const stale_before_label = be_impl.notificationRpcCounters().generation_stale;
    try be_impl.configureNotificationBinding(1, "workspace › renamed");
    const sibling_after = be_impl.runtimes.get(3).?;
    try testing.expectEqual(global_before_label, be_impl.notification_config_generation);
    try testing.expectEqual(
        sibling_before.notification_config_applied_generation,
        sibling_after.notification_config_applied_generation,
    );
    try testing.expectEqual(
        sibling_before.notification_osc_applied_generation,
        sibling_after.notification_osc_applied_generation,
    );
    try be_impl.configureNotifications(true);
    try testing.expectEqual(stale_before_label, be_impl.notificationRpcCounters().generation_stale);

    // 이 fixture의 다음 절은 handle 1을 끊었다 같은 host/runtime에 재attach하는 시나리오다. sibling을
    // runtime 종료하면 shared connection terminalization이라는 별도 수명 축을 섞으므로 GUI 쪽만 detach한다.
    // host-owned PTY는 fixture daemon을 내릴 때 회수된다.
    surface_runtime.detachSurface(3);
    const detached_sibling = be_impl.runtimes.fetchRemove(3).?;
    detached_sibling.value.runtime.detachClientSide();
    allocator.destroy(detached_sibling.value.runtime);
    pool.release(host_id);

    // 앱 quit의 client-side detach를 축약해 같은 host runtime을 살려 둔 뒤 재attach한다. 새 backend entry publication 전에
    // 현재 `notifications_osc=true` 완전 snapshot이 적용돼, 실제 binding label sync 전에도 발화가 켜지고 runtime-ID
    // fallback label을 쓰는지 검증한다.
    surface_runtime.detachSurface(1);
    const detached = be_impl.runtimes.fetchRemove(1).?;
    detached.value.runtime.detachClientSide();
    allocator.destroy(detached.value.runtime);
    pool.release(host_id);
    // 새 GUI process가 만든 backend처럼 local config 축을 초기값으로 되돌린 뒤, AppSession backend 설치 경로가
    // loaded config=true를 runtime attach 전에 주입하는 순서를 재현한다. daemon에는 더 높은 옛 generation이 남아 있지만
    // 새 controller generation이므로 새 축의 nonzero generation 2가 정당하게 교체돼야 한다.
    be_impl.notifications_osc = false;
    be_impl.notification_config_generation = 1;
    try be_impl.configureNotifications(true);
    const restored_surface = try be_impl.attachTermOnHost(host_id, 2, existing_runtime_id, size);
    _ = restored_surface;
    _ = try be.attach(2, true);
    try surface_runtime.writeInput(2, .{ .bytes = "\x1b]777;notify;Restored;alive\x1b\\\n" });
    notification = null;
    attempts = 0;
    while (attempts < 150 and notification == null) : (attempts += 1) {
        notification = be_impl.takeNotificationFor(2);
        if (notification == null) _ = usleep(20 * 1000);
    }
    var restored_delivery = notification orelse {
        try testing.expect(false);
        return;
    };
    defer restored_delivery.deinit(allocator);
    try testing.expectEqualStrings(existing_runtime_id[0..], restored_delivery.display_label.?);

    var restored_pump = try be.pump(2);
    try testing.expectEqual(term_backend.CloseProgress.complete, be.closeAndDetach(2));
    var saw_close_ended = false;
    attempts = 0;
    while (attempts < 100 and !saw_close_ended) : (attempts += 1) {
        const summary = try restored_pump.drainAvailable();
        saw_close_ended = summary.ended != null;
        if (!saw_close_ended) _ = usleep(20 * 1000);
    }
    try testing.expect(saw_close_ended);
    try testing.expectEqual(term_backend.RemoveProgress.removed, be.remove(2)); // client-side 회수(map 제거 + SurfaceRuntime detach + host terminate 멱등).
    try testing.expectEqual(@as(usize, 0), be_impl.runtimes.count());
    try testing.expect(try pool.remove(host_id));
    try testing.expectError(error.SpawnHostUnavailable, be.spawn(.{
        .handle = 2,
        .request = .{ .command = "/bin/cat", .size = size },
        .size = size,
        .queue_capacity = 16,
    }));
    // remove가 라우팅 표에서도 뗐다 — 이제 hot path 입력은 UnknownSurface(dangling link 없음).
    try testing.expectError(error.UnknownSurface, surface_runtime.writeInput(1, .{ .bytes = "x" }));
}

test "C3-3b5 remote backend는 두 host 창 ticket을 예약하고 pending target까지 routing을 일괄 게시한다" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    if (std.c.getenv("MARU_SESSION_HOST_WINDOW_CLOSE_MULTIHOST")) |raw| {
        if (std.mem.eql(u8, std.mem.span(raw), "skip-in-aggregate-v1")) return error.SkipZigTest;
    }
    const allocator = testing.allocator;
    const io = testing.io;
    // 이 행은 daemon 두 개를 띄우므로 다른 actual-host artifact와 동시에 실행하지 않는다. lock은
    // 부모 fixture만 소유해야 fail-stop한 부모가 남긴 daemon child가 다음 실행을 영구 차단하지 않는다.
    const fixture_lock_path = "/tmp/maru-session-host-actual-fixture.lock";
    const fixture_lock_fd = c.open(
        fixture_lock_path,
        .{ .ACCMODE = .RDWR, .CREAT = true },
        @as(c.mode_t, 0o600),
    );
    if (fixture_lock_fd < 0) return error.TestUnexpectedResult;
    defer _ = c.close(fixture_lock_fd);
    if (c.flock(fixture_lock_fd, posix.LOCK.EX) != 0) return error.TestUnexpectedResult;
    // Debug·ReleaseFast actual-host artifact가 병렬 실행될 때 daemon 두 개의 첫 frame이 2초를 넘길 수 있다.
    // 제품 deadline을 바꾸지 않고 이 외부 프로세스 fixture의 관측 상한만 6초로 둔다.
    const frame_attempt_limit = 300;

    var dir_a_buf: [256]u8 = undefined;
    const dir_a = std.fmt.bufPrintSentinel(&dir_a_buf, "/tmp/maru-sh-pool-a-{d}", .{c.getpid()}, 0) catch return error.SkipZigTest;
    var socket_a_buf: [320]u8 = undefined;
    const socket_a = std.fmt.bufPrintSentinel(&socket_a_buf, "{s}/control.sock", .{dir_a}, 0) catch return error.SkipZigTest;
    var dir_b_buf: [256]u8 = undefined;
    const dir_b = std.fmt.bufPrintSentinel(&dir_b_buf, "/tmp/maru-sh-pool-b-{d}", .{c.getpid()}, 0) catch return error.SkipZigTest;
    var socket_b_buf: [320]u8 = undefined;
    const socket_b = std.fmt.bufPrintSentinel(&socket_b_buf, "{s}/control.sock", .{dir_b}, 0) catch return error.SkipZigTest;

    const child_a = c.fork();
    if (child_a < 0) return error.SkipZigTest;
    if (child_a == 0) {
        _ = c.close(fixture_lock_fd);
        _ = c.setsid();
        daemon.runSessionHost(std.heap.page_allocator, io, dir_a, socket_a) catch {};
        c._exit(0);
    }
    const child_b = c.fork();
    if (child_b < 0) {
        _ = c.kill(child_a, posix.SIG.TERM);
        var status: c_int = undefined;
        _ = c.waitpid(child_a, &status, 0);
        return error.SkipZigTest;
    }
    if (child_b == 0) {
        _ = c.close(fixture_lock_fd);
        _ = c.setsid();
        daemon.runSessionHost(std.heap.page_allocator, io, dir_b, socket_b) catch {};
        c._exit(0);
    }
    defer {
        _ = c.kill(child_a, posix.SIG.TERM);
        _ = c.kill(child_b, posix.SIG.TERM);
        var status: c_int = undefined;
        _ = c.waitpid(child_a, &status, 0);
        _ = c.waitpid(child_b, &status, 0);
        _ = c.unlink(socket_a.ptr);
        _ = c.unlink(socket_b.ptr);
        _ = c.rmdir(dir_a.ptr);
        _ = c.rmdir(dir_b.ptr);
    }

    // daemon 자식은 pristine process-seal 상태에서 fork되어 각자 자기 PID 권위를 게시해야 한다.
    // 부모가 먼저 seal을 게시하면 fork child가 그 seal을 상속해 proof-loss로 정확히 fail-stop한다.
    try HostAdapter.initializeProcessRuntime();

    var connect_a: client_mod.Client = blk: {
        var attempts: usize = 0;
        while (attempts < 150) : (attempts += 1) {
            if (client_mod.Client.connect(allocator, socket_a, .gui)) |client| break :blk client else |_| _ = usleep(20 * 1000);
        }
        return error.TestUnexpectedResult;
    };
    var connect_b: client_mod.Client = blk: {
        var attempts: usize = 0;
        while (attempts < 150) : (attempts += 1) {
            if (client_mod.Client.connect(allocator, socket_b, .gui)) |client| break :blk client else |_| _ = usleep(20 * 1000);
        }
        connect_a.deinit();
        return error.TestUnexpectedResult;
    };
    const host_a = connect_a.host_id;
    const host_b = connect_b.host_id;
    try testing.expect(host_a != host_b);

    var pool = AdapterPool.init(allocator);
    defer pool.deinit();
    try testing.expectEqual(host_a, try addOwnedClient(&pool, allocator, &connect_a));
    try testing.expectEqual(host_b, try addOwnedClient(&pool, allocator, &connect_b));
    try pool.setSpawnHost(host_a);

    var surface_runtime = maru.app.SurfaceRuntime.init(allocator);
    defer surface_runtime.deinit();
    var be_impl = try RemoteTermBackend.initWithPool(allocator, io, &pool, &surface_runtime);
    defer be_impl.deinit();
    const be = be_impl.backend();
    const size: maru.terminal.Size = .{ .cols = 40, .rows = 10 };

    _ = try be.spawn(.{
        .handle = 11,
        .request = .{ .command = "/bin/cat", .size = size },
        .size = size,
        .queue_capacity = 16,
    });
    _ = try be.attach(11, true);
    try pool.setSpawnHost(host_b);
    const surface_b = try be.spawn(.{
        .handle = 22,
        .request = .{ .command = "/bin/cat", .size = size },
        .size = size,
        .queue_capacity = 16,
    });
    _ = try be.attach(22, true);
    try testing.expectEqual(host_a, be_impl.runtimeHostId(11).?);
    try testing.expectEqual(host_b, be_impl.runtimeHostId(22).?);
    const action_identity = be_impl.userActionProbeIdentity(11, 700).?;
    try testing.expectEqual(@as(u64, 700), action_identity.surface_id);
    try testing.expectEqual(@as(RuntimeHandle, 11), action_identity.runtime_handle);
    try testing.expectEqual(host_a, action_identity.host_id);
    try testing.expectEqual(be_impl.runtimeIdFor(11).?, action_identity.runtime_id);
    try testing.expect(action_identity.runtime_generation != 0);
    try testing.expect(be_impl.userActionProbeIdentity(999, 700) == null);
    try testing.expect(be_impl.userActionProbeIdentity(11, 0) == null);
    try testing.expectError(error.HostInUse, pool.remove(host_a));
    const runtime_a_id = be_impl.runtimeIdFor(11).?;

    var pump_b = try be.pump(22);
    try surface_runtime.writeInput(22, .{ .bytes = "before\n" });
    var saw_before = false;
    var attempts: usize = 0;
    while (attempts < frame_attempt_limit and !saw_before) : (attempts += 1) {
        _ = try pump_b.drainAvailable();
        surface_b.lockCore(io);
        const cells = surface_b.renderSnapshot().cells;
        for (cells) |cell| if (cell.codepoint == 'b') {
            saw_before = true;
            break;
        };
        surface_b.unlockCore(io);
        if (!saw_before) _ = usleep(20 * 1000);
    }
    try testing.expect(saw_before);

    // A runtime은 종료하지 않고 GUI만 detach한 뒤, spawn host가 B인 동안에도 saved host A로 exact reattach한다.
    // Adapter pool removal은 daemon retirement가 아니며, host 종료 가능 여부는 후속 authoritative inventory가 판정한다.
    be_impl.detachTerm(11);
    _ = try be_impl.attachTermOnHost(host_a, 33, runtime_a_id, size);
    try testing.expect(be_impl.runtimes.get(33).?.runtime.usesGenerationAttachment());
    _ = try be.attach(33, true);
    var pump_a = try be.pump(33);
    try testing.expectEqual(host_a, be_impl.runtimeHostId(33).?);
    try testing.expectEqual(host_b, be_impl.runtimeHostId(22).?);
    const reattached_identity = be_impl.userActionProbeIdentity(33, 700).?;
    try testing.expect(!std.meta.eql(action_identity, reattached_identity));
    try surface_runtime.writeInput(22, .{ .bytes = "after\n" });
    var saw_after = false;
    attempts = 0;
    while (attempts < frame_attempt_limit and !saw_after) : (attempts += 1) {
        _ = try pump_b.drainAvailable();
        surface_b.lockCore(io);
        const cells = surface_b.renderSnapshot().cells;
        for (cells) |cell| if (cell.codepoint == 'a') {
            saw_after = true;
            break;
        };
        surface_b.unlockCore(io);
        if (!saw_after) _ = usleep(20 * 1000);
    }
    try testing.expect(saw_after);

    try remote_runtime.testing_api.preparePendingEventForClose(
        be_impl.runtimes.get(22).?.runtime,
        "{\"event\":\"snapshot.invalidated\"}",
    );
    try testing.expectEqual(
        @backingInt(pending_event_owner.PendingLifecycle.prepared),
        be_impl.runtimes.get(22).?.runtime.pending_event_owner.lifecycle_raw,
    );
    const duplicate_handles = [_]RuntimeHandle{ 33, 33 };
    var rejected_reservation: WindowCloseTicketReservation = .{};
    const issuer_before_reject = be_impl.close_ticket_issuer;
    try testing.expectError(error.InvalidReservation, be_impl.reserveWindowCloseTickets(&duplicate_handles, &rejected_reservation));
    try testing.expectEqual(issuer_before_reject, be_impl.close_ticket_issuer);
    try testing.expectEqual(WindowCloseTicketReservation{}, rejected_reservation);

    const handles = [_]RuntimeHandle{ 33, 22 };
    var reservation: WindowCloseTicketReservation = .{};
    try be_impl.reserveWindowCloseTickets(&handles, &reservation);
    try testing.expectEqual(@as(u64, 1), reservation.first_ticket);
    try testing.expectEqual(@as(u64, 2), reservation.last_ticket);
    try testing.expect(be_impl.validWindowCloseTicketReservation(&handles, &reservation));
    var copied_reservation = reservation;
    try testing.expect(!be_impl.validWindowCloseTicketReservation(&handles, &copied_reservation));
    const reversed_handles = [_]RuntimeHandle{ 22, 33 };
    try testing.expect(!be_impl.validWindowCloseTicketReservation(&reversed_handles, &reservation));
    be_impl.publishWindowCloseAuthoritiesNoFail(&handles, &reservation);
    try testing.expectEqual(@as(u8, 2), reservation.state_raw);
    try testing.expectEqual(@as(u8, @backingInt(close_authority.Lifecycle.routing_tombstoned)), be_impl.runtimes.get(33).?.runtime.close_authority.lifecycle_raw);
    try testing.expectEqual(@as(u8, @backingInt(close_authority.Lifecycle.routing_tombstoned)), be_impl.runtimes.get(22).?.runtime.close_authority.lifecycle_raw);
    try testing.expectEqual(term_backend.CloseProgress.complete, be.closeAndDetach(33));
    // C3 RX-first는 terminate response를 decoder에 넘기기 전에 준비된 target event를 정산한다.
    // persistent Busy의 다음-tick 계약은 별도 async close parity 테스트가 맡는다.
    try testing.expectEqual(term_backend.CloseProgress.complete, be.closeAndDetach(22));
    try testing.expectEqual(@as(u8, @backingInt(close_authority.Lifecycle.ready_remove)), be_impl.runtimes.get(22).?.runtime.close_authority.lifecycle_raw);
    try testing.expectEqual(
        @backingInt(pending_event_owner.PendingLifecycle.idle),
        be_impl.runtimes.get(22).?.runtime.pending_event_owner.lifecycle_raw,
    );
    // 실제 frame은 remove 전에 두 host가 만든 runtime.ended를 모두 관측해야 한다.
    var saw_close_ended_a = false;
    attempts = 0;
    while (attempts < frame_attempt_limit and !saw_close_ended_a) : (attempts += 1) {
        const summary = try pump_a.drainAvailable();
        saw_close_ended_a = summary.ended != null;
        if (!saw_close_ended_a) _ = usleep(20 * 1000);
    }
    try testing.expect(saw_close_ended_a);
    var saw_close_ended = false;
    attempts = 0;
    while (attempts < frame_attempt_limit and !saw_close_ended) : (attempts += 1) {
        const summary = try pump_b.drainAvailable();
        saw_close_ended = summary.ended != null;
        if (!saw_close_ended) _ = usleep(20 * 1000);
    }
    try testing.expect(saw_close_ended);
    try testing.expectEqual(
        @backingInt(pending_event_owner.PendingLifecycle.idle),
        be_impl.runtimes.get(22).?.runtime.pending_event_owner.lifecycle_raw,
    );
    try testing.expectEqual(term_backend.RemoveProgress.removed, be.remove(33));
    try testing.expect(try pool.remove(host_a));
    try testing.expectEqual(term_backend.RemoveProgress.removed, be.remove(22));
    try testing.expect(try pool.remove(host_b));
}

const B4PumpFixture = struct {
    backend: RemoteTermBackend,
    runtimes: [17]RemoteRuntime = undefined,

    fn init(self: *@This(), count: usize) !void {
        self.backend = RemoteTermBackend.init(
            testing.allocator,
            testing.io,
            undefined,
            undefined,
        );
        for (0..count) |index| {
            try remote_runtime.testing_api.initializeDetachedGeneration(
                &self.runtimes[index],
                testing.allocator,
            );
            remote_runtime.testing_api.generation(&self.runtimes[index]).frame_summary_ready = false;
            remote_runtime.testing_api.generation(&self.runtimes[index]).frame_summary = .{};
            try self.backend.runtimes.put(testing.allocator, index + 1, .{
                .runtime = &self.runtimes[index],
                .host_id = 1,
                .runtime_generation = index + 1,
            });
        }
    }

    fn deinit(self: *@This()) void {
        B5TestState.event_pump_hook = null;
        self.backend.runtimes.deinit(testing.allocator);
    }

    fn consumeFrame(self: *@This(), count: usize) void {
        for (0..count) |index| {
            remote_runtime.testing_api.generation(&self.runtimes[index]).frame_summary_ready = false;
            remote_runtime.testing_api.generation(&self.runtimes[index]).frame_summary = .{};
        }
    }
};

const B4PumpProbe = struct {
    threadlocal var count: usize = 0;
    threadlocal var seen: [17]u8 = @as([17]u8, @splat(0));

    fn reset() void {
        count = 0;
        seen = @as([17]u8, @splat(0));
    }

    fn run(handle: RuntimeHandle, _: *RemoteRuntime) DrainSummary {
        count += 1;
        seen[handle - 1] += 1;
        return .{};
    }
};

test "C3-3b4 pump round-robin은 빈 queue를 idle로 반환한다" {
    var fixture: B4PumpFixture = undefined;
    try fixture.init(0);
    defer fixture.deinit();
    B4PumpProbe.reset();
    B5TestState.event_pump_hook = B4PumpProbe.run;
    fixture.backend.maintenanceEventTick();
    try testing.expectEqual(@as(usize, 0), B4PumpProbe.count);
    try testing.expectEqual(@as(usize, 0), fixture.backend.event_pump_cursor);
}

test "C3-3b4 pump round-robin은 16 owner를 한 tick에 한 번씩 진행한다" {
    var fixture: B4PumpFixture = undefined;
    try fixture.init(16);
    defer fixture.deinit();
    B4PumpProbe.reset();
    B5TestState.event_pump_hook = B4PumpProbe.run;
    fixture.backend.maintenanceEventTick();
    try testing.expectEqual(@as(usize, 16), B4PumpProbe.count);
    for (B4PumpProbe.seen[0..16]) |value| try testing.expectEqual(@as(u8, 1), value);
}

test "C3-3b4 pump round-robin은 17번째 owner를 다음 tick에 진행한다" {
    var fixture: B4PumpFixture = undefined;
    try fixture.init(17);
    defer fixture.deinit();
    B4PumpProbe.reset();
    B5TestState.event_pump_hook = B4PumpProbe.run;
    fixture.backend.maintenanceEventTick();
    try testing.expectEqual(@as(u8, 0), B4PumpProbe.seen[16]);
    fixture.consumeFrame(17);
    fixture.backend.maintenanceEventTick();
    try testing.expectEqual(@as(u8, 1), B4PumpProbe.seen[16]);
}

test "C3-3b4 pump round-robin은 frame retained bytes 상한을 넘지 않는다" {
    const maximum = event_pump_contract.max_owners_per_frame *
        event_pump_contract.retained_parts_per_owner * protocol.max_control_json;
    try testing.expectEqual(maximum, (try event_pump_contract.frameBudget(16, maximum)).retained_bytes);
    try testing.expectError(error.ResourceExhausted, event_pump_contract.frameBudget(16, maximum + 1));
}

test "C3-3b4 pump round-robin은 지속 유입에서도 기존 owner를 굶기지 않는다" {
    var fixture: B4PumpFixture = undefined;
    try fixture.init(17);
    defer fixture.deinit();
    B4PumpProbe.reset();
    B5TestState.event_pump_hook = B4PumpProbe.run;
    for (0..17) |_| {
        fixture.backend.maintenanceEventTick();
        fixture.consumeFrame(17);
    }
    for (B4PumpProbe.seen) |value| try testing.expect(value >= 16);
}

test "재시작한 앱의 config generation 시작값은 host 가 보존한 record 를 넘는다" {
    // host 는 앱보다 오래 산다 — exec 업그레이드를 넘어 살아남으며 runtime 마다 record 를 보존한다.
    // 그래서 이 테스트의 store 는 «앱 재시작을 겪은 host» 를 흉내낸다.
    var store = notification_delivery.MetadataStore.init(std.testing.allocator);
    defer store.deinit();

    const runtime_id: notification_delivery.RuntimeId = 0x5eed;
    const controller_generation: u64 = 7;
    try store.install(runtime_id, .{
        .config_generation = 1,
        .notifications_osc = false,
        .display_label = "",
    });

    // 이전 프로세스가 설정을 올려 둔 상태. 첫 update 는 record 의 controller_generation(0) 이 달라 통과한다.
    try std.testing.expectEqual(
        notification_delivery.UpdateResult.applied,
        try store.update(runtime_id, controller_generation, .{
            .expected_controller_generation = controller_generation,
            .config_generation = 4096,
            .notifications_osc = true,
            .display_label = "before restart",
        }),
    );

    // 앱이 다시 뜨면서 카운터를 1 로 되돌리면 host 는 이 값을 영원히 거절한다. 거절은 wire 에서
    // `invalid_generation` 으로 접혀 오므로 앱은 controller 경합으로 오해하고 매 frame 재시도한다.
    try std.testing.expectEqual(
        notification_delivery.UpdateResult.stale_config,
        try store.update(runtime_id, controller_generation, .{
            .expected_controller_generation = controller_generation,
            .config_generation = 1,
            .notifications_osc = false,
            .display_label = "after restart",
        }),
    );

    // 벽시계에서 시작하면 보존된 값을 넘어 **한 번에** 적용된다 — 재시도 자체가 필요 없다.
    try std.testing.expectEqual(
        notification_delivery.UpdateResult.applied,
        try store.update(runtime_id, controller_generation, .{
            .expected_controller_generation = controller_generation,
            .config_generation = RemoteTermBackend.initialNotificationConfigGeneration(std.testing.io),
            .notifications_osc = false,
            .display_label = "after restart",
        }),
    );
}

test "config generation 시작값은 프로세스마다 뒤로 가지 않는다" {
    const first = RemoteTermBackend.initialNotificationConfigGeneration(std.testing.io);
    const second = RemoteTermBackend.initialNotificationConfigGeneration(std.testing.io);
    try std.testing.expect(second >= first);
    // 구조체 리터럴 기본값 1 은 테스트 전용이다. 제품 init 이 그 값을 그대로 두면 host 의 보존 record 를
    // 넘지 못해 이 PR 이 고친 무한 재시도로 되돌아간다.
    try std.testing.expect(first > 1);
}

test "R2b3b1 notification continuity identity is exact current and indivisible" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: remote_runtime.testing_api.SemanticFixture = undefined;
    try fixture.initInPlace();
    defer fixture.deinit();
    remote_runtime.testing_api.setContinuityObservation(
        &fixture.runtime,
        .{ .host_pid = 101, .child_pid = 202 },
        .current,
    );

    var backend_value = b5TestBackend(testing.allocator);
    defer backend_value.runtimes.deinit(testing.allocator);
    const handle: RuntimeHandle = 77;
    const host_id: u128 = 0x1111;
    const runtime_id = try std.fmt.parseInt(u128, &fixture.runtime.runtimeIdHex(), 16);
    try backend_value.runtimes.put(testing.allocator, handle, .{
        .runtime = &fixture.runtime,
        .host_id = host_id,
        .host_adapter_generation = 1,
        .runtime_generation = 1,
    });

    const observed = backend_value.notificationContinuityIdentity(handle, host_id, runtime_id) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(fixture.adapter.connectionGeneration(), observed.connection_generation);
    try testing.expectEqual(@as(i32, 101), observed.host_pid);
    try testing.expectEqual(@as(i32, 202), observed.child_pid);
    try testing.expect(backend_value.notificationContinuityIdentity(handle, host_id + 1, runtime_id) == null);
    try testing.expect(backend_value.notificationContinuityIdentity(handle, host_id, runtime_id + 1) == null);

    remote_runtime.testing_api.setContinuityObservation(
        &fixture.runtime,
        .{ .host_pid = 101, .child_pid = 202 },
        .stale,
    );
    try testing.expect(backend_value.notificationContinuityIdentity(handle, host_id, runtime_id) == null);
    remote_runtime.testing_api.setContinuityObservation(
        &fixture.runtime,
        .{ .host_pid = 101, .child_pid = 202 },
        .current,
    );
    remote_runtime.testing_api.setContinuityObserver(&fixture.runtime);
    try testing.expect(backend_value.notificationContinuityIdentity(handle, host_id, runtime_id) == null);
}

test "image channel notice: 「이미지 채널 없음」은 없다가 생길 때만 한 번 안내하고, 채널이 돌아오면 다시 무장하며, tick 이 host 마다 펌프 직후에 본다" {
    // 상태 둘만 쓰는 판정이라 나머지 칸은 건드리지 않는다.
    var backend: RemoteTermBackend = undefined;
    backend.image_channel_unavailable_seen = false;
    backend.image_channel_notice_pending = false;

    backend.noteImageChannelAvailability(false);
    try std.testing.expect(!backend.takeImageChannelUnavailableNotice());
    // 없다가 생긴 순간 — 한 번 올린다. 꺼내면 비고, 계속 없어도 다시 올리지 않는다(매 tick 토스트가 뜨지 않는다).
    backend.noteImageChannelAvailability(true);
    try std.testing.expect(backend.takeImageChannelUnavailableNotice());
    try std.testing.expect(!backend.takeImageChannelUnavailableNotice());
    backend.noteImageChannelAvailability(true);
    try std.testing.expect(!backend.takeImageChannelUnavailableNotice());
    // 앱이 꺼내기 전에 tick 이 여러 번 돌아도 안내는 남는다(모달이 열려 있던 동안).
    backend.noteImageChannelAvailability(false);
    backend.noteImageChannelAvailability(true);
    backend.noteImageChannelAvailability(true);
    try std.testing.expect(backend.takeImageChannelUnavailableNotice());
    // 재접속으로 채널이 돌아오면 내려가고, 다시 없어지면 또 알린다.
    backend.noteImageChannelAvailability(false);
    backend.noteImageChannelAvailability(true);
    try std.testing.expect(backend.takeImageChannelUnavailableNotice());
    // 모름(바쁜 runtime·유효하지 않은 slot)은 아무것도 바꾸지 않는다 — 「있음」으로 읽어 재무장하면 같은 연결에 토스트가 또 뜬다.
    backend.noteImageChannelAvailability(null);
    backend.noteImageChannelAvailability(true);
    try std.testing.expect(!backend.takeImageChannelUnavailableNotice());
    // 띄우기 전에 채널이 돌아오면 안내를 거둔다 — 돌아온 뒤에 「표시할 수 없다」고 알리지 않는다.
    backend.noteImageChannelAvailability(false);
    backend.noteImageChannelAvailability(true);
    backend.noteImageChannelAvailability(false);
    try std.testing.expect(!backend.takeImageChannelUnavailableNotice());

    // host 들의 관측을 모으는 규칙: 하나라도 없으면 없음, 없음 없이 모르는 host 가 있으면 모름, 모두 있으면 있음.
    const Case = struct { observed: []const ?bool, verdict: ?bool };
    for ([_]Case{
        .{ .observed = &.{}, .verdict = false },
        .{ .observed = &.{ false, false }, .verdict = false },
        .{ .observed = &.{ false, true }, .verdict = true },
        .{ .observed = &.{ null, false }, .verdict = null },
        .{ .observed = &.{ null, true, false }, .verdict = true },
    }) |case| {
        var tally: RemoteTermBackend.ImageChannelTally = .{};
        for (case.observed) |observed| tally.add(observed);
        try std.testing.expectEqual(case.verdict, tally.verdict());
    }

    // 배선: 유지보수 tick 의 host 당 루프가 펌프 다음에 그 host 연결의 관측을 모으고, 루프가 끝난 뒤 모은 판정을 한 번 반영한다.
    // 함수 몸체는 다음 ` fn ` 앞까지다 — 다음 함수로 옮기면 빨개진다.
    const source = @embedFile("remote_term_backend.zig");
    const tick_at = std.mem.indexOf(u8, source, "fn " ++ "maintenanceEventTick(") orelse return error.TestUnexpectedResult;
    const tick_end = std.mem.indexOfPos(u8, source, tick_at + 3, " fn ") orelse return error.TestUnexpectedResult;
    const body = source[tick_at..tick_end];
    const pump_at = std.mem.indexOf(u8, body, "backend_api." ++ "pumpImageChannel(probe.runtime)") orelse return error.TestUnexpectedResult;
    const seen_at = std.mem.indexOf(u8, body, ".add(RemoteRuntime.backend_api." ++ "imageChannelUnavailable(probe.runtime))") orelse return error.TestUnexpectedResult;
    const note_at = std.mem.indexOf(u8, body, "noteImageChannelAvailability(") orelse return error.TestUnexpectedResult;
    try std.testing.expect(pump_at < seen_at and seen_at < note_at);
    // 반영하는 값은 모은 판정이다 — 상수나 마지막 host 하나의 관측이 아니다.
    const note_end = std.mem.indexOfScalarPos(u8, body, note_at, ';') orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, body[note_at..note_end], ".verdict())"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "self." ++ "noteImageChannelAvailability("));
}

test "CR4a actual issuer job은 종료된 runtime observer 거부를 frame driver에서 정산한다" {
    try runCr4aActualIssuerReplacementStage(.driver_runtime_ended);
}
test "CR4a actual issuer job은 deadline 실패를 frame driver에서 정산한다" {
    try runCr4aActualIssuerReplacementStage(.driver_expired);
}
