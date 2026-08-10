#!/usr/bin/env Rscript

# Package an existing Global Landscapes Sample build as compact GeoParquet.
#
# Example:
#   Rscript scripts/build_release_artifacts.R \
#     --reference=/path/to/reference_table.parquet \
#     --l14=/path/to/level14_polygons.shp \
#     --l16=/path/to/level16_polygons.shp \
#     --output=release

suppressPackageStartupMessages({
  library(arrow)
  library(dggridR)
  library(dplyr)
  library(sf)
})

arguments <- commandArgs(trailingOnly = TRUE)

argument_value <- function(name, default = NULL) {
  prefix <- paste0(name, "=")
  hit <- arguments[startsWith(arguments, prefix)]
  if (length(hit) == 0) return(default)
  sub(prefix, "", hit[[1]], fixed = TRUE)
}

reference_path <- argument_value("--reference")
l14_path       <- argument_value("--l14")
l16_path       <- argument_value("--l16")
output_dir     <- argument_value("--output", "release")
chunk_size     <- as.integer(argument_value("--chunk-size", "50000"))

# GADM 4.1 represents the Caspian Sea as an ADM0 feature. The public dataset is
# a land sampling frame, so both it and Antarctica are excluded explicitly.
EXCLUDED_GADM_LABELS <- c("antarctica", "caspian sea")

if (any(vapply(list(reference_path, l14_path, l16_path), is.null, logical(1)))) {
  stop("Required arguments: --reference=, --l14=, --l16=")
}

for (path in c(reference_path, l14_path, l16_path)) {
  if (!file.exists(path) || file.info(path)$size == 0) {
    stop("Input is missing or empty: ", path)
  }
}

ogr2ogr <- Sys.which("ogr2ogr")
if (ogr2ogr == "") {
  stop("GDAL command ogr2ogr must be available on PATH")
}

dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

message("Reading reference table...")
ref <- read_parquet(reference_path) |> as.data.frame()

core_columns <- c(
  "seqnum12", "lon12", "lat12",
  "seqnum14", "lon14", "lat14",
  "seqnum16", "lon16", "lat16"
)

required_columns <- c(core_columns, "country")
missing_columns <- setdiff(required_columns, names(ref))
if (length(missing_columns) > 0) {
  stop("Reference table is missing: ", paste(missing_columns, collapse = ", "))
}

normalized_country <- tolower(trimws(ref$country))
excluded_rows <- is.na(ref$country) |
  normalized_country %in% EXCLUDED_GADM_LABELS

if (any(excluded_rows)) {
  excluded_counts <- table(
    ifelse(is.na(ref$country), "<missing>", ref$country)[excluded_rows]
  )
  message(
    "Excluding ", format(sum(excluded_rows), big.mark = ","),
    " rows by GADM label: ",
    paste(names(excluded_counts), excluded_counts, sep = "=", collapse = ", ")
  )
  ref <- ref[!excluded_rows, , drop = FALSE]
}

crosswalk <- ref[, core_columns, drop = FALSE]
crosswalk[c("seqnum12", "seqnum14", "seqnum16")] <- lapply(
  crosswalk[c("seqnum12", "seqnum14", "seqnum16")],
  as.integer
)

if (anyDuplicated(crosswalk$seqnum12) ||
    anyDuplicated(crosswalk$seqnum14) ||
    anyDuplicated(crosswalk$seqnum16)) {
  stop("Sequence-number columns must be unique")
}

crosswalk_path <- file.path(
  output_dir,
  "global_landscapes_sample_crosswalk.parquet"
)
write_parquet(crosswalk, crosswalk_path, compression = "zstd")

auxiliary_columns <- c("seqnum16", setdiff(names(ref), core_columns))
auxiliary <- ref[, auxiliary_columns, drop = FALSE]
auxiliary$seqnum16 <- as.integer(auxiliary$seqnum16)

auxiliary_path <- file.path(
  output_dir,
  "global_landscapes_sample_auxiliary.parquet"
)
write_parquet(auxiliary, auxiliary_path, compression = "zstd")

run_gdal <- function(command, args) {
  status <- system2(command, args = args)
  if (!identical(status, 0L)) stop("GDAL command failed: ", command)
}

parquet_options <- c(
  "-lco", "COMPRESSION=ZSTD",
  "-lco", "COMPRESSION_LEVEL=9",
  "-lco", "GEOMETRY_ENCODING=WKB",
  "-lco", "WRITE_COVERING_BBOX=YES"
)

