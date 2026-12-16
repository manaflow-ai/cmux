// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


public final class Tree implements WireValue {
    private final Field<List<Workspace>> changed;
    private final Field<Boolean> delta;
    private final Field<String> epoch;
    private final Field<String> generation;
    /** The sidebar workspace groups. */
    private final Field<List<WorkspaceGroup>> groups;
    private final Field<Boolean> held;
    /** How many lines the connection had written when the tree was read: a later line may carry a change the tree lacks. */
    private final Field<UInt64> linesWrittenBeforeRead;
    private final Field<UInt64> next;
    private final Field<List<UInt64>> order;
    private final Field<String> pageTreeRevision;
    private final Field<UInt64> paneRevision;
    private final Field<String> registryId;
    private final Field<List<UInt64>> removed;
    private final Field<List<List<UInt64>>> renumbered;
    private final Field<String> renumberedH;
    private final Field<UInt64> seq;
    private final Field<Boolean> sinceStale;
    private final Field<String> snapshot;
    private final Field<Boolean> snapshotExpired;
    private final Field<UInt64> terminalRevision;
    private final Field<Boolean> tooLarge;
    private final Field<UInt64> total;
    private final Field<String> treeRevision;
    private final Field<Boolean> unchanged;
    private final Field<UInt64> workspaceRevision;
    private final List<Workspace> workspaces;

    private Tree(Builder builder) {
        this.changed = builder.changed.map(value -> List.copyOf(value));
        this.delta = builder.delta;
        this.epoch = builder.epoch;
        this.generation = builder.generation;
        this.groups = builder.groups.map(value -> List.copyOf(value));
        this.held = builder.held;
        this.linesWrittenBeforeRead = builder.linesWrittenBeforeRead;
        this.next = builder.next;
        this.order = builder.order.map(value -> List.copyOf(value));
        this.pageTreeRevision = builder.pageTreeRevision;
        this.paneRevision = builder.paneRevision;
        this.registryId = builder.registryId;
        this.removed = builder.removed.map(value -> List.copyOf(value));
        this.renumbered = builder.renumbered.map(value -> List.copyOf(value));
        this.renumberedH = builder.renumberedH;
        this.seq = builder.seq;
        this.sinceStale = builder.sinceStale;
        this.snapshot = builder.snapshot;
        this.snapshotExpired = builder.snapshotExpired;
        this.terminalRevision = builder.terminalRevision;
        this.tooLarge = builder.tooLarge;
        this.total = builder.total;
        this.treeRevision = builder.treeRevision;
        this.unchanged = builder.unchanged;
        this.workspaceRevision = builder.workspaceRevision;
        if (!builder.workspacesSet) throw new IllegalArgumentException("workspaces is required");
        this.workspaces = List.copyOf(Wire.nonNull(builder.workspaces, "workspaces"));
    }

    public static Builder builder() { return new Builder(); }

    public Field<List<Workspace>> changed() { return changed; }
    public Field<Boolean> delta() { return delta; }
    public Field<String> epoch() { return epoch; }
    public Field<String> generation() { return generation; }
    public Field<List<WorkspaceGroup>> groups() { return groups; }
    public Field<Boolean> held() { return held; }
    public Field<UInt64> linesWrittenBeforeRead() { return linesWrittenBeforeRead; }
    public Field<UInt64> next() { return next; }
    public Field<List<UInt64>> order() { return order; }
    public Field<String> pageTreeRevision() { return pageTreeRevision; }
    public Field<UInt64> paneRevision() { return paneRevision; }
    public Field<String> registryId() { return registryId; }
    public Field<List<UInt64>> removed() { return removed; }
    public Field<List<List<UInt64>>> renumbered() { return renumbered; }
    public Field<String> renumberedH() { return renumberedH; }
    public Field<UInt64> seq() { return seq; }
    public Field<Boolean> sinceStale() { return sinceStale; }
    public Field<String> snapshot() { return snapshot; }
    public Field<Boolean> snapshotExpired() { return snapshotExpired; }
    public Field<UInt64> terminalRevision() { return terminalRevision; }
    public Field<Boolean> tooLarge() { return tooLarge; }
    public Field<UInt64> total() { return total; }
    public Field<String> treeRevision() { return treeRevision; }
    public Field<Boolean> unchanged() { return unchanged; }
    public Field<UInt64> workspaceRevision() { return workspaceRevision; }
    public List<Workspace> workspaces() { return workspaces; }

