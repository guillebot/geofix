--[[----------------------------------------------------------------------------
GeoFixSidecar.lua

Read/merge/replace XMP sidecars beside photos.
------------------------------------------------------------------------------]]

local LrDialogs = import 'LrDialogs'
local LrFileUtils = import 'LrFileUtils'
local LrProgressScope = import 'LrProgressScope'
local LrTasks = import 'LrTasks'

local GeoFixCore = require 'GeoFixCore'
local GeoFixXmp = require 'GeoFixXmp'
local logger = require 'GeoFixLogger'

local GeoFixSidecar = {}

GeoFixSidecar.MAX_SIDECAR_BYTES = 5 * 1024 * 1024
GeoFixSidecar.LOG_PATH_HINT = 'Documents/LrClassicLogs/GeoFix.log'

local function readSidecar(path)
	if not LrFileUtils.exists(path) then return nil, nil end
	local file, err = io.open(path, 'rb')
	if not file then return nil, 'could not read sidecar' end
	local size = file:seek('end')
	if type(size) == 'number' and size > GeoFixSidecar.MAX_SIDECAR_BYTES then
		file:close()
		return nil, 'sidecar is too large to update safely'
	end
	file:seek('set')
	local data = file:read('*a')
	file:close()
	if not data then return nil, err or 'could not read sidecar' end
	return data, nil
end

local function replaceSidecar(path, contents)
	local tmp = path .. '.geofix.tmp'
	local file, err = io.open(tmp, 'wb')
	if not file then return false, err or 'could not create sidecar' end
	local okWrite, writeErr = pcall(function() file:write(contents) end)
	file:close()
	if not okWrite then
		LrFileUtils.delete(tmp)
		return false, writeErr or 'could not write sidecar'
	end

	local backup = path .. '.geofix.bak'
	if not LrFileUtils.exists(path) then
		if LrFileUtils.move(tmp, path) then return true end
		LrFileUtils.delete(tmp)
		return false, 'could not replace sidecar'
	end

	if LrFileUtils.exists(backup) then
		LrFileUtils.delete(backup)
	end
	if not LrFileUtils.move(path, backup) then
		LrFileUtils.delete(tmp)
		return false, 'could not replace sidecar'
	end
	if not LrFileUtils.move(tmp, path) then
		LrFileUtils.move(backup, path)
		LrFileUtils.delete(tmp)
		return false, 'could not replace sidecar'
	end
	LrFileUtils.delete(backup)
	return true
end

