# ============================================================================
# Classify_PB_Projects.R
# ----------------------------------------------------------------------------
# Classifies CDMX participatory-budgeting project names against codebook v1.2
# using the Anthropic API (Claude Sonnet 4.6).
#
# Run-date and model are recorded per row for reproducibility.
#
# Resumable: if interrupted, re-running picks up where it left off by checking
# which projects already exist in the output CSV.
# ============================================================================


# ============================================================================
# 0. CONFIGURATION — edit these to match your local file layout
# ============================================================================

INPUT_CSV   <- "panel_for_classification.csv"   # input file
OUTPUT_CSV  <- "llm_classifications.csv"        # where results are saved
PROMPT_FILE <- "system_prompt 2505.md"          # the system prompt file

MODEL          <- "claude-sonnet-4-6"
MAX_TOKENS     <- 200    # output tokens; 200 is more than enough for our JSON
SAVE_EVERY     <- 50     # write to disk every N classified projects
SLEEP_SECONDS  <- 1.2    # pause between requests; 1.2s ≈ 50 req/min (Tier 1 safe)
MAX_RETRIES    <- 5      # per-project retries on transient errors

# Set TEST_MODE <- TRUE for a dry run on the first 10 projects only.
# Once you've verified output looks right, set TEST_MODE <- FALSE and re-run.
TEST_MODE      <- TRUE
TEST_N         <- 10


# ============================================================================
# 1. LIBRARIES
# ============================================================================

# Install any of these once with install.packages(c("httr2","jsonlite","dplyr",
#                                                    "readr","tibble","progress"))
library(httr2)
library(jsonlite)
library(dplyr)
library(readr)
library(tibble)
library(progress)


# ============================================================================
# 2. API KEY
# ============================================================================

api_key <- Sys.getenv("ANTHROPIC_API_KEY")
if (api_key == "" || !startsWith(api_key, "sk-ant-")) {
  stop(
    "ANTHROPIC_API_KEY not set or malformed. ",
    "Run Sys.setenv(ANTHROPIC_API_KEY='sk-ant-...') in your R session, ",
    "or add it to your .Renviron file. See setup instructions."
  )
}


# ============================================================================
# 3. LOAD INPUTS
# ============================================================================

if (!file.exists(PROMPT_FILE))  stop("Prompt file not found: ", PROMPT_FILE)
if (!file.exists(INPUT_CSV))    stop("Input CSV not found: ",   INPUT_CSV)

system_prompt <- readr::read_file(PROMPT_FILE)
cat("Loaded system prompt (", nchar(system_prompt), " characters).\n", sep = "")

input_df <- readr::read_csv(INPUT_CSV, show_col_types = FALSE)

required_cols <- c("alcaldia", "anio", "nombre_proyecto")
missing <- setdiff(required_cols, names(input_df))
if (length(missing) > 0) {
  stop("Missing required columns in input: ", paste(missing, collapse = ", "))
}

# Build a unique project_key. Note: if two PB projects in the same alcaldía and
# year share an identical name, they will collide here. If that happens we will
# need to add row index or folio. For now we assume the triple is unique.
input_df <- input_df %>%
  mutate(project_key = paste(alcaldia, anio, nombre_proyecto, sep = "||"))

dups <- input_df %>% count(project_key) %>% filter(n > 1)
if (nrow(dups) > 0) {
  warning(
    "Found ", nrow(dups), " duplicate project_keys (same alcaldia+anio+nombre). ",
    "These will be classified once; results will apply to all duplicates on join."
  )
}


# ============================================================================
# 4. RESUME LOGIC
# ============================================================================

already_classified <- if (file.exists(OUTPUT_CSV)) {
  done <- readr::read_csv(OUTPUT_CSV, show_col_types = FALSE)
  unique(done$project_key)
} else {
  character(0)
}

to_process <- input_df %>% filter(!project_key %in% already_classified)

if (TEST_MODE) {
  to_process <- head(to_process, TEST_N)
  cat("\n=== TEST MODE: processing first ", TEST_N, " projects only ===\n\n", sep = "")
}

cat("Total in input:           ", nrow(input_df),         "\n")
cat("Already classified:       ", length(already_classified), "\n")
cat("Will classify this run:   ", nrow(to_process),        "\n\n")

if (nrow(to_process) == 0) {
  cat("Nothing to do. All projects already classified.\n")
  quit(save = "no")
}


