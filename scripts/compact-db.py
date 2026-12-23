"""Database side of compact-db.sh. Runs inside the VNet; not meant to be started by hand.

Usage: compact-db.py status | convert DIMENSIONS | vacuum
Environment: DBURL
"""

import asyncio
import os
import sys
import time

import asyncpg

VECTOR_TABLES = ("memory_units", "mental_models")
BLOATED_TABLES = ("mental_model_history", "audit_log", "async_operations", "memory_links", "llm_requests")
APP_ADDRESSES = "10.20.0.0/26"  # snet-appservice
APP_DISCONNECT_SECONDS = 120

START = time.time()

# before | in_transaction | committed. Decides whether a failed conversion changed anything.
conversion = "before"


def log(*parts):
    print(f"[{time.time() - START:6.1f}s]", *parts, flush=True)


async def table_size(conn, table):
    return await conn.fetchval("SELECT pg_size_pretty(pg_total_relation_size($1::text::regclass))", table)


async def dimensions(conn, table):
    # pgvector stores the declared size directly in atttypmod.
    return await conn.fetchval(
        "SELECT atttypmod FROM pg_attribute WHERE attrelid = $1::text::regclass AND attname = 'embedding'", table
    )


async def vector_indexes(conn):
    rows = await conn.fetch(
        "SELECT indexname, indexdef FROM pg_indexes WHERE schemaname = 'public' "
        "AND tablename = ANY($1::text[]) AND indexdef ILIKE '%using hnsw%' ORDER BY indexname",
        list(VECTOR_TABLES),
    )
    return {row["indexname"]: row["indexdef"] for row in rows}


async def row_counts(conn):
    counts = {}
    for table in VECTOR_TABLES:
        counts[table] = tuple(await conn.fetchrow(f"SELECT count(*), count(embedding) FROM {table}"))
    return counts


async def status(conn):
    log("database", await conn.fetchval("SELECT pg_size_pretty(pg_database_size(current_database()))"))
    for table in (*VECTOR_TABLES, *BLOATED_TABLES):
        log("table", table, await table_size(conn, table))
    log("vector indexes", len(await vector_indexes(conn)))
    log("invalid indexes", await conn.fetchval("SELECT count(*) FROM pg_index WHERE NOT indisvalid"))
    for table in VECTOR_TABLES:
        print(f"DIMENSIONS {table} {await dimensions(conn, table)}", flush=True)


async def wait_for_app_to_disconnect(conn):
    deadline = time.time() + APP_DISCONNECT_SECONDS
    while True:
        clients = await conn.fetchval(
            "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() "
            "AND client_addr <<= $1::text::inet",
            APP_ADDRESSES,
        )
        if not clients:
            return
        if time.time() > deadline:
            raise SystemExit(f"ABORT: Hindsight still holds {clients} connections")
        await asyncio.sleep(4)


async def convert(conn, target):
    global conversion
    await wait_for_app_to_disconnect(conn)
    await conn.execute("SET maintenance_work_mem = '256MB'")
    conversion = "in_transaction"
    async with conn.transaction():
        for table in VECTOR_TABLES:
            await conn.execute(f"LOCK TABLE {table} IN ACCESS EXCLUSIVE MODE")
            current = await dimensions(conn, table)
            if current <= target:
                raise SystemExit(f"ABORT: {table} has {current} dimensions; can only shorten to fewer than that")

        counts = await row_counts(conn)
        indexes = await vector_indexes(conn)
        log("rows (total, embedded)", counts, "vector indexes", len(indexes))

        for name in indexes:
            await conn.execute(f'DROP INDEX public."{name}"')
        for table in VECTOR_TABLES:
            await conn.execute(
                f"ALTER TABLE {table} ALTER COLUMN embedding TYPE vector({target}) "
                f"USING l2_normalize(subvector(embedding, 1, {target}))::vector({target})"
            )
            log("converted", table)
        for definition in indexes.values():
            await conn.execute(definition)
        log("vector indexes rebuilt")

        if await row_counts(conn) != counts:
            raise SystemExit("ABORT: row counts changed")
        if await vector_indexes(conn) != indexes:
            raise SystemExit("ABORT: vector indexes differ from the originals")
        for table in VECTOR_TABLES:
            unnormalized = await conn.fetchval(
                f"SELECT count(*) FROM {table} WHERE abs(vector_norm(embedding) - 1) > 0.001"
            )
            if unnormalized:
                raise SystemExit(f"ABORT: {unnormalized} vectors in {table} are not unit length")
    conversion = "committed"
    # compact-db.sh looks for this line to decide which dimension the app must start with.
    print(f"COMMITTED {target}", flush=True)

    for table in VECTOR_TABLES:
        await conn.execute(f"ANALYZE {table}")
    await status(conn)


async def vacuum(conn):
    await wait_for_app_to_disconnect(conn)
    for table in BLOATED_TABLES:
        before = await table_size(conn, table)
        await conn.execute(f"VACUUM (FULL, ANALYZE) {table}")
        log("vacuumed", table, before, "->", await table_size(conn, table))
    await status(conn)


async def run(command):
    settings = {"statement_timeout": "0", "idle_in_transaction_session_timeout": "0", "lock_timeout": "60s"}
    if command == "status":
        settings = {"statement_timeout": "60s", "default_transaction_read_only": "on"}
    url = os.environ["DBURL"].replace("postgresql+asyncpg", "postgresql")
    conn = await asyncpg.connect(url, server_settings=settings, statement_cache_size=0)
    if command == "status":
        await status(conn)
    if command == "convert":
        await convert(conn, int(sys.argv[2]))
    if command == "vacuum":
        await vacuum(conn)
    await conn.close()
    print("DONE", flush=True)


async def main():
    try:
        await run(sys.argv[1])
    except Exception as error:
        # An error reported by the server rolls the transaction back. After a lost
        # connection the commit may still have happened, so claim nothing.
        rolled_back = isinstance(error, asyncpg.PostgresError) and not isinstance(
            error, asyncpg.PostgresConnectionError
        )
        if conversion == "before" or (conversion == "in_transaction" and rolled_back):
            raise SystemExit(f"ABORT: {error!r}") from error
        raise


asyncio.run(main())
