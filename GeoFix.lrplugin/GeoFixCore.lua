--[[----------------------------------------------------------------------------
GeoFixCore.lua

Pure matching logic. No Lightroom SDK imports, so it can be exercised with a
plain Lua interpreter (see tests/test_core.lua). Must stay Lua 5.1 compatible
because that is what Lightroom Classic embeds.

A "record" is a plain table describing one photo:

  {
    id       = <anything unique>,
    name     = <string, for display>,
    path     = <string, optional file path>,
    time     = <number: capture time in seconds, any epoch> or nil,
    gps      = { latitude = <number>, longitude = <number> } or nil,
    altitude = <number> or nil,
  }

Times only need to be comparable with each other, so Lightroom's
"seconds since 2001-01-01" values can be used directly.

Coordinate choice, in order:
  1. Keep a photo that already has GPS.
  2. If a geotagged photo has the same capture time, copy it.
  3. If geotagged photos sit on both sides of the capture time, both are inside
     the interpolation gap, and the speed between them is plausible, place the
     photo on the straight line between them.
  4. Otherwise copy the nearest geotagged photo inside the time window.
  5. Otherwise leave the photo unchanged.
------------------------------------------------------------------------------]]

local GeoFixCore = {}

GeoFixCore.DEFAULT_MAX_DELTA_SECONDS = 600
GeoFixCore.DEFAULT_MAX_INTERPOLATE_SECONDS = 7200
GeoFixCore.DEFAULT_MAX_SPEED_KMH = 250
GeoFixCore.LARGE_PROJECT_COUNT = 2000
GeoFixCore.TEST_MODE_PAIR_LIMIT = 40
GeoFixCore.METADATA_CHUNK_SIZE = 1000
GeoFixCore.SUMMARY_DETAIL_LIMIT = 40
GeoFixCore.WRITE_TIMEOUT_BASE_SECONDS = 120
GeoFixCore.WRITE_TIMEOUT_CAP_SECONDS = 7200
GeoFixCore.WRITE_CHUNK_SIZE = 500

local EARTH_RADIUS_M = 6371000

--- True when the record carries usable coordinates.
-- (0, 0) is treated as "no location": it is what some devices write when the
-- GPS fix was missing and it is never a real photo location in practice.
-- A zero latitude or a zero longitude on its own is valid.
function GeoFixCore.hasGps(record)
	local gps = record and record.gps
	if type(gps) ~= 'table' then return false end
	local lat, lon = gps.latitude, gps.longitude
	if type(lat) ~= 'number' or type(lon) ~= 'number' then return false end
	if lat == 0 and lon == 0 then return false end
	if lat < -90 or lat > 90 or lon < -180 or lon > 180 then return false end
	return true
end

local function byTime(a, b)
	if a.time == b.time then
		return tostring(a.id) < tostring(b.id)
	end
	return a.time < b.time
end

--- First index with time >= t, or n + 1 when every donor is earlier.
local function upperBound(sortedDonors, t)
	local lo, hi = 1, #sortedDonors + 1
	while lo < hi do
		local mid = math.floor((lo + hi) / 2)
		if sortedDonors[mid].time < t then
			lo = mid + 1
		else
			hi = mid
		end
	end
	return lo
end

--- True when coordinates are present but outside valid ranges.
function GeoFixCore.hasInvalidGps(record)
	local gps = record and record.gps
	if type(gps) ~= 'table' then return false end
	local lat, lon = gps.latitude, gps.longitude
	if type(lat) ~= 'number' or type(lon) ~= 'number' then return false end
	if lat == 0 and lon == 0 then return false end
	return lat < -90 or lat > 90 or lon < -180 or lon > 180
end

