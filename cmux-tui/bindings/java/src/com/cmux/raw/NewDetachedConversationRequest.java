// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable new-detached-conversation request. Protocol v12; authority: control. */
public final class NewDetachedConversationRequest implements WireValue {
    /** The agent the chat runs, as agent-session-start takes it. */
    private final Field<String> harness;

    private NewDetachedConversationRequest(Builder builder) {
        this.harness = builder.harness;
    }

    public static Builder builder() { return new Builder(); }

    public Field<String> harness() { return harness; }

    public static NewDetachedConversationRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "NewDetachedConversationRequest");
        Builder builder = builder();
        Object rawHarness = Wire.optional(object, "harness");
        if (!Wire.isMissing(rawHarness)) {
            builder.harness(rawHarness == null ? null : Wire.string(rawHarness, "NewDetachedConversationRequest.harness"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "harness", harness);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof NewDetachedConversationRequest that)) return false;
        return Objects.equals(harness, that.harness);
    }

    @Override
    public int hashCode() { return Objects.hash(harness); }

    @Override
    public String toString() { return "NewDetachedConversationRequest" + toWire(); }

    public static final class Builder {
        private Field<String> harness = Field.omitted();

        public Builder harness(String value) {
            this.harness = Field.ofNullable(value);
            return this;
        }
        public NewDetachedConversationRequest build() { return new NewDetachedConversationRequest(this); }
    }
}
