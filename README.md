# Global Landscapes Sample

This repository documents and packages a global, multiresolution DGGRID
sampling frame for landscape analysis. For each retained ISEA3H level-12 cell,
the sample identifies the level-14 and level-16 cells containing its centroid.
The selected level-16 cells are the primary analytical product; levels 12 and
14 provide the sampling locations and multiresolution context.

Versioned data and source code are archived together on
[Zenodo](https://doi.org/10.5281/zenodo.21877721). This GitHub repository is the
browsable source home for the generation code, data dictionary, and example
analysis.

## Data products

The release contains:

| File | Contents |
|---|---|
| `global_landscapes_sample_crosswalk.parquet` | Level-12, level-14, and level-16 identifiers and centroid coordinates |
| `global_landscapes_sample_l16.parquet` | Level-16 polygons containing the selected level-12 centroids |
| `global_landscapes_sample_l14.parquet` | Level-14 polygons containing the selected level-12 centroids |
| `global_landscapes_sample_l12.parquet` | Selected level-12 polygons |
| `global_landscapes_sample_auxiliary.parquet` | Supplementary geographic, ecological, and human-use attributes keyed by `seqnum16` |
| `global-landscapes-sample-v1.0-source.zip` | Snapshot of the version 1.0 repository source |
| `checksums.sha256` | SHA-256 checksums for the five data files and source archive |

All polygon files are GeoParquet in WGS 84 (`EPSG:4326`). Version 1.0 contains
1,402,265 rows at each level.

## Sampling definition

The grid uses the ISEA3H discrete global grid as implemented by `dggridR`, with
aperture 3 and the package's default orientation. The sampling procedure is:

1. enumerate global level-12 cells;
2. calculate each level-12 centroid;
3. identify the level-14 and level-16 cells containing that centroid;
4. assign country by testing each selected level-16 cell centroid against GADM
   country polygons;
5. exclude Antarctica and the GADM `Caspian Sea` feature; and
6. generate polygons for the retained cells at all three levels.

The resulting product is a non-Antarctic global land sampling frame, not the
complete global level-14 or level-16 grid.

The generation implementation is in [`R/res12_subsample.R`](R/res12_subsample.R).
[`scripts/build_release_artifacts.R`](scripts/build_release_artifacts.R) converts
the generated tables and polygons into the compact release files.

## Example analysis

[`analysis/reference_analysis.qmd`](analysis/reference_analysis.qmd) shows one
possible use of the sampling frame. It is an illustrative artifact, not a
required or fully automated part of the dataset build. A rendered version can
be distributed with the archived release or linked from the repository. Its
absolute km² values describe the sampled level-16 footprint; its percentages
are sample-based estimates.

## Input data

Raw third-party datasets are not included. In particular, GADM 4.1 must be
downloaded separately from the [official GADM download page](https://gadm.org/download_world.html)
and placed at `data/raw/gadm_410-levels.gpkg` to rerun the original workflow.
Use of GADM is subject to the [GADM license](https://gadm.org/license.html).

The supplementary table contains centroid-sampled attributes derived from
LandScan Global 2022, HYDE 3.4 land use for 2024 AD, a 2024 AD anthrome layer,
potential vegetation, and regional layers. Its static HYDE maximum-land-area
denominator comes from the HYDE 3.2 supporting grids. The table is kept
separate from the core geometry and crosswalk files. The example analysis uses
additional classification inputs that are not downloaded automatically by the
notebook.

## Software

The R workflow uses `dggridR`, `sf`, `arrow`, `dplyr`, `terra`, and `here`.
Packaging GeoParquet files requires GDAL with the Parquet and FlatGeobuf drivers.

## License

The repository code is released under the MIT License. Third-party input data
remain subject to their source terms. Dataset licensing information is recorded
with the archived release.

## Citation

Version 1.0 is authored by Nicolas Gauthier, Florida Museum of Natural History,
University of Florida ([ORCID](https://orcid.org/0000-0002-2225-5827)).
The versioned code and data can be cited together using
[https://doi.org/10.5281/zenodo.21877721](https://doi.org/10.5281/zenodo.21877721).
Machine-readable citation metadata are provided in `CITATION.cff`.
