#!/usr/bin/env bash
# Least-cost travel time and route between two points on a GRUFS corridor.
# Called by grufs_pair() in R/grufs.R, inside a throwaway GRASS project
# whose CRS is the corridor's (a local transverse Mercator in metres):
#
#   grass --tmp-project corridor.tif --exec bash R/grufs_rcost.sh \
#     corridor.tif CELL_M FROM_E,FROM_N TO_E,TO_N OUT_PREFIX MEMORY_MB
#
# corridor.tif holds GRUFS scaled friction (minutes per metre x 1e7) on
# square CELL_M cells. r.cost charges each cell's value per cell crossed,
# so the cost map is friction x cell size, in minutes. NoData cells are
# barriers, as in GRUFS. Writes OUT_PREFIX.time (r.what line at the
# destination) and OUT_PREFIX.gpkg (the route back to the origin).
set -euo pipefail

corridor=$1
cell=$2
from=$3
to=$4
out=$5
memory=${6:-4000}

r.external input="$corridor" output=friction --quiet
g.region raster=friction
r.mapcalc "cost = float(friction) * $cell / 10000000.0" --quiet
r.cost input=cost output=acc outdir=dir \
  start_coordinates="$from" stop_coordinates="$to" memory="$memory" --quiet
r.what map=acc coordinates="$to" separator=comma > "$out.time"
r.path input=dir format=auto vector_path=route start_coordinates="$to" --quiet
v.out.ogr input=route output="$out.gpkg" format=GPKG --quiet --overwrite
