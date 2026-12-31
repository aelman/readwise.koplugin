-- Copy to koreader/settings/filemanager_menu_order.lua to put Readwise Reader and Books to Readwise first in the Tools menu.
-- This replaces KOReader's built-in order for the Tools menu only; other menus are unchanged.
-- Plugins not listed here still appear (KOReader adds them automatically).
return {
    tools = {
        "readwise",
        "readwisebooks",
        "----------------------------",
        "read_timer",
        "calibre",
        "exporter",
        "statistics",
        "cloudstorage",
        "move_to_archive",
        "wallabag",
        "news_downloader",
        "text_editor",
        "profiles",
        "qrclipboard",
        "----------------------------",
        "more_tools",
    },
}