convert_existing_polygons <- function(source, resolution) {
  target <- file.path(
    output_dir,
    sprintf("global_landscapes_sample_l%d.parquet", resolution)
  )

  fields <- if (resolution == 14) {
    "seqnum12,seqnum14,lon12,lat12,lon14,lat14"
  } else {
    "seqnum12,seqnum16,lon12,lat12,lon16,lat16"
  }

  message("Converting level-", resolution, " polygons...")
  polygon_filter <- paste0(
    "country IS NOT NULL AND country NOT IN ('Antarctica', 'Caspian Sea')"
  )
  run_gdal(
    ogr2ogr,
    c(
      "-overwrite", "-f", "Parquet",
      shQuote(target), shQuote(source),
      "-select", fields,
      "-where", shQuote(polygon_filter),
      "-nln", sprintf("global_landscapes_sample_l%d", resolution),
      parquet_options
    )
  )

  id_column <- sprintf("seqnum%d", resolution)
  feature_count <- arrow::read_parquet(
    target,
    col_select = all_of(id_column),
    as_data_frame = FALSE
  )$num_rows
  if (!identical(as.numeric(feature_count), as.numeric(nrow(crosswalk)))) {
    stop(
      "Level-", resolution, " feature count (", feature_count,
      ") does not match crosswalk rows (", nrow(crosswalk), ")"
    )
  }
}

convert_existing_polygons(l14_path, 14)
convert_existing_polygons(l16_path, 16)

message("Generating level-12 polygons...")
l12_chunks <- tempfile("global_landscapes_l12_chunks_")
dir.create(l12_chunks)
on.exit(unlink(l12_chunks, recursive = TRUE, force = TRUE), add = TRUE)

dggs12 <- dgconstruct(res = 12)
sf_use_s2(FALSE)

index_chunks <- split(
  seq_len(nrow(crosswalk)),
  ceiling(seq_len(nrow(crosswalk)) / chunk_size)
)

chunk_paths <- character(length(index_chunks))

for (i in seq_along(index_chunks)) {
  rows <- index_chunks[[i]]
  attributes <- crosswalk[rows, c("seqnum12", "lon12", "lat12")]

  polygons <- dgcellstogrid(
    dggs12,
    attributes$seqnum12,
    return_sf = TRUE
  ) |>
    mutate(seqnum = as.integer(seqnum)) |>
    left_join(attributes, by = c("seqnum" = "seqnum12")) |>
    rename(seqnum12 = seqnum) |>
    select(seqnum12, lon12, lat12, geometry)

  polygons <- suppressWarnings(st_wrap_dateline(
    polygons,
    options = c("WRAPDATELINE=YES", "DATELINEOFFSET=180")
  ))

  chunk_paths[[i]] <- file.path(
    l12_chunks,
    sprintf("l12_%04d.fgb", i)
  )

  st_write(
    polygons,
    chunk_paths[[i]],
    driver = "FlatGeobuf",
    delete_dsn = TRUE,
    quiet = TRUE
  )

  message("  chunk ", i, "/", length(index_chunks))
  rm(rows, attributes, polygons)
  gc(verbose = FALSE)
}

l12_path <- file.path(output_dir, "global_landscapes_sample_l12.parquet")
run_gdal(
  ogr2ogr,
  c(
    "-overwrite", "-f", "Parquet",
    shQuote(l12_path), shQuote(chunk_paths[[1]]),
    parquet_options
  )
)

for (chunk_path in chunk_paths[-1]) {
  run_gdal(
    ogr2ogr,
    c(
      "-update", "-append",
      shQuote(l12_path), shQuote(chunk_path),
      "-nln", "global_landscapes_sample_l12"
    )
  )
}

release_files <- c(
  crosswalk_path,
  auxiliary_path,
  file.path(output_dir, "global_landscapes_sample_l12.parquet"),
  file.path(output_dir, "global_landscapes_sample_l14.parquet"),
  file.path(output_dir, "global_landscapes_sample_l16.parquet")
)

checksum_path <- file.path(output_dir, "checksums.sha256")
sha256sum <- Sys.which("sha256sum")
shasum <- Sys.which("shasum")

if (sha256sum == "" && shasum == "") {
  stop("A SHA-256 utility (sha256sum or shasum) must be available on PATH")
}

checksum_lines <- vapply(release_files, function(path) {
  hash <- if (sha256sum != "") {
    system2(sha256sum, shQuote(path), stdout = TRUE)
  } else {
    system2(shasum, c("-a", "256", shQuote(path)), stdout = TRUE)
  }
  sub(path, basename(path), hash, fixed = TRUE)
}, character(1))
writeLines(checksum_lines, checksum_path)

message("Release artifacts written to: ", normalizePath(output_dir))
