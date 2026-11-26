# Build the GRUFS friction inputs for the accessibility analysis.
#
# GRUFS (Kosmidou-Bradley et al. 2026) is a pair of global 30 m friction
# surfaces: Foot (walking) and Mixed (driving on roads, walking off-road).
# They sit beside the MAP 2020 surfaces, which they do not replace.
#
#   Rscript build_grufs_inputs.R --tiles   # write data/grufs/tiles_needed.txt
#   uv run fetch_grufs.py --tiles data/grufs/tiles_needed.txt
#
# The tiles are the 5-degree GRUFS tiles that touch the DRC plus the same
# 50 km buffers R/02 uses for the MAP surfaces (walking and motorised).

source("R/grufs.R")

args <- commandArgs(trailingOnly = TRUE)

if ("--tiles" %in% args) {
  keys <- grufs_tiles_needed()
  dir.create(grufs_dir, recursive = TRUE, showWarnings = FALSE)
  writeLines(keys, file.path(grufs_dir, "tiles_needed.txt"))
  message(length(keys), " tiles written to ", file.path(grufs_dir, "tiles_needed.txt"))
  quit(save = "no")
}
