# 07 — GRUFS national accessibility, compared with MAP 2020
#
# National nearest-DPS and nearest-site surfaces on GRUFS, beside R/02's MAP
# surfaces. 25 m is too fine for the whole country (about 4 billion cells),
# so GRUFS is aggregated to 250 m. The aggregation method is chosen, per
# surface, by how closely 250 m pair times reproduce R/06's 25 m pair times.
# The 250 m results are then regridded onto MAP's exact grid, so the area
# comparison uses the same cells, mask and thresholds as R/05.
#
# Needs: R/02 (MAP rasters), R/06 (25 m pair cache) and the GRUFS tiles.

source("R/00_packages.R")
source("R/grufs.R")

full_rebuild <- isTRUE(getOption("drc.full_rebuild", FALSE))

out_dir <- "output/unified"
grufs_out <- "output/grufs"
calibration_dir <- file.path(grufs_out, "calibration")
dir.create(calibration_dir, recursive = TRUE, showWarnings = FALSE)

national_cell <- 250
methods <- c("min", "q1", "average")

modes <- c("walking", "motorized")

# 1. Pairs and their 25 m answers (from R/06)

journeys <- readr::read_csv(
  file.path(out_dir, "Table_assigned_travel_times_grufs.csv"),
  show_col_types = FALSE
)

coords <- c("dps_longitude", "dps_latitude", "site_longitude", "site_latitude")

pairs <- journeys |>
  dplyr::filter(straight_km > 0.01, corridor_status == "ok") |>
  dplyr::distinct(mode, dplyr::across(dplyr::all_of(coords)),
                  minutes_25m = travel_minutes) |>
  dplyr::mutate(model = unname(grufs_models[mode]))

vrts <- vapply(unname(grufs_models), grufs_vrt, character(1)) # named ft, mx

# 2. Calibrate the aggregation: 250 m pair times against 25 m

calibration <- lapply(seq_len(nrow(pairs)), function(i) {

  p <- pairs[i, ]

  lapply(methods, function(m) {

    cache <- file.path(
      calibration_dir,
      sprintf("%s_%dm_%s_%.7f_%.7f_%.7f_%.7f.rds", p$model, national_cell, m,
              p$dps_longitude, p$dps_latitude, p$site_longitude, p$site_latitude)
    )

    if (!full_rebuild && file.exists(cache)) {
      return(readRDS(cache))
    }

    r <- grufs_pair(
      from = c(p$dps_longitude, p$dps_latitude),
      to = c(p$site_longitude, p$site_latitude),
      model = p$model,
      vrt = vrts[[p$model]],
      cell = national_cell,
      resampling = m
    )

    row <- data.frame(
      mode = p$mode, method = m,
      minutes_25m = p$minutes_25m,
      minutes_coarse = r$minutes,
      status = r$status
    )
    saveRDS(row, cache)
    row
  }) |>
    dplyr::bind_rows()
}) |>
  dplyr::bind_rows()

calibration_summary <- calibration |>
  dplyr::filter(status == "ok") |>
  dplyr::mutate(ratio = minutes_coarse / minutes_25m) |>
  dplyr::group_by(mode, method) |>
  dplyr::summarise(
    pairs = dplyr::n(),
    median_ratio = round(median(ratio), 3),
    median_abs_error_pct = round(100 * median(abs(ratio - 1)), 1),
    p90_abs_error_pct = round(100 * quantile(abs(ratio - 1), 0.9), 1),
    max_abs_error_pct = round(100 * max(abs(ratio - 1)), 1),
    .groups = "drop"
  ) |>
  dplyr::group_by(mode) |>
  dplyr::mutate(chosen = median_abs_error_pct == min(median_abs_error_pct)) |>
  dplyr::ungroup()

print(calibration_summary)

readr::write_csv(
  calibration_summary,
  file.path(out_dir, "Table_grufs_aggregation_calibration.csv")
)

chosen <- calibration_summary |>
  dplyr::filter(chosen) |>
  dplyr::group_by(mode) |>
  dplyr::slice(1) |>
  dplyr::ungroup()

chosen_method <- setNames(chosen$method, chosen$mode)
stopifnot(all(modes %in% names(chosen_method)))

# 3. National 250 m surfaces

ss11 <- read.csv("output/ss_11.csv")
ss26 <- read.csv("output/ss_26.csv")
ss51 <- read.csv("output/network_51/ss_51.csv")
dps11 <- read.csv("output/dps_11.csv")
dps26 <- read.csv("output/dps_26.csv")

