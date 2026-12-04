local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Dispatcher = require("dispatcher")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local PlgState = require("Legado/PlgState")

PlgState.debug_enabled = lfs.attributes(DataStorage:getDataDir() .. "/LEGADO_DEBUG", "mode") == "file"

local Backend = require("Legado/Backend")
local Patcher = require("Legado.patches")
local DocumentRegistry = require("document/documentregistry")
local CreDocument = require("Legado/Document")
local EventHandlers = require("Legado.EventHandlers")
local Env = require("Legado.Helper.Env")

local Legado = WidgetContainer:extend({
    name = "开源阅读插件",
    library_view = nil,
})

function Legado:init()
    if not PlgState.plg_name then
        PlgState.plg_name = "legado"
        if self.path then
            local path = self.path:gsub("/+", "/")
            PlgState.plg_path = path
        end
    end
    if not Backend.settings_data then
        Backend:initialize(require("Legado.Skeleton.Callbacks").new())
    end
    if self.ui then
        EventHandlers:register(self)
        if self.ui.menu then
            self.ui.menu:registerToMainMenu(self)
        end
    end
    if not PlgState._global_registered then
        PlgState._global_registered = true
        self:registerDocumentRegistryAuxProvider()
        self:onDispatcherRegisterActions()
        CreDocument:register(DocumentRegistry)
    end
    Patcher.install(self, EventHandlers:readerEventRules(self))
end

function Legado:onDispatcherRegisterActions()
    Dispatcher:registerAction("show_legado_libraryview", {
        category = "none",
        event = "ShowLegadoLibraryView",
        title = _("Legado：书架"),
        general = true,
    })
    Dispatcher:registerAction("return_legado_chapterlisting", {
        category = "none",
        event = "ShowLegadoToc",
        title = _("Legado：返回目录"),
        reader = true,
    })
    Dispatcher:registerAction("show_legado_discovery", {
        category = "none",
        event = "ShowLegadoDiscovery",
        title = _("Legado：搜索与发现"),
        general = true,
    })
    Dispatcher:registerAction("show_legado_search", {
        category = "none",
        event = "ShowLegadoSearch",
        title = _("Legado：以书籍信息搜索"),
        reader = true,
    })
    Dispatcher:registerAction("refresh_legado_chapter", {
        category = "none",
        event = "RefreshLegadoChapter",
        title = _("Legado：强制刷新章节"),
        reader = true,
    })
    Dispatcher:registerAction("show_legado_queue_status", {
        category = "none",
        event = "ShowLegadoQueueStatus",
        title = _("Legado：后台任务"),
        reader = true,
    })
end

function Legado:isFileTypeSupported(file)
    return require("Legado/BookEntry").identify(file) ~= nil
end

function Legado:registerDocumentRegistryAuxProvider()
    DocumentRegistry:addAuxProvider({
        provider_name = "开源阅读",
        provider = "legado",
        order = 50,
        disable_file = true,
        disable_type = true,
    })
end

function Legado:addToMainMenu(menu_items)
    if not (self.ui and menu_items) then return end
    if not self.ui.document then
        local is_low_version = PlgState.is_low_version
        if is_low_version == nil then
            local ko_version = require("version"):getNormalizedCurrentVersion()
            is_low_version = (ko_version and ko_version < 202411000000)
            PlgState.is_low_version = is_low_version
        end
        local main_menu = {
            text = "Legado 书目(Koreader 版本低，建议升级)",
            sorting_hint = "search",
            help_txt = "本插件仅支持 2024.11 以上",
            callback = function() end,
        }
        if not is_low_version and self.genMainMenuItems then
            main_menu = self:genMainMenuItems(self.ui)
        end
        menu_items.Legado_main = main_menu
    elseif self.ui.document.file and self.ui.name == "ReaderUI" and self.initializeFromReaderUI then
        self:initializeFromReaderUI(self.ui.document, menu_items)
    end
end

function Legado:openLibraryView()
    self.library_view = require("Legado/LibraryView"):fetchAndShow()
    UIManager:nextTick(function()
        Backend:backupDbIfDue()
        Backend:checkOta()
    end)
end

function Legado:isCachePath(file_path, instance)
    if not (file_path and instance) then instance = self.ui end
    return Env.is_legado_book(file_path, instance)
end

function Legado:isSkeletonEpub(file_path, instance)
    if not (file_path and instance) then instance = self.ui end
    return Env.is_legado_skeleton_epub(file_path, instance)
end

return Legado
