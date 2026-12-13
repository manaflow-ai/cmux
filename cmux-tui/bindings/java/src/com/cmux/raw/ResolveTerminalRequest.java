// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable resolve-terminal request. Protocol v9; authority: control. */
public final class ResolveTerminalRequest implements WireValue {
    private final Field<String> tab;
    private final Field<String> terminalId;

    private ResolveTerminalRequest(Builder builder) {
        this.tab = builder.tab;
        this.terminalId = builder.terminalId;
    }

    public static Builder builder() { return new Builder(); }

    public Field<String> tab() { return tab; }
    public Field<String> terminalId() { return terminalId; }

    public static ResolveTerminalRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ResolveTerminalRequest");
        Builder builder = builder();
        Object rawTab = Wire.optional(object, "tab");
        if (!Wire.isMissing(rawTab)) {
            builder.tab(rawTab == null ? null : Wire.string(rawTab, "ResolveTerminalRequest.tab"));
        }
        Object rawTerminalId = Wire.optional(object, "terminal_id");
        if (!Wire.isMissing(rawTerminalId)) {
            builder.terminalId(rawTerminalId == null ? null : Wire.string(rawTerminalId, "ResolveTerminalRequest.terminal_id"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "tab", tab);
        Wire.put(object, "terminal_id", terminalId);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ResolveTerminalRequest that)) return false;
        return Objects.equals(tab, that.tab) && Objects.equals(terminalId, that.terminalId);
    }

    @Override
    public int hashCode() { return Objects.hash(tab, terminalId); }

    @Override
    public String toString() { return "ResolveTerminalRequest" + toWire(); }

    public static final class Builder {
        private Field<String> tab = Field.omitted();
        private Field<String> terminalId = Field.omitted();

        public Builder tab(String value) {
            this.tab = Field.ofNullable(value);
            return this;
        }
        public Builder terminalId(String value) {
            this.terminalId = Field.ofNullable(value);
            return this;
        }
        public ResolveTerminalRequest build() { return new ResolveTerminalRequest(this); }
    }
}
