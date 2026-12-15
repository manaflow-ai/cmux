// Generated from cmux-tui/spec/sdk-schema.json. DO NOT EDIT.
package com.cmux.raw;


import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;


/** Immutable create-terminal request. Protocol v7; authority: control. */
public final class CreateTerminalRequest implements WireValue {
    private final Field<List<String>> argv;
    private final Field<Integer> cols;
    private final Field<String> command;
    /** Make the workspace first when no workspace has key: a workspace and its first terminal in one request. Needs key and mutation_id, and takes no workspace. */
    private final Field<Boolean> createWorkspace;
    private final Field<String> cwd;
    private final Field<Boolean> detached;
    private final Field<Map<String, String>> env;
    private final Field<String> expectedGeneration;
    private final Field<UInt64> expectedRevision;
    private final Field<Boolean> keep;
    private final Field<String> key;
    private final Field<String> mutationId;
    private final Field<String> name;
    private final Field<String> origin;
    /** With create_workspace: where the workspace it makes goes, as create-workspace's place. */
    private final Field<WorkspaceCreatePlace> place;
    private final Field<Integer> rows;
    private final Field<List<String>> shellArgs;
    private final Field<String> terminalId;
    private final Field<UInt64> workspace;
    /** The name of the workspace create_workspace makes. */
    private final Field<String> workspaceName;

    private CreateTerminalRequest(Builder builder) {
        this.argv = builder.argv.map(value -> List.copyOf(value));
        this.cols = builder.cols;
        this.command = builder.command;
        this.createWorkspace = builder.createWorkspace;
        this.cwd = builder.cwd;
        this.detached = builder.detached;
        this.env = builder.env.map(value -> Collections.unmodifiableMap(new LinkedHashMap<>(value)));
        this.expectedGeneration = builder.expectedGeneration;
        this.expectedRevision = builder.expectedRevision;
        this.keep = builder.keep;
        this.key = builder.key;
        this.mutationId = builder.mutationId;
        this.name = builder.name;
        this.origin = builder.origin;
        this.place = builder.place;
        this.rows = builder.rows;
        this.shellArgs = builder.shellArgs.map(value -> List.copyOf(value));
        this.terminalId = builder.terminalId;
        this.workspace = builder.workspace;
        this.workspaceName = builder.workspaceName;
    }

    public static Builder builder() { return new Builder(); }

    public Field<List<String>> argv() { return argv; }
    public Field<Integer> cols() { return cols; }
    public Field<String> command() { return command; }
    public Field<Boolean> createWorkspace() { return createWorkspace; }
    public Field<String> cwd() { return cwd; }
    public Field<Boolean> detached() { return detached; }
    public Field<Map<String, String>> env() { return env; }
    public Field<String> expectedGeneration() { return expectedGeneration; }
    public Field<UInt64> expectedRevision() { return expectedRevision; }
    public Field<Boolean> keep() { return keep; }
    public Field<String> key() { return key; }
    public Field<String> mutationId() { return mutationId; }
    public Field<String> name() { return name; }
    public Field<String> origin() { return origin; }
    public Field<WorkspaceCreatePlace> place() { return place; }
    public Field<Integer> rows() { return rows; }
    public Field<List<String>> shellArgs() { return shellArgs; }
    public Field<String> terminalId() { return terminalId; }
    public Field<UInt64> workspace() { return workspace; }
    public Field<String> workspaceName() { return workspaceName; }

