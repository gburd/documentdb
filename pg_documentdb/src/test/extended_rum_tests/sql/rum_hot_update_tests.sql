SET search_path TO documentdb_api_catalog, documentdb_core, public;
SET documentdb.next_collection_id TO 33050;
SET documentdb.next_collection_index_id TO 33050;

-- Updates that leave the terms of every index on a collection unchanged can
-- be heap-only (HOT) when the server lets index access methods compare the
-- entries an old and a new document give (amcomparedatums).  On servers
-- without that, every update to an indexed collection makes new index
-- entries.  Either way, every query must find exactly the documents a
-- sequential scan finds.

SELECT documentdb_api.drop_collection('hot_db', 'hot_upd');
SELECT documentdb_api.create_collection('hot_db', 'hot_upd');
SELECT collection_id AS hot_col FROM documentdb_api_catalog.collections
  WHERE database_name = 'hot_db' AND collection_name = 'hot_upd' \gset
-- Leave room on every page for every update in this test, so that whether
-- an update is HOT depends only on the indexes.
SELECT FORMAT('ALTER TABLE documentdb_data.documents_%s SET (fillfactor = 10, autovacuum_enabled = off)', :hot_col) \gexec

SELECT documentdb_api_internal.create_indexes_non_concurrently('hot_db',
  '{ "createIndexes": "hot_upd", "indexes": [
     { "key": { "a": 1 }, "name": "a_1" },
     { "key": { "b": 1, "c": 1 }, "name": "b_1_c_1", "enableCompositeTerm": true },
     { "key": { "h": "hashed" }, "name": "h_hashed" } ] }', TRUE);

SELECT COUNT(documentdb_api.insert_one('hot_db', 'hot_upd',
  FORMAT('{ "_id": %s, "a": %s, "b": %s, "c": "c%s", "h": %s, "n": 0 }', i, i, i % 10, i, i)::bson))
  FROM generate_series(1, 200) i;

CREATE FUNCTION hot_counts(OUT updated bigint, OUT hot bigint) LANGUAGE sql AS $$
  SELECT n_tup_upd, n_tup_hot_upd FROM pg_stat_xact_user_tables
   WHERE relname = 'documents_' || current_setting('hot.col') $$;
SELECT set_config('hot.col', :'hot_col', false) IS NOT NULL AS ok;

-- pg_stat_xact_* shows what this backend has not yet reported, which can
-- include earlier transactions: report everything before each count.

-- Every index sees the same terms: HOT where the server supports it.
SELECT pg_stat_force_next_flush();
BEGIN;
SELECT documentdb_api.update('hot_db', '{ "update": "hot_upd", "updates": [
  { "q": {}, "u": { "$inc": { "n": 1 } }, "multi": true } ] }');
SELECT updated, hot IN (0, updated) AS hot_all_or_none FROM hot_counts();
-- One document at a time (updateOne): the new document is computed in C
-- and written back whole.
SELECT COUNT(documentdb_api.update('hot_db', FORMAT('{ "update": "hot_upd", "updates": [
  { "q": { "_id": %s }, "u": { "$set": { "x": "y" } } } ] }', i)::bson))
  FROM generate_series(1, 50) i;
SELECT updated, hot IN (0, updated) AS hot_all_or_none FROM hot_counts();
COMMIT;

-- Updates that change indexed paths are never HOT.
SELECT pg_stat_force_next_flush();
BEGIN;
SELECT documentdb_api.update('hot_db', '{ "update": "hot_upd", "updates": [
  { "q": { "_id": { "$lte": 20 } }, "u": { "$inc": { "a": 1000 } }, "multi": true } ] }');
SELECT documentdb_api.update('hot_db', '{ "update": "hot_upd", "updates": [
  { "q": { "_id": { "$gt": 20, "$lte": 40 } }, "u": { "$set": { "c": "changed" } }, "multi": true } ] }');
SELECT documentdb_api.update('hot_db', '{ "update": "hot_upd", "updates": [
  { "q": { "_id": { "$gt": 40, "$lte": 60 } }, "u": { "$set": { "h": -1 } }, "multi": true } ] }');
-- a scalar becomes an array: new terms, and the composite index becomes
-- multi-key on b
SELECT documentdb_api.update('hot_db', '{ "update": "hot_upd", "updates": [
  { "q": { "_id": 61 }, "u": { "$set": { "b": [ 1, 2 ] } } } ] }');
-- None of these 61 updates is HOT, on any server.
SELECT updated, hot FROM hot_counts();
COMMIT;

-- Every index finds what a sequential scan finds.

-- Each filter's count through the indexes (where one applies), then with
-- a sequential scan: they must agree.
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "a": { "$gte": 0 } } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "a": { "$gte": 0 } } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "a": { "$gte": 1000 } } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "a": { "$gte": 1000 } } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "a": 150 } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "a": 150 } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "b": 3, "c": "c13" } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "b": 3, "c": "c13" } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "b": 3 } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "b": 3 } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "b": { "$gte": 0 }, "c": "changed" } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "b": { "$gte": 0 }, "c": "changed" } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "b": 2 } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "b": 2 } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "h": -1 } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "h": -1 } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "h": 100 } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_upd", "query": { "h": 100 } }');
RESET enable_indexscan; RESET enable_bitmapscan;

SELECT documentdb_api.drop_collection('hot_db', 'hot_upd');

