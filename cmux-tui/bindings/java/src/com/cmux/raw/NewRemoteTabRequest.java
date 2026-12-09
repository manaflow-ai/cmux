// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable new-remote-tab request. Protocol v12; authority: control. */
public final class NewRemoteTabRequest implements WireValue {
    private final Field<Integer> cols;
    /** What the tab references on that session: a terminal (by its host id) or a detached conversation (detached-conversations-v1). */
    private final NewRemoteTabRequestKind kind;
    private final Field<UInt64> pane;
    private final Field<Integer> rows;
    private final String sessionId;
    private final String sessionName;
    /** With pane: the tab goes in a new pane on that side of pane, in one pane.split commit whose one pane-added delta holds the pane with the tab; pane never lists it. */
    private final Field<ConversationTabSplit> split;
    private final Field<String> title;

    private NewRemoteTabRequest(Builder builder) {
        this.cols = builder.cols;
        if (!builder.kindSet) throw new IllegalArgumentException("kind is required");
        this.kind = Wire.nonNull(builder.kind, "kind");
        this.pane = builder.pane;
        this.rows = builder.rows;
        if (!builder.sessionIdSet) throw new IllegalArgumentException("session_id is required");
        this.sessionId = Wire.nonNull(builder.sessionId, "session_id");
        if (!builder.sessionNameSet) throw new IllegalArgumentException("session_name is required");
        this.sessionName = Wire.nonNull(builder.sessionName, "session_name");
        this.split = builder.split;
        this.title = builder.title;
    }

    public static Builder builder() { return new Builder(); }

    public Field<Integer> cols() { return cols; }
    public NewRemoteTabRequestKind kind() { return kind; }
    public Field<UInt64> pane() { return pane; }
    public Field<Integer> rows() { return rows; }
    public String sessionId() { return sessionId; }
    public String sessionName() { return sessionName; }
    public Field<ConversationTabSplit> split() { return split; }
    public Field<String> title() { return title; }

    public static NewRemoteTabRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "NewRemoteTabRequest");
        Builder builder = builder();
        Object rawCols = Wire.optional(object, "cols");
        if (!Wire.isMissing(rawCols)) {
            builder.cols(rawCols == null ? null : Wire.uint16(rawCols, "NewRemoteTabRequest.cols"));
        }
        Object rawKind = Wire.required(object, "kind");
        builder.kind(NewRemoteTabRequestKind.fromWire(rawKind));
        Object rawPane = Wire.optional(object, "pane");
        if (!Wire.isMissing(rawPane)) {
            builder.pane(rawPane == null ? null : Wire.uint64(rawPane, "NewRemoteTabRequest.pane"));
        }
        Object rawRows = Wire.optional(object, "rows");
        if (!Wire.isMissing(rawRows)) {
            builder.rows(rawRows == null ? null : Wire.uint16(rawRows, "NewRemoteTabRequest.rows"));
        }
        Object rawSessionId = Wire.required(object, "session_id");
        builder.sessionId(Wire.string(rawSessionId, "NewRemoteTabRequest.session_id"));
        Object rawSessionName = Wire.required(object, "session_name");
        builder.sessionName(Wire.string(rawSessionName, "NewRemoteTabRequest.session_name"));
        Object rawSplit = Wire.optional(object, "split");
        if (!Wire.isMissing(rawSplit)) {
            builder.split(rawSplit == null ? null : ConversationTabSplit.fromWire(rawSplit));
        }
        Object rawTitle = Wire.optional(object, "title");
        if (!Wire.isMissing(rawTitle)) {
            builder.title(rawTitle == null ? null : Wire.string(rawTitle, "NewRemoteTabRequest.title"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "cols", cols);
        Wire.put(object, "kind", kind);
        Wire.put(object, "pane", pane);
        Wire.put(object, "rows", rows);
        Wire.put(object, "session_id", sessionId);
        Wire.put(object, "session_name", sessionName);
        Wire.put(object, "split", split);
        Wire.put(object, "title", title);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof NewRemoteTabRequest that)) return false;
        return Objects.equals(cols, that.cols) && Objects.equals(kind, that.kind) && Objects.equals(pane, that.pane) && Objects.equals(rows, that.rows) && Objects.equals(sessionId, that.sessionId) && Objects.equals(sessionName, that.sessionName) && Objects.equals(split, that.split) && Objects.equals(title, that.title);
    }

    @Override
    public int hashCode() { return Objects.hash(cols, kind, pane, rows, sessionId, sessionName, split, title); }

    @Override
    public String toString() { return "NewRemoteTabRequest" + toWire(); }

    public static final class Builder {
        private Field<Integer> cols = Field.omitted();
        private NewRemoteTabRequestKind kind;
        private boolean kindSet;
        private Field<UInt64> pane = Field.omitted();
        private Field<Integer> rows = Field.omitted();
        private String sessionId;
        private boolean sessionIdSet;
        private String sessionName;
        private boolean sessionNameSet;
        private Field<ConversationTabSplit> split = Field.omitted();
        private Field<String> title = Field.omitted();

        public Builder cols(Integer value) {
            this.cols = Field.ofNullable(value);
            return this;
        }
        public Builder kind(NewRemoteTabRequestKind value) {
            this.kind = value;
            this.kindSet = true;
            return this;
        }
        public Builder pane(UInt64 value) {
            this.pane = Field.ofNullable(value);
            return this;
        }
        public Builder rows(Integer value) {
            this.rows = Field.ofNullable(value);
            return this;
        }
        public Builder sessionId(String value) {
            this.sessionId = value;
            this.sessionIdSet = true;
            return this;
        }
        public Builder sessionName(String value) {
            this.sessionName = value;
            this.sessionNameSet = true;
            return this;
        }
        public Builder split(ConversationTabSplit value) {
            this.split = Field.ofNullable(value);
            return this;
        }
        public Builder title(String value) {
            this.title = Field.ofNullable(value);
            return this;
        }
        public NewRemoteTabRequest build() { return new NewRemoteTabRequest(this); }
    }
}
