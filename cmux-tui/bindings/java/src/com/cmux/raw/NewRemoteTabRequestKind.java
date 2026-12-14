// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;

import java.util.Objects;

public enum NewRemoteTabRequestKind implements WireEnum {
    TERMINAL("terminal"),
    CONVERSATION("conversation");

    private final Object wireValue;

    NewRemoteTabRequestKind(Object wireValue) {
        this.wireValue = wireValue;
    }

    @Override
    public String wireValue() {
        return String.valueOf(wireValue);
    }

    public Object rawWireValue() {
        return wireValue;
    }

    public static NewRemoteTabRequestKind fromWire(Object value) {
        for (NewRemoteTabRequestKind candidate : values()) {
            if (Objects.equals(candidate.wireValue, value)
                    || Objects.equals(String.valueOf(candidate.wireValue), value)) {
                return candidate;
            }
        }
        throw new CmuxDecodeException("unknown NewRemoteTabRequestKind value " + value, null);
    }
}