point_sets <- list(
  dps_11 = dps11,
  dps_26 = dps26,
  sentinel_11 = ss11,
  sentinel_26 = ss26,
  sentinel_51 = ss51
)

# Same names as R/02's rasters, with "grufs_" in front of the mode
map_file <- function(mode, target) {
  if (target %in% c("dps_11", "dps_26")) {
    return(file.path(out_dir, sprintf("accessibility_%s_%s.tif", mode, sub("dps_", "", target))))
  }
  file.path(out_dir, sprintf("accessibility_sentinel_%s_%s.tif", mode, sub("sentinel_", "", target)))
}

grufs_file <- function(mode, target) {
  sub("accessibility_", "accessibility_grufs_", map_file(mode, target))
}

buffer <- grufs_buffer()

for (mode in modes) {

  model <- grufs_models[[mode]]

  friction <- grufs_national_friction(
    model, vrts[[model]], chosen_method[[mode]],
    cell = national_cell, buffer = buffer
  )

  for (target in names(point_sets)) {

    native <- file.path(
      grufs_out,
      sprintf("hours_%s_%s_%dm.tif", mode, target, national_cell)
    )
    regridded <- grufs_file(mode, target)

    if (full_rebuild || !file.exists(native)) {
      message("GRUFS national surface: ", mode, " / ", target)
      xy <- as.matrix(point_sets[[target]][, c("longitude", "latitude")])
      grufs_surface(xy, friction, native)
    }

    if (full_rebuild || !file.exists(regridded)) {
      template <- terra::rast(map_file(mode, target))
      terra::project(
        terra::rast(native), template,
        method = "average",
        filename = regridded, overwrite = TRUE
      )
    }
  }
}

# 4. Area within thresholds, GRUFS against MAP (R/05's method)

zones <- sf::st_read(
  "GRID3_COD_health_zones/GRID3_COD_health_zones_v9_0.shp",
  quiet = TRUE
) |>
  sf::st_make_valid() |>
  sf::st_transform(4326)

country <- terra::vect(sf::st_sf(geometry = sf::st_union(sf::st_geometry(zones))))

thresholds <- list(
  walking = c(6, 12, 24, 48, 72),
  motorized = c(1, 3, 6, 12, 24)
)

area_within <- function(file, hours) {
  r <- terra::crop(terra::rast(file), country, mask = TRUE)
  area <- terra::cellSize(r, unit = "km", mask = TRUE)
  total <- terra::global(area, "sum", na.rm = TRUE)[1, 1]
  vapply(hours, function(h) {
    100 * terra::global(terra::ifel(r <= h, area, 0), "sum", na.rm = TRUE)[1, 1] / total
  }, numeric(1))
}

spatial <- lapply(modes, function(mode) {
  lapply(names(point_sets), function(target) {
    h <- thresholds[[mode]]
    data.frame(
      mode = mode,
      target = target,
      threshold_hours = h,
      map_percent = round(area_within(map_file(mode, target), h), 2),
      grufs_percent = round(area_within(grufs_file(mode, target), h), 2)
    )
  }) |>
    dplyr::bind_rows()
}) |>
  dplyr::bind_rows() |>
  dplyr::mutate(difference_points = grufs_percent - map_percent)

print(spatial)

readr::write_csv(
  spatial,
  file.path(out_dir, "Table_grufs_vs_map_spatial.csv")
)

# 5. Figures

save_png <- function(p, file, width, height) {
  ggplot2::ggsave(file, p, width = width, height = height, dpi = 170, bg = "white")
  message("Saved: ", file)
}

# 5a. Assigned journeys, one point per distinct pair
pair_points <- journeys |>
  dplyr::filter(straight_km > 0.01, corridor_status == "ok") |>
  dplyr::distinct(mode, dplyr::across(dplyr::all_of(coords)),
                  map_hours, travel_hours) |>
  dplyr::mutate(mode = factor(mode, modes, c("Walking", "Motorised")))

p <- ggplot(pair_points, aes(map_hours, travel_hours)) +
  geom_abline(slope = 1, intercept = 0, colour = "grey60", linetype = 2) +
  geom_point(colour = "#2B65AD", alpha = 0.8, size = 2) +
  scale_x_log10() +
  scale_y_log10() +
  facet_wrap(~mode, scales = "free") +
  labs(
    title = "DPS-to-sentinel-site travel time: GRUFS (25 m) against MAP 2020 (1 km)",
    subtitle = "One point per distinct DPS-site pair; dashed line = equal times",
    x = "MAP 2020 (hours, log scale)",
    y = "GRUFS (hours, log scale)"
  ) +
  theme_minimal(base_size = 11)

