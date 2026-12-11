// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;

import java.util.Objects;

public enum WorkspaceMachineStep implements WireEnum {
    CLAIM("claim"),
    RUNNING("running"),
    PAUSE("pause"),
    RESUME("resume"),
    DELETE("delete");

    private final Object wireValue;

    WorkspaceMachineStep(Object wireValue) {
        this.wireValue = wireValue;
    }

    @Override
    public String wireValue() {
        return String.valueOf(wireValue);
    }

    public Object rawWireValue() {
        return wireValue;
    }

    public static WorkspaceMachineStep fromWire(Object value) {
        for (WorkspaceMachineStep candidate : values()) {
            if (Objects.equals(candidate.wireValue, value)
                    || Objects.equals(String.valueOf(candidate.wireValue), value)) {
                return candidate;
            }
        }
        throw new CmuxDecodeException("unknown WorkspaceMachineStep value " + value, null);
    }
}
