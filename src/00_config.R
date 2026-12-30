# Shared configuration and helpers for the conversion pipeline.
# Every numbered script sources this file first.

suppressPackageStartupMessages({
  library(data.table)
})

# ---- paths ----------------------------------------------------------------
# Repo root = parent of src/. Scripts are run as `Rscript src/NN_name.R` from the root.
REPO_ROOT <- normalizePath(Sys.getenv("FSN_REPO_ROOT", "."), mustWork = TRUE)

# Bare mirror clone of https://github.com/FluSightNetwork/cdc-flusight-ensemble
# (create with: git clone --mirror <url> .cache/cdc-flusight-ensemble.git)
SOURCE_GIT <- Sys.getenv("FSN_SOURCE_GIT", file.path(REPO_ROOT, ".cache", "cdc-flusight-ensemble.git"))

# Intermediate (non-committed) build outputs
WORK_DIR <- Sys.getenv("FSN_WORK_DIR", file.path(REPO_ROOT, ".cache", "work"))
STD_DIR <- file.path(WORK_DIR, "std")   # standardised source tables (step 03; repaired copies from step 04)

VALIDATION_DIR <- file.path(REPO_ROOT, "validation")
SRC_DIR <- file.path(REPO_ROOT, "src")

SOURCE_URL <- "https://github.com/FluSightNetwork/cdc-flusight-ensemble"
SOURCE_MASTER_SHA <- "8c3100af015cae2fb43db823c3f61e7e6a7d59ea"  # master HEAD, 2020-05-04

# Second source: CDC's FluSight submissions, for FluSight-unweighted_avg 2018/19-2019/20 only
# (create with: git clone --mirror https://github.com/cdcepi/FluSight-forecasts.git .cache/FluSight-forecasts.git)
CDC_GIT <- Sys.getenv("FSN_CDC_GIT", file.path(REPO_ROOT, ".cache", "FluSight-forecasts.git"))
CDC_URL <- "https://github.com/cdcepi/FluSight-forecasts"
CDC_MASTER_SHA <- "b1ac38304cf07d8cdae7f96d7e384a2201a292e7"     # master HEAD, 2026-05-08

dir.create(STD_DIR, recursive = TRUE, showWarnings = FALSE)
dir.create(VALIDATION_DIR, recursive = TRUE, showWarnings = FALSE)

N_CORES <- max(1L, parallel::detectCores() - 2L)   # mc.cores for the parallel steps

# A pmf whose sum is within SUM_TOL of 1 is kept as is; otherwise step 05 renormalises or excludes it.
# hubValidations' sum-to-1 check is all.equal(sum, 1), whose tolerance is sqrt(.Machine$double.eps) =
# 1.4901e-8. SUM_TOL must stay below that: with 1.5e-8, sums off by 1.4901e-8 to 1.5e-8 were kept and failed.
SUM_TOL <- 1.49e-8
stopifnot(SUM_TOL < sqrt(.Machine$double.eps))

# FSN's two week-valued targets (source target names)
WEEK_TARGETS <- c("Season onset", "Season peak week")
# Forecast-file week in a file name: "EWxx-YYYY", tolerating EW002-2020 and EW01_2010
EW_REGEX <- "EW0*([0-9]{1,2})[-_]([0-9]{4})"

# ---- git helpers ----------------------------------------------------------
git_at <- function(git_dir, ...) {
  args <- c("--git-dir", git_dir, ...)
  out <- suppressWarnings(system2("git", shQuote(args), stdout = TRUE, stderr = FALSE))
  status <- attr(out, "status")
  if (!is.null(status) && status != 0) stop("git failed: git ", paste(args, collapse = " "))
  out
}
git <- function(...) git_at(SOURCE_GIT, ...)
git_cdc <- function(...) git_at(CDC_GIT, ...)

