// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;

import java.util.Objects;

public enum NewWorkspacePlacement implements WireEnum {
    TOP("top"),
    AFTER_CURRENT("after_current"),
    BOTTOM("bottom");

    private final Object wireValue;

    NewWorkspacePlacement(Object wireValue) {
        this.wireValue = wireValue;
    }

    @Override
    public String wireValue() {
        return String.valueOf(wireValue);
    }

    public Object rawWireValue() {
        return wireValue;
    }

    public static NewWorkspacePlacement fromWire(Object value) {
        for (NewWorkspacePlacement candidate : values()) {
            if (Objects.equals(candidate.wireValue, value)
                    || Objects.equals(String.valueOf(candidate.wireValue), value)) {
                return candidate;
            }
        }
        throw new CmuxDecodeException("unknown NewWorkspacePlacement value " + value, null);
    }
}
