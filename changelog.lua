-- Post-update "What's New" bullet lists, keyed by version string.
-- Add an entry for each release with noteworthy changes.
-- Omit a version to show no changelog on that update.
--
-- Example:
-- ["0.1.0"] = {
--     "New feature added",
--     "Bug fix for ...",
-- },

return {
    ["1.0.0"] = {
        -- Quick Actions
        "Quick Actions: Built-in actions (WiFi, night mode, rotate, screenshot, continue reading, search, restart, quit, power, HTTP server, font list, etc.)",
        "Quick Actions: Custom actions (folders, collections, plugins, system actions, recorded menu actions)",
        "Quick Actions: Icon picker with Nerd Font and SVG/PNG support",
        "Quick Actions: System icon override and UI font switcher",
        "Quick Actions: Interface filter to show/hide actions based on current view (File Manager/Reader)",
        "Quick Actions: Customizable panel with button shapes, sizes, labels, and sliders (frontlight/warmth)",
        "Quick Actions: Bottom navigation bar with configurable tabs, styles, and colors",

        -- Cover Visual Enhancements
        "Cover Visuals: Placeholder covers (simple/gradient) with title/author",
        "Cover Visuals: Badges (favorite, progress, NEW, page count, format)",
        "Cover Visuals: Rounded corners and unified aspect ratio (3:4/2:3)",
        "Cover Visuals: Folder cover previews (Gallery/Stack/Normal/None)",
        "Cover Visuals: Title/author below cover, title banner on cover",

        -- Cloze Mode
        "Cloze Mode: Mask annotations (highlights, underlines, strikeouts, inversions)",
        "Cloze Mode: Three toggle modes (double-tap, single-tap block menu, single-tap show menu)",

        -- Header & Footer
        "Header & Footer: Display time, page numbers, progress, chapter info, author, title, battery",
        "Header & Footer: Customizable positions, font face/size/bold, padding, offsets",

        -- General
        "Unified settings management with configuration stored in quickui.lua",
        "Gesture support: Quick Actions Panel, Settings, Cover Settings, Toggle Cloze Mode",
        "Online update: Check for updates from GitHub (Latest/Pre-release) and Gitee",
        "i18n support: Chinese translation included",
        "Inspired by SimpleUI, ZenUI, and ShortcutsToolbar",
    },
    ["1.0.1"] = {
        "fix(bottombar): clean up old instance before rebuild to fix overlap",
    },
    ["1.0.2"] = {
        "feat(bottombar): add overlap toggle for reader view",
        "fix(qa_settings): hide Remove button when creating new custom action",
        "fix(main): read plugin version from _meta.lua dynamically",
        "i18n: add translations for overlap mode",
    },
    ["1.0.3"] = {
        "Expose QuickUI bottom bar height globally for SimpleUI compatibility",
        "Ddisable auto-keyboard popup on action edit dialogs to prevent accidental triggers",
        "Display release notes when new version is found",
        "Remove the name field to be compatible with KOReader v2026.07",
    },
["1.0.4"] = {
    "Fix crash when removing last bottom bar tab (empty tab list handling)",
    "Fix residual touch handler when removing the rightmost bottom bar tab",
    "Fix Deselect All not showing when bottom bar tab count reaches max limit",
    "Move Remove button next to Save in built-in action edit dialog",
    "Adjust title and author font size in list view",
    "Fix placeholder cover dim effect not showing when selected in filemanager",
    "Add 'Hide in PDF' option for bottom bar",
    "Improve Chinese translations",
},
["1.0.5"] = {
    "Fix: prevent layout corruption when rotating screen",
    "Added bottombar to history/collections/favorites",
},
["1.0.6"] = {
    "Header & Footer: fix crash when tapping an item inside the menu",
    "Icon picker: optimize search logic and rework showIconPicker to fix crashes on Android",
    "Icon picker: add label toggle (eye / eye-off) to show or hide icon names in the grid",
    "Quick Actions editor: add 'New' and 'Action Pool' buttons to action edit dialogs",
    "Quick Actions editor: refresh panel and bottom bar immediately after add/remove/reorder",
    "Preset management: add 'Apply preset' to 'Action Pool' ( falls back to defaults if none)",
    "Bottom bar: fix missing bottom bar after screen rotation on Android",
    "Bottom bar: fix missing bottom bar when entering History/Collections from another fullscreen view",
    "Bottom bar: fix crash in History/Collections when handling tabs (add/move/sort/etc.)",
    "Bottom bar: fix touch zone residue after removing the rightmost tab in History/Collections",
    "Bottom bar: improve bottom bar show/hide experience in ReaderUI",
    "Compatibility: Improved compatibility with SimpleUI Homescreen (see README or Plugin Info for setup details)",
    "Updates: fix occasional crash when checking for updates",
    },
["1.1.0"] = {
    "Vertical Bar: add vertical bar as quick menu (swipe to page or move,long-press to edit/add buttons, open the settings menu)",
    "Quick Actions: improve the font list both in Font List、UI Font Switcher&HF font (font preview + recently-selected sorting)",
    "Quick Actions: add reader sliders as built-in action and dispatcher action(long-press to bring up a settings dialog, check the box to add it to the panel)",
    "Quick Actions: add more built-in actions for popular koplugins (find them in action pools)",
    "Quick Actions: auto-detect plugin availability for plugin-dependent actions — unavailable ones are greyed out with a ✗ in the add menu, skipped by Select All, filtered out of Panel / Bottom Bar / Vertical Bar, and show a notification when tapped",
    "Quick Actions: cascade-delete custom action from all bars to avoid orphaned ids",
    "Panel: fix accidental touch issue in slider and refactor the slider menu(long-press slider to add more)",    
    "Panel: add pagination (default 3 rows per page-can be changed by tab +/-) with chevron pager and swipe to flip pages; remove the 66-button cap",
    "Cover: show status icons on the progress badge at 0% and 100%",
    "Cover: support SimpleUI virtual paths for folder covers (Mosaic & List)",
    "Cover: skip CoverBrowser-dependent patches when CoverBrowser is not installed, so QuickUI loads normally without it",
    "Header & Footer: hide footer while the QuickUI bottom bar is shown in the reader",
    "Bottom bar: rework injection to live inside Menu's footer instead of wrapping the widget tree, so it now also works on the Collections list, the collection folder list and any other Menu-based screen",
    "Bottom bar: attach bottom bar to ReaderFooter, fix flicker and progress misplacement in Reader",
    "Bottom bar: add dispatcher action-toggle bottom bar in reader",
    "i18n: improve Chinese translation",
},
["1.1.1"] = {
    "Bottom bar: inject the bar as a child widget of ReaderFooter's footer_content, alongside the native footer content",
    "Bottom bar: clear Reader touch zones immediately when 'Show in Reader' is turned off",
    "Bottom bar: only reflow the reader when the bar height actually changes, fixing the flicker on opening a book",
    "Bottom bar: refresh the SimpleUI homescreen bar immediately when tabs are added or removed",
    "Header & Footer: fix thumbnail generation failure by skipping the header/footer overlay on off-screen buffers (thumbnails, Book Map, Page Browser)",
    "Vertical Bar: Remove invalid file references to avoid possible crashes",
},
["1.2.0"] = {
    -- Metadata module
    "Metadata: new module for editing book metadata (title, authors, series, genres, language, publisher, description)",
    "Metadata: embedded EPUB metadata read/write with OPF parsing and transactional recovery",
    "Metadata: non-EPUB books store metadata in a sidecar file",
    "Metadata: long-press a book to open \"Edit metadata\" in FileManager",
    "Metadata: online metadata sources — Douban, Google Books, Hardcover, Open Library",
    "Metadata: provider picker with per-provider API key configuration, editable search query, and paged result preview",
    "Metadata: apply results field-by-field; manually edited fields are preserved",
    "Metadata: restore previous metadata (EPUB only, one-step undo)",
    "Metadata: Dispatcher action QuickUI_EditMetadata for gesture / shortcut binding",
    "Metadata: new \"Metadata Settings\" submenu under QuickUI, with an \"Enable Metadata Editor\" toggle",
    "Metadata: configurable via the standard preset system (save / apply / reset)",
},
 ["1.2.1"] = {
    "Metadata: add WeRead as an online metadata source",
    "Metadata: add editable 'Published' (publish date) field",
    "Metadata: improve Chinese translations",
    "Metadata: add custom cover editor (pick from device, search online, or remove custom cover)",
},
 ["1.2.2"] = {
    "Quick Actions: Add built-in action(FanQie-fetchlocalreview、ToggleReadingOrder、Page Scrubber)",
    "Reader Sliders: Add Profiles section — apply, create, and delete KOReader profiles directly from the sliders popup",
    "Reader Sliders: Add Document settings section — Reset document settings to default, and Save document settings as default",
    "Reader Sliders: Style Tweaks section is now collapsible",
},
["1.2.3"] = {
    "Metadata: WeRead provider auto-updates skill_version from upgrade_info, no longer discards search results on upgrade notice",
    "Metadata: Cover Editor asks for the API key inline and continues the cover search instead of redirecting to Settings",
},
["1.2.4"] = {
    "Reader Sliders: add reading background settings with customizable transparency",
},
["1.2.5"] = {
    "Panel: add Book Switcher to quickly switch to other books",
},
["1.2.6"] = {
    "Quick Actions: update built-in action pool (ink-away, Page Scrubber, Book, FanQie)",
    "Dispatcher: trim QuickUI's registered system actions",
    "Defaults: adjust default buttons and their order for the top panel, bottom bar and vertical bar",
    "Reader menu: stop moving the 'File manager' tab to the end, keep KOReader's native order",
    "Icon Picker: fix Nerd Font glyph overflow on Kindle Scribe",
    "Book Switcher: change max history books to 10",
    "i18n: deduplicate zh_CN.po entries, add Russian translation",
},
["1.2.7"] = {
    "Reading Background: fix flicker when opening a book",
    "Reading Background: night mode now blends at least 60% black",
    "Reading Background: setting per-book transparency to 0 now resets to the global transparency",
},
["1.3.0"] = {
    "动作池：增加月读插件、inkaway 插件相关内置动作",
    "动作池：增加页面浏览（网格 / 简单网格）视图，阅读底部上滑显示缩略图",
    "阅读滑块：重组板块为页签样式（左右滑动可循环切换页签），添加图片微调（可自适应块图及行内图）、添加表格微调（可单独设置表格不缩进），添加 PDF 类文档专属排版设置",
    "顶部面板：亮度及色温滑块与阅读滑块统一样式",
    "更新：确保版本列表排序新优先于旧，正式优先于预发布",
    "兜底保护：增加防止 Nerd Font 图标因找不到字体文件而崩溃，及其他防护",
    "Quick Actions：add built-in actions for the Moon (月读) and Ink Away plugins",
    "Quick Actions：add Page Preview (Grid / Simple Grid); swiping up from the bottom of a book now shows page thumbnails",
    "Reader Sliders：reorganized into tabs (left / right swipe cycles through them); added Image tweaks (auto-fit block and inline images), Table tweaks (optionally remove table indentation), and dedicated layout settings for PDF-class documents",
    "Top Panel：brightness and warmth sliders now share the same look as the reader sliders",
    "Update：the version list is now sorted newest first, with stable releases before pre-releases",
    "Stability：prevent a crash when a Nerd Font icon cannot find its font file, plus other safeguards",
},
}