    public static CreateTerminalRequest fromWire(Object value) {
        Map<String, Object> object = Wire.object(value, "CreateTerminalRequest");
        Builder builder = builder();
        Object rawArgv = Wire.optional(object, "argv");
        if (!Wire.isMissing(rawArgv)) {
            builder.argv(rawArgv == null ? null : Wire.array(rawArgv, "CreateTerminalRequest.argv", item -> Wire.string(item, "CreateTerminalRequest.argv item")));
        }
        Object rawCols = Wire.optional(object, "cols");
        if (!Wire.isMissing(rawCols)) {
            builder.cols(rawCols == null ? null : Wire.uint16(rawCols, "CreateTerminalRequest.cols"));
        }
        Object rawCommand = Wire.optional(object, "command");
        if (!Wire.isMissing(rawCommand)) {
            builder.command(rawCommand == null ? null : Wire.string(rawCommand, "CreateTerminalRequest.command"));
        }
        Object rawCreateWorkspace = Wire.optional(object, "create_workspace");
        if (!Wire.isMissing(rawCreateWorkspace)) {
            builder.createWorkspace(Wire.bool(rawCreateWorkspace, "CreateTerminalRequest.create_workspace"));
        }
        Object rawCwd = Wire.optional(object, "cwd");
        if (!Wire.isMissing(rawCwd)) {
            builder.cwd(rawCwd == null ? null : Wire.string(rawCwd, "CreateTerminalRequest.cwd"));
        }
        Object rawDetached = Wire.optional(object, "detached");
        if (!Wire.isMissing(rawDetached)) {
            builder.detached(Wire.bool(rawDetached, "CreateTerminalRequest.detached"));
        }
        Object rawEnv = Wire.optional(object, "env");
        if (!Wire.isMissing(rawEnv)) {
            builder.env(rawEnv == null ? null : Wire.map(rawEnv, "CreateTerminalRequest.env", item -> Wire.string(item, "CreateTerminalRequest.env value")));
        }
        Object rawExpectedGeneration = Wire.optional(object, "expected_generation");
        if (!Wire.isMissing(rawExpectedGeneration)) {
            builder.expectedGeneration(rawExpectedGeneration == null ? null : Wire.string(rawExpectedGeneration, "CreateTerminalRequest.expected_generation"));
        }
        Object rawExpectedRevision = Wire.optional(object, "expected_revision", "expected_terminal_revision");
        if (!Wire.isMissing(rawExpectedRevision)) {
            builder.expectedRevision(rawExpectedRevision == null ? null : Wire.uint64(rawExpectedRevision, "CreateTerminalRequest.expected_revision"));
        }
        Object rawKeep = Wire.optional(object, "keep");
        if (!Wire.isMissing(rawKeep)) {
            builder.keep(Wire.bool(rawKeep, "CreateTerminalRequest.keep"));
        }
        Object rawKey = Wire.optional(object, "key");
        if (!Wire.isMissing(rawKey)) {
            builder.key(rawKey == null ? null : Wire.string(rawKey, "CreateTerminalRequest.key"));
        }
        Object rawMutationId = Wire.optional(object, "mutation_id");
        if (!Wire.isMissing(rawMutationId)) {
            builder.mutationId(rawMutationId == null ? null : Wire.string(rawMutationId, "CreateTerminalRequest.mutation_id"));
        }
        Object rawName = Wire.optional(object, "name");
        if (!Wire.isMissing(rawName)) {
            builder.name(rawName == null ? null : Wire.string(rawName, "CreateTerminalRequest.name"));
        }
        Object rawOrigin = Wire.optional(object, "origin");
        if (!Wire.isMissing(rawOrigin)) {
            builder.origin(rawOrigin == null ? null : Wire.string(rawOrigin, "CreateTerminalRequest.origin"));
        }
        Object rawPlace = Wire.optional(object, "place");
        if (!Wire.isMissing(rawPlace)) {
            builder.place(rawPlace == null ? null : WorkspaceCreatePlace.fromWire(rawPlace));
        }
        Object rawRows = Wire.optional(object, "rows");
        if (!Wire.isMissing(rawRows)) {
            builder.rows(rawRows == null ? null : Wire.uint16(rawRows, "CreateTerminalRequest.rows"));
        }
        Object rawShellArgs = Wire.optional(object, "shell_args");
        if (!Wire.isMissing(rawShellArgs)) {
            builder.shellArgs(rawShellArgs == null ? null : Wire.array(rawShellArgs, "CreateTerminalRequest.shell_args", item -> Wire.string(item, "CreateTerminalRequest.shell_args item")));
        }
        Object rawTerminalId = Wire.optional(object, "terminal_id");
        if (!Wire.isMissing(rawTerminalId)) {
            builder.terminalId(rawTerminalId == null ? null : Wire.string(rawTerminalId, "CreateTerminalRequest.terminal_id"));
        }
        Object rawWorkspace = Wire.optional(object, "workspace");
        if (!Wire.isMissing(rawWorkspace)) {
            builder.workspace(rawWorkspace == null ? null : Wire.uint64(rawWorkspace, "CreateTerminalRequest.workspace"));
        }
        Object rawWorkspaceName = Wire.optional(object, "workspace_name");
        if (!Wire.isMissing(rawWorkspaceName)) {
            builder.workspaceName(rawWorkspaceName == null ? null : Wire.string(rawWorkspaceName, "CreateTerminalRequest.workspace_name"));
        }
        return builder.build();
    }

