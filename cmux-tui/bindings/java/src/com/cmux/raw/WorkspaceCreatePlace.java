// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


public final class WorkspaceCreatePlace implements WireValue {
    /** The workspace the client's window shows at the press, by key. Absent or null: none (a top page). One that is not a live workspace of this daemon (closed since, another machine's) is no current workspace: the setting's top-level place, never a refusal. */
    private final Field<String> current;
    /** The person's workspaces.newPlacement as the client reads it. Absent or null: the daemon's own setting. */
    private final Field<NewWorkspacePlacement> placement;

    private WorkspaceCreatePlace(Builder builder) {
        this.current = builder.current;
        this.placement = builder.placement;
    }

    public static Builder builder() { return new Builder(); }

    public Field<String> current() { return current; }
    public Field<NewWorkspacePlacement> placement() { return placement; }

    public static WorkspaceCreatePlace fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "WorkspaceCreatePlace");
        Builder builder = builder();
        Object rawCurrent = Wire.optional(object, "current");
        if (!Wire.isMissing(rawCurrent)) {
            builder.current(rawCurrent == null ? null : Wire.string(rawCurrent, "WorkspaceCreatePlace.current"));
        }
        Object rawPlacement = Wire.optional(object, "placement");
        if (!Wire.isMissing(rawPlacement)) {
            builder.placement(rawPlacement == null ? null : NewWorkspacePlacement.fromWire(rawPlacement));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "current", current);
        Wire.put(object, "placement", placement);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof WorkspaceCreatePlace that)) return false;
        return Objects.equals(current, that.current) && Objects.equals(placement, that.placement);
    }

    @Override
    public int hashCode() { return Objects.hash(current, placement); }

    @Override
    public String toString() { return "WorkspaceCreatePlace" + toWire(); }

    public static final class Builder {
        private Field<String> current = Field.omitted();
        private Field<NewWorkspacePlacement> placement = Field.omitted();

        public Builder current(String value) {
            this.current = Field.ofNullable(value);
            return this;
        }
        public Builder placement(NewWorkspacePlacement value) {
            this.placement = Field.ofNullable(value);
            return this;
        }
        public WorkspaceCreatePlace build() { return new WorkspaceCreatePlace(this); }
    }
}
