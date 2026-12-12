import pandas as pd
import os

samples = pd.read_table(config["samples"]).set_index("sample", drop=False).fillna("")

# Annotation pipeline — two independent tracks:
# Track 1 (*_sample): per-sample annotation from prokaryotic contigs.
# Track 2 (*_mags):   per-MAG annotation from dereplicated genomes.


# ==============================================================================
# TRACK 1 — Per-sample annotation
# ==============================================================================

rule prodigal_sample:
    """Uses Pyrodigal instead of the original Prodigal binary: same gene-calling
    algorithm (validated to produce identical results to Prodigal v2.6.3), but
    actively maintained and -- unlike original Prodigal -- supports real
    multithreading (-j), so its thread count is configurable on the
    Resources tab again."""
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs_prokaryotic.fa"
    output:
        faa="results/09_ANNOTATION/{sample}/prodigal/{sample}_proteins.faa",
        gff="results/09_ANNOTATION/{sample}/prodigal/{sample}_coords.gff"
    params:
        extra=config["params"]["prodigal"]
    threads: config["threads"]["prodigal"]
    conda: "../envs/pyrodigal.yaml"
    log: "logs/annotation/{sample}_prodigal.log"
    benchmark: "benchmarks/annotation/{sample}_prodigal.tsv"
    shell:
        "pyrodigal -i {input.fa} -a {output.faa} -o {output.gff} -p meta -f gff -j {threads} {params.extra} > {log} 2>&1"

# eggNOG-mapper --dbmem (see backend/config_engine.py): each instance holds its
# own ~44 GB copy of eggnog.db in RAM. `mem_mb` lets a memory-capped scheduler
# (--resources mem_mb=..., a cluster profile) place it; `eggnog_dbmem` is the
# unit the app caps with --resources eggnog_dbmem=<slots>.
EGGNOG_DBMEM_MB = 50000


def _eggnog_dbmem_on():
    return "--dbmem" in str(config["params"].get("eggnog", "")).split()


def _eggnog_resources():
    return {"mem_mb": EGGNOG_DBMEM_MB, "eggnog_dbmem": 1} if _eggnog_dbmem_on() else {}


rule eggnog_sample:
    input:
        faa="results/09_ANNOTATION/{sample}/prodigal/{sample}_proteins.faa"
    output:
        annot="results/09_ANNOTATION/{sample}/eggnog/{sample}_annotations.emapper.annotations"
    params:
        db=config["databases"]["eggnog"],
        extra=config["params"]["eggnog"],
        out_prefix="results/09_ANNOTATION/{sample}/eggnog/{sample}_annotations"
    threads: config["threads"]["eggnog"]
    resources: **_eggnog_resources()
    conda: "../envs/eggnog.yaml"
    log: "logs/annotation/{sample}_eggnog.log"
    benchmark: "benchmarks/annotation/{sample}_eggnog.tsv"
    shell:
        "emapper.py --override -m diamond -i {input.faa} --data_dir {params.db} -o {params.out_prefix} --cpu {threads} {params.extra} > {log} 2>&1"

