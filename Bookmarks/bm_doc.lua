-- Licensed under the GNU General Public License v2 (GPLv2); see LICENSE.
-- Copyright (C) 2024-2025 Javier Reyes and contributors (original Bookmarks plugin)
-- Copyright (C) 2026 Ding Zheng Yuan (zenity port and later changes)
-- Modified by Ding Zheng Yuan in 2026; see README.md and the git history.
--
-- Adapter around the Xournal++ 1.3+ `app` Lua API.
local model = require("bm_model")

local M = {}

function M.new_layer_above_current()
  app.activateAction("layer-new-above-current")
end

function M.new_layer_below_current()
  app.activateAction("layer-new-below-current")
end

function M.delete_current_layer()
  app.activateAction("layer-delete")
end

local function is_bookmark_layer(info, layer)
  local l = info and info.layers[layer]
  return layer >= 1 and l ~= nil and model.title_of(l.name) ~= nil
end

local function set_layer_clamped(id, max_layer)
  if id > max_layer then id = max_layer end
  if id < 0 then id = 0 end
  return pcall(app.setCurrentLayer, id)
end

local function sorted_pages(by_page, descending)
  local pages = {}
  for page in pairs(by_page) do pages[#pages + 1] = page end
  table.sort(pages, descending and function(a, b) return a > b end or nil)
  return pages
end

-- Add one or more bookmarks ({page, title, level}) in a single document scan,
-- preserving each visited page's active layer and the user's current page.
function M.add_bookmarks(entries)
  if #entries == 0 then return 0 end
  local s = app.getDocumentStructure()
  local by_page = {}
  for _, e in ipairs(entries) do
    if s.pages[e.page] then
      local bucket = by_page[e.page]
      if not bucket then
        bucket = {}
        by_page[e.page] = bucket
      end
      bucket[#bucket + 1] = e
    end
  end

  local orig_page = s.currentPage
  local cur_page = orig_page
  local added = 0
  for _, page in ipairs(sorted_pages(by_page, false)) do
    local info = s.pages[page]
    local orig_layer = info.currentLayer
    local list = by_page[page]
    if cur_page ~= page then
      app.setCurrentPage(page)
      cur_page = page
    end
    -- Insert bookmarks below user drawing layers (after any existing leading bookmarks)
    -- so reopening a .xopp activates the topmost user layer instead of a bookmark layer.
    local last_bm = 0
    while last_bm < #info.layers and is_bookmark_layer(info, last_bm + 1) do
      last_bm = last_bm + 1
    end
    if last_bm == 0 and #info.layers >= 1 then
      set_layer_clamped(1, #info.layers)
      for idx, e in ipairs(list) do
        if idx == 1 then M.new_layer_below_current() else M.new_layer_above_current() end
        app.setCurrentLayerName(model.layer_name(e.title, e.level))
        app.setLayerVisibility(false)
        added = added + 1
      end
    else
      set_layer_clamped(last_bm, #info.layers)
      for _, e in ipairs(list) do
        M.new_layer_above_current()
        app.setCurrentLayerName(model.layer_name(e.title, e.level))
        app.setLayerVisibility(false)
        added = added + 1
      end
    end
    local restored = orig_layer > last_bm and (orig_layer + #list) or orig_layer
    set_layer_clamped(restored, #info.layers + #list)
  end
  if cur_page ~= orig_page then app.setCurrentPage(orig_page) end
  return added
end

-- Add a hidden bookmark layer below user layers on `page`.
function M.add_bookmark(page, title, level)
  return M.add_bookmarks({{page = page, title = title, level = level}}) > 0
end

-- Rename one or more bookmark layers ({page, layer, title, level}) in one scan.
function M.rename_bookmarks(edits)
  if #edits == 0 then return 0 end
  local s = app.getDocumentStructure()
  local by_page = {}
  for _, e in ipairs(edits) do
    local info = s.pages[e.page]
    if is_bookmark_layer(info, e.layer) then
      local bucket = by_page[e.page]
      if not bucket then
        bucket = {}
        by_page[e.page] = bucket
      end
      bucket[#bucket + 1] = e
    end
  end

  local orig_page = s.currentPage
  local cur_page = orig_page
  local renamed = 0
  for _, page in ipairs(sorted_pages(by_page, false)) do
    local info = s.pages[page]
    local orig_layer = info.currentLayer
    if cur_page ~= page then
      app.setCurrentPage(page)
      cur_page = page
    end
    for _, e in ipairs(by_page[page]) do
      if pcall(app.setCurrentLayer, e.layer) then
        app.setCurrentLayerName(model.layer_name(e.title, e.level))
        renamed = renamed + 1
      end
    end
    set_layer_clamped(orig_layer, #info.layers)
  end
  if cur_page ~= orig_page then app.setCurrentPage(orig_page) end
  return renamed
end

function M.rename_bookmark(page, layer, title, level)
  return M.rename_bookmarks({{page = page, layer = layer, title = title, level = level}}) > 0
end

-- Delete several bookmarks ({page, layer}). Highest (page, layer) first, because
-- deleting a layer renumbers the layers above it. Bookmark layers that contain
-- strokes/images/text (`isAnnotated`) are converted into visible normal layers instead
-- of being deleted so user content is never destroyed. Returns acted, preserved_count.
function M.delete_bookmarks(list)
  if #list == 0 then return false, 0 end
  local s = app.getDocumentStructure()
  local by_page, seen = {}, {}
  for _, b in ipairs(list) do
    local info = s.pages[b.page]
    local key = b.page .. ":" .. b.layer
    if not seen[key] and is_bookmark_layer(info, b.layer) then
      seen[key] = true
      local bucket = by_page[b.page]
      if not bucket then
        bucket = {}
        by_page[b.page] = bucket
      end
      bucket[#bucket + 1] = b.layer
    end
  end

  local orig_page = s.currentPage
  local cur_page = orig_page
  local deleted, preserved = false, 0
  for _, page in ipairs(sorted_pages(by_page, true)) do
    local layers = by_page[page]
    table.sort(layers, function(a, b) return a > b end)
    local info = s.pages[page]
    local current = info.currentLayer
    local remaining = #info.layers
    if cur_page ~= page then
      app.setCurrentPage(page)
      cur_page = page
    end
    for _, layer in ipairs(layers) do
      local l = info.layers[layer]
      if pcall(app.setCurrentLayer, layer) then
        if l and l.isAnnotated then
          local _, title = model.parse_title(model.title_of(l.name) or "")
          app.setCurrentLayerName(title ~= "" and ("Recovered: " .. title) or "Recovered Layer")
          app.setLayerVisibility(true)
          deleted = true
          preserved = preserved + 1
        else
          M.delete_current_layer()
          deleted = true
          if current >= layer then current = math.max(current - 1, 1) end
          remaining = math.max(remaining - 1, 1)
        end
      end
    end
    set_layer_clamped(current, remaining)
  end
  if cur_page ~= orig_page then app.setCurrentPage(orig_page) end
  return deleted, preserved
end

function M.delete_bookmark(page, layer)
  return M.delete_bookmarks({{page = page, layer = layer}})
end

-- app.openDialog shows its message as plain text (gtk_message_dialog_format_secondary_text),
-- not Pango markup, so do not HTML-escape `&`, `<`, or `>`.
-- Never call it from inside an app.fileDialogSave callback on Xournal++ 1.3.x: the
-- modal message keeps the save dialog from closing, and that dialog then blocks all input.
function M.message(msg, is_error)
  app.openDialog(tostring(msg or ""), {"OK"}, "", is_error or false)
end

-- "Save as" dialog. Calls `on_path(path)` with the chosen path ("" when cancelled).
-- Prefers the blocking app.saveAs: it has closed its dialog when it returns, so
-- on_path may show messages. Xournal++ 1.3.x's app.fileDialogSave calls its
-- callback before its dialog is gone (see M.message); it is used only where
-- app.saveAs no longer exists. `global_callback` names a global that calls on_path.
function M.save_dialog(suggested, on_path, global_callback)
  if app.saveAs then
    on_path(app.saveAs(suggested) or "")
  else
    app.fileDialogSave(global_callback, suggested)
  end
end

return M
