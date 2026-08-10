## Direct res-12 centroid → child-res target hexes over land
##
## Definition:
##   For every global DGGRID res-12 cell:
##     1. compute the res-12 centroid
##     2. for each configured child resolution (default 14 and 16):
##        a. find the DGGRID child-res cell containing that centroid
##        b. compute the child-res centroid
##     3. assign country from the GADM country polygon containing the
##        primary-child-res centroid (default res-16)
##     4. drop Antarctica and the GADM Caspian Sea feature
##
## Outputs:
##   1. Parquet table:
##        seqnum12, lon12, lat12,
##        seqnum14, lon14, lat14,
##        seqnum16, lon16, lat16,
##        country
##
##   2. One Shapefile per child resolution, e.g.
##        res12_centroids_to_res14.shp
##        res12_centroids_to_res16.shp
##
## Notes:
##   - No bbox sampling.
##   - No inherited country labels from sampled ADM1 points.
##   - No lossy MULTIPOLYGON → POLYGON cast of GADM.
##   - Country is assigned only after the primary child-res centroid exists.
##   - Shapefile field names are kept <= 10 characters.

library(sf)
library(dggridR)
library(dplyr, warn.conflicts = FALSE)
library(arrow, warn.conflicts = FALSE)
library(here)
library(terra)

# ── Config ──────────────────────────────────────────────────────────────────

PARENT_RES        <- 12
CHILD_RESOLUTIONS <- c(14, 16)
PRIMARY_CHILD_RES <- 16

# GADM 4.1 includes the Caspian Sea as an ADM0 feature. It is excluded
# explicitly because this workflow defines a land sampling frame. Labels are
# normalized to lower case before comparison.
EXCLUDED_GADM_LABELS <- c("antarctica", "caspian sea")

stopifnot(PRIMARY_CHILD_RES %in% CHILD_RESOLUTIONS)

GADM_PATH <- here("data/raw/gadm_410-levels.gpkg")

OUTPUT_DIR <- here("data/derived/res12_centroid_res16")
dir.create(OUTPUT_DIR, showWarnings = FALSE, recursive = TRUE)

OUTPUT_PARQUET <- file.path(
  OUTPUT_DIR,
  sprintf("res%d_centroids_country.parquet", PARENT_RES)
)

# Prior single-child-resolution parquet. If found and the new combined
# parquet is missing, we read this and augment with the missing
# child-resolution columns rather than recomputing from scratch.
LEGACY_PARQUET <- file.path(
  OUTPUT_DIR,
  sprintf(
    "res%d_centroids_to_res%d_country.parquet",
    PARENT_RES,
    PRIMARY_CHILD_RES
  )
)

shp_path_for_res <- function(res) {
  file.path(
    OUTPUT_DIR,
    sprintf("res%d_centroids_to_res%d.shp", PARENT_RES, res)
  )
}

FGB_DIR <- file.path(OUTPUT_DIR, "fgb")
SHP_DIR <- file.path(OUTPUT_DIR, "shp")

WRITE_PARQUET    <- TRUE
WRITE_FGB_SHARDS <- TRUE
WRITE_SHP_SHARDS <- TRUE

WRITE_SINGLE_SHP <- TRUE

LANDSCAN_PATH <- here("data/raw/landscan-global-2022-assets/landscan-global-2022.tif")
ADD_LANDSCAN  <- TRUE

# If TRUE and a Parquet table already exists, reuse it rather than recomputing
# the res-12 → child-res → country table.
USE_EXISTING_TABLE <- TRUE

# If TRUE, remove old polygon shard outputs before writing new ones.
OVERWRITE_POLYGON_SHARDS <- TRUE

# Table-building chunks.
CHUNK_SIZE <- 200000

# Polygon-writing chunks. Keep moderate; dgcellstogrid() can be memory-hungry.
POLY_CHUNK_SIZE <- 50000

