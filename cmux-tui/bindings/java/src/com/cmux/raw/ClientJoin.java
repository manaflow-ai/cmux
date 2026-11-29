// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


public final class ClientJoin implements WireValue {
    /** The API revision the client declared in set-client-info; null when it declared none (revision 12). */
    private final Long apiRevision;
    /** How the client was installed (npm, pypi, app, other), from set-client-info install; null when it never said. */
    private final String install;
    /** Capabilities the client advertised that this daemon does not negotiate (a newer client's feature or an older one's retired name), sorted, at most 64. */
    private final List<String> unknownCapabilities;
    /** Unknown capability names past the 64 kept, counted and not kept. */
    private final UInt64 unknownCapabilitiesDropped;
    /** The client's release from set-client-info version (cmux --version), cut to 64 characters; null when it never said. */
    private final String version;

    private ClientJoin(Builder builder) {
        if (!builder.apiRevisionSet) throw new IllegalArgumentException("api_revision is required");
        this.apiRevision = builder.apiRevision;
        if (!builder.installSet) throw new IllegalArgumentException("install is required");
        this.install = builder.install;
        if (!builder.unknownCapabilitiesSet) throw new IllegalArgumentException("unknown_capabilities is required");
        this.unknownCapabilities = List.copyOf(Wire.nonNull(builder.unknownCapabilities, "unknown_capabilities"));
        if (!builder.unknownCapabilitiesDroppedSet) throw new IllegalArgumentException("unknown_capabilities_dropped is required");
        this.unknownCapabilitiesDropped = Wire.nonNull(builder.unknownCapabilitiesDropped, "unknown_capabilities_dropped");
        if (!builder.versionSet) throw new IllegalArgumentException("version is required");
        this.version = builder.version;
    }

    public static Builder builder() { return new Builder(); }

    public Long apiRevision() { return apiRevision; }
    public String install() { return install; }
    public List<String> unknownCapabilities() { return unknownCapabilities; }
    public UInt64 unknownCapabilitiesDropped() { return unknownCapabilitiesDropped; }
    public String version() { return version; }

    public static ClientJoin fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "ClientJoin");
        Builder builder = builder();
        Object rawApiRevision = Wire.required(object, "api_revision");
        builder.apiRevision(rawApiRevision == null ? null : Wire.uint32(rawApiRevision, "ClientJoin.api_revision"));
        Object rawInstall = Wire.required(object, "install");
        builder.install(rawInstall == null ? null : Wire.string(rawInstall, "ClientJoin.install"));
        Object rawUnknownCapabilities = Wire.required(object, "unknown_capabilities");
        builder.unknownCapabilities(Wire.array(rawUnknownCapabilities, "ClientJoin.unknown_capabilities", item -> Wire.string(item, "ClientJoin.unknown_capabilities item")));
        Object rawUnknownCapabilitiesDropped = Wire.required(object, "unknown_capabilities_dropped");
        builder.unknownCapabilitiesDropped(Wire.uint64(rawUnknownCapabilitiesDropped, "ClientJoin.unknown_capabilities_dropped"));
        Object rawVersion = Wire.required(object, "version");
        builder.version(rawVersion == null ? null : Wire.string(rawVersion, "ClientJoin.version"));
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "api_revision", apiRevision);
        Wire.put(object, "install", install);
        Wire.put(object, "unknown_capabilities", unknownCapabilities);
        Wire.put(object, "unknown_capabilities_dropped", unknownCapabilitiesDropped);
        Wire.put(object, "version", version);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof ClientJoin that)) return false;
        return Objects.equals(apiRevision, that.apiRevision) && Objects.equals(install, that.install) && Objects.equals(unknownCapabilities, that.unknownCapabilities) && Objects.equals(unknownCapabilitiesDropped, that.unknownCapabilitiesDropped) && Objects.equals(version, that.version);
    }

    @Override
    public int hashCode() { return Objects.hash(apiRevision, install, unknownCapabilities, unknownCapabilitiesDropped, version); }

    @Override
    public String toString() { return "ClientJoin" + toWire(); }

    public static final class Builder {
        private Long apiRevision;
        private boolean apiRevisionSet;
        private String install;
        private boolean installSet;
        private List<String> unknownCapabilities;
        private boolean unknownCapabilitiesSet;
        private UInt64 unknownCapabilitiesDropped;
        private boolean unknownCapabilitiesDroppedSet;
        private String version;
        private boolean versionSet;

        public Builder apiRevision(Long value) {
            this.apiRevision = value;
            this.apiRevisionSet = true;
            return this;
        }
        public Builder install(String value) {
            this.install = value;
            this.installSet = true;
            return this;
        }
        public Builder unknownCapabilities(List<String> value) {
            this.unknownCapabilities = value;
            this.unknownCapabilitiesSet = true;
            return this;
        }
        public Builder unknownCapabilitiesDropped(UInt64 value) {
            this.unknownCapabilitiesDropped = value;
            this.unknownCapabilitiesDroppedSet = true;
            return this;
        }
        public Builder version(String value) {
            this.version = value;
            this.versionSet = true;
            return this;
        }
        public ClientJoin build() { return new ClientJoin(this); }
    }
}
