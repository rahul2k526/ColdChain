"""Shared PostgreSQL connection helper.

Connection settings come from the standard libpq environment variables,
with defaults that match docker-compose.yml (host port 5433).
"""
import os

import psycopg2


def connect(autocommit: bool = False, user: str | None = None, password: str | None = None):
    conn = psycopg2.connect(
        host=os.getenv("PGHOST", "localhost"),
        port=int(os.getenv("PGPORT", "5433")),
        dbname=os.getenv("PGDATABASE", "coldchain"),
        user=user or os.getenv("PGUSER", "postgres"),
        password=password if password is not None else os.getenv("PGPASSWORD", "postgres"),
    )
    conn.autocommit = autocommit
    with conn.cursor() as cur:
        cur.execute("SET search_path = coldchain, public; SET timezone = 'UTC';")
    if not autocommit:
        conn.commit()
    return conn
