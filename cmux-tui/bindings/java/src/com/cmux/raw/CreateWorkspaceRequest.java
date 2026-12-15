// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable create-workspace request. Protocol v7; authority: control. */
public final class CreateWorkspaceRequest implements WireValue {
    private final Field<String> expectedGeneration;
    private final Field<UInt64> expectedRevision;
    /** The workspace's first tab, made in the same request: {kind: "browser"} with the fields of new-frontend-browser-tab except pane, workspace, split and after. A first tab that cannot be made takes the workspace back; a replayed create replays a keyed tab and makes no second unkeyed one. The reply's first_tab is new-frontend-browser-tab's reply. */
    private final Field<WorkspaceFirstTab> firstTab;
    private final Field<String> key;
    private final Field<String> mutationId;
    private final Field<String> name;
    /** user: name is exactly what the caller asked for (agents chat new --name), pinned like a rename at name_revision 1 so no automatic name or chat title replaces it. Absent or auto: a starting name the automatic namer may replace. */
    private final Field<NameSource> nameSource;
    private final Field<String> origin;
    /** Where the new workspace goes, as its client knows it at the press: the workspace its window shows (current) and the person's setting (placement). The daemon places the workspace once by them and does not read its own active workspace: top is first in current's group (below the group's pinned members), else first at the top level below a leading Home; after_current is right after current, in its group; bottom is the end of current's group, else after the last loose workspace. Absent: the daemon's active workspace and setting, as before. A client that sends it sends no move after the create. */
    private final Field<WorkspaceCreatePlace> place;

    private CreateWorkspaceRequest(Builder builder) {
        this.expectedGeneration = builder.expectedGeneration;
        this.expectedRevision = builder.expectedRevision;
        this.firstTab = builder.firstTab;
        this.key = builder.key;
        this.mutationId = builder.mutationId;
        this.name = builder.name;
        this.nameSource = builder.nameSource;
        this.origin = builder.origin;
        this.place = builder.place;
    }

    public static Builder builder() { return new Builder(); }

    public Field<String> expectedGeneration() { return expectedGeneration; }
    public Field<UInt64> expectedRevision() { return expectedRevision; }
    public Field<WorkspaceFirstTab> firstTab() { return firstTab; }
    public Field<String> key() { return key; }
    public Field<String> mutationId() { return mutationId; }
    public Field<String> name() { return name; }
    public Field<NameSource> nameSource() { return nameSource; }
    public Field<String> origin() { return origin; }
    public Field<WorkspaceCreatePlace> place() { return place; }

