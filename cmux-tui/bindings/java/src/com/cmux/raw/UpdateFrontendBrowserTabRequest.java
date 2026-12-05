// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable update-frontend-browser-tab request. Protocol v12; authority: control. */
public final class UpdateFrontendBrowserTabRequest implements WireValue {
    /** frontend-browser-tab-agent-v1: the tab is this agent's own (the app sends it for the tab `cmux browser right --agent NAME` opened): browser list shows it as extra.agent and it closes after 30 minutes unused. 1-128 bytes, no control character. */
    private final Field<String> agent;
    /** frontend-browser-tab-engine-v1: move the tab to this engine in place, "webkit" or "cef"; the tab keeps its id, place, URL and profile. */
    private final Field<String> engine;
    private final Field<String> faviconUrl;
    /** frontend-browser-tab-person-v1: the app shows the tab now (true) or stopped (false). A shown agent tab is never closed; off screen its 30-minute idle period starts again. */
    private final Field<Boolean> inView;
    private final Field<String> owner;
    /** frontend-browser-tab-person-v1: true when the person used the tab (selected, focused, clicked or typed in it): it becomes theirs, with no agent, never claimed, reused or closed by one again. */
    private final Field<Boolean> person;
    /** Move the frontend browser tab to this browser profile; null clears its profile. */
    private final Field<String> profileId;
    private final UInt64 surface;
    private final Field<String> title;
    private final Field<String> url;

    private UpdateFrontendBrowserTabRequest(Builder builder) {
        this.agent = builder.agent;
        this.engine = builder.engine;
        this.faviconUrl = builder.faviconUrl;
        this.inView = builder.inView;
        this.owner = builder.owner;
        this.person = builder.person;
        this.profileId = builder.profileId;
        if (!builder.surfaceSet) throw new IllegalArgumentException("surface is required");
        this.surface = Wire.nonNull(builder.surface, "surface");
        this.title = builder.title;
        this.url = builder.url;
    }

    public static Builder builder() { return new Builder(); }

    public Field<String> agent() { return agent; }
    public Field<String> engine() { return engine; }
    public Field<String> faviconUrl() { return faviconUrl; }
    public Field<Boolean> inView() { return inView; }
    public Field<String> owner() { return owner; }
    public Field<Boolean> person() { return person; }
    public Field<String> profileId() { return profileId; }
    public UInt64 surface() { return surface; }
    public Field<String> title() { return title; }
    public Field<String> url() { return url; }

    public static UpdateFrontendBrowserTabRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "UpdateFrontendBrowserTabRequest");
        Builder builder = builder();
        Object rawAgent = Wire.optional(object, "agent");
        if (!Wire.isMissing(rawAgent)) {
            builder.agent(rawAgent == null ? null : Wire.string(rawAgent, "UpdateFrontendBrowserTabRequest.agent"));
        }
        Object rawEngine = Wire.optional(object, "engine");
        if (!Wire.isMissing(rawEngine)) {
            builder.engine(rawEngine == null ? null : Wire.string(rawEngine, "UpdateFrontendBrowserTabRequest.engine"));
        }
        Object rawFaviconUrl = Wire.optional(object, "favicon_url");
        if (!Wire.isMissing(rawFaviconUrl)) {
            builder.faviconUrl(rawFaviconUrl == null ? null : Wire.string(rawFaviconUrl, "UpdateFrontendBrowserTabRequest.favicon_url"));
        }
        Object rawInView = Wire.optional(object, "in_view");
        if (!Wire.isMissing(rawInView)) {
            builder.inView(rawInView == null ? null : Wire.bool(rawInView, "UpdateFrontendBrowserTabRequest.in_view"));
        }
        Object rawOwner = Wire.optional(object, "owner");
        if (!Wire.isMissing(rawOwner)) {
            builder.owner(rawOwner == null ? null : Wire.string(rawOwner, "UpdateFrontendBrowserTabRequest.owner"));
        }
        Object rawPerson = Wire.optional(object, "person");
        if (!Wire.isMissing(rawPerson)) {
            builder.person(rawPerson == null ? null : Wire.bool(rawPerson, "UpdateFrontendBrowserTabRequest.person"));
        }
        Object rawProfileId = Wire.optional(object, "profile_id");
        if (!Wire.isMissing(rawProfileId)) {
            builder.profileId(rawProfileId == null ? null : Wire.string(rawProfileId, "UpdateFrontendBrowserTabRequest.profile_id"));
        }
        Object rawSurface = Wire.required(object, "surface");
        builder.surface(Wire.uint64(rawSurface, "UpdateFrontendBrowserTabRequest.surface"));
        Object rawTitle = Wire.optional(object, "title");
        if (!Wire.isMissing(rawTitle)) {
            builder.title(rawTitle == null ? null : Wire.string(rawTitle, "UpdateFrontendBrowserTabRequest.title"));
        }
        Object rawUrl = Wire.optional(object, "url");
        if (!Wire.isMissing(rawUrl)) {
            builder.url(rawUrl == null ? null : Wire.string(rawUrl, "UpdateFrontendBrowserTabRequest.url"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "agent", agent);
        Wire.put(object, "engine", engine);
        Wire.put(object, "favicon_url", faviconUrl);
        Wire.put(object, "in_view", inView);
        Wire.put(object, "owner", owner);
        Wire.put(object, "person", person);
        Wire.put(object, "profile_id", profileId);
        Wire.put(object, "surface", surface);
        Wire.put(object, "title", title);
        Wire.put(object, "url", url);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof UpdateFrontendBrowserTabRequest that)) return false;
        return Objects.equals(agent, that.agent) && Objects.equals(engine, that.engine) && Objects.equals(faviconUrl, that.faviconUrl) && Objects.equals(inView, that.inView) && Objects.equals(owner, that.owner) && Objects.equals(person, that.person) && Objects.equals(profileId, that.profileId) && Objects.equals(surface, that.surface) && Objects.equals(title, that.title) && Objects.equals(url, that.url);
    }

    @Override
    public int hashCode() { return Objects.hash(agent, engine, faviconUrl, inView, owner, person, profileId, surface, title, url); }

    @Override
    public String toString() { return "UpdateFrontendBrowserTabRequest" + toWire(); }

    public static final class Builder {
        private Field<String> agent = Field.omitted();
        private Field<String> engine = Field.omitted();
        private Field<String> faviconUrl = Field.omitted();
        private Field<Boolean> inView = Field.omitted();
        private Field<String> owner = Field.omitted();
        private Field<Boolean> person = Field.omitted();
        private Field<String> profileId = Field.omitted();
        private UInt64 surface;
        private boolean surfaceSet;
        private Field<String> title = Field.omitted();
        private Field<String> url = Field.omitted();

        public Builder agent(String value) {
            this.agent = Field.ofNullable(value);
            return this;
        }
        public Builder engine(String value) {
            this.engine = Field.ofNullable(value);
            return this;
        }
        public Builder faviconUrl(String value) {
            this.faviconUrl = Field.ofNullable(value);
            return this;
        }
        public Builder inView(Boolean value) {
            this.inView = Field.ofNullable(value);
            return this;
        }
        public Builder owner(String value) {
            this.owner = Field.ofNullable(value);
            return this;
        }
        public Builder person(Boolean value) {
            this.person = Field.ofNullable(value);
            return this;
        }
        public Builder profileId(String value) {
            this.profileId = Field.ofNullable(value);
            return this;
        }
        public Builder surface(UInt64 value) {
            this.surface = value;
            this.surfaceSet = true;
            return this;
        }
        public Builder title(String value) {
            this.title = Field.ofNullable(value);
            return this;
        }
        public Builder url(String value) {
            this.url = Field.ofNullable(value);
            return this;
        }
        public UpdateFrontendBrowserTabRequest build() { return new UpdateFrontendBrowserTabRequest(this); }
    }
}