# ============================================================================
# 5. CLASSIFICATION FUNCTION
# ============================================================================

`%||%` <- function(x, y) if (is.null(x) || length(x) == 0) y else x

classify_one <- function(project_name, system_prompt, api_key) {

  body <- list(
    model       = MODEL,
    max_tokens  = MAX_TOKENS,
    temperature = 0,
    system = list(
      list(
        type          = "text",
        text          = system_prompt,
        cache_control = list(type = "ephemeral")
      )
    ),
    messages = list(
      list(
        role    = "user",
        content = paste0("Project name: ", project_name)
      )
    )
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
        s <- resp_status(resp)
        s %in% c(408, 409, 429, 500, 502, 503, 504, 529)
      }
    )

  resp   <- req_perform(req)
  parsed <- resp_body_json(resp)

  text_out <- parsed$content[[1]]$text

  # Try to parse the model's JSON output. If parsing fails we record the raw
  # text so we can inspect / re-handle later.
  json_parsed <- tryCatch(
    jsonlite::fromJSON(text_out),
    error = function(e) list(category = NA_character_, reasoning = NA_character_)
  )

  list(
    category     = json_parsed$category  %||% NA_character_,
    reasoning    = json_parsed$reasoning %||% NA_character_,
    raw_response = text_out,
    cache_read_tokens     = parsed$usage$cache_read_input_tokens     %||% 0,
    cache_creation_tokens = parsed$usage$cache_creation_input_tokens %||% 0,
    input_tokens          = parsed$usage$input_tokens                %||% 0,
    output_tokens         = parsed$usage$output_tokens               %||% 0
  )
}


# ============================================================================
# 6. MAIN LOOP
# ============================================================================

results_buffer <- list()
pb <- progress::progress_bar$new(
  format = "Classifying [:bar] :current/:total (:percent) ETA: :eta",
  total  = nrow(to_process),
  clear  = FALSE,
  width  = 80
)

run_started <- Sys.time()

for (i in seq_len(nrow(to_process))) {

  row <- to_process[i, ]

  result <- tryCatch(
    classify_one(row$nombre_proyecto, system_prompt, api_key),
    error = function(e) {
      list(
        category     = "ERROR",
        reasoning    = paste("API_ERROR:", e$message),
        raw_response = NA_character_,
        cache_read_tokens = 0, cache_creation_tokens = 0,
        input_tokens = 0, output_tokens = 0
      )
    }
  )

  results_buffer[[length(results_buffer) + 1]] <- tibble::tibble(
    project_key           = row$project_key,
    alcaldia              = row$alcaldia,
    anio                  = row$anio,
    nombre_proyecto       = row$nombre_proyecto,
    category              = result$category,
    reasoning             = result$reasoning,
    raw_response          = result$raw_response,
    cache_read_tokens     = result$cache_read_tokens,
    cache_creation_tokens = result$cache_creation_tokens,
    input_tokens          = result$input_tokens,
    output_tokens         = result$output_tokens,
    timestamp             = Sys.time(),
    model                 = MODEL
  )

  pb$tick()

  # Flush buffer to disk every SAVE_EVERY rows (and at the very end).
  if (length(results_buffer) >= SAVE_EVERY || i == nrow(to_process)) {
    new_rows <- dplyr::bind_rows(results_buffer)
    readr::write_csv(
      new_rows,
      OUTPUT_CSV,
      append = file.exists(OUTPUT_CSV)
    )
    results_buffer <- list()
  }

  Sys.sleep(SLEEP_SECONDS)
}

run_ended <- Sys.time()


# ============================================================================
# 7. SUMMARY
# ============================================================================

cat("\n=== Done ===\n")
cat("Duration:    ", format(round(difftime(run_ended, run_started, units = "mins"), 1)), "\n")
cat("Output file: ", OUTPUT_CSV, "\n\n")

# Quick distribution sanity check
done <- readr::read_csv(OUTPUT_CSV, show_col_types = FALSE)
cat("Distribution of categories so far:\n")
print(table(done$category, useNA = "ifany"))

if (TEST_MODE) {
  cat("\nTEST MODE was ON. Inspect the output above. ",
      "If it looks right, set TEST_MODE <- FALSE at the top and re-run ",
      "for the full panel.\n", sep = "")
}
