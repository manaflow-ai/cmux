// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable api-describe request. Protocol v12; authority: control. */
public final class ApiDescribeRequest implements WireValue {
    private final String method;

    private ApiDescribeRequest(Builder builder) {
        if (!builder.methodSet) throw new IllegalArgumentException("method is required");
        this.method = Wire.nonNull(builder.method, "method");
    }

    public static Builder builder() { return new Builder(); }

    public String method() { return method; }

    public static ApiDescribeRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ApiDescribeRequest");
        Builder builder = builder();
        Object rawMethod = Wire.required(object, "method");
        builder.method(Wire.string(rawMethod, "ApiDescribeRequest.method"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "method", method);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ApiDescribeRequest that)) return false;
        return Objects.equals(method, that.method);
    }

    @Override
    public int hashCode() { return Objects.hash(method); }

    @Override
    public String toString() { return "ApiDescribeRequest" + toWire(); }

    public static final class Builder {
        private String method;
        private boolean methodSet;

        public Builder method(String value) {
            this.method = value;
            this.methodSet = true;
            return this;
        }
        public ApiDescribeRequest build() { return new ApiDescribeRequest(this); }
    }
}
