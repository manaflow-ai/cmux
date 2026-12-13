// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable split request. Protocol v5; authority: control. */
public final class SplitRequest implements WireValue {
    /** The split the new split wraps whole (the new pane after it, as wide or tall as the whole subtree): inserting a pane at a divider. pane must be that split's last pane and dir right or down. */
    private final Field<UInt64> around;
    private final Field<Boolean> before;
    private final Field<Integer> cols;
    private final Field<String> cwd;
    private final SplitDirection dir;
    private final Field<Map<String, String>> env;
    private final Field<Boolean> keep;
    private final Field<PaneKind> kind;
    private final UInt64 pane;
    private final Field<String> paneId;
    private final Field<Integer> rows;
    private final Field<List<String>> shellArgs;
    /** Atomic split sizing policy applied in the same layout commit (even or halve). */
    private final Field<SplitSizingPolicy> sizing;
    private final Field<String> splitId;
    private final Field<String> tabId;
    private final Field<String> terminalId;
    private final Field<String> url;

    private SplitRequest(Builder builder) {
        this.around = builder.around;
        this.before = builder.before;
        this.cols = builder.cols;
        this.cwd = builder.cwd;
        if (!builder.dirSet) throw new IllegalArgumentException("dir is required");
        this.dir = Wire.nonNull(builder.dir, "dir");
        this.env = builder.env.map(value -> Collections.unmodifiableMap(new LinkedHashMap<>(value)));
        this.keep = builder.keep;
        this.kind = builder.kind;
        if (!builder.paneSet) throw new IllegalArgumentException("pane is required");
        this.pane = Wire.nonNull(builder.pane, "pane");
        this.paneId = builder.paneId;
        this.rows = builder.rows;
        this.shellArgs = builder.shellArgs.map(value -> List.copyOf(value));
        this.sizing = builder.sizing;
        this.splitId = builder.splitId;
        this.tabId = builder.tabId;
        this.terminalId = builder.terminalId;
        this.url = builder.url;
    }

    public static Builder builder() { return new Builder(); }

    public Field<UInt64> around() { return around; }
    public Field<Boolean> before() { return before; }
    public Field<Integer> cols() { return cols; }
    public Field<String> cwd() { return cwd; }
    public SplitDirection dir() { return dir; }
    public Field<Map<String, String>> env() { return env; }
    public Field<Boolean> keep() { return keep; }
    public Field<PaneKind> kind() { return kind; }
    public UInt64 pane() { return pane; }
    public Field<String> paneId() { return paneId; }
    public Field<Integer> rows() { return rows; }
    public Field<List<String>> shellArgs() { return shellArgs; }
    public Field<SplitSizingPolicy> sizing() { return sizing; }
    public Field<String> splitId() { return splitId; }
    public Field<String> tabId() { return tabId; }
    public Field<String> terminalId() { return terminalId; }
    public Field<String> url() { return url; }

