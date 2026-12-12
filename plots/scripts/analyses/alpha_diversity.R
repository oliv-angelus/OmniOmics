# Real alpha diversity analysis (Observed/Chao1/ACE/Shannon/Simpson/Pielou +
# per-metric Kruskal-Wallis test), direct translation of microbiome.R's
# section 7. See plots/manifest.yaml for parameter descriptions.
this_script_dir <- function() {
  cmd_args <- commandArgs(trailingOnly = FALSE)
  file_arg <- grep("^--file=", cmd_args, value = TRUE)
  dirname(normalizePath(sub("^--file=", "", file_arg)))
}
lib_dir <- file.path(this_script_dir(), "..", "lib")
source(file.path(lib_dir, "io_helpers.R"))
source(file.path(lib_dir, "plot_theme.R"))
source(file.path(lib_dir, "style_io.R"))

suppressMessages({
  library(phyloseq)
  library(ggplot2)
  library(patchwork)
  library(jsonlite)
})

args <- parse_cli_args(defaults = list(seed = "123"))

if (is.null(args$group_var) || args$group_var == "") {
  stop("--group_var is required")
}

group_var <- args$group_var
seed <- as.integer(args$seed)
style <- read_style_from_path(args$style_json)
bg <- style$background %||% "gray90"
font_family <- style$font_family %||% "serif"
font_scale <- style$font_scale %||% 1.0
hide_x_axis <- isTRUE(style$hide_x_axis)
hide_y_axis <- isTRUE(style$hide_y_axis)

log_line("[alpha_diversity] reading cached phyloseq object from %s", args$phyloseq_rds)
ps <- readRDS(args$phyloseq_rds)
log_line("[alpha_diversity] phyloseq object: %d taxa x %d samples", ntaxa(ps), nsamples(ps))

if (!(group_var %in% colnames(sample_data(ps)))) {
  stop(sprintf("group_var '%s' is not a column in the metadata table. Available columns: %s",
               group_var, paste(colnames(sample_data(ps)), collapse = ", ")))
}

ps <- drop_unusable_samples(ps, group_var, "alpha_diversity")

# phyloseq's rarefy_even_depth fails on a single-taxon object with
# "attempt to set 'rownames' on an object with no dimensions": R drops
# dimensions when subsetting a 1-row matrix and phyloseq doesn't guard
# against it. Diversity metrics are meaningless with one taxon anyway, so
# stop here with a clear message rather than surfacing that error.
if (ntaxa(ps) < 2) {
  stop(sprintf("This dataset has only %d taxon -- too few for a meaningful diversity calculation (and phyloseq's own rarefaction crashes outright on exactly one).", ntaxa(ps)))
}

set.seed(seed)
min_reads <- min(sample_sums(ps))
ps_rar <- rarefy_even_depth(ps, sample.size = min_reads, replace = FALSE, rngseed = seed, verbose = FALSE)
log_line("[alpha_diversity] rarefied to %d reads/sample (%d taxa survived)", min_reads, ntaxa(ps_rar))

# Chao1 and ACE extrapolate unseen richness from the taxa seen once or twice
# (singletons/doubletons), so they are only meaningful on unfiltered counts --
# phyloseq's estimate_richness documentation says as much. Tables that arrive
# already filtered have none: Emu drops taxa below 10 reads in samples with
# more than 1,000 mapped reads (PRISM Nanopore), and DADA2 does not output
# singletons. On such input both estimators collapse to the observed richness
# (in the 2026-11 PRISM demonstration Chao1 equalled Observed, same p-value),
# so they are left out instead of shown as two extra, uninformative panels.
# Checked on the unrarefied counts: rarefying can create singletons by
# subsampling alone, which says nothing about the community.
counts_raw <- as(otu_table(ps), "matrix")
has_singletons <- any(counts_raw == 1)
richness_note <- NULL
if (has_singletons) {
  measures <- c("Observed", "Chao1", "ACE", "Shannon", "Simpson")
} else {
  measures <- c("Observed", "Shannon", "Simpson")
  richness_note <- sprintf(paste0(
    "Chao1 and ACE not computed: the input has no singletons (smallest non-zero count: %s), ",
    "so it was filtered upstream (e.g. Emu or DADA2) and both estimators would equal the observed richness."),
    format(min(counts_raw[counts_raw > 0])))
  log_line("[alpha_diversity] %s", richness_note)
}
alpha_tab <- estimate_richness(ps_rar, measures = measures)
alpha_tab$Pielou <- alpha_tab$Shannon / log(alpha_tab$Observed)
alpha_tab <- alpha_tab[, !grepl("se$", colnames(alpha_tab))]