# Wrap output polygons at the dateline before writing. This is usually safer
# for GIS ingestion.
WRAP_OUTPUT_DATELINE <- TRUE

# We explicitly validate and dateline-wrap GADM, then use GEOS.
sf_use_s2(FALSE)

# Column-name helpers for a given child resolution.
seq_col_for_res <- function(res) sprintf("seqnum%d", res)
lon_col_for_res <- function(res) sprintf("lon%d", res)
lat_col_for_res <- function(res) sprintf("lat%d", res)

# ── Helpers ─────────────────────────────────────────────────────────────────

clean_output_dir <- function(path) {
  dir.create(path, showWarnings = FALSE, recursive = TRUE)
  files <- list.files(path, full.names = TRUE, all.files = FALSE)
  if (length(files) > 0) {
    unlink(files, recursive = TRUE, force = TRUE)
  }
}

find_gadm_layer <- function(path, level) {
  layers <- sf::st_layers(path)$name
  pat <- sprintf("^ADM_?%d$", level)

  layer <- grep(pat, layers, value = TRUE, ignore.case = TRUE)

  if (length(layer) == 0) {
    return(NULL)
  }

  layer[[1]]
}

find_country_column <- function(x) {
  candidates <- c("COUNTRY", "NAME_0", "NAME", "SOVEREIGNT", "GID_0")
  hits <- intersect(candidates, names(x))

  if (length(hits) == 0) {
    stop(
      "Could not identify a country column. Columns are: ",
      paste(names(x), collapse = ", ")
    )
  }

  hits[[1]]
}

dg_ncells_isea3h <- function(res) {
  # For ISEA aperture-3 hexagonal grids:
  #   n_cells = 10 * 3^res + 2
  as.integer(10 * 3^res + 2)
}

get_dg_ncells <- function(dggs, res) {
  if (exists("dgmaxcell", where = asNamespace("dggridR"), inherits = FALSE)) {
    return(as.integer(dggridR::dgmaxcell(dggs)))
  }

  message(
    "dggridR::dgmaxcell() not found; using ISEA3H cell-count formula: ",
    "10 * 3^res + 2"
  )

  dg_ncells_isea3h(res)
}

prepare_country_polygons <- function(gadm_path) {
  message("Reading GADM boundaries...")

  layers <- sf::st_layers(gadm_path)$name
  message("  Available layers: ", paste(layers, collapse = ", "))

  adm0_layer <- find_gadm_layer(gadm_path, 0)

  if (!is.null(adm0_layer)) {
    message("  Using ADM0 layer: ", adm0_layer)

    raw <- read_sf(gadm_path, layer = adm0_layer)
    country_col <- find_country_column(raw)

    countries <- raw |>
      transmute(country = .data[[country_col]])

  } else {
    adm1_layer <- find_gadm_layer(gadm_path, 1)

    if (is.null(adm1_layer)) {
      stop("Could not find ADM0 or ADM1 layer in ", gadm_path)
    }

    message("  ADM0 not found; using ADM1 and dissolving by country: ", adm1_layer)

    raw <- read_sf(gadm_path, layer = adm1_layer)
    country_col <- find_country_column(raw)

    countries <- raw |>
      transmute(country = .data[[country_col]]) |>
      group_by(country) |>
      summarise(.groups = "drop")
  }

  if (is.na(st_crs(countries))) {
    stop("GADM layer has no CRS.")
  }

  countries <- st_transform(countries, 4326)

  message("Validating and wrapping country polygons...")

  countries <- countries |>
    st_make_valid() |>
    st_wrap_dateline(
      options = c("WRAPDATELINE=YES", "DATELINEOFFSET=180")
    ) |>
    st_make_valid() |>
    st_collection_extract("POLYGON", warn = FALSE) |>
    st_make_valid()

  # Dissolve again after collection extraction. This preserves all polygonal
  # pieces without the lossy MULTIPOLYGON -> POLYGON cast that was causing
  # "polygon from first part only" warnings.
  countries <- suppressWarnings(
    countries |>
      group_by(country) |>
      summarise(.groups = "drop") |>
      st_make_valid()
  )

  # Drop excluded ADM0 features before joins to save work and avoid carrying
  # them downstream.
  countries <- countries |>
    filter(
      !is.na(country),
      !tolower(trimws(country)) %in% EXCLUDED_GADM_LABELS
    )

  gtypes <- unique(as.character(st_geometry_type(countries)))

  message("  Geometry types after preparation: ", paste(gtypes, collapse = ", "))
  message("  Countries retained: ", format(nrow(countries), big.mark = ","))

  countries
}

