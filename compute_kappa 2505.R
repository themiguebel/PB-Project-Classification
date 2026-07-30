# ============================================================================
# compute_kappa 2505.R   (v2, with v1.1→v1.2 category renumbering fix)
# ----------------------------------------------------------------------------
# Computes inter-rater reliability between Miguel's manual coding (n=250
# validation sample) and the LLM's classifications of the same projects.
#
# Note on category renumbering: Miguel coded the validation sample against
# codebook v1.1, which had Household Goods as C12. v1.2 dropped the old
# Programmes category and renumbered Household Goods from C12 → C11.
# This script translates v1.1 "12" codes to v1.2 "C11" so the kappa
# correctly reflects substantive agreement.
# ============================================================================

library(dplyr)
library(readr)
library(stringr)
library(tibble)
library(irr)


# ============================================================================
# CONFIG
# ============================================================================

VALIDATION_CSV <- "C:/Users/migue/presupuesto/BdDs/Project type/validation_sample_for_coding.csv"
LLM_CSV        <- "llm_classifications.csv"
DISAGREE_CSV   <- "kappa_disagreements 2505.csv"


# ============================================================================
# 1. READ FILES
# ============================================================================

validation <- read_csv(VALIDATION_CSV, show_col_types = FALSE, locale = locale(encoding = "UTF-8"))
llm        <- read_csv(LLM_CSV,        show_col_types = FALSE, locale = locale(encoding = "UTF-8"))

cat("Validation rows:           ", nrow(validation), "\n")
cat("LLM classification rows:   ", nrow(llm),        "\n\n")


# ============================================================================
# 2. NORMALISE MANUAL CODES (with v1.1 → v1.2 translation)
# ============================================================================

normalise_manual <- function(x) {
  x <- as.character(x)
  x <- str_trim(x)
  x <- toupper(x)
  case_when(
    x %in% c("F", "FLAG")          ~ "FLAG",
    x == "12"                      ~ "C11",     # v1.1 C12 (household goods) → v1.2 C11
    x %in% as.character(1:11)      ~ paste0("C", x),
    x %in% paste0("C", 1:11)       ~ x,
    TRUE                           ~ NA_character_
  )
}

validation <- validation %>%
  mutate(miguel_code = normalise_manual(manual_code))

bad_codes <- validation %>% filter(is.na(miguel_code))
if (nrow(bad_codes) > 0) {
  cat("WARNING: ", nrow(bad_codes), " manual codes failed to normalise:\n", sep = "")
  print(bad_codes %>% select(nombre_proyecto, manual_code))
  cat("\nProceeding with the rest.\n\n")
}


# ============================================================================
# 3. JOIN VALIDATION TO LLM
# ============================================================================

joined <- validation %>%
  filter(!is.na(miguel_code)) %>%
  inner_join(
    llm %>% select(alcaldia, anio, nombre_proyecto, llm_category = category),
    by = c("alcaldia", "anio", "nombre_proyecto")
  )

cat("Validation rows successfully joined to LLM output: ", nrow(joined), "\n")

unmatched <- validation %>%
  filter(!is.na(miguel_code)) %>%
  anti_join(llm, by = c("alcaldia", "anio", "nombre_proyecto"))

if (nrow(unmatched) > 0) {
  cat("WARNING: ", nrow(unmatched), " validation rows did NOT match any LLM row.\n", sep = "")
  print(head(unmatched %>% select(alcaldia, anio, nombre_proyecto), 5))
  cat("\n")
}


# ============================================================================
# 4. L1/L2/L3 ORDINAL MAPPING
# ============================================================================

category_to_level <- function(cat) {
  case_when(
    cat %in% c("C1","C2","C3","C4","C5","C8")  ~ 1L,
    cat %in% c("C6","C7","C9","C10")           ~ 2L,
    cat == "C11"                               ~ 3L,
    cat == "FLAG"                              ~ NA_integer_,
    TRUE                                       ~ NA_integer_
  )
}

joined <- joined %>%
  mutate(
    miguel_level = category_to_level(miguel_code),
    llm_level    = category_to_level(llm_category)
  )


# ============================================================================
# 5. COHEN'S κ — 12-category nominal
# ============================================================================

cat("\n========================================================\n")
cat("=== 1. Cohen's κ on 12-category nominal space ===\n")
cat("========================================================\n\n")

nominal_data <- joined %>% select(miguel_code, llm_category) %>% as.data.frame()

k_nominal <- kappa2(nominal_data, weight = "unweighted")
print(k_nominal)

