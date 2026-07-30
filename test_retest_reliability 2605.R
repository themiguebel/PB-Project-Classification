# ============================================================================
# test_retest_reliability 2605.R
# ----------------------------------------------------------------------------
# Re-classifies the n=250 validation projects via the Anthropic API, with the
# same prompt and settings as the original run. Compares run1 (from
# llm_classifications.csv) to run2 (this script's output).
#
# Reports:
#   - % identical classifications across the two runs
#   - Cohen's κ between run1 and run2 (intra-LLM reliability)
#   - Cache verification: row 1 should show cache_creation > 0 and
#     cache_read = 0, confirming the 24h+ wait expired the prior cache
#   - Confusion matrix of run1 vs run2 (off-diagonal = inconsistencies)
#
# Uses MAX_TOKENS = 500 to give Sonnet headroom for self-correction without
# triggering the truncation issue we hit during the original run.
# ============================================================================

library(httr2)
library(jsonlite)
library(dplyr)
library(readr)
library(tibble)
library(stringr)
library(progress)
library(irr)


# ============================================================================
# CONFIG
# ============================================================================

PROJECT_ROOT   <- "C:/Users/migue/presupuesto/BdDs/Project type"

VALIDATION_CSV <- file.path(PROJECT_ROOT, "inputs",  "validation_sample_for_coding.csv")
LLM_CSV        <- file.path(PROJECT_ROOT, "outputs", "llm_classifications.csv")
PROMPT_FILE    <- file.path(PROJECT_ROOT, "prompts", "system_prompt 2505.md")
RETEST_CSV     <- file.path(PROJECT_ROOT, "outputs", "llm_classifications_retest 2605.csv")

MODEL         <- "claude-sonnet-4-6"
MAX_TOKENS    <- 500
SLEEP_SECONDS <- 1.2
MAX_RETRIES   <- 5

VALID_CATEGORIES <- c("C1","C2","C3","C4","C5","C6","C7","C8","C9","C10","C11","FLAG")

`%||%` <- function(x, y) if (is.null(x) || length(x) == 0) y else x


# ============================================================================
# 1. API KEY
# ============================================================================

api_key <- Sys.getenv("ANTHROPIC_API_KEY")
if (api_key == "" || !startsWith(api_key, "sk-ant-")) {
  stop("ANTHROPIC_API_KEY not set in this session.")
}


# ============================================================================
# 2. LOAD INPUTS
# ============================================================================

system_prompt <- read_file(PROMPT_FILE)
validation    <- read_csv(VALIDATION_CSV, show_col_types = FALSE, locale = locale(encoding = "UTF-8"))
llm_run1      <- read_csv(LLM_CSV,        show_col_types = FALSE, locale = locale(encoding = "UTF-8"))

# Normalise Miguel's manual codes (same logic as kappa script, including the
# v1.1 → v1.2 household goods renumbering). Used here only to identify the
# valid validation rows; we don't use the manual codes themselves for the
# test-retest comparison.

normalise_manual <- function(x) {
  x <- as.character(x); x <- str_trim(x); x <- toupper(x)
  case_when(
    x %in% c("F", "FLAG")           ~ "FLAG",
    x == "12"                       ~ "C11",
    x %in% as.character(1:11)       ~ paste0("C", x),
    x %in% paste0("C", 1:11)        ~ x,
    TRUE                            ~ NA_character_
  )
}

validation <- validation %>% mutate(miguel_code = normalise_manual(manual_code))

# Identify the 250 validation rows that joined cleanly to run1
retest_set <- validation %>%
  filter(!is.na(miguel_code)) %>%
  inner_join(
    llm_run1 %>% select(alcaldia, anio, nombre_proyecto,
                        run1_category = category, run1_reasoning = reasoning),
    by = c("alcaldia", "anio", "nombre_proyecto")
  )

cat("Validation rows to re-classify:", nrow(retest_set), "\n\n")


