local BottomContainer = require("ui/widget/container/bottomcontainer")
local ButtonTable = require("ui/widget/buttontable")
local Device = require("device")
local Geom = require("ui/geometry")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local Size = require("ui/size")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local Screen = Device.screen

local M = {}

function M:new(opts)
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local top_margin_ratio = opts.top_margin_ratio or 0.2
    opts.width = opts.width or screen_w
    if opts.title_align == nil then
        opts.title_align = "center"
    end

    local dialog = require("ui/widget/buttondialog"):new(opts)
    if not (dialog and dialog.movable) then
        return dialog
    end

    local max_dialog_h = math.floor(screen_h * (1 - top_margin_ratio))
    local cur_h = dialog.movable:getSize().h

    if cur_h > max_dialog_h and dialog.buttontable then
        local vgroup = dialog.movable[1] and dialog.movable[1][1]
        if vgroup then
            local content_h = dialog.cropping_widget and dialog.cropping_widget.dimen.h or dialog.buttontable:getSize().h
            local extra_pad = dialog.cropping_widget and 0 or (2 * Size.padding.buttontable)
            local chrome_h = cur_h - content_h + extra_pad

            local scrollbar_width = ScrollableContainer:getScrollbarWidth()
            local max_inner_w = screen_w - 2 * Size.border.window - 2 * Size.padding.button
            local table_w = max_inner_w - scrollbar_width

            dialog.buttontable = ButtonTable:new{
                buttons = dialog.buttons,
                width = table_w,
                shrink_unneeded_width = dialog.shrink_unneeded_width,
                shrink_min_width = dialog.shrink_min_width,
                show_parent = dialog,
            }
            dialog.layout = dialog.buttontable.layout
            dialog.buttontable.layout = nil

            dialog.buttontable:setupGridScrollBehaviour()
            local step_scroll_grid = dialog.buttontable:getStepScrollGrid()
            local row_height = step_scroll_grid and step_scroll_grid[1]
                and (step_scroll_grid[1].bottom + 1 - step_scroll_grid[1].top)
                or math.max(1, math.floor(max_dialog_h - chrome_h))
            local fit_rows = math.max(1, math.floor((max_dialog_h - chrome_h) / row_height))

            dialog.cropping_widget = ScrollableContainer:new{
                dimen = Geom:new{
                    w = max_inner_w,
                    h = row_height * fit_rows,
                },
                show_parent = dialog,
                step_scroll_grid = step_scroll_grid,
                dialog.buttontable,
            }
            if vgroup[2] and vgroup[2].dimen then
                vgroup[2].dimen.w = max_inner_w
            end
            vgroup[3]:free()
            vgroup[3] = VerticalGroup:new{
                VerticalSpan:new{ width = Size.padding.buttontable },
                dialog.cropping_widget,
                VerticalSpan:new{ width = Size.padding.buttontable },
            }
            vgroup:resetLayout()
        end
    end

    dialog[1] = BottomContainer:new{
        dimen = Geom:new{ w = screen_w, h = screen_h },
        dialog.movable,
    }
    if Device:hasDPad() and type(dialog.layout) == "table" and dialog.moveFocusTo then
        local found = false
        for y, row in ipairs(dialog.layout) do
            if type(row) == "table" then
                for x, btn in ipairs(row) do
                    if type(btn) == "table" and btn.text_font_bold == true and btn.enabled ~= false then
                        dialog:moveFocusTo(x, y)
                        found = true
                        break
                    end
                end
            end
            if found then break end
        end
    end
    return dialog
end

return M
