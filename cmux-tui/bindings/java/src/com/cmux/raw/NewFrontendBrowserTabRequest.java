// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable new-frontend-browser-tab request. Protocol v12; authority: control. */
public final class NewFrontendBrowserTabRequest implements WireValue {
    private final Field<Boolean> activate;
    private final Field<UInt64> after;
    private final Field<Integer> cols;
    private final String engine;
    private final Field<String> faviconUrl;
    private final Field<String> idempotencyKey;
    /** The Cloud machine the tab shows (RFD 0089), listed back as the tab's extra.machine, so a phone forwards its localhost pages through that machine. */
    private final Field<String> machine;
    private final Field<String> owner;
    private final Field<UInt64> pane;
    /** Where the tab goes in the strip of pane; it wins over after. Needs pane; refused with workspace or split. */
    private final Field<TabPlace> place;
    private final Field<String> profileId;
    private final Field<Integer> rows;
    /** With pane: the tab goes in a new pane on that side of pane, in one pane.split commit whose one pane-added delta holds the pane with the tab; pane never lists it. Refused with after. */
    private final Field<ConversationTabSplit> split;
    private final Field<String> title;
    /** Name of this creation (1 to 128 printable ASCII): the tab-added delta of the tab and the result carry it, and a later create request of this connection names the creation by it in place.after_creation. Refused with workspace or split. */
    private final Field<String> transaction;
    private final String url;
    /** Instead of pane: the tab goes in this workspace's active pane, or is the first tab of an empty workspace (no terminal is made for it to replace). Refused with split. */
    private final Field<UInt64> workspace;

    private NewFrontendBrowserTabRequest(Builder builder) {
        this.activate = builder.activate;
        this.after = builder.after;
        this.cols = builder.cols;
        if (!builder.engineSet) throw new IllegalArgumentException("engine is required");
        this.engine = Wire.nonNull(builder.engine, "engine");
        this.faviconUrl = builder.faviconUrl;
        this.idempotencyKey = builder.idempotencyKey;
        this.machine = builder.machine;
        this.owner = builder.owner;
        this.pane = builder.pane;
        this.place = builder.place;
        this.profileId = builder.profileId;
        this.rows = builder.rows;
        this.split = builder.split;
        this.title = builder.title;
        this.transaction = builder.transaction;
        if (!builder.urlSet) throw new IllegalArgumentException("url is required");
        this.url = Wire.nonNull(builder.url, "url");
        this.workspace = builder.workspace;
    }

    public static Builder builder() { return new Builder(); }

    public Field<Boolean> activate() { return activate; }
    public Field<UInt64> after() { return after; }
    public Field<Integer> cols() { return cols; }
    public String engine() { return engine; }
    public Field<String> faviconUrl() { return faviconUrl; }
    public Field<String> idempotencyKey() { return idempotencyKey; }
    public Field<String> machine() { return machine; }
    public Field<String> owner() { return owner; }
    public Field<UInt64> pane() { return pane; }
    public Field<TabPlace> place() { return place; }
    public Field<String> profileId() { return profileId; }
    public Field<Integer> rows() { return rows; }
    public Field<ConversationTabSplit> split() { return split; }
    public Field<String> title() { return title; }
    public Field<String> transaction() { return transaction; }
    public String url() { return url; }
    public Field<UInt64> workspace() { return workspace; }

    public static NewFrontendBrowserTabRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "NewFrontendBrowserTabRequest");
        Builder builder = builder();
        Object rawActivate = Wire.optional(object, "activate");
        if (!Wire.isMissing(rawActivate)) {
            builder.activate(Wire.bool(rawActivate, "NewFrontendBrowserTabRequest.activate"));
        }
        Object rawAfter = Wire.optional(object, "after");
        if (!Wire.isMissing(rawAfter)) {
            builder.after(rawAfter == null ? null : Wire.uint64(rawAfter, "NewFrontendBrowserTabRequest.after"));
        }
        Object rawCols = Wire.optional(object, "cols");
        if (!Wire.isMissing(rawCols)) {
            builder.cols(rawCols == null ? null : Wire.uint16(rawCols, "NewFrontendBrowserTabRequest.cols"));
        }
        Object rawEngine = Wire.required(object, "engine");
        builder.engine(Wire.string(rawEngine, "NewFrontendBrowserTabRequest.engine"));
        Object rawFaviconUrl = Wire.optional(object, "favicon_url");
        if (!Wire.isMissing(rawFaviconUrl)) {
            builder.faviconUrl(rawFaviconUrl == null ? null : Wire.string(rawFaviconUrl, "NewFrontendBrowserTabRequest.favicon_url"));
        }
        Object rawIdempotencyKey = Wire.optional(object, "idempotency_key");
        if (!Wire.isMissing(rawIdempotencyKey)) {
            builder.idempotencyKey(rawIdempotencyKey == null ? null : Wire.string(rawIdempotencyKey, "NewFrontendBrowserTabRequest.idempotency_key"));
        }
        Object rawMachine = Wire.optional(object, "machine");
        if (!Wire.isMissing(rawMachine)) {
            builder.machine(rawMachine == null ? null : Wire.string(rawMachine, "NewFrontendBrowserTabRequest.machine"));
        }
        Object rawOwner = Wire.optional(object, "owner");
        if (!Wire.isMissing(rawOwner)) {
            builder.owner(rawOwner == null ? null : Wire.string(rawOwner, "NewFrontendBrowserTabRequest.owner"));
        }
        Object rawPane = Wire.optional(object, "pane");
        if (!Wire.isMissing(rawPane)) {
            builder.pane(rawPane == null ? null : Wire.uint64(rawPane, "NewFrontendBrowserTabRequest.pane"));
        }
        Object rawPlace = Wire.optional(object, "place");
        if (!Wire.isMissing(rawPlace)) {
            builder.place(rawPlace == null ? null : TabPlace.fromWire(rawPlace));
        }
        Object rawProfileId = Wire.optional(object, "profile_id");
        if (!Wire.isMissing(rawProfileId)) {
            builder.profileId(rawProfileId == null ? null : Wire.string(rawProfileId, "NewFrontendBrowserTabRequest.profile_id"));
        }
        Object rawRows = Wire.optional(object, "rows");
        if (!Wire.isMissing(rawRows)) {
            builder.rows(rawRows == null ? null : Wire.uint16(rawRows, "NewFrontendBrowserTabRequest.rows"));
        }
        Object rawSplit = Wire.optional(object, "split");
        if (!Wire.isMissing(rawSplit)) {
            builder.split(rawSplit == null ? null : ConversationTabSplit.fromWire(rawSplit));
        }
        Object rawTitle = Wire.optional(object, "title");
        if (!Wire.isMissing(rawTitle)) {
            builder.title(rawTitle == null ? null : Wire.string(rawTitle, "NewFrontendBrowserTabRequest.title"));
        }
        Object rawTransaction = Wire.optional(object, "transaction");
        if (!Wire.isMissing(rawTransaction)) {
            builder.transaction(rawTransaction == null ? null : Wire.string(rawTransaction, "NewFrontendBrowserTabRequest.transaction"));
        }
        Object rawUrl = Wire.required(object, "url");
        builder.url(Wire.string(rawUrl, "NewFrontendBrowserTabRequest.url"));
        Object rawWorkspace = Wire.optional(object, "workspace");
        if (!Wire.isMissing(rawWorkspace)) {
            builder.workspace(rawWorkspace == null ? null : Wire.uint64(rawWorkspace, "NewFrontendBrowserTabRequest.workspace"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "activate", activate);
        Wire.put(object, "after", after);
        Wire.put(object, "cols", cols);
        Wire.put(object, "engine", engine);
        Wire.put(object, "favicon_url", faviconUrl);
        Wire.put(object, "idempotency_key", idempotencyKey);
        Wire.put(object, "machine", machine);
        Wire.put(object, "owner", owner);
        Wire.put(object, "pane", pane);
        Wire.put(object, "place", place);
        Wire.put(object, "profile_id", profileId);
        Wire.put(object, "rows", rows);
        Wire.put(object, "split", split);
        Wire.put(object, "title", title);
        Wire.put(object, "transaction", transaction);
        Wire.put(object, "url", url);
        Wire.put(object, "workspace", workspace);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof NewFrontendBrowserTabRequest that)) return false;
        return Objects.equals(activate, that.activate) && Objects.equals(after, that.after) && Objects.equals(cols, that.cols) && Objects.equals(engine, that.engine) && Objects.equals(faviconUrl, that.faviconUrl) && Objects.equals(idempotencyKey, that.idempotencyKey) && Objects.equals(machine, that.machine) && Objects.equals(owner, that.owner) && Objects.equals(pane, that.pane) && Objects.equals(place, that.place) && Objects.equals(profileId, that.profileId) && Objects.equals(rows, that.rows) && Objects.equals(split, that.split) && Objects.equals(title, that.title) && Objects.equals(transaction, that.transaction) && Objects.equals(url, that.url) && Objects.equals(workspace, that.workspace);
    }

    @Override
    public int hashCode() { return Objects.hash(activate, after, cols, engine, faviconUrl, idempotencyKey, machine, owner, pane, place, profileId, rows, split, title, transaction, url, workspace); }

    @Override
    public String toString() { return "NewFrontendBrowserTabRequest" + toWire(); }

    public static final class Builder {
        private Field<Boolean> activate = Field.omitted();
        private Field<UInt64> after = Field.omitted();
        private Field<Integer> cols = Field.omitted();
        private String engine;
        private boolean engineSet;
        private Field<String> faviconUrl = Field.omitted();
        private Field<String> idempotencyKey = Field.omitted();
        private Field<String> machine = Field.omitted();
        private Field<String> owner = Field.omitted();
        private Field<UInt64> pane = Field.omitted();
        private Field<TabPlace> place = Field.omitted();
        private Field<String> profileId = Field.omitted();
        private Field<Integer> rows = Field.omitted();
        private Field<ConversationTabSplit> split = Field.omitted();
        private Field<String> title = Field.omitted();
        private Field<String> transaction = Field.omitted();
        private String url;
        private boolean urlSet;
        private Field<UInt64> workspace = Field.omitted();

        public Builder activate(Boolean value) {
            this.activate = Field.of(value);
            return this;
        }
        public Builder after(UInt64 value) {
            this.after = Field.ofNullable(value);
            return this;
        }
        public Builder cols(Integer value) {
            this.cols = Field.ofNullable(value);
            return this;
        }
        public Builder engine(String value) {
            this.engine = value;
            this.engineSet = true;
            return this;
        }
        public Builder faviconUrl(String value) {
            this.faviconUrl = Field.ofNullable(value);
            return this;
        }
        public Builder idempotencyKey(String value) {
            this.idempotencyKey = Field.ofNullable(value);
            return this;
        }
        public Builder machine(String value) {
            this.machine = Field.ofNullable(value);
            return this;
        }
        public Builder owner(String value) {
            this.owner = Field.ofNullable(value);
            return this;
        }
        public Builder pane(UInt64 value) {
            this.pane = Field.ofNullable(value);
            return this;
        }
        public Builder place(TabPlace value) {
            this.place = Field.ofNullable(value);
            return this;
        }
        public Builder profileId(String value) {
            this.profileId = Field.ofNullable(value);
            return this;
        }
        public Builder rows(Integer value) {
            this.rows = Field.ofNullable(value);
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
        public Builder transaction(String value) {
            this.transaction = Field.ofNullable(value);
            return this;
        }
        public Builder url(String value) {
            this.url = value;
            this.urlSet = true;
            return this;
        }
        public Builder workspace(UInt64 value) {
            this.workspace = Field.ofNullable(value);
            return this;
        }
        public NewFrontendBrowserTabRequest build() { return new NewFrontendBrowserTabRequest(this); }
    }
}