save_png(p, file.path(out_dir, "Figure_grufs_vs_map_assigned.png"), 10, 5)

# 5b. Nearest sentinel site, 2021 network: MAP, GRUFS and the difference
map_panel <- function(file, mode, source) {
  r <- terra::crop(terra::rast(file), terra::ext(11, 32.5, -14.5, 6.5))
  r <- terra::mask(r, country)
  r <- terra::aggregate(r, fact = 4, fun = mean, na.rm = TRUE)
  x <- terra::as.data.frame(r, xy = TRUE, na.rm = TRUE)
  names(x)[3] <- "hours"
  x$mode <- mode
  x$source <- source
  x
}

panels <- lapply(modes, function(mode) {
  m <- map_panel(map_file(mode, "sentinel_51"), mode, "MAP 2020")
  g <- map_panel(grufs_file(mode, "sentinel_51"), mode, "GRUFS")
  d <- dplyr::inner_join(m, g, by = c("x", "y", "mode"), suffix = c("_map", "_grufs"))
  list(
    times = dplyr::bind_rows(m, g),
    diff = data.frame(x = d$x, y = d$y, mode = mode, difference = d$hours_grufs - d$hours_map)
  )
})

country_sf <- sf::st_as_sf(country)

for (i in seq_along(modes)) {
  mode <- modes[i]
  upper <- if (mode == "walking") 72 else 24
  mode_title <- if (mode == "walking") "Walking" else "Motorised"
  times <- panels[[i]]$times
  times$source <- factor(times$source, c("MAP 2020", "GRUFS"))
  diff <- panels[[i]]$diff
  limit <- as.numeric(quantile(abs(diff$difference), 0.98, na.rm = TRUE))

  p_times <- ggplot() +
    geom_raster(data = times, aes(x, y, fill = pmin(hours, upper))) +
    geom_sf(data = country_sf, fill = NA, colour = "grey40", linewidth = 0.3) +
    geom_point(data = ss51, aes(longitude, latitude), size = 0.8) +
    scale_fill_gradientn(
      colours = c("#DCECCF", "#B8E3D8", "#7FCFCF", "#44B6C9", "#2F8FC1", "#2B65AD", "#273C88"),
      limits = c(0, upper), name = paste0("Hours (", upper, "+ capped)")
    ) +
    facet_wrap(~source) +
    coord_sf(datum = NA, expand = FALSE) +
    labs(x = NULL, y = NULL) +
    theme_minimal(base_size = 10) +
    theme(legend.position = "bottom")

  p_diff <- ggplot() +
    geom_raster(data = diff, aes(x, y, fill = pmax(pmin(difference, limit), -limit))) +
    geom_sf(data = country_sf, fill = NA, colour = "grey40", linewidth = 0.3) +
    geom_point(data = ss51, aes(longitude, latitude), size = 0.8) +
    scale_fill_gradient2(low = "#2166AC", mid = "white", high = "#B2182B",
                         limits = c(-limit, limit), name = "GRUFS - MAP (hours)") +
    coord_sf(datum = NA, expand = FALSE) +
    labs(subtitle = "Difference (red: GRUFS slower)", x = NULL, y = NULL) +
    theme_minimal(base_size = 10) +
    theme(legend.position = "bottom")

  file <- file.path(out_dir, sprintf("Figure_grufs_vs_map_nearest_sentinel_%s.png", mode))
  title <- sprintf("%s time to the nearest of the 51 sentinel sites (2021 network)", mode_title)

  save_png(p_times + labs(title = title), file, 10, 6)
  save_png(p_diff + labs(title = title), sub("\\.png$", "_difference.png", file), 6, 6.5)
}

readr::write_csv(
  data.frame(
    setting = c("source", "pair_resolution_m", "pair_crs", "national_resolution_m",
                "national_crs", "walking_aggregation", "motorized_aggregation",
                "engine", "directions", "units", "licence"),
    value = c(
      "GRUFS V1 (doi:10.4121/28792355-efe3-4e84-af9e-02066772b736)",
      grufs_cell_m, "local transverse Mercator per pair",
      national_cell, grufs_national_crs,
      chosen_method[["walking"]], chosen_method[["motorized"]],
      "GRASS GIS r.cost", "8", "scaled friction / 1e7 = minutes per metre",
      "CC BY-NC-SA 4.0"
    )
  ),
  file.path(out_dir, "grufs_model_configuration.csv")
)
