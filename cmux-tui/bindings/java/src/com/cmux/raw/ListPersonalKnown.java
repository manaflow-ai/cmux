// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


public final class ListPersonalKnown implements WireValue {
    private final Field<UInt64> personalRevision;
    private final Field<String> registryId;

    private ListPersonalKnown(Builder builder) {
        this.personalRevision = builder.personalRevision;
        this.registryId = builder.registryId;
    }

    public static Builder builder() { return new Builder(); }

    public Field<UInt64> personalRevision() { return personalRevision; }
    public Field<String> registryId() { return registryId; }

    public static ListPersonalKnown fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ListPersonalKnown");
        Builder builder = builder();
        Object rawPersonalRevision = Wire.optional(object, "personal_revision");
        if (!Wire.isMissing(rawPersonalRevision)) {
            builder.personalRevision(rawPersonalRevision == null ? null : Wire.uint64(rawPersonalRevision, "ListPersonalKnown.personal_revision"));
        }
        Object rawRegistryId = Wire.optional(object, "registry_id");
        if (!Wire.isMissing(rawRegistryId)) {
            builder.registryId(rawRegistryId == null ? null : Wire.string(rawRegistryId, "ListPersonalKnown.registry_id"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "personal_revision", personalRevision);
        Wire.put(object, "registry_id", registryId);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ListPersonalKnown that)) return false;
        return Objects.equals(personalRevision, that.personalRevision) && Objects.equals(registryId, that.registryId);
    }

    @Override
    public int hashCode() { return Objects.hash(personalRevision, registryId); }

    @Override
    public String toString() { return "ListPersonalKnown" + toWire(); }

    public static final class Builder {
        private Field<UInt64> personalRevision = Field.omitted();
        private Field<String> registryId = Field.omitted();

        public Builder personalRevision(UInt64 value) {
            this.personalRevision = Field.ofNullable(value);
            return this;
        }
        public Builder registryId(String value) {
            this.registryId = Field.ofNullable(value);
            return this;
        }
        public ListPersonalKnown build() { return new ListPersonalKnown(this); }
    }
}
