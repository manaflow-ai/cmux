// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable process-info request. Protocol v6; authority: control. */
public final class ProcessInfoRequest implements WireValue {
    private final Field<Boolean> start;
    private final UInt64 surface;

    private ProcessInfoRequest(Builder builder) {
        this.start = builder.start;
        if (!builder.surfaceSet) throw new IllegalArgumentException("surface is required");
        this.surface = Wire.nonNull(builder.surface, "surface");
    }

    public static Builder builder() { return new Builder(); }

    public Field<Boolean> start() { return start; }
    public UInt64 surface() { return surface; }

    public static ProcessInfoRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ProcessInfoRequest");
        Builder builder = builder();
        Object rawStart = Wire.optional(object, "start");
        if (!Wire.isMissing(rawStart)) {
            builder.start(Wire.bool(rawStart, "ProcessInfoRequest.start"));
        }
        Object rawSurface = Wire.required(object, "surface");
        builder.surface(Wire.uint64(rawSurface, "ProcessInfoRequest.surface"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "start", start);
        Wire.put(object, "surface", surface);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ProcessInfoRequest that)) return false;
        return Objects.equals(start, that.start) && Objects.equals(surface, that.surface);
    }

    @Override
    public int hashCode() { return Objects.hash(start, surface); }

    @Override
    public String toString() { return "ProcessInfoRequest" + toWire(); }

    public static final class Builder {
        private Field<Boolean> start = Field.omitted();
        private UInt64 surface;
        private boolean surfaceSet;

        public Builder start(Boolean value) {
            this.start = Field.of(value);
            return this;
        }
        public Builder surface(UInt64 value) {
            this.surface = value;
            this.surfaceSet = true;
            return this;
        }
        public ProcessInfoRequest build() { return new ProcessInfoRequest(this); }
    }
}