    public static Tree fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "Tree");
        Builder builder = builder();
        Object rawChanged = Wire.optional(object, "changed");
        if (!Wire.isMissing(rawChanged)) {
            builder.changed(Wire.array(rawChanged, "Tree.changed", item -> Workspace.fromWire(item)));
        }
        Object rawDelta = Wire.optional(object, "delta");
        if (!Wire.isMissing(rawDelta)) {
            builder.delta(Wire.bool(rawDelta, "Tree.delta"));
        }
        Object rawEpoch = Wire.optional(object, "epoch");
        if (!Wire.isMissing(rawEpoch)) {
            builder.epoch(Wire.string(rawEpoch, "Tree.epoch"));
        }
        Object rawGeneration = Wire.optional(object, "generation");
        if (!Wire.isMissing(rawGeneration)) {
            builder.generation(Wire.string(rawGeneration, "Tree.generation"));
        }
        Object rawGroups = Wire.optional(object, "groups");
        if (!Wire.isMissing(rawGroups)) {
            builder.groups(Wire.array(rawGroups, "Tree.groups", item -> WorkspaceGroup.fromWire(item)));
        }
        Object rawHeld = Wire.optional(object, "held");
        if (!Wire.isMissing(rawHeld)) {
            builder.held(Wire.bool(rawHeld, "Tree.held"));
        }
        Object rawLinesWrittenBeforeRead = Wire.optional(object, "lines_written_before_read");
        if (!Wire.isMissing(rawLinesWrittenBeforeRead)) {
            builder.linesWrittenBeforeRead(Wire.uint64(rawLinesWrittenBeforeRead, "Tree.lines_written_before_read"));
        }
        Object rawNext = Wire.optional(object, "next");
        if (!Wire.isMissing(rawNext)) {
            builder.next(Wire.uint64(rawNext, "Tree.next"));
        }
        Object rawOrder = Wire.optional(object, "order");
        if (!Wire.isMissing(rawOrder)) {
            builder.order(Wire.array(rawOrder, "Tree.order", item -> Wire.uint64(item, "Tree.order item")));
        }
        Object rawPageTreeRevision = Wire.optional(object, "page_tree_revision");
        if (!Wire.isMissing(rawPageTreeRevision)) {
            builder.pageTreeRevision(Wire.string(rawPageTreeRevision, "Tree.page_tree_revision"));
        }
        Object rawPaneRevision = Wire.optional(object, "pane_revision");
        if (!Wire.isMissing(rawPaneRevision)) {
            builder.paneRevision(Wire.uint64(rawPaneRevision, "Tree.pane_revision"));
        }
        Object rawRegistryId = Wire.optional(object, "registry_id");
        if (!Wire.isMissing(rawRegistryId)) {
            builder.registryId(Wire.string(rawRegistryId, "Tree.registry_id"));
        }
        Object rawRemoved = Wire.optional(object, "removed");
        if (!Wire.isMissing(rawRemoved)) {
            builder.removed(Wire.array(rawRemoved, "Tree.removed", item -> Wire.uint64(item, "Tree.removed item")));
        }
        Object rawRenumbered = Wire.optional(object, "renumbered");
        if (!Wire.isMissing(rawRenumbered)) {
            builder.renumbered(Wire.array(rawRenumbered, "Tree.renumbered", item -> Wire.array(item, "Tree.renumbered item", item -> Wire.uint64(item, "Tree.renumbered item item"))));
        }
        Object rawRenumberedH = Wire.optional(object, "renumbered_h");
        if (!Wire.isMissing(rawRenumberedH)) {
            builder.renumberedH(Wire.string(rawRenumberedH, "Tree.renumbered_h"));
        }
        Object rawSeq = Wire.optional(object, "seq");
        if (!Wire.isMissing(rawSeq)) {
            builder.seq(Wire.uint64(rawSeq, "Tree.seq"));
        }
        Object rawSinceStale = Wire.optional(object, "since_stale");
        if (!Wire.isMissing(rawSinceStale)) {
            builder.sinceStale(Wire.bool(rawSinceStale, "Tree.since_stale"));
        }
        Object rawSnapshot = Wire.optional(object, "snapshot");
        if (!Wire.isMissing(rawSnapshot)) {
            builder.snapshot(Wire.string(rawSnapshot, "Tree.snapshot"));
        }
        Object rawSnapshotExpired = Wire.optional(object, "snapshot_expired");
        if (!Wire.isMissing(rawSnapshotExpired)) {
            builder.snapshotExpired(Wire.bool(rawSnapshotExpired, "Tree.snapshot_expired"));
        }
        Object rawTerminalRevision = Wire.optional(object, "terminal_revision");
        if (!Wire.isMissing(rawTerminalRevision)) {
            builder.terminalRevision(Wire.uint64(rawTerminalRevision, "Tree.terminal_revision"));
        }
        Object rawTooLarge = Wire.optional(object, "too_large");
        if (!Wire.isMissing(rawTooLarge)) {
            builder.tooLarge(Wire.bool(rawTooLarge, "Tree.too_large"));
        }
        Object rawTotal = Wire.optional(object, "total");
        if (!Wire.isMissing(rawTotal)) {
            builder.total(Wire.uint64(rawTotal, "Tree.total"));
        }
        Object rawTreeRevision = Wire.optional(object, "tree_revision");
        if (!Wire.isMissing(rawTreeRevision)) {
            builder.treeRevision(Wire.string(rawTreeRevision, "Tree.tree_revision"));
        }
        Object rawUnchanged = Wire.optional(object, "unchanged");
        if (!Wire.isMissing(rawUnchanged)) {
            builder.unchanged(Wire.bool(rawUnchanged, "Tree.unchanged"));
        }
        Object rawWorkspaceRevision = Wire.optional(object, "workspace_revision");
        if (!Wire.isMissing(rawWorkspaceRevision)) {
            builder.workspaceRevision(Wire.uint64(rawWorkspaceRevision, "Tree.workspace_revision"));
        }
        Object rawWorkspaces = Wire.required(object, "workspaces");
        builder.workspaces(Wire.array(rawWorkspaces, "Tree.workspaces", item -> Workspace.fromWire(item)));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "changed", changed);
        Wire.put(object, "delta", delta);
        Wire.put(object, "epoch", epoch);
        Wire.put(object, "generation", generation);
        Wire.put(object, "groups", groups);
        Wire.put(object, "held", held);
        Wire.put(object, "lines_written_before_read", linesWrittenBeforeRead);
        Wire.put(object, "next", next);
        Wire.put(object, "order", order);
        Wire.put(object, "page_tree_revision", pageTreeRevision);
        Wire.put(object, "pane_revision", paneRevision);
        Wire.put(object, "registry_id", registryId);
        Wire.put(object, "removed", removed);
        Wire.put(object, "renumbered", renumbered);
        Wire.put(object, "renumbered_h", renumberedH);
        Wire.put(object, "seq", seq);
        Wire.put(object, "since_stale", sinceStale);
        Wire.put(object, "snapshot", snapshot);
        Wire.put(object, "snapshot_expired", snapshotExpired);
        Wire.put(object, "terminal_revision", terminalRevision);
        Wire.put(object, "too_large", tooLarge);
        Wire.put(object, "total", total);
        Wire.put(object, "tree_revision", treeRevision);
        Wire.put(object, "unchanged", unchanged);
        Wire.put(object, "workspace_revision", workspaceRevision);
        Wire.put(object, "workspaces", workspaces);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof Tree that)) return false;
        return Objects.equals(changed, that.changed) && Objects.equals(delta, that.delta) && Objects.equals(epoch, that.epoch) && Objects.equals(generation, that.generation) && Objects.equals(groups, that.groups) && Objects.equals(held, that.held) && Objects.equals(linesWrittenBeforeRead, that.linesWrittenBeforeRead) && Objects.equals(next, that.next) && Objects.equals(order, that.order) && Objects.equals(pageTreeRevision, that.pageTreeRevision) && Objects.equals(paneRevision, that.paneRevision) && Objects.equals(registryId, that.registryId) && Objects.equals(removed, that.removed) && Objects.equals(renumbered, that.renumbered) && Objects.equals(renumberedH, that.renumberedH) && Objects.equals(seq, that.seq) && Objects.equals(sinceStale, that.sinceStale) && Objects.equals(snapshot, that.snapshot) && Objects.equals(snapshotExpired, that.snapshotExpired) && Objects.equals(terminalRevision, that.terminalRevision) && Objects.equals(tooLarge, that.tooLarge) && Objects.equals(total, that.total) && Objects.equals(treeRevision, that.treeRevision) && Objects.equals(unchanged, that.unchanged) && Objects.equals(workspaceRevision, that.workspaceRevision) && Objects.equals(workspaces, that.workspaces);
    }

    @Override
    public int hashCode() { return Objects.hash(changed, delta, epoch, generation, groups, held, linesWrittenBeforeRead, next, order, pageTreeRevision, paneRevision, registryId, removed, renumbered, renumberedH, seq, sinceStale, snapshot, snapshotExpired, terminalRevision, tooLarge, total, treeRevision, unchanged, workspaceRevision, workspaces); }

    @Override
    public String toString() { return "Tree" + toWire(); }

    public static final class Builder {
        private Field<List<Workspace>> changed = Field.omitted();
        private Field<Boolean> delta = Field.omitted();
        private Field<String> epoch = Field.omitted();
        private Field<String> generation = Field.omitted();
        private Field<List<WorkspaceGroup>> groups = Field.omitted();
        private Field<Boolean> held = Field.omitted();
        private Field<UInt64> linesWrittenBeforeRead = Field.omitted();
        private Field<UInt64> next = Field.omitted();
        private Field<List<UInt64>> order = Field.omitted();
        private Field<String> pageTreeRevision = Field.omitted();
        private Field<UInt64> paneRevision = Field.omitted();
        private Field<String> registryId = Field.omitted();
        private Field<List<UInt64>> removed = Field.omitted();
        private Field<List<List<UInt64>>> renumbered = Field.omitted();
        private Field<String> renumberedH = Field.omitted();
        private Field<UInt64> seq = Field.omitted();
        private Field<Boolean> sinceStale = Field.omitted();
        private Field<String> snapshot = Field.omitted();
        private Field<Boolean> snapshotExpired = Field.omitted();
        private Field<UInt64> terminalRevision = Field.omitted();
        private Field<Boolean> tooLarge = Field.omitted();
        private Field<UInt64> total = Field.omitted();
        private Field<String> treeRevision = Field.omitted();
        private Field<Boolean> unchanged = Field.omitted();
        private Field<UInt64> workspaceRevision = Field.omitted();
        private List<Workspace> workspaces;
        private boolean workspacesSet;

        public Builder changed(List<Workspace> value) {
            this.changed = Field.of(value);
            return this;
        }
        public Builder delta(Boolean value) {
            this.delta = Field.of(value);
            return this;
        }
        public Builder epoch(String value) {
            this.epoch = Field.of(value);
            return this;
        }
        public Builder generation(String value) {
            this.generation = Field.of(value);
            return this;
        }
        public Builder groups(List<WorkspaceGroup> value) {
            this.groups = Field.of(value);
            return this;
        }
        public Builder held(Boolean value) {
            this.held = Field.of(value);
            return this;
        }
        public Builder linesWrittenBeforeRead(UInt64 value) {
            this.linesWrittenBeforeRead = Field.of(value);
            return this;
        }
        public Builder next(UInt64 value) {
            this.next = Field.of(value);
            return this;
        }
        public Builder order(List<UInt64> value) {
            this.order = Field.of(value);
            return this;
        }
        public Builder pageTreeRevision(String value) {
            this.pageTreeRevision = Field.of(value);
            return this;
        }
        public Builder paneRevision(UInt64 value) {
            this.paneRevision = Field.of(value);
            return this;
        }
        public Builder registryId(String value) {
            this.registryId = Field.of(value);
            return this;
        }
        public Builder removed(List<UInt64> value) {
            this.removed = Field.of(value);
            return this;
        }
        public Builder renumbered(List<List<UInt64>> value) {
            this.renumbered = Field.of(value);
            return this;
        }
        public Builder renumberedH(String value) {
            this.renumberedH = Field.of(value);
            return this;
        }
        public Builder seq(UInt64 value) {
            this.seq = Field.of(value);
            return this;
        }
        public Builder sinceStale(Boolean value) {
            this.sinceStale = Field.of(value);
            return this;
        }
        public Builder snapshot(String value) {
            this.snapshot = Field.of(value);
            return this;
        }
        public Builder snapshotExpired(Boolean value) {
            this.snapshotExpired = Field.of(value);
            return this;
        }
        public Builder terminalRevision(UInt64 value) {
            this.terminalRevision = Field.of(value);
            return this;
        }
        public Builder tooLarge(Boolean value) {
            this.tooLarge = Field.of(value);
            return this;
        }
        public Builder total(UInt64 value) {
            this.total = Field.of(value);
            return this;
        }
        public Builder treeRevision(String value) {
            this.treeRevision = Field.of(value);
            return this;
        }
        public Builder unchanged(Boolean value) {
            this.unchanged = Field.of(value);
            return this;
        }
        public Builder workspaceRevision(UInt64 value) {
            this.workspaceRevision = Field.of(value);
            return this;
        }
        public Builder workspaces(List<Workspace> value) {
            this.workspaces = value;
            this.workspacesSet = true;
            return this;
        }
        public Tree build() { return new Tree(this); }
    }
}
