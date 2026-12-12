// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable close-tab-group request. Protocol v12; authority: control. */
public final class CloseTabGroupRequest implements WireValue {
    /** Atomic post-close equalization policy applied in the same layout commit after capturing reopen history. */
    private final Field<CloseSizingPolicy> closeSizing;
    private final Field<Boolean> endTerminals;
    private final String group;

    private CloseTabGroupRequest(Builder builder) {
        this.closeSizing = builder.closeSizing;
        this.endTerminals = builder.endTerminals;
        if (!builder.groupSet) throw new IllegalArgumentException("group is required");
        this.group = Wire.nonNull(builder.group, "group");
    }

    public static Builder builder() { return new Builder(); }

    public Field<CloseSizingPolicy> closeSizing() { return closeSizing; }
    public Field<Boolean> endTerminals() { return endTerminals; }
    public String group() { return group; }

    public static CloseTabGroupRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "CloseTabGroupRequest");
        Builder builder = builder();
        Object rawCloseSizing = Wire.optional(object, "close_sizing");
        if (!Wire.isMissing(rawCloseSizing)) {
            builder.closeSizing(rawCloseSizing == null ? null : CloseSizingPolicy.fromWire(rawCloseSizing));
        }
        Object rawEndTerminals = Wire.optional(object, "end_terminals");
        if (!Wire.isMissing(rawEndTerminals)) {
            builder.endTerminals(Wire.bool(rawEndTerminals, "CloseTabGroupRequest.end_terminals"));
        }
        Object rawGroup = Wire.required(object, "group");
        builder.group(Wire.string(rawGroup, "CloseTabGroupRequest.group"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "close_sizing", closeSizing);
        Wire.put(object, "end_terminals", endTerminals);
        Wire.put(object, "group", group);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof CloseTabGroupRequest that)) return false;
        return Objects.equals(closeSizing, that.closeSizing) && Objects.equals(endTerminals, that.endTerminals) && Objects.equals(group, that.group);
    }

    @Override
    public int hashCode() { return Objects.hash(closeSizing, endTerminals, group); }

    @Override
    public String toString() { return "CloseTabGroupRequest" + toWire(); }

    public static final class Builder {
        private Field<CloseSizingPolicy> closeSizing = Field.omitted();
        private Field<Boolean> endTerminals = Field.omitted();
        private String group;
        private boolean groupSet;

        public Builder closeSizing(CloseSizingPolicy value) {
            this.closeSizing = Field.ofNullable(value);
            return this;
        }
        public Builder endTerminals(Boolean value) {
            this.endTerminals = Field.of(value);
            return this;
        }
        public Builder group(String value) {
            this.group = value;
            this.groupSet = true;
            return this;
        }
        public CloseTabGroupRequest build() { return new CloseTabGroupRequest(this); }
    }
}
