// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


public final class ListWorkspacesHave implements WireValue {
    private final String digests;
    private final List<UInt64> ids;

    private ListWorkspacesHave(Builder builder) {
        if (!builder.digestsSet) throw new IllegalArgumentException("digests is required");
        this.digests = Wire.nonNull(builder.digests, "digests");
        if (!builder.idsSet) throw new IllegalArgumentException("ids is required");
        this.ids = List.copyOf(Wire.nonNull(builder.ids, "ids"));
    }

    public static Builder builder() { return new Builder(); }

    public String digests() { return digests; }
    public List<UInt64> ids() { return ids; }

    public static ListWorkspacesHave fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ListWorkspacesHave");
        Builder builder = builder();
        Object rawDigests = Wire.required(object, "digests");
        builder.digests(Wire.string(rawDigests, "ListWorkspacesHave.digests"));
        Object rawIds = Wire.required(object, "ids");
        builder.ids(Wire.array(rawIds, "ListWorkspacesHave.ids", item -> Wire.uint64(item, "ListWorkspacesHave.ids item")));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "digests", digests);
        Wire.put(object, "ids", ids);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ListWorkspacesHave that)) return false;
        return Objects.equals(digests, that.digests) && Objects.equals(ids, that.ids);
    }

    @Override
    public int hashCode() { return Objects.hash(digests, ids); }

    @Override
    public String toString() { return "ListWorkspacesHave" + toWire(); }

    public static final class Builder {
        private String digests;
        private boolean digestsSet;
        private List<UInt64> ids;
        private boolean idsSet;

        public Builder digests(String value) {
            this.digests = value;
            this.digestsSet = true;
            return this;
        }
        public Builder ids(List<UInt64> value) {
            this.ids = value;
            this.idsSet = true;
            return this;
        }
        public ListWorkspacesHave build() { return new ListWorkspacesHave(this); }
    }
}