make_target_chunk <- function(seqnum12, dggs12, dggs_children) {
  geo12 <- dgSEQNUM_to_GEO(dggs12, seqnum12)

  out <- data.frame(
    seqnum12 = as.integer(seqnum12),
    lon12    = as.numeric(geo12$lon_deg),
    lat12    = as.numeric(geo12$lat_deg)
  )

  for (res_name in names(dggs_children)) {
    dggs    <- dggs_children[[res_name]]
    res_int <- as.integer(res_name)

    # dggridR uses lon, lat order here.
    seqnum_child <- dgGEO_to_SEQNUM(
      dggs,
      geo12$lon_deg,
      geo12$lat_deg
    )$seqnum

    geo_child <- dgSEQNUM_to_GEO(dggs, seqnum_child)

    out[[seq_col_for_res(res_int)]] <- as.integer(seqnum_child)
    out[[lon_col_for_res(res_int)]] <- as.numeric(geo_child$lon_deg)
    out[[lat_col_for_res(res_int)]] <- as.numeric(geo_child$lat_deg)
  }

  out
}

assign_country_to_chunk <- function(chunk_df, countries, primary_res) {
  lon_col <- lon_col_for_res(primary_res)
  lat_col <- lat_col_for_res(primary_res)
  seq_col <- seq_col_for_res(primary_res)

  pts <- st_as_sf(
    chunk_df,
    coords = c(lon_col, lat_col),
    crs = 4326,
    remove = FALSE
  )

  joined <- suppressWarnings(
    st_join(
      pts,
      countries,
      join = st_covered_by,
      left = FALSE
    )
  )

  joined <- st_drop_geometry(joined)

  # Rare case: centroid exactly on a boundary and covered by more than one
  # polygon. Keep first match.
  joined <- joined[!duplicated(joined[[seq_col]]), , drop = FALSE]

  joined
}

add_landscan_values <- function(targets, landscan_path) {
  if (!file.exists(landscan_path) || file.info(landscan_path)$size == 0) {
    message("LandScan skipped — file missing or empty: ", landscan_path)
    targets$pop_ls <- NA_real_
    return(targets)
  }

  message("Extracting LandScan values at primary-child centroids...")

  landscan <- terra::rast(landscan_path)

  lon_col <- lon_col_for_res(PRIMARY_CHILD_RES)
  lat_col <- lat_col_for_res(PRIMARY_CHILD_RES)

  pts <- terra::vect(
    targets,
    geom = c(lon_col, lat_col),
    crs = "EPSG:4326"
  )

  if (!terra::same.crs(pts, landscan)) {
    pts <- terra::project(pts, terra::crs(landscan))
  }

  pop_df <- terra::extract(
    landscan,
    pts,
    ID = FALSE
  )

  pop <- pop_df[[1]]
  pop[is.na(pop)] <- 0

  targets$pop_ls <- as.numeric(pop)

  message(sprintf(
    "  LandScan extracted: %s / %s cells have pop_ls > 0 (%.1f%%)",
    format(sum(targets$pop_ls > 0), big.mark = ","),
    format(nrow(targets), big.mark = ","),
    100 * mean(targets$pop_ls > 0)
  ))

  targets
}