rule abricate_sample:
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs_prokaryotic.fa"
    output:
        outdir=directory("results/09_ANNOTATION/{sample}/abricate")
    params:
        extra=config["params"]["abricate"]
    threads: config["threads"]["abricate"]
    conda: "../envs/abricate.yaml"
    log: "logs/annotation/{sample}_abricate.log"
    benchmark: "benchmarks/annotation/{sample}_abricate.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        abricate --db ncbi --threads {threads} {params.extra} {input.fa} > {output.outdir}/ncbi_results.tab 2> {log}
        abricate --db card --threads {threads} {params.extra} {input.fa} > {output.outdir}/card_results.tab 2>> {log}
        """

rule amrfinder_sample:
    """Protein-only mode (-p, no -n/-g/--annotation_format).

    rule prodigal_sample uses Pyrodigal, which writes the real contig name into
    each gene's ID (e.g. ID=k141_10000_1) instead of Prodigal classic's plain
    sequential seqnum_genenum scheme (e.g. ID=3_1) -- AMRFinderPlus's
    `--annotation_format prodigal` GFF/FASTA-id cross-check assumes the latter
    and hard-fails ("GFF file mismatch") the moment a contig name contains an
    underscore, which ours all do (k141_<node>). Confirmed against the actual
    gunc/checkm2/RAPA02 run, 2026-08-28 (logs/annotation/RAPA02_amrfinder.log).
    Dropping -n/-g avoids the check entirely; the tradeoff is losing AMRFinder's
    coordinate-aware calls (point mutations needing --organism, partial genes at
    contig edges) -- protein hits from complete genes are unaffected."""
    input:
        faa="results/09_ANNOTATION/{sample}/prodigal/{sample}_proteins.faa"
    output:
        out="results/09_ANNOTATION/{sample}/amrfinder/amrfinder_results.tsv"
    params:
        db=config["databases"]["amrfinderplus"],
        extra=config["params"]["amrfinderplus"]
    threads: config["threads"]["amrfinderplus"]
    conda: "../envs/amrfinder.yaml"
    log: "logs/annotation/{sample}_amrfinder.log"
    benchmark: "benchmarks/annotation/{sample}_amrfinder.tsv"
    shell:
        """
        mkdir -p $(dirname {output.out})
        amrfinder -p {input.faa} \
            --database {params.db} \
            --plus --threads {threads} {params.extra} -o {output.out} > {log} 2>&1
        """

rule minced_sample:
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs_prokaryotic.fa"
    output:
        crisprs="results/09_ANNOTATION/{sample}/minced/{sample}.crisprs",
        gff="results/09_ANNOTATION/{sample}/minced/{sample}.gff"
    params:
        extra=config["params"]["minced"]
    conda: "../envs/minced.yaml"
    log: "logs/annotation/{sample}_minced.log"
    benchmark: "benchmarks/annotation/{sample}_minced.tsv"
    shell:
        "minced -minNR 2 {params.extra} {input.fa} {output.crisprs} {output.gff} > {log} 2>&1"

rule virsorter2_sample:
    """VirSorter2 runs its own internal Snakemake (-j {threads}) that splits the
    assembly into many pieces and gene-calls each one with a separate prodigal
    process, all writing/removing small files concurrently in its working dir
    (-w). Pointing -w straight at the shared NFS-mounted results/ dir made that
    churn hit "OSError: [Errno 116] Stale file handle" (rm/prodigal failing on
    files another process just touched) -- confirmed on cluster tapajos,
    sample UCPS01, 2026-08-29 -- the same bug already fixed for genomad_sample
    below (NFS can't keep up with heavy concurrent small-file I/O from a
    tool's own internal parallelism). Same fix: run in a scratch dir on the
    node's local disk ({resources.tmpdir} -- Snakemake supplies this
    automatically per job), then cp -a only the finished result to the real
    (shared) output path."""
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs.fa"
    output:
        outdir=directory("results/09_ANNOTATION/{sample}/virsorter2"),
        viral_fa="results/09_ANNOTATION/{sample}/virsorter2/final-viral-combined.fa"
    params:
        db=config["databases"]["virsorter2"],
        extra=config["params"]["virsorter2"]
    threads: config["threads"]["virsorter2"]
    conda: "../envs/virsorter2.yaml"
    log: "logs/annotation/{sample}_virsorter2.log"
    benchmark: "benchmarks/annotation/{sample}_virsorter2.tsv"
    shell:
        """
        rm -rf {output.outdir}
        LOCAL_OUT=$(mktemp -d {resources.tmpdir}/virsorter2_{wildcards.sample}.XXXXXX)
        virsorter run -w "$LOCAL_OUT" -i {input.fa} --db-dir {params.db} \
        --include-groups dsDNAphage,ssDNA -j {threads} {params.extra} all > {log} 2>&1
        mkdir -p {output.outdir}
        cp -a "$LOCAL_OUT"/. {output.outdir}/
        rm -rf "$LOCAL_OUT"
        if [ ! -f "{output.viral_fa}" ]; then
            touch "{output.viral_fa}"
        fi
        """

rule checkv_sample:
    input:
        fa="results/09_ANNOTATION/{sample}/virsorter2/final-viral-combined.fa"
    output:
        outdir=directory("results/09_ANNOTATION/{sample}/checkv"),
        summary="results/09_ANNOTATION/{sample}/checkv/quality_summary.tsv"
    params:
        db=config["databases"]["checkv"],
        extra=config["params"]["checkv"]
    threads: config["threads"]["checkv"]
    conda: "../envs/checkv.yaml"
    log: "logs/annotation/{sample}_checkv.log"
    benchmark: "benchmarks/annotation/{sample}_checkv.tsv"
    shell:
        """
        export CHECKVDB={params.db}
        checkv end_to_end {input.fa} {output.outdir} -t {threads} {params.extra} > {log} 2>&1
        """

rule genomad_sample:
    """geNomad's --splits parallel gene-calling writes/removes many small files
    concurrently -- pointing that straight at the shared NFS-mounted results/
    dir hit "OSError: [Errno 116] Stale file handle" (confirmed on cluster
    tapajos, 2026-08-28). Fix: run in a scratch dir on the node's local disk
    ({resources.tmpdir} -- Snakemake supplies this automatically per job, no
    need to declare it in `resources:`), then cp -a only the finished result
    to the real (shared) output path."""
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs.fa"
    output:
        outdir=directory("results/09_ANNOTATION/{sample}/genomad")
    params:
        db=config["databases"]["genomad"],
        extra=config["params"]["genomad"]
    threads: config["threads"]["genomad"]
    conda: "../envs/genomad.yaml"
    log: "logs/annotation/{sample}_genomad.log"
    benchmark: "benchmarks/annotation/{sample}_genomad.tsv"
    shell:
        """
        rm -rf {output.outdir}
        LOCAL_OUT=$(mktemp -d {resources.tmpdir}/genomad_{wildcards.sample}.XXXXXX)
        genomad end-to-end --cleanup --splits 8 --threads {threads} {params.extra} {input.fa} "$LOCAL_OUT" {params.db} > {log} 2>&1
        mkdir -p {output.outdir}
        cp -a "$LOCAL_OUT"/. {output.outdir}/
        rm -rf "$LOCAL_OUT"
        """

rule isescan_sample:
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs_prokaryotic.fa"
    output:
        outdir=directory("results/09_ANNOTATION/{sample}/isescan")
    params:
        extra=config["params"]["isescan"]
    threads: config["threads"]["isescan"]
    conda: "../envs/isescan.yaml"
    log: "logs/annotation/{sample}_isescan.log"
    benchmark: "benchmarks/annotation/{sample}_isescan.tsv"
    shell:
        """
        isescan.py --seqfile {input.fa} --output {output.outdir} --nthread {threads} {params.extra} > {log} 2>&1
        rm -f {wildcards.sample}_*.list
        """

rule antismash_sample:
    """BGC detection over the prokaryotic contigs, reusing the gene calls from
    rule prodigal_sample rather than letting antiSMASH predict its own.

    This is a correctness fix, not only a consistency one. antiSMASH's bundled
    gene finding runs Prodigal in single-genome mode, which is the wrong model
    for an assembled metagenome; prodigal_sample already calls genes over this
    exact same FASTA with -p meta. Reusing that GFF means the BGCs are defined on
    the same ORFs as every other annotation in stage 09, and that they came from
    the metagenomic model.

    --genefinding-tool error is a failsafe: should the GFF3 ever fail to supply
    genes, the run stops loudly rather than silently skipping the record, which
    is what 'none' would do."""
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs_prokaryotic.fa",
        gff="results/09_ANNOTATION/{sample}/prodigal/{sample}_coords.gff"
    output:
        outdir=directory("results/09_ANNOTATION/{sample}/antismash")
    params:
        db=config["databases"]["antismash"],
        extra=config["params"]["antismash"]
    threads: config["threads"]["antismash"]
    conda: "../envs/antismash.yaml"
    log: "logs/annotation/{sample}_antismash.log"
    benchmark: "benchmarks/annotation/{sample}_antismash.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        antismash {input.fa} --databases {params.db} --output-dir {output.outdir} \
            --genefinding-gff3 {input.gff} --genefinding-tool error \
            --cpus {threads} --logfile {log} {params.extra}
        """

