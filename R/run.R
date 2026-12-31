suppressPackageStartupMessages({
  library(arrow)
  library(cli)
  library(dplyr)
  library(purrr)
  library(tibble)
})

source("R/config.R")
source("R/fetch_open_prs.R")
source("R/fetch_closed_prs.R")
source("R/fetch_open_issues.R")
source("R/fetch_closed_issues.R")
source("R/fetch_issue_comments.R")
source("R/fetch_review_comments.R")

fs::dir_create("artifacts")

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Fetch all items (issues + PRs) updated since `since` via the /issues endpoint
fetch_updated_since <- function(since) {
  since_str <- format(since, "%Y-%m-%dT%H:%M:%SZ")
  cli_inform("Fetching items updated since {since_str}")

  gh::gh(
    "GET /repos/{owner}/{repo}/issues",
    owner = source_owner, repo = source_repo,
    state = "all", since = since_str,
    per_page = 100, .limit = Inf
  )
}

# Merge updated rows into an existing table, deduping by number
merge_by_number <- function(existing, updated) {
  if (nrow(updated) == 0) return(existing)
  # Parquet round-tripping makes list columns typed (list<character>);
  # newly built rows have plain lists. Coerce to plain lists so bind_rows works.
  list_cols <- names(existing)[vapply(existing, is.list, logical(1))]
  for (col in list_cols) {
    existing[[col]] <- as.list(existing[[col]])
  }
  existing |>
    filter(!number %in% updated$number) |>
    bind_rows(updated)
}

# ---------------------------------------------------------------------------
# Download existing assets
# ---------------------------------------------------------------------------

src <- source_release()
cli_inform("Downloading existing assets from release {src$tag}...")

# Tell the workflow which release the tables came from: it uploads to that
# one last.
if (nzchar(Sys.getenv("GITHUB_OUTPUT"))) {
  cat("source=", src$tag, "\n", sep = "", file = Sys.getenv("GITHUB_OUTPUT"), append = TRUE)
}

# One table of the source release, or NULL when the release does not have
# it. A table the release has but that does not download stops the run
# rather than being built from scratch.
existing_table <- function(filename) {
  if (!filename %in% src$assets) {
    return(NULL)
  }
  table <- download_asset(filename, src$tag)
  if (is.null(table)) {
    cli_abort("Release {src$tag} has {filename} but it could not be downloaded.")
  }
  table
}

open_prs        <- existing_table("open_prs.parquet")
closed_prs      <- existing_table("closed_prs.parquet")
open_issues     <- existing_table("open_issues.parquet")
closed_issues   <- existing_table("closed_issues.parquet")
issue_comments  <- existing_table("issue_comments.parquet")
review_comments <- existing_table("review_comments.parquet")

all_exist <- !is.null(open_prs) && !is.null(closed_prs) &&
             !is.null(open_issues) && !is.null(closed_issues)

# ---------------------------------------------------------------------------
# Cold start: backfill any missing tables
# ---------------------------------------------------------------------------

if (is.null(open_prs)) {
  cli_inform("Backfilling open_prs...")
  open_prs <- build_open_prs_table()
}

if (is.null(closed_prs)) {
  cli_inform("Backfilling closed_prs...")
  closed_prs <- build_closed_prs_table()
}

if (is.null(open_issues)) {
  cli_inform("Backfilling open_issues...")
  open_issues <- build_open_issues_table()
}

if (is.null(closed_issues)) {
  cli_inform("Backfilling closed_issues...")
  closed_issues <- build_closed_issues_table()
}

if (is.null(issue_comments)) {
  cli_inform("Backfilling issue_comments...")
  issue_comments <- build_issue_comments_table()
}

if (is.null(review_comments)) {
  cli_inform("Backfilling review_comments...")
  review_comments <- build_review_comments_table()
}

# ---------------------------------------------------------------------------
# Delta update: fetch only what changed since last run
# ---------------------------------------------------------------------------