# git ISO 8601 timestamps (%aI/%cI: 2019-10-25T22:40:32+02:00 or 2017-12-18T21:21:52Z) -> POSIXct, honouring the offset
parse_git_time <- function(x) {
  x <- sub("Z$", "+0000", sub("([+-][0-9]{2}):([0-9]{2})$", "\\1\\2", x))
  out <- as.POSIXct(x, format = "%Y-%m-%dT%H:%M:%S%z", tz = "UTC")
  if (anyNA(out[!is.na(x)])) stop("unparsed git timestamp: ", x[!is.na(x) & is.na(out)][1])
  out
}

# Contents of a source blob, from whichever source repository holds it (FSN first, then CDC).
git_blob <- function(blob) {
  for (g in c(SOURCE_GIT, CDC_GIT)) {
    ok <- suppressWarnings(system2("git", shQuote(c("--git-dir", g, "cat-file", "-e", blob)), stdout = FALSE, stderr = FALSE))
    if (ok == 0) return(suppressWarnings(system2("git", shQuote(c("--git-dir", g, "cat-file", "-p", blob)), stdout = TRUE)))
  }
  stop("blob not found in either source repository: ", blob)
}

stopifnot_source <- function() {
  if (!dir.exists(CDC_GIT)) stop("CDC source mirror not found at ", CDC_GIT)
  if (git_cdc("rev-parse", "refs/heads/master") != CDC_MASTER_SHA) stop("CDC source master is not ", CDC_MASTER_SHA)
  if (!dir.exists(SOURCE_GIT)) stop("Source mirror not found at ", SOURCE_GIT)
  head <- git("rev-parse", "refs/heads/master")
  if (head != SOURCE_MASTER_SHA) {
    stop("Source master is ", head, " but pipeline is pinned to ", SOURCE_MASTER_SHA)
  }
  invisible(TRUE)
}

# ---- MMWR helpers -----------------------------------------------------------
# Saturday ending MMWR week `ew` of MMWR year `ey`.
mmwr_week_end <- function(ey, ew) {
  jan4 <- as.Date(sprintf("%d-01-04", ey))
  wk1_start <- jan4 - as.integer(format(jan4, "%w"))  # Sunday on/before Jan 4
  wk1_start + 7L * (ew - 1L) + 6L
}

# Number of MMWR weeks in MMWR year `ey` (52 or 53).
mmwr_weeks_in_year <- function(ey) {
  as.integer((mmwr_week_end(ey + 1L, 1L) - mmwr_week_end(ey, 1L)) / 7)
}

# Season label ("2015/2016") for a forecast origin date.
season_of <- function(d) {
  y <- as.integer(format(d, "%Y")); m <- as.integer(format(d, "%m"))
  ifelse(m >= 8L, sprintf("%d/%d", y, y + 1L), sprintf("%d/%d", y - 1L, y))
}

# Parse "EWxx-YYYY" (see EW_REGEX) from a file name.
parse_ew <- function(fname) {
  m <- regmatches(fname, regexec(EW_REGEX, fname))
  data.table(
    ew = vapply(m, function(x) if (length(x)) as.integer(x[2]) else NA_integer_, 1L),
    ew_year = vapply(m, function(x) if (length(x)) as.integer(x[3]) else NA_integer_, 1L)
  )
}

fwrite_csv <- function(x, name) {
  path <- file.path(VALIDATION_DIR, name)
  fwrite(x, path)
  message("wrote ", sub(paste0(REPO_ROOT, "/"), "", path), " (", nrow(x), " rows)")
  invisible(path)
}

# The full conversion set: file-map.csv plus repaired cv ensembles (step 04), if present.
load_file_map <- function() {
  fm <- fread(file.path(VALIDATION_DIR, "file-map.csv"))
  rp <- file.path(VALIDATION_DIR, "file-map-repaired.csv")
  if (file.exists(rp)) fm <- rbind(fm, fread(rp)[, names(fm), with = FALSE])
  fm[, repaired := startsWith(blob, "repaired-")]
  fm[]
}