build_targets_table <- function(dggs12, dggs_children, countries, n12,
                                primary_res) {
  message(sprintf(
    "Generating res-%d centroids, mapping to %s, and assigning country...",
    PARENT_RES,
    paste0("res-", names(dggs_children), collapse = ", ")
  ))

  primary_seq_col <- seq_col_for_res(primary_res)

  seq_chunks <- split(
    seq_len(n12),
    ceiling(seq_len(n12) / CHUNK_SIZE)
  )

  out_batches <- vector("list", length(seq_chunks))

  t0 <- proc.time()

  for (i in seq_along(seq_chunks)) {
    seqnum12 <- seq_chunks[[i]]

    chunk <- make_target_chunk(
      seqnum12      = seqnum12,
      dggs12        = dggs12,
      dggs_children = dggs_children
    )

    chunk_land <- assign_country_to_chunk(chunk, countries, primary_res)

    out_batches[[i]] <- chunk_land

    if (i %% 5 == 0 || i == length(seq_chunks)) {
      elapsed <- (proc.time() - t0)[["elapsed"]]

      n_processed <- max(seqnum12)
      n_retained <- sum(vapply(out_batches[seq_len(i)], nrow, integer(1)))

      message(sprintf(
        "  [%d/%d] %s / %s res-%d cells processed | %s retained | %.1f min",
        i,
        length(seq_chunks),
        format(n_processed, big.mark = ","),
        format(n12, big.mark = ","),
        PARENT_RES,
        format(n_retained, big.mark = ","),
        elapsed / 60
      ))
    }

    rm(seqnum12, chunk, chunk_land)
    gc(verbose = FALSE)
  }

  targets <- bind_rows(out_batches)
  rm(out_batches)
  gc(verbose = FALSE)

  n_before <- nrow(targets)

  targets <- targets |>
    filter(!is.na(country)) |>
    filter(!tolower(trimws(country)) %in% EXCLUDED_GADM_LABELS) |>
    distinct(.data[[primary_seq_col]], .keep_all = TRUE) |>
    arrange(seqnum12)

  n_dupes <- n_before - nrow(targets)

  if (n_dupes > 0) {
    message(sprintf(
      "  Removed %s duplicate or excluded rows",
      format(n_dupes, big.mark = ",")
    ))
  }

  targets
}

augment_with_missing_resolutions <- function(targets, dggs_children) {
  for (res_name in names(dggs_children)) {
    res_int <- as.integer(res_name)
    seq_col <- seq_col_for_res(res_int)

    if (seq_col %in% names(targets)) next

    message(sprintf(
      "  Augmenting existing table with res-%d columns from res-12 centroids...",
      res_int
    ))

    dggs <- dggs_children[[res_name]]

    seqnum_child <- dgGEO_to_SEQNUM(
      dggs,
      targets$lon12,
      targets$lat12
    )$seqnum

    geo_child <- dgSEQNUM_to_GEO(dggs, seqnum_child)

    targets[[seq_col_for_res(res_int)]] <- as.integer(seqnum_child)
    targets[[lon_col_for_res(res_int)]] <- as.numeric(geo_child$lon_deg)
    targets[[lat_col_for_res(res_int)]] <- as.numeric(geo_child$lat_deg)
  }

  targets
}

coerce_poly_ids <- function(x) {
  # Robust conversion for possible numeric, character, or factor ID columns.
  as.integer(as.character(x))
}

