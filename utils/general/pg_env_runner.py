"""Run a task module with psycopg2 dbname redirected to PGDATABASE when overridden."""
import os
import runpy
import sys


DEFAULT_PG_DATABASE = "toolathlon_gym"


def wrap_pg_module_cmd(cmd: str) -> str:
    """Wrap `<python> -m <module> ...` so hardcoded toolathlon_gym DB names honor PGDATABASE."""
    target_db = os.environ.get("PGDATABASE") or os.environ.get("PG_DATABASE")
    if not target_db or target_db == DEFAULT_PG_DATABASE:
        return cmd
    if " -m utils.general.pg_env_runner " in cmd:
        return cmd
    if " -m " in cmd:
        return cmd.replace(" -m ", " -m utils.general.pg_env_runner ", 1)
    return cmd


def _install_psycopg2_db_override(target_db: str) -> None:
    try:
        import psycopg2
    except ImportError:
        return

    orig_connect = psycopg2.connect

    def _connect(*args, **kwargs):
        if kwargs.get("dbname") == DEFAULT_PG_DATABASE:
            kwargs["dbname"] = target_db
        if kwargs.get("database") == DEFAULT_PG_DATABASE:
            kwargs["database"] = target_db
        if args and isinstance(args[0], str) and DEFAULT_PG_DATABASE in args[0]:
            dsn = args[0].replace(f"dbname={DEFAULT_PG_DATABASE}", f"dbname={target_db}")
            args = (dsn, *args[1:])
        return orig_connect(*args, **kwargs)

    psycopg2.connect = _connect


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit("Usage: python -m utils.general.pg_env_runner <module> [args...]")
    target_module = sys.argv[1]
    target_db = os.environ.get("PGDATABASE") or os.environ.get("PG_DATABASE")
    if target_db and target_db != DEFAULT_PG_DATABASE:
        _install_psycopg2_db_override(target_db)
    sys.argv = [target_module, *sys.argv[2:]]
    runpy.run_module(target_module, run_name="__main__", alter_sys=True)


if __name__ == "__main__":
    main()
