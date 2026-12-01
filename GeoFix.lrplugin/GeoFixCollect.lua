--[[----------------------------------------------------------------------------
GeoFixCollect.lua

Folder listing, project photo collection, and metadata → records.
------------------------------------------------------------------------------]]

local LrTasks = import 'LrTasks'

local GeoFixCore = require 'GeoFixCore'
local logger = require 'GeoFixLogger'

local GeoFixCollect = {}

-- catalog:batchGetRawMetadata accepts only some LrPhoto:getRawMetadata keys.
local META_KEYS = {
	'path', 'gps', 'gpsAltitude',
	'dateTimeOriginal', 'dateTimeDigitized', 'dateTime',
}

local function dedupe(photos)
	local seen, out = {}, {}
	for _, photo in ipairs(photos or {}) do
		local id = photo.localIdentifier
		if id == nil then id = photo end
		if not seen[id] then
			seen[id] = true
			out[#out + 1] = photo
		end
	end
	return out
end

function GeoFixCollect.iterArray(sources)
	local list = {}
	if type(sources) ~= 'table' then return list end
	local n = #sources
	if n > 0 then
		for i = 1, n do
			if sources[i] ~= nil then list[#list + 1] = sources[i] end
		end
		return list
	end
	local numeric = {}
	for key, source in pairs(sources) do
		if source ~= nil and type(key) == 'number' then
			numeric[#numeric + 1] = { key = key, source = source }
		end
	end
	table.sort(numeric, function(a, b) return a.key < b.key end)
	for _, item in ipairs(numeric) do
		list[#list + 1] = item.source
	end
	if #list == 0 then
		for _, source in pairs(sources) do
			if source ~= nil then list[#list + 1] = source end
		end
	end
	return list
end

-- Catalog calls wait on the catalog. Use LrTasks.pcall, never plain pcall.
local function try(fn)
	local ok, value = LrTasks.pcall(fn)
	if ok then return value end
	return nil
end

local function nonEmpty(value)
	if type(value) == 'string' and value ~= '' then return value end
	return nil
end

local function isFolder(source)
	if source == nil or type(source) == 'string' then return false end
	return try(function() return source:type() end) == 'LrFolder'
end

local function folderPathAndName(source)
	local path = nonEmpty(try(function() return source:getPath() end))
	local name = nonEmpty(try(function() return source:getName() end))
	if not name and path then
		name = path:match('([^\\/]+)[\\/]*$')
	end
	return path, name
end

function GeoFixCollect.folderLabel(path, name)
	return nonEmpty(path) or nonEmpty(name) or 'Selected folder'
end

local function pathLeaf(path)
	if type(path) ~= 'string' or path == '' then return nil end
	local leaf = path:match('([^\\/]+)[\\/]*$')
	if leaf == nil or leaf == '' or leaf == '.' or leaf == '..' then return nil end
	return leaf
end

local function entriesFromSources(sources)
	local entries, seen = {}, {}
	for _, source in ipairs(sources) do
		if isFolder(source) and not seen[source] then
			local path, name = folderPathAndName(source)
			if not (path and seen[path]) then
				seen[source] = true
				if path then seen[path] = true end
				local parent = try(function() return source:getParent() end)
				if not isFolder(parent) then parent = nil end
				entries[#entries + 1] = {
					source = source,
					path = path,
					name = name,
					parent = parent,
				}
			end
		end
	end
	return entries
end

local function listCatalogFolders(catalog, progress)
	local folders, seen = {}, {}
	local function add(folder, depth)
		if progress:isCanceled() then return end
		if folder == nil or depth > 64 or #folders >= 5000 or seen[folder] then return end
		seen[folder] = true
		local path, name = folderPathAndName(folder)
		local title
		if depth == 0 then
			title = GeoFixCollect.folderLabel(path, name)
		else
			title = string.rep('> ', depth) .. (name or 'Folder')
		end
		folders[#folders + 1] = { source = folder, path = path, name = name, title = title }
		if #folders % 25 == 0 then
			progress:setCaption(string.format('Reading folders (%d)', #folders))
			LrTasks.yield()
		end
		local children = try(function() return folder:getChildren() end)
		for _, child in ipairs(GeoFixCollect.iterArray(children)) do
			add(child, depth + 1)
		end
	end
	local roots = try(function() return catalog:getFolders() end)
	for _, root in ipairs(GeoFixCollect.iterArray(roots)) do
		add(root, 0)
	end
	return folders
end

function GeoFixCollect.loadFolderContext(catalog, progress)
	local sources = GeoFixCollect.iterArray(try(function() return catalog:getActiveSources() end))
	local entries = entriesFromSources(sources)
	progress:setCaption('Reading folders...')
	local catalogFolders = listCatalogFolders(catalog, progress)
	logger:info(string.format('active sources=%d folders=%d catalogFolders=%d',
		#sources, #entries, #catalogFolders))
	return { sources = sources, entries = entries, catalogFolders = catalogFolders }
end

local function sameFolder(a, b)
	if a == nil or b == nil then return false end
	if a.source == b.source then return true end
	return a.path ~= nil and a.path == b.path
end

function GeoFixCollect.folderMenu(catalogFolders, detected)
	if detected then
		local listed = false
		for _, entry in ipairs(catalogFolders) do
			if sameFolder(entry, detected) then
				listed = true
				break
			end
		end
		if not listed then
			catalogFolders[#catalogFolders + 1] = {
				source = detected.source,
				path = detected.path,
				name = detected.name,
				title = GeoFixCollect.folderLabel(detected.path, detected.name),
			}
		end
	end
	local items, selected = {}, 'none'
	for i, entry in ipairs(catalogFolders) do
		local value = 'f' .. tostring(i)
		items[#items + 1] = { title = entry.title, value = value }
		if selected == 'none' and sameFolder(entry, detected) then
			selected = value
		end
	end
	if #items == 0 then
		items[1] = { title = 'No folders found in this catalog', value = 'none' }
	end
	return items, selected
end

function GeoFixCollect.chooseFolder(entries)
	local records = {}
	local indexOf = {}
	for i, entry in ipairs(entries) do
		indexOf[entry.source] = i
	end
	for i, entry in ipairs(entries) do
		local parentId = nil
		if entry.parent then
			parentId = indexOf[entry.parent] or entry.parent
		end
		records[i] = { id = i, parentId = parentId }
	end

	local class = GeoFixCore.classifyFolders(records)
	if class.kind == 'none' then return nil, 'none' end
	if class.kind == 'ambiguous' then return nil, 'ambiguous' end
	if class.kind == 'one' or class.kind == 'ancestor' then
		return entries[class.id], nil
	end

	local parent = class.parentId
	if type(parent) == 'number' then parent = entries[parent] and entries[parent].source end
	if not isFolder(parent) then return nil, 'ambiguous' end
	local path, name = folderPathAndName(parent)
	return { source = parent, path = path, name = name }, nil
end

-- Photos in one folder. Tree scope walks every descendant via getChildren.
-- getPhotos(true) is not used: some Lightroom builds ignore includeChildren.
local function collectFolderPhotos(folder, includeChildren)
	local photos = {}
	local seen = {}
	local listed = false

	local function addListed(batch)
		if type(batch) ~= 'table' then return end
		listed = true
		for _, photo in ipairs(GeoFixCollect.iterArray(batch)) do
			photos[#photos + 1] = photo
		end
	end

	local function walk(node, depth)
		if node == nil or depth > 64 or seen[node] then return end
		seen[node] = true
		local nodePath = nonEmpty(try(function() return node:getPath() end))
		if nodePath then
			if seen[nodePath] then return end
			seen[nodePath] = true
		end
		addListed(try(function() return node:getPhotos(false) end))
		if not includeChildren then return end
		local children = try(function() return node:getChildren() end)
		for _, child in ipairs(GeoFixCollect.iterArray(children)) do
			walk(child, depth + 1)
		end
		if LrTasks.yield then LrTasks.yield() end
	end

	walk(folder, 0)
	if not listed then return nil end
	return dedupe(photos)
end

function GeoFixCollect.collectProject(catalog, settings)
	if settings.scope == 'selection' then
		local photos = try(function() return catalog:getMultipleSelectedOrAllPhotos() end)
		if type(photos) ~= 'table' then photos = {} end
		return dedupe(GeoFixCollect.iterArray(photos)), 'Current selection / filmstrip', nil
	end

	local folder = settings.projectFolder
	if not folder or not folder.source then
		return nil, nil, 'Choose the project folder in the list. A folder that only contains subfolders is listed there too.'
	end

	local includeChildren = settings.scope == 'tree'
	local photos = collectFolderPhotos(folder.source, includeChildren)
	if not photos then
		return nil, nil, 'Lightroom could not list the photos in the selected folder.'
	end
	local path, name = folder.path, folder.name
	if not path and not name then
		path, name = folderPathAndName(folder.source)
	end
	return photos, GeoFixCollect.folderLabel(path, name), nil
end

function GeoFixCollect.toRecords(catalog, photos, progress)
	local records = {}
	local total = #photos
	local chunkSize = GeoFixCore.METADATA_CHUNK_SIZE
	local startAt = 1
	while startAt <= total do
		if progress:isCanceled() then return nil end
		local stopAt = math.min(startAt + chunkSize - 1, total)
		local chunk = {}
		for i = startAt, stopAt do
			chunk[#chunk + 1] = photos[i]
		end
		progress:setPortionComplete(stopAt, total)
		progress:setCaption(string.format('Reading metadata %d / %d', stopAt, total))
		local meta = catalog:batchGetRawMetadata(chunk, META_KEYS)
		if type(meta) ~= 'table' then meta = {} end
		for _, photo in ipairs(chunk) do
			local m = meta[photo] or {}
			records[#records + 1] = {
				id = photo.localIdentifier,
				photo = photo,
				name = pathLeaf(m.path) or ('#' .. tostring(photo.localIdentifier)),
				path = m.path,
				time = m.dateTimeOriginal or m.dateTimeDigitized or m.dateTime,
				gps = m.gps,
				altitude = m.gpsAltitude,
			}
		end
		startAt = stopAt + 1
		if LrTasks.yield then LrTasks.yield() end
		if progress:isCanceled() then return nil end
	end
	return records
end

function GeoFixCollect.folderByMenuValue(catalogFolders, value)
	local index = tostring(value or ''):match('^f(%d+)$')
	index = tonumber(index)
	if not index then return nil end
	return catalogFolders[index]
end

--- Keep items whose title matches the filter (case-insensitive substring).
function GeoFixCollect.filterFolderItems(items, filterText)
	items = items or {}
	if type(filterText) ~= 'string' or filterText == '' then
		return items
	end
	local needle = filterText:lower()
	local out = {}
	for _, item in ipairs(items) do
		local title = tostring(item.title or ''):lower()
		if title:find(needle, 1, true) then
			out[#out + 1] = item
		end
	end
	return out
end

return GeoFixCollect
