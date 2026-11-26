# GRUFS friction surfaces: tiles, mosaics and travel-time helpers.
#
# GRUFS values are scaled integers; divide by 1e7 for minutes per metre.
# Tiles are 5 x 5 degrees, named by their southern and western edges
# (GRUFS_V1_ft_05S_015E.tif covers 15-20 E, 5-0 S).

grufs_dir <- "data/grufs"
grufs_scale <- 1e7
grufs_nodata <- 2147483647
grufs_models <- c(walking = "ft", motorized = "mx")
grufs_buffer_km <- 50

# GRUFS cells are 0.00025 degrees: 27.6 m north-south and 27.0-27.8 m
# east-west over the DRC. Corridors are warped to 25 m squares, finer than
# every source cell, so nearest-neighbour resampling never drops a cell and
# one-pixel roads stay connected.
grufs_cell_m <- 25

grufs_work_dir <- "output/grufs/work"

# The DRC plus the 50 km buffers R/02 builds for the MAP surfaces: a
# geodesic one (walking) and a projected one (motorised). Their union is
# what both GRUFS surfaces have to cover.
grufs_buffer <- function() {

  zones <- sf::st_read(
    "GRID3_COD_health_zones/GRID3_COD_health_zones_v9_0.shp",
    quiet = TRUE
  ) |>
    sf::st_make_valid() |>
    sf::st_transform(4326)

  national <- sf::st_union(zones)

  previous_s2 <- sf::sf_use_s2()
  on.exit(sf::sf_use_s2(previous_s2), add = TRUE)

  sf::sf_use_s2(TRUE)
  geodesic <- sf::st_buffer(national, grufs_buffer_km * 1000)

  projected <- national |>
    sf::st_transform("ESRI:102023") |>
    sf::st_buffer(grufs_buffer_km * 1000) |>
    sf::st_transform(4326)

  sf::sf_use_s2(FALSE)
  suppressMessages(sf::st_union(geodesic, projected))
}

grufs_tile_key <- function(lat0, lon0) {
  sprintf(
    "%02d%s_%03d%s",
    abs(lat0), ifelse(lat0 < 0, "S", "N"),
    abs(lon0), ifelse(lon0 < 0, "W", "E")
  )
}

# Keys (e.g. "05S_015E") of every 5-degree tile that touches the buffer.
grufs_tiles_needed <- function(buffer = grufs_buffer()) {

  bb <- sf::st_bbox(buffer)
  lon0 <- seq(floor(bb[["xmin"]] / 5) * 5, floor(bb[["xmax"]] / 5) * 5, by = 5)
  lat0 <- seq(floor(bb[["ymin"]] / 5) * 5, floor(bb[["ymax"]] / 5) * 5, by = 5)
  grid <- expand.grid(lon0 = lon0, lat0 = lat0)

  tiles <- sf::st_sfc(
    lapply(seq_len(nrow(grid)), function(i) {
      x <- grid$lon0[i]
      y <- grid$lat0[i]
      sf::st_polygon(list(rbind(
        c(x, y), c(x + 5, y), c(x + 5, y + 5), c(x, y + 5), c(x, y)
      )))
    }),
    crs = 4326
  )

  previous_s2 <- sf::sf_use_s2()
  on.exit(sf::sf_use_s2(previous_s2), add = TRUE)
  sf::sf_use_s2(FALSE)

  hit <- lengths(suppressMessages(sf::st_intersects(tiles, buffer))) > 0
  grid <- grid[hit, ]
  grid <- grid[order(grid$lat0, grid$lon0), ]

  grufs_tile_key(grid$lat0, grid$lon0)
}

# A VRT mosaic of one model's downloaded tiles. With require_all, every tile
# in tiles_needed.txt must be present (run fetch_grufs.py first).
grufs_vrt <- function(model, require_all = TRUE) {

  tile_dir <- file.path(grufs_dir, model)
  tiles <- list.files(
    tile_dir,
    pattern = "^GRUFS_V1_.*\\.tif$",
    full.names = TRUE
  )

  if (require_all) {
    needed <- sprintf(
      "GRUFS_V1_%s_%s.tif",
      model,
      readLines(file.path(grufs_dir, "tiles_needed.txt"))
    )
    missing <- setdiff(needed, basename(tiles))
    if (length(missing) > 0) {
      stop(
        length(missing), " GRUFS ", model, " tiles are missing, e.g. ",
        missing[1], ". Run: uv run fetch_grufs.py --tiles ",
        file.path(grufs_dir, "tiles_needed.txt")
      )
    }
  }

  stopifnot(length(tiles) > 0)

  vrt <- file.path(grufs_dir, paste0("grufs_", model, ".vrt"))
  sf::gdal_utils("buildvrt", tiles, vrt, quiet = TRUE)
  vrt
}

