#!/usr/bin/env bash
# National travel-time surface to the nearest of several points.
# Called by grufs_surface() in R/grufs.R, inside a throwaway GRASS project
# whose CRS is the friction raster's (a DRC-centred azimuthal equidistant
# projection in metres):
#
#   grass --tmp-project friction.tif --exec bash R/grufs_rcost_surface.sh \
#     friction.tif CELL_M E1,N1,E2,N2,... OUT.tif MEMORY_MB
#
# Same cost model as R/grufs_rcost.sh. Writes hours as Float32 GeoTIFF.
set -euo pipefail

friction=$1
cell=$2
starts=$3
out=$4
memory=${5:-8000}

r.external input="$friction" output=friction --quiet
g.region raster=friction
r.mapcalc "cost = float(friction) * $cell / 10000000.0" --quiet
r.cost input=cost output=acc start_coordinates="$starts" memory="$memory" --quiet
r.mapcalc "hours = float(acc / 60.0)" --quiet
r.out.gdal input=hours output="$out" format=GTiff type=Float32 \
  createopt="COMPRESS=ZSTD,TILED=YES" --quiet --overwrite
