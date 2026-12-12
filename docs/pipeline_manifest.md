# Pipeline manifest (`pipelines/<id>/pipeline.yaml`)

Every pipeline is a directory under `pipelines/` with a Snakemake workflow and a
manifest, `pipeline.yaml`. The backend scans `pipelines/*/pipeline.yaml` at
startup; the Launch screen, the configuration writer, the run report and the
command line all read the manifest. The five manifests in this repository are
the working examples of every field below.

The file is written as JSON, which is valid YAML, and is parsed with PyYAML.
Text shown to the user is `{"en": "...", "pt": "..."}`; a plain string is shown
in both languages.

## What a manifest is enough for, and what still needs application code

A new pipeline needs **no application code** when its inputs fit the sample
layouts the configuration engine already builds (one folder per sample under a
short-read and/or long-read folder, an optional reference folder or reference
FASTA, an optional earlier run) and its parameters fit the flag types below.
Discovery, the Launch screen, tool selection and dependencies, database
management, the configuration file, run submission and the run report then
come from the manifest alone.

Application code is still needed for:

- **a new input type or sample-sheet layout** (for example samples that are not
  one folder each): `backend/config_engine.py`, `build_samples()`;
- **a new output structure in the Plots tab**: a probe in
  `backend/plots_detect.py`, a loader in `plots/scripts/` and the analyses that
  read it (`plots/manifest.yaml`);
- **a configuration block that is not a tool flag** (the long-read platform and
  the amplicon primer presets are of this kind): `backend/config_engine.py`.

## Top level

| Field | Meaning |
|---|---|
| `id`, `name`, `description`, `icon` | Identity shown in the Hub. |
| `category`, `tags` | Omics domain and filters in the Hub. |
| `snakefile` | Workflow entry point, relative to the pipeline directory. |
| `categories` | Ordered stage names; tools are grouped and listed in this order, and the Methods paragraph follows it. |
| `sample_sheet` | `columns` of `samples.tsv`; `read_type_values`; `input_dirs` (below); optional `assembler_for_read_type`. |
| `tools` | Tools keyed by id (below). |
| `databases` | Reference databases keyed by id (below). |
| `defaults` | Default parameter string per tool id. |
| `default_threads`, `rule_resources` | Threads and per-rule resources written to the configuration. |
| `long_read_platforms`, `default_long_read_platform` | Optional: platform presets (ONT, PacBio HiFi) passed to the rules as `config["long_read_platform"]`. |
| `amplicon_presets`, `default_amplicon_preset` | Optional (PRISM): primer/marker presets passed as `config["amplicon_preset"]`. |
| `special_overrides` | Small named exceptions (RAM targets, which tools are binners). |

### `sample_sheet.input_dirs[]`

`key` (one of `short_reads_dir`, `long_reads_dir`, `reference_dir`,
`reference_genome`, `magma_run_dir`), `label`, and optionally `kind`,
`config_key` and `toggle`.

## Tools

| Field | Meaning |
|---|---|
| `name`, `description`, `category` | Shown in the Tools tab; `category` must be one of `categories`. |
| `citation` | List of `{text, doi}`; goes to the run report. |
| `read_type` | `short`, `long`, `hybrid` or `all`. The run report names a tool only if the run has samples of that type. |
| `platforms` | Optional: long-read platforms the tool applies to. |
| `rule_names` | Snakemake rules of the tool. Turning the tool off passes them to `--omit-from`; the run report counts the tool as run when one of them finished in the run. |
| `version_rules` | Optional: rules whose conda environment gives the version, when it differs from `rule_names`. |
| `requires` | Dependency groups: `[{"tools": [...], "min": n}]`, all groups must hold. |
| `active_by_default` | Optional; tools are on by default otherwise. |
| `flags` | Parameters: `flag`, `type`, `default`, `enabled`, `description`, optional `min`, `max`, `choices`. |

## Databases

| Field | Meaning |
|---|---|
| `name`, `description`, `citation`, `citation_by_option` | Shown in the Databases screen and cited in the run report. |
| `setting_key` | Key in the user's settings where the path is stored. |
| `config_key` | Key under `databases:` in `config.yaml` (may differ from the database id; `null` if the rule does not read a path). |
| `used_by` | Optional: tools that read the database, so the run report lists it only when one of them ran. Each entry is a tool id, or `{"tool": id, "when": [conditions]}`; a condition is `{"flag", "in"}` or `{"flag", "not_in"}` on the value of that tool's flag (its default when unset), with an optional `override` (dotted config path, e.g. `amplicon_preset.gene`) that takes precedence when set. Without `used_by`, the report matches the database id against the ids of the tools that ran. |
| `size_gb`, `detect_files`, `detect_dirs` | Disk size and the files that identify an existing copy. |
| `download_options[]` | `id`, `label`, `description`, `size_gb`, `url`, and how to unpack it: `extract`, `gunzip`, `filename`, `extra_files`, `post_cmd`. The option a database was downloaded with is recorded, so the run report cites the release actually used. |