# ============================================================================
# 3. CLASSIFICATION FUNCTION (with second-JSON extraction baked in)
# ============================================================================

classify_one <- function(project_name, system_prompt, api_key) {

  body <- list(
    model       = MODEL,
    max_tokens  = MAX_TOKENS,
    temperature = 0,
    system = list(list(
      type          = "text",
      text          = system_prompt,
      cache_control = list(type = "ephemeral")
    )),
    messages = list(list(
      role    = "user",
      content = paste0("Project name: ", project_name)
    ))
  )

  req <- request("https://api.anthropic.com/v1/messages") |>
    req_headers(
      "x-api-key"         = api_key,
      "anthropic-version" = "2023-06-01",
      "content-type"      = "application/json"
    ) |>
    req_body_json(body) |>
    req_retry(
      max_tries    = MAX_RETRIES,
      backoff      = function(n) min(60, 2 ^ n),
      is_transient = function(resp) {
        resp_status(resp) %in% c(408, 409, 429, 500, 502, 503, 504, 529)
      }
    )

  resp     <- req_perform(req)
  parsed   <- resp_body_json(resp)
  text_out <- parsed$content[[1]]$text

  # Direct parse first
  json_parsed <- tryCatch(fromJSON(text_out), error = function(e) NULL)

  # If failed or invalid, try extracting the LAST valid JSON object
  if (is.null(json_parsed) ||
      is.null(json_parsed$category) ||
      !json_parsed$category %in% VALID_CATEGORIES) {

    candidates <- str_extract_all(text_out, "\\{[^{}]*\\}")[[1]]
    for (cand in rev(candidates)) {
      parsed_try <- tryCatch(fromJSON(cand), error = function(e) NULL)
      if (!is.null(parsed_try) &&
          !is.null(parsed_try$category) &&
          parsed_try$category %in% VALID_CATEGORIES) {
        json_parsed <- parsed_try
        break
      }
    }
  }

  list(
    category              = json_parsed$category  %||% NA_character_,
    reasoning             = json_parsed$reasoning %||% NA_character_,
    raw_response          = text_out,
    cache_read_tokens     = parsed$usage$cache_read_input_tokens     %||% 0,
    cache_creation_tokens = parsed$usage$cache_creation_input_tokens %||% 0,
    input_tokens          = parsed$usage$input_tokens                %||% 0,
    output_tokens         = parsed$usage$output_tokens               %||% 0
  )
}


# ============================================================================
# 4. MAIN LOOP
# ============================================================================

results_buffer <- list()
pb <- progress_bar$new(
  format = "Retest [:bar] :current/:total (:percent) ETA: :eta",
  total = nrow(retest_set), clear = FALSE, width = 80
)

run_started <- Sys.time()

for (i in seq_len(nrow(retest_set))) {

  row <- retest_set[i, ]

  result <- tryCatch(
    classify_one(row$nombre_proyecto, system_prompt, api_key),
    error = function(e) {
      list(category = "ERROR", reasoning = paste("API_ERROR:", e$message),
           raw_response = NA_character_,
           cache_read_tokens = 0, cache_creation_tokens = 0,
           input_tokens = 0, output_tokens = 0)
    }
  )

  results_buffer[[length(results_buffer) + 1]] <- tibble(
    alcaldia              = row$alcaldia,
    anio                  = row$anio,
    nombre_proyecto       = row$nombre_proyecto,
    run1_category         = row$run1_category,
    run2_category         = result$category,
    run2_reasoning        = result$reasoning,
    run2_raw_response     = result$raw_response,
    cache_read_tokens     = result$cache_read_tokens,
    cache_creation_tokens = result$cache_creation_tokens,
    input_tokens          = result$input_tokens,
    output_tokens         = result$output_tokens,
    timestamp             = Sys.time(),
    model                 = MODEL
  )

  pb$tick()
  Sys.sleep(SLEEP_SECONDS)
}

run_ended <- Sys.time()