rule bigscape_sample:
    input:
        ast_dir="results/09_ANNOTATION/{sample}/antismash"
    output:
        outdir=directory("results/09_ANNOTATION/{sample}/bigscape")
    params:
        pfam=config["databases"]["pfam"],
        extra=config["params"]["bigscape"]
    threads: config["threads"]["bigscape"]
    conda: "../envs/bigscape.yaml"
    log: "logs/annotation/{sample}_bigscape.log"
    benchmark: "benchmarks/annotation/{sample}_bigscape.tsv"
    shell:
        """
        mkdir -p {output.outdir}/gbk_pool
        find {input.ast_dir} -name "*.gbk" -exec cp {{}} {output.outdir}/gbk_pool/ \\;
        if [ "$(ls -A {output.outdir}/gbk_pool)" ]; then
            bigscape cluster -i {output.outdir}/gbk_pool -o {output.outdir} --pfam-path {params.pfam} -c {threads} {params.extra} > {log} 2>&1
        else
            echo "No GBK files found for BiG-SCAPE." > {log}
        fi
        """

rule mobsuite_sample:
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs_prokaryotic.fa"
    output:
        outdir=directory("results/09_ANNOTATION/{sample}/mobsuite")
    params:
        extra=config["params"]["mobsuite"]
    threads: config["threads"]["mobsuite"]
    conda: "../envs/mobsuite.yaml"
    log: "logs/annotation/{sample}_mobsuite.log"
    benchmark: "benchmarks/annotation/{sample}_mobsuite.tsv"
    shell:
        """
        rm -rf {output.outdir}
        mob_recon -i {input.fa} -o {output.outdir} -n {threads} {params.extra} > {log} 2>&1
        """

