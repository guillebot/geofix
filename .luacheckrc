std = "lua51"
max_line_length = 140

globals = {
  "import",
  "_PLUGIN",
}

files["GeoFix.lrplugin/*.lua"] = {
  read_globals = {
    "import",
    "_PLUGIN",
  },
}

files["tests/*.lua"] = {
  std = "lua51+lua54",
  globals = {
    "import",
    "_PLUGIN",
  },
}

exclude_files = {
  "tests/fixtures/*",
}