attach_attributes_to_polygons <- function(poly_sf, x, child_res) {
  seq_col_child <- seq_col_for_res(child_res)
  lon_col_child <- lon_col_for_res(child_res)
  lat_col_child <- lat_col_for_res(child_res)

  attr_cols <- c(
    "seqnum12", seq_col_child, "country",
    "lon12", "lat12",
    lon_col_child, lat_col_child
  )

  possible_id_cols <- intersect(
    c("seqnum", "cell", "id", "SEQNUM", "CELL", "ID"),
    names(poly_sf)
  )

  if (length(possible_id_cols) > 0) {
    id_col <- possible_id_cols[[1]]
    names(poly_sf)[names(poly_sf) == id_col] <- seq_col_child

    poly_sf[[seq_col_child]] <- coerce_poly_ids(poly_sf[[seq_col_child]])

    poly_sf <- poly_sf |>
      select(all_of(seq_col_child), geometry) |>
      left_join(x[, attr_cols, drop = FALSE], by = seq_col_child) |>
      select(all_of(attr_cols), geometry)

    if (anyNA(poly_sf$seqnum12)) {
      n_bad <- sum(is.na(poly_sf$seqnum12))
      stop(
        "Failed to join attributes to ", n_bad,
        " polygons using ", seq_col_child,
        ". Check dgcellstogrid() ID column."
      )
    }

  } else {
    # Fallback: assume dgcellstogrid() preserves input order.
    if (nrow(poly_sf) != nrow(x)) {
      stop(
        "dgcellstogrid() returned ", nrow(poly_sf),
        " polygons for ", nrow(x),
        " input cells, and no seqnum/cell/id column was found."
      )
    }

    warning(
      "No seqnum/cell/id column found in dgcellstogrid() output; ",
      "assuming polygon order matches input cell order."
    )

    poly_sf <- bind_cols(
      x[, attr_cols, drop = FALSE],
      poly_sf |> select(geometry)
    ) |>
      st_as_sf()
  }

  st_crs(poly_sf) <- 4326

  poly_sf
}

prepare_output_polygons <- function(poly_sf) {
  st_crs(poly_sf) <- 4326

  poly_sf <- st_make_valid(poly_sf)

  if (WRAP_OUTPUT_DATELINE) {
    poly_sf <- suppressWarnings(
      st_wrap_dateline(
        poly_sf,
        options = c("WRAPDATELINE=YES", "DATELINEOFFSET=180")
      )
    )
  }

  poly_sf <- poly_sf |>
    st_make_valid() |>
    st_collection_extract("POLYGON", warn = FALSE)

  poly_sf <- poly_sf[!st_is_empty(poly_sf), , drop = FALSE]

  st_crs(poly_sf) <- 4326

  poly_sf
}

make_shapefile_safe_sf <- function(poly_sf, child_res) {
  # Keep names <= 10 characters for Shapefile DBF.
  seq_col_child <- seq_col_for_res(child_res)
  lon_col_child <- lon_col_for_res(child_res)
  lat_col_child <- lat_col_for_res(child_res)

  geom <- st_geometry(poly_sf)
  df   <- st_drop_geometry(poly_sf)

  out_df <- data.frame(
    seqnum12 = as.integer(df$seqnum12),
    country  = as.character(df$country),
    lon12    = as.numeric(df$lon12),
    lat12    = as.numeric(df$lat12),
    stringsAsFactors = FALSE
  )
  out_df[[seq_col_child]] <- as.integer(df[[seq_col_child]])
  out_df[[lon_col_child]] <- as.numeric(df[[lon_col_child]])
  out_df[[lat_col_child]] <- as.numeric(df[[lat_col_child]])

  out_df <- out_df[, c(
    "seqnum12", seq_col_child, "country",
    "lon12", "lat12",
    lon_col_child, lat_col_child
  )]

  st_sf(out_df, geometry = geom)
}

