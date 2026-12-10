// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


public final class ProgramResumeRecordsResult implements WireValue {
    private final List<ProgramResumeRecord> records;

    private ProgramResumeRecordsResult(Builder builder) {
        if (!builder.recordsSet) throw new IllegalArgumentException("records is required");
        this.records = List.copyOf(Wire.nonNull(builder.records, "records"));
    }

    public static Builder builder() { return new Builder(); }

    public List<ProgramResumeRecord> records() { return records; }

    public static ProgramResumeRecordsResult fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ProgramResumeRecordsResult");
        Builder builder = builder();
        Object rawRecords = Wire.required(object, "records");
        builder.records(Wire.array(rawRecords, "ProgramResumeRecordsResult.records", item -> ProgramResumeRecord.fromWire(item)));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "records", records);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ProgramResumeRecordsResult that)) return false;
        return Objects.equals(records, that.records);
    }

    @Override
    public int hashCode() { return Objects.hash(records); }

    @Override
    public String toString() { return "ProgramResumeRecordsResult" + toWire(); }

    public static final class Builder {
        private List<ProgramResumeRecord> records;
        private boolean recordsSet;

        public Builder records(List<ProgramResumeRecord> value) {
            this.records = value;
            this.recordsSet = true;
            return this;
        }
        public ProgramResumeRecordsResult build() { return new ProgramResumeRecordsResult(this); }
    }
}
