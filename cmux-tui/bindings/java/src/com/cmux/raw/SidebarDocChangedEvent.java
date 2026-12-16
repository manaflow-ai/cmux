// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable sidebar-doc-changed event. Protocol v12; streams: subscribe. */
public final class SidebarDocChangedEvent implements WireValue, DeltaStreamEvent, ProtocolEvent, SubscribeEvent {
    private final List<Object> changes;
    private final String previousRevision;
    private final String revision;

    private SidebarDocChangedEvent(Builder builder) {
        if (!builder.changesSet) throw new IllegalArgumentException("changes is required");
        this.changes = List.copyOf(Wire.nonNull(builder.changes, "changes"));
        if (!builder.previousRevisionSet) throw new IllegalArgumentException("previous_revision is required");
        this.previousRevision = Wire.nonNull(builder.previousRevision, "previous_revision");
        if (!builder.revisionSet) throw new IllegalArgumentException("revision is required");
        this.revision = Wire.nonNull(builder.revision, "revision");
    }

    public static Builder builder() { return new Builder(); }

    public List<Object> changes() { return changes; }
    public String previousRevision() { return previousRevision; }
    public String revision() { return revision; }
    @Override public String event() { return "sidebar-doc-changed"; }

    public static SidebarDocChangedEvent fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "SidebarDocChangedEvent");
        Builder builder = builder();
        ProtocolSupport.literal(Wire.required(object, "event"), "sidebar-doc-changed", "SidebarDocChangedEvent.event");
        Object rawChanges = Wire.required(object, "changes");
        builder.changes(Wire.array(rawChanges, "SidebarDocChangedEvent.changes", item -> Wire.immutableJson(item)));
        Object rawPreviousRevision = Wire.required(object, "previous_revision");
        builder.previousRevision(Wire.string(rawPreviousRevision, "SidebarDocChangedEvent.previous_revision"));
        Object rawRevision = Wire.required(object, "revision");
        builder.revision(Wire.string(rawRevision, "SidebarDocChangedEvent.revision"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        object.put("event", "sidebar-doc-changed");
        Wire.put(object, "changes", changes);
        Wire.put(object, "previous_revision", previousRevision);
        Wire.put(object, "revision", revision);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof SidebarDocChangedEvent that)) return false;
        return Objects.equals(changes, that.changes) && Objects.equals(previousRevision, that.previousRevision) && Objects.equals(revision, that.revision);
    }

    @Override
    public int hashCode() { return Objects.hash(changes, previousRevision, revision); }

    @Override
    public String toString() { return "SidebarDocChangedEvent" + toWire(); }

    public static final class Builder {
        private List<Object> changes;
        private boolean changesSet;
        private String previousRevision;
        private boolean previousRevisionSet;
        private String revision;
        private boolean revisionSet;

        public Builder changes(List<Object> value) {
            this.changes = value;
            this.changesSet = true;
            return this;
        }
        public Builder previousRevision(String value) {
            this.previousRevision = value;
            this.previousRevisionSet = true;
            return this;
        }
        public Builder revision(String value) {
            this.revision = value;
            this.revisionSet = true;
            return this;
        }
        public SidebarDocChangedEvent build() { return new SidebarDocChangedEvent(this); }
    }
}
