/// Refusals of a space's terminal defaults, its computer and its folder (Set Space Terminal Defaults…,
/// Set Space Computer…, Set Space Folder…).
nonisolated extension RefusalStrings {
    public static var spaceEnvMustBeObject: String { text("rooms.refusal.envMustBeObject", "env must be a JSON object of strings") }
    public static var spaceDefaultsMustBeText: String {
        text("rooms.refusal.defaultsMustBeText", "cwd and env take text; pass one empty (--cwd= or --env=) to clear it")
    }
    public static var spaceCwdMustBeAbsolute: String { text("rooms.refusal.cwdMustBeAbsolute", "cwd must be an absolute directory or start with ~") }
    /// A folder for a space on another computer that is not a full path there (`~` there is not this Mac's).
    public static var spaceFolderMustBeFullPath: String {
        text("refusal.space.folderMustBeFullPath", "This space runs on another computer: its folder must be a full path there, starting with /.")
    }
    public static var spaceComputerRequired: String {
        text("refusal.space.computerRequired", "Name the space's computer: local for This Mac, or a host such as user@host.")
    }
    public static var spaceFolderRequired: String {
        text("refusal.space.folderRequired", "Name a folder on the space's computer, or pass an empty folder to clear it.")
    }
}
