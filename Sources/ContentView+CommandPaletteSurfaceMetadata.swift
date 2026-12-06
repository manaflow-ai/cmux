import Foundation

extension ContentView {
    func commandPaletteSurfaceKindLabel(for panelType: PanelType) -> String {
        switch panelType {
        case .terminal:
            return String(localized: "commandPalette.kind.terminal", defaultValue: "Terminal")
        case .browser:
            return String(localized: "commandPalette.kind.browser", defaultValue: "Browser")
        case .markdown:
            return String(localized: "commandPalette.kind.markdown", defaultValue: "Markdown")
        case .filePreview:
            return String(localized: "commandPalette.kind.filePreview", defaultValue: "File Preview")
        case .rightSidebarTool:
            return String(localized: "commandPalette.kind.rightSidebarTool", defaultValue: "Tool")
        case .customSidebar:
            return String(localized: "commandPalette.kind.customSidebar", defaultValue: "Custom Sidebar")
        case .simulator: return String(localized: "commandPalette.kind.simulator", defaultValue: "Simulator")
        case .androidEmulator: return String(localized: "commandPalette.kind.androidEmulator", defaultValue: "Android Emulator")
        case .agentSession:
            return String(localized: "commandPalette.kind.agentSession", defaultValue: "Agent")
        case .project:
            return String(localized: "commandPalette.kind.project", defaultValue: "Project")
        case .extensionBrowser:
            return String(localized: "sidebar.extensions.browser.title", defaultValue: "Sidebar Extensions")
        case .workspaceTodo:
            return String(localized: "commandPalette.kind.workspaceTodo", defaultValue: "Todos")
        case .coderouterGuide:
            return String(localized: "coderouter.guide.title", defaultValue: "coderouter")
        case .notifications:
            return String(localized: "notifications.title", defaultValue: "Notifications")
        case .cloudVMLoading:
            return String(localized: "commandPalette.kind.cloudVMLoading", defaultValue: "Cloud VM")
        case .mobilePairing:
            return String(localized: "command.mobileConnect.subtitle", defaultValue: "Tailscale")
        case .accountSignIn:
            return String(localized: "settings.section.account", defaultValue: "Account")
        case .cloudVPNSetup:
            return String(localized: "cloud.vpn.setup.title", defaultValue: "Cloud VPN")
        case .chief:
            return ChiefStrings.chiefName
        }
    }
    func commandPaletteSurfaceKeywords(for panelType: PanelType) -> [String] {
        switch panelType {
        case .terminal:
            return ["terminal", "shell", "console"]
        case .browser:
            return ["browser", "web", "page"]
        case .markdown:
            return ["markdown", "note", "preview"]
        case .filePreview:
            return ["file", "preview", "text", "pdf", "image", "audio", "video"]
        case .rightSidebarTool:
            return ["tool", "files", "find", "vault", "sidebar"]
        case .customSidebar:
            return ["custom", "sidebar", "pane"]
        case .simulator: return ["simulator", "iphone", "ipad", "ios"]
        case .androidEmulator: return ["android", "emulator", "avd", "pixel", "phone"]
        case .agentSession:
            return ["agent", "codex", "claude", "opencode", "react", "solid"]
        case .project:
            return ["project", "xcode", "build", "settings", "schemes", "targets"]
        case .extensionBrowser:
            return ["sidebar", "extensions", "extensionkit", "browser"]
        case .workspaceTodo:
            return ["todo", "todos", "checklist", "task", "status"]
        case .coderouterGuide:
            return ["coderouter", "guide", "help", "cloud", "accounts"]
        case .notifications:
            return ["notifications", "alerts", "feed"]
        case .cloudVMLoading:
            return ["cloud", "vm", "loading"]
        case .mobilePairing:
            return ContentView.commandPaletteMobileConnectKeywords
        case .accountSignIn:
            return ["account", "auth", "profile", "sign in"]
        case .cloudVPNSetup:
            return ["cloud", "vpn", "network", "private address"]
        case .chief:
            return ["chief", "home", "chat", "messages", "assistant", "agent"]
        }
    }
}
