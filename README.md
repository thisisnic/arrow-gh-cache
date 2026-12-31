# arrow-gh-cache

Parquet cache of `apache/arrow` GitHub activity. Published as assets on the
rolling [`cache-latest`](../../releases/tag/cache-latest) release — the latest
snapshot only, no history.

## Usage

Each table has a stable public URL. No clone, no auth, no LFS required.

```r
library(arrow)
library(dplyr)

base_url <- "https://github.com/thisisnic/arrow-gh-cache/releases/download/cache-latest"

open_prs      <- read_parquet(file.path(base_url, "open_prs.parquet"))
closed_prs    <- read_parquet(file.path(base_url, "closed_prs.parquet"))
open_issues   <- read_parquet(file.path(base_url, "open_issues.parquet"))
closed_issues <- read_parquet(file.path(base_url, "closed_issues.parquet"))

# Example: PRs merged in the last 30 days
closed_prs |>
  filter(!is.na(merged_at), merged_at >= Sys.time() - as.difftime(30, units = "days"))

# Example: open issues by label
open_issues |>
  tidyr::unnest(labels) |>
  count(labels, sort = TRUE)
```

## Available tables

| Asset | Contents | Detail level |
|---|---|---|
| `open_prs.parquet` | Open pull requests | Full (includes mergeable, additions/deletions, etc. from per-PR detail endpoint) |
| `closed_prs.parquet` | Closed pull requests | List-level (no per-PR detail fetch; includes merged_at and merge_commit_sha) |
| `open_issues.parquet` | Open issues (PRs excluded) | List-level |
| `closed_issues.parquet` | Closed issues (PRs excluded) | List-level |

### Column differences

Open PRs include extra fields from the per-PR detail endpoint that are not
available for closed PRs: `mergeable`, `mergeable_state`, `rebaseable`,
`additions`, `deletions`, `changed_files`, `commits`, `review_comments_count`,
`merged`, `merged_by`.

## How it works

A scheduled GitHub Action (`.github/workflows/update_cache.yaml`) runs daily,
calls the GitHub REST API, writes parquet files to `artifacts/`, and uploads
them to the `cache-latest` release with `gh release upload --clobber`.

On each run, existing assets are downloaded first. Tables that already exist
in the release are skipped — only new tables are built and uploaded.

Every run also uploads the same files to a second release, `cache-staging`.
Replacing an asset deletes it first, so an upload that fails leaves a
release short of tables; the two releases are written one after the other,
so one of them always has every table, and the next run reads from that one
instead of fetching the missing tables' whole history again. Read
`cache-latest`; `cache-staging` is only there for the workflow.
