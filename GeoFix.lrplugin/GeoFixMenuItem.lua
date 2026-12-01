--[[----------------------------------------------------------------------------
GeoFixMenuItem.lua

Library > Plug-in Extras > GeoFix: Fill missing GPS...

Orchestrates settings, collection, matching, summary/test mode, and apply.
------------------------------------------------------------------------------]]

local LrApplication = import 'LrApplication'
local LrBinding = import 'LrBinding'
local LrDialogs = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrProgressScope = import 'LrProgressScope'
local LrTasks = import 'LrTasks'
local LrView = import 'LrView'

local GeoFixCollect = require 'GeoFixCollect'
local GeoFixCore = require 'GeoFixCore'
local GeoFixPrefs = require 'GeoFixPrefs'
local GeoFixReview = require 'GeoFixReview'
local GeoFixSidecar = require 'GeoFixSidecar'
local logger = require 'GeoFixLogger'

local bind = LrView.bind

local function listValueEquals(selected, itemValue)
	if type(selected) ~= 'table' then
		return selected == itemValue
	end
	local n = #selected
	if n > 0 then
		for i = 1, n do
			if selected[i] == itemValue then return true end
		end
		return false
	end
	for _, entry in pairs(selected) do
		if entry == itemValue then return true end
	end
	return false
end

local UNIT_ITEMS = {
	{ title = 'seconds', value = 1 },
	{ title = 'minutes', value = 60 },
	{ title = 'hours', value = 3600 },
}

--------------------------------------------------------------------------------
-- Settings dialog
--------------------------------------------------------------------------------

