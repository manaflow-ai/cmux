// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable close-pane request. Protocol v5; authority: control. */
public final class ClosePaneRequest implements WireValue {
    /** Atomic post-close equalization policy applied in the same layout commit after capturing reopen history. */
    private final Field<CloseSizingPolicy> closeSizing;
    private final Field<Boolean> endTerminals;
    private final UInt64 pane;

    private ClosePaneRequest(Builder builder) {
        this.closeSizing = builder.closeSizing;
        this.endTerminals = builder.endTerminals;
        if (!builder.paneSet) throw new IllegalArgumentException("pane is required");
        this.pane = Wire.nonNull(builder.pane, "pane");
    }

    public static Builder builder() { return new Builder(); }

    public Field<CloseSizingPolicy> closeSizing() { return closeSizing; }
    public Field<Boolean> endTerminals() { return endTerminals; }
    public UInt64 pane() { return pane; }

    public static ClosePaneRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ClosePaneRequest");
        Builder builder = builder();
        Object rawCloseSizing = Wire.optional(object, "close_sizing");
        if (!Wire.isMissing(rawCloseSizing)) {
            builder.closeSizing(rawCloseSizing == null ? null : CloseSizingPolicy.fromWire(rawCloseSizing));
        }
        Object rawEndTerminals = Wire.optional(object, "end_terminals");
        if (!Wire.isMissing(rawEndTerminals)) {
            builder.endTerminals(Wire.bool(rawEndTerminals, "ClosePaneRequest.end_terminals"));
        }
        Object rawPane = Wire.required(object, "pane");
        builder.pane(Wire.uint64(rawPane, "ClosePaneRequest.pane"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "close_sizing", closeSizing);
        Wire.put(object, "end_terminals", endTerminals);
        Wire.put(object, "pane", pane);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ClosePaneRequest that)) return false;
        return Objects.equals(closeSizing, that.closeSizing) && Objects.equals(endTerminals, that.endTerminals) && Objects.equals(pane, that.pane);
    }

    @Override
    public int hashCode() { return Objects.hash(closeSizing, endTerminals, pane); }

    @Override
    public String toString() { return "ClosePaneRequest" + toWire(); }

    public static final class Builder {
        private Field<CloseSizingPolicy> closeSizing = Field.omitted();
        private Field<Boolean> endTerminals = Field.omitted();
        private UInt64 pane;
        private boolean paneSet;

        public Builder closeSizing(CloseSizingPolicy value) {
            this.closeSizing = Field.ofNullable(value);
            return this;
        }
        public Builder endTerminals(Boolean value) {
            this.endTerminals = Field.of(value);
            return this;
        }
        public Builder pane(UInt64 value) {
            this.pane = value;
            this.paneSet = true;
            return this;
        }
        public ClosePaneRequest build() { return new ClosePaneRequest(this); }
    }
}
