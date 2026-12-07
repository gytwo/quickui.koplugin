--[[
QuickUI - Quick Actions Registry

Registers all built-in actions (WiFi, night mode, screenshot, etc.)
and provides action execution, lookup, and management functions.

Original: 2-quickactions.lua (action registration and execution)
]]

local logger = require("logger")
local _ = require("gettext")
local Blitbuffer = require("ffi/blitbuffer")
local Screen = require("device").screen
local Device = require("device")
local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local Dispatcher = require("dispatcher")
local BD = require("ui/bidi")
local T = require("ffi/util").template
local util = require("util")

local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InputDialog = require("ui/widget/inputdialog")
local SpinWidget = require("ui/widget/spinwidget")
local SortWidget = require("ui/widget/sortwidget")

local Utils = require("qui_utils")
local icon_picker = require("qui_actions/qa_icon_picker")
local settings_icon = icon_picker.nerdIconChar("nerd:E73A") or "⚙️"

local QA = {}
QA._registered = false

QA.nerdIconChar = icon_picker.nerdIconChar

-- ============================================================
-- Action Registry
-- ============================================================

local ACTION_REGISTRY = {}
local ACTION_ORDER = {}
local _wifi_optimistic = nil

-- ============================================================
-- Helper
-- ============================================================

-- Network Manager Helper
local function getNetworkMgr()
    local ok, nm = pcall(require, "ui/network/manager")
    return ok and nm or nil
end

-- Check whether a koplugin is currently loaded
local function isPluginLoaded(key)
    local ok, loader = pcall(require, "pluginloader")
    return ok and loader and loader.loaded_plugins
        and loader.loaded_plugins[key] ~= nil
end

-- Return an availability closure for registerAction's 7th argument
local function pluginAvailable(key)
    return function() return isPluginLoaded(key) end
end

-- ============================================================
-- Action Registration
-- ============================================================

