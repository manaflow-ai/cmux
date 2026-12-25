//! The Linux session service's two manual startup paths. Both commands
//! run on the host as the same user. Neither changes the installation.

use cmux_server_core::units::session_argv;

/// A fresh install invokes the downloaded cmux by absolute path. Its
/// directory may only be on PATH in the user's *next* shell.
pub(super) fn install_hint(session: &str) -> String {
    let binary = std::env::current_exe().ok().and_then(|exe| {
        if exe.file_name()? != "cmux" {
            return None;
        }
        let path = std::env::var_os("PATH").unwrap_or_default();
        let bin_dir = exe.parent()?;
        if std::env::split_paths(&path).any(|dir| dir == bin_dir) {
            return None;
        }
        let name = exe.to_str()?;
        if name.chars().any(char::is_control) {
            return None;
        }
        Some(format!("'{}'", name.replace('\'', "'\\''")))
    });
    manual_session(binary.as_deref().unwrap_or("cmux"), session)
}

/// `session` is the default or a name already validated by the unit renderer.
pub(crate) fn manual_session(binary: &str, session: &str) -> String {
    let ensure = format!("{binary} daemon ensure --session {session}");
    let start = session_argv(binary, session).join(" ");
    let locale = ["LC_ALL", "LC_MESSAGES", "LANG"]
        .into_iter()
        .find_map(|key| std::env::var(key).ok().filter(|v| !v.is_empty()))
        .unwrap_or_default()
        .to_ascii_lowercase()
        .replace('_', "-");
    match locale.split(['-', '.', '@']).next().unwrap_or_default() {
        "de" => format!(
            "Ohne systemd-Benutzermanager unter Linux startet `{ensure}` die Sitzung auf dem Host oder verwendet die laufende Sitzung. Kein automatischer Start beim Booten. Im Vordergrund mit einem Prozessmanager: `{start}`"
        ),
        "fr" => format!(
            "Sous Linux sans gestionnaire utilisateur systemd, lancez `{ensure}` sur l’hôte pour démarrer ou réutiliser la session. Elle ne démarre pas au redémarrage. Au premier plan avec un superviseur, utilisez `{start}`"
        ),
        "es" => format!(
            "En Linux sin un gestor de usuario de systemd, ejecuta `{ensure}` en el equipo para iniciar o reutilizar la sesión. No se iniciará al arrancar el equipo. Para ejecutarla en primer plano con un supervisor, usa `{start}`"
        ),
        "ar" => format!(
            "على Linux دون مدير مستخدم systemd، شغّل `{ensure}` على المضيف لبدء الجلسة أو إعادة استخدامها. لن تبدأ تلقائيًا عند الإقلاع. لتشغيلها في المقدمة تحت إشراف مدير عمليات، استخدم `{start}`"
        ),
        "ko" => format!(
            "systemd 사용자 관리자가 없는 Linux에서는 호스트에서 `{ensure}` 명령으로 세션을 시작하거나 재사용하세요. 부팅 시 자동으로 시작되지 않습니다. 프로세스 관리자로 포그라운드에서 실행하려면 `{start}`"
        ),
        "ja" => format!(
            "systemd ユーザーマネージャーのない Linux では、ホストで `{ensure}` を実行してセッションを開始または再利用します。起動時には自動で開始されません。プロセス管理ツールでフォアグラウンド実行する場合は `{start}`"
        ),
        "zh" if locale.contains("hant")
            || locale.starts_with("zh-tw")
            || locale.starts_with("zh-hk") =>
        {
            format!(
                "在沒有 systemd 使用者管理員的 Linux 主機上，執行 `{ensure}` 以啟動或沿用工作階段。開機時不會自動啟動。若要透過程序管理工具在前景執行，請使用 `{start}`"
            )
        }
        "zh" => format!(
            "在没有 systemd 用户管理器的 Linux 主机上，运行 `{ensure}` 启动或复用会话。开机时不会自动启动。如需通过进程管理工具在前台运行，请使用 `{start}`"
        ),
        _ => format!(
            "On Linux without a systemd user manager, run `{ensure}` on the host to start or reuse the session. It won’t start at boot. For a foreground process under your own supervisor, use `{start}`"
        ),
    }
}