n_total      <- nrow(joined)
n_identical  <- sum(joined$miguel_code == joined$llm_category)
pct_identical <- round(100 * n_identical / n_total, 1)
cat("\nProportion of identical classifications:", n_identical, "/", n_total,
    "= ", pct_identical, "%\n", sep = "")


# ============================================================================
# 6. WEIGHTED κ — L1/L2/L3 ordinal
# ============================================================================

cat("\n========================================================\n")
cat("=== 2. Weighted κ on L1/L2/L3 ordinal ===\n")
cat("========================================================\n\n")

ordinal_data <- joined %>%
  filter(!is.na(miguel_level), !is.na(llm_level)) %>%
  select(miguel_level, llm_level) %>%
  as.data.frame()

cat("Substantive cases (excluding FLAG from either coder):", nrow(ordinal_data), "\n\n")

k_linear    <- kappa2(ordinal_data, weight = "equal")
k_quadratic <- kappa2(ordinal_data, weight = "squared")

cat("Linear-weighted κ:\n");    print(k_linear)
cat("\nQuadratic-weighted κ:\n"); print(k_quadratic)


# ============================================================================
# 7. KRIPPENDORFF'S α
# ============================================================================

cat("\n========================================================\n")
cat("=== 3. Krippendorff's α ===\n")
cat("========================================================\n\n")

nominal_matrix <- t(as.matrix(nominal_data))
alpha_nominal <- kripp.alpha(nominal_matrix, method = "nominal")
cat("Nominal α (12 categories incl. FLAG):\n");  print(alpha_nominal)

ordinal_matrix <- t(as.matrix(joined %>% select(miguel_level, llm_level)))
alpha_ordinal <- kripp.alpha(ordinal_matrix, method = "ordinal")
cat("\nOrdinal α (L1/L2/L3, FLAG treated as missing):\n");  print(alpha_ordinal)


# ============================================================================
# 8. CONFUSION MATRIX
# ============================================================================

cat("\n========================================================\n")
cat("=== Confusion matrix: rows = Miguel, columns = LLM ===\n")
cat("========================================================\n\n")

all_codes <- c("C1","C2","C3","C4","C5","C6","C7","C8","C9","C10","C11","FLAG")
conf_mat <- table(
  factor(joined$miguel_code,    levels = all_codes),
  factor(joined$llm_category,   levels = all_codes)
)
print(conf_mat)


# ============================================================================
# 9. FLAG CONCORDANCE
# ============================================================================

cat("\n========================================================\n")
cat("=== FLAG concordance ===\n")
cat("========================================================\n\n")

both_flag    <- sum(joined$miguel_code == "FLAG" & joined$llm_category == "FLAG")
only_miguel  <- sum(joined$miguel_code == "FLAG" & joined$llm_category != "FLAG")
only_llm     <- sum(joined$miguel_code != "FLAG" & joined$llm_category == "FLAG")
neither_flag <- sum(joined$miguel_code != "FLAG" & joined$llm_category != "FLAG")

cat("Both flagged:                   ", both_flag, "\n")
cat("Miguel flagged, LLM substantive:", only_miguel, "  (LLM overconfident)\n")
cat("LLM flagged, Miguel substantive:", only_llm, "  (LLM overcautious)\n")
cat("Neither flagged:                ", neither_flag, "\n")


# ============================================================================
# 10. DIAGNOSTIC FILE
# ============================================================================

disagreements <- joined %>%
  filter(miguel_code != llm_category) %>%
  select(alcaldia, anio, nombre_proyecto, miguel_code, llm_category, notes) %>%
  arrange(miguel_code, llm_category)

write_csv(disagreements, DISAGREE_CSV)

cat("\n========================================================\n")
cat("=== Disagreements saved to:", DISAGREE_CSV, "===\n")
cat("========================================================\n\n")
cat("Total disagreements:", nrow(disagreements), "out of", nrow(joined), "joined rows.\n")


# ============================================================================
# 11. INTERPRETATION GUIDE
# ============================================================================

cat("\n========================================================\n")
cat("=== Quick interpretation guide ===\n")
cat("========================================================\n\n")
cat("Landis & Koch (1977) thresholds for κ:\n")
cat("  < 0.00    Poor\n")
cat("  0.00–0.20 Slight\n")
cat("  0.21–0.40 Fair\n")
cat("  0.41–0.60 Moderate\n")
cat("  0.61–0.80 Substantial\n")
cat("  0.81–1.00 Almost perfect   <-- where we want to be\n")
