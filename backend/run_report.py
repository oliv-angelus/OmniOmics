"""
Builds run_report.txt at the end of every run: run metadata, an auto-drafted
Methods paragraph (grouped by tool category, meant to be pasted into a
manuscript and lightly edited -- not final polished prose), a detailed
per-tool parameters/versions table, a reference-databases section with
fingerprints for reproducibility, and a numbered REFERENCES list (DOIs) for
every tool and reference database actually used -- citing the exact database
*version/build* the user configured where that affects which paper applies
(e.g. GUNC's proGenomes vs GTDB options), not just a generic default.

Always written in English regardless of the app's UI language, since that's
what a manuscript Methods section needs almost universally.
"""
import datetime
import json
import os
import re
import time

import yaml

import tool_versions
from pipelines import get_pipeline
from databases_engine import get_or_compute_checksum, get_download_choice

_RULE = "-" * 80


def _fmt_time(ts: float | None) -> str:
    if not ts:
        return "-"
    return datetime.datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M:%S")


def _flags_string(params_entry) -> str:
    if isinstance(params_entry, dict):
        return " ".join(f"{k}={v}" for k, v in params_entry.items())
    return (params_entry or "").strip()


def _flag_value(params_str: str, flag: str, default) -> str:
    """Value given to `flag` in a tool's params string, else `default`.
    Same parsing as the workflows' own _flag_value (PRISM 04_denoise_classify)."""
    m = re.search(rf"{re.escape(flag)}\s+(\S+)", params_str or "")
    return m.group(1) if m else str(default or "")


def _join_natural(items: list) -> str:
    if not items:
        return ""
    if len(items) == 1:
        return items[0]
    if len(items) == 2:
        return items[0] + " and " + items[1]
    return ", ".join(items[:-1]) + ", and " + items[-1]


class ReferenceCollector:
    """Accumulates citations in encounter order, deduped.

    Two tools can share a paper (jgi_summarize and metabat2 both cite MetaBAT2),
    and a database's citation is sometimes its tool's, so the same entry would
    otherwise appear several times in one numbered list. Deduping on the DOI --
    falling back to the text where a citation has none, e.g. a GitHub-only tool
    -- keeps one entry per real reference.

    Shared with /api/about, which builds the same index across every pipeline
    rather than one run's active tools, so the two cannot disagree about what
    counts as the same reference.
    """

    def __init__(self, seed: list | None = None):
        self.entries: list = []
        self._seen: set = set()
        for citation in seed or []:
            self.add(citation)

    def add(self, citation: dict) -> bool:
        key = citation.get("doi") or citation.get("text")
        if not key or key in self._seen:
            return False
        self._seen.add(key)
        self.entries.append(citation)
        return True

    def add_all(self, citations) -> None:
        for citation in citations or []:
            self.add(citation)


SNAKEMAKE_CITATION = {
    "text": "Mölder F, Jablonski KP, Letcher B, et al. Sustainable data analysis with "
            "Snakemake. F1000Research. 2021;10:33.",
    "doi": "10.12688/f1000research.29032.2",
}


def _option_version_text(opt: dict) -> str | None:
    """What the report prints as a database's version: the option's
    description, which names the release (e.g. "rrnDB v5.6 + NCBI 16S RefSeq
    ... osf.io/56uf7"). The label is a download-button caption ("(~12 MB
    download) ★ Recommended"), so it is only a fallback, with the size and
    the star stripped."""
    def _en(v):
        if isinstance(v, dict):
            return v.get("en") or next(iter(v.values()), None)
        return v
    desc = _en(opt.get("description"))
    if desc:
        return desc.strip()
    label = _en(opt.get("label")) or ""
    label = re.sub(r"\s*★.*$", "", label)
    label = re.sub(r"\s*\((?:~|≈)?[\d.,]+\s*[KMGT]?B[^)]*\)", "", label)
    return label.strip() or None


