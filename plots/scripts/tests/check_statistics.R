# Known-answer checks for the Plots statistics (reviewer item 17, 2026-12).
#
# Small phyloseq objects whose answer is known in advance, run through the real
# analysis scripts exactly as the app calls them (Rscript + flags), then the
# data.json each one writes is compared with the expected result:
#
#   alpha   - Observed/Shannon equal the hand-computed values when every sample
#             has the same depth (rarefaction is then the identity); Chao1/ACE
#             are computed when singletons exist and left out when they don't
#             (Emu/DADA2-like filtered input).
#   goods   - Good's coverage is not reported for a singleton-free table.
#   beta    - groups with different composition give a small PERMANOVA p; the
#             dispersion test is reported, and flags groups that differ only
#             in spread.
#   deseq2  - with zeros everywhere (no taxon present in all samples) and no
#             pseudocount, a taxon raised 16-fold in one group is found with
#             log2FC near 4, and no null taxon is called.
#   edges   - an empty sample and a sample with missing group are handled
#             with a message, not a crash.
#
#   ~/miniforge3/envs/r-plots/bin/Rscript plots/scripts/tests/check_statistics.R
suppressMessages({ library(phyloseq); library(jsonlite) })

this_dir <- dirname(normalizePath(sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE))))
analyses <- file.path(this_dir, "..", "analyses")
rscript <- file.path(R.home("bin"), "Rscript")
tmp <- tempfile("omniomics_stats_"); dir.create(tmp)
failures <- 0
check <- function(ok, what) {
  cat(if (isTRUE(ok)) "  ok   " else "  FAIL ", what, "\n", sep = "")
  if (!isTRUE(ok)) failures <<- failures + 1
}

make_ps <- function(counts, groups) {
  rownames(counts) <- paste0("T", seq_len(nrow(counts)))
  colnames(counts) <- paste0("S", seq_len(ncol(counts)))
  tax <- matrix(paste0("G", seq_len(nrow(counts))), ncol = 1, dimnames = list(rownames(counts), "Genus"))
  tax <- cbind(Kingdom = "Bacteria", Phylum = "P", Class = "C", Order = "O", Family = "F", tax)
  meta <- data.frame(group = groups, row.names = colnames(counts))
  phyloseq(otu_table(counts, taxa_are_rows = TRUE), tax_table(tax), sample_data(meta))
}

run_analysis <- function(name, ps, extra = character()) {
  rds <- file.path(tmp, paste0(name, "_", sample.int(1e6, 1), ".rds")); saveRDS(ps, rds)
  out <- file.path(tmp, paste0("out_", basename(rds)))
  res <- suppressWarnings(system2(rscript, c(file.path(analyses, paste0(name, ".R")),
                                             "--phyloseq_rds", rds, "--out_dir", out, extra),
                                  stdout = TRUE, stderr = TRUE))
  status <- attr(res, "status"); if (is.null(status)) status <- 0
  js <- file.path(out, "data.json")
  list(status = status, log = res, json = if (file.exists(js)) fromJSON(js, simplifyVector = FALSE) else NULL)
}
metric <- function(json, m) Filter(function(x) x$metric == m, json$metrics)
sample_value <- function(json, sample, m) {
  for (s in json$samples) if (s$SampleID == sample) return(s[[m]])
  NA
}

set.seed(1)
groups6 <- rep(c("A", "B"), each = 3)

cat("alpha diversity\n")
# Equal depth (100 reads) in every sample; singletons present.
with_singletons <- cbind(c(50, 30, 19, 1), c(40, 40, 18, 2), c(60, 20, 19, 1),
                         c(70, 10, 19, 1), c(25, 25, 49, 1), c(33, 33, 33, 1))
r <- run_analysis("alpha_diversity", make_ps(with_singletons, groups6), c("--group_var", "group"))
check(r$status == 0, "runs on a table with singletons")
check(length(metric(r$json, "Chao1")) == 1 && !isTRUE(r$json$richness_estimators_omitted),
      "Chao1/ACE computed when singletons exist")
