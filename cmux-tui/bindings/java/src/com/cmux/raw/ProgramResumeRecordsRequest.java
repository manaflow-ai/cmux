// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable program-resume-records request. Protocol v12; authority: control. */
public final class ProgramResumeRecordsRequest implements WireValue {
    private final Field<String> terminalId;

    private ProgramResumeRecordsRequest(Builder builder) {
        this.terminalId = builder.terminalId;
    }

    public static Builder builder() { return new Builder(); }

    public Field<String> terminalId() { return terminalId; }

    public static ProgramResumeRecordsRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ProgramResumeRecordsRequest");
        Builder builder = builder();
        Object rawTerminalId = Wire.optional(object, "terminal_id");
        if (!Wire.isMissing(rawTerminalId)) {
            builder.terminalId(rawTerminalId == null ? null : Wire.string(rawTerminalId, "ProgramResumeRecordsRequest.terminal_id"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "terminal_id", terminalId);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ProgramResumeRecordsRequest that)) return false;
        return Objects.equals(terminalId, that.terminalId);
    }

    @Override
    public int hashCode() { return Objects.hash(terminalId); }

    @Override
    public String toString() { return "ProgramResumeRecordsRequest" + toWire(); }

    public static final class Builder {
        private Field<String> terminalId = Field.omitted();

        public Builder terminalId(String value) {
            this.terminalId = Field.ofNullable(value);
            return this;
        }
        public ProgramResumeRecordsRequest build() { return new ProgramResumeRecordsRequest(this); }
    }
}
