// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable set-workspace-label request. Protocol v12; authority: control. */
public final class SetWorkspaceLabelRequest implements WireValue {
    private final Field<String> key;
    private final Field<String> label;
    private final Field<UInt64> workspace;

    private SetWorkspaceLabelRequest(Builder builder) {
        this.key = builder.key;
        this.label = builder.label;
        this.workspace = builder.workspace;
    }

    public static Builder builder() { return new Builder(); }

    public Field<String> key() { return key; }
    public Field<String> label() { return label; }
    public Field<UInt64> workspace() { return workspace; }

    public static SetWorkspaceLabelRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "SetWorkspaceLabelRequest");
        Builder builder = builder();
        Object rawKey = Wire.optional(object, "key");
        if (!Wire.isMissing(rawKey)) {
            builder.key(rawKey == null ? null : Wire.string(rawKey, "SetWorkspaceLabelRequest.key"));
        }
        Object rawLabel = Wire.optional(object, "label");
        if (!Wire.isMissing(rawLabel)) {
            builder.label(rawLabel == null ? null : Wire.string(rawLabel, "SetWorkspaceLabelRequest.label"));
        }
        Object rawWorkspace = Wire.optional(object, "workspace");
        if (!Wire.isMissing(rawWorkspace)) {
            builder.workspace(rawWorkspace == null ? null : Wire.uint64(rawWorkspace, "SetWorkspaceLabelRequest.workspace"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "key", key);
        Wire.put(object, "label", label);
        Wire.put(object, "workspace", workspace);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof SetWorkspaceLabelRequest that)) return false;
        return Objects.equals(key, that.key) && Objects.equals(label, that.label) && Objects.equals(workspace, that.workspace);
    }

    @Override
    public int hashCode() { return Objects.hash(key, label, workspace); }

    @Override
    public String toString() { return "SetWorkspaceLabelRequest" + toWire(); }

    public static final class Builder {
        private Field<String> key = Field.omitted();
        private Field<String> label = Field.omitted();
        private Field<UInt64> workspace = Field.omitted();

        public Builder key(String value) {
            this.key = Field.ofNullable(value);
            return this;
        }
        public Builder label(String value) {
            this.label = Field.ofNullable(value);
            return this;
        }
        public Builder workspace(UInt64 value) {
            this.workspace = Field.ofNullable(value);
            return this;
        }
        public SetWorkspaceLabelRequest build() { return new SetWorkspaceLabelRequest(this); }
    }
}