x <- with_singletons[, 1] / 100
check(abs(sample_value(r$json, "S1", "Shannon") - (-sum(x * log(x)))) < 1e-3, "Shannon matches the hand-computed value (data.json keeps 4 digits)")
check(sample_value(r$json, "S1", "Observed") == 4, "Observed richness = 4")
filtered <- with_singletons; filtered[4, ] <- 0; filtered[3, ] <- filtered[3, ] + with_singletons[4, ] * 0
filtered[filtered > 0 & filtered < 10] <- 0
filtered <- sweep(filtered, 2, colSums(filtered), "/") * 100; filtered <- round(filtered)
filtered[3, ] <- filtered[3, ] + (100 - colSums(filtered))
r <- run_analysis("alpha_diversity", make_ps(filtered, groups6), c("--group_var", "group"))
check(r$status == 0, "runs on a filtered (no-singleton) table")
check(isTRUE(r$json$richness_estimators_omitted) && length(metric(r$json, "Chao1")) == 0 &&
        length(metric(r$json, "ACE")) == 0, "Chao1/ACE left out without singletons, with a note")

cat("Good's coverage\n")
r <- run_analysis("goods_coverage", make_ps(filtered, groups6))
check(r$status == 0 && isTRUE(r$json$not_applicable), "not reported for a singleton-free table")
r <- run_analysis("goods_coverage", make_ps(with_singletons, groups6))
check(r$status == 0 && abs(r$json$samples[[1]]$coverage - 0.99) < 1e-9, "1 - singletons/total = 0.99 for S1")

cat("beta diversity\n")
base <- c(400, 300, 200, 100, 50, 30, 20, 10)
make_group <- function(p, n, size) sapply(seq_len(n), function(i) rmultinom(1, size, p))
shifted <- rev(base)
counts <- cbind(make_group(base / sum(base), 6, 2000), make_group(shifted / sum(shifted), 6, 2000))
r <- run_analysis("beta_diversity", make_ps(counts, rep(c("A", "B"), each = 6)),
                  c("--group_var", "group", "--permutations", "999"))
check(r$status == 0, "runs")
check(r$json$permanova_p_value < 0.01, sprintf("different composition: PERMANOVA p = %s", r$json$permanova_p_value))
check(!is.null(r$json$dispersion_p_value), "dispersion test reported next to PERMANOVA")
# Same mean composition; group B much more variable between samples.
tight <- make_group(base / sum(base), 8, 5000)
loose <- sapply(1:8, function(i) { p <- base * exp(rnorm(length(base), 0, 1.2)); rmultinom(1, 5000, p / sum(p)) })
r <- run_analysis("beta_diversity", make_ps(cbind(tight, loose), rep(c("A", "B"), each = 8)),
                  c("--group_var", "group", "--permutations", "999"))
check(r$status == 0 && r$json$dispersion_p_value < 0.05,
      sprintf("difference in spread only: dispersion p = %s", r$json$dispersion_p_value))

cat("DESeq2 differential abundance\n")
n_taxa <- 30; n_per <- 6
mu <- rep(200, n_taxa)
counts <- sapply(1:(2 * n_per), function(j) rnbinom(n_taxa, mu = mu, size = 20))
counts[1, (n_per + 1):(2 * n_per)] <- rnbinom(n_per, mu = 200 * 16, size = 20)  # T1 up 16-fold in B
for (i in seq_len(n_taxa)) counts[i, ((i - 1) %% (2 * n_per)) + 1] <- 0         # no taxon in every sample
r <- run_analysis("differential_abundance_deseq2", make_ps(counts, rep(c("A", "B"), each = n_per)),
                  c("--group_var", "group", "--reference_group", "A", "--test_group", "B"))
check(r$status == 0, "runs with zeros in every taxon and no pseudocount")
found <- vapply(r$json$biomarkers, function(b) b$genus %||% NA_character_, "")
lfc <- vapply(r$json$biomarkers, function(b) b$log2fc, 0)
check(identical(found, "G1"), sprintf("only the raised taxon is called (got: %s)", paste(found, collapse = ", ")))
check(length(lfc) == 1 && abs(lfc - 4) < 0.7, sprintf("log2FC near 4 (got %s)", paste(round(lfc, 2), collapse = ", ")))

cat("edge cases\n")
empty <- with_singletons; empty[, 6] <- 0
r <- run_analysis("alpha_diversity", make_ps(empty, groups6), c("--group_var", "group"))
check(r$status == 0 && length(r$json$samples) == 5, "alpha: an empty sample is dropped with a message")
r <- run_analysis("beta_diversity", make_ps(counts[, 1:12], c(rep("A", 5), NA, rep("B", 6))),
                  c("--group_var", "group", "--permutations", "99"))
check(r$status == 0 && length(r$json$points) == 11, "beta: a sample with missing group is dropped with a message")

unlink(tmp, recursive = TRUE)
cat(if (failures) sprintf("\nFAIL: %d check(s)\n", failures) else "\nOK\n")
quit(status = if (failures) 1 else 0)
