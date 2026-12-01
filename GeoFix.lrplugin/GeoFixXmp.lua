--[[----------------------------------------------------------------------------
GeoFixXmp.lua

XMP sidecar path helpers and GPS merge. No Lightroom SDK imports.
------------------------------------------------------------------------------]]

local GeoFixXmp = {}

--- XMP sidecar next to a photo. `IMG_0001.CR3` -> `IMG_0001.xmp` in the same directory.
-- The image path itself is never returned.
function GeoFixXmp.sidecarPath(photoPath)
	if type(photoPath) ~= 'string' or photoPath == '' then return nil end
	local slash = photoPath:match('^.*()[/\\]')
	local dir, leaf
	if slash then
		dir = photoPath:sub(1, slash)
		leaf = photoPath:sub(slash + 1)
	else
		dir = ''
		leaf = photoPath
	end
	if leaf == '' or leaf == '.' or leaf == '..' then return nil end
	if leaf:find('[/\\]', 1, false) then return nil end
	local base = leaf:match('^(.*)%.[^%.\\/]+$')
	if not base or base == '' then base = leaf end
	if base == '' or base == '.' or base == '..' then return nil end
	return dir .. base .. '.xmp'
end

--- EXIF GPS text used by Lightroom sidecars, e.g. "41,24.202800N".
-- @return text, ref ("N"/"S" or "E"/"W")
function GeoFixXmp.formatExifCoord(degrees, isLatitude)
	local negative = degrees < 0
	local ref
	if isLatitude then
		ref = negative and 'S' or 'N'
	else
		ref = negative and 'W' or 'E'
	end
	local absv = math.abs(degrees)
	local deg = math.floor(absv)
	local minutes = (absv - deg) * 60
	if minutes >= 59.9999995 then
		minutes = 0
		deg = deg + 1
	end
	return string.format('%d,%.6f%s', deg, minutes, ref), ref
end

local function patternQuote(text)
	return (text:gsub('(%W)', '%%%1'))
end

local function exifPrefix(xml)
	local prefix = xml:match('xmlns:([%w_%-]+)="http://ns%.adobe%.com/exif/1%.0/"')
	if prefix and prefix ~= '' then return prefix end
	return 'exif'
end

local function countTagOccurrences(xml, prefix, tag)
	local n = 0
	local _, a = xml:gsub(prefix .. ':' .. tag .. '="', '')
	n = n + a
	local _, b = xml:gsub(prefix .. ':' .. tag .. "='", '')
	n = n + b
	local _, c = xml:gsub('<' .. prefix .. ':' .. tag .. '>', '')
	n = n + c
	return n
end

local function hasExifTag(xml, prefix, tag)
	return countTagOccurrences(xml, prefix, tag) > 0
end

local function replaceExifTag(xml, prefix, tag, value)
	local quoted = patternQuote(prefix)
	local found = false
	local attr = prefix .. ':' .. tag .. '="'
	if xml:find(attr, 1, true) then
		xml = xml:gsub('(' .. quoted .. ':' .. tag .. '=")[^"]*(")', function(open, close)
			return open .. value .. close
		end)
		found = true
	end
	local attrSingle = prefix .. ':' .. tag .. "='"
	if xml:find(attrSingle, 1, true) then
		xml = xml:gsub('(' .. quoted .. ':' .. tag .. "=')[^']*(')", function(open, close)
			return open .. value .. close
		end)
		found = true
	end
	local openElem = '<' .. prefix .. ':' .. tag .. '>'
	if xml:find(openElem, 1, true) then
		xml = xml:gsub('(<' .. quoted .. ':' .. tag .. '>%s*)[^<]*(%s*</' .. quoted .. ':' .. tag .. '>)', function(open, close)
			return open .. value .. close
		end)
		found = true
	end
	return xml, found
end

local function looksLikeXmp(xml)
	return xml:find('x:xmpmeta', 1, true)
		or xml:find('rdf:RDF', 1, true)
		or xml:find('<rdf:Description', 1, true)
end

local function countDescriptions(xml)
	local _, n = xml:gsub('<rdf:Description', '')
	return n
end

local function insertExifAttrs(xml, prefix, attrs)
	local startAt = xml:find('<rdf:Description', 1, true)
	if not startAt then return nil end
	local closeAt = xml:find('>', startAt, true)
	if not closeAt then return nil end
	local insertAt = closeAt
	if xml:sub(closeAt - 1, closeAt - 1) == '/' then
		insertAt = closeAt - 1
	end
	local addition = ' ' .. attrs
	local xmlns = 'xmlns:' .. prefix .. '='
	if not xml:find(xmlns, 1, true) then
		addition = ' xmlns:' .. prefix .. '="http://ns.adobe.com/exif/1.0/"' .. addition
	end
	return xml:sub(1, insertAt - 1) .. addition .. xml:sub(insertAt)
end