    public static CreateWorkspaceRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "CreateWorkspaceRequest");
        Builder builder = builder();
        Object rawExpectedGeneration = Wire.optional(object, "expected_generation");
        if (!Wire.isMissing(rawExpectedGeneration)) {
            builder.expectedGeneration(rawExpectedGeneration == null ? null : Wire.string(rawExpectedGeneration, "CreateWorkspaceRequest.expected_generation"));
        }
        Object rawExpectedRevision = Wire.optional(object, "expected_revision", "expected_terminal_revision");
        if (!Wire.isMissing(rawExpectedRevision)) {
            builder.expectedRevision(rawExpectedRevision == null ? null : Wire.uint64(rawExpectedRevision, "CreateWorkspaceRequest.expected_revision"));
        }
        Object rawFirstTab = Wire.optional(object, "first_tab");
        if (!Wire.isMissing(rawFirstTab)) {
            builder.firstTab(rawFirstTab == null ? null : WorkspaceFirstTab.fromWire(rawFirstTab));
        }
        Object rawKey = Wire.optional(object, "key");
        if (!Wire.isMissing(rawKey)) {
            builder.key(rawKey == null ? null : Wire.string(rawKey, "CreateWorkspaceRequest.key"));
        }
        Object rawMutationId = Wire.optional(object, "mutation_id");
        if (!Wire.isMissing(rawMutationId)) {
            builder.mutationId(rawMutationId == null ? null : Wire.string(rawMutationId, "CreateWorkspaceRequest.mutation_id"));
        }
        Object rawName = Wire.optional(object, "name");
        if (!Wire.isMissing(rawName)) {
            builder.name(rawName == null ? null : Wire.string(rawName, "CreateWorkspaceRequest.name"));
        }
        Object rawNameSource = Wire.optional(object, "name_source");
        if (!Wire.isMissing(rawNameSource)) {
            builder.nameSource(rawNameSource == null ? null : NameSource.fromWire(rawNameSource));
        }
        Object rawOrigin = Wire.optional(object, "origin");
        if (!Wire.isMissing(rawOrigin)) {
            builder.origin(rawOrigin == null ? null : Wire.string(rawOrigin, "CreateWorkspaceRequest.origin"));
        }
        Object rawPlace = Wire.optional(object, "place");
        if (!Wire.isMissing(rawPlace)) {
            builder.place(rawPlace == null ? null : WorkspaceCreatePlace.fromWire(rawPlace));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "expected_generation", expectedGeneration);
        Wire.put(object, "expected_revision", expectedRevision);
        Wire.put(object, "first_tab", firstTab);
        Wire.put(object, "key", key);
        Wire.put(object, "mutation_id", mutationId);
        Wire.put(object, "name", name);
        Wire.put(object, "name_source", nameSource);
        Wire.put(object, "origin", origin);
        Wire.put(object, "place", place);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof CreateWorkspaceRequest that)) return false;
        return Objects.equals(expectedGeneration, that.expectedGeneration) && Objects.equals(expectedRevision, that.expectedRevision) && Objects.equals(firstTab, that.firstTab) && Objects.equals(key, that.key) && Objects.equals(mutationId, that.mutationId) && Objects.equals(name, that.name) && Objects.equals(nameSource, that.nameSource) && Objects.equals(origin, that.origin) && Objects.equals(place, that.place);
    }

    @Override
    public int hashCode() { return Objects.hash(expectedGeneration, expectedRevision, firstTab, key, mutationId, name, nameSource, origin, place); }

    @Override
    public String toString() { return "CreateWorkspaceRequest" + toWire(); }

    public static final class Builder {
        private Field<String> expectedGeneration = Field.omitted();
        private Field<UInt64> expectedRevision = Field.omitted();
        private Field<WorkspaceFirstTab> firstTab = Field.omitted();
        private Field<String> key = Field.omitted();
        private Field<String> mutationId = Field.omitted();
        private Field<String> name = Field.omitted();
        private Field<NameSource> nameSource = Field.omitted();
        private Field<String> origin = Field.omitted();
        private Field<WorkspaceCreatePlace> place = Field.omitted();

        public Builder expectedGeneration(String value) {
            this.expectedGeneration = Field.ofNullable(value);
            return this;
        }
        public Builder expectedRevision(UInt64 value) {
            this.expectedRevision = Field.ofNullable(value);
            return this;
        }
        public Builder firstTab(WorkspaceFirstTab value) {
            this.firstTab = Field.ofNullable(value);
            return this;
        }
        public Builder key(String value) {
            this.key = Field.ofNullable(value);
            return this;
        }
        public Builder mutationId(String value) {
            this.mutationId = Field.ofNullable(value);
            return this;
        }
        public Builder name(String value) {
            this.name = Field.ofNullable(value);
            return this;
        }
        public Builder nameSource(NameSource value) {
            this.nameSource = Field.ofNullable(value);
            return this;
        }
        public Builder origin(String value) {
            this.origin = Field.ofNullable(value);
            return this;
        }
        public Builder place(WorkspaceCreatePlace value) {
            this.place = Field.ofNullable(value);
            return this;
        }
        public CreateWorkspaceRequest build() { return new CreateWorkspaceRequest(this); }
    }
}
