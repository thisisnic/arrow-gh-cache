source_owner <- "apache"
source_repo  <- "arrow"
release_tag  <- "cache-latest"

parse_timestamp <- function(x) {
  as.POSIXct(x, format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

`%||%` <- function(x, y) if (is.null(x)) y else x

# The release people read, and a second copy of it. Replacing an asset
# deletes it before the new one is uploaded, so an upload that fails leaves
# a release short of tables; the workflow writes the two releases one after
# the other, so that one of them always has every table (see
# .github/workflows/update_cache.yaml).
staging_tag <- "cache-staging"

cache_assets <- c(
  "open_prs.parquet", "closed_prs.parquet",
  "open_issues.parquet", "closed_issues.parquet",
  "issue_comments.parquet", "review_comments.parquet"
)

cache_repo <- function() {
  Sys.getenv("GITHUB_REPOSITORY", "thisisnic/arrow-gh-cache")
}

# The names of the assets on a release. A release that cannot be listed is
# an error, not an empty one: read as empty, it would send the run off to
# fetch the whole history again.
release_assets <- function(tag) {
  out <- suppressWarnings(system2(
    "gh", c("release", "view", tag,
            "--repo", cache_repo(),
            "--json", "assets",
            "--jq", shQuote(".assets[].name")),
    stdout = TRUE, stderr = FALSE
  ))
  if (!is.null(attr(out, "status"))) {
    cli::cli_abort("Cannot list the assets of release {tag}.")
  }
  as.character(out)
}

# The release a run reads its tables from, with the assets it has: the
# cache release when it has every table, else the staging release when
# that one does. All the tables come from the one release, because the
# delta is taken from the newest row across them and tables from different
# runs would leave a gap. When neither release is whole (the first run, or
# a release someone emptied) it is the cache release, and the tables it
# lacks are built from scratch.
source_release <- function(assets_of = release_assets) {
  latest <- assets_of(release_tag)
  if (all(cache_assets %in% latest)) {
    return(list(tag = release_tag, assets = latest))
  }
  staging <- assets_of(staging_tag)
  if (all(cache_assets %in% staging)) {
    return(list(tag = staging_tag, assets = staging))
  }
  list(tag = release_tag, assets = latest)
}

# Download one asset of a release into artifacts/ and read it, or NULL
# when it did not arrive.
download_asset <- function(filename, tag = release_tag) {
  dest <- file.path("artifacts", filename)
  system2(
    "gh", c("release", "download", tag,
            "--repo", cache_repo(),
            "--pattern", filename,
            "--dir", "artifacts"),
    stdout = FALSE, stderr = FALSE
  )
  if (file.exists(dest)) arrow::read_parquet(dest) else NULL
}