write_single_shapefile <- function(targets, dggs_child, child_res) {
  if (!WRITE_SINGLE_SHP) {
    message(sprintf(
      "Single Shapefile writing skipped for res-%d.",
      child_res
    ))
    return(invisible(NULL))
  }

  shp_path      <- shp_path_for_res(child_res)
  seq_col_child <- seq_col_for_res(child_res)

  shp_sidecars <- list.files(
    dirname(shp_path),
    pattern = paste0("^", tools::file_path_sans_ext(basename(shp_path)), "\\."),
    full.names = TRUE
  )

  if (length(shp_sidecars) > 0) {
    unlink(shp_sidecars, force = TRUE)
  }

  # Multiple res-12 parents can in principle land in the same child-res cell
  # at coarser children; dedupe before building polygons.
  unique_targets <- targets |>
    distinct(.data[[seq_col_child]], .keep_all = TRUE) |>
    arrange(.data[[seq_col_child]])

  poly_chunks <- split(
    seq_len(nrow(unique_targets)),
    ceiling(seq_len(nrow(unique_targets)) / POLY_CHUNK_SIZE)
  )

  message(sprintf(
    "Writing one res-%d Shapefile in %d chunks (%s unique cells)...",
    child_res,
    length(poly_chunks),
    format(nrow(unique_targets), big.mark = ",")
  ))

  t0 <- proc.time()

  for (i in seq_along(poly_chunks)) {
    idx <- poly_chunks[[i]]
    x <- unique_targets[idx, , drop = FALSE]

    message(sprintf(
      "  [%d/%d] Building polygons for %s cells...",
      i,
      length(poly_chunks),
      format(nrow(x), big.mark = ",")
    ))

    poly_sf <- dgcellstogrid(
      dggs_child,
      as.integer(x[[seq_col_child]]),
      return_sf = TRUE
    )

    poly_sf <- attach_attributes_to_polygons(poly_sf, x, child_res)
    poly_sf <- prepare_output_polygons(poly_sf)
    shp_sf  <- make_shapefile_safe_sf(poly_sf, child_res)

    if (i == 1) {
      st_write(
        shp_sf,
        shp_path,
        driver = "ESRI Shapefile",
        delete_dsn = TRUE,
        layer_options = "ENCODING=UTF-8",
        quiet = TRUE
      )
    } else {
      st_write(
        shp_sf,
        shp_path,
        driver = "ESRI Shapefile",
        append = TRUE,
        quiet = TRUE
      )
    }

    elapsed <- (proc.time() - t0)[["elapsed"]]

    message(sprintf(
      "    Appended chunk %05d | %s features | %.1f min elapsed",
      i,
      format(nrow(shp_sf), big.mark = ","),
      elapsed / 60
    ))

    rm(idx, x, poly_sf, shp_sf)
    gc(verbose = FALSE)
  }

  total_size_gb <- sum(
    file.info(list.files(
      dirname(shp_path),
      pattern = paste0("^", tools::file_path_sans_ext(basename(shp_path)), "\\."),
      full.names = TRUE
    ))$size,
    na.rm = TRUE
  ) / 1e9

  message(sprintf(
    "Res-%d Shapefile complete: %s sidecar total %.2f GB",
    child_res,
    shp_path,
    total_size_gb
  ))

  invisible(NULL)
}

# ── Main ─────────────────────────────────────────────────────────────────────

message("Constructing DGGRID systems...")

dggs12 <- dgconstruct(res = PARENT_RES)

dggs_children <- lapply(CHILD_RESOLUTIONS, function(res) dgconstruct(res = res))
names(dggs_children) <- as.character(CHILD_RESOLUTIONS)

n12 <- get_dg_ncells(dggs12, PARENT_RES)

message(sprintf(
  "  Global res-%d cells: %s",
  PARENT_RES,
  format(n12, big.mark = ",")
))

existing_parquet <- NULL
if (USE_EXISTING_TABLE) {
  if (file.exists(OUTPUT_PARQUET)) {
    existing_parquet <- OUTPUT_PARQUET
  } else if (file.exists(LEGACY_PARQUET)) {
    existing_parquet <- LEGACY_PARQUET
  }
}