local function showSettingsDialog(context, folderItems, folderNote, selectedFolder, folderCapHit)
	local props = LrBinding.makePropertyTable(context)
	GeoFixPrefs.applyTo(props)
	props.scope = GeoFixCore.normalizeScope(props.scope)
	props.allFolderItems = folderItems or {}
	props.folderFilter = ''
	props.folderItems = props.allFolderItems
	if selectedFolder and selectedFolder ~= 'none' then
		props.folderIndex = { selectedFolder }
	else
		props.folderIndex = {}
	end

	props:addObserver('folderFilter', function()
		props.folderItems = GeoFixCollect.filterFolderItems(props.allFolderItems, props.folderFilter)
	end)

	local scopeItems = {}
	for _, choice in ipairs(GeoFixCore.scopeChoices()) do
		scopeItems[#scopeItems + 1] = { title = choice.title, value = choice.value }
	end

	local f = LrView.osFactory()
	local labelWidth = LrView.share('geofix_label')

	local capNote = ''
	if folderCapHit then
		capNote = ' Folder list is capped at 5,000 entries; filter by name if the project root is missing.'
	end

	local contents = f:scrolled_view {
		width = 780,
		height = 560,
		f:column {
		bind_to_object = props,
		spacing = f:control_spacing(),

		f:static_text {
			title = 'Choose the project scope first. Entire folder tree treats the selected root and every subfolder as one project, then fills in the best coordinates available.',
			width_in_chars = 82,
			height_in_lines = 3,
		},
		f:static_text {
			title = 'Folder scopes include every photo in the folder tree, not the Library filter bar.',
			width_in_chars = 82,
			height_in_lines = 2,
			font = '<system/small>',
		},

		f:spacer { height = 4 },
		f:static_text { title = 'Project scope', font = '<system/bold>' },

		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Scope:', alignment = 'right', width = labelWidth },
			f:popup_menu {
				bind_to_object = props,
				value = bind {
					key = 'scope',
					bind_to_object = props,
				},
				items = scopeItems,
				value_equal = function(current, itemValue)
					return GeoFixCore.normalizeScope(current) == itemValue
				end,
				width_in_chars = 52,
			},
		},

		f:static_text {
			title = bind {
				key = 'scope',
				transform = function(value)
					return GeoFixCore.scopeDetail(value)
				end,
			},
			width_in_chars = 82,
			height_in_lines = 4,
		},

		f:static_text { title = 'Project folder', font = '<system/bold>' },
		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Filter:', alignment = 'right', width = labelWidth },
			f:edit_field {
				value = bind 'folderFilter',
				width_in_chars = 40,
				immediate = true,
				enabled = bind {
					key = 'scope',
					bind_to_object = props,
					transform = function(value)
						return GeoFixCore.normalizeScope(value) ~= 'selection'
					end,
				},
			},
		},
		f:simple_list {
			bind_to_object = props,
			items = bind 'folderItems',
			value = bind 'folderIndex',
			width = 740,
			height = 160,
			value_equal = listValueEquals,
			enabled = bind {
				key = 'scope',
				bind_to_object = props,
				transform = function(value)
					return GeoFixCore.normalizeScope(value) ~= 'selection'
				end,
			},
		},
		f:static_text {
			title = (folderNote or '') .. capNote,
			width_in_chars = 82,
			height_in_lines = 3,
		},

		f:separator { fill_horizontal = 1 },
		f:static_text { title = 'Coordinates', font = '<system/bold>' },

		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Max time difference:', alignment = 'right', width = labelWidth },
			f:edit_field {
				value = bind 'maxDeltaValue',
				min = 0, max = 1000000, precision = 0,
				width_in_chars = 7,
				immediate = true,
			},
			f:popup_menu { value = bind 'maxDeltaUnit', items = UNIT_ITEMS },
		},

		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Camera clock offset (s):', alignment = 'right', width = labelWidth },
			f:edit_field {
				value = bind 'clockOffsetSeconds',
				min = -604800, max = 604800, precision = 0,
				width_in_chars = 7,
				immediate = true,
			},
			f:static_text {
				title = 'Added to the untagged photo\'s time before matching. '
					.. 'E.g. the camera clock runs 90 s behind the phone: enter 90.',
				width_in_chars = 55,
				height_in_lines = 2,
			},
		},

		f:checkbox {
			title = 'Interpolate between the geotagged photos before and after (best coordinates)',
			value = bind 'interpolate',
		},

		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Interpolation gap:', alignment = 'right', width = labelWidth },
			f:edit_field {
				value = bind 'maxInterpValue',
				min = 0, max = 1000000, precision = 0,
				width_in_chars = 7,
				immediate = true,
				enabled = bind 'interpolate',
			},
			f:popup_menu {
				value = bind 'maxInterpUnit',
				items = UNIT_ITEMS,
				enabled = bind 'interpolate',
			},
		},

		f:row {
			spacing = f:label_spacing(),
			f:static_text { title = 'Max travel speed (km/h):', alignment = 'right', width = labelWidth },
			f:edit_field {
				value = bind 'maxSpeedKmh',
				min = 0, max = 2000, precision = 0,
				width_in_chars = 7,
				immediate = true,
				enabled = bind 'interpolate',
			},
			f:static_text {
				title = 'Both surrounding photos must be inside this gap. '
					.. 'Faster travel falls back to the nearest photo. Raise the speed for trains or flights.',
				width_in_chars = 62,
				height_in_lines = 2,
			},
		},

		f:spacer { height = 4 },

		f:checkbox { title = 'Copy altitude too (when it can be estimated)', value = bind 'copyAltitude' },
		f:checkbox { title = 'Select the updated photos when done', value = bind 'selectUpdated' },
		f:checkbox {
			title = 'Test mode: show both photos side by side and confirm each match',
			value = bind 'testMode',
		},
		f:checkbox { title = 'Dry run (analyze and report, do not change anything)', value = bind 'dryRun' },
		f:checkbox {
			title = 'Save a CSV report (filenames, capture times, and coordinates)',
			value = bind 'writeReport',
		},
		f:static_text {
			title = 'Coordinates are written to the .xmp sidecar beside each photo. The image file is not modified.',
			width_in_chars = 82,
			height_in_lines = 2,
		},
		},
	}

	local result = LrDialogs.presentModalDialog {
		title = 'GeoFix: Fill missing GPS',
		contents = contents,
		actionVerb = 'Analyze',
	}
	if result ~= 'ok' then return nil end

	props.scope = GeoFixCore.normalizeScope(props.scope)
	GeoFixPrefs.saveFrom(props)

	local value = tonumber(props.maxDeltaValue) or 0
	local unit = tonumber(props.maxDeltaUnit) or 1
	local interpValue = tonumber(props.maxInterpValue) or 0
	local interpUnit = tonumber(props.maxInterpUnit) or 1
	return {
		maxDeltaSeconds = value * unit,
		clockOffsetSeconds = tonumber(props.clockOffsetSeconds) or 0,
		copyAltitude = props.copyAltitude and true or false,
		scope = GeoFixCore.normalizeScope(props.scope),
		interpolate = props.interpolate and true or false,
		maxInterpolateSeconds = interpValue * interpUnit,
		maxSpeedKmh = tonumber(props.maxSpeedKmh) or GeoFixCore.DEFAULT_MAX_SPEED_KMH,
		writeReport = props.writeReport and true or false,
		selectUpdated = props.selectUpdated and true or false,
		testMode = props.testMode and true or false,
		dryRun = props.dryRun and true or false,
		folderIndex = type(props.folderIndex) == 'table' and props.folderIndex[1] or props.folderIndex,
	}
end

--------------------------------------------------------------------------------
-- Summary / report / test mode
--------------------------------------------------------------------------------