    @Override
    public Map<String, Object> toWire() {
        LinkedHashMap<String, Object> object = new LinkedHashMap<>();
        Wire.put(object, "argv", argv);
        Wire.put(object, "cols", cols);
        Wire.put(object, "command", command);
        Wire.put(object, "create_workspace", createWorkspace);
        Wire.put(object, "cwd", cwd);
        Wire.put(object, "detached", detached);
        Wire.put(object, "env", env);
        Wire.put(object, "expected_generation", expectedGeneration);
        Wire.put(object, "expected_revision", expectedRevision);
        Wire.put(object, "keep", keep);
        Wire.put(object, "key", key);
        Wire.put(object, "mutation_id", mutationId);
        Wire.put(object, "name", name);
        Wire.put(object, "origin", origin);
        Wire.put(object, "place", place);
        Wire.put(object, "rows", rows);
        Wire.put(object, "shell_args", shellArgs);
        Wire.put(object, "terminal_id", terminalId);
        Wire.put(object, "workspace", workspace);
        Wire.put(object, "workspace_name", workspaceName);
        return Collections.unmodifiableMap(object);
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof CreateTerminalRequest that)) return false;
        return Objects.equals(argv, that.argv) && Objects.equals(cols, that.cols) && Objects.equals(command, that.command) && Objects.equals(createWorkspace, that.createWorkspace) && Objects.equals(cwd, that.cwd) && Objects.equals(detached, that.detached) && Objects.equals(env, that.env) && Objects.equals(expectedGeneration, that.expectedGeneration) && Objects.equals(expectedRevision, that.expectedRevision) && Objects.equals(keep, that.keep) && Objects.equals(key, that.key) && Objects.equals(mutationId, that.mutationId) && Objects.equals(name, that.name) && Objects.equals(origin, that.origin) && Objects.equals(place, that.place) && Objects.equals(rows, that.rows) && Objects.equals(shellArgs, that.shellArgs) && Objects.equals(terminalId, that.terminalId) && Objects.equals(workspace, that.workspace) && Objects.equals(workspaceName, that.workspaceName);
    }

    @Override
    public int hashCode() { return Objects.hash(argv, cols, command, createWorkspace, cwd, detached, env, expectedGeneration, expectedRevision, keep, key, mutationId, name, origin, place, rows, shellArgs, terminalId, workspace, workspaceName); }

    @Override
    public String toString() { return "CreateTerminalRequest" + toWire(); }

    public static final class Builder {
        private Field<List<String>> argv = Field.omitted();
        private Field<Integer> cols = Field.omitted();
        private Field<String> command = Field.omitted();
        private Field<Boolean> createWorkspace = Field.omitted();
        private Field<String> cwd = Field.omitted();
        private Field<Boolean> detached = Field.omitted();
        private Field<Map<String, String>> env = Field.omitted();
        private Field<String> expectedGeneration = Field.omitted();
        private Field<UInt64> expectedRevision = Field.omitted();
        private Field<Boolean> keep = Field.omitted();
        private Field<String> key = Field.omitted();
        private Field<String> mutationId = Field.omitted();
        private Field<String> name = Field.omitted();
        private Field<String> origin = Field.omitted();
        private Field<WorkspaceCreatePlace> place = Field.omitted();
        private Field<Integer> rows = Field.omitted();
        private Field<List<String>> shellArgs = Field.omitted();
        private Field<String> terminalId = Field.omitted();
        private Field<UInt64> workspace = Field.omitted();
        private Field<String> workspaceName = Field.omitted();

        public Builder argv(List<String> value) {
            this.argv = Field.ofNullable(value);
            return this;
        }
        public Builder cols(Integer value) {
            this.cols = Field.ofNullable(value);
            return this;
        }
        public Builder command(String value) {
            this.command = Field.ofNullable(value);
            return this;
        }
        public Builder createWorkspace(Boolean value) {
            this.createWorkspace = Field.of(value);
            return this;
        }
        public Builder cwd(String value) {
            this.cwd = Field.ofNullable(value);
            return this;
        }
        public Builder detached(Boolean value) {
            this.detached = Field.of(value);
            return this;
        }
        public Builder env(Map<String, String> value) {
            this.env = Field.ofNullable(value);
            return this;
        }
        public Builder expectedGeneration(String value) {
            this.expectedGeneration = Field.ofNullable(value);
            return this;
        }
        public Builder expectedRevision(UInt64 value) {
            this.expectedRevision = Field.ofNullable(value);
            return this;
        }
        public Builder keep(Boolean value) {
            this.keep = Field.of(value);
            return this;
        }
        public Builder key(String value) {
            this.key = Field.ofNullable(value);
            return this;
        }
        public Builder mutationId(String value) {
            this.mutationId = Field.ofNullable(value);
            return this;
        }
        public Builder name(String value) {
            this.name = Field.ofNullable(value);
            return this;
        }
        public Builder origin(String value) {
            this.origin = Field.ofNullable(value);
            return this;
        }
        public Builder place(WorkspaceCreatePlace value) {
            this.place = Field.ofNullable(value);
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
        public Builder terminalId(String value) {
            this.terminalId = Field.ofNullable(value);
            return this;
        }
        public Builder workspace(UInt64 value) {
            this.workspace = Field.ofNullable(value);
            return this;
        }
        public Builder workspaceName(String value) {
            this.workspaceName = Field.ofNullable(value);
            return this;
        }
        public CreateTerminalRequest build() { return new CreateTerminalRequest(this); }
    }
}
