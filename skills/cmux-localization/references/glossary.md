# cmux UI glossary

One term per concept, in every shipped language. New and changed strings use these words; a reviewer
checks a translation against this table before anything else. The values are the ones cmux's catalogs
already use most (Apple's macOS wording where macOS has the word: Japanese 設定, ウインドウ, Finder で表示).

## Never translated

Product, brand, model and harness names stay as written in every language. They are listed in
`scripts/l10n-allowlist.json` (`brandNames`, `patterns`), which `scripts/cmux-next/check-web-literals.mjs` reads, so a literal made only of
those names (and punctuation) is not a missing translation:

cmux, cmux NEXT, Chief, Computer Use (cmux Computer Use), Claude, Claude Code, Codex, ChatGPT, Gemini, Cursor,
OpenCode, Antigravity, GitHub, GitHub CLI, Finder, macOS, iMessage, model names (Opus 5.5, GPT-6.2 Sol, Gemini 4 Neon, ...).

## Writing rules

- Rewrite each message the way a native macOS app in that language says it; never word for word.
- One key per whole sentence. Never build a sentence from fragments in code: a translation must be free to
  reorder words around `{name}` / `%@` placeholders.
- Counts use plural variants (`key#one`, `key#other`, ... in web tables; plural variations in catalogs); durations
  use the locale's own unit words (`5秒`, `5 秒`, `5 s`).
- Status phrases are idiomatic: "Working for 5s" is 作業中 5秒 (ja), 处理中 5 秒 (zh-Hans), not a literal "worked for".
- Japanese and Chinese drop the ellipsis space; German and Norwegian keep Apple's `Wird geladen …` spacing.

## Key terms

| English | ja | zh-Hans | zh-Hant | ko | de | fr | es | it | pt-BR | ru | uk | pl | tr | ar | vi | th | nb | da | bs | km |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Settings | 設定 | 设置 | 設定 | 설정 | Einstellungen | Réglages | Ajustes | Impostazioni | Ajustes | Настройки | Налаштування | Ustawienia | Ayarlar | الإعدادات | Cài đặt | การตั้งค่า | Innstillinger | Indstillinger | Postavke | ការកំណត់ |
| Workspace | ワークスペース | 工作区 | 工作區 | 작업 공간 | Arbeitsbereich | Espace de travail | Espacio de trabajo | Area di lavoro | Espaço de trabalho | Рабочее пространство | Робочий простір | Obszar roboczy | Çalışma alanı | مساحة العمل | Không gian làm việc | เวิร์กสเปซ | Arbeidsområde | Arbejdsområde | Radni prostor | កន្លែងធ្វើការ |
| Agent | エージェント | 智能体 | 代理 | 에이전트 | Agent | Agent | Agente | Agente | Agente | Агент | Агент | Agent | Ajan | الوكيل | Tác tử | เอเจนต์ | Agent | Agent | Agent | ភ្នាក់ងារ |
| Chat | チャット | 聊天 | 聊天 | 채팅 | Chat | Conversation | Chat | Chat | Chat | Чат | Чат | Czat | Sohbet | المحادثة | Cuộc trò chuyện | แชท | Chat | Chat | Chat | ការជជែក |
| Terminal | ターミナル | 终端 | 終端機 | 터미널 | Terminal | Terminal | Terminal | Terminale | Terminal | Терминал | Термінал | Terminal | Terminal | الطرفية | Thiết bị đầu cuối | เทอร์มินัล | Terminal | Terminal | Terminal | ទែមីណាល់ |
| Browser | ブラウザ | 浏览器 | 瀏覽器 | 브라우저 | Browser | Navigateur | Navegador | Browser web | Navegador | Браузер | Браузер | Przeglądarka | Tarayıcı | المتصفح | Trình duyệt | เบราว์เซอร์ | Nettleser | Browser | Preglednik | កម្មវិធីរុករក |
| Tab | タブ | 标签页 | 分頁 | 탭 | Tab | Onglet | Pestaña | Scheda | Aba | Вкладка | Вкладка | Karta | Sekme | علامة تبويب | Thẻ | แท็บ | Fane | Fane | Kartica | ផ្ទាំង |
| Pane | ペイン | 窗格 | 窗格 | 창 | Bereich | Volet | Panel | Riquadro | Painel | Панель | Панель | Panel | Bölme | جزء | Ngăn | บานหน้าต่าง | Rute | Rude | Okno | ផ្ទាំង |
| Folder | フォルダ | 文件夹 | 資料夾 | 폴더 | Ordner | Dossier | Carpeta | Cartella | Pasta | Папка | Папка | Folder | Klasör | المجلد | Thư mục | โฟลเดอร์ | Mappe | Mappe | Mapa | ថត |
| File | ファイル | 文件 | 檔案 | 파일 | Datei | Fichier | Archivo | File | Arquivo | Файл | Файл | Plik | Dosya | ملف | Tệp | ไฟล์ | Fil | Fil | Datoteka | ឯកសារ |
| Model | モデル | 模型 | 模型 | 모델 | Modell | Modèle | Modelo | Modello | Modelo | Модель | Модель | Model | Model | النموذج | Mô hình | โมเดล | Modell | Model | Model | ម៉ូដែល |
| Account | アカウント | 账户 | 帳號 | 계정 | Konto | Compte | Cuenta | Account | Conta | Аккаунт | Обліковий запис | Konto | Hesap | الحساب | Tài khoản | บัญชี | Konto | Konto | Račun | គណនី |
| Team | チーム | 团队 | 團隊 | 팀 | Team | Équipe | Equipo | Gruppo | Equipe | Команда | Команда | Zespół | Ekip | الفريق | Nhóm | ทีม | Team | Team | Tim | ក្រុម |
| Window | ウインドウ | 窗口 | 視窗 | 윈도우 | Fenster | Fenêtre | Ventana | Finestra | Janela | Окно | Вікно | Okno | Pencere | النافذة | Cửa sổ | หน้าต่าง | Vindu | Vindue | Prozor | បង្អួច |
| Appearance | 外観 | 外观 | 外觀 | 모양 | Erscheinungsbild | Apparence | Apariencia | Aspetto | Aparência | Оформление | Вигляд | Wygląd | Görünüm | المظهر | Giao diện | ลักษณะที่ปรากฏ | Utseende | Udseende | Izgled | រូបរាង |
| Search | 検索 | 搜索 | 搜尋 | 검색 | Suchen | Rechercher | Buscar | Cerca | Pesquisar | Поиск | Пошук | Szukaj | Ara | بحث | Tìm kiếm | ค้นหา | Søk | Søg | Pretraži | ស្វែងរក |
| Open | 開く | 打开 | 打開 | 열기 | Öffnen | Ouvrir | Abrir | Apri | Abrir | Открыть | Відкрити | Otwórz | Aç | فتح | Mở | เปิด | Åpne | Åbn | Otvori | បើក |
| Save | 保存 | 保存 | 儲存 | 저장 | Sichern | Enregistrer | Guardar | Salva | Salvar | Сохранить | Зберегти | Zapisz | Kaydet | حفظ | Lưu | บันทึก | Lagre | Gem | Sačuvaj | រក្សាទុក |
| Cancel | キャンセル | 取消 | 取消 | 취소 | Abbrechen | Annuler | Cancelar | Annulla | Cancelar | Отмена | Скасувати | Anuluj | Vazgeç | إلغاء | Hủy | ยกเลิก | Avbryt | Annuller | Otkaži | បោះបង់ |
| Done | 完了 | 完成 | 完成 | 완료 | Fertig | Terminé | Listo | Fine | Concluído | Готово | Готово | Gotowe | Bitti | تم | Xong | เสร็จแล้ว | Ferdig | Færdig | Gotovo | រួចរាល់ |
| Edit | 編集 | 编辑 | 編輯 | 편집 | Bearbeiten | Modifier | Editar | Modifica | Editar | Изменить | Редагувати | Edytuj | Düzenle | تعديل | Sửa | แก้ไข | Rediger | Rediger | Uredi | កែសម្រួល |
| Delete | 削除 | 删除 | 刪除 | 삭제 | Löschen | Supprimer | Eliminar | Elimina | Excluir | Удалить | Видалити | Usuń | Sil | حذف | Xóa | ลบ | Slett | Slet | Izbriši | លុប |
| Remove | 削除 | 移除 | 移除 | 제거 | Entfernen | Supprimer | Quitar | Rimuovi | Remover | Удалить | Вилучити | Usuń | Kaldır | إزالة | Xóa | ลบ | Fjern | Fjern | Ukloni | ដកចេញ |
| Copy | コピー | 拷贝 | 拷貝 | 복사 | Kopieren | Copier | Copiar | Copia | Copiar | Копировать | Копіювати | Kopiuj | Kopyala | نسخ | Sao chép | คัดลอก | Kopier | Kopiér | Kopiraj | ចម្លង |
| Refresh | 更新 | 刷新 | 重新整理 | 새로 고침 | Aktualisieren | Actualiser | Actualizar | Aggiorna | Atualizar | Обновить | Оновити | Odśwież | Yenile | تحديث | Làm mới | รีเฟรช | Oppdater | Opdater | Osvježi | ផ្ទុកឡើងវិញ |
| Back | 戻る | 返回 | 返回 | 뒤로 | Zurück | Retour | Atrás | Indietro | Voltar | Назад | Назад | Wstecz | Geri | رجوع | Quay lại | ย้อนกลับ | Tilbake | Tilbage | Nazad | ថយក្រោយ |
| Preview | プレビュー | 预览 | 預覽 | 미리보기 | Vorschau | Aperçu | Vista previa | Anteprima | Pré-visualização | Предпросмотр | Попередній перегляд | Podgląd | Önizleme | معاينة | Xem trước | ตัวอย่าง | Forhåndsvisning | Forhåndsvisning | Pregled | មើលជាមុន |
| Loading… | 読み込み中… | 正在载入… | 正在載入… | 불러오는 중… | Wird geladen … | Chargement… | Cargando… | Caricamento… | Carregando… | Загрузка… | Завантаження… | Wczytywanie… | Yükleniyor… | جارٍ التحميل… | Đang tải… | กำลังโหลด… | Laster inn … | Indlæser… | Učitavanje… | កំពុងផ្ទុក… |
| Sign In | サインイン | 登录 | 登入 | 로그인 | Anmelden | Se connecter | Iniciar sesión | Accedi | Entrar | Войти | Увійти | Zaloguj się | Oturum Aç | تسجيل الدخول | Đăng nhập | ลงชื่อเข้าใช้ | Logg på | Log ind | Prijava | ចូល |
| Reveal in Finder | Finder で表示 | 在访达中显示 | 在 Finder 中顯示 | Finder에서 보기 | Im Finder zeigen | Afficher dans le Finder | Mostrar en el Finder | Mostra nel Finder | Mostrar no Finder | Показать в Finder | Показати у Finder | Pokaż w Finderze | Finder’da Göster | إظهار في Finder | Hiện trong Finder | แสดงใน Finder | Vis i Finder | Vis i Finder | Prikaži u Finderu | បង្ហាញក្នុង Finder |
| Advanced | 詳細 | 高级 | 進階 | 고급 | Erweitert | Avancé | Avanzado | Avanzate | Avançado | Дополнительно | Додатково | Zaawansowane | Gelişmiş | متقدم | Nâng cao | ขั้นสูง | Avansert | Avanceret | Napredno | កម្រិតខ្ពស់ |
| New Folder | 新規フォルダ | 新建文件夹 | 新增資料夾 | 새로운 폴더 | Neuer Ordner | Nouveau dossier | Nueva carpeta | Nuova cartella | Nova pasta | Новая папка | Нова папка | Nowy folder | Yeni Klasör | مجلد جديد | Thư mục mới | โฟลเดอร์ใหม่ | Ny mappe | Ny mappe | Nova mapa | ថតថ្មី |
| Manage… | 管理… | 管理… | 管理⋯ | 관리… | Verwalten … | Gérer… | Gestionar… | Gestisci… | Gerenciar… | Управлять… | Керувати… | Zarządzaj… | Yönet… | إدارة… | Quản lý… | จัดการ… | Administrer … | Administrer… | Upravljaj… | គ្រប់គ្រង… |
| Local storage | ローカルストレージ | 本地存储 | 本機儲存空間 | 로컬 저장 공간 | Lokaler Speicher | Stockage local | Almacenamiento local | Archiviazione locale | Armazenamento local | Локальное хранилище | Локальне сховище | Pamięć lokalna | Yerel depolama | التخزين المحلي | Bộ nhớ cục bộ | พื้นที่จัดเก็บในเครื่อง | Lokal lagring | Lokal lagerplads | Lokalna pohrana | ទំហំផ្ទុកក្នុងម៉ាស៊ីន |
| Thinking | 考え中 | 思考中 | 思考中 | 생각 중 | Denkt nach | Réflexion | Pensando | Sto pensando | Pensando | Думает | Думає | Myślenie | Düşünüyor | يفكّر | Đang suy nghĩ | กำลังคิด | Tenker | Tænker | Razmišlja | កំពុងគិត |
| Working for {time} | 作業中 {time} | 处理中 {time} | 處理中 {time} | 작업 중 {time} | Arbeitet seit {time} | Travaille depuis {time} | Trabajando durante {time} | Al lavoro da {time} | Trabalhando há {time} | Работает {time} | Працює {time} | Pracuje od {time} | {time} süredir çalışıyor | يعمل منذ {time} | Đang làm việc {time} | กำลังทำงาน {time} | Jobber i {time} | Arbejder i {time} | Radi {time} | កំពុងធ្វើការ {time} |
| Worked for {time} | 作業時間 {time} | 已处理 {time} | 已處理 {time} | {time} 동안 작업함 | Gearbeitet für {time} | A travaillé pendant {time} | Trabajó durante {time} | Ha lavorato per {time} | Trabalhou por {time} | Работал {time} | Працював {time} | Pracował przez {time} | Şu kadar çalıştı: {time} | عمل لمدة {time} | Đã làm việc trong {time} | ทำงานเป็นเวลา {time} | Jobbet i {time} | Arbejdede i {time} | Radio {time} | បានធ្វើការរយៈពេល {time} |