rule vibrant_sample:
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs.fa"
    output:
        outdir=directory("results/09_ANNOTATION/{sample}/vibrant")
    params:
        db=config["databases"]["vibrant_files"],
        extra=config["params"]["vibrant"]
    threads: config["threads"]["vibrant"]
    conda: "../envs/vibrant.yaml"
    log: "logs/annotation/{sample}_vibrant.log"
    benchmark: "benchmarks/annotation/{sample}_vibrant.tsv"
    shell:
        """
        rm -rf {output.outdir}
        mkdir -p {output.outdir}
        VIBRANT_run.py -i {input.fa} -folder {output.outdir} -t {threads} \
            -d {params.db} {params.extra} > {log} 2>&1
        # VIBRANT exits 0 even when it stops on an error (e.g. "could not
        # identify KEGG HMM files in database directory"), writing the message
        # only to its own run log -- which left an empty result folder that
        # Snakemake counted as done. Surface that as a failed job.
        if grep -qs "VIBRANT error" {output.outdir}/VIBRANT_log_run_*.log; then
            cat {output.outdir}/VIBRANT_log_run_*.log >> {log}
            exit 1
        fi
        """

rule vfdb_sample:
    input:
        fa="results/02_ASSEMBLY/{sample}/final.contigs_prokaryotic.fa"
    output:
        out="results/09_ANNOTATION/{sample}/vfdb/vfdb_results.tab"
    params:
        extra=config["params"]["vfdb"]
    threads: config["threads"]["vfdb"]
    conda: "../envs/abricate.yaml"
    log: "logs/annotation/{sample}_vfdb.log"
    benchmark: "benchmarks/annotation/{sample}_vfdb.tsv"
    shell:
        """
        mkdir -p $(dirname {output.out})
        abricate --db vfdb --threads {threads} {params.extra} {input.fa} > {output.out} 2> {log}
        """


# ==============================================================================
# TRACK 2 — Per-MAG annotation
# ==============================================================================

rule prodigal_mags:
    input:
        mags="results/07_DEREP/drep_out/dereplicated_genomes"
    output:
        outdir=directory("results/09_ANNOTATION/mags/prodigal")
    params:
        extra=config["params"]["prodigal"]
    threads: config["threads"]["prodigal"]
    conda: "../envs/pyrodigal.yaml"
    log: "logs/annotation/mags_prodigal.log"
    benchmark: "benchmarks/annotation/mags_prodigal.tsv"
    shell:
        """
        rm -rf {output.outdir}
        mkdir -p {output.outdir}
        > {log}
        for f in {input.mags}/*.fa; do
            [ -e "$f" ] || continue
            magname=$(basename "$f" .fa)
            mkdir -p {output.outdir}/$magname
            pyrodigal -i "$f" -a {output.outdir}/$magname/${{magname}}_proteins.faa \
                      -o {output.outdir}/$magname/${{magname}}_coords.gff \
                      -p single -f gff -j {threads} {params.extra} >> {log} 2>&1
        done
        """