function QA.registerAction(id, label, icon, is_in_place, view, execute_fn, available_fn)
    ACTION_REGISTRY[id] = {
        label = label,
        icon = icon,
        is_in_place = is_in_place,
        view = view or "common",
        execute = execute_fn,
        available = available_fn, 
    }
    ACTION_ORDER[#ACTION_ORDER + 1] = id
end

-- ============================================================
-- Get Default View for Action Type
-- ============================================================

local function getDefaultViewForActionType(action_type, action_value)
    if action_type == "folder" or action_type == "collections" then
        return "filemanager"
    elseif action_type == "plugin" then
        return "common"
    elseif action_type == "dispatcher" then
        if not action_value then return "common" end
        local ok, DispatcherMod = pcall(require, "dispatcher")
        if ok and DispatcherMod then
            local settingsList
            local fn_idx = 1
            while true do
                local name, val = debug.getupvalue(DispatcherMod.registerAction, fn_idx)
                if not name then break end
                if name == "settingsList" then settingsList = val end
                fn_idx = fn_idx + 1
            end
            local def = settingsList and settingsList[action_value]
            if def then
                if def.filemanager then return "filemanager" end
                if def.reader or def.rolling or def.paging then return "reader" end
            end
        end
        return "common"
    elseif action_type == "menu" then
        if not action_value or type(action_value) ~= "table" then return "common" end
        return action_value.view or "common"
    end
    return "common"
end

QA.getDefaultViewForActionType = getDefaultViewForActionType

-- ============================================================
-- Get Action
-- ============================================================

function QA.getAction(id)
    local builtin_overrides = Utils.getTable("qa_common_builtin_overrides")
    if builtin_overrides[id] then
        return {
            label = builtin_overrides[id].label or (ACTION_REGISTRY[id] and ACTION_REGISTRY[id].label) or id,
            icon = builtin_overrides[id].icon or (ACTION_REGISTRY[id] and ACTION_REGISTRY[id].icon),
            is_in_place = ACTION_REGISTRY[id] and ACTION_REGISTRY[id].is_in_place or false,
            view = builtin_overrides[id].view or (ACTION_REGISTRY[id] and ACTION_REGISTRY[id].view) or "common",
            execute = ACTION_REGISTRY[id] and ACTION_REGISTRY[id].execute,
        }
    end

    if ACTION_REGISTRY[id] then
        local action = ACTION_REGISTRY[id]
        return {
            label = action.label,
            icon = action.icon,
            is_in_place = action.is_in_place,
            view = action.view or "common",
            execute = action.execute,
        }
    end

    local custom = Utils.getTable("qa_common_custom")
    local cfg = custom[id]
    if type(cfg) == "table" and cfg.label then
        local view = cfg.view
        if not view then
            if cfg.action_type == "menu" and cfg.menu_path and cfg.menu_path.view then
                view = cfg.menu_path.view
            else
                view = getDefaultViewForActionType(cfg.action_type, cfg.action_value or cfg.dispatcher_action)
            end
        end
        return {
            label = cfg.label,
            icon = cfg.icon,
            is_in_place = cfg.is_in_place or false,
            view = view,
            execute = function(ctx)
                if cfg.action_type == "folder" and cfg.action_value then
                    QA.executeFolderAction(cfg.action_value, ctx)
                elseif cfg.action_type == "collections" and cfg.action_value then
                    QA.executeCollectionsAction(cfg.action_value)
                elseif cfg.action_type == "plugin" and cfg.plugin_key then
                    local PluginScan = require("qui_actions/qa_plugin_scan")
                    PluginScan.executePlugin(cfg.plugin_key, cfg.plugin_method, ctx)
                elseif cfg.action_type == "dispatcher" and cfg.dispatcher_action then
                    QA.executeDispatcherAction(cfg.dispatcher_action, cfg.dispatcher_value or true, ctx)
                elseif cfg.action_type == "menu" and cfg.menu_path then
                    QA.executeMenuAction(cfg.menu_path, ctx)
                end
            end,
        }
    end

    return nil
end

-- ============================================================
-- Lookup unavailable built-in action ids
-- ============================================================
-- Whether an action is currently available
function QA.isActionAvailable(id)
    -- Custom actions are always available
    if Utils.getTable("qa_common_custom")[id] then
        return true
    end

    local reg = ACTION_REGISTRY[id]
    if not reg or not reg.available then
        return true   -- No available_fn declared -> always available
    end

    local ok, result = pcall(reg.available)
    return ok and result ~= false
end

-- Return the set of currently unavailable built-in action ids
function QA.getUnavailableActions()
    local set = {}
    for id, reg in pairs(ACTION_REGISTRY) do
        if reg.available and not QA.isActionAvailable(id) then
            set[id] = true
        end
    end
    return set
end

-- ============================================================
-- Action Execution
-- ============================================================

function QA.executeAction(id, ctx)
    local action = QA.getAction(id)
    if not action or not action.execute then
        return false
    end

    -- Guard: unavailable actions show a friendly message instead of crashing
    if not QA.isActionAvailable(id) then
        UIManager:show(InfoMessage:new{
            text = string.format(_("Action \"%s\" is unavailable (plugin not loaded)."),
                action.label or id),
            timeout = 2,
        })
        return false
    end

    local action_view = action.view or "common"
    if action_view ~= "common" then
        local current_view = "common"
        local RUI = require("apps/reader/readerui")
        local FM = require("apps/filemanager/filemanager")
        if RUI and RUI.instance and not RUI.instance.tearing_down then
            current_view = "reader"
        elseif FM and FM.instance then
            current_view = "filemanager"
        end

        if action_view ~= current_view then
            local msg
            if action_view == "reader" then
                msg = _("This action can only be executed in the reader. Please open a book first.")
            elseif action_view == "filemanager" then
                msg = _("This action can only be executed in the filemanager.")
            else
                msg = _("This action cannot be executed in the current view.")
            end
            UIManager:show(InfoMessage:new{ text = msg, timeout = 2 })
            return false
        end
    end

    action.execute(ctx or {})
    return true
end

function QA.executeDispatcherAction(action_id, action_value, ctx)
    if ctx and ctx.touch_menu and ctx.touch_menu.onClose then
        ctx.touch_menu:onClose()
    end
    local ok_disp, DispatcherMod = pcall(require, "dispatcher")
    if ok_disp and DispatcherMod then
        DispatcherMod:execute({ [action_id] = action_value })
    end
end

function QA.executeFolderAction(folder_path, ctx)
    local FM = require("apps/filemanager/filemanager")
    local fm = FM and FM.instance
    local RUI = require("apps/reader/readerui")
    local rui = RUI and RUI.instance

    if ctx and ctx.touch_menu and ctx.touch_menu.onClose then
        ctx.touch_menu:onClose()
    end

    if fm and fm.file_chooser then
        fm.file_chooser:changeToPath(folder_path)
    elseif rui then
        rui:onClose()
        FM:showFiles()
        local fm2 = FM.instance
        if fm2 and fm2.file_chooser then
            fm2.file_chooser:changeToPath(folder_path)
        end
    end
end

function QA.executeCollectionsAction(collections_name)
    local FM = require("apps/filemanager/filemanager")
    local fm = FM and FM.instance
    local RUI = require("apps/reader/readerui")
    local rui = RUI and RUI.instance

    if fm and fm.collections then
        pcall(fm.collections.onShowColl, fm.collections, collections_name)
    elseif rui then
        rui.tearing_down = true
        rui:onClose()
        FM:showFiles()
        local fm2 = FM.instance
        if fm2 and fm2.collections then
            pcall(fm2.collections.onShowColl, fm2.collections, collections_name)
        end
    end
end

function QA.executeMenuAction(menu_path, ctx)
    local FM = require("apps/filemanager/filemanager")
    local fm = FM and FM.instance
    local RUI = require("apps/reader/readerui")
    local rui = RUI and RUI.instance

    local recorded_view = menu_path.view or "common"
    local current_view = nil

    if rui and rui.instance and not rui.instance.tearing_down then
        current_view = "reader"
    elseif fm and fm.instance then
        current_view = "filemanager"
    end

    if recorded_view == "common" or recorded_view == current_view then
        local target_menu = nil
        if recorded_view == "reader" or current_view == "reader" then
            if rui and rui.menu then
                if not rui.menu.menu_container or not rui.menu.menu_container[1] then
                    rui.menu:onShowMenu()
                end
                local mc = rui.menu.menu_container
                if mc and mc[1] then
                    target_menu = mc[1]
                else
                    target_menu = rui.menu
                end
            end
        else
            if fm and fm.menu then
                if not fm.menu.menu_container or not fm.menu.menu_container[1] then
                    fm.menu:onShowMenu(menu_path.tab_index or 1)
                end
                local mc = fm.menu.menu_container
                if mc and mc[1] then
                    target_menu = mc[1]
                else
                    target_menu = fm.menu
                end
            end
        end

        if target_menu then
            local MenuRecorder = require("qui_actions/qa_menu_recorder")
            MenuRecorder.replayPath(target_menu, menu_path)
        else
            UIManager:show(InfoMessage:new{
                text = _("Unable to open menu"),
                timeout = 2,
            })
        end
    else
        local msg = (recorded_view == "reader")
            and _("This action can only be executed in the reader. Please open a book first.")
            or _("This action can only be executed in the Filemanager.")
        UIManager:show(InfoMessage:new{ text = msg, timeout = 3 })
    end
end

-- ============================================================
-- Action Info Lookups
-- ============================================================

function QA.isInPlace(id)
    local action = QA.getAction(id)
    return action and action.is_in_place or false
end

function QA.getLabelForAction(id)
    local builtin_overrides = Utils.getTable("qa_common_builtin_overrides")
    if builtin_overrides[id] and builtin_overrides[id].label then
        return builtin_overrides[id].label
    end
    local action = QA.getAction(id)
    if action then return action.label end
    return id
end

function QA.getIconForAction(id)
    if id == "wifi" then
        if _wifi_optimistic ~= nil then
            return _wifi_optimistic and "nerd:ECA8" or "nerd:ECA9"
        end
        local NetworkMgr = getNetworkMgr()
        if NetworkMgr then
            local ok, is_on = pcall(function() return NetworkMgr:isWifiOn() end)
            if ok and is_on then
                return "nerd:ECA8"
            else
                return "nerd:ECA9"
            end
        end
        return "nerd:ECA8"
    end

    if id == "toggle_cloze_mode" then
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        if reader and reader.highlight then
            local has_covered = false
            local annotations = reader.highlight.ui.annotation.annotations
            if annotations then
                for idx, item in ipairs(annotations) do
                    if item.drawer and reader.highlight._temp_covered and reader.highlight._temp_covered[idx] then
                        has_covered = true
                        break
                    end
                end
            end
            if has_covered then
                return "nerd:F070"
            else
                return "nerd:F06E"
            end
        end
        return "nerd:F06E"
    end

    local action = QA.getAction(id)
    if action then return action.icon end
    return nil
end

function QA.isBuiltinAction(id)
    return ACTION_REGISTRY[id] ~= nil
end

function QA.getActionViewFinal(id)
    if not id then return "common" end
    local overrides = Utils.getTable("qa_common_builtin_overrides")
    if overrides and overrides[id] and overrides[id].view then
        return overrides[id].view
    end
    local custom = Utils.getTable("qa_common_custom")
    local cfg = custom and custom[id]
    if cfg then
        if cfg.action_type == "menu" and cfg.menu_path and cfg.menu_path.view then
            return cfg.menu_path.view
        end
        if cfg.view then
            return cfg.view
        end
    end
    if ACTION_REGISTRY and ACTION_REGISTRY[id] then
        return ACTION_REGISTRY[id].view or "common"
    end
    return "common"
end

function QA.getTypePriority(id)
    local cfg = Utils.getTable("qa_common_custom")[id]
    if cfg then
        if cfg.action_type == "menu" then
            return 1
        elseif cfg.action_type == "dispatcher" then
            return 2
        elseif cfg.action_type == "plugin" then
            return 3
        elseif cfg.action_type == "folder" then
            return 4
        elseif cfg.action_type == "collections" then
            return 5
        else
            return 6
        end
    end
    if ACTION_ORDER then
        for __, builtin_id in ipairs(ACTION_ORDER) do
            if builtin_id == id then
                return 7
            end
        end
    end
    return 8
end

function QA.getActionSymbol(id)
    local is_builtin = false
    if ACTION_ORDER then
        for __, builtin_id in ipairs(ACTION_ORDER) do
            if builtin_id == id then
                is_builtin = true
                break
            end
        end
    end

    if is_builtin then
        local circle_char = QA.nerdIconChar("nerd:E002") or "○"
        return circle_char .. " "
    end

    local cfg = Utils.getTable("qa_common_custom")[id]
    if cfg then
        if cfg.action_type == "dispatcher" then
            return "⊕ "
        elseif cfg.action_type == "plugin" then
            return "⬡ "
        elseif cfg.action_type == "collections" then
            return "⊞ "
        elseif cfg.action_type == "menu" then
            return "⊚ "
        elseif cfg.action_type == "folder" then
            return "◇ "
        else
            return "● "
        end
    end
    return "● "
end

-- ============================================================
-- View / Filter Helpers
-- ============================================================

function QA.getAllAvailableActions()
    local available = {}
    if ACTION_ORDER then
        for i = 1, #ACTION_ORDER do
            local id = ACTION_ORDER[i]
            if id then
                available[#available + 1] = {
                    id = id,
                    label = QA.getLabelForAction(id),
                    is_builtin = true,
                    view = QA.getActionViewFinal(id),
                }
            end
        end
    end
    local custom_list = Utils.getTable("qa_common_custom_list")
    if type(custom_list) == "table" then
        for i = 1, #custom_list do
            local id = custom_list[i]
            local cfg = Utils.getTable("qa_common_custom")[id]
            if cfg then
                local view = cfg.view
                if not view then
                    if cfg.action_type == "menu" and cfg.menu_path and cfg.menu_path.view then
                        view = cfg.menu_path.view
                    else
                        view = getDefaultViewForActionType(cfg.action_type, cfg.action_value or cfg.dispatcher_action)
                    end
                end
                available[#available + 1] = {
                    id = id,
                    label = cfg.label,
                    is_builtin = false,
                    view = view,
                }
            end
        end
    end
    return available
end

function QA.isActionVisible(action_id, current_view)
    if not Utils.getBool("qa_common_context_filter") then return true end
    local view = QA.getActionViewFinal(action_id)
    if current_view == "filemanager" then
        return view == "filemanager" or view == "common"
    elseif current_view == "reader" then
        return view == "reader" or view == "common"
    end
    return true
end

function QA.toggleDedicated(action_id, target_view)
    local is_builtin = ACTION_REGISTRY and ACTION_REGISTRY[action_id] ~= nil
    local current_view = QA.getActionViewFinal(action_id)

    if current_view == target_view then
        if is_builtin then
            if not _G.__QUICKUI_CONFIG.qa_common_builtin_overrides then
                _G.__QUICKUI_CONFIG.qa_common_builtin_overrides = {}
            end
            if not _G.__QUICKUI_CONFIG.qa_common_builtin_overrides[action_id] then
                _G.__QUICKUI_CONFIG.qa_common_builtin_overrides[action_id] = {}
            end
            _G.__QUICKUI_CONFIG.qa_common_builtin_overrides[action_id].view = "common"
            Utils.set("qa_common_builtin_overrides", _G.__QUICKUI_CONFIG.qa_common_builtin_overrides)
        else
            if not _G.__QUICKUI_CONFIG.qa_common_custom then
                _G.__QUICKUI_CONFIG.qa_common_custom = {}
            end
            if _G.__QUICKUI_CONFIG.qa_common_custom[action_id] then
                _G.__QUICKUI_CONFIG.qa_common_custom[action_id].view = "common"
                Utils.set("qa_common_custom", _G.__QUICKUI_CONFIG.qa_common_custom)
            end
        end
    else
        if is_builtin then
            if not _G.__QUICKUI_CONFIG.qa_common_builtin_overrides then
                _G.__QUICKUI_CONFIG.qa_common_builtin_overrides = {}
            end
            if not _G.__QUICKUI_CONFIG.qa_common_builtin_overrides[action_id] then
                _G.__QUICKUI_CONFIG.qa_common_builtin_overrides[action_id] = {}
            end
            _G.__QUICKUI_CONFIG.qa_common_builtin_overrides[action_id].view = target_view
            Utils.set("qa_common_builtin_overrides", _G.__QUICKUI_CONFIG.qa_common_builtin_overrides)
        else
            if not _G.__QUICKUI_CONFIG.qa_common_custom then
                _G.__QUICKUI_CONFIG.qa_common_custom = {}
            end
            if _G.__QUICKUI_CONFIG.qa_common_custom[action_id] then
                _G.__QUICKUI_CONFIG.qa_common_custom[action_id].view = target_view
                Utils.set("qa_common_custom", _G.__QUICKUI_CONFIG.qa_common_custom)
            end
        end
    end

    Utils.saveConfig()
end

-- ============================================================
-- Interface Filter Menu (delegated to qa_settings)
-- ============================================================

function QA.getInterfaceFilterMenuItems()
    local settings = require("qui_actions/qa_settings")
    return settings.getInterfaceFilterMenuItems()
end

-- ============================================================
-- Panel Management
-- ============================================================

function QA.removeFromPanel(action_id, touch_menu)
    local slots = Utils.getTable("qa_panel_slots")
    local found = false
    local new_slots = {}
    for __, sid in ipairs(slots) do
        if sid == action_id then
            found = true
        else
            new_slots[#new_slots + 1] = sid
        end
    end

    if not found then
        UIManager:show(Notification:new{
            text = _("Button not found in panel"),
            timeout = 2,
        })
        return false
    end

    _G.__QUICKUI_CONFIG.qa_panel_slots = new_slots
    Utils.saveConfig()

    if touch_menu then
        touch_menu:updateItems()
    end
    return true
end

-- ============================================================
-- Reset All Settings (QA Common)
-- ============================================================

function QA.resetAllSettings()
    local defaults = _G.__QUICKUI_DEFAULTS
    if not defaults then
        logger.warn("QuickUI: Cannot find default_settings for reset")
        return
    end

    for key, default_val in pairs(defaults) do
        _G.__QUICKUI_CONFIG[key] = default_val
    end

    Utils.saveConfig()

    -- Force refresh panel and bottom bar
    local QA_settings = require("qui_actions/qa_settings")
    QA_settings.refreshQuickPanel()
    
    local bb = require("qui_actions/qa_bottombar")
    if bb and bb.refresh then
        bb.refresh()
    end

    UIManager:show(Notification:new{
        text = _("All settings reset to defaults"),
        timeout = 2,
    })
end

-- ============================================================
-- Dispatcher Picker (for System Actions)
-- ============================================================

function QA.openDispatcherPicker(on_select, on_cancel, on_back_to_edit, on_back, on_open_main_menu)
     local actions = QA.getDispatcherActions()
    if #actions == 0 then
        UIManager:show(InfoMessage:new{ text = _("No system actions available"), timeout = 3 })
        if on_cancel then on_cancel() end
        return
    end

    local sections = {
        { key = "general",     title = _("General") },
        { key = "device",      title = _("Device") },
        { key = "screen",      title = _("Screen and lights") },
        { key = "filemanager", title = _("File browser") },
        { key = "reader",      title = _("Reader") },
        { key = "rolling",     title = _("Reflowable documents (epub, fb2, txt…)") },
        { key = "paging",      title = _("Fixed layout documents (pdf, djvu, pics…)") },
    }

    local sections_map = {}
    for __, sec in ipairs(sections) do
        sections_map[sec.key] = { title = sec.title, items = {} }
    end

    for __, action in ipairs(actions) do
        local ok, DispatcherMod = pcall(require, "dispatcher")
        if ok and DispatcherMod then
            local settingsList
            local fn_idx = 1
            while true do
                local name, val = debug.getupvalue(DispatcherMod.registerAction, fn_idx)
                if not name then break end
                if name == "settingsList" then settingsList = val end
                fn_idx = fn_idx + 1
            end
            local def = settingsList and settingsList[action.id]
            if def and def.category then
                local section_key = "general"
                for __, sec in ipairs(sections) do
                    if def[sec.key] == true then
                        section_key = sec.key
                        break
                    end
                end
                table.insert(sections_map[section_key].items, {
                    id = action.id,
                    title = action.title,
                    category = def.category,
                    def = def,
                })
            end
        end
    end

    local function showMainPicker()
        local final_buttons = {}
        local system_dialog = nil

        table.insert(final_buttons, {{
            text = settings_icon .. " " .. _("QA Settings"),
            callback = function()
                if system_dialog then
                    UIManager:close(system_dialog)
                    system_dialog = nil
                end
                if on_open_main_menu then on_open_main_menu() end
                return true
            end
        }})

        table.insert(final_buttons, {{
            text = "◂◂ " .. _("Back to Edit"),
            callback = function()
                if system_dialog then
                    UIManager:close(system_dialog)
                    system_dialog = nil
                end
                if on_back_to_edit then on_back_to_edit() end
                return true
            end
        }})

        table.insert(final_buttons, {{
            text = "◂ " .. _("Back"),
            callback = function()
                if system_dialog then
                    UIManager:close(system_dialog)
                    system_dialog = nil
                end
                if on_back then on_back() end
                return true
            end
        }})

        table.insert(final_buttons, {})

        for __, sec in ipairs(sections) do
            local items = sections_map[sec.key].items
            if #items > 0 then
                table.sort(items, function(a, b) return a.title:lower() < b.title:lower() end)

                table.insert(final_buttons, {
                    {
                        text = sec.title .. " ▸",
                        callback = function()
                            if system_dialog then
                                UIManager:close(system_dialog)
                                system_dialog = nil
                            end
                            local sub_buttons = {}
                            local sub_dialog = nil

                            table.insert(sub_buttons, {{
                                text = settings_icon .. " " .. _("QA Settings"),
                                callback = function()
                                    if sub_dialog then
                                        UIManager:close(sub_dialog)
                                        sub_dialog = nil
                                    end
                                    if on_open_main_menu then on_open_main_menu() end
                                    return true
                                end
                            }})

                            table.insert(sub_buttons, {{
                                text = "◂◂ " .. _("Back to Edit"),
                                callback = function()
                                    if sub_dialog then
                                        UIManager:close(sub_dialog)
                                        sub_dialog = nil
                                    end
                                    if on_back_to_edit then on_back_to_edit() end
                                    return true
                                end
                            }})

                            table.insert(sub_buttons, {{
                                text = "◂ " .. _("Back"),
                                callback = function()
                                    if sub_dialog then
                                        UIManager:close(sub_dialog)
                                        sub_dialog = nil
                                    end
                                    showMainPicker()
                                    return true
                                end
                            }})

                            table.insert(sub_buttons, {})

                            for __, item in ipairs(items) do
                                local _item = item
                                local def = item.def
                                local category = item.category

                                if category == "none" or category == "arg" then
                                    table.insert(sub_buttons, {
                                        {
                                            text = item.title,
                                            callback = function()
                                                if sub_dialog then
                                                    UIManager:close(sub_dialog)
                                                    sub_dialog = nil
                                                end
                                                if on_select then
                                                    on_select(_item.id, true, _item.title)
                                                end
                                                return true
                                            end
                                        }
                                    })
                                elseif category == "absolutenumber" or category == "incrementalnumber" then
                                    table.insert(sub_buttons, {
                                        {
                                            text = item.title,
                                            callback = function()
                                                if sub_dialog then
                                                    UIManager:close(sub_dialog)
                                                    sub_dialog = nil
                                                end
                                                local spin = SpinWidget:new{
                                                    title_text = _item.title,
                                                    value = def.default or def.min or 0,
                                                    value_min = def.min or 0,
                                                    value_max = def.max or 100,
                                                    value_step = def.step or 1,
                                                    unit = def.unit,
                                                    callback = function(spin)
                                                        if on_select then
                                                            on_select(_item.id, spin.value, _item.title .. ": " .. tostring(spin.value))
                                                        end
                                                    end,
                                                }
                                                UIManager:show(spin)
                                                return true
                                            end
                                        }
                                    })
                                elseif category == "string" or category == "configurable" then
                                    table.insert(sub_buttons, {
                                        {
                                            text = item.title,
                                            callback = function()
                                                if sub_dialog then
                                                    UIManager:close(sub_dialog)
                                                    sub_dialog = nil
                                                end
                                                local sub_buttons2 = {}
                                                local args = def.args
                                                local toggle = def.toggle
                                                local sub_dialog2 = nil

                                                if def.args_func then
                                                    local ok, a, t = pcall(def.args_func)
                                                    if ok then
                                                        args = a
                                                        toggle = t
                                                    end
                                                end

                                                -- Top navigation buttons
                                                table.insert(sub_buttons2, {{
                                                    text = settings_icon .. " " .. _("QA Settings"),
                                                    callback = function()
                                                        if sub_dialog2 then
                                                            UIManager:close(sub_dialog2)
                                                            sub_dialog2 = nil
                                                        end
                                                        if on_open_main_menu then on_open_main_menu() end
                                                        return true
                                                    end
                                                }})

                                                table.insert(sub_buttons2, {{
                                                    text = "◂◂ " .. _("Back to Edit"),
                                                    callback = function()
                                                        if sub_dialog2 then
                                                            UIManager:close(sub_dialog2)
                                                            sub_dialog2 = nil
                                                        end
                                                        if on_back_to_edit then on_back_to_edit() end
                                                        return true
                                                    end
                                                }})

                                                table.insert(sub_buttons2, {{
                                                    text = "◂ " .. _("Back"),
                                                    callback = function()
                                                        if sub_dialog2 then
                                                            UIManager:close(sub_dialog2)
                                                            sub_dialog2 = nil
                                                        end
                                                        -- Recreate and show the parent submenu
                                                        sub_dialog = ButtonDialog:new{
                                                            title = sec.title,
                                                            title_align = "center",
                                                            buttons = sub_buttons,
                                                            width = math.floor(Screen:getWidth() * 0.7),
                                                            max_height = math.floor(Screen:getHeight() * 0.7),
                                                        }
                                                        UIManager:show(sub_dialog)
                                                        return true
                                                    end
                                                }})

                                                table.insert(sub_buttons2, {})

                                                if args and #args > 0 then
                                                    for index, value in ipairs(args) do
                                                        local display = toggle and toggle[index] or tostring(value)
                                                        table.insert(sub_buttons2, {
                                                            {
                                                                text = display,
                                                                callback = function()
                                                                    if on_select then
                                                                        on_select(_item.id, value, _item.title .. ": " .. display)
                                                                    end
                                                                    if sub_dialog2 then
                                                                        UIManager:close(sub_dialog2)
                                                                        sub_dialog2 = nil
                                                                    end
                                                                    return true
                                                                end
                                                            }
                                                        })
                                                    end
                                                else
                                                    local dialog
                                                    dialog = InputDialog:new{
                                                        title = _item.title,
                                                        input_hint = _("Enter value..."),
                                                        buttons = {
                                                            {
                                                                {
                                                                    text = _("Cancel"),
                                                                    callback = function()
                                                                        UIManager:close(dialog)
                                                                    end,
                                                                },
                                                                {
                                                                    text = _("OK"),
                                                                    is_enter_default = true,
                                                                    callback = function()
                                                                        local val = dialog:getInputText()
                                                                        if on_select then
                                                                            on_select(_item.id, val, _item.title .. ": " .. val)
                                                                        end
                                                                        UIManager:close(dialog)
                                                                    end,
                                                                },
                                                            },
                                                        },
                                                    }
                                                    UIManager:show(dialog)
                                                end

                                                sub_dialog2 = ButtonDialog:new{
                                                    title = _item.title,
                                                    title_align = "center",
                                                    buttons = sub_buttons2,
                                                    width = math.floor(Screen:getWidth() * 0.7),
                                                }
                                                UIManager:show(sub_dialog2)
                                                return true
                                            end
                                        }
                                    })
                                end
                            end

                            if #sub_buttons == 4 then
                                table.insert(sub_buttons, {{
                                    text = _("No actions available"),
                                    enabled = false,
                                }})
                            end

                            sub_dialog = ButtonDialog:new{
                                title = sec.title,
                                title_align = "center",
                                buttons = sub_buttons,
                                width = math.floor(Screen:getWidth() * 0.7),
                                max_height = math.floor(Screen:getHeight() * 0.7),
                            }
                            UIManager:show(sub_dialog)
                        end
                    }
                })
            end
        end

        system_dialog = ButtonDialog:new{
            title = _("System Actions"),
            title_align = "center",
            buttons = final_buttons,
            width = math.floor(Screen:getWidth() * 0.7),
            max_height = math.floor(Screen:getHeight() * 0.7),
        }
        UIManager:show(system_dialog)
    end

    showMainPicker()
end

function QA.getDispatcherActions()
    local ok, DispatcherMod = pcall(require, "dispatcher")
    if not ok or not DispatcherMod then return {} end
    pcall(DispatcherMod.init, DispatcherMod)

    local settingsList, dispatcher_menu_order
    local fn_idx = 1
    while true do
        local name, val = debug.getupvalue(DispatcherMod.registerAction, fn_idx)
        if not name then break end
        if name == "settingsList" then settingsList = val end
        if name == "dispatcher_menu_order" then dispatcher_menu_order = val end
        fn_idx = fn_idx + 1
    end

    if type(settingsList) ~= "table" then return {} end

    local order = (type(dispatcher_menu_order) == "table" and dispatcher_menu_order)
        or (function()
            local keys = {}
            for key in pairs(settingsList) do keys[#keys + 1] = key end
            table.sort(keys)
            return keys
        end)()

    local result = {}
    for __, action_id in ipairs(order) do
        local def = settingsList[action_id]
        if type(def) == "table" and def.title and def.category
                and (def.condition == nil or def.condition == true) then
            table.insert(result, {
                id = action_id,
                title = tostring(def.title),
                category = def.category,
            })
        end
    end

    return result
end

-- ============================================================
-- Close touch menu helper (safe: no-op when there is no touch_menu)
-- ============================================================

local function closeTouchMenu(ctx)
    if ctx and ctx.touch_menu and ctx.touch_menu.onClose then
        ctx.touch_menu:onClose()
    end
end

-- ============================================================
-- Register All Built-in Actions
-- ============================================================

function QA.registerAllActions()
    if QA._registered then
        return
    end
    QA._registered = true

    local config = _G.__QUICKUI_CONFIG

    -- ============================================================
    -- General actions (always registered)
    -- ============================================================

    -- Home (Filemanager)
    QA.registerAction("home", _("Home"), "nerd:F015", false, "common", function(ctx)
        closeTouchMenu(ctx)
        local FM = require("apps/filemanager/filemanager")
        local RUI = require("apps/reader/readerui")

        local reader = RUI and RUI.instance
        if reader then
            reader:onHome()
            return
        end

        local fm = FM and FM.instance
        if fm then
            fm:onHome()
        end
    end)

    -- WiFi
    QA.registerAction("wifi", _("Wi-Fi"), "net-wifi.svg", true, "common", function(ctx)
        closeTouchMenu(ctx)
        local NetworkMgr = getNetworkMgr()
        if not NetworkMgr then
            UIManager:show(InfoMessage:new{ text = _("WiFi not available"), timeout = 2 })
            return
        end
        local is_on = NetworkMgr:isWifiOn()
        _wifi_optimistic = not is_on
        if is_on then
            NetworkMgr:turnOffWifi()
        else
            NetworkMgr:turnOnWifi()
        end
        UIManager:scheduleIn(2, function()
            _wifi_optimistic = nil
        end)
    end)

    -- Night Mode
    QA.registerAction("night", _("Night Mode"), "nerd:F186", true, "common", function(ctx)
        closeTouchMenu(ctx)
        local G = rawget(_G, "G_reader_settings")
        local night_mode = G and G:isTrue("night_mode") or false
        Screen:toggleNightMode()
        UIManager:ToggleNightMode(not night_mode)
        if G then G:saveSetting("night_mode", not night_mode) end
        UIManager:setDirty("all", "full")
    end)

    -- Rotate
    QA.registerAction("rotate", _("Rotate"), "nerd:E8BC", true, "common", function(ctx)
        closeTouchMenu(ctx)
        UIManager:broadcastEvent(Event:new("SwapRotation"))
    end)

    -- Screenshot
    QA.registerAction("screenshot", _("Screenshot (4s delay)"), "nerd:E7FF", false, "common", function(ctx)
        closeTouchMenu(ctx)
        local function showCountdown(num)
            UIManager:show(Notification:new{
                text = tostring(num),
                timeout = 1,
            })
        end
        showCountdown(3)
        UIManager:scheduleIn(1, function()
            showCountdown(2)
            UIManager:scheduleIn(1, function()
                UIManager:scheduleIn(1, function()
                    local ui = require("apps/reader/readerui").instance
                    if not ui then
                        local FM = require("apps/filemanager/filemanager")
                        ui = FM.instance
                    end
                    if ui and ui.screenshoter then
                        ui.screenshoter:onScreenshot()
                    else
                        local Screenshoter = require("ui/widget/screenshoter")
                        local temp = Screenshoter:new{ ui = ui }
                        temp:onScreenshot()
                    end
                end)
            end)
        end)
    end)

    -- MenuSearch
    QA.registerAction(
        "menu_search", _("Search menu entry"),
        "nerd:E9D5", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("MenuSearch"))
        end
    )

    -- Continue Reading
    QA.registerAction("continue", _("Continue Reading"), "nerd:F405", false, "common", function(ctx)
        closeTouchMenu(ctx)
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        local RH = require("readhistory")
        local target_file = nil
        if reader and reader.document then
            local current_file = reader.document.file
            target_file = RH:getPreviousFile(current_file)
        else
            target_file = RH and RH.hist and RH.hist[1] and RH.hist[1].file
        end
        if target_file then
            local ReaderUI = require("apps/reader/readerui")
            ReaderUI:showReader(target_file)
        else
            UIManager:show(InfoMessage:new{
                text = _("No recent book found"),
                timeout = 2,
            })
        end
    end)

    -- Search
    QA.registerAction("search", _("Search"), "nerd:F002", false, "common", function(ctx)
        closeTouchMenu(ctx)
        local ReaderUI = require("apps/reader/readerui")
        local reader = ReaderUI.instance
        if reader and reader.search then
            reader.search:onShowFulltextSearchInput()
        else
            local FM = require("apps/filemanager/filemanager")
            local fm = FM.instance
            if fm and fm.filesearcher then
                fm.filesearcher:onShowFileSearch()
            end
        end
    end)

    -- toggle_reading_order
    QA.registerAction("toggle_reading_order", _("ToggleReadingOrder"), "nerd:F47F", true, "reader", function(ctx)
        closeTouchMenu(ctx)
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        if not reader or not reader.view then
            UIManager:show(InfoMessage:new{
                text = _("Please open a book first"),
                timeout = 2,
            })
            return
        end
        local view = reader.view
        view.inverse_reading_order = not view.inverse_reading_order
        view:setupTouchZones()
        UIManager:scheduleIn(0, function()
            local is_rtl = view.inverse_reading_order ~= BD.mirroredUILayout()
            UIManager:show(Notification:new{
                text = is_rtl and _("RTL page turning.") or _("LTR page turning."),
                timeout = 1,
            })
        end)
    end)
    
    -- Quit
    QA.registerAction("quit", _("Quit"), "nerd:F08B", false, "common", function(ctx)
        -- Do NOT close touch_menu: the whole app is going down anyway.
        UIManager:quit()
    end)

    -- Restart
    QA.registerAction("restart", _("Restart"), "nerd:F01E", false, "common", function(ctx)
        -- Do NOT close touch_menu: the whole app is restarting anyway.
        UIManager:restartKOReader()
    end)

    -- Power
    QA.registerAction("power", _("Power"), "nerd:F011", true, "common", function(ctx)
        closeTouchMenu(ctx)
        local buttons = {}
        if Device:canRestart() then
            buttons[#buttons + 1] = {{ text = _("Restart"), callback = function()
                UIManager:restartKOReader()
            end }}
        end
        if Device:canSuspend() then
            buttons[#buttons + 1] = {{ text = _("Sleep"), callback = function()
                UIManager:suspend()
            end }}
        end
        buttons[#buttons + 1] = {{ text = _("Quit"), callback = function()
            UIManager:quit()
        end }}
        UIManager:show(ButtonDialog:new{ width = math.floor(Screen:getWidth() * 0.42), buttons = buttons })
    end)

    -- HTTP Inspector
    QA.registerAction("httpinspector", _("HTTP Server"), "nerd:E701", true, "common", function(ctx)
        closeTouchMenu(ctx)
        local ui = require("apps/reader/readerui").instance
        if not ui then
            local FM = require("apps/filemanager/filemanager")
            ui = FM.instance
        end

        if not ui then
            UIManager:show(Notification:new{
                text = _("Unable to get UI instance"),
                timeout = 2,
            })
            return
        end

        if ui and ui.httpinspector then
            if ui.httpinspector:isRunning() then
                ui.httpinspector:stop()
                UIManager:show(Notification:new{
                    text = _("HTTP server stopped"),
                    timeout = 2,
                })
            else
                ui.httpinspector:start()
                UIManager:show(Notification:new{
                    text = _("HTTP server started"),
                    timeout = 2,
                })
            end
        else
            UIManager:show(InfoMessage:new{
                text = _("httpinspector plugin not found"),
                timeout = 2,
            })
        end
    end, pluginAvailable("httpinspector"))

    -- Font List
    QA.registerAction("fontlist", _("Font List"), "nerd:F031", false, "reader", function(ctx)
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        local Event = require("ui/event")

        if not reader then
            UIManager:show(InfoMessage:new{
                text = _("Please open a book first"),
                timeout = 2,
            })
            return
        end

        closeTouchMenu(ctx)

        -- Utils.getFontList() already sorts by "recently selected first,
        -- then alphabetically", and provides name / display / path.
        local fonts = Utils.getFontList()
        local current_font = reader.font and reader.font.font_face
        local buttons = {}
        local font_dialog = nil

        for idx, font in ipairs(fonts) do
            local face         = font.name
            local display_name = font.display
            local font_path    = font.path
            local is_checked   = (face == current_font)

            local entry = {
                text = display_name .. (is_checked and "  ✓" or ""),
                avoid_text_truncation = false,
                callback = function()
                    if font_dialog then
                        UIManager:close(font_dialog)
                        font_dialog = nil
                    end

                    if reader and reader.view and reader.font then
                        reader.font:onSetFont(face)
                        reader.view.ui:handleEvent(Event:new("UpdatePos"))
                        UIManager:setDirty(reader.view.dialog, "full")

                        reader.font:addToRecentlySelectedList(face)

                        UIManager:show(Notification:new{
                            text = string.format(_("Font set to: %s"), display_name),
                            timeout = 2,
                        })
                    end
                end,
            }

            if font_path then
                entry.font_face = font_path
                entry.font_size = 18
                entry.font_bold = false
            end

            table.insert(buttons, { entry })
        end

        font_dialog = ButtonDialog:new{
            title = _("Select Font"),
            title_align = "center",
            buttons = buttons,
            width = math.floor(Screen:getWidth() * 0.7),
            max_height = math.floor(Screen:getHeight() * 0.7),
            rows_per_page = 10,
        }
        UIManager:show(font_dialog)
    end)

    -- Reader Sliders popup
    QA.registerAction("reader_sliders", _("Reader Sliders"), "nerd:F1DE", false, "reader", function(ctx)
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        if not reader or not reader.document then
            UIManager:show(InfoMessage:new{
                text = _("Please open a book first"),
                timeout = 2,
            })
            return
        end
        closeTouchMenu(ctx)
        UIManager:scheduleIn(0, function()
            require("qui_actions/qa_reader_sliders").show()
        end)
    end)

    -- Reading Insights
    QA.registerAction("reading_insights", _("Reading Insights"), "nerd:F073", false, "common", function(ctx)
        closeTouchMenu(ctx)

        -- 优先第三方插件
        if isPluginLoaded("readingstats") or isPluginLoaded("readinginsights") then
            UIManager:broadcastEvent(Event:new("ShowReadingInsightsPopup"))
            return
        end

        -- 回退到 KOReader 内置统计日历视图
        UIManager:broadcastEvent(Event:new("ShowCalendarView"))
    end)

    -- FileBrowserPlus
    QA.registerAction("filebrowserplus", _("FileBrowserPlus"), "nerd:F029", true, "common", function(ctx)
        closeTouchMenu(ctx)
        local FM = require("apps/filemanager/filemanager")
        local fm = FM and FM.instance
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        local plugin = nil
        if fm and fm.filebrowserplus then
            plugin = fm.filebrowserplus
        elseif reader and reader.filebrowserplus then
            plugin = reader.filebrowserplus
        end
        if plugin then
            if plugin:isRunning() then
                plugin:stop()
            else
                plugin:start()
            end
        else
            UIManager:show(InfoMessage:new{
                text = _("filebrowserplus plugin not found"),
                timeout = 2,
            })
        end
    end, pluginAvailable("filebrowserplus"))

    -- ZLibrary Search
    QA.registerAction("zlibrary_search", _("ZLibrary Search"), "nerd:EB73", false, "common", function(ctx)
        closeTouchMenu(ctx)
        local FM = require("apps/filemanager/filemanager")
        local fm = FM and FM.instance
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        local plugin = nil
        if fm and fm.zlibrary then
            plugin = fm.zlibrary
        elseif reader and reader.zlibrary then
            plugin = reader.zlibrary
        end
        if plugin and plugin.onZlibrarySearch then
            plugin:onZlibrarySearch()
        else
            UIManager:show(InfoMessage:new{
                text = _("zlibrary plugin not found"),
                timeout = 2,
            })
        end
    end, pluginAvailable("zlibrary"))

    -- CloudLibrary AutoSync
    QA.registerAction("cloudlibrary_autosync", _("CloudLibrary - AutoSync"), "nerd:E33B", false, "common", function(ctx)
        closeTouchMenu(ctx)
        local FM = require("apps/filemanager/filemanager")
        local fm = FM and FM.instance
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        local plugin = nil
        if fm and fm.CloudLibrary then
            plugin = fm.CloudLibrary
        elseif reader and reader.CloudLibrary then
            plugin = reader.CloudLibrary
        end
        if plugin then
            plugin:toggleAutoSyncQuick()
        else
            UIManager:show(InfoMessage:new{
                text = _("CloudLibrary plugin not found"),
                timeout = 2,
            })
        end
    end, pluginAvailable("cloudlibrary"))

    -- CloudLibrary Batch Download
    QA.registerAction("cloudlibrary_batch_download_books", _("CloudLibrary - Batch Download"), "nerd:F409", false, "common", function(ctx)
        closeTouchMenu(ctx)
        local FM = require("apps/filemanager/filemanager")
        local fm = FM and FM.instance
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        local plugin = nil
        if fm and fm.CloudLibrary then
            plugin = fm.CloudLibrary
        elseif reader and reader.CloudLibrary then
            plugin = reader.CloudLibrary
        end
        if plugin then
            plugin:batchDownloadBooks()
        else
            UIManager:show(InfoMessage:new{
                text = _("CloudLibrary plugin not found"),
                timeout = 2,
            })
        end
    end, pluginAvailable("cloudlibrary"))

    -- CloudLibrary Settings
    QA.registerAction("cloudlibrary_settings", _("CloudLibrary - Settings"), "nerd:E33D", false, "common", function(ctx)
        closeTouchMenu(ctx)
        local FM = require("apps/filemanager/filemanager")
        local fm = FM and FM.instance
        local RUI = require("apps/reader/readerui")
        local reader = RUI and RUI.instance
        local plugin = nil
        if fm and fm.CloudLibrary then
            plugin = fm.CloudLibrary
        elseif reader and reader.CloudLibrary then
            plugin = reader.CloudLibrary
        end
        if plugin then
            plugin:onCloudLibraryQuickSettings()
        else
            UIManager:show(InfoMessage:new{
                text = _("CloudLibrary plugin not found"),
                timeout = 2,
            })
        end
    end, pluginAvailable("cloudlibrary"))

    -- Annotations Viewer
    QA.registerAction("annotations_viewer", _("Annotations Viewer"), "nerd:F040", false, "common", function(ctx)
        closeTouchMenu(ctx)
        local RUI = require("apps/reader/readerui")
        local FM = require("apps/filemanager/filemanager")

        local reader = RUI and RUI.instance
        local fm = FM and FM.instance

        local has_plugin = false
        if reader and reader.annotationsviewer then
            has_plugin = true
        elseif fm and fm.annotationsviewer then
            has_plugin = true
        end

        if not has_plugin then
            UIManager:show(InfoMessage:new{
                text = _("annotationsviewer plugin not found"),
                timeout = 2,
            })
            return
        end

        if reader then
            UIManager:broadcastEvent(Event:new("ShowCurrentBookAnnotations"))
        else
            UIManager:broadcastEvent(Event:new("ShowAllAnnotations"))
        end
    end, pluginAvailable("annotationsviewer"))

    -- ============================================================
    -- Page Preview (standalone, no page_scrubber plugin needed)
    -- ============================================================
    -- Resolve the live reader UI. ctx.readerui is only set by some callers, so
    -- fall back to the reader singleton.
    local function liveReaderUI(ctx)
        if ctx and ctx.readerui then return ctx.readerui end
        local ok, RUI = pcall(require, "apps/reader/readerui")
        return ok and RUI and RUI.instance or nil
    end

    local function openPagePreview(ctx, opener_name)
        closeTouchMenu(ctx)
        local ui = liveReaderUI(ctx)
        if not (ui and ui.document) then
            UIManager:show(InfoMessage:new{
                text = _("Open a book first."), timeout = 2 })
            return
        end
        local ok, PP = pcall(require, "qui_actions/qa_page_preview")
        if not (ok and PP) then
            logger.warn("QuickUI: page preview module failed to load")
            return
        end
        local opened = PP[opener_name](ui)
        if not opened then
            UIManager:show(InfoMessage:new{
                text = _("Page Preview is not available for this document."), timeout = 2 })
        end
    end

    QA.registerAction(
        "page_preview_grid", _("Page Preview: Grid"),
        "nerd:ED38", false, "reader",
        function(ctx) openPagePreview(ctx, "openGrid") end
    )

    QA.registerAction(
        "page_preview_grid_simple", _("Page Preview: Simple Grid"),
        "nerd:E88E", false, "reader",
        function(ctx) openPagePreview(ctx, "openSimpleGrid") end
    )

    -- ============================================================
    -- Page Scrubber: Study
    -- ============================================================
    QA.registerAction(
        "page_scrubber_study", _("Page Scrubber: Study"),
        "nerd:ED38", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("PageScrubberStudy"))
        end,
        pluginAvailable("page_scrubber")
    )

    -- ============================================================
    -- 月读 (book.koplugin)
    -- ============================================================
    QA.registerAction(
        "book_open_shelf", _("Book-Open Shelf"),
        "nerd:F46D", false, "filemanager",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("BookOpenShelf"))
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_close_desktop", _("Book-Close Desktop"),
        "nerd:E855", false, "filemanager",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("BookCloseDesktop"))
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_remote", _("Book-Remote Management"),
        "nerd:E71E", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_remote = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_reviews_link", _("Book-Bind Reviews Source"),
        "nerd:E884", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_reviews_link = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_reload_chapter", _("Book-Reload Chapter"),
        "nerd:F021", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_reload_chapter = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_settings", _("Book-Reader Settings"),
        "nerd:F462", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_settings = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_ai_report", _("Book-Reading Report"),
        "nerd:F401", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_ai_report = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_ai_ask", _("Book-Ask Book"),
        "nerd:F420", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_ai_ask = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_typeset", _("Book-Typeset"),
        "nerd:E979", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_typeset = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_bilingual", _("Book-Bilingual"),
        "nerd:E9BE", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_bilingual = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_underline", _("Book-Text Underline"),
        "nerd:E986", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_underline = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_qp_cache", _("Book-Cache"),
        "nerd:E8D9", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            Dispatcher:execute({ book_qp_cache = true })
        end,
        pluginAvailable("book")
    )

    QA.registerAction(
        "book_close_to_desktop", _("Book-Close to Desktop"),
        "nerd:E855", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("BookCloseToDesktop"))
        end,
        pluginAvailable("book")
    )

    -- ============================================================
    -- SimpleUI library browse actions (Authors / Series / Tags)
    -- ============================================================
    do
        local function _simpleUI_BM()
            local m = package.loaded["features/library/sui_library_browse"]
            if type(m) ~= "table" then return nil end
            if type(m.isEnabled)        ~= "function"
               or type(m.navigateTo)    ~= "function"
               or type(m.navigateToRoot) ~= "function" then
                return nil
            end
            return m
        end

        local function _simpleUI_liveFM()
            local FM = package.loaded["apps/filemanager/filemanager"]
            return FM and FM.instance
        end

        local function _browseAction(ctx, mode)
            closeTouchMenu(ctx)

            local su = ctx.show_unavailable or function(msg)
                UIManager:show(InfoMessage:new{ text = msg, timeout = 2 })
            end

            local BM = _simpleUI_BM()
            if not BM or not BM.isEnabled() then
                su(_("Please check that SimpleUI is installed and 'Browse by Author / Series / Tags' is enabled."))
                return
            end

            local fm = _simpleUI_liveFM() or ctx.fm
            local fc = fm and fm.file_chooser
            if not fc then return end

            local ok_se, ScreenEngine = pcall(require, "engines/sui_screen_engine")
            if ok_se and ScreenEngine and ScreenEngine.liveScreenIds then
                for _i, id in ipairs(ScreenEngine.liveScreenIds()) do
                    local inst = ScreenEngine.getInstance(id)
                    if inst then
                        inst._navbar_closing_intentionally = true
                        pcall(function() UIManager:close(inst) end)
                        inst._navbar_closing_intentionally = nil
                    end
                end
            end

            if ctx.already_active then
                BM.navigateToRoot(fc, fm, mode)
            else
                BM.navigateTo(fm, mode)
            end
        end

        QA.registerAction(
            "Sui-author", _("Sui-author"),
            "nerd:ED2F", false, "filemanager",
            function(ctx) _browseAction(ctx, "author") end,
            pluginAvailable("simpleui")
        )
        QA.registerAction(
            "Sui-series", _("Sui-series"),
            "nerd:ED18", false, "filemanager",
            function(ctx) _browseAction(ctx, "series") end,
            pluginAvailable("simpleui")
        )
        QA.registerAction(
            "Sui-tags", _("Sui-tags"),
            "nerd:F02C", false, "filemanager",
            function(ctx) _browseAction(ctx, "tags") end,
            pluginAvailable("simpleui")
        )
        QA.registerAction(
            "Sui-toggle", _("Sui-Homescreen"),
            "nerd:F46D", false, "common",
            function(ctx)
                closeTouchMenu(ctx)
                UIManager:broadcastEvent(Event:new("SimpleUIToggleHomeLibrary"))
            end,
            pluginAvailable("simpleui")
        )
        QA.registerAction(
            "Sui-settings", _("Sui-Settings"),
            "nerd:F013", false, "common",
            function(ctx)
                closeTouchMenu(ctx)
                UIManager:broadcastEvent(Event:new("SimpleUISettingsWindow"))
            end,
            pluginAvailable("simpleui")
        )
    end

    -- ============================================================
    -- Bookshelf (independent of SimpleUI)
    -- ============================================================
    QA.registerAction(
        "bookshelf_toggle", _("Bookshelf"),
        "nerd:E28B", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("ToggleBookshelf"))
        end,
        pluginAvailable("bookshelf")
    )

    -- ============================================================
    -- Storefront
    -- ============================================================
    QA.registerAction(
        "storefront_open", _("Storefront"),
        "nerd:ECFA", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("StorefrontOpen"))
        end,
        pluginAvailable("storefront")
    )

    -- ============================================================
    -- WeRead
    -- ============================================================
    QA.registerAction(
        "weread_bookshelf", _("WeRead-Bookshelf"),
        "nerd:ED10", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("ShowWeReadBookshelf"))
        end,
        pluginAvailable("weread")
    )
    QA.registerAction(
        "weread_search", _("WeRead-Search"),
        "nerd:F00E", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("ShowWeReadSearch"))
        end,
        pluginAvailable("weread")
    )
    QA.registerAction(
        "weread_quick_menu", _("WeRead-QuickMenu"),
        "nerd:F0CA", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("ShowWeReadQuickMenu"))
        end,
        pluginAvailable("weread")
    )
    QA.registerAction(
        "weread_fetch_underlines", _("Weread AL-Fetch Underlines"),
        "nerd:E884", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("WeReadFetchChapterThoughts"))
        end,
        pluginAvailable("weread")
    )

    -- ============================================================
    -- Rssreader
    -- ============================================================
    QA.registerAction(
        "rssreader_open", _("Rssreader"),
        "nerd:F09E", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("RSSReader"))
        end,
        pluginAvailable("rssreader")
    )

    -- ============================================================
    -- ArtGallery
    -- ============================================================
    QA.registerAction(
        "artgallery_show", _("ArtGallery"),
        "nerd:F03E", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("ArtGalleryShow"))
        end,
        pluginAvailable("artgallery")
    )

    -- ============================================================
    -- FanQie (番茄小说)
    -- ============================================================
    QA.registerAction(
        "fanqie_bookshelf", _("FanQie-Bookshelf"),
        "nerd:E002", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("ShowFanQieBookshelf"))
        end,
        pluginAvailable("fanqie")
    )
    QA.registerAction(
        "fanqie_search", _("FanQie-SearchBooks"),
        "nerd:F00E", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("FanQieSearchBooks"))
        end,
        pluginAvailable("fanqie")
    )
    QA.registerAction(
        "fanqie_toc", _("FanQie-Toc"),
        "nerd:F277", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("ShowFanQieToc"))
        end,
        pluginAvailable("fanqie")
    )
    QA.registerAction(
        "fanqie_shelf_or_toc", _("FanQie-Shelf/Toc"),
        "nerd:E002", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("ShowFanQieShelfOrToc"))
        end,
        pluginAvailable("fanqie")
    )
    QA.registerAction(
        "fanqie_fetchlocalreview", _("FanQie-FetchLocalReview"),
        "nerd:EA69", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("FanQieFetchLocalReview"))
        end,
        pluginAvailable("fanqie")
    )
    QA.registerAction(
        "fanqie_review_cache_manager", _("FanQie-ReviewCacheManager"),
        "nerd:F49E", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("FanQieReviewCacheManager"))
        end,
        pluginAvailable("fanqie")
    )
    -- ============================================================
    -- FingerInk
    -- ============================================================
    QA.registerAction(
        "fingerink_bar", _("FingerInk-toolbar"),
        "nerd:ED4E", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("FingerInkBar"))
        end,
        pluginAvailable("fingerink")
    )
    
    -- ============================================================
    -- Ink Away
    -- ============================================================

    -- Open the notebook library
    QA.registerAction(
        "inkaway_library", _("InkAway-Library"),
        "nerd:EA30", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("InkAwayLibrary"))
        end,
        pluginAvailable("ink-away")
    )

    -- Annotate the book being read (only in reader)
    QA.registerAction(
        "inkaway_annotate", _("InkAway-Annotate"),
        "nerd:E7E2", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("InkAwayAnnotate"))
        end,
        pluginAvailable("ink-away")
    )

    -- Book notes (reader -> book notes; elsewhere -> open canvas)
    QA.registerAction(
        "inkaway_booknotes", _("InkAway-BookNotes"),
        "nerd:ED4E", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("InkAwayBookNotes"))
        end,
        pluginAvailable("ink-away")
    )

    QA.registerAction(
        "inkaway_launcher", _("InkAway-Launcher"),
        "nerd:EA26", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("InkAwayLauncher"))
        end,
        pluginAvailable("ink-away")
    )

    QA.registerAction(
        "inkaway_cards", _("InkAway-Cards"),
        "nerd:ED39", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("InkAwayCards"))
        end,
        pluginAvailable("ink-away")
    )

    QA.registerAction(
        "inkaway_board", _("InkAway-Board"),
        "nerd:E84D", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("InkAwayBoard"))
        end,
        pluginAvailable("ink-away")
    )

    -- Open Ink Away itself
    QA.registerAction(
        "inkaway_open", _("InkAway-Open"),
        "nerd:EF2C", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("InkAwayOpen"))
        end,
        pluginAvailable("ink-away")
    )

    QA.registerAction(
        "inkaway_capture", _("InkAway-Capture"),
        "nerd:E992", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("InkAwayCapture"))
        end,
        pluginAvailable("ink-away")
    )

    QA.registerAction(
        "inkaway_booknotes_split", _("InkAway-BookNotesSplit"),
        "nerd:EDFC", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("InkAwayBookNotesSplit"))
        end,
        pluginAvailable("ink-away")
    )
    
    -- ============================================================
    -- SideToc (侧边目录)
    -- ============================================================
    QA.registerAction(
        "toggle_side_toc", _("SideToc"),
        "nerd:F0CA", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("ToggleSideToc"))
        end,
        pluginAvailable("sidetoc")
    )

    -- ============================================================
    -- KOAssistant
    -- ============================================================
    QA.registerAction(
        "koassistant_quick_actions", _("KOA-quickactions"),
        "nerd:EDD9", false, "reader",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("KOAssistantQuickActions"))
        end,
        pluginAvailable("koassistant")
    )
    QA.registerAction(
        "koassistant_ai_settings", _("KOA-quicksettings"),
        "nerd:EDA7", false, "common",
        function(ctx)
            closeTouchMenu(ctx)
            UIManager:broadcastEvent(Event:new("KOAssistantAISettings"))
        end,
        pluginAvailable("koassistant")
    )

    -- ============================================================
    -- QuickUI Settings actions (qa_common_enabled)
    -- ============================================================
    if config and config.qa_common_enabled then
        -- QuickUI Settings
        QA.registerAction("quickui_settings", _("QuickUI Settings"), "nerd:F013", false, "common", function(ctx)
            closeTouchMenu(ctx)

            local plugin = _G.__QUICKUI_PLUGIN_STORE and _G.__QUICKUI_PLUGIN_STORE.plugin_ref
            if plugin and plugin.quickuisettings then
                plugin:quickuisettings()
            end
        end)

        -- QA Settings
        QA.registerAction("qa_settings", _("QA Settings"), "nerd:E73A", false, "common", function(ctx)
            closeTouchMenu(ctx)
            local settings = require("qui_actions/qa_settings")
            settings.showSettings()
        end)

        -- QA New
        QA.registerAction("qa_new", _("New Quick Action"), "nerd:F067", false, "common", function(ctx)
            closeTouchMenu(ctx)
            local settings = require("qui_actions/qa_settings")
            settings.showCustomQADialog(nil, function()
                local fm = require("apps/filemanager/filemanager").instance
                if fm and fm.menu and fm.menu.menu_container and fm.menu.menu_container[1] then
                    fm.menu.menu_container[1]:updateItems()
                end
                local readerui = require("apps/reader/readerui").instance
                if readerui and readerui.menu and readerui.menu.menu_container and readerui.menu.menu_container[1] then
                    readerui.menu.menu_container[1]:updateItems()
                end
            end)
        end)

        -- UI Font Switch
        QA.registerAction("ui_font_switch", _("UI Font Switcher"), "nerd:F30B", true, "common", function(ctx)
            closeTouchMenu(ctx)
            local UIFont = require("qui_actions/qa_uifont")
            UIFont.showUIFontSwitcher()
        end)

        -- System Icon Override
        QA.registerAction("system_icon_override", _("System Icon Override"), "nerd:E709", false, "common", function(ctx)
            closeTouchMenu(ctx)
            local icon_picker = require("qui_actions/qa_icon_picker")
            icon_picker.showIconPicker(nil, nil, nil, "system")
        end)

        -- Interface Filter
        QA.registerAction("interface_filter", _("Interface Filter"), "nerd:F0B0", false, "common", function(ctx)
            closeTouchMenu(ctx)
            local settings = require("qui_actions/qa_settings")
            settings.showInterfaceFilter()
        end)

        -- ============================================================
        -- Vertical Bar actions
        -- ============================================================
        QA.registerAction("qa_vb_toggle", _("Toggle Vertical Bar"), "nerd:E8D8", false, "common", function(ctx)
            closeTouchMenu(ctx)
            local vb = _G.__QUICKUI_PLUGIN_STORE and _G.__QUICKUI_PLUGIN_STORE.verticalbar
            if vb and vb.toggle then
                vb.toggle()
            else
                UIManager:show(InfoMessage:new{
                    text = _("Vertical Bar module is disabled"), timeout = 2 })
            end
        end)

        QA.registerAction("qa_vb_settings", _("Vertical Bar Settings"), "nerd:ED69", false, "common", function(ctx)
            closeTouchMenu(ctx)
            local settings = require("qui_actions/qa_settings")
            if settings and settings.showVerticalBarSettings then
                settings.showVerticalBarSettings()
            end
        end)

        QA.registerAction("qa_add_vb_button", _("Add Vertical Bar Button"), "nerd:F055", false, "common", function(ctx)
            closeTouchMenu(ctx)
            local vb = _G.__QUICKUI_PLUGIN_STORE and _G.__QUICKUI_PLUGIN_STORE.verticalbar
            if vb and vb.showAddButtonMenu then
                vb.showAddButtonMenu(function()
                    local settings = require("qui_actions/qa_settings")
                    if settings and settings.showVerticalBarSettings then
                        settings.showVerticalBarSettings()
                    end
                end)
            else
                UIManager:show(InfoMessage:new{
                    text = _("Vertical Bar module is disabled"), timeout = 2 })
            end
        end)

        -- ============================================================
        -- Panel actions (qa_panel_enabled)
        -- ============================================================
        if config.qa_panel_enabled then
            QA.registerAction("qa_panel_settings", _("QA Panel Settings"), "nerd:F205", false, "common", function(ctx)
                closeTouchMenu(ctx)
                local settings = require("qui_actions/qa_settings")
                if settings and settings.showPanelSettings then
                    settings.showPanelSettings()
                else
                    UIManager:show(InfoMessage:new{
                        text = _("Panel settings not available"),
                        timeout = 2,
                    })
                end
            end)

            QA.registerAction("qa_add_panel_button", _("QA Add Panel Button"), "nerd:F055", false, "common", function(ctx)
                closeTouchMenu(ctx)
                local settings = require("qui_actions/qa_settings")
                local fm = require("apps/filemanager/filemanager").instance
                local touch_menu = nil
                if fm and fm.menu and fm.menu.menu_container and fm.menu.menu_container[1] then
                    touch_menu = fm.menu.menu_container[1]
                else
                    local readerui = require("apps/reader/readerui").instance
                    if readerui and readerui.menu and readerui.menu.menu_container and readerui.menu.menu_container[1] then
                        touch_menu = readerui.menu.menu_container[1]
                    end
                end
                settings.showAddButtonMenu(touch_menu, function()
                    settings.showPanelSettings()
                end)
            end)
        end

        -- ============================================================
        -- Bottom Bar actions (qa_bb_enabled)
        -- ============================================================
        if config.qa_bb_enabled then
            QA.registerAction("qa_bb_settings", _("QA Bottom Bar Settings"), "nerd:E241", false, "common", function(ctx)
                closeTouchMenu(ctx)
                local settings = require("qui_actions/qa_settings")
                if settings and settings.showBottombarSettings then
                    settings.showBottombarSettings()
                else
                    UIManager:show(InfoMessage:new{
                        text = _("Bottom Bar settings not available"),
                        timeout = 2,
                    })
                end
            end)

            QA.registerAction("qa_add_bb_tab", _("QA Add Bottom Bar Tab"), "nerd:F055", false, "common", function(ctx)
                closeTouchMenu(ctx)
                local bb = require("qui_actions/qa_bottombar")
                local settings = require("qui_actions/qa_settings")
                if bb and bb.showAddTabMenu then
                    bb.showAddTabMenu(function()
                        settings.showBottombarSettings()
                    end)
                else
                    UIManager:show(InfoMessage:new{
                        text = _("Bottom Bar module not available"),
                        timeout = 2,
                    })
                end
            end)
        end
    end

    -- ============================================================
    -- Cover actions (cover_enabled)
    -- ============================================================
    if config and config.cover_enabled then
        QA.registerAction("QuickUI_CoverSettings", _("Cover Visual Settings"), "nerd:E8C8", false, "filemanager", function(ctx)
            closeTouchMenu(ctx)
            local RUI = require("apps/reader/readerui")
            local reader = RUI and RUI.instance
            if reader then
                UIManager:show(InfoMessage:new{
                    text = _("This feature is only available in Filemanager"),
                    timeout = 2,
                })
            else
                local cover_module = require("qui_cover")
                if cover_module and cover_module.showSettings then
                    cover_module.showSettings()
                end
            end
        end)
    end

    -- ============================================================
    -- Cloze actions (cl_enabled)
    -- ============================================================
    if config and config.cl_enabled then
        QA.registerAction("toggle_cloze_mode", _("Toggle Cloze Mode"), "nerd:F040", false, "reader", function(ctx)
            closeTouchMenu(ctx)
            local RUI = require("apps/reader/readerui")
            local reader = RUI and RUI.instance

            if reader then
                local cloze_module = require("qui_clozemode")
                if cloze_module and cloze_module.toggleAll then
                    cloze_module:toggleAll()
                end
            else
                UIManager:show(InfoMessage:new{
                    text = _("Please open a book first"),
                    timeout = 2,
                })
            end
        end)

        QA.registerAction("QuickUI_ClozeSettings", _("Cloze Settings"), "nerd:F441", false, "reader", function(ctx)
            closeTouchMenu(ctx)
            local cloze_module = require("qui_clozemode")
            if cloze_module and cloze_module.showSettings then
                cloze_module.showSettings()
            end
        end)
    end

    -- ============================================================
    -- Header/Footer actions (hf_enabled)
    -- ============================================================
    if config and config.hf_enabled then
        QA.registerAction("QuickUI_HFSettings", _("Header & Footer Settings"), "nerd:E7B5", false, "reader", function(ctx)
            closeTouchMenu(ctx)
            local hf_module = require("qui_header_footer")
            if hf_module and hf_module.showSettings then
                hf_module.showSettings()
            end
        end)
    end
    
    -- ============================================================
    -- Metadata actions (metadata_enabled)
    -- ============================================================
    if config and config.metadata_enabled then
        QA.registerAction(
            "edit_metadata",
            _("Edit Metadata"),
            "nerd:EDBA",
            false,
            "filemanager",
            function(ctx)
                closeTouchMenu(ctx)
                local metadata = require("qui_metadata.qm_init")
                metadata.edit_current(function()
                    local fm = require("apps/filemanager/filemanager").instance
                    if fm and fm.file_chooser then
                        fm.file_chooser:updateItems()
                    end
                end)
            end
        )
    end
end
-- ============================================================
-- Initialization
-- ============================================================

function QA.init(plugin)
end

QA.ACTION_ORDER = ACTION_ORDER
QA.getDefaultViewForActionType = getDefaultViewForActionType

-- Register actions immediately when module loads
QA.registerAllActions()

return QA
