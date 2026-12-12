#!/usr/bin/env python3
"""Checks the configuration the app writes, for all five pipelines.

Reviewer items 9 and 19 (2026-12): the validation runs used hand-written
configurations, so they did not test the application's configuration writer,
and a hand-written config that left gtdbtk out of active_tools changed what
MAGMA's catalog read. This check covers the writer instead of re-running the
validation:

1. Same configuration from the Launch screen and from the command line.
   For each pipeline, fake read folders are laid out, the GUI path is
   followed (samples/generate + config/generate, as launch_screen.dart calls
   them), the GUI's "export run file" is written, and `omniomics run`'s
   prepare() turns that run file into a configuration again. samples.tsv and
   config.yaml must match, apart from the output folder they live in.
2. The workflow accepts it: `snakemake -n` builds the job graph from the
   GUI-written configuration (needs the `snakemake` conda environment).
3. The two validation incidents stay fixed:
   - MAGMA's MAG catalog never reads a GTDB-Tk summary that is not this
     run's input (a stale summary in the folder is ignored);
   - VIBRANT finishing with exit status 0 but an error in its own log fails
     the job (MAGMA and SIGMA rules).

    .venv/bin/python3 scripts/check_config_paths.py [--no-dryrun]
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "backend"))

import yaml  # noqa: E402

import cli  # noqa: E402
import config_engine  # noqa: E402
import pipelines  # noqa: E402
import run_engine  # noqa: E402

SNAKEMAKE = os.path.expanduser("~/miniforge3/envs/snakemake/bin/snakemake")
FASTQ = "@r1\nACGT\n+\nIIII\n"
problems = 0


def report(ok: bool, what: str):
    global problems
    print(("  ok   " if ok else "  FAIL ") + what)
    if not ok:
        problems += 1


def write(path: str, text: str = FASTQ):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def lay_out_inputs(pid: str, tmp: str) -> dict:
    """Fake inputs for every input folder the manifest declares."""
    inputs = {}
    for spec in pipelines.get_pipeline(pid).get("sample_sheet", {}).get("input_dirs", []):
        key = spec["key"]
        if key == "short_reads_dir":
            for s in ("S1", "S2"):
                write(os.path.join(tmp, "short", s, f"{s}_R1.fastq.gz"))
                write(os.path.join(tmp, "short", s, f"{s}_R2.fastq.gz"))
            inputs[key] = os.path.join(tmp, "short")
        elif key == "long_reads_dir":
            # PRISM takes short or long samples, not both for one sample.
            for s in (("S3", "S4") if pid == "prism" else ("S2", "S3")):
                write(os.path.join(tmp, "long", s, f"{s}.fastq.gz"))
            inputs[key] = os.path.join(tmp, "long")
        elif key == "reference_genome":
            write(os.path.join(tmp, "ref", "genome.fasta"), ">chr\nACGT\n")
            inputs[key] = os.path.join(tmp, "ref", "genome.fasta")
    return inputs


def fake_databases(pid: str, tmp: str) -> dict:
    """A stand-in for every database, built from the files the manifest uses
    to recognise it (detect_files / detect_dirs), so the job graph can be
    built as it would be with the databases installed."""
    paths = {}
    for key, db in (pipelines.get_pipeline(pid).get("databases") or {}).items():
        if not db.get("setting_key"):
            continue
        root = os.path.join(tmp, "db", key)
        os.makedirs(root, exist_ok=True)
        for pat in db.get("detect_files") or []:
            write(os.path.join(root, pat.replace("**/", "").replace("*", "x")), "x\n")
        for pat in db.get("detect_dirs") or []:
            os.makedirs(os.path.join(root, pat.replace("**/", "").replace("*", "x")), exist_ok=True)
        paths[db["setting_key"]] = root
    return paths


def gui_payload(pid: str, out: str, inputs: dict) -> dict:
    manifest = pipelines.get_pipeline(pid)
    active, _ = run_engine.settle(pid, run_engine.default_active_tools(pid), {})
    data = {"output_dir": out, **inputs, "active_tools": sorted(active), "tool_flags": {},
            "ram_gb": 0, "thread_overrides": {}}
    if manifest.get("default_long_read_platform"):
        data["long_read_platform"] = manifest["default_long_read_platform"]
    if manifest.get("default_amplicon_preset"):
        data["amplicon_preset"] = manifest["default_amplicon_preset"]
    return data


def gui_config(pid: str, data: dict) -> tuple[str, dict]:
    """What /samples/generate + /config/generate do for the Launch screen."""
    out = data["output_dir"]
    os.makedirs(os.path.join(out, "config"), exist_ok=True)
    rows = config_engine.build_samples(pid, data)
    columns = pipelines.get_pipeline(pid).get("sample_sheet", {}).get("columns")
    tsv = os.path.join(out, "config", "samples.tsv")
    config_engine._write_tsv(rows, tsv, columns)
    cfg = config_engine.generate_config(pid, {**data, "tsv_path": tsv})
    return cfg["path"], cfg["data"]


def normalise(text: str, out: str) -> str:
    return text.replace(out, "<OUT>")


def check_pipeline(pid: str, dryrun: bool):
    with tempfile.TemporaryDirectory(prefix=f"omniomics_cfg_{pid}_") as tmp:
        inputs = lay_out_inputs(pid, tmp)
        gui_out = os.path.join(tmp, "gui_run")
        data = gui_payload(pid, gui_out, inputs)
        data.update(fake_databases(pid, tmp))
        gui_path, gui_cfg = gui_config(pid, data)

        # The GUI's "export run file", then `omniomics run` preparing it elsewhere.
        cli_out = os.path.join(tmp, "cli_run")
        run_file = cli.run_file_from_gui(pid, data)
        with open(run_file) as f:
            run = yaml.safe_load(f)
        run["output_dir"] = cli_out
        prep = cli.prepare(run, quiet=True)

        with open(gui_path) as f:
            a = normalise(f.read(), gui_out)
        with open(prep["config_path"]) as f:
            b = normalise(f.read(), cli_out)
        same = a == b
        if not same:
            import difflib
            diff = "\n".join(list(difflib.unified_diff(a.splitlines(), b.splitlines(), "gui", "cli", lineterm=""))[:20])
            print(diff)
        report(same, f"{pid}: config.yaml from the Launch screen == from the command line")
        with open(os.path.join(gui_out, "config", "samples.tsv")) as f:
            ta = normalise(f.read(), gui_out)
        with open(os.path.join(cli_out, "config", "samples.tsv")) as f:
            tb = normalise(f.read(), cli_out)
        report(ta == tb and ta.count("\n") >= 2, f"{pid}: samples.tsv identical ({ta.count(chr(10)) - 1} samples)")
        report(set(gui_cfg.get("active_tools") or []) == set(data["active_tools"]),
               f"{pid}: active_tools holds the full selection ({len(gui_cfg.get('active_tools') or [])} tools)")

        if dryrun and os.path.isfile(SNAKEMAKE):
            cmd = [SNAKEMAKE, "-n", "--quiet", "rules", f"--configfile={gui_path}", f"--directory={gui_out}",
                   "--cores", "1"]
            omit = run_engine.omit_from_rules(pid, set(data["active_tools"]), {})
            if omit:
                cmd += ["--omit-from", *omit]
            res = subprocess.run(cmd, cwd=pipelines.pipeline_dir(pid), capture_output=True, text=True, timeout=600)
            ok = res.returncode == 0
            if not ok:
                print("\n".join((res.stdout + res.stderr).strip().splitlines()[-15:]))
            report(ok, f"{pid}: snakemake -n builds the job graph from the GUI-written config")


def check_gtdbtk_catalog():
    script = os.path.join(ROOT, "pipelines", "magma", "workflow", "scripts", "final_mag_catalog.py")
    with tempfile.TemporaryDirectory() as tmp:
        res = os.path.join(tmp, "results")
        write(os.path.join(res, "07_DEREP", "drep_out", "dereplicated_genomes", "S1_bin.1.fa"), ">c\nACGT\n")
        write(os.path.join(res, "08_MAG_TAXONOMY", "gtdbtk", "gtdbtk.bac120.summary.tsv"),
              "user_genome\tclassification\nS1_bin.1\td__Bacteria;p__STALE\n")
        out = os.path.join(tmp, "catalog.tsv")
        subprocess.run([sys.executable, script, "--results-dir", res, "--out", out], capture_output=True)
        with open(out) as f:
            text = f.read()
        report("STALE" not in text and "not_run" in text,
               "MAGMA catalog ignores a GTDB-Tk summary that is not this run's input")
    smk = open(os.path.join(ROOT, "pipelines", "magma", "workflow", "rules", "07_annotation_mobilome.smk")).read()
    report("{params.gtdbtk_arg}" in smk and "_gtdbtk_dir_if_active" in smk,
           "MAGMA catalog rule passes GTDB-Tk's output as its own input")


def check_vibrant_guard():
    for rel in ("magma/workflow/rules/07_annotation_mobilome.smk", "sigma/workflow/rules/10_viral.smk"):
        smk = open(os.path.join(ROOT, "pipelines", rel)).read()
        m = re.search(r'(if grep -qs "VIBRANT error" .*?\n\s*fi)', smk, re.S)
        if not m:
            report(False, f"{rel}: VIBRANT exit-0 guard not found")
            continue
        with tempfile.TemporaryDirectory() as tmp:
            outdir = os.path.join(tmp, "vibrant")
            write(os.path.join(outdir, "VIBRANT_log_run_x.log"),
                  "VIBRANT error: could not identify KEGG HMM files in database directory\n")
            snippet = m.group(1).replace("{output.outdir}", outdir).replace("{log}", os.path.join(tmp, "job.log"))
            failed = subprocess.run(["bash", "-c", snippet]).returncode != 0
            write(os.path.join(outdir, "VIBRANT_log_run_x.log"), "VIBRANT finished\n")
            passed = subprocess.run(["bash", "-c", snippet]).returncode == 0
        report(failed and passed, f"{rel}: VIBRANT 'exit 0 with an error' fails the job; a clean log does not")


def main() -> int:
    dryrun = "--no-dryrun" not in sys.argv
    print("Configuration written by the app (Launch screen vs command line):")
    for p in sorted(pipelines.list_pipelines(), key=lambda p: p["id"]):
        check_pipeline(p["id"], dryrun)
    print("Validation incidents:")
    check_gtdbtk_catalog()
    check_vibrant_guard()
    print("\nFAIL: %d problem(s)" % problems if problems else "\nOK")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