rule eggnog_mags:
    input:
        prodigal_dir="results/09_ANNOTATION/mags/prodigal"
    output:
        outdir=directory("results/09_ANNOTATION/mags/eggnog")
    params:
        db=config["databases"]["eggnog"],
        # --dbmem dropped here: this loop starts one emapper per MAG (a few
        # thousand proteins each), so re-loading eggnog.db into RAM every
        # time would cost more than the per-protein disk lookups it saves.
        extra=" ".join(x for x in str(config["params"]["eggnog"]).split() if x != "--dbmem")
    threads: config["threads"]["eggnog"]
    conda: "../envs/eggnog.yaml"
    log: "logs/annotation/mags_eggnog.log"
    benchmark: "benchmarks/annotation/mags_eggnog.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        > {log}
        for d in {input.prodigal_dir}/*/; do
            magname=$(basename "$d")
            faa="$d/${{magname}}_proteins.faa"
            [ -e "$faa" ] || continue
            mkdir -p {output.outdir}/$magname
            emapper.py --override -m diamond -i "$faa" --data_dir {params.db} \
                       -o {output.outdir}/$magname/${{magname}}_annotations \
                       --cpu {threads} {params.extra} >> {log} 2>&1
        done
        """

rule abricate_mags:
    input:
        mags="results/07_DEREP/drep_out/dereplicated_genomes"
    output:
        outdir=directory("results/09_ANNOTATION/mags/abricate")
    params:
        extra=config["params"]["abricate"]
    threads: config["threads"]["abricate"]
    conda: "../envs/abricate.yaml"
    log: "logs/annotation/mags_abricate.log"
    benchmark: "benchmarks/annotation/mags_abricate.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        > {log}
        for f in {input.mags}/*.fa; do
            [ -e "$f" ] || continue
            magname=$(basename "$f" .fa)
            mkdir -p {output.outdir}/$magname
            abricate --db ncbi --threads {threads} {params.extra} "$f" > {output.outdir}/$magname/ncbi_results.tab 2>> {log}
            abricate --db card --threads {threads} {params.extra} "$f" > {output.outdir}/$magname/card_results.tab 2>> {log}
        done
        """

rule amrfinder_mags:
    """Protein-only mode (-p, no -n/-g/--annotation_format) -- see
    rule amrfinder_sample's docstring for why (Pyrodigal ID scheme vs.
    AMRFinderPlus's --annotation_format prodigal check)."""
    input:
        mags="results/07_DEREP/drep_out/dereplicated_genomes",
        prodigal_dir="results/09_ANNOTATION/mags/prodigal"
    output:
        outdir=directory("results/09_ANNOTATION/mags/amrfinder")
    params:
        db=config["databases"]["amrfinderplus"],
        extra=config["params"]["amrfinderplus"]
    threads: config["threads"]["amrfinderplus"]
    conda: "../envs/amrfinder.yaml"
    log: "logs/annotation/mags_amrfinder.log"
    benchmark: "benchmarks/annotation/mags_amrfinder.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        > {log}
        for f in {input.mags}/*.fa; do
            [ -e "$f" ] || continue
            magname=$(basename "$f" .fa)
            faa="{input.prodigal_dir}/$magname/${{magname}}_proteins.faa"
            [ -e "$faa" ] || continue
            mkdir -p {output.outdir}/$magname
            amrfinder -p "$faa" \
                --database {params.db} \
                --plus --threads {threads} {params.extra} \
                -o {output.outdir}/$magname/amrfinder_results.tsv >> {log} 2>&1
        done
        """

rule minced_mags:
    input:
        mags="results/07_DEREP/drep_out/dereplicated_genomes"
    output:
        outdir=directory("results/09_ANNOTATION/mags/minced")
    params:
        extra=config["params"]["minced"]
    conda: "../envs/minced.yaml"
    log: "logs/annotation/mags_minced.log"
    benchmark: "benchmarks/annotation/mags_minced.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        > {log}
        for f in {input.mags}/*.fa; do
            [ -e "$f" ] || continue
            magname=$(basename "$f" .fa)
            mkdir -p {output.outdir}/$magname
            minced -minNR 2 {params.extra} "$f" {output.outdir}/$magname/${{magname}}.crisprs {output.outdir}/$magname/${{magname}}.gff >> {log} 2>&1
        done
        """

rule isescan_mags:
    input:
        mags="results/07_DEREP/drep_out/dereplicated_genomes"
    output:
        outdir=directory("results/09_ANNOTATION/mags/isescan")
    params:
        extra=config["params"]["isescan"]
    threads: config["threads"]["isescan"]
    conda: "../envs/isescan.yaml"
    log: "logs/annotation/mags_isescan.log"
    benchmark: "benchmarks/annotation/mags_isescan.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        > {log}
        for f in {input.mags}/*.fa; do
            [ -e "$f" ] || continue
            magname=$(basename "$f" .fa)
            isescan.py --seqfile "$f" --output {output.outdir}/$magname --nthread {threads} {params.extra} >> {log} 2>&1
            parent=$(basename "$(dirname "$f")")
            rm -f "${{parent}}_$(basename "$f").list"
        done
        """

rule antismash_mags:
    """Per-MAG BGC detection, reusing rule prodigal_mags' gene calls.

    Same reasoning as antismash_sample: the BGCs are defined on the same ORFs as
    the rest of the per-MAG annotation, instead of on a second, independent set
    predicted by antiSMASH's own bundled Prodigal."""
    input:
        mags="results/07_DEREP/drep_out/dereplicated_genomes",
        prodigal_dir="results/09_ANNOTATION/mags/prodigal"
    output:
        outdir=directory("results/09_ANNOTATION/mags/antismash")
    params:
        db=config["databases"]["antismash"],
        extra=config["params"]["antismash"]
    threads: config["threads"]["antismash"]
    conda: "../envs/antismash.yaml"
    log: "logs/annotation/mags_antismash.log"
    benchmark: "benchmarks/annotation/mags_antismash.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        > {log}
        for f in {input.mags}/*.fa; do
            [ -e "$f" ] || continue
            magname=$(basename "$f" .fa)
            gff="{input.prodigal_dir}/$magname/${{magname}}_coords.gff"
            antismash "$f" --databases {params.db} --output-dir {output.outdir}/$magname \
                --genefinding-gff3 "$gff" --genefinding-tool error --cpus {threads} \
                --logfile {output.outdir}/$magname/antismash.log \
                {params.extra} >> {log} 2>&1
        done
        """

rule bigscape_mags:
    input:
        ast_dir="results/09_ANNOTATION/mags/antismash"
    output:
        outdir=directory("results/09_ANNOTATION/mags/bigscape")
    params:
        pfam=config["databases"]["pfam"],
        extra=config["params"]["bigscape"]
    threads: config["threads"]["bigscape"]
    conda: "../envs/bigscape.yaml"
    log: "logs/annotation/mags_bigscape.log"
    benchmark: "benchmarks/annotation/mags_bigscape.tsv"
    shell:
        """
        mkdir -p {output.outdir}/gbk_pool
        find {input.ast_dir} -name "*.gbk" -exec cp {{}} {output.outdir}/gbk_pool/ \\;
        if [ "$(ls -A {output.outdir}/gbk_pool)" ]; then
            bigscape cluster -i {output.outdir}/gbk_pool -o {output.outdir} --pfam-path {params.pfam} -c {threads} {params.extra} > {log} 2>&1
        else
            echo "No GBK files found for BiG-SCAPE." > {log}
        fi
        """

rule vfdb_mags:
    input:
        mags="results/07_DEREP/drep_out/dereplicated_genomes"
    output:
        outdir=directory("results/09_ANNOTATION/mags/vfdb")
    params:
        extra=config["params"]["vfdb"]
    threads: config["threads"]["vfdb"]
    conda: "../envs/abricate.yaml"
    log: "logs/annotation/mags_vfdb.log"
    benchmark: "benchmarks/annotation/mags_vfdb.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        > {log}
        for f in {input.mags}/*.fa; do
            [ -e "$f" ] || continue
            magname=$(basename "$f" .fa)
            abricate --db vfdb --threads {threads} {params.extra} "$f" > {output.outdir}/${{magname}}_vfdb_results.tab 2>> {log}
        done
        """

rule barrnap_mags:
    input:
        mags="results/07_DEREP/drep_out/dereplicated_genomes"
    output:
        outdir=directory("results/09_ANNOTATION/mags/barrnap")
    params:
        extra=config["params"]["barrnap"]
    threads: config["threads"]["barrnap"]
    conda: "../envs/barrnap.yaml"
    log: "logs/annotation/mags_barrnap.log"
    benchmark: "benchmarks/annotation/mags_barrnap.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        > {log}
        for f in {input.mags}/*.fa; do
            [ -e "$f" ] || continue
            magname=$(basename "$f" .fa)
            barrnap {params.extra} --threads {threads} --outseq {output.outdir}/${{magname}}_rrna.fa \
                "$f" > {output.outdir}/${{magname}}_rrna.gff 2>> {log}
        done
        """

rule trnascan_mags:
    input:
        mags="results/07_DEREP/drep_out/dereplicated_genomes"
    output:
        outdir=directory("results/09_ANNOTATION/mags/trnascan")
    params:
        extra=config["params"]["trnascan"]
    threads: config["threads"]["trnascan"]
    conda: "../envs/trnascan.yaml"
    log: "logs/annotation/mags_trnascan.log"
    benchmark: "benchmarks/annotation/mags_trnascan.tsv"
    shell:
        """
        mkdir -p {output.outdir}
        > {log}
        for f in {input.mags}/*.fa; do
            [ -e "$f" ] || continue
            magname=$(basename "$f" .fa)
            tRNAscan-SE {params.extra} --thread {threads} \
                -o {output.outdir}/${{magname}}_trna.out -f {output.outdir}/${{magname}}_trna.struct \
                "$f" >> {log} 2>&1
        done
        """

def _gtdbtk_active():
    # GTDB-Tk is the one input here a user can genuinely disable (its
    # database is tens of GB) without wanting to lose the whole catalog for
    # it. Snakemake has no visibility into --omit-from from inside a rule
    # (`--omit-from gtdbtk` silently drops final_mag_catalog from the DAG
    # when gtdbtk_dir is a flat required input), so config["active_tools"]
    # decides. A config with no active_tools at all (manual headless run)
    # counts every tool as active, as in the Snakefile's _tool_on.
    active = config.get("active_tools") or []
    return not active or "gtdbtk" in active


def _gtdbtk_dir_if_active(wildcards):
    return "results/08_MAG_TAXONOMY/gtdbtk" if _gtdbtk_active() else []


rule final_mag_catalog:
    """One row per final, dereplicated MAG: CheckM2 completeness/contamination,
    GTDB-Tk taxonomy, GUNC chimerism, barrnap rRNA + tRNAscan-SE tRNA counts,
    and the resulting MIMAG/MISAG quality tier (Bowers et al. 2017,
    doi:10.1038/nbt.3893) -- all in one TSV artifact, instead of only being
    computable on demand from plots/scripts/lib/build_magma_mag_table.R
    inside the app's Plots tab. Useful on its own (a single reviewable table
    of the run's real output) and essential for a headless/HPC deployment,
    which has no Plots tab to compute it interactively."""
    input:
        dereplicated_dir="results/07_DEREP/drep_out/dereplicated_genomes",
        checkm2_reports=expand("results/06_MAG_REFINEMENT/{sample}/checkm2/quality_report.tsv", sample=samples.index),
        gunc_dirs=expand("results/06_MAG_REFINEMENT/{sample}/gunc", sample=samples.index),
        gtdbtk_dir=_gtdbtk_dir_if_active,
        barrnap_dir="results/09_ANNOTATION/mags/barrnap",
        trnascan_dir="results/09_ANNOTATION/mags/trnascan"
    output:
        tsv="results/07_DEREP/final_mag_catalog.tsv"
    params:
        # The GTDB-Tk folder reaches the script only as this rule's own input,
        # never by the script looking inside results/: in the November
        # validation a hand-written config left gtdbtk out of active_tools, the
        # catalog ran before GTDB-Tk finished and picked up a summary left by
        # an earlier attempt. Without the input there is no taxonomy (not_run).
        gtdbtk_arg=lambda wildcards, input: f"--gtdbtk-dir {input.gtdbtk_dir}" if input.get("gtdbtk_dir") else ""
    log: "logs/annotation/final_mag_catalog.log"
    benchmark: "benchmarks/annotation/final_mag_catalog.tsv"
    shell:
        # workflow/scripts/... (relative) resolves against the shell's CWD at
        # runtime, which is output_root (Snakefile: `workdir: config.get(
        # "output_root", ".")`), not the pipeline's own directory -- so a
        # relative path here silently looked for the script inside the run
        # folder instead of pipeline/workflow/scripts/. {workflow.basedir} is
        # Snakemake's own reference to the directory holding the top-level
        # Snakefile (pipeline/), and is correct regardless of workdir.
        # Confirmed against the actual RAPA02 test run, 2026-08-28
        # (logs/annotation/final_mag_catalog.log: "can't open file
        # '.../runs/test1/workflow/scripts/final_mag_catalog.py'").
        "python3 {workflow.basedir}/workflow/scripts/final_mag_catalog.py --results-dir results --out {output.tsv} {params.gtdbtk_arg} > {log} 2>&1"