local function minimalXmp(latText, lonText, latRef, lonRef, altText, altRef)
	local altitude = ''
	if altText then
		altitude = '\n    exif:GPSAltitude="' .. altText .. '"\n    exif:GPSAltitudeRef="' .. altRef .. '"'
	end
	return '<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>\n'
		.. '<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="GeoFix">\n'
		.. ' <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\n'
		.. '  <rdf:Description rdf:about=""\n'
		.. '    xmlns:exif="http://ns.adobe.com/exif/1.0/"\n'
		.. '    exif:GPSLatitude="' .. latText .. '"\n'
		.. '    exif:GPSLongitude="' .. lonText .. '"\n'
		.. '    exif:GPSLatitudeRef="' .. latRef .. '"\n'
		.. '    exif:GPSLongitudeRef="' .. lonRef .. '"' .. altitude .. '>\n'
		.. '  </rdf:Description>\n'
		.. ' </rdf:RDF>\n'
		.. '</x:xmpmeta>\n'
		.. '<?xpacket end="w"?>\n'
end

--- Merge GPS into an XMP sidecar. Other tags are left in place.
-- A nil or blank document becomes a new sidecar. A non-XMP document is refused.
-- Multiple GPSLatitude occurrences or multiple rdf:Description blocks with GPS
-- are refused as ambiguous. A nil altitude leaves existing altitude tags unchanged.
-- @return xml, error
function GeoFixXmp.upsertGpsXmp(existing, latitude, longitude, altitude)
	if type(latitude) ~= 'number' or type(longitude) ~= 'number' then
		return nil, 'missing coordinates'
	end
	local latText, latRef = GeoFixXmp.formatExifCoord(latitude, true)
	local lonText, lonRef = GeoFixXmp.formatExifCoord(longitude, false)
	local altText, altRef
	if type(altitude) == 'number' then
		local hundredths = math.floor(math.abs(altitude) * 100 + 0.5)
		altText = string.format('%d/100', hundredths)
		altRef = altitude < 0 and '1' or '0'
	end

	if existing == nil or existing:match('^%s*$') then
		return minimalXmp(latText, lonText, latRef, lonRef, altText, altRef), nil
	end
	if not looksLikeXmp(existing) then
		return nil, 'sidecar is not XMP'
	end

	local prefix = exifPrefix(existing)
	if countTagOccurrences(existing, prefix, 'GPSLatitude') > 1
		or countTagOccurrences(existing, prefix, 'GPSLongitude') > 1 then
		return nil, 'ambiguous XMP GPS'
	end
	-- GPS in a second rdf:Description would leave a stale copy after updating the first.
	if countDescriptions(existing) > 1 then
		local first = existing:find('<rdf:Description', 1, true)
		local second = first and existing:find('<rdf:Description', first + 1, true)
		if second then
			local rest = existing:sub(second)
			if hasExifTag(rest, prefix, 'GPSLatitude')
				or hasExifTag(rest, prefix, 'GPSLongitude') then
				return nil, 'ambiguous XMP GPS'
			end
		end
	end

	local xml = existing
	xml = replaceExifTag(xml, prefix, 'GPSLatitude', latText)
	xml = replaceExifTag(xml, prefix, 'GPSLongitude', lonText)
	xml = replaceExifTag(xml, prefix, 'GPSLatitudeRef', latRef)
	xml = replaceExifTag(xml, prefix, 'GPSLongitudeRef', lonRef)
	if altText then
		xml = replaceExifTag(xml, prefix, 'GPSAltitude', altText)
		xml = replaceExifTag(xml, prefix, 'GPSAltitudeRef', altRef)
	end

	local missing = {}
	if not hasExifTag(xml, prefix, 'GPSLatitude') then
		missing[#missing + 1] = prefix .. ':GPSLatitude="' .. latText .. '"'
	end
	if not hasExifTag(xml, prefix, 'GPSLongitude') then
		missing[#missing + 1] = prefix .. ':GPSLongitude="' .. lonText .. '"'
	end
	if not hasExifTag(xml, prefix, 'GPSLatitudeRef') then
		missing[#missing + 1] = prefix .. ':GPSLatitudeRef="' .. latRef .. '"'
	end
	if not hasExifTag(xml, prefix, 'GPSLongitudeRef') then
		missing[#missing + 1] = prefix .. ':GPSLongitudeRef="' .. lonRef .. '"'
	end
	if altText and not hasExifTag(xml, prefix, 'GPSAltitude') then
		missing[#missing + 1] = prefix .. ':GPSAltitude="' .. altText .. '"'
	end
	if altText and not hasExifTag(xml, prefix, 'GPSAltitudeRef') then
		missing[#missing + 1] = prefix .. ':GPSAltitudeRef="' .. altRef .. '"'
	end
	if #missing > 0 then
		xml = insertExifAttrs(xml, prefix, table.concat(missing, ' '))
		if not xml then return nil, 'could not find an XMP description' end
	end
	return xml, nil
end

return GeoFixXmp