if (!is.null(existing_parquet)) {
  message("Existing target table found — loading: ", existing_parquet)

  targets <- read_parquet(existing_parquet) |>
    as.data.frame()

  primary_seq_col <- seq_col_for_res(PRIMARY_CHILD_RES)

  targets <- targets |>
    filter(!is.na(country)) |>
    filter(!tolower(trimws(country)) %in% EXCLUDED_GADM_LABELS) |>
    distinct(.data[[primary_seq_col]], .keep_all = TRUE) |>
    arrange(seqnum12)

  targets <- augment_with_missing_resolutions(targets, dggs_children)

  message(sprintf(
    "  Loaded %s retained targets",
    format(nrow(targets), big.mark = ",")
  ))

  # If we loaded the legacy single-resolution file (or augmented an existing
  # combined file), re-write to the canonical combined parquet path.
  if (WRITE_PARQUET &&
      (existing_parquet != OUTPUT_PARQUET || !file.exists(OUTPUT_PARQUET))) {
    message("Writing combined Parquet target table...")

    write_parquet(targets, OUTPUT_PARQUET)

    message(sprintf(
      "  Wrote %s (%.1f MB)",
      OUTPUT_PARQUET,
      file.info(OUTPUT_PARQUET)$size / 1e6
    ))
  }

} else {
  countries <- prepare_country_polygons(GADM_PATH)

  targets <- build_targets_table(
    dggs12        = dggs12,
    dggs_children = dggs_children,
    countries     = countries,
    n12           = n12,
    primary_res   = PRIMARY_CHILD_RES
  )

  rm(countries)
  gc(verbose = FALSE)

  if (WRITE_PARQUET) {
    message("Writing Parquet target table...")

    write_parquet(targets, OUTPUT_PARQUET)

    message(sprintf(
      "  Wrote %s (%.1f MB)",
      OUTPUT_PARQUET,
      file.info(OUTPUT_PARQUET)$size / 1e6
    ))
  }
}

message(sprintf(
  "Final retained land-frame res-%d parent cells: %s",
  PARENT_RES,
  format(nrow(targets), big.mark = ",")
))

message(sprintf(
  "Countries represented: %s",
  format(length(unique(targets$country)), big.mark = ",")
))

for (res in CHILD_RESOLUTIONS) {
  res_name <- as.character(res)
  write_single_shapefile(targets, dggs_children[[res_name]], res)
}

# ── Summary ─────────────────────────────────────────────────────────────────

message("\n=== COMPLETE ===")
message(sprintf("  Parent resolution:       %d", PARENT_RES))
message(sprintf("  Child resolutions:       %s",
                paste(CHILD_RESOLUTIONS, collapse = ", ")))
message(sprintf("  Primary child res:       %d  (country join)",
                PRIMARY_CHILD_RES))
message(sprintf("  Global res-%d cells:      %s",
                PARENT_RES, format(n12, big.mark = ",")))
message(sprintf("  Retained parent rows:    %s",
                format(nrow(targets), big.mark = ",")))
message(sprintf("  Countries represented:   %s",
                format(length(unique(targets$country)), big.mark = ",")))
message(sprintf("  Parquet table:           %s", OUTPUT_PARQUET))

for (res in CHILD_RESOLUTIONS) {
  message(sprintf("  Res-%d Shapefile:         %s",
                  res, shp_path_for_res(res)))
}

if (WRITE_FGB_SHARDS) {
  message(sprintf("  FGB shards dir:          %s", FGB_DIR))
}

if (WRITE_SHP_SHARDS) {
  message(sprintf("  Shapefile shards:        %s", SHP_DIR))
}

# Optional visual sanity check.
if (interactive()) {
  plot_n <- min(nrow(targets), 100000)
  plot_df <- targets[sample.int(nrow(targets), plot_n), ]

  lon_col <- lon_col_for_res(PRIMARY_CHILD_RES)
  lat_col <- lat_col_for_res(PRIMARY_CHILD_RES)

  plot_df |>
    select(all_of(c(lon_col, lat_col, "country"))) |>
    st_as_sf(coords = c(lon_col, lat_col), crs = 4326) |>
    plot(
      pch = ".",
      main = sprintf(
        "Sample of %s res-%d centroids",
        format(plot_n, big.mark = ","),
        PRIMARY_CHILD_RES
      )
    )
}
