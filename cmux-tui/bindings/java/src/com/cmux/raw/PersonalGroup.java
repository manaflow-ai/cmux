// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


public final class PersonalGroup implements WireValue {
    private final boolean collapsed;
    private final String color;
    /** The personal group's icon, if set. */
    private final String icon;
    private final String id;
    private final UInt64 index;
    private final String name;
    /** A pinned personal group survives when its last workspace closes. */
    private final boolean pinned;
    /** Room of this personal group. */
    private final String profile;
    /** The group appears before the loose workspace at this personal index. Null places it after all loose workspaces. */
    private final UInt64 topIndex;

    private PersonalGroup(Builder builder) {
        if (!builder.collapsedSet) throw new IllegalArgumentException("collapsed is required");
        this.collapsed = builder.collapsed;
        if (!builder.colorSet) throw new IllegalArgumentException("color is required");
        this.color = builder.color;
        if (!builder.iconSet) throw new IllegalArgumentException("icon is required");
        this.icon = builder.icon;
        if (!builder.idSet) throw new IllegalArgumentException("id is required");
        this.id = Wire.nonNull(builder.id, "id");
        if (!builder.indexSet) throw new IllegalArgumentException("index is required");
        this.index = Wire.nonNull(builder.index, "index");
        if (!builder.nameSet) throw new IllegalArgumentException("name is required");
        this.name = Wire.nonNull(builder.name, "name");
        if (!builder.pinnedSet) throw new IllegalArgumentException("pinned is required");
        this.pinned = builder.pinned;
        if (!builder.profileSet) throw new IllegalArgumentException("profile is required");
        this.profile = Wire.nonNull(builder.profile, "profile");
        if (!builder.topIndexSet) throw new IllegalArgumentException("top_index is required");
        this.topIndex = builder.topIndex;
    }

    public static Builder builder() { return new Builder(); }

    public boolean collapsed() { return collapsed; }
    public String color() { return color; }
    public String icon() { return icon; }
    public String id() { return id; }
    public UInt64 index() { return index; }
    public String name() { return name; }
    public boolean pinned() { return pinned; }
    public String profile() { return profile; }
    public UInt64 topIndex() { return topIndex; }

    public static PersonalGroup fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "PersonalGroup");
        Builder builder = builder();
        Object rawCollapsed = Wire.required(object, "collapsed");
        builder.collapsed(Wire.bool(rawCollapsed, "PersonalGroup.collapsed"));
        Object rawColor = Wire.required(object, "color");
        builder.color(rawColor == null ? null : Wire.string(rawColor, "PersonalGroup.color"));
        Object rawIcon = Wire.required(object, "icon");
        builder.icon(rawIcon == null ? null : Wire.string(rawIcon, "PersonalGroup.icon"));
        Object rawId = Wire.required(object, "id");
        builder.id(Wire.string(rawId, "PersonalGroup.id"));
        Object rawIndex = Wire.required(object, "index");
        builder.index(Wire.uint64(rawIndex, "PersonalGroup.index"));
        Object rawName = Wire.required(object, "name");
        builder.name(Wire.string(rawName, "PersonalGroup.name"));
        Object rawPinned = Wire.required(object, "pinned");
        builder.pinned(Wire.bool(rawPinned, "PersonalGroup.pinned"));
        Object rawProfile = Wire.required(object, "profile");
        builder.profile(Wire.string(rawProfile, "PersonalGroup.profile"));
        Object rawTopIndex = Wire.required(object, "top_index");
        builder.topIndex(rawTopIndex == null ? null : Wire.uint64(rawTopIndex, "PersonalGroup.top_index"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "collapsed", collapsed);
        Wire.put(object, "color", color);
        Wire.put(object, "icon", icon);
        Wire.put(object, "id", id);
        Wire.put(object, "index", index);
        Wire.put(object, "name", name);
        Wire.put(object, "pinned", pinned);
        Wire.put(object, "profile", profile);
        Wire.put(object, "top_index", topIndex);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof PersonalGroup that)) return false;
        return Objects.equals(collapsed, that.collapsed) && Objects.equals(color, that.color) && Objects.equals(icon, that.icon) && Objects.equals(id, that.id) && Objects.equals(index, that.index) && Objects.equals(name, that.name) && Objects.equals(pinned, that.pinned) && Objects.equals(profile, that.profile) && Objects.equals(topIndex, that.topIndex);
    }

    @Override
    public int hashCode() { return Objects.hash(collapsed, color, icon, id, index, name, pinned, profile, topIndex); }

    @Override
    public String toString() { return "PersonalGroup" + toWire(); }

    public static final class Builder {
        private Boolean collapsed;
        private boolean collapsedSet;
        private String color;
        private boolean colorSet;
        private String icon;
        private boolean iconSet;
        private String id;
        private boolean idSet;
        private UInt64 index;
        private boolean indexSet;
        private String name;
        private boolean nameSet;
        private Boolean pinned;
        private boolean pinnedSet;
        private String profile;
        private boolean profileSet;
        private UInt64 topIndex;
        private boolean topIndexSet;

        public Builder collapsed(boolean value) {
            this.collapsed = value;
            this.collapsedSet = true;
            return this;
        }
        public Builder color(String value) {
            this.color = value;
            this.colorSet = true;
            return this;
        }
        public Builder icon(String value) {
            this.icon = value;
            this.iconSet = true;
            return this;
        }
        public Builder id(String value) {
            this.id = value;
            this.idSet = true;
            return this;
        }
        public Builder index(UInt64 value) {
            this.index = value;
            this.indexSet = true;
            return this;
        }
        public Builder name(String value) {
            this.name = value;
            this.nameSet = true;
            return this;
        }
        public Builder pinned(boolean value) {
            this.pinned = value;
            this.pinnedSet = true;
            return this;
        }
        public Builder profile(String value) {
            this.profile = value;
            this.profileSet = true;
            return this;
        }
        public Builder topIndex(UInt64 value) {
            this.topIndex = value;
            this.topIndexSet = true;
            return this;
        }
        public PersonalGroup build() { return new PersonalGroup(this); }
    }
}
