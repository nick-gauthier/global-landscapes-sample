# Data dictionary

## Crosswalk

`global_landscapes_sample_crosswalk.parquet` has one row for every retained
level-12 cell.

| Column | Type | Description |
|---|---|---|
| `seqnum12` | integer | ISEA3H level-12 sequence number; primary row identifier |
| `lon12`, `lat12` | double | Level-12 centroid in WGS 84 |
| `seqnum14` | integer | Level-14 cell containing the level-12 centroid |
| `lon14`, `lat14` | double | Centroid of that level-14 cell in WGS 84 |
| `seqnum16` | integer | Level-16 cell containing the level-12 centroid |
| `lon16`, `lat16` | double | Centroid of that level-16 cell in WGS 84 |

All three sequence-number columns are unique in the current sample.

## Polygon files

The three GeoParquet files contain polygon geometry in `EPSG:4326`:

- `global_landscapes_sample_l12.parquet`: `seqnum12`, `lon12`, `lat12`, geometry
- `global_landscapes_sample_l14.parquet`: `seqnum12`, `seqnum14`, level-12 and level-14 centroids, geometry
- `global_landscapes_sample_l16.parquet`: `seqnum12`, `seqnum16`, level-12 and level-16 centroids, geometry

In the level-14 and level-16 products, geometry belongs to the target-resolution
cell named by `seqnum14` or `seqnum16`. GDAL also writes a `geometry_bbox`
covering column to support efficient spatial filtering.

Row order is not meaningful and differs among files. Join products using their
sequence-number columns rather than row position.

## Supplementary auxiliary table

`global_landscapes_sample_auxiliary.parquet` has one row per selected level-16
cell and is keyed by `seqnum16`. Raster attributes are point samples from the
source cell containing the level-16 centroid; they are not summaries over the
DGGRID polygon. Missing source values are retained as `NA`.

| Column | Type | Description |
|---|---|---|
| `seqnum16` | integer | Level-16 sequence number; primary key |
| `country` | string | GADM 4.1 country or territory covering the level-16 centroid |
| `iso3` | string | ISO3-style code derived from `country` with `countrycode`; missing for Akrotiri and Dhekelia and Clipperton Island |
| `region_code` | integer | Code 1–8 sampled from the 5-arcminute `simple_regions` raster |
| `region` | categorical | Eight-region SRES-style label associated with `region_code` |
| `potveg_code` | integer | Code 1–15 sampled from the 5-arcminute potential-vegetation raster |
| `potveg` | categorical | Ramankutty–Foley potential-vegetation class; codes 3/4 and 6/7 share collapsed labels |
| `anthrome_code` | number | Code sampled from the 5-arcminute 2024 AD anthrome raster; code 70 is `NODATA` |
| `anthrome` | categorical | Detailed anthrome class label |
| `anthrome_level` | categorical | Anthrome aggregation: Dense settlements, Villages, Croplands, Rangelands, Cultured, Wildlands, or `NODATA` |
| `anthrome_type` | categorical | Broad anthrome aggregation: Intensive, Cultured, Wild, or `NODATA` |
| `population` | number | LandScan Global 2022 ambient population count in the 30-arcsecond raster cell containing the centroid; not a level-16 polygon total |
| `hyde_maxln` | number | Maximum land area in the HYDE 5-arcminute source cell, km² |
| `hyde_uopp` | number | HYDE 2024 AD built-up/urban area in the source cell, km² |
| `hyde_cropland` | number | HYDE 2024 AD cropland area in the source cell, km² |
| `hyde_grazing` | number | HYDE 2024 AD grazing area in the source cell, km² |
| `hyde_land_used` | number | Sum of `hyde_uopp`, `hyde_cropland`, and `hyde_grazing`, km² |
| `hyde_frac_uopp` | number | `hyde_uopp / hyde_maxln`; `NA` where `hyde_maxln` is zero or missing |
| `hyde_frac_cropland` | number | `hyde_cropland / hyde_maxln`; `NA` where `hyde_maxln` is zero or missing |
| `hyde_frac_grazing` | number | `hyde_grazing / hyde_maxln`; `NA` where `hyde_maxln` is zero or missing |
| `hyde_frac_land_used` | number | Sum of the three HYDE land-use fractions |
| `continent` | categorical | Continent derived from `iso3` with `countrycode` |
| `wb_region` | categorical | World Bank region derived from `iso3` with `countrycode` |
| `un_region` | categorical | UN region derived from `iso3` with `countrycode` |
| `un_subregion` | categorical | UN subregion derived from `iso3` with `countrycode` |
| `lat_band` | categorical | Band from absolute level-16 latitude using breaks at 23.5°, 35°, 55°, and 66.5°: Tropical, Subtropical, Temperate, Boreal, or Polar |
| `x_eck` | double | Level-16 centroid easting in the Eckert IV projection, metres |
| `y_eck` | double | Level-16 centroid northing in the Eckert IV projection, metres |

The region-code lookup is: 1 Eurasia; 2 Latin America and Caribbean; 3 Near
East; 4 Africa; 5 Asia; 6 Europe; 7 North America; and 8 Oceania. LandScan and
HYDE values can repeat across nearby DGGRID cells because their source rasters
are coarser than level 16; they should not be summed as though each row were an
independent raster cell.
