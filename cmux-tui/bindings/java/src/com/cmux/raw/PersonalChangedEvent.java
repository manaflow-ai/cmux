// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable personal-changed event. Protocol v12; streams: subscribe. */
public final class PersonalChangedEvent implements WireValue, DeltaStreamEvent, ProtocolEvent, SubscribeEvent {
    private final UInt64 personalRevision;
    private final Field<Object> pins;
    private final Field<UInt64> previousRevision;
    private final Field<Object> workspaces;

    private PersonalChangedEvent(Builder builder) {
        if (!builder.personalRevisionSet) throw new IllegalArgumentException("personal_revision is required");
        this.personalRevision = Wire.nonNull(builder.personalRevision, "personal_revision");
        this.pins = builder.pins.map(value -> Wire.immutableJson(value));
        this.previousRevision = builder.previousRevision;
        this.workspaces = builder.workspaces.map(value -> Wire.immutableJson(value));
    }

    public static Builder builder() { return new Builder(); }

    public UInt64 personalRevision() { return personalRevision; }
    public Field<Object> pins() { return pins; }
    public Field<UInt64> previousRevision() { return previousRevision; }
    public Field<Object> workspaces() { return workspaces; }
    @Override public String event() { return "personal-changed"; }

    public static PersonalChangedEvent fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "PersonalChangedEvent");
        Builder builder = builder();
        ProtocolSupport.literal(Wire.required(object, "event"), "personal-changed", "PersonalChangedEvent.event");
        Object rawPersonalRevision = Wire.required(object, "personal_revision");
        builder.personalRevision(Wire.uint64(rawPersonalRevision, "PersonalChangedEvent.personal_revision"));
        Object rawPins = Wire.optional(object, "pins");
        if (!Wire.isMissing(rawPins)) {
            builder.pins(Wire.immutableJson(ProtocolSupport.nonNull(rawPins, "PersonalChangedEvent.pins")));
        }
        Object rawPreviousRevision = Wire.optional(object, "previous_revision");
        if (!Wire.isMissing(rawPreviousRevision)) {
            builder.previousRevision(Wire.uint64(rawPreviousRevision, "PersonalChangedEvent.previous_revision"));
        }
        Object rawWorkspaces = Wire.optional(object, "workspaces");
        if (!Wire.isMissing(rawWorkspaces)) {
            builder.workspaces(Wire.immutableJson(ProtocolSupport.nonNull(rawWorkspaces, "PersonalChangedEvent.workspaces")));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        object.put("event", "personal-changed");
        Wire.put(object, "personal_revision", personalRevision);
        Wire.put(object, "pins", pins);
        Wire.put(object, "previous_revision", previousRevision);
        Wire.put(object, "workspaces", workspaces);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof PersonalChangedEvent that)) return false;
        return Objects.equals(personalRevision, that.personalRevision) && Objects.equals(pins, that.pins) && Objects.equals(previousRevision, that.previousRevision) && Objects.equals(workspaces, that.workspaces);
    }

    @Override
    public int hashCode() { return Objects.hash(personalRevision, pins, previousRevision, workspaces); }

    @Override
    public String toString() { return "PersonalChangedEvent" + toWire(); }

    public static final class Builder {
        private UInt64 personalRevision;
        private boolean personalRevisionSet;
        private Field<Object> pins = Field.omitted();
        private Field<UInt64> previousRevision = Field.omitted();
        private Field<Object> workspaces = Field.omitted();

        public Builder personalRevision(UInt64 value) {
            this.personalRevision = value;
            this.personalRevisionSet = true;
            return this;
        }
        public Builder pins(Object value) {
            this.pins = Field.of(value);
            return this;
        }
        public Builder previousRevision(UInt64 value) {
            this.previousRevision = Field.of(value);
            return this;
        }
        public Builder workspaces(Object value) {
            this.workspaces = Field.of(value);
            return this;
        }
        public PersonalChangedEvent build() { return new PersonalChangedEvent(this); }
    }
}
