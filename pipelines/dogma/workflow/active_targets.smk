# Requests the final outputs of active tools only.
#
# Identical copy in every pipeline (pipelines/*/workflow/active_targets.smk);
# scripts/check_config_paths.py checks that the copies match.
#
# Turning a tool off passes its rules to --omit-from, which keeps them from
# running -- but Snakemake 9.26.0 collects the conda environments of every
# job in the DAG *before* it applies --omit-from (dag.py: update_conda_envs
# runs before delete_omitfrom_jobs). Since rule all requested every tool's
# outputs, every switched-off tool still had its environment built, on every
# run: PICRUSt2's, several GB, in a Nanopore PRISM run (2026-12-11), and the
# same for any tool turned off in any pipeline. Filtering rule all keeps those
# jobs out of the DAG altogether.
#
# A target is dropped when every rule that can produce it belongs to a tool
# that is off (tool -> rules from the manifest's rule_names). Targets of
# helper rules that belong to no tool are kept. A config with no active_tools
# (a manual headless run) keeps every target, as before.
import json as _at_json
import os as _at_os


def _at_flatten(items):
    for item in items:
        if isinstance(item, (list, tuple)):
            yield from _at_flatten(item)
        elif item:
            yield item


def active_targets(targets):
    targets = list(_at_flatten(targets))
    active = set(config.get("active_tools") or [])
    if not active:
        return targets
    with open(_at_os.path.join(workflow.basedir, "pipeline.yaml")) as f:
        tools = _at_json.load(f).get("tools", {})
    on_rules, off_rules = set(), set()
    for tid, tool in tools.items():
        (on_rules if tid in active else off_rules).update(tool.get("rule_names") or [])
    off_rules -= on_rules
    producers = [r for r in workflow.rules if r.name != "all"]
    kept = []
    for target in targets:
        made_by = {r.name for r in producers if r.is_producer(target)}
        if made_by and made_by <= off_rules:
            continue
        kept.append(target)
    return kept