-- Documents written back whole that differ only in ways the indexes must
-- still tell apart: the same value stored differently (1.0 and 1.00 are
-- equal decimals with different bytes), a key with a dot in its name that
-- spells an indexed path, a repeated key, and an indexed path under an
-- array.  The server may skip extracting terms for paths that read the same
-- byte for byte (amsubattrreads), so every query must still agree with a
-- sequential scan after these.
SELECT documentdb_api.create_collection('hot_db', 'hot_parts');
SELECT documentdb_api_internal.create_indexes_non_concurrently('hot_db',
  '{ "createIndexes": "hot_parts", "indexes": [
     { "key": { "p.q": 1 }, "name": "p_q_1" },
     { "key": { "d": 1 }, "name": "d_1" },
     { "key": { "r.s": 1, "t": 1 }, "name": "r_s_1_t_1", "enableCompositeTerm": true } ] }', TRUE);
SELECT documentdb_api.insert_one('hot_db', 'hot_parts',
  '{ "_id": 1, "p": { "q": 1, "z": 1 }, "d": { "$numberDecimal": "1.0" }, "r": [ { "s": 1 } ], "t": 1 }');
SELECT documentdb_api.insert_one('hot_db', 'hot_parts',
  '{ "_id": 2, "p": { "q": 2 }, "d": 2, "r": { "s": 2 }, "t": 2 }');
-- an unindexed member of an indexed path's parent
SELECT documentdb_api.update('hot_db', '{ "update": "hot_parts", "updates": [
  { "q": { "_id": 1 }, "u": { "$set": { "p.z": 2 } } } ] }');
-- the same decimal, stored with another exponent
SELECT documentdb_api.update('hot_db', '{ "update": "hot_parts", "updates": [
  { "q": { "_id": 1 }, "u": { "$set": { "d": { "$numberDecimal": "1.00" } } } } ] }');
-- an indexed path under an array element
SELECT documentdb_api.update('hot_db', '{ "update": "hot_parts", "updates": [
  { "q": { "_id": 1 }, "u": { "$set": { "r.0.s": 3 } } } ] }');
-- a document changes shape at an indexed path's parent
SELECT documentdb_api.update('hot_db', '{ "update": "hot_parts", "updates": [
  { "q": { "_id": 2 }, "u": { "$set": { "p": [ { "q": 2 }, { "q": 5 } ] } } } ] }');
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_parts", "query": { "p.q": 5 } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_parts", "query": { "p.q": 5 } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_parts", "query": { "d": { "$numberDecimal": "1.00" } } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_parts", "query": { "d": { "$numberDecimal": "1.00" } } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_parts", "query": { "r.s": 3, "t": 1 } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_parts", "query": { "r.s": 3, "t": 1 } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SET documentdb.forceDisableSeqScan TO on;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_parts", "query": { "r.s": 1 } }');
RESET documentdb.forceDisableSeqScan;
SET enable_indexscan TO off; SET enable_bitmapscan TO off;
SELECT document FROM bson_aggregation_count('hot_db', '{ "count": "hot_parts", "query": { "r.s": 1 } }');
RESET enable_indexscan; RESET enable_bitmapscan;
SELECT documentdb_api.drop_collection('hot_db', 'hot_parts');

-- A unique index is an exclusion constraint, and same index entries do not
-- mean the same constraint result: the constraint compares the documents'
-- values.  A server that makes such an update HOT checks the constraint
-- itself after the update; on other servers the update is not HOT.
-- Make the entries collide: every unique term hashes alike, and two values
-- with a long common prefix give the same truncated composite term.  The
-- constraint's recheck tells them apart at insert, and must at update.
SELECT documentdb_api.create_collection('hot_db', 'hot_uniq');
SELECT collection_id AS uniq_col FROM documentdb_api_catalog.collections
  WHERE database_name = 'hot_db' AND collection_name = 'hot_uniq' \gset
SELECT FORMAT('ALTER TABLE documentdb_data.documents_%s SET (fillfactor = 10, autovacuum_enabled = off)', :uniq_col) \gexec
SELECT documentdb_api_internal.create_indexes_non_concurrently('hot_db',
  '{ "createIndexes": "hot_uniq", "indexes": [ { "key": { "u": 1 }, "name": "u_unique", "unique": true } ] }', TRUE);
SET documentdb.defaultUniqueIndexKeyhashOverride TO 1;
SELECT documentdb_api.insert_one('hot_db', 'hot_uniq',
  FORMAT('{ "_id": %s, "u": "%s%s", "n": 0 }', i, repeat('x', 4000), i)::bson)
  FROM generate_series(1, 2) i;
SELECT set_config('hot.col', :'uniq_col', false) IS NOT NULL AS ok;
SELECT pg_stat_force_next_flush();
BEGIN;
SELECT documentdb_api.update('hot_db', '{ "update": "hot_uniq", "updates": [
  { "q": {}, "u": { "$inc": { "n": 1 } }, "multi": true } ] }');
SELECT updated, hot IN (0, updated) AS hot_all_or_none FROM hot_counts();
COMMIT;
SELECT documentdb_api.update('hot_db', FORMAT('{ "update": "hot_uniq", "updates": [
  { "q": { "_id": 2 }, "u": { "$set": { "u": "%s1" } } } ] }', repeat('x', 4000))::bson);
SELECT COUNT(*) AS docs_with_u1 FROM documentdb_api.collection('hot_db', 'hot_uniq')
 WHERE document @@ FORMAT('{ "u": "%s1" }', repeat('x', 4000))::bson;
RESET documentdb.defaultUniqueIndexKeyhashOverride;
SELECT documentdb_api.drop_collection('hot_db', 'hot_uniq');
