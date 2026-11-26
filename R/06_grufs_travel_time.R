# 06 — GRUFS travel time from DPS offices to assigned sentinel sites
#
# Recomputes R/03's 176 assigned journeys on the GRUFS friction surfaces
# (Foot for walking, Mixed for motorised) at 25 m, beside the MAP 2020
# results, which are not changed. Each distinct pair of coordinates is
# computed once per mode in a corridor (see grufs_pair() in R/grufs.R) and
# cached in output/grufs/pairs/, so reruns are free.
#
# Needs: R/03's Table_assigned_travel_times.csv (the journey list), the
# GRUFS tiles (Rscript build_grufs_inputs.R --tiles, then fetch_grufs.py)
# and GRASS GIS 8 on the PATH.

source("R/00_packages.R")
source("R/grufs.R")

full_rebuild <- isTRUE(getOption("drc.full_rebuild", FALSE))

out_dir <- "output/unified"
pair_dir <- "output/grufs/pairs"
dir.create(pair_dir, recursive = TRUE, showWarnings = FALSE)

# 1. Journeys, as R/03 defined them

map_journeys <- readr::read_csv(
  file.path(out_dir, "Table_assigned_travel_times.csv"),
  show_col_types = FALSE
)

stopifnot(nrow(map_journeys) == 176)

coords <- c("dps_longitude", "dps_latitude", "site_longitude", "site_latitude")

pairs <- map_journeys |>
  dplyr::distinct(mode, dplyr::across(dplyr::all_of(coords))) |>
  dplyr::mutate(
    model = unname(grufs_models[mode]),
    key = sprintf(
      "%s_%.7f_%.7f_%.7f_%.7f",
      model, dps_longitude, dps_latitude, site_longitude, site_latitude
    )
  )

message(nrow(pairs), " distinct pair-mode combinations")

# 2. Compute or reuse each pair

vrts <- vapply(unique(pairs$model), grufs_vrt, character(1))

results <- lapply(seq_len(nrow(pairs)), function(i) {

  p <- pairs[i, ]
  cache <- file.path(pair_dir, paste0(p$key, ".rds"))

  if (!full_rebuild && file.exists(cache)) {
    return(readRDS(cache))
  }

  message(sprintf("[%d/%d] %s", i, nrow(pairs), p$key))

  r <- grufs_pair(
    from = c(p$dps_longitude, p$dps_latitude),
    to = c(p$site_longitude, p$site_latitude),
    model = p$model,
    vrt = vrts[[p$model]]
  )
  r$key <- p$key
  saveRDS(r, cache)
  r
})

pair_table <- data.frame(
  key = vapply(results, `[[`, character(1), "key"),
  grufs_minutes = vapply(results, `[[`, numeric(1), "minutes"),
  route_km = vapply(results, `[[`, numeric(1), "route_km"),
  corridor_margin_km = vapply(results, `[[`, numeric(1), "margin_km"),
  corridor_edge_km = vapply(results, `[[`, numeric(1), "edge_distance_km"),
  corridor_status = vapply(results, `[[`, character(1), "status")
)

pairs <- dplyr::left_join(pairs, pair_table, by = "key")

# 3. Journeys with GRUFS times, same columns and QC rules as R/03

journeys <- map_journeys |>
  dplyr::select(
    network, period, stage, mode, province, dps_office, sentinel_site,
    dplyr::all_of(coords), straight_km,
    map_hours = travel_hours
  ) |>
  dplyr::left_join(
    dplyr::select(pairs, mode, dplyr::all_of(coords), grufs_minutes,
                  route_km, corridor_margin_km, corridor_edge_km,
                  corridor_status),
    by = c("mode", coords)
  ) |>
  dplyr::mutate(
    travel_minutes = grufs_minutes,
    travel_hours = grufs_minutes / 60,
    effective_kmh = dplyr::if_else(
      is.finite(travel_hours) & travel_hours > 0,
      straight_km / travel_hours,
      NA_real_
    ),
    qc_flag = dplyr::case_when(
      corridor_status != "ok" ~
        paste("Corridor:", corridor_status),
      !is.finite(travel_minutes) ~
        "Unreachable: review route and coordinates",
      travel_minutes == 0 & straight_km > 0.01 ~
        "Zero time: coordinates may share a raster cell",
      mode == "walking" & straight_km > 2 &
        is.finite(effective_kmh) & effective_kmh < 1.5 ~
        "Very low effective walking speed: review",
      mode == "motorized" & straight_km > 10 &
        is.finite(effective_kmh) & effective_kmh < 10 ~
        "Low effective motorised speed: review",
      TRUE ~ ""
    ),
    grufs_to_map = dplyr::if_else(
      map_hours > 0, travel_hours / map_hours, NA_real_
    )
  ) |>
  dplyr::select(-grufs_minutes)

stopifnot(
  nrow(journeys) == 176,
  !anyNA(journeys$corridor_status)
)

readr::write_csv(
  journeys,
  file.path(out_dir, "Table_assigned_travel_times_grufs.csv")
)

# 4. Routes

routes <- lapply(results, function(r) {
  if (length(r$route) == 0 || sf::st_is_empty(r$route[1])) return(NULL)
  sf::st_sf(key = r$key, route_km = r$route_km, geometry = r$route)
})
routes <- do.call(rbind, routes[!vapply(routes, is.null, logical(1))])
routes <- dplyr::left_join(
  routes,
  dplyr::select(pairs, key, mode, dplyr::all_of(coords)),
  by = "key"
)

sf::st_write(
  routes,
  file.path(out_dir, "grufs_routes.gpkg"),
  delete_dsn = TRUE,
  quiet = TRUE
)

# 5. GRUFS against MAP, by mode and network

comparison <- journeys |>
  dplyr::filter(straight_km > 0.01) |>
  dplyr::group_by(mode, network, period) |>
  dplyr::summarise(
    journeys = dplyr::n(),
    map_median_hours = round(median(map_hours, na.rm = TRUE), 2),
    grufs_median_hours = round(median(travel_hours, na.rm = TRUE), 2),
    median_grufs_to_map = round(median(grufs_to_map, na.rm = TRUE), 2),
    grufs_faster = sum(travel_hours < map_hours, na.rm = TRUE),
    grufs_slower = sum(travel_hours > map_hours, na.rm = TRUE),
    flagged = sum(qc_flag != ""),
    .groups = "drop"
  ) |>
  dplyr::arrange(mode, network)

print(comparison)

readr::write_csv(
  comparison,
  file.path(out_dir, "Table_grufs_vs_map_assigned.csv")
)