def _ran_on_this_input(tool: dict, config: dict) -> bool:
    """Whether an active tool actually had data to work on in this run.

    A pipeline that accepts several kinds of input keeps every path's tools
    active and lets the rules skip the paths with no data (PRISM's short-read
    tools on a long-read run, DADA2-PacBio on an ONT run). Listing those in
    the Methods would describe steps that never processed a read. A tool is
    left out when its manifest read_type has no matching sample in
    samples.tsv, or when it declares `platforms` and the run's long-read
    platform is not among them. Missing information keeps the tool listed.
    """
    read_type = tool.get("read_type")
    samples_path = config.get("samples")
    if read_type in ("short", "long") and samples_path:
        try:
            with open(samples_path) as f:
                header = f.readline().rstrip("\n").split("\t")
                col = header.index("read_type")
                present = {line.rstrip("\n").split("\t")[col] for line in f if line.strip()}
        except (OSError, ValueError, IndexError):
            present = None
        if present is not None and read_type not in present and "hybrid" not in present:
            return False
    platforms = tool.get("platforms")
    platform = (config.get("long_read_platform") or {}).get("id")
    if platforms and platform and platform not in platforms:
        return False
    return True


EVENT_LOG = os.path.join("logs", "omniomics_events.jsonl")

STATUS_LABEL = {"ran": "ran", "not_run": "not run", "not_recorded": "not recorded"}


def _rules_run(output_dir: str | None) -> set | None:
    """Rules with at least one job that started *and* finished in this run.

    Read from the run's own event log (written by main._emit next to the
    results), not from the configuration: a rule that is active in the
    config may still not run, because its outputs were already up to date in
    this output folder from an earlier run, or because --omit-from cut it out
    of the DAG. Only the event log knows which jobs this run executed.
    Returns None when there is no event log (runs started outside the app),
    so the caller can say the execution was not recorded instead of guessing.
    """
    if not output_dir:
        return None
    path = os.path.join(output_dir, EVENT_LOG)
    if not os.path.isfile(path):
        return None
    started: dict = {}
    finished: set = set()
    try:
        with open(path) as f:
            for line in f:
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                kind = ev.get("type")
                if kind == "job_start" and ev.get("rule"):
                    started[ev.get("jobid")] = ev["rule"]
                elif kind == "job_done":
                    finished.add(ev.get("jobid"))
    except OSError:
        return None
    return {rule for jobid, rule in started.items() if jobid in finished}


def _tool_rules(tool: dict) -> set:
    return set(tool.get("rule_names") or []) | set(tool.get("version_rules") or [])


