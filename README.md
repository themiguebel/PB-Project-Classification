# PB-Project-Classification
To reproduce: set ANTHROPIC_API_KEY in the environment, place panel_for_classification.csv and the system prompt file in the working directory, set TEST_MODE <- FALSE, and run classify_pb_projects_2505.R. Note that the script's PROMPT_FILE constant must match the system prompt filename exactly.

Reproduction is subject to two limits outside the author's control. First, claude-sonnet-4-6 is a hosted model that may be deprecated or updated, in which case exact replication becomes impossible and the archived response log is the definitive record of the classifications used in estimation. Second, temperature zero minimises but does not eliminate stochastic variation at a production endpoint; the test–retest in D.7 quantifies the resulting instability at κ = 0.991.
