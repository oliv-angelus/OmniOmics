#!/usr/bin/env python3
"""Checks that the run report describes what a run executed, not what it configured.

Reviewer item (2026-12): the Methods paragraph of a Nanopore-only PRISM run said
"we used" fastp, Cutadapt for short reads and DADA2 for Illumina and PacBio,
because the report listed every tool active in config.yaml. The report now
reads the run's event log (logs/omniomics_events.jsonl) and names only tools
with a rule that started and finished in this run.

Builds fake PRISM runs -- Nanopore, Illumina, PacBio HiFi, and a Nanopore
re-run whose Emu outputs were already present -- and compares the report with
the event log of each. No Snakemake, no data: just samples.tsv, config.yaml and
the event log.

    .venv/bin/python3 scripts/check_run_report_execution.py
"""
import json
import os
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "backend"))

import yaml  # noqa: E402

import pipelines  # noqa: E402
import run_report  # noqa: E402

PID = "prism"

CASES = {
    # name: (read_type, platform, rules that ran, tools expected in "we used",
    #        tools that must not appear in "we used", tools expected as not run)
    "nanopore": ("long", "ont",
                 ["nanoplot_raw", "nanoplot_clean", "filtlong", "cutadapt_trim", "vsearch_cluster",
                  "vsearch_chimera", "emu_classify", "join_emu", "dada2_illumina"],
                 ["NanoPlot", "Filtlong", "Cutadapt", "VSEARCH", "Emu"],
                 ["fastp", "DADA2"], []),
    "nanopore_reused_emu": ("long", "ont",
                            ["nanoplot_raw", "nanoplot_clean", "filtlong", "cutadapt_trim",
                             "vsearch_cluster", "vsearch_chimera"],
                            ["NanoPlot", "Filtlong"], ["Emu", "fastp", "DADA2"], ["Emu"]),
    "illumina": ("short", None,
                 ["fastp", "cutadapt_trim_short", "dada2_illumina"],
                 ["fastp", "Cutadapt", "DADA2"], ["Emu", "NanoPlot", "Filtlong"], []),
    "pacbio": ("long", "pacbio_hifi",
               ["filtlong", "cutadapt_trim", "vsearch_cluster", "vsearch_chimera", "dada2_pacbio", "picrust2"],
               ["DADA2", "PICRUSt2"], ["Emu", "fastp"], []),
}


def make_run(tmp: str, read_type: str, platform: str | None, rules: list) -> tuple[dict, str]:
    out = os.path.join(tmp, "out")
    os.makedirs(os.path.join(out, "logs"))
    samples = os.path.join(tmp, "samples.tsv")
    with open(samples, "w") as f:
        f.write("sample\tread_type\tfq1\tfq2\tfq_long\n")
        for i in range(2):
            f.write(f"S{i}\t{read_type}\ta\tb\tc\n")
    manifest = pipelines.get_pipeline(PID)
    config = {"active_tools": list(manifest["tools"]), "params": {}, "databases": {},
              "samples": samples}
    if platform:
        config["long_read_platform"] = {"id": platform}
    config_path = os.path.join(tmp, "config.yaml")
    with open(config_path, "w") as f:
        yaml.safe_dump(config, f)
    with open(os.path.join(out, run_report.EVENT_LOG), "w") as f:
        for jobid, rule in enumerate(rules):
            f.write(json.dumps({"type": "job_start", "jobid": jobid, "rule": rule}) + "\n")
            f.write(json.dumps({"type": "job_done", "jobid": jobid}) + "\n")
        # A job that started but failed must not count as run.
        f.write(json.dumps({"type": "job_start", "jobid": 999, "rule": "picrust2"}) + "\n")
    run = {"id": "0" * 12, "name": "check", "status": "done", "exit_code": 0, "output_dir": out}
    return run, config_path


def main() -> int:
    problems = 0
    for name, (read_type, platform, rules, used, not_used, not_run) in CASES.items():
        with tempfile.TemporaryDirectory() as tmp:
            run, config_path = make_run(tmp, read_type, platform, rules)
            data = run_report.generate_report_data(PID, run, config_path)
            text = run_report.generate_report(PID, run, config_path)
        used_text = " ".join(p for p in data["methods"] if p.startswith("For "))
        bad = []
        bad += [f"missing {t!r}" for t in used if t not in used_text]
        bad += [f"wrongly lists {t!r}" for t in not_used if t in used_text]
        listed_not_run = {t["name"] for t in data["tools"] if t["status"] == "not_run"}
        bad += [f"{t!r} not marked not-run" for t in not_run
                if not any(t in n for n in listed_not_run)]
        for t in data["tools"]:
            if t["status"] == "ran" and t["version"] in ("-", "", None):
                bad.append(f"{t['name']} ran but has no version")
        if "In this run" not in text:
            bad.append("text report has no 'In this run' column")
        if bad:
            problems += len(bad)
            print(f"  FAIL {name}: " + "; ".join(bad))
            print("       methods: " + " | ".join(data["methods"]))
        else:
            print(f"  ok   {name}: {used_text}")

    # No event log at all: the report must say so instead of implying execution.
    with tempfile.TemporaryDirectory() as tmp:
        run, config_path = make_run(tmp, "long", "ont", [])
        os.unlink(os.path.join(run["output_dir"], run_report.EVENT_LOG))
        data = run_report.generate_report_data(PID, run, config_path)
    if not any("no execution log" in p for p in data["methods"]):
        problems += 1
        print("  FAIL no-log: the report does not say the execution was not recorded")
    else:
        print("  ok   no-log: execution marked as not recorded")

    print("\nFAIL" if problems else "\nOK")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