def generate_report_data(pid: str, run: dict, config_path: str) -> dict:
    """Everything the report says, as data.

    Split out from generate_report so the same figures can be rendered as the
    run_report.txt on disk *and* served to the Results tab, which shows them as
    copyable panels. The alternative was having the interface re-parse
    space-aligned columns out of the text file, which would break the first time
    a tool name got longer than the column it sized itself to.
    """
    manifest = get_pipeline(pid)
    tools = manifest.get("tools", {})
    categories_order = manifest.get("categories", [])
    databases_manifest = manifest.get("databases", {})

    try:
        with open(config_path) as f:
            config = yaml.safe_load(f) or {}
    except (OSError, yaml.YAMLError):
        config = {}

    active_tools = [t for t in config.get("active_tools", []) if t in tools
                    and _ran_on_this_input(tools[t], config)]

    # Which of those actually executed in this run. With an event log, the
    # Methods sentence names only tools that ran; applicable tools whose
    # results were already in the folder (or that --omit-from excluded) are
    # listed apart, so a reused or skipped step is never described as run.
    rules_run = _rules_run(run.get("output_dir"))
    if rules_run is None:
        status = {tid: "not_recorded" for tid in active_tools}
    else:
        status = {tid: ("ran" if _tool_rules(tools[tid]) & rules_run else "not_run")
                  for tid in active_tools}
    ran_tools = [t for t in active_tools if status[t] != "not_run"]
    not_run_tools = [t for t in active_tools if status[t] == "not_run"]
    params = config.get("params", {})
    databases_block = config.get("databases", {})

    by_category: dict[str, list[str]] = {}
    for tid in ran_tools:
        cat = tools[tid].get("category", "Other")
        by_category.setdefault(cat, []).append(tid)

    # ---- Methods paragraph (draft) --------------------------------------
    methods_paragraphs = []
    detail_rows = []  # (tool name, version, category, parameters, status)
    # Citations for every active tool that has one, deduped and in the same
    # category/tool order as detail_rows -- e.g. jgi_summarize and metabat2
    # cite the same MetaBAT2 paper, and would otherwise show up twice.
    refs = ReferenceCollector([SNAKEMAKE_CITATION])
    for cat in categories_order:
        tids = by_category.get(cat)
        if not tids:
            continue
        phrases = []
        for tid in tids:
            tool = tools[tid]
            env_paths = tool_versions.tool_env_files(pid, tid, tool.get("version_rules") or tool.get("rule_names", []))
            version = tool_versions.primary_version(tid, env_paths)
            flags = _flags_string(params.get(tid))
            name = tool.get("name", tid)
            version_part = f" v{version}" if version else ""
            phrase = f"{name}{version_part}"
            if flags:
                phrase += f" ({flags})"
            phrases.append(phrase)
            detail_rows.append((name, version or "-", cat, flags or "-", status[tid]))
            refs.add_all(tool.get("citation", []))
        # Lowercase mid-sentence, but keep acronyms ("QC", "MAG", "rRNA").
        cat_text = " ".join(w if any(c.isupper() for c in w[1:]) or w.isupper() else w.lower()
                            for w in cat.split())
        methods_paragraphs.append(f"For {cat_text}, we used {_join_natural(phrases)}.")

    if not_run_tools:
        names = [tools[t].get("name", t) for t in not_run_tools]
        methods_paragraphs.append(
            f"Not executed in this run: {_join_natural(names)}. Their outputs were already "
            "present in this output folder from an earlier run, or the steps were excluded "
            "(--omit-from) or not reached; earlier results are not described above.")
        for tid in not_run_tools:
            tool = tools[tid]
            env_paths = tool_versions.tool_env_files(pid, tid, tool.get("version_rules") or tool.get("rule_names", []))
            version = tool_versions.primary_version(tid, env_paths)
            detail_rows.append((tool.get("name", tid), version or "-", tool.get("category", "Other"),
                                _flags_string(params.get(tid)) or "-", "not_run"))
    if rules_run is None and active_tools:
        methods_paragraphs.append(
            "This run has no execution log, so the tools above are those configured for its "
            "input, not a record of the steps that executed.")
    if not ran_tools:
        methods_paragraphs.append("No tools ran in this run.")

    # ---- Reference databases -----------------------------------------------
    # Only databases read by a tool that ran in this run are listed. A
    # database declares its readers in the manifest (`used_by`, see
    # docs/pipeline_manifest.md), with conditions on the reader's flags where
    # the flags pick the database (PRISM's --gene/--reference_db). Databases
    # without `used_by` fall back to matching their key against the tool ids
    # (e.g. "amrfinder" database <-> "amrfinderplus" tool). config.yaml's
    # databases block carries every database the app knows about, so listing
    # it whole would report databases the run never touched.
    ran_set = set(ran_tools)
    ran_norms = [t.lower().replace("_", "").replace("-", "") for t in ran_tools]

    def _flag_in_effect(tool_id: str, cond: dict) -> str:
        override = cond.get("override")
        if override:
            node = config
            for part in override.split("."):
                node = node.get(part) if isinstance(node, dict) else None
            if node:
                return str(node)
        flag = cond.get("flag", "")
        default = next((f.get("default") for f in tools.get(tool_id, {}).get("flags", [])
                        if f.get("flag") == flag), "")
        return _flag_value(params.get(tool_id, "") or "", flag, default)

    def _db_relevant(db_key: str, info: dict) -> bool:
        used_by = info.get("used_by")
        if used_by is None:
            norm_db = db_key.lower().replace("_", "").replace("-", "")
            return any(norm_db == t or norm_db in t or t in norm_db for t in ran_norms)
        for entry in used_by:
            if isinstance(entry, str):
                entry = {"tool": entry}
            if entry.get("tool") not in ran_set:
                continue
            ok = True
            for cond in entry.get("when", []):
                value = _flag_in_effect(entry["tool"], cond).upper()
                if "in" in cond and value not in [str(v).upper() for v in cond["in"]]:
                    ok = False
                if "not_in" in cond and value in [str(v).upper() for v in cond["not_in"]]:
                    ok = False
            if ok:
                return True
        return False

    # A database can have several download_options (e.g. Kraken2's PlusPF-16
    # vs Standard-8, GUNC's proGenomes vs GTDB variants) that are genuinely
    # different citable resources -- two users running the same tool may have
    # downloaded different ones. get_download_choice recovers exactly which
    # option produced the currently-configured path (recorded at download
    # time; cleared if the path was later set/detected manually), so the
    # report cites the database actually used, not just a generic default.
    db_rows = []
    for key, info in databases_manifest.items():
        if not _db_relevant(key, info):
            continue
        path = databases_block.get(info.get("config_key")) if info.get("config_key") else None
        if not path:
            continue
        checksum = get_or_compute_checksum(path)
        checksum_str = f"{checksum['algo']}:{checksum['value'][:16]}…" if checksum else "not available"

        option_id = get_download_choice(info.get("setting_key", ""))
        option_label = None
        if option_id:
            for opt in info.get("download_options", []):
                if opt["id"] == option_id:
                    option_label = _option_version_text(opt)
                    break

        version_known = option_id is not None
        citations = info.get("citation_by_option", {}).get(option_id) if option_id else None
        if citations is None:
            citations = info.get("citation", [])

        db_rows.append((info.get("name", key), path, checksum_str, option_label, version_known, citations))
        refs.add_all(citations)

    return {
        "pipeline_id": pid,
        "pipeline": manifest.get("name", pid),
        "run": {
            "name": run.get("name", "-"),
            "id": run.get("id", "-"),
            "started": _fmt_time(run.get("started_at")),
            "finished": _fmt_time(run.get("finished_at") or time.time()),
            "status": run.get("status", "-"),
            "exit_code": run.get("exit_code"),
            "cores": run.get("cores"),
            "output_dir": run.get("output_dir", "-"),
        },
        "config_path": config_path,
        "methods": methods_paragraphs,
        "tools": [
            {"name": name, "version": version, "category": category, "parameters": flags, "status": st}
            for name, version, category, flags, st in detail_rows
        ],
        "references": [
            {"n": i, "text": ref["text"], "doi": ref.get("doi")}
            for i, ref in enumerate(refs.entries, start=1)
        ],
        "databases": [
            {
                "name": name,
                "path": path,
                "fingerprint": checksum_str,
                "version": option_label,
                "version_known": version_known,
                "citations": citations,
            }
            for name, path, checksum_str, option_label, version_known, citations in db_rows
        ],
    }