local function showSummaryDialog(plan, settings, info)
	local f = LrView.osFactory()
	local lines = GeoFixCore.summaryLines(plan, {
		scope = settings.scope,
		source = info.source,
		photoCount = info.photoCount,
		interpolate = settings.interpolate,
		maxInterpolateSeconds = settings.maxInterpolateSeconds,
		maxSpeedKmh = settings.maxSpeedKmh,
		maxDeltaSeconds = settings.maxDeltaSeconds,
		clockOffsetSeconds = settings.clockOffsetSeconds,
		copyAltitude = settings.copyAltitude,
		reportPath = info.reportPath,
		reportSkipped = info.reportSkipped,
	})
	local details = GeoFixCore.detailText(plan)

	local rows = {
		spacing = f:control_spacing(),
		f:scrolled_view {
			width = 720,
			height = 220,
			f:static_text {
				title = table.concat(lines, '\n'),
				width_in_chars = 90,
				height_in_lines = #lines + 6,
			},
		},
	}

	if #plan.matches > 0 then
		local shown = math.min(#plan.matches, GeoFixCore.SUMMARY_DETAIL_LIMIT)
		if #plan.matches > GeoFixCore.SUMMARY_DETAIL_LIMIT then
			shown = shown + 1
		end
		rows[#rows + 1] = f:separator { fill_horizontal = 1 }
		rows[#rows + 1] = f:static_text {
			title = 'target  <-  coordinates or donor',
			font = '<system/small/bold>',
		}
		rows[#rows + 1] = f:scrolled_view {
			width = 720,
			height = 260,
			f:static_text {
				title = details,
				width_in_chars = 110,
				height_in_lines = shown,
				font = '<system/small>',
			},
		}
	end

	local canApply = (#plan.matches > 0) and not settings.dryRun
	local result = LrDialogs.presentModalDialog {
		title = settings.dryRun and 'GeoFix: Dry run result' or 'GeoFix: Review changes',
		contents = f:column(rows),
		actionVerb = canApply and string.format('Apply to %d photo(s)', #plan.matches) or 'Close',
		cancelVerb = canApply and 'Cancel' or '< exclude >',
	}
	return canApply and result == 'ok'
end

local function saveReport(plan, settings, sourceLabel)
	if not settings.writeReport then return nil, false end
	local selected = LrDialogs.runSavePanel {
		title = 'Save GeoFix CSV report',
		prompt = 'Save report',
		requiredFileType = 'csv',
		canCreateDirectories = true,
	}
	if type(selected) ~= 'string' or selected == '' then
		return nil, true
	end
	local path = selected
	if not path:lower():match('%.csv$') then
		path = path .. '.csv'
	end
	local ok, err = pcall(function()
		local file, openErr = io.open(path, 'wb')
		if not file then error(openErr or 'could not open file') end
		file:write('\239\187\191')
		local first = true
		GeoFixCore.eachReportRow(plan, {
			scope = settings.scope,
			source = sourceLabel,
			copyAltitude = settings.copyAltitude,
		}, function(line)
			if not first then file:write('\n') end
			first = false
			file:write(line)
		end)
		file:write('\n')
		file:close()
	end)
	if not ok then
		logger:warn('csv report failed')
		LrDialogs.message('GeoFix',
			'The CSV report could not be written. The analysis is still available.\n\n' .. tostring(err)
				.. '\n\nLog: ' .. GeoFixSidecar.LOG_PATH_HINT,
			'info')
		return nil, true
	end
	logger:info('csv report written')
	return path, false
end

local function wantTestMode(settings, matchCount)
	if not settings.testMode or matchCount <= 0 then return false end
	if matchCount <= GeoFixCore.TEST_MODE_PAIR_LIMIT then return true end
	-- Prefer Summary as the affirmative action; Review is the other choice.
	local answer = LrDialogs.confirm(
		'Too many matches for one-by-one review',
		string.format(
			'%d matches would open one by one. Choose Summary to see the list without loading previews, or Review one by one.',
			matchCount),
		'Summary',
		'Review one by one')
	return answer == 'cancel'
end

--------------------------------------------------------------------------------
-- Main
--------------------------------------------------------------------------------

local function main(context)
	local catalog = LrApplication.activeCatalog()
	local folderProgress = LrProgressScope {
		title = 'GeoFix: listing folders',
		functionContext = context,
	}
	folderProgress:setCancelable(true)
	local info = GeoFixCollect.loadFolderContext(catalog, folderProgress)
	local listCanceled = folderProgress:isCanceled()
	folderProgress:done()
	if listCanceled then return end

	local folderCapHit = #(info.catalogFolders or {}) >= 5000
	local detected, choice = GeoFixCollect.chooseFolder(info.entries)
	local items, selectedFolder = GeoFixCollect.folderMenu(info.catalogFolders, detected)
	local note
	if detected then
		note = 'Selected in the Folders panel: '
			.. GeoFixCollect.folderLabel(detected.path, detected.name)
			.. '. Pick another row to change the project root.'
	elseif choice == 'ambiguous' then
		note = 'Several unrelated folders are selected in the Folders panel. Pick the project root below.'
	else
		note = 'No folder is selected in the Folders panel. Pick the project root below.'
	end
	local settings = showSettingsDialog(context, items, note, selectedFolder, folderCapHit)
	if not settings then return end
	if settings.scope ~= 'selection' then
		settings.projectFolder = GeoFixCollect.folderByMenuValue(info.catalogFolders, settings.folderIndex)
	end

	local photos, sourceLabel, err = GeoFixCollect.collectProject(catalog, settings)
	if err then
		LrDialogs.message('GeoFix', err, 'info')
		return
	end
	if not photos or #photos == 0 then
		LrDialogs.message('GeoFix',
			'There are no photos in this project.\n\n' .. GeoFixCore.scopeDetail(settings.scope),
			'info')
		return
	end

	logger:info(string.format(
		'scope=%s photos=%d maxDelta=%ds interp=%s interpGap=%ds speed=%d offset=%ds',
		settings.scope, #photos, settings.maxDeltaSeconds, tostring(settings.interpolate),
		settings.maxInterpolateSeconds, settings.maxSpeedKmh, settings.clockOffsetSeconds))

	if #photos >= GeoFixCore.LARGE_PROJECT_COUNT then
		local answer = LrDialogs.confirm(
			'Read a large project?',
			string.format(
				'%s\n\n%d photos\n%s\n\nDonor and missing-GPS counts are shown after the read, before anything is written. You can cancel during the read.',
				GeoFixCore.scopeDetail(settings.scope),
				#photos,
				sourceLabel),
			'Continue',
			'Cancel')
		if answer ~= 'ok' then
			logger:info('canceled before metadata read')
			return
		end
	end

	local progress = LrProgressScope {
		title = 'GeoFix: reading photo metadata',
		functionContext = context,
	}
	progress:setCancelable(true)

	local records = GeoFixCollect.toRecords(catalog, photos, progress)
	if not records then
		progress:done()
		logger:info('canceled during metadata read')
		return
	end

	progress:setCaption('Matching...')
	local plan = GeoFixCore.planWithYield(records, records, {
		maxDeltaSeconds = settings.maxDeltaSeconds,
		clockOffsetSeconds = settings.clockOffsetSeconds,
		interpolate = settings.interpolate,
		maxInterpolateSeconds = settings.maxInterpolateSeconds,
		maxSpeedKmh = settings.maxSpeedKmh,
	}, function(done, total)
		progress:setCaption(string.format('Matching %d / %d', done, total))
		if LrTasks.yield then LrTasks.yield() end
	end)
	progress:done()

	logger:info(string.format(
		'plan: matches=%d interpolated=%d nearest=%d exact=%d tooFar=%d noTime=%d tagged=%d donors=%d',
		#plan.matches, plan.counts.interpolated, plan.counts.nearest, plan.counts.exact,
		#plan.tooFar, #plan.noTimestamp, #plan.alreadyTagged, plan.donorCount))

	local reportPath, reportSkipped = saveReport(plan, settings, sourceLabel)

	if plan.donorCount == 0 then
		local text = 'None of the photos in this project has GPS coordinates, so there is nothing to copy from.\n\n'
			.. 'Select the root folder in the Folders panel and keep the scope on "Entire folder tree - one project". '
			.. 'The geotagged photos have to be inside that folder or one of its subfolders.'
		if reportPath then
			text = text .. '\n\nCSV report:\n' .. reportPath
		end
		LrDialogs.message('GeoFix', text, 'info')
		return
	end

	local summaryInfo = {
		source = sourceLabel,
		photoCount = #records,
		reportPath = reportPath,
		reportSkipped = reportSkipped,
	}

	local apply
	if wantTestMode(settings, #plan.matches) then
		apply = GeoFixReview.show(context, plan, settings)
	else
		apply = showSummaryDialog(plan, settings, summaryInfo)
	end
	if apply then
		GeoFixSidecar.applyPlan(catalog, plan, settings, context)
	end
end

LrTasks.startAsyncTask(function()
	LrFunctionContext.callWithContext('GeoFixMenuItem', function(context)
		context:addFailureHandler(function(_status, message)
			logger:error('failure: ' .. tostring(message))
			LrDialogs.message('GeoFix: error',
				tostring(message) .. '\n\nLog: ' .. GeoFixSidecar.LOG_PATH_HINT, 'critical')
		end)
		main(context)
	end)
end)
