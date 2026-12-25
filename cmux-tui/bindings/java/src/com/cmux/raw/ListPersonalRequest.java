// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable list-personal request. Protocol v12; authority: control. */
public final class ListPersonalRequest implements WireValue {
    private final Field<ListPersonalKnown> known;

    private ListPersonalRequest(Builder builder) {
        this.known = builder.known;
    }

    public static Builder builder() { return new Builder(); }

    public Field<ListPersonalKnown> known() { return known; }

    public static ListPersonalRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ListPersonalRequest");
        Builder builder = builder();
        Object rawKnown = Wire.optional(object, "known");
        if (!Wire.isMissing(rawKnown)) {
            builder.known(rawKnown == null ? null : ListPersonalKnown.fromWire(rawKnown));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "known", known);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ListPersonalRequest that)) return false;
        return Objects.equals(known, that.known);
    }

    @Override
    public int hashCode() { return Objects.hash(known); }

    @Override
    public String toString() { return "ListPersonalRequest" + toWire(); }

    public static final class Builder {
        private Field<ListPersonalKnown> known = Field.omitted();

        public Builder known(ListPersonalKnown value) {
            this.known = Field.ofNullable(value);
            return this;
        }
        public ListPersonalRequest build() { return new ListPersonalRequest(this); }
    }
}