def generate_report(pid: str, run: dict, config_path: str) -> str:
    """The same report as text, for run_report.txt in the run's output folder.

    Always written in English regardless of the app's UI language, since that is
    what a manuscript Methods section needs almost universally.
    """
    data = generate_report_data(pid, run, config_path)
    manifest_name = data["pipeline"]
    r = data["run"]
    methods_paragraphs = data["methods"]
    detail_rows = [(t["name"], t["version"], t["category"], STATUS_LABEL.get(t.get("status"), "-"), t["parameters"])
                   for t in data["tools"]]
    reference_entries = data["references"]
    db_rows = [
        (d["name"], d["path"], d["fingerprint"], d["version"], d["version_known"], d["citations"])
        for d in data["databases"]
    ]

    # ---- Assemble ----------------------------------------------------------
    lines = []
    lines.append("=" * 80)
    lines.append("OmniOmics -- Run Report")
    lines.append("=" * 80)
    lines.append(f"Pipeline:          {manifest_name}")
    lines.append(f"Run name:          {r['name']}")
    lines.append(f"Run id:            {r['id']}")
    lines.append(f"Started:           {r['started']}")
    lines.append(f"Finished:          {r['finished']}")
    lines.append(f"Status:            {r['status']}  (exit code {r['exit_code']})")
    lines.append(f"Cores:             {r['cores'] if r['cores'] is not None else '-'}")
    lines.append(f"Output directory:  {r['output_dir']}")
    lines.append(f"Config file:       {data['config_path']}")
    lines.append("")
    lines.append(_RULE)
    lines.append("METHODS (auto-drafted -- review and edit before submission)")
    lines.append(_RULE)
    lines.append(
        f"Data were processed with the {manifest_name} pipeline, implemented in "
        "OmniOmics and orchestrated with Snakemake (Molder et al. 2021, "
        "https://doi.org/10.12688/f1000research.29032.2)."
    )
    lines.append("")
    for p in methods_paragraphs:
        lines.append(p)
        lines.append("")

    lines.append(_RULE)
    lines.append("TOOLS & PARAMETERS")
    lines.append(_RULE)
    if detail_rows:
        # +2 columns of padding beyond whichever is wider: the data or the
        # header label itself (e.g. "Version" is 7 chars -- wider than most
        # actual version strings -- so sizing off the data alone left the
        # header's own words running into each other with no gap).
        name_w = max([len(r[0]) for r in detail_rows] + [len("Tool")]) + 2
        ver_w = max([len(r[1]) for r in detail_rows] + [len("Version")]) + 2
        cat_w = max([len(r[2]) for r in detail_rows] + [len("Category")]) + 2
        st_w = max([len(r[3]) for r in detail_rows] + [len("In this run")]) + 2
        header = (f"{'Tool'.ljust(name_w)}{'Version'.ljust(ver_w)}{'Category'.ljust(cat_w)}"
                  f"{'In this run'.ljust(st_w)}Parameters")
        lines.append(header)
        lines.append("-" * len(header))
        for name, version, cat, st, flags in detail_rows:
            lines.append(f"{name.ljust(name_w)}{version.ljust(ver_w)}{cat.ljust(cat_w)}{st.ljust(st_w)}{flags}")
    else:
        lines.append("(no active tools)")
    lines.append("")

    lines.append(_RULE)
    lines.append("REFERENCES")
    lines.append(_RULE)
    lines.append(
        "Cite these alongside the pipeline itself when reporting results -- one entry per "
        "tool and reference database actually used in this run (deduped where two share a "
        "paper, e.g. a helper script bundled with another tool, or a database whose citation "
        "is the same as its tool's)."
    )
    lines.append("")
    for ref in reference_entries:
        doi = ref.get("doi")
        suffix = f" https://doi.org/{doi}" if doi else ""
        lines.append(f"[{ref['n']}] {ref['text']}{suffix}")
    lines.append("")

    lines.append(_RULE)
    lines.append("REFERENCE DATABASES")
    lines.append(_RULE)
    if db_rows:
        lines.append(
            "Fingerprints below are SHA-256 hashes: a real content hash for single-file "
            "databases, or a hash of the (relative path, size) manifest for directory-shaped "
            "ones (hashing the full byte content of multi-hundred-GB databases on every run "
            "isn't practical) -- either way, an unchanged fingerprint across runs confirms the "
            "same database was used."
        )
        lines.append("")
        for name, path, checksum_str, option_label, version_known, citations in db_rows:
            lines.append(f"{name}")
            lines.append(f"  path:     {path}")
            if option_label:
                lines.append(f"  version:  {option_label}")
            elif not version_known and citations:
                lines.append("  version:  not tracked (path set manually, or predates version tracking) --")
                lines.append("            citation below is this database's default; verify it matches what")
                lines.append("            was actually downloaded before citing.")
            for citation in citations:
                doi = citation.get("doi")
                suffix = f" https://doi.org/{doi}" if doi else ""
                lines.append(f"  citation: {citation['text']}{suffix}")
    else:
        lines.append("(no databases configured for the active tools)")
    lines.append("")

    lines.append(_RULE)
    lines.append(f"Generated automatically by OmniOmics on {_fmt_time(time.time())}.")
    lines.append(_RULE)

    return "\n".join(lines) + "\n"


def write_report(pid: str, run: dict, config_path: str, output_dir: str) -> str:
    text = generate_report(pid, run, config_path)
    report_path = os.path.join(output_dir, "run_report.txt")
    try:
        with open(report_path, "w") as f:
            f.write(text)
        return report_path
    except OSError:
        return ""