retest_df <- bind_rows(results_buffer)
write_csv(retest_df, RETEST_CSV)

cat("\nDuration:", format(round(difftime(run_ended, run_started, units = "mins"), 1)), "\n")
cat("Retest output saved to:", RETEST_CSV, "\n\n")


# ============================================================================
# 5. CACHE VERIFICATION (FIRST ROW SHOULD SHOW CACHE_CREATION > 0)
# ============================================================================

cat("========================================================\n")
cat("=== Cache verification (first 3 calls of the retest) ===\n")
cat("========================================================\n\n")

print(
  retest_df %>%
    slice(1:3) %>%
    select(nombre_proyecto, cache_creation_tokens, cache_read_tokens,
           input_tokens, output_tokens)
)

first_call <- retest_df[1, ]
if (first_call$cache_creation_tokens > 0 && first_call$cache_read_tokens == 0) {
  cat("\n✓ Cache from yesterday confirmed expired. First call wrote a fresh cache.\n")
  cat("  This test measures independent inference, not cache replay.\n")
} else if (first_call$cache_read_tokens > 0) {
  cat("\n⚠ WARNING: first call shows cache_read_tokens > 0.\n")
  cat("  Anthropic still had something cached. The test is still informative\n")
  cat("  but the 'fresh inference' claim is weaker.\n")
}


# ============================================================================
# 6. AGREEMENT STATISTICS
# ============================================================================

cat("\n========================================================\n")
cat("=== Test-retest agreement ===\n")
cat("========================================================\n\n")

n_total     <- nrow(retest_df)
n_identical <- sum(retest_df$run1_category == retest_df$run2_category)
pct_identical <- round(100 * n_identical / n_total, 2)

cat("Total retested:", n_total, "\n")
cat("Identical run1 vs run2:", n_identical, "(", pct_identical, "%)\n\n")

# Cohen's κ between run1 and run2
k_retest <- kappa2(retest_df %>% select(run1_category, run2_category) %>% as.data.frame(),
                   weight = "unweighted")
cat("Cohen's κ between run1 and run2:\n")
print(k_retest)


# ============================================================================
# 7. CONFUSION MATRIX (run1 rows, run2 columns)
# ============================================================================

cat("\n========================================================\n")
cat("=== Confusion matrix: rows = run1, columns = run2 ===\n")
cat("========================================================\n\n")

conf <- table(
  factor(retest_df$run1_category, levels = VALID_CATEGORIES),
  factor(retest_df$run2_category, levels = VALID_CATEGORIES)
)
print(conf)


# ============================================================================
# 8. SHOW THE INCONSISTENCIES (FOR MANUAL INSPECTION)
# ============================================================================

inconsistencies <- retest_df %>%
  filter(run1_category != run2_category) %>%
  select(alcaldia, anio, nombre_proyecto, run1_category, run2_category, run2_reasoning)

cat("\n========================================================\n")
cat("=== Cases where run1 and run2 disagreed ===\n")
cat("========================================================\n\n")

if (nrow(inconsistencies) == 0) {
  cat("Zero inconsistencies — perfect intra-LLM reliability.\n")
} else {
  print(inconsistencies, n = Inf, width = Inf)
}


# ============================================================================
# 9. INTERPRETATION
# ============================================================================

cat("\n========================================================\n")
cat("=== Interpretation ===\n")
cat("========================================================\n\n")
cat("Benoit et al. (2026) reported intra-LLM reproducibility correlations\n")
cat("of .92–.98 on continuous scaling tasks after 3-month waits. Our task\n")
cat("is discrete classification on short Spanish phrases, which should be\n")
cat("more stable. Expected: ≥95% identical, κ ≥ .90.\n\n")
cat("If agreement is <90%, the LLM is making different judgement calls on\n")
cat("borderline cases and we'd want to inspect the inconsistencies CSV to\n")
cat("see if any specific category boundaries are unstable.\n")
