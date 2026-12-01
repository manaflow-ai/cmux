// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable api-list request. Protocol v12; authority: control. */
public final class ApiListRequest implements WireValue {

    private ApiListRequest(Builder builder) {
    }

    public static Builder builder() { return new Builder(); }


    public static ApiListRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ApiListRequest");
        Builder builder = builder();
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ApiListRequest that)) return false;
        return true;
    }

    @Override
    public int hashCode() { return Objects.hash(); }

    @Override
    public String toString() { return "ApiListRequest" + toWire(); }

    public static final class Builder {

        public ApiListRequest build() { return new ApiListRequest(this); }
    }
}
