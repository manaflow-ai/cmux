// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


public final class ProgramResumeRecord implements WireValue {
    private final UInt64 acceptedAtMs;
    private final List<String> argv;
    private final String cwd;
    private final boolean cwdFromKey;
    private final UInt64 exitedAtMs;
    private final long ownerPid;
    private final String state;
    private final String terminalId;

    private ProgramResumeRecord(Builder builder) {
        if (!builder.acceptedAtMsSet) throw new IllegalArgumentException("accepted_at_ms is required");
        this.acceptedAtMs = Wire.nonNull(builder.acceptedAtMs, "accepted_at_ms");
        if (!builder.argvSet) throw new IllegalArgumentException("argv is required");
        this.argv = List.copyOf(Wire.nonNull(builder.argv, "argv"));
        if (!builder.cwdSet) throw new IllegalArgumentException("cwd is required");
        this.cwd = builder.cwd;
        if (!builder.cwdFromKeySet) throw new IllegalArgumentException("cwd_from_key is required");
        this.cwdFromKey = builder.cwdFromKey;
        if (!builder.exitedAtMsSet) throw new IllegalArgumentException("exited_at_ms is required");
        this.exitedAtMs = builder.exitedAtMs;
        if (!builder.ownerPidSet) throw new IllegalArgumentException("owner_pid is required");
        this.ownerPid = builder.ownerPid;
        if (!builder.stateSet) throw new IllegalArgumentException("state is required");
        this.state = Wire.nonNull(builder.state, "state");
        if (!builder.terminalIdSet) throw new IllegalArgumentException("terminal_id is required");
        this.terminalId = Wire.nonNull(builder.terminalId, "terminal_id");
    }

    public static Builder builder() { return new Builder(); }

    public UInt64 acceptedAtMs() { return acceptedAtMs; }
    public List<String> argv() { return argv; }
    public String cwd() { return cwd; }
    public boolean cwdFromKey() { return cwdFromKey; }
    public UInt64 exitedAtMs() { return exitedAtMs; }
    public long ownerPid() { return ownerPid; }
    public String state() { return state; }
    public String terminalId() { return terminalId; }

    public static ProgramResumeRecord fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ProgramResumeRecord");
        Builder builder = builder();
        Object rawAcceptedAtMs = Wire.required(object, "accepted_at_ms");
        builder.acceptedAtMs(Wire.uint64(rawAcceptedAtMs, "ProgramResumeRecord.accepted_at_ms"));
        Object rawArgv = Wire.required(object, "argv");
        builder.argv(Wire.array(rawArgv, "ProgramResumeRecord.argv", item -> Wire.string(item, "ProgramResumeRecord.argv item")));
        Object rawCwd = Wire.required(object, "cwd");
        builder.cwd(rawCwd == null ? null : Wire.string(rawCwd, "ProgramResumeRecord.cwd"));
        Object rawCwdFromKey = Wire.required(object, "cwd_from_key");
        builder.cwdFromKey(Wire.bool(rawCwdFromKey, "ProgramResumeRecord.cwd_from_key"));
        Object rawExitedAtMs = Wire.required(object, "exited_at_ms");
        builder.exitedAtMs(rawExitedAtMs == null ? null : Wire.uint64(rawExitedAtMs, "ProgramResumeRecord.exited_at_ms"));
        Object rawOwnerPid = Wire.required(object, "owner_pid");
        builder.ownerPid(Wire.uint32(rawOwnerPid, "ProgramResumeRecord.owner_pid"));
        Object rawState = Wire.required(object, "state");
        builder.state(Wire.string(rawState, "ProgramResumeRecord.state"));
        Object rawTerminalId = Wire.required(object, "terminal_id");
        builder.terminalId(Wire.string(rawTerminalId, "ProgramResumeRecord.terminal_id"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "accepted_at_ms", acceptedAtMs);
        Wire.put(object, "argv", argv);
        Wire.put(object, "cwd", cwd);
        Wire.put(object, "cwd_from_key", cwdFromKey);
        Wire.put(object, "exited_at_ms", exitedAtMs);
        Wire.put(object, "owner_pid", ownerPid);
        Wire.put(object, "state", state);
        Wire.put(object, "terminal_id", terminalId);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ProgramResumeRecord that)) return false;
        return Objects.equals(acceptedAtMs, that.acceptedAtMs) && Objects.equals(argv, that.argv) && Objects.equals(cwd, that.cwd) && Objects.equals(cwdFromKey, that.cwdFromKey) && Objects.equals(exitedAtMs, that.exitedAtMs) && Objects.equals(ownerPid, that.ownerPid) && Objects.equals(state, that.state) && Objects.equals(terminalId, that.terminalId);
    }

    @Override
    public int hashCode() { return Objects.hash(acceptedAtMs, argv, cwd, cwdFromKey, exitedAtMs, ownerPid, state, terminalId); }

    @Override
    public String toString() { return "ProgramResumeRecord" + toWire(); }

    public static final class Builder {
        private UInt64 acceptedAtMs;
        private boolean acceptedAtMsSet;
        private List<String> argv;
        private boolean argvSet;
        private String cwd;
        private boolean cwdSet;
        private Boolean cwdFromKey;
        private boolean cwdFromKeySet;
        private UInt64 exitedAtMs;
        private boolean exitedAtMsSet;
        private Long ownerPid;
        private boolean ownerPidSet;
        private String state;
        private boolean stateSet;
        private String terminalId;
        private boolean terminalIdSet;

        public Builder acceptedAtMs(UInt64 value) {
            this.acceptedAtMs = value;
            this.acceptedAtMsSet = true;
            return this;
        }
        public Builder argv(List<String> value) {
            this.argv = value;
            this.argvSet = true;
            return this;
        }
        public Builder cwd(String value) {
            this.cwd = value;
            this.cwdSet = true;
            return this;
        }
        public Builder cwdFromKey(boolean value) {
            this.cwdFromKey = value;
            this.cwdFromKeySet = true;
            return this;
        }
        public Builder exitedAtMs(UInt64 value) {
            this.exitedAtMs = value;
            this.exitedAtMsSet = true;
            return this;
        }
        public Builder ownerPid(long value) {
            this.ownerPid = value;
            this.ownerPidSet = true;
            return this;
        }
        public Builder state(String value) {
            this.state = value;
            this.stateSet = true;
            return this;
        }
        public Builder terminalId(String value) {
            this.terminalId = value;
            this.terminalIdSet = true;
            return this;
        }
        public ProgramResumeRecord build() { return new ProgramResumeRecord(this); }
    }
}
