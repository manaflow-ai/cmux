// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable close-surface request. Protocol v5; authority: control. */
public final class CloseSurfaceRequest implements WireValue {
    /** Atomic post-close equalization policy applied in the same layout commit after capturing reopen history. */
    private final Field<CloseSizingPolicy> closeSizing;
    private final UInt64 surface;

    private CloseSurfaceRequest(Builder builder) {
        this.closeSizing = builder.closeSizing;
        if (!builder.surfaceSet) throw new IllegalArgumentException("surface is required");
        this.surface = Wire.nonNull(builder.surface, "surface");
    }

    public static Builder builder() { return new Builder(); }

    public Field<CloseSizingPolicy> closeSizing() { return closeSizing; }
    public UInt64 surface() { return surface; }

    public static CloseSurfaceRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "CloseSurfaceRequest");
        Builder builder = builder();
        Object rawCloseSizing = Wire.optional(object, "close_sizing");
        if (!Wire.isMissing(rawCloseSizing)) {
            builder.closeSizing(rawCloseSizing == null ? null : CloseSizingPolicy.fromWire(rawCloseSizing));
        }
        Object rawSurface = Wire.required(object, "surface");
        builder.surface(Wire.uint64(rawSurface, "CloseSurfaceRequest.surface"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "close_sizing", closeSizing);
        Wire.put(object, "surface", surface);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof CloseSurfaceRequest that)) return false;
        return Objects.equals(closeSizing, that.closeSizing) && Objects.equals(surface, that.surface);
    }

    @Override
    public int hashCode() { return Objects.hash(closeSizing, surface); }

    @Override
    public String toString() { return "CloseSurfaceRequest" + toWire(); }

    public static final class Builder {
        private Field<CloseSizingPolicy> closeSizing = Field.omitted();
        private UInt64 surface;
        private boolean surfaceSet;

        public Builder closeSizing(CloseSizingPolicy value) {
            this.closeSizing = Field.ofNullable(value);
            return this;
        }
        public Builder surface(UInt64 value) {
            this.surface = value;
            this.surfaceSet = true;
            return this;
        }
        public CloseSurfaceRequest build() { return new CloseSurfaceRequest(this); }
    }
}