meta <- data.frame(sample_data(ps_rar))
alpha_final <- cbind(meta, alpha_tab)
alpha_final$SampleID <- rownames(alpha_final)

metrics <- list(
  Observed = "Observed Richness",
  Chao1 = "Chao1",
  ACE = "ACE",
  Shannon = "Shannon Index",
  Simpson = "Simpson Index (1-D)",
  Pielou = "Pielou's Evenness (J)"
)
if (!has_singletons) metrics <- metrics[setdiff(names(metrics), c("Chao1", "ACE"))]

# A Kruskal-Wallis test needs at least 2 groups with at least 1 observation
# each and some variation -- degenerate with e.g. 1 sample/group, so this is
# reported as NA (via format_p_value, same NA-safe handling as beta_diversity's
# PERMANOVA) instead of letting kruskal.test error the whole script out.
run_kruskal <- function(metric) {
  tryCatch({
    formula_stats <- as.formula(paste(metric, "~", group_var))
    kruskal.test(formula_stats, data = alpha_final)$p.value
  }, error = function(e) NA_real_)
}

palette <- resolve_palette(alpha_final[[group_var]], style)

plot_metric <- function(metric, title_text) {
  p_value <- run_kruskal(metric)
  title <- paste0(title_text, " (", format_p_value(p_value), ")")
  p <- ggplot(alpha_final, aes(x =.data[[group_var]], y =.data[[metric]], fill =.data[[group_var]])) +
    geom_boxplot(color = "black", outlier.shape = NA, alpha = 0.8) +
    geom_jitter(width = 0.2, size = 2.5, shape = 21, fill = "red", color = "black", stroke = 0.3) +
    scale_fill_manual(values = palette) +
    labs(x = NULL, y = NULL) +
    base_theme(bg = bg, font_family = font_family, font_scale = font_scale, style = style) +
    theme(
      axis.text.x = element_text(angle = 45, hjust = 1, size = 11),
      legend.position = "none"
    )
  p <- apply_axis_visibility(p, hide_x_axis, hide_y_axis)
  list(plot = with_title_bar(p, title, size = 6, title_height = 0.15, font_family = font_family), p_value = p_value, plot_width_in = 16)
}

panels <- lapply(names(metrics), function(m) plot_metric(m, metrics[[m]]))
names(panels) <- names(metrics)

dir.create(args$out_dir, recursive = TRUE, showWarnings = FALSE)

metric_results <- lapply(names(metrics), function(m) {
  list(metric = m, label = metrics[[m]], kruskal_p_value = panels[[m]]$p_value)
})

samples <- lapply(seq_len(nrow(alpha_final)), function(i) {
  row <- as.list(alpha_final[i, c("SampleID", group_var, names(metrics))])
  names(row)[2] <- "group"
  row
})

write_json(
  list(
    analysis_id = "alpha_diversity",
    group_var = group_var,
    rarefied_depth = min_reads,
    test = "Kruskal-Wallis",
    richness_estimators_omitted = !has_singletons,
    note = richness_note,
    metrics = metric_results,
    samples = samples
  ),
  file.path(args$out_dir, "data.json"),
  auto_unbox = TRUE, pretty = TRUE, na = "null"
)

effective_style <- default_style_for_groups(alpha_final[[group_var]], legend_position = "none", show_labels = FALSE,
                                             background = bg, font_family = font_family, palette = palette)
write_style_json(effective_style, file.path(args$out_dir, "default_style.json"))

saveRDS(list(ps_rar = ps_rar, alpha_table = alpha_final), file.path(args$out_dir, "alpha_diversity.rds"))

if (has_singletons) {
  final_plot <- (panels$Observed$plot | panels$Chao1$plot | panels$ACE$plot) /
    (panels$Shannon$plot | panels$Simpson$plot | panels$Pielou$plot)
  plot_w <- 16
} else {
  final_plot <- (panels$Observed$plot | panels$Shannon$plot) /
    (panels$Simpson$plot | panels$Pielou$plot)
  plot_w <- 11
}
ggsave(file.path(args$out_dir, "preview.png"), plot = final_plot,
       width = plot_w, height = 10, units = "in", dpi = 150, bg = "white")
saveRDS(list(plot = final_plot, width = plot_w, height = 10),
        file.path(args$out_dir, "plot_final.rds"))

log_line("[alpha_diversity] wrote data.json, default_style.json, alpha_diversity.rds, preview.png")
