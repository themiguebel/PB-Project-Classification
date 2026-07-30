# ============================================================================
# recover_problem_rows 2505.R
# ----------------------------------------------------------------------------
# Many of the NA / ERROR rows in llm_classifications.csv have a recoverable
# answer hiding inside raw_response. Sonnet sometimes self-corrects, producing
# TWO JSON objects in the same response — our parser saw two and choked.
#
# This script:
#   1. Backs up the current CSV
#   2. Extracts the last valid JSON object from each problem row's raw_response
#   3. Writes recovered category/reasoning back into the main CSV
#   4. Saves the still-broken rows (truncated mid-correction) to a separate
#      CSV for a small re-run with higher max_tokens
# ============================================================================

library(dplyr)
library(readr)
library(jsonlite)
library(stringr)

INPUT_CSV  <- "llm_classifications.csv"
BACKUP_CSV <- "llm_classifications_pre_recovery_backup.csv"
RERUN_CSV  <- "needs_rerun.csv"

VALID_CATEGORIES <- c("C1","C2","C3","C4","C5","C6","C7","C8","C9","C10","C11","FLAG")

`%||%` <- function(x, y) if (is.null(x) || length(x) == 0) y else x


# ============================================================================
# 1. BACK UP THE ORIGINAL
# ============================================================================

if (!file.exists(BACKUP_CSV)) {
  file.copy(INPUT_CSV, BACKUP_CSV)
  cat("Backup written to:", BACKUP_CSV, "\n\n")
} else {
  cat("Backup already exists — not overwriting.\n\n")
}


# ============================================================================
# 2. LOAD AND IDENTIFY PROBLEM ROWS
# ============================================================================

all_rows <- read_csv(INPUT_CSV, show_col_types = FALSE) %>%
  mutate(row_idx = row_number())

problem_rows <- all_rows %>%
  filter(category == "ERROR" | is.na(category))

cat("Total rows in CSV:        ", nrow(all_rows), "\n")
cat("Problem rows to inspect:  ", nrow(problem_rows), "\n\n")


# ============================================================================
# 3. EXTRACTION FUNCTION
# ============================================================================
# Strategy:
#   - Find all {...} substrings that contain no inner braces
#   - Parse each, keep only the ones with a valid category code
#   - If 2+ valid JSONs → take the LAST one (this is the self-corrected answer)
#   - If 1 valid JSON AND no "Wait/reconsider" in the text → take it
#   - If 1 valid JSON AND "Wait/reconsider" present → truncated mid-correction,
#     flag for re-run (we don't know what the model would have settled on)
#   - If 0 valid JSONs → flag for re-run

extract_last_json <- function(raw_text) {

  if (is.na(raw_text) || nchar(raw_text) == 0) {
    return(list(category = NA_character_, reasoning = NA_character_,
                recovered = FALSE, reason = "raw_response_empty"))
  }

  # Find candidate JSON objects: { ... } not containing inner braces
  candidates <- str_extract_all(raw_text, "\\{[^{}]*\\}")[[1]]

  # Try to parse each; keep only valid ones
  valid_parses <- list()
  for (cand in candidates) {
    parsed <- tryCatch(fromJSON(cand), error = function(e) NULL)
    if (!is.null(parsed) &&
        !is.null(parsed$category) &&
        length(parsed$category) == 1 &&
        parsed$category %in% VALID_CATEGORIES) {
      valid_parses[[length(valid_parses) + 1]] <- parsed
    }
  }

  n_valid <- length(valid_parses)
  has_reconsideration <- grepl("(?i)reconsider|wait,? let|wait,? i", raw_text)

  if (n_valid >= 2) {
    # Self-corrected — take the second (final) JSON
    final <- valid_parses[[n_valid]]
    return(list(category = final$category,
                reasoning = final$reasoning %||% NA_character_,
                recovered = TRUE, reason = "self_corrected_take_second"))
  } else if (n_valid == 1 && !has_reconsideration) {
    # Single clean JSON, no evidence of correction attempted — take it
    final <- valid_parses[[1]]
    return(list(category = final$category,
                reasoning = final$reasoning %||% NA_character_,
                recovered = TRUE, reason = "single_clean_json"))
  } else {
    # Either no valid JSONs at all, or the correction was truncated mid-stream
    return(list(category = NA_character_, reasoning = NA_character_,
                recovered = FALSE,
                reason = if (n_valid == 0) "no_valid_json" else "truncated_mid_correction"))
  }
}


# ============================================================================
# 4. APPLY RECOVERY
# ============================================================================

recovery <- lapply(problem_rows$raw_response, extract_last_json)

problem_rows$new_category  <- sapply(recovery, function(x) x$category)
problem_rows$new_reasoning <- sapply(recovery, function(x) x$reasoning)
problem_rows$recovered     <- sapply(recovery, function(x) x$recovered)
problem_rows$recovery_reason <- sapply(recovery, function(x) x$reason)

cat("Recovery results:\n")
cat("  Recovered:                ", sum(problem_rows$recovered), "\n")
cat("  Still needs re-run:       ", sum(!problem_rows$recovered), "\n\n")


# ============================================================================
# 5. SHOW WHAT WE RECOVERED
# ============================================================================

cat("=== Recovered classifications ===\n\n")
print(
  problem_rows %>%
    filter(recovered) %>%
    select(nombre_proyecto, new_category, new_reasoning, recovery_reason),
  n = Inf, width = Inf
)

cat("\n=== Rows still needing re-run ===\n\n")
print(
  problem_rows %>%
    filter(!recovered) %>%
    select(nombre_proyecto, recovery_reason),
  n = Inf, width = Inf
)


# ============================================================================
# 6. WRITE RECOVERED ROWS BACK INTO MAIN CSV
# ============================================================================

all_rows_fixed <- all_rows

recovered_subset <- problem_rows %>% filter(recovered)

for (i in seq_len(nrow(recovered_subset))) {
  target_idx <- recovered_subset$row_idx[i]
  all_rows_fixed$category[target_idx]  <- recovered_subset$new_category[i]
  all_rows_fixed$reasoning[target_idx] <- recovered_subset$new_reasoning[i]
}

all_rows_fixed$row_idx <- NULL

write_csv(all_rows_fixed, INPUT_CSV)

cat("\n=== Done ===\n")
cat("Recovered classifications written back to:", INPUT_CSV, "\n")
cat("Original CSV backed up at:                 ", BACKUP_CSV, "\n")


# ============================================================================
# 7. SAVE RE-RUN INPUT
# ============================================================================

rerun_subset <- problem_rows %>%
  filter(!recovered) %>%
  select(alcaldia, anio, nombre_proyecto)

if (nrow(rerun_subset) > 0) {
  write_csv(rerun_subset, RERUN_CSV)
  cat("\nRows needing re-run saved to:", RERUN_CSV, "\n")
  cat("Re-run instructions are in the message accompanying this script.\n")
} else {
  cat("\nNo rows need re-running. Everything was recovered.\n")
}


# ============================================================================
# 8. NEW CATEGORY DISTRIBUTION
# ============================================================================

cat("\n=== Updated category distribution ===\n")
print(table(all_rows_fixed$category, useNA = "ifany"))
