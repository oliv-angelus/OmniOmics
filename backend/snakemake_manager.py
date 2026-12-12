import subprocess
import shutil
import asyncio
import os

# The Snakemake logger plugin the Monitor's live graph and job details come from
# (github.com/karlaycosta/snakemake-dart, MIT). Installed with pip into the
# 'snakemake' env right after it is created: it is on PyPI only. Exact pins,
# installed with --no-deps so nothing conda put in the env is replaced (its
# other requirement, snakemake-interface-logger-plugins, comes with Snakemake).
# Until 1.1.7 nothing installed it -- the development machine had it from a
# manual step -- so on a fresh install the Graph tab never appeared.
DART_LOGGER_PINS = [
    "snakemake-logger-plugin-dart==0.1.1",
    "websockets==17.4",
]


def snakemake_env_python(conda_path: str | None) -> str | None:
    """python of the Snakemake the runs use: the `snakemake` on PATH first,
    then the 'snakemake' conda env next to the given conda binary -- the same
    order as run_engine.resolve_snakemake, so the plugin is checked and
    installed where the run will look for it."""
    path = shutil.which("snakemake")
    if path and os.path.isfile(os.path.join(os.path.dirname(path), "python")):
        return os.path.join(os.path.dirname(path), "python")
    if conda_path:
        conda_root = os.path.dirname(os.path.dirname(conda_path))
        candidate = os.path.join(conda_root, "envs", "snakemake", "bin", "python")
        if os.path.isfile(candidate):
            return candidate
    return None


def dart_logger_install_cmd(python_bin: str) -> list:
    return [python_bin, "-m", "pip", "install", "--no-deps", "--disable-pip-version-check", *DART_LOGGER_PINS]


def check_snakemake(conda_info: dict) -> dict:
    path = shutil.which("snakemake")
    if path:
        try:
            result = subprocess.run([path, "--version"], capture_output=True, text=True)
            version = result.stdout.strip()
            return {"installed": True, "path": path, "version": version}
        except Exception:
            pass

    if conda_info.get("installed"):
        conda = conda_info["path"]
        try:
            result = subprocess.run(
                [conda, "run", "-n", "snakemake", "snakemake", "--version"],
                capture_output=True, text=True
            )
            if result.returncode == 0:
                version = result.stdout.strip()
                return {"installed": True, "path": "conda:snakemake", "version": version}
        except Exception:
            pass

    return {"installed": False, "path": None, "version": None}

def check_dart_logger_plugin(conda_info: dict) -> dict:
    """Whether `snakemake-logger-plugin-dart` is importable inside the same
    `snakemake` env/binary a real run would use. Cached by the caller, not
    here -- mirrors check_snakemake()'s own "ask the real interpreter, don't
    guess from a version string" approach, since a plugin can be missing even
    when Snakemake itself is a fine, recent version (it's a separate PyPI
    package, not bundled). Feature-gates the `--logger dart` flags in
    pipeline_ws: an unconditional `--logger dart` would make Snakemake itself
    refuse to start ("unrecognized logger") for anyone who hasn't installed
    this plugin yet -- this check is what keeps that path opt-in/additive.
    """
    python_bin = snakemake_env_python(conda_info.get("path") if conda_info.get("installed") else None)

    if not python_bin or not os.path.isfile(python_bin):
        return {"available": False}

    try:
        result = subprocess.run(
            [python_bin, "-c", "import snakemake_logger_plugin_dart"],
            capture_output=True, text=True,
        )
        return {"available": result.returncode == 0}
    except Exception:
        return {"available": False}


async def install_snakemake() -> dict:
    from settings_store import load_settings
    settings = load_settings()
    conda = settings.get("conda_path", "conda")

    proc = await asyncio.create_subprocess_exec(
        conda, "create", "-n", "snakemake",
        "-c", "conda-forge", "-c", "bioconda",
        # Exact pin (reviewer point: unpinned Snakemake made the validation's
        # version unrecoverable). 9.26.0 is the version resolved and used locally.
        "snakemake=9.26.0",
        # Snakemake 9's --use-conda needs conda >= 24.7.1; bringing an exact
        # recent conda into this env makes the base install's age irrelevant
        # (main.py puts this env's bin/ first on PATH when it has conda).
        "conda=26.7.2", "-y",
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT,
    )
    await proc.wait()

    if proc.returncode == 0:
        python_bin = snakemake_env_python(conda)
        if python_bin:
            plugin = await asyncio.create_subprocess_exec(
                *dart_logger_install_cmd(python_bin),
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
            await plugin.wait()  # optional: a run without it falls back to the text log
        return {"success": True}
    return {"success": False, "error": "Instalação do Snakemake falhou"}