if (all_exist) {
  since <- max(
    max(open_prs$updated_at, na.rm = TRUE),
    max(closed_prs$updated_at, na.rm = TRUE),
    max(open_issues$updated_at, na.rm = TRUE),
    max(closed_issues$updated_at, na.rm = TRUE)
  )

  items <- fetch_updated_since(since)

  if (length(items) > 0) {
    is_pr <- map_lgl(items, ~ !is.null(.x$pull_request))
    n_prs <- sum(is_pr)
    n_issues <- sum(!is_pr)
    cli_inform("Delta: {length(items)} updated items ({n_prs} PRs, {n_issues} issues)")

    # --- Process updated PRs ---
    pr_items <- items[is_pr]
    if (length(pr_items) > 0) {
      # Fetch detail for open PRs (for mergeable, additions, etc.)
      # Use list-level projection for closed PRs
      updated_open <- list()
      updated_closed <- list()

      for (i in seq_along(pr_items)) {
        item <- pr_items[[i]]
        if (item$state == "open") {
          Sys.sleep(0.1)
          detail <- fetch_pr_detail(item$number)
          row <- project_pr(utils::modifyList(item, detail))
          updated_open <- c(updated_open, list(row))
        } else {
          # Need to fetch from /pulls endpoint for closed PR fields
          # (the /issues endpoint doesn't have merge_commit_sha, etc.)
          Sys.sleep(0.1)
          pr_data <- gh::gh(
            "GET /repos/{owner}/{repo}/pulls/{number}",
            owner = source_owner, repo = source_repo, number = item$number
          )
          row <- project_closed_pr(pr_data)
          updated_closed <- c(updated_closed, list(row))
        }
        if ((i %% 50) == 0) {
          cli_inform("  ... processed {i}/{length(pr_items)} PRs")
        }
      }

      if (length(updated_open) > 0) {
        new_open_prs <- bind_rows(updated_open)
        cli_inform("  Updated {nrow(new_open_prs)} open PRs")
        # Remove any that moved to closed
        open_prs <- open_prs |> filter(!number %in% closed_prs$number)
        open_prs <- merge_by_number(open_prs, new_open_prs)
      }

      if (length(updated_closed) > 0) {
        new_closed_prs <- bind_rows(updated_closed)
        cli_inform("  Updated {nrow(new_closed_prs)} closed PRs")
        # Remove from open_prs any that are now closed
        open_prs <- open_prs |> filter(!number %in% new_closed_prs$number)
        closed_prs <- merge_by_number(closed_prs, new_closed_prs)
      }
    }

    # --- Process updated issues ---
    issue_items <- items[!is_pr]
    if (length(issue_items) > 0) {
      updated_open_issues <- list()
      updated_closed_issues <- list()

      for (item in issue_items) {
        row <- project_issue(item)
        if (item$state == "open") {
          updated_open_issues <- c(updated_open_issues, list(row))
        } else {
          updated_closed_issues <- c(updated_closed_issues, list(row))
        }
      }

      if (length(updated_open_issues) > 0) {
        new_open <- bind_rows(updated_open_issues)
        cli_inform("  Updated {nrow(new_open)} open issues")
        open_issues <- open_issues |> filter(!number %in% new_open$number)
        # Also remove any that were reopened from closed
        closed_issues <- closed_issues |> filter(!number %in% new_open$number)
        open_issues <- merge_by_number(open_issues, new_open)
      }

      if (length(updated_closed_issues) > 0) {
        new_closed <- bind_rows(updated_closed_issues)
        cli_inform("  Updated {nrow(new_closed)} closed issues")
        # Remove from open any that are now closed
        open_issues <- open_issues |> filter(!number %in% new_closed$number)
        closed_issues <- merge_by_number(closed_issues, new_closed)
      }
    }
  } else {
    cli_inform("No changes since last run")
  }

  # --- Delta update comments ---
  comment_since <- max(
    max(issue_comments$updated_at, na.rm = TRUE),
    max(review_comments$updated_at, na.rm = TRUE)
  )

  new_ic <- build_issue_comments_table(since = comment_since)
  if (nrow(new_ic) > 0) {
    cli_inform("  Updated {nrow(new_ic)} issue comments")
    list_cols <- names(issue_comments)[vapply(issue_comments, is.list, logical(1))]
    for (col in list_cols) issue_comments[[col]] <- as.list(issue_comments[[col]])
    issue_comments <- issue_comments |>
      filter(!id %in% new_ic$id) |>
      bind_rows(new_ic)
  }

  new_rc <- build_review_comments_table(since = comment_since)
  if (nrow(new_rc) > 0) {
    cli_inform("  Updated {nrow(new_rc)} review comments")
    list_cols <- names(review_comments)[vapply(review_comments, is.list, logical(1))]
    for (col in list_cols) review_comments[[col]] <- as.list(review_comments[[col]])
    review_comments <- review_comments |>
      filter(!id %in% new_rc$id) |>
      bind_rows(new_rc)
  }
}

# ---------------------------------------------------------------------------
# Write outputs
# ---------------------------------------------------------------------------

write_parquet(open_prs, "artifacts/open_prs.parquet")
cli_inform("Wrote {nrow(open_prs)} rows to open_prs.parquet")

write_parquet(closed_prs, "artifacts/closed_prs.parquet")
cli_inform("Wrote {nrow(closed_prs)} rows to closed_prs.parquet")

write_parquet(open_issues, "artifacts/open_issues.parquet")
cli_inform("Wrote {nrow(open_issues)} rows to open_issues.parquet")

write_parquet(closed_issues, "artifacts/closed_issues.parquet")
cli_inform("Wrote {nrow(closed_issues)} rows to closed_issues.parquet")

write_parquet(issue_comments, "artifacts/issue_comments.parquet")
cli_inform("Wrote {nrow(issue_comments)} rows to issue_comments.parquet")

write_parquet(review_comments, "artifacts/review_comments.parquet")
cli_inform("Wrote {nrow(review_comments)} rows to review_comments.parquet")