# Transverse Mercator centred on a pair, in metres. Scale error is under
# 0.1% within 400 km of the centre, so corridor cells are true 25 m squares.
grufs_local_crs <- function(lon, lat) {
  sprintf(
    "+proj=tmerc +lat_0=%.6f +lon_0=%.6f +k=1 +x_0=0 +y_0=0 +datum=WGS84 +units=m +no_defs",
    lat, lon
  )
}

# Least-cost travel time and route from `from` to `to` (each c(lon, lat))
# on GRUFS `model` ("ft" or "mx"), computed by GRASS r.cost at 25 m inside a
# rectangular corridor around the pair.
#
# The corridor starts at max(25 km, a quarter of the straight-line distance)
# around both points. If the route comes within `edge_km` of the corridor's
# edge, or the destination is unreachable inside it, the margin doubles and
# the pair is recomputed, up to `max_tries` times. `status` is "ok",
# "corridor_limit" (the last route still touched the edge) or "unreachable".
#
# `cell` and `resampling` (a gdalwarp -r method) exist to test coarser
# surfaces against the 25 m answer; keep the defaults for real results.
grufs_pair <- function(from, to, model, vrt,
                       cell = grufs_cell_m,
                       resampling = "near",
                       margin_km = NULL,
                       edge_km = 1,
                       max_tries = 4,
                       memory_mb = 8000,
                       work_dir = grufs_work_dir) {

  pts <- sf::st_sfc(sf::st_point(from), sf::st_point(to), crs = 4326)
  straight_km <- as.numeric(sf::st_distance(pts[1], pts[2])) / 1000

  empty_route <- sf::st_sfc(sf::st_linestring(), crs = 4326)

  if (straight_km == 0) {
    return(list(
      minutes = 0, route = empty_route, route_km = 0,
      straight_km = 0, margin_km = 0, edge_distance_km = NA_real_,
      tries = 0L, status = "ok"
    ))
  }

  mid <- (from + to) / 2
  crs <- grufs_local_crs(mid[1], mid[2])
  xy <- sf::st_coordinates(sf::st_transform(pts, crs))

  dir.create(work_dir, recursive = TRUE, showWarnings = FALSE)
  run_dir <- tempfile("pair_", tmpdir = work_dir)
  dir.create(run_dir)
  on.exit(unlink(run_dir, recursive = TRUE), add = TRUE)

  corridor <- file.path(run_dir, "corridor.tif")
  out <- file.path(run_dir, "pair")
  script <- normalizePath(file.path("R", "grufs_rcost.sh"))

  margin <- margin_km %||% max(25, 0.25 * straight_km)
  result <- NULL

  for (try in seq_len(max_tries)) {

    ext <- c(
      floor((min(xy[, 1]) - margin * 1000) / cell) * cell,
      floor((min(xy[, 2]) - margin * 1000) / cell) * cell,
      ceiling((max(xy[, 1]) + margin * 1000) / cell) * cell,
      ceiling((max(xy[, 2]) + margin * 1000) / cell) * cell
    )

    sf::gdal_utils(
      "warp", vrt, corridor,
      options = c(
        "-t_srs", crs,
        "-te", ext,
        "-tr", cell, cell,
        "-r", resampling,
        "-ot", "Int32",
        "-dstnodata", format(grufs_nodata, scientific = FALSE),
        "-co", "TILED=YES",
        "-co", "COMPRESS=ZSTD",
        "-multi",
        "-wo", "NUM_THREADS=ALL_CPUS",
        "-overwrite"
      ),
      quiet = TRUE
    )

    on_cells <- terra::extract(terra::rast(corridor), xy)[[1]]
    if (anyNA(on_cells)) {
      stop(
        "A pair endpoint falls on a GRUFS NoData cell (", model, "): ",
        paste(format(c(from, to), digits = 8), collapse = ", ")
      )
    }

    unlink(paste0(out, c(".time", ".gpkg")))
    log <- file.path(run_dir, "grass.log")
    status <- system2(
      "grass",
      c(
        "--tmp-project", corridor, "--exec", "bash", script,
        corridor, cell,
        paste(xy[1, ], collapse = ","),
        paste(xy[2, ], collapse = ","),
        out, memory_mb
      ),
      stdout = log, stderr = log,
      env = paste0("TMPDIR=", normalizePath(run_dir))
    )
    if (status != 0) {
      stop("GRASS failed for ", model, " pair; see ", log, ":\n",
           paste(tail(readLines(log), 10), collapse = "\n"))
    }

    value <- utils::tail(strsplit(readLines(paste0(out, ".time")), ",")[[1]], 1)
    minutes <- suppressWarnings(as.numeric(value))

    if (!is.finite(minutes)) {
      result <- list(minutes = NA_real_, route = empty_route, route_km = NA_real_,
                     edge_distance_km = NA_real_, status = "unreachable")
      margin <- margin * 2
      next
    }

    route <- sf::st_read(paste0(out, ".gpkg"), quiet = TRUE) |>
      sf::st_geometry() |>
      sf::st_union() |>
      sf::st_cast("MULTILINESTRING") |>
      sf::st_line_merge()
    sf::st_crs(route) <- crs

    rxy <- sf::st_coordinates(route)
    edge_m <- min(
      rxy[, "X"] - ext[1], ext[3] - rxy[, "X"],
      rxy[, "Y"] - ext[2], ext[4] - rxy[, "Y"]
    )

    result <- list(
      minutes = minutes,
      route = sf::st_transform(route, 4326),
      route_km = as.numeric(sum(sf::st_length(route))) / 1000,
      edge_distance_km = edge_m / 1000,
      status = if (edge_m < edge_km * 1000) "corridor_limit" else "ok"
    )

    if (result$status == "ok") break
    margin <- margin * 2
  }

  c(result, list(
    straight_km = straight_km,
    margin_km = if (result$status == "ok") margin else margin / 2,
    tries = try
  ))
}

