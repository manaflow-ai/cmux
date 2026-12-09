// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable set-workspace-machine request. Protocol v12; authority: control. */
public final class SetWorkspaceMachineRequest implements WireValue {
    private final Field<String> environment;
    private final Field<String> machine;
    private final Field<String> sessionId;
    private final WorkspaceMachineStep step;
    private final String workspaceKey;

    private SetWorkspaceMachineRequest(Builder builder) {
        this.environment = builder.environment;
        this.machine = builder.machine;
        this.sessionId = builder.sessionId;
        if (!builder.stepSet) throw new IllegalArgumentException("step is required");
        this.step = Wire.nonNull(builder.step, "step");
        if (!builder.workspaceKeySet) throw new IllegalArgumentException("workspace_key is required");
        this.workspaceKey = Wire.nonNull(builder.workspaceKey, "workspace_key");
    }

    public static Builder builder() { return new Builder(); }

    public Field<String> environment() { return environment; }
    public Field<String> machine() { return machine; }
    public Field<String> sessionId() { return sessionId; }
    public WorkspaceMachineStep step() { return step; }
    public String workspaceKey() { return workspaceKey; }

    public static SetWorkspaceMachineRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "SetWorkspaceMachineRequest");
        Builder builder = builder();
        Object rawEnvironment = Wire.optional(object, "environment");
        if (!Wire.isMissing(rawEnvironment)) {
            builder.environment(rawEnvironment == null ? null : Wire.string(rawEnvironment, "SetWorkspaceMachineRequest.environment"));
        }
        Object rawMachine = Wire.optional(object, "machine");
        if (!Wire.isMissing(rawMachine)) {
            builder.machine(rawMachine == null ? null : Wire.string(rawMachine, "SetWorkspaceMachineRequest.machine"));
        }
        Object rawSessionId = Wire.optional(object, "session_id");
        if (!Wire.isMissing(rawSessionId)) {
            builder.sessionId(rawSessionId == null ? null : Wire.string(rawSessionId, "SetWorkspaceMachineRequest.session_id"));
        }
        Object rawStep = Wire.required(object, "step");
        builder.step(WorkspaceMachineStep.fromWire(rawStep));
        Object rawWorkspaceKey = Wire.required(object, "workspace_key");
        builder.workspaceKey(Wire.string(rawWorkspaceKey, "SetWorkspaceMachineRequest.workspace_key"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "environment", environment);
        Wire.put(object, "machine", machine);
        Wire.put(object, "session_id", sessionId);
        Wire.put(object, "step", step);
        Wire.put(object, "workspace_key", workspaceKey);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof SetWorkspaceMachineRequest that)) return false;
        return Objects.equals(environment, that.environment) && Objects.equals(machine, that.machine) && Objects.equals(sessionId, that.sessionId) && Objects.equals(step, that.step) && Objects.equals(workspaceKey, that.workspaceKey);
    }

    @Override
    public int hashCode() { return Objects.hash(environment, machine, sessionId, step, workspaceKey); }

    @Override
    public String toString() { return "SetWorkspaceMachineRequest" + toWire(); }

    public static final class Builder {
        private Field<String> environment = Field.omitted();
        private Field<String> machine = Field.omitted();
        private Field<String> sessionId = Field.omitted();
        private WorkspaceMachineStep step;
        private boolean stepSet;
        private String workspaceKey;
        private boolean workspaceKeySet;

        public Builder environment(String value) {
            this.environment = Field.ofNullable(value);
            return this;
        }
        public Builder machine(String value) {
            this.machine = Field.ofNullable(value);
            return this;
        }
        public Builder sessionId(String value) {
            this.sessionId = Field.ofNullable(value);
            return this;
        }
        public Builder step(WorkspaceMachineStep value) {
            this.step = value;
            this.stepSet = true;
            return this;
        }
        public Builder workspaceKey(String value) {
            this.workspaceKey = value;
            this.workspaceKeySet = true;
            return this;
        }
        public SetWorkspaceMachineRequest build() { return new SetWorkspaceMachineRequest(this); }
    }
}