--- Filters a pool of records down to usable donors (have GPS and a timestamp),
-- sorted by capture time ascending. Equal times are ordered by id.
function GeoFixCore.sortedDonors(pool)
	local donors = {}
	for _, r in ipairs(pool) do
		if GeoFixCore.hasGps(r) and type(r.time) == 'number' then
			donors[#donors + 1] = r
		end
	end
	table.sort(donors, byTime)
	return donors
end

--- Finds the donor whose time is closest to t.
-- @param sortedDonors array sorted ascending by .time (see sortedDonors)
-- @param t            number
-- @return donor record (or nil when there are no donors), absolute delta in seconds
function GeoFixCore.findNearest(sortedDonors, t)
	local n = #sortedDonors
	if n == 0 then return nil, nil end

	local lo = upperBound(sortedDonors, t)
	if lo > n then
		local best = sortedDonors[n]
		return best, math.abs(best.time - t)
	end

	local best = sortedDonors[lo]
	local bestDelta = math.abs(best.time - t)

	if lo > 1 then
		local prev = sortedDonors[lo - 1]
		local prevDelta = math.abs(prev.time - t)
		-- On an exact tie prefer the earlier photo.
		if prevDelta <= bestDelta then
			best, bestDelta = prev, prevDelta
		end
	end

	return best, bestDelta
end

--- The geotagged photos immediately before and after t.
-- Either value is nil when that side does not exist.
function GeoFixCore.neighbors(sortedDonors, t)
	local n = #sortedDonors
	if n == 0 then return nil, nil end

	local lo = upperBound(sortedDonors, t)
	if lo > n then
		return sortedDonors[n], nil
	end
	local pred = nil
	if lo > 1 then pred = sortedDonors[lo - 1] end
	return pred, sortedDonors[lo]
end

--- Great-circle distance in meters. Longitude wraps at the antimeridian.
function GeoFixCore.haversineMeters(lat1, lon1, lat2, lon2)
	local phi1 = math.rad(lat1)
	local phi2 = math.rad(lat2)
	local dphi = math.rad(lat2 - lat1)
	local dlambda = math.rad(lon2 - lon1)
	local sinDphi = math.sin(dphi / 2)
	local sinDlambda = math.sin(dlambda / 2)
	local a = sinDphi * sinDphi + math.cos(phi1) * math.cos(phi2) * sinDlambda * sinDlambda
	if a < 0 then a = 0 end
	if a > 1 then a = 1 end
	return 2 * EARTH_RADIUS_M * math.asin(math.sqrt(a))
end

--- Point at `fraction` (0 = from, 1 = to) along the short longitude arc.
function GeoFixCore.interpolateCoordinate(fromGps, toGps, fraction)
	if fraction < 0 then fraction = 0 end
	if fraction > 1 then fraction = 1 end
	local lat = fromGps.latitude + (toGps.latitude - fromGps.latitude) * fraction
	local dlon = toGps.longitude - fromGps.longitude
	if dlon > 180 then
		dlon = dlon - 360
	elseif dlon < -180 then
		dlon = dlon + 360
	end
	local lon = fromGps.longitude + dlon * fraction
	if lon > 180 then
		lon = lon - 360
	elseif lon <= -180 then
		lon = lon + 360
	end
	return { latitude = lat, longitude = lon }
end

--- Best donor placement for one adjusted capture time.
-- Returns a match table with .method ('exact' or 'interpolated'),
-- a rejection table with .reason ('speed' or 'gap'), or nil when the caller
-- should use the nearest donor.
function GeoFixCore.locate(sortedDonors, t, opts)
	opts = opts or {}
	local interpolate = opts.interpolate
	if interpolate == nil then interpolate = true end
	local maxInterp = tonumber(opts.maxInterpolateSeconds) or GeoFixCore.DEFAULT_MAX_INTERPOLATE_SECONDS
	local maxSpeed = tonumber(opts.maxSpeedKmh) or GeoFixCore.DEFAULT_MAX_SPEED_KMH
	if maxInterp < 0 then maxInterp = 0 end
	if maxSpeed < 0 then maxSpeed = 0 end

	local pred, succ = GeoFixCore.neighbors(sortedDonors, t)
	-- Same capture time: prefer the earlier donor (matches findNearest tie-break).
	local exact = nil
	if succ and succ.time == t then exact = succ end
	if pred and pred.time == t then exact = pred end
	if exact then
		return {
			method = 'exact',
			donor = exact,
			gps = { latitude = exact.gps.latitude, longitude = exact.gps.longitude },
			altitude = exact.altitude,
			delta = 0,
			signedDelta = 0,
		}
	end

	if interpolate and pred and succ then
		local beforeDelta = t - pred.time
		local afterDelta = succ.time - t
		local gap = succ.time - pred.time
		if gap > 0 and beforeDelta >= 0 and afterDelta >= 0
			and beforeDelta <= maxInterp and afterDelta <= maxInterp then
			local meters = GeoFixCore.haversineMeters(
				pred.gps.latitude, pred.gps.longitude,
				succ.gps.latitude, succ.gps.longitude)
			local speedKmh = (meters / gap) * 3.6
			if speedKmh <= maxSpeed then
				local fraction = beforeDelta / gap
				if fraction < 0 then fraction = 0 end
				if fraction > 1 then fraction = 1 end
				local closer = pred
				local closerDelta = beforeDelta
				if afterDelta < beforeDelta then
					closer = succ
					closerDelta = afterDelta
				end
				local altitude = nil
				if type(pred.altitude) == 'number' and type(succ.altitude) == 'number' then
					altitude = pred.altitude + (succ.altitude - pred.altitude) * fraction
				end
				return {
					method = 'interpolated',
					donor = closer,
					before = pred,
					after = succ,
					gps = GeoFixCore.interpolateCoordinate(pred.gps, succ.gps, fraction),
					altitude = altitude,
					delta = closerDelta,
					signedDelta = closer.time - t,
					fraction = fraction,
					speedKmh = speedKmh,
					gap = gap,
				}
			end
			return { reason = 'speed', speedKmh = speedKmh, maxSpeedKmh = maxSpeed }
		end
		if gap > 0 then
			return { reason = 'gap' }
		end
	end

	return nil
end

local function nearestNote(rejected)
	if rejected and rejected.reason == 'speed' then
		return string.format(
			'Nearest photo; interpolation skipped (%.0f km/h exceeds %.0f km/h)',
			rejected.speedKmh or 0, rejected.maxSpeedKmh or 0)
	elseif rejected and rejected.reason == 'gap' then
		return 'Nearest photo; surrounding geotagged photos are outside the interpolation gap'
	end
	return 'Copied from the nearest geotagged photo'
end

local function successNote(found)
	if found.method == 'exact' then
		return 'Copied from a geotagged photo with the same capture time'
	elseif found.method == 'interpolated' then
		return 'Interpolated between the geotagged photos before and after'
	end
	return nearestNote(found)
end

local function tooFarNote(item, donor)
	if item.reason == 'speed' then
		return string.format(
			'Implied travel %.0f km/h exceeds %.0f km/h, and no geotagged photo is inside the nearest-photo window',
			item.speedKmh or 0, item.maxSpeedKmh or 0)
	elseif item.reason == 'gap' then
		return 'Surrounding geotagged photos are outside the interpolation gap, and no geotagged photo is inside the nearest-photo window'
	elseif not donor then
		return 'No geotagged photo with a capture time'
	end
	return 'Nearest geotagged photo is outside the time window'
end

--- Builds the plan of GPS copies to perform.
--
-- @param targets array of records that may receive coordinates
-- @param pool    array of records that may donate coordinates (may overlap targets)
-- @param opts    {
--                  maxDeltaSeconds       = number (default 600), nearest-copy window
--                  clockOffsetSeconds    = number added to every target time (default 0)
--                  interpolate           = boolean (default true)
--                  maxInterpolateSeconds = number (default 7200); both neighbors
--                                          must be at least this close to the target
--                  maxSpeedKmh           = number (default 250)
--                }
-- @return {
--   matches       = { { target=, donor=, method=, gps=, delta=, ... }, ... },
--   tooFar        = { { target=, nearestDelta=, reason=, note= }, ... },
--   noTimestamp   = { record, ... },
--   alreadyTagged = { record, ... },
--   invalidGps    = { record, ... },
--   donorCount    = number,
--   counts        = { exact=, nearest=, interpolated= },
--   rejected      = { speed=, gap= },
--   stats         = { maxDelta=, avgDelta= } or nil,
-- }
function GeoFixCore.plan(targets, pool, opts)
	opts = opts or {}
	local maxDelta = tonumber(opts.maxDeltaSeconds) or GeoFixCore.DEFAULT_MAX_DELTA_SECONDS
	local offset = tonumber(opts.clockOffsetSeconds) or 0
	local interpolate = opts.interpolate
	if interpolate == nil then interpolate = true end
	local maxInterp = tonumber(opts.maxInterpolateSeconds) or GeoFixCore.DEFAULT_MAX_INTERPOLATE_SECONDS
	local maxSpeed = tonumber(opts.maxSpeedKmh) or GeoFixCore.DEFAULT_MAX_SPEED_KMH

	local donors = GeoFixCore.sortedDonors(pool)
	local locateOpts = {
		interpolate = interpolate,
		maxInterpolateSeconds = maxInterp,
		maxSpeedKmh = maxSpeed,
	}

	local result = {
		matches = {},
		tooFar = {},
		noTimestamp = {},
		alreadyTagged = {},
		invalidGps = {},
		donorCount = #donors,
		counts = { exact = 0, nearest = 0, interpolated = 0 },
		rejected = { speed = 0, gap = 0 },
		stats = nil,
	}

	local sum, worst = 0, 0

	for _, target in ipairs(targets) do
		if GeoFixCore.hasGps(target) then
			result.alreadyTagged[#result.alreadyTagged + 1] = target
		elseif GeoFixCore.hasInvalidGps(target) then
			result.invalidGps[#result.invalidGps + 1] = target
		elseif type(target.time) ~= 'number' then
			result.noTimestamp[#result.noTimestamp + 1] = target
		else
			local t = target.time + offset
			local found = GeoFixCore.locate(donors, t, locateOpts)
			if found and found.method then
				found.target = target
				found.note = successNote(found)
				result.matches[#result.matches + 1] = found
				result.counts[found.method] = (result.counts[found.method] or 0) + 1
				sum = sum + found.delta
				if found.delta > worst then worst = found.delta end
			else
				local donor, delta = GeoFixCore.findNearest(donors, t)
				if donor and delta <= maxDelta then
					local match = {
						target = target,
						method = 'nearest',
						donor = donor,
						gps = { latitude = donor.gps.latitude, longitude = donor.gps.longitude },
						altitude = donor.altitude,
						delta = delta,
						signedDelta = donor.time - t,
					}
					if found and found.reason and result.rejected[found.reason] ~= nil then
						match.interpolationRejected = found.reason
						match.rejectedSpeedKmh = found.speedKmh
						match.maxSpeedKmh = found.maxSpeedKmh
						result.rejected[found.reason] = result.rejected[found.reason] + 1
					end
					match.note = nearestNote(found)
					result.matches[#result.matches + 1] = match
					result.counts.nearest = result.counts.nearest + 1
					sum = sum + delta
					if delta > worst then worst = delta end
				else
					local item = {
						target = target,
						nearestDelta = delta,
						reason = donor and 'window' or 'none',
					}
					if found and found.reason and result.rejected[found.reason] ~= nil then
						item.reason = found.reason
						item.speedKmh = found.speedKmh
						item.maxSpeedKmh = found.maxSpeedKmh
						result.rejected[found.reason] = result.rejected[found.reason] + 1
					end
					item.note = tooFarNote(item, donor)
					result.tooFar[#result.tooFar + 1] = item
				end
			end
		end
	end

	if #result.matches > 0 then
		result.stats = { maxDelta = worst, avgDelta = sum / #result.matches }
	end

	return result
end

--- Human readable duration, e.g. "42s", "3m 05s", "2h 10m".
function GeoFixCore.formatDuration(seconds)
	seconds = math.abs(tonumber(seconds) or 0)
	local whole = math.floor(seconds + 0.5)
	if whole < 60 then
		return string.format('%ds', whole)
	elseif whole < 3600 then
		return string.format('%dm %02ds', math.floor(whole / 60), whole % 60)
	else
		local hours = math.floor(whole / 3600)
		local mins = math.floor((whole % 3600) / 60)
		return string.format('%dh %02dm', hours, mins)
	end
end

function GeoFixCore.normalizeScope(scope)
	-- A popup can hand back the item table or its title instead of the value.
	if type(scope) == 'table' then
		if scope.value ~= nil then
			scope = scope.value
		else
			scope = scope.title
		end
	end
	if scope == 'tree' or scope == 'folder' or scope == 'selection' then
		return scope
	end
	if type(scope) == 'string' then
		-- Match the tree title first. It contains the word "folder".
		if scope:find('Entire folder tree', 1, true) then return 'tree' end
		if scope:find('Current folder only', 1, true) then return 'folder' end
		if scope:find('Selected photos only', 1, true) then return 'selection' end
	end
	return 'tree'
end

function GeoFixCore.scopeChoices()
	return {
		{ value = 'tree', title = 'Entire folder tree - one project (recommended)' },
		{ value = 'folder', title = 'Current folder only' },
		{ value = 'selection', title = 'Selected photos only' },
	}
end

function GeoFixCore.scopeTitle(scope)
	scope = GeoFixCore.normalizeScope(scope)
	if scope == 'folder' then return 'Current folder only' end
	if scope == 'selection' then return 'Selected photos only' end
	return 'Entire folder tree - one project'
end

function GeoFixCore.scopeDetail(scope)
	scope = GeoFixCore.normalizeScope(scope)
	if scope == 'folder' then
		return 'Only photos directly in the selected folder are analyzed. Photos in subfolders are left out.'
	elseif scope == 'selection' then
		return 'Only the current selection is analyzed. If fewer than two photos are selected, Lightroom uses every photo in the filmstrip. Subfolders are included only when that filmstrip already lists them.'
	end
	return 'All photos in the selected root folder and every subfolder are analyzed together as one project. Subfolder boundaries are ignored. Any geotagged photo in the tree can supply coordinates to any untagged photo in the tree.'
end

--- Pick one project folder from the folders Lightroom reported.
-- Each record is { id = comparable, parentId = comparable or nil }.
-- parentId may point at another record in the list, or at a parent outside it.
-- @return { kind = 'one'|'ancestor'|'siblings'|'none'|'ambiguous', id = , parentId = }
function GeoFixCore.classifyFolders(records)
	records = records or {}
	if #records == 0 then return { kind = 'none' } end
	if #records == 1 then return { kind = 'one', id = records[1].id } end

	local inSet = {}
	for _, record in ipairs(records) do
		inSet[record.id] = true
	end

	local function parentOf(id)
		for _, record in ipairs(records) do
			if record.id == id then return record.parentId end
		end
		return nil
	end

	local function reaches(id, target, guard)
		if id == target then return true end
		guard = (guard or 0) + 1
		if guard > 64 then return false end
		local parentId = parentOf(id)
		if parentId == nil or not inSet[parentId] then return false end
		return reaches(parentId, target, guard)
	end

	local tops = {}
	for _, record in ipairs(records) do
		if record.parentId == nil or not inSet[record.parentId] then
			tops[#tops + 1] = record
		end
	end

	if #tops == 1 then
		local topId = tops[1].id
		for _, record in ipairs(records) do
			if not reaches(record.id, topId) then
				return { kind = 'ambiguous' }
			end
		end
		return { kind = 'ancestor', id = topId }
	end

	local shared = tops[1] and tops[1].parentId or nil
	if shared == nil then return { kind = 'ambiguous' } end
	for i = 2, #tops do
		if tops[i].parentId ~= shared then
			return { kind = 'ambiguous' }
		end
	end
	return { kind = 'siblings', parentId = shared }
end

--- Catalog write timeout. 120 seconds plus one second per match, capped at 2 hours.
function GeoFixCore.writeTimeoutSeconds(matchCount)
	local n = tonumber(matchCount) or 0
	if n < 0 then n = 0 end
	n = math.floor(n)
	local seconds = GeoFixCore.WRITE_TIMEOUT_BASE_SECONDS + n
	if seconds > GeoFixCore.WRITE_TIMEOUT_CAP_SECONDS then
		seconds = GeoFixCore.WRITE_TIMEOUT_CAP_SECONDS
	end
	return seconds
end

function GeoFixCore.summaryLines(plan, info)
	info = info or {}
	plan = plan or {}
	local counts = plan.counts or { interpolated = 0, nearest = 0, exact = 0 }
	local rejected = plan.rejected or { speed = 0, gap = 0 }
	local scope = GeoFixCore.normalizeScope(info.scope)
	local matches = plan.matches or {}
	local tooFar = plan.tooFar or {}
	local noTimestamp = plan.noTimestamp or {}
	local alreadyTagged = plan.alreadyTagged or {}
	local invalidGps = plan.invalidGps or {}
	local analyzed = info.photoCount
	if type(analyzed) ~= 'number' then
		analyzed = #matches + #tooFar + #noTimestamp + #alreadyTagged + #invalidGps
	end

	local lines = {
		'Scope: ' .. GeoFixCore.scopeTitle(scope),
		GeoFixCore.scopeDetail(scope),
		'Source: ' .. ((type(info.source) == 'string' and info.source ~= '') and info.source or '(none)'),
		string.format('%d photo(s) analyzed, %d geotagged donor(s).', analyzed, plan.donorCount or 0),
		string.format('%d photo(s) have no GPS.', analyzed - #alreadyTagged),
		string.format('%d photo(s) will receive coordinates: %d interpolated, %d nearest, %d exact time.',
			#matches, counts.interpolated or 0, counts.nearest or 0, counts.exact or 0),
	}

	if plan.stats then
		lines[#lines + 1] = string.format('Time to the closer geotagged photo: avg %s, max %s.',
			GeoFixCore.formatDuration(plan.stats.avgDelta),
			GeoFixCore.formatDuration(plan.stats.maxDelta))
	end
	lines[#lines + 1] = string.format('%d already had coordinates.', #alreadyTagged)
	lines[#lines + 1] = string.format('%d had no geotagged photo within %s.',
		#tooFar, GeoFixCore.formatDuration(info.maxDeltaSeconds or GeoFixCore.DEFAULT_MAX_DELTA_SECONDS))
	if #noTimestamp > 0 then
		lines[#lines + 1] = string.format('%d had no capture time and were skipped.', #noTimestamp)
	end
	if #invalidGps > 0 then
		lines[#lines + 1] = string.format(
			'%d had out-of-range GPS coordinates and were left unchanged.', #invalidGps)
	end
	if (rejected.speed or 0) > 0 then
		lines[#lines + 1] = string.format(
			'%d photo(s) were not interpolated because the implied travel speed was too high.',
			rejected.speed)
	end
	if (rejected.gap or 0) > 0 then
		lines[#lines + 1] = string.format(
			'%d photo(s) were not interpolated because the surrounding geotagged photos are outside the interpolation gap.',
			rejected.gap)
	end

	local interpolate = info.interpolate
	if interpolate == nil then interpolate = true end
	if interpolate then
		lines[#lines + 1] = string.format(
			'Interpolation: on, gap %s, max speed %d km/h. Nearest-photo window %s.',
			GeoFixCore.formatDuration(info.maxInterpolateSeconds or GeoFixCore.DEFAULT_MAX_INTERPOLATE_SECONDS),
			math.floor((tonumber(info.maxSpeedKmh) or GeoFixCore.DEFAULT_MAX_SPEED_KMH) + 0.5),
			GeoFixCore.formatDuration(info.maxDeltaSeconds or GeoFixCore.DEFAULT_MAX_DELTA_SECONDS))
	else
		lines[#lines + 1] = string.format(
			'Interpolation: off. Only the nearest geotagged photo inside %s is used.',
			GeoFixCore.formatDuration(info.maxDeltaSeconds or GeoFixCore.DEFAULT_MAX_DELTA_SECONDS))
	end

	if info.copyAltitude == false then
		lines[#lines + 1] = 'Altitude: left unchanged.'
	else
		lines[#lines + 1] = 'Altitude: copied from the donor, or blended when both surrounding photos have it.'
	end

	local offset = tonumber(info.clockOffsetSeconds) or 0
	if offset ~= 0 then
		lines[#lines + 1] = string.format(
			'Camera clock offset: %+d s, applied to untagged photos before matching.', offset)
	end
	if type(info.reportPath) == 'string' and info.reportPath ~= '' then
		lines[#lines + 1] = 'CSV report: ' .. info.reportPath
	elseif info.reportSkipped then
		lines[#lines + 1] = 'CSV report was not saved.'
	end

	return lines
end

function GeoFixCore.matchLine(match)
	local gps = match.gps or {}
	local lat = type(gps.latitude) == 'number' and gps.latitude or 0
	local lon = type(gps.longitude) == 'number' and gps.longitude or 0
	local targetName = tostring(match.target and match.target.name or '')
	if match.method == 'interpolated' then
		return string.format('%s  <-  %.6f, %.6f  (interpolated between %s and %s, %.0f km/h)',
			targetName, lat, lon,
			tostring(match.before and match.before.name or ''),
			tostring(match.after and match.after.name or ''),
			tonumber(match.speedKmh) or 0)
	end
	local signed = tonumber(match.signedDelta) or 0
	local sign = signed < 0 and '-' or '+'
	local how = match.method == 'exact' and 'exact time' or 'nearest'
	return string.format('%s  <-  %s  (%s, %s%s)',
		targetName,
		tostring(match.donor and match.donor.name or ''),
		how, sign, GeoFixCore.formatDuration(match.delta))
end

function GeoFixCore.detailText(plan, maxLines)
	if maxLines == nil then maxLines = GeoFixCore.SUMMARY_DETAIL_LIMIT end
	local lines = {}
	local matches = (plan and plan.matches) or {}
	for i, match in ipairs(matches) do
		if i > maxLines then
			lines[#lines + 1] = string.format('... and %d more', #matches - maxLines)
			break
		end
		lines[#lines + 1] = GeoFixCore.matchLine(match)
	end
	return table.concat(lines, '\n')
end

function GeoFixCore.deltaLabel(match, offset)
	local gps = match.gps or {}
	local lat = type(gps.latitude) == 'number' and gps.latitude or 0
	local lon = type(gps.longitude) == 'number' and gps.longitude or 0
	local text
	if match.method == 'interpolated' then
		text = string.format(
			'Interpolated %d%% of the way from %s to %s, %s apart, about %.0f km/h. Will write %.6f, %.6f.',
			math.floor(((tonumber(match.fraction) or 0) * 100) + 0.5),
			tostring(match.before and match.before.name or ''),
			tostring(match.after and match.after.name or ''),
			GeoFixCore.formatDuration(match.gap),
			tonumber(match.speedKmh) or 0,
			lat, lon)
		if type(match.altitude) == 'number' then
			text = text .. string.format(' Altitude %.0f m.', match.altitude)
		end
	elseif match.method == 'exact' then
		text = string.format('Same capture time as %s. Will write %.6f, %.6f.',
			tostring(match.donor and match.donor.name or ''), lat, lon)
	else
		local signed = tonumber(match.signedDelta) or 0
		local relation
		if signed < 0 then
			relation = 'Donor is ' .. GeoFixCore.formatDuration(match.delta) .. ' earlier'
		elseif (tonumber(match.delta) or 0) == 0 then
			relation = 'Same capture time'
		else
			relation = 'Donor is ' .. GeoFixCore.formatDuration(match.delta) .. ' later'
		end
		text = string.format('%s. Will write %.6f, %.6f. %s',
			relation, lat, lon, tostring(match.note or ''))
	end
	offset = tonumber(offset) or 0
	if offset ~= 0 then
		text = string.format('%s Clock offset %+d s was applied to the untagged photo.', text, offset)
	end
	return text
end

local function csvField(value)
	if value == nil then return '' end
	local s = tostring(value)
	-- Plain numbers stay numeric so a negative longitude is not treated as a formula.
	if not s:match('^%-?%d+%.?%d*$') then
		if s:match('^[=+@]') or s:match('^%-') or s:match('^\t') or s:match('^\r') then
			s = "'" .. s
		end
	end
	if s:find('[",\r\n]') then
		return '"' .. s:gsub('"', '""') .. '"'
	end
	return s
end

local function fmtNum(value, pattern)
	if type(value) ~= 'number' then return '' end
	return string.format(pattern, value)
end

local function csvSpeed(extra)
	local speed = extra.speedKmh
	if type(speed) ~= 'number' then speed = extra.rejectedSpeedKmh end
	return fmtNum(speed, '%.1f')
end

--- CSV text for every analyzed photo. UTF-8, no BOM (the plug-in adds a BOM on write).
-- Filenames that spreadsheets would treat as formulas are prefixed.
function GeoFixCore.buildReport(plan, meta)
	plan = plan or {}
	meta = meta or {}
	local copyAltitude = meta.copyAltitude ~= false
	local scope = GeoFixCore.normalizeScope(meta.scope)
	local source = meta.source
	local lines = {
		'scope,source,id,path,target,status,method,latitude,longitude,altitude,delta_seconds,donor,before,after,fraction,speed_kmh,note',
	}

	local function add(status, target, extra)
		extra = extra or {}
		target = target or {}
		local gps = extra.gps
		local altitude = extra.altitude
		if status == 'already_tagged' then
			gps = target.gps
			altitude = target.altitude
		end
		if status == 'match' and not copyAltitude then
			altitude = nil
		end
		local lat, lon
		if type(gps) == 'table' then
			lat = gps.latitude
			lon = gps.longitude
		end
		local fields = {
			csvField(scope),
			csvField(source),
			csvField(target.id),
			csvField(target.path),
			csvField(target.name),
			csvField(status),
			csvField(extra.method),
			csvField(fmtNum(lat, '%.6f')),
			csvField(fmtNum(lon, '%.6f')),
			csvField(fmtNum(altitude, '%.3f')),
			csvField(fmtNum(extra.delta, '%.3f')),
			csvField(extra.donor and extra.donor.name),
			csvField(extra.before and extra.before.name),
			csvField(extra.after and extra.after.name),
			csvField(fmtNum(extra.fraction, '%.4f')),
			csvField(csvSpeed(extra)),
			csvField(extra.note),
		}
		lines[#lines + 1] = table.concat(fields, ',')
	end

	for _, match in ipairs(plan.matches or {}) do
		add('match', match.target, match)
	end
	for _, item in ipairs(plan.tooFar or {}) do
		add('too_far', item.target, {
			delta = item.nearestDelta,
			note = item.note,
			speedKmh = item.speedKmh,
		})
	end
	for _, target in ipairs(plan.noTimestamp or {}) do
		add('no_timestamp', target, { note = 'No capture time' })
	end
	for _, target in ipairs(plan.invalidGps or {}) do
		add('invalid_gps', target, { note = 'Out-of-range GPS coordinates left unchanged' })
	end
	for _, target in ipairs(plan.alreadyTagged or {}) do
		add('already_tagged', target, { note = 'Already had GPS coordinates' })
	end

	return table.concat(lines, '\n') .. '\n'
end

GeoFixCore.PLAN_YIELD_EVERY = 2000

--- Same as plan(), but calls onYield every PLAN_YIELD_EVERY targets when provided.
function GeoFixCore.planWithYield(targets, pool, opts, onYield)
	opts = opts or {}
	if type(onYield) ~= 'function' or #targets < GeoFixCore.PLAN_YIELD_EVERY then
		return GeoFixCore.plan(targets, pool, opts)
	end
	local combined = {
		matches = {},
		tooFar = {},
		noTimestamp = {},
		alreadyTagged = {},
		invalidGps = {},
		donorCount = 0,
		counts = { exact = 0, nearest = 0, interpolated = 0 },
		rejected = { speed = 0, gap = 0 },
		stats = nil,
	}
	local sum, worst, matchCount = 0, 0, 0
	local startAt = 1
	while startAt <= #targets do
		local stopAt = math.min(startAt + GeoFixCore.PLAN_YIELD_EVERY - 1, #targets)
		local slice = {}
		for i = startAt, stopAt do
			slice[#slice + 1] = targets[i]
		end
		local part = GeoFixCore.plan(slice, pool, opts)
		combined.donorCount = part.donorCount
		for _, m in ipairs(part.matches) do
			combined.matches[#combined.matches + 1] = m
			matchCount = matchCount + 1
			sum = sum + (m.delta or 0)
			if (m.delta or 0) > worst then worst = m.delta end
		end
		for _, item in ipairs(part.tooFar) do
			combined.tooFar[#combined.tooFar + 1] = item
		end
		for _, item in ipairs(part.noTimestamp) do
			combined.noTimestamp[#combined.noTimestamp + 1] = item
		end
		for _, item in ipairs(part.alreadyTagged) do
			combined.alreadyTagged[#combined.alreadyTagged + 1] = item
		end
		for _, item in ipairs(part.invalidGps or {}) do
			combined.invalidGps[#combined.invalidGps + 1] = item
		end
		for key, value in pairs(part.counts) do
			combined.counts[key] = (combined.counts[key] or 0) + value
		end
		for key, value in pairs(part.rejected) do
			combined.rejected[key] = (combined.rejected[key] or 0) + value
		end
		onYield(stopAt, #targets)
		startAt = stopAt + 1
	end
	if matchCount > 0 then
		combined.stats = { maxDelta = worst, avgDelta = sum / matchCount }
	end
	return combined
end

--- Iterator-friendly CSV rows (header first). Used to stream large reports.
function GeoFixCore.eachReportRow(plan, meta, emit)
	local csv = GeoFixCore.buildReport(plan, meta):gsub('\n+$', '')
	for line in (csv .. '\n'):gmatch('(.-)\n') do
		emit(line)
	end
end

return GeoFixCore