    public static SplitRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "SplitRequest");
        Builder builder = builder();
        Object rawAround = Wire.optional(object, "around");
        if (!Wire.isMissing(rawAround)) {
            builder.around(rawAround == null ? null : Wire.uint64(rawAround, "SplitRequest.around"));
        }
        Object rawBefore = Wire.optional(object, "before");
        if (!Wire.isMissing(rawBefore)) {
            builder.before(Wire.bool(rawBefore, "SplitRequest.before"));
        }
        Object rawCols = Wire.optional(object, "cols");
        if (!Wire.isMissing(rawCols)) {
            builder.cols(rawCols == null ? null : Wire.uint16(rawCols, "SplitRequest.cols"));
        }
        Object rawCwd = Wire.optional(object, "cwd");
        if (!Wire.isMissing(rawCwd)) {
            builder.cwd(rawCwd == null ? null : Wire.string(rawCwd, "SplitRequest.cwd"));
        }
        Object rawDir = Wire.required(object, "dir");
        builder.dir(SplitDirection.fromWire(rawDir));
        Object rawEnv = Wire.optional(object, "env");
        if (!Wire.isMissing(rawEnv)) {
            builder.env(rawEnv == null ? null : Wire.map(rawEnv, "SplitRequest.env", item -> Wire.string(item, "SplitRequest.env value")));
        }
        Object rawKeep = Wire.optional(object, "keep");
        if (!Wire.isMissing(rawKeep)) {
            builder.keep(Wire.bool(rawKeep, "SplitRequest.keep"));
        }
        Object rawKind = Wire.optional(object, "kind");
        if (!Wire.isMissing(rawKind)) {
            builder.kind(rawKind == null ? null : PaneKind.fromWire(rawKind));
        }
        Object rawPane = Wire.required(object, "pane");
        builder.pane(Wire.uint64(rawPane, "SplitRequest.pane"));
        Object rawPaneId = Wire.optional(object, "pane_id");
        if (!Wire.isMissing(rawPaneId)) {
            builder.paneId(rawPaneId == null ? null : Wire.string(rawPaneId, "SplitRequest.pane_id"));
        }
        Object rawRows = Wire.optional(object, "rows");
        if (!Wire.isMissing(rawRows)) {
            builder.rows(rawRows == null ? null : Wire.uint16(rawRows, "SplitRequest.rows"));
        }
        Object rawShellArgs = Wire.optional(object, "shell_args");
        if (!Wire.isMissing(rawShellArgs)) {
            builder.shellArgs(rawShellArgs == null ? null : Wire.array(rawShellArgs, "SplitRequest.shell_args", item -> Wire.string(item, "SplitRequest.shell_args item")));
        }
        Object rawSizing = Wire.optional(object, "sizing");
        if (!Wire.isMissing(rawSizing)) {
            builder.sizing(rawSizing == null ? null : SplitSizingPolicy.fromWire(rawSizing));
        }
        Object rawSplitId = Wire.optional(object, "split_id");
        if (!Wire.isMissing(rawSplitId)) {
            builder.splitId(rawSplitId == null ? null : Wire.string(rawSplitId, "SplitRequest.split_id"));
        }
        Object rawTabId = Wire.optional(object, "tab_id");
        if (!Wire.isMissing(rawTabId)) {
            builder.tabId(rawTabId == null ? null : Wire.string(rawTabId, "SplitRequest.tab_id"));
        }
        Object rawTerminalId = Wire.optional(object, "terminal_id");
        if (!Wire.isMissing(rawTerminalId)) {
            builder.terminalId(rawTerminalId == null ? null : Wire.string(rawTerminalId, "SplitRequest.terminal_id"));
        }
        Object rawUrl = Wire.optional(object, "url");
        if (!Wire.isMissing(rawUrl)) {
            builder.url(rawUrl == null ? null : Wire.string(rawUrl, "SplitRequest.url"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "around", around);
        Wire.put(object, "before", before);
        Wire.put(object, "cols", cols);
        Wire.put(object, "cwd", cwd);
        Wire.put(object, "dir", dir);
        Wire.put(object, "env", env);
        Wire.put(object, "keep", keep);
        Wire.put(object, "kind", kind);
        Wire.put(object, "pane", pane);
        Wire.put(object, "pane_id", paneId);
        Wire.put(object, "rows", rows);
        Wire.put(object, "shell_args", shellArgs);
        Wire.put(object, "sizing", sizing);
        Wire.put(object, "split_id", splitId);
        Wire.put(object, "tab_id", tabId);
        Wire.put(object, "terminal_id", terminalId);
        Wire.put(object, "url", url);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof SplitRequest that)) return false;
        return Objects.equals(around, that.around) && Objects.equals(before, that.before) && Objects.equals(cols, that.cols) && Objects.equals(cwd, that.cwd) && Objects.equals(dir, that.dir) && Objects.equals(env, that.env) && Objects.equals(keep, that.keep) && Objects.equals(kind, that.kind) && Objects.equals(pane, that.pane) && Objects.equals(paneId, that.paneId) && Objects.equals(rows, that.rows) && Objects.equals(shellArgs, that.shellArgs) && Objects.equals(sizing, that.sizing) && Objects.equals(splitId, that.splitId) && Objects.equals(tabId, that.tabId) && Objects.equals(terminalId, that.terminalId) && Objects.equals(url, that.url);
    }

    @Override
    public int hashCode() { return Objects.hash(around, before, cols, cwd, dir, env, keep, kind, pane, paneId, rows, shellArgs, sizing, splitId, tabId, terminalId, url); }

    @Override
    public String toString() { return "SplitRequest" + toWire(); }

    public static final class Builder {
        private Field<UInt64> around = Field.omitted();
        private Field<Boolean> before = Field.omitted();
        private Field<Integer> cols = Field.omitted();
        private Field<String> cwd = Field.omitted();
        private SplitDirection dir;
        private boolean dirSet;
        private Field<Map<String, String>> env = Field.omitted();
        private Field<Boolean> keep = Field.omitted();
        private Field<PaneKind> kind = Field.omitted();
        private UInt64 pane;
        private boolean paneSet;
        private Field<String> paneId = Field.omitted();
        private Field<Integer> rows = Field.omitted();
        private Field<List<String>> shellArgs = Field.omitted();
        private Field<SplitSizingPolicy> sizing = Field.omitted();
        private Field<String> splitId = Field.omitted();
        private Field<String> tabId = Field.omitted();
        private Field<String> terminalId = Field.omitted();
        private Field<String> url = Field.omitted();

        public Builder around(UInt64 value) {
            this.around = Field.ofNullable(value);
            return this;
        }
        public Builder before(Boolean value) {
            this.before = Field.of(value);
            return this;
        }
        public Builder cols(Integer value) {
            this.cols = Field.ofNullable(value);
            return this;
        }
        public Builder cwd(String value) {
            this.cwd = Field.ofNullable(value);
            return this;
        }
        public Builder dir(SplitDirection value) {
            this.dir = value;
            this.dirSet = true;
            return this;
        }
        public Builder env(Map<String, String> value) {
            this.env = Field.ofNullable(value);
            return this;
        }
        public Builder keep(Boolean value) {
            this.keep = Field.of(value);
            return this;
        }
        public Builder kind(PaneKind value) {
            this.kind = Field.ofNullable(value);
            return this;
        }
        public Builder pane(UInt64 value) {
            this.pane = value;
            this.paneSet = true;
            return this;
        }
        public Builder paneId(String value) {
            this.paneId = Field.ofNullable(value);
            return this;
        }
        public Builder rows(Integer value) {
            this.rows = Field.ofNullable(value);
            return this;
        }
        public Builder shellArgs(List<String> value) {
            this.shellArgs = Field.ofNullable(value);
            return this;
        }
        public Builder sizing(SplitSizingPolicy value) {
            this.sizing = Field.ofNullable(value);
            return this;
        }
        public Builder splitId(String value) {
            this.splitId = Field.ofNullable(value);
            return this;
        }
        public Builder tabId(String value) {
            this.tabId = Field.ofNullable(value);
            return this;
        }
        public Builder terminalId(String value) {
            this.terminalId = Field.ofNullable(value);
            return this;
        }
        public Builder url(String value) {
            this.url = Field.ofNullable(value);
            return this;
        }
        public SplitRequest build() { return new SplitRequest(this); }
    }
}
