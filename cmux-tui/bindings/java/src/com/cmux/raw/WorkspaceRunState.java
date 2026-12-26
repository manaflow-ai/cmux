// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;

import java.util.Objects;

public enum WorkspaceRunState implements WireEnum {
    RUNNING("running"),
    ASLEEP("asleep"),
    WAKING("waking"),
    FAILED("failed");

    private final Object wireValue;

    WorkspaceRunState(Object wireValue) {
        this.wireValue = wireValue;
    }

    @Override
    public String wireValue() {
        return String.valueOf(wireValue);
    }

    public Object rawWireValue() {
        return wireValue;
    }

    public static WorkspaceRunState fromWire(Object value) {
        for (WorkspaceRunState candidate : values()) {
            if (Objects.equals(candidate.wireValue, value)
                    || Objects.equals(String.valueOf(candidate.wireValue), value)) {
                return candidate;
            }
        }
        throw new CmuxDecodeException("unknown WorkspaceRunState value " + value, null);
    }
}