# National surfaces use one azimuthal equidistant projection centred on the
# buffered DRC. Distances from the centre are exact; scale across them errs
# by under 1% at the buffer's farthest corner (about 1,500 km away).
grufs_national_crs <- "+proj=aeqd +lat_0=-4 +lon_0=22 +datum=WGS84 +units=m +no_defs"

# GRUFS aggregated to `cell` metres over the buffered DRC, NoData outside the
# buffer (a barrier, as the MAP surfaces are clipped to the same buffer).
# `resampling` is the gdalwarp -r method used to aggregate the 27 m cells.
grufs_national_friction <- function(model, vrt, resampling, cell = 250,
                                    buffer = grufs_buffer(),
                                    out_dir = "output/grufs") {

  out <- file.path(
    out_dir,
    sprintf("friction_%s_%dm_%s.tif", model, cell, resampling)
  )
  if (file.exists(out)) {
    return(out)
  }

  dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

  cutline <- tempfile(fileext = ".gpkg")
  on.exit(unlink(cutline), add = TRUE)
  sf::st_write(sf::st_sf(geometry = buffer), cutline, quiet = TRUE)

  bb <- sf::st_bbox(sf::st_transform(buffer, grufs_national_crs))
  ext <- c(
    floor(bb[["xmin"]] / cell) * cell,
    floor(bb[["ymin"]] / cell) * cell,
    ceiling(bb[["xmax"]] / cell) * cell,
    ceiling(bb[["ymax"]] / cell) * cell
  )

  tmp <- tempfile(tmpdir = out_dir, fileext = ".tif")
  sf::gdal_utils(
    "warp", vrt, tmp,
    options = c(
      "-t_srs", grufs_national_crs,
      "-te", ext,
      "-tr", cell, cell,
      "-r", resampling,
      "-cutline", cutline,
      "-ot", "Int32",
      "-dstnodata", format(grufs_nodata, scientific = FALSE),
      "-co", "TILED=YES",
      "-co", "COMPRESS=ZSTD",
      "-multi",
      "-wo", "NUM_THREADS=ALL_CPUS"
    ),
    quiet = TRUE
  )
  file.rename(tmp, out)
  out
}

# Hours to the nearest of `points` (matrix of lon, lat) over a national
# friction raster from grufs_national_friction(), written to `out_file`.
grufs_surface <- function(points, friction_file, out_file,
                          memory_mb = 12000,
                          work_dir = grufs_work_dir) {

  r <- terra::rast(friction_file)
  cell <- terra::res(r)[1]
  stopifnot(isTRUE(all.equal(terra::res(r)[1], terra::res(r)[2])))

  xy <- sf::st_as_sf(
    data.frame(lon = points[, 1], lat = points[, 2]),
    coords = c("lon", "lat"), crs = 4326
  ) |>
    sf::st_transform(terra::crs(r)) |>
    sf::st_coordinates()

  if (anyNA(terra::extract(r, xy)[[1]])) {
    stop("A start point falls on NoData in ", friction_file)
  }

  dir.create(work_dir, recursive = TRUE, showWarnings = FALSE)
  run_dir <- tempfile("surface_", tmpdir = work_dir)
  dir.create(run_dir)
  on.exit(unlink(run_dir, recursive = TRUE), add = TRUE)

  tmp <- file.path(run_dir, "hours.tif")
  log <- file.path(run_dir, "grass.log")
  status <- system2(
    "grass",
    c(
      "--tmp-project", normalizePath(friction_file), "--exec", "bash",
      normalizePath(file.path("R", "grufs_rcost_surface.sh")),
      normalizePath(friction_file), cell,
      paste(t(xy), collapse = ","),
      tmp, memory_mb
    ),
    stdout = log, stderr = log,
    env = paste0("TMPDIR=", normalizePath(run_dir))
  )
  if (status != 0 || !file.exists(tmp)) {
    stop("GRASS failed for ", out_file, ":\n",
         paste(tail(readLines(log), 10), collapse = "\n"))
  }

  dir.create(dirname(out_file), recursive = TRUE, showWarnings = FALSE)
  file.copy(tmp, out_file, overwrite = TRUE)
  out_file
}
