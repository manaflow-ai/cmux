// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


public final class CloseSizingPolicy implements WireValue {
    /** Equalize the surviving same-axis split chain of each closed pane when the screen is unzoomed after removal. */
    private final Field<Boolean> even;
    /** Rescale surviving scrolling columns equally across the viewport when they fit before the close. */
    private final Field<Boolean> fitColumns;

    private CloseSizingPolicy(Builder builder) {
        this.even = builder.even;
        this.fitColumns = builder.fitColumns;
    }

    public static Builder builder() { return new Builder(); }

    public Field<Boolean> even() { return even; }
    public Field<Boolean> fitColumns() { return fitColumns; }

    public static CloseSizingPolicy fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "CloseSizingPolicy");
        Builder builder = builder();
        Object rawEven = Wire.optional(object, "even");
        if (!Wire.isMissing(rawEven)) {
            builder.even(Wire.bool(rawEven, "CloseSizingPolicy.even"));
        }
        Object rawFitColumns = Wire.optional(object, "fit_columns");
        if (!Wire.isMissing(rawFitColumns)) {
            builder.fitColumns(Wire.bool(rawFitColumns, "CloseSizingPolicy.fit_columns"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "even", even);
        Wire.put(object, "fit_columns", fitColumns);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof CloseSizingPolicy that)) return false;
        return Objects.equals(even, that.even) && Objects.equals(fitColumns, that.fitColumns);
    }

    @Override
    public int hashCode() { return Objects.hash(even, fitColumns); }

    @Override
    public String toString() { return "CloseSizingPolicy" + toWire(); }

    public static final class Builder {
        private Field<Boolean> even = Field.omitted();
        private Field<Boolean> fitColumns = Field.omitted();

        public Builder even(Boolean value) {
            this.even = Field.of(value);
            return this;
        }
        public Builder fitColumns(Boolean value) {
            this.fitColumns = Field.of(value);
            return this;
        }
        public CloseSizingPolicy build() { return new CloseSizingPolicy(this); }
    }
}
