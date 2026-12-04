/// Shown by the CLI and in a Cloud chat that can mount only the first part of its folder.
pub(crate) fn projection_listing_limit() -> &'static str {
    let settings = crate::feature_flags::settings();
    let language = settings.as_ref().and_then(cmux_config::language::from_settings);
    match cmux_config::language::resolve(language, &[&super::system_locale()]) {
        "ar" => {
            "يحتوي هذا المجلد على عناصر أكثر مما تسمح به ذاكرة Mac المتاحة لإسقاطه. اختر مجلدًا أصغر."
        }
        "de" => {
            "Dieser Ordner hat zu viele Einträge für das Projektionslimit des Mac. Wähle einen kleineren Ordner."
        }
        "es" => {
            "Esta carpeta tiene demasiadas entradas para proyectarla dentro del límite de memoria del Mac. Elige una carpeta más pequeña."
        }
        "fr" => {
            "Ce dossier contient trop d’entrées pour être projeté dans la limite de mémoire du Mac. Choisissez un dossier plus petit."
        }
        "ja" => {
            "このフォルダは項目が多く、Mac のメモリ上限内で投影できません。より小さいフォルダを選んでください。"
        }
        "ko" => {
            "이 폴더에는 항목이 너무 많아 Mac의 메모리 한도 내에서 프로젝션할 수 없습니다. 더 작은 폴더를 선택하세요."
        }
        "zh-Hans" => {
            "此文件夹中的条目太多，无法在 Mac 的内存限额内完成投影。请选择一个较小的文件夹。"
        }
        "zh-Hant" => {
            "此資料夾中的項目太多，無法在 Mac 的記憶體上限內完成投影。請選擇較小的資料夾。"
        }
        _ => {
            "This folder has too many entries to project within the Mac's memory budget. Choose a smaller folder."
        }
    }
}
