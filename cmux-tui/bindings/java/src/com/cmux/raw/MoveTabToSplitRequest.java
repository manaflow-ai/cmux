// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable move-tab-to-split request. Protocol v12; authority: control. */
public final class MoveTabToSplitRequest implements WireValue {
    private final String edge;
    private final Field<Boolean> keepFocus;
    private final UInt64 pane;
    private final Field<String> paneId;
    private final Field<Double> ratio;
    private final Field<SplitRespawn> respawn;
    /** Atomic split sizing policy applied in the same layout commit (even or halve). */
    private final Field<SplitSizingPolicy> sizing;
    private final UInt64 surface;
    private final Field<String> transaction;

    private MoveTabToSplitRequest(Builder builder) {
        if (!builder.edgeSet) throw new IllegalArgumentException("edge is required");
        this.edge = Wire.nonNull(builder.edge, "edge");
        this.keepFocus = builder.keepFocus;
        if (!builder.paneSet) throw new IllegalArgumentException("pane is required");
        this.pane = Wire.nonNull(builder.pane, "pane");
        this.paneId = builder.paneId;
        this.ratio = builder.ratio;
        this.respawn = builder.respawn;
        this.sizing = builder.sizing;
        if (!builder.surfaceSet) throw new IllegalArgumentException("surface is required");
        this.surface = Wire.nonNull(builder.surface, "surface");
        this.transaction = builder.transaction;
    }

    public static Builder builder() { return new Builder(); }

    public String edge() { return edge; }
    public Field<Boolean> keepFocus() { return keepFocus; }
    public UInt64 pane() { return pane; }
    public Field<String> paneId() { return paneId; }
    public Field<Double> ratio() { return ratio; }
    public Field<SplitRespawn> respawn() { return respawn; }
    public Field<SplitSizingPolicy> sizing() { return sizing; }
    public UInt64 surface() { return surface; }
    public Field<String> transaction() { return transaction; }

    public static MoveTabToSplitRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "MoveTabToSplitRequest");
        Builder builder = builder();
        Object rawEdge = Wire.required(object, "edge");
        builder.edge(Wire.string(rawEdge, "MoveTabToSplitRequest.edge"));
        Object rawKeepFocus = Wire.optional(object, "keep_focus");
        if (!Wire.isMissing(rawKeepFocus)) {
            builder.keepFocus(Wire.bool(rawKeepFocus, "MoveTabToSplitRequest.keep_focus"));
        }
        Object rawPane = Wire.required(object, "pane");
        builder.pane(Wire.uint64(rawPane, "MoveTabToSplitRequest.pane"));
        Object rawPaneId = Wire.optional(object, "pane_id");
        if (!Wire.isMissing(rawPaneId)) {
            builder.paneId(rawPaneId == null ? null : Wire.string(rawPaneId, "MoveTabToSplitRequest.pane_id"));
        }
        Object rawRatio = Wire.optional(object, "ratio");
        if (!Wire.isMissing(rawRatio)) {
            builder.ratio(rawRatio == null ? null : Wire.float64(rawRatio, "MoveTabToSplitRequest.ratio"));
        }
        Object rawRespawn = Wire.optional(object, "respawn");
        if (!Wire.isMissing(rawRespawn)) {
            builder.respawn(rawRespawn == null ? null : SplitRespawn.fromWire(rawRespawn));
        }
        Object rawSizing = Wire.optional(object, "sizing");
        if (!Wire.isMissing(rawSizing)) {
            builder.sizing(rawSizing == null ? null : SplitSizingPolicy.fromWire(rawSizing));
        }
        Object rawSurface = Wire.required(object, "surface");
        builder.surface(Wire.uint64(rawSurface, "MoveTabToSplitRequest.surface"));
        Object rawTransaction = Wire.optional(object, "transaction");
        if (!Wire.isMissing(rawTransaction)) {
            builder.transaction(rawTransaction == null ? null : Wire.string(rawTransaction, "MoveTabToSplitRequest.transaction"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "edge", edge);
        Wire.put(object, "keep_focus", keepFocus);
        Wire.put(object, "pane", pane);
        Wire.put(object, "pane_id", paneId);
        Wire.put(object, "ratio", ratio);
        Wire.put(object, "respawn", respawn);
        Wire.put(object, "sizing", sizing);
        Wire.put(object, "surface", surface);
        Wire.put(object, "transaction", transaction);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof MoveTabToSplitRequest that)) return false;
        return Objects.equals(edge, that.edge) && Objects.equals(keepFocus, that.keepFocus) && Objects.equals(pane, that.pane) && Objects.equals(paneId, that.paneId) && Objects.equals(ratio, that.ratio) && Objects.equals(respawn, that.respawn) && Objects.equals(sizing, that.sizing) && Objects.equals(surface, that.surface) && Objects.equals(transaction, that.transaction);
    }

    @Override
    public int hashCode() { return Objects.hash(edge, keepFocus, pane, paneId, ratio, respawn, sizing, surface, transaction); }

    @Override
    public String toString() { return "MoveTabToSplitRequest" + toWire(); }

    public static final class Builder {
        private String edge;
        private boolean edgeSet;
        private Field<Boolean> keepFocus = Field.omitted();
        private UInt64 pane;
        private boolean paneSet;
        private Field<String> paneId = Field.omitted();
        private Field<Double> ratio = Field.omitted();
        private Field<SplitRespawn> respawn = Field.omitted();
        private Field<SplitSizingPolicy> sizing = Field.omitted();
        private UInt64 surface;
        private boolean surfaceSet;
        private Field<String> transaction = Field.omitted();

        public Builder edge(String value) {
            this.edge = value;
            this.edgeSet = true;
            return this;
        }
        public Builder keepFocus(Boolean value) {
            this.keepFocus = Field.of(value);
            return this;
        }
        public Builder pane(UInt64 value) {
            this.pane = value;
            this.paneSet = true;
            return this;
        }
        public Builder paneId(String value) {
            this.paneId = Field.ofNullable(value);
            return this;
        }
        public Builder ratio(Double value) {
            this.ratio = Field.ofNullable(value);
            return this;
        }
        public Builder respawn(SplitRespawn value) {
            this.respawn = Field.ofNullable(value);
            return this;
        }
        public Builder sizing(SplitSizingPolicy value) {
            this.sizing = Field.ofNullable(value);
            return this;
        }
        public Builder surface(UInt64 value) {
            this.surface = value;
            this.surfaceSet = true;
            return this;
        }
        public Builder transaction(String value) {
            this.transaction = Field.ofNullable(value);
            return this;
        }
        public MoveTabToSplitRequest build() { return new MoveTabToSplitRequest(this); }
    }
}