function GeoFixSidecar.writeSidecars(jobs, context)
	local progress = LrProgressScope {
		title = 'GeoFix: writing XMP sidecars',
		functionContext = context,
	}
	progress:setCancelable(true)

	local written = 0
	local failedJobs = {}
	local failedNames = {}
	local pending = {}
	local total = #jobs
	for i, job in ipairs(jobs) do
		if progress:isCanceled() then
			for j = i, total do
				pending[#pending + 1] = jobs[j]
			end
			break
		end
		progress:setPortionComplete(i, total)
		progress:setCaption(string.format('%d / %d', i, total))
		local existing, readErr = readSidecar(job.sidecar)
		local xml, mergeErr
		if readErr then
			xml, mergeErr = nil, readErr
		else
			xml, mergeErr = GeoFixXmp.upsertGpsXmp(existing, job.latitude, job.longitude, job.altitude)
		end
		if not xml then
			job.failReason = tostring(mergeErr or 'merge failed')
			failedJobs[#failedJobs + 1] = job
			if #failedNames < 8 then failedNames[#failedNames + 1] = job.name end
			logger:warn('sidecar skipped: ' .. tostring(mergeErr))
		else
			local ok, writeErr = replaceSidecar(job.sidecar, xml)
			if ok then
				written = written + 1
				job.failReason = nil
			else
				job.failReason = tostring(writeErr or 'could not replace sidecar')
				failedJobs[#failedJobs + 1] = job
				if #failedNames < 8 then failedNames[#failedNames + 1] = job.name end
				logger:warn('sidecar write failed')
			end
		end
		if LrTasks.yield then LrTasks.yield() end
	end
	local canceled = progress:isCanceled()
	progress:done()
	return {
		written = written,
		failedJobs = failedJobs,
		failedNames = failedNames,
		pendingJobs = pending,
		canceled = canceled,
	}
end

-- One sidecar path per photo path. The first update for a path wins.
function GeoFixSidecar.sidecarJobs(updates)
	local byPath, order = {}, {}
	local missingNames = {}
	for _, item in ipairs(updates) do
		local sidecar = GeoFixXmp.sidecarPath(item.path)
		if sidecar then
			if not byPath[sidecar] then
				order[#order + 1] = sidecar
				byPath[sidecar] = {
					sidecar = sidecar,
					name = item.name,
					latitude = item.latitude,
					longitude = item.longitude,
					altitude = item.altitude,
				}
			end
		else
			if #missingNames < 8 then missingNames[#missingNames + 1] = item.name end
		end
	end
	local jobs = {}
	for _, sidecar in ipairs(order) do
		jobs[#jobs + 1] = byPath[sidecar]
	end
	return jobs, missingNames
end

local function applyCatalogChunk(catalog, matches, fromIndex, toIndex, settings, progress, total)
	local updated = {}
	local sidecarUpdates = {}
	local chunkCount = toIndex - fromIndex + 1
	local timeout = GeoFixCore.writeTimeoutSeconds(chunkCount)
	local canceledInside = false
	local status = catalog:withWriteAccessDo('GeoFix: fill missing GPS', function()
		for i = fromIndex, toIndex do
			if progress:isCanceled() then
				canceledInside = true
				break
			end
			local m = matches[i]
			local photo = m.target.photo
			local gps = m.gps
			if photo and type(gps) == 'table'
				and type(gps.latitude) == 'number' and type(gps.longitude) == 'number' then
				photo:setRawMetadata('gps', {
					latitude = gps.latitude,
					longitude = gps.longitude,
				})
				local altitude = nil
				if settings.copyAltitude and type(m.altitude) == 'number' then
					photo:setRawMetadata('gpsAltitude', m.altitude)
					altitude = m.altitude
				end
				updated[#updated + 1] = photo
				sidecarUpdates[#sidecarUpdates + 1] = {
					path = m.target.path,
					name = m.target.name,
					latitude = gps.latitude,
					longitude = gps.longitude,
					altitude = altitude,
				}
			end
			progress:setPortionComplete(i, total)
			progress:setCaption(string.format('%d / %d', i, total))
		end
	end, { timeout = timeout })
	return status, updated, sidecarUpdates, canceledInside
end

function GeoFixSidecar.buildApplyMessage(stats)
	local msg = string.format(
		'GPS was saved for %d photo(s) in the catalog and written to %d XMP sidecar(s). The image files were not modified.',
		stats.catalogCount, stats.sidecarsWritten)
	if stats.partial then
		msg = msg .. '\n\nThis run finished only partially (canceled or stopped before every photo was written).'
	end
	local catalogOnly = stats.catalogCount - stats.sidecarsWritten
	if catalogOnly < 0 then catalogOnly = 0 end
	if stats.sidecarsFailed > 0 or #stats.missingNames > 0 then
		msg = msg .. string.format(
			'\n\n%d sidecar(s) could not be written. %d photo(s) have catalog GPS only until the sidecar succeeds.',
			stats.sidecarsFailed + #stats.missingNames, catalogOnly)
		if #stats.failedNames > 0 then
			msg = msg .. '\n' .. table.concat(stats.failedNames, '\n')
		end
		for _, name in ipairs(stats.missingNames) do
			if #stats.failedNames < 8 then
				msg = msg .. '\n' .. name .. ' (no sidecar path)'
			end
		end
	end
	msg = msg .. '\n\nEdit > Undo reverts the catalog only, not the .xmp files.'
		.. '\nLog: ' .. GeoFixSidecar.LOG_PATH_HINT
	return msg
end

function GeoFixSidecar.applyPlan(catalog, plan, settings, context)
	local progress = LrProgressScope {
		title = 'GeoFix: writing GPS coordinates',
		functionContext = context,
	}
	progress:setCancelable(true)

	local updated = {}
	local sidecarUpdates = {}
	local matches = plan.matches
	local total = #matches
	local chunkSize = GeoFixCore.WRITE_CHUNK_SIZE
	local catalogCanceled = false
	logger:info(string.format('writing %d photo(s) in chunks of %d', total, chunkSize))

	local startAt = 1
	while startAt <= total do
		if progress:isCanceled() then
			catalogCanceled = true
			break
		end
		local stopAt = math.min(startAt + chunkSize - 1, total)
		local status, chunkUpdated, chunkSidecars, canceledInside = applyCatalogChunk(
			catalog, matches, startAt, stopAt, settings, progress, total)
		if status ~= 'executed' then
			progress:done()
			logger:warn('withWriteAccessDo returned ' .. tostring(status))
			local prefix = ''
			if #updated > 0 then
				prefix = string.format('%d photo(s) were updated in earlier chunks. ', #updated)
			else
				prefix = 'No changes were made. '
			end
			LrDialogs.message('GeoFix',
				prefix .. 'Lightroom could not get write access to the catalog ('
					.. tostring(status) .. '). Try again when no other operation is running.\n\nLog: '
					.. GeoFixSidecar.LOG_PATH_HINT,
				'critical')
			return
		end
		for _, photo in ipairs(chunkUpdated) do
			updated[#updated + 1] = photo
		end
		for _, item in ipairs(chunkSidecars) do
			sidecarUpdates[#sidecarUpdates + 1] = item
		end
		if canceledInside then
			catalogCanceled = true
			break
		end
		startAt = stopAt + 1
	end

	progress:done()

	local jobs, missingNames = GeoFixSidecar.sidecarJobs(sidecarUpdates)
	local side = GeoFixSidecar.writeSidecars(jobs, context)
	local failedJobs = side.failedJobs or {}
	local pendingJobs = side.pendingJobs or {}
	local sidecarsWritten = side.written or 0
	local failedNames = {}
	for _, name in ipairs(side.failedNames or {}) do
		failedNames[#failedNames + 1] = name
	end
	for _, name in ipairs(missingNames) do
		if #failedNames < 8 then failedNames[#failedNames + 1] = name end
	end

	if #failedJobs > 0 and not side.canceled then
		local answer = LrDialogs.confirm(
			'Retry failed sidecars?',
			string.format(
				'%d sidecar(s) could not be written. Catalog GPS is already set for those photos.\n\n'
					.. 'Retry writing the XMP files? Oversized or non-XMP sidecars will fail again.',
				#failedJobs),
			'Retry',
			'Skip')
		if answer == 'ok' then
			local retry = GeoFixSidecar.writeSidecars(failedJobs, context)
			sidecarsWritten = sidecarsWritten + (retry.written or 0)
			failedJobs = retry.failedJobs or {}
			failedNames = {}
			for _, name in ipairs(retry.failedNames or {}) do
				failedNames[#failedNames + 1] = name
			end
			for _, name in ipairs(missingNames) do
				if #failedNames < 8 then failedNames[#failedNames + 1] = name end
			end
			if retry.canceled then
				side.canceled = true
			end
		end
	end

	local sidecarsFailed = #failedJobs + #pendingJobs
	logger:info(string.format(
		'updated %d photo(s), sidecars=%d failed=%d missingPath=%d',
		#updated, sidecarsWritten, sidecarsFailed, #missingNames))

	if settings.selectUpdated and #updated > 0 then
		LrTasks.pcall(function() catalog:setSelectedPhotos(updated[1], updated) end)
	end

	LrDialogs.message('GeoFix', GeoFixSidecar.buildApplyMessage({
		catalogCount = #updated,
		sidecarsWritten = sidecarsWritten,
		sidecarsFailed = sidecarsFailed,
		failedNames = failedNames,
		missingNames = missingNames,
		partial = catalogCanceled or side.canceled or (#pendingJobs > 0),
	}), 'info')
end

return GeoFixSidecar
