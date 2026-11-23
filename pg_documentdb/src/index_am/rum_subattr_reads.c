/*-------------------------------------------------------------------------
 * Copyright (c) Microsoft Corporation.  All rights reserved.
 *
 * src/index_am/rum_subattr_reads.c
 *
 * amsubattrreads for DocumentDB's RUM indexes: say which parts of the
 * document an index's entries are made from, so that an UPDATE that writes
 * a document as a whole (updateOne, findAndModify) keeps the entries of
 * every index whose paths it left alone without extracting the index terms
 * of either document.
 *
 * Every DocumentDB index on a path is a RUM index on the document column
 * itself, with the path in its operator class options.  Its terms for a
 * document are made only from the elements at, above (when they are not
 * documents), and below its path, and from the index options; so if two
 * documents have the same bytes there, they get the same terms.  The
 * answer is cached by the server in the index's relcache entry.
 *
 * Only exact answers are allowed: a wrong one leaves the index without an
 * entry for a document.  So parts are compared byte for byte, not by BSON
 * equality (1.0 and 1.00, or 0 and -0, are equal values with different
 * terms), and every element whose path could reach the index path is
 * compared, including keys with dots in them and repeated keys.  Anything
 * not understood (text, geospatial, and wildcard projection indexes, and
 * wildcard composite indexes) is declined, which leaves the server asking
 * amcomparedatums as before.
 *
 *-------------------------------------------------------------------------
 */
#include <postgres.h>
#include <access/reloptions.h>
#include <miscadmin.h>
#include <nodes/pg_list.h>
#include <utils/rel.h>

#include "io/bson_core.h"
#include "opclass/bson_gin_index_mgmt.h"
#include "utils/type_cache.h"
#include "index_am/documentdb_rum.h"

#ifdef DOCUMENTDB_HAVE_AMSUBATTRREADS
#include <access/amapi.h>
#include <nodes/supportnodes.h>


/*
 * How an element at path "elemPath" relates to the index path "indexPath".
 */
typedef enum PathRelation
{
	PathRelation_Unrelated,		/* neither is a prefix of the other */
	PathRelation_Ancestor,		/* the element's path is above the index path */
	PathRelation_Covered,		/* at or below the index path */
} PathRelation;


static PathRelation
GetPathRelation(const char *elemPath, uint32_t elemLength,
				const char *indexPath, uint32_t indexLength)
{
	if (elemLength < indexLength)
	{
		return (memcmp(elemPath, indexPath, elemLength) == 0 &&
				indexPath[elemLength] == '.') ?
			   PathRelation_Ancestor : PathRelation_Unrelated;
	}

	if (memcmp(elemPath, indexPath, indexLength) != 0)
	{
		return PathRelation_Unrelated;
	}

	return (elemLength == indexLength || elemPath[indexLength] == '.') ?
		   PathRelation_Covered : PathRelation_Unrelated;
}


/*
 * Do two elements have the same type and the same encoded value?
 */
static bool
ElementBytesEqual(bson_iter_t *a, bson_iter_t *b)
{
	if (bson_iter_type(a) != bson_iter_type(b))
	{
		return false;
	}

	/* The value runs from after the key to the start of the next element. */
	uint32_t lengthA = a->next_off - a->d1;
	uint32_t lengthB = b->next_off - b->d1;
	return lengthA == lengthB &&
		   memcmp(a->raw + a->d1, b->raw + b->d1, lengthA) == 0;
}


/*
 * Move the iterator to the next element whose path, built from "base" as
 * term generation builds it, is related to the index path.
 */
static bool
NextRelated(bson_iter_t *iter, StringInfo pathBuffer, uint32_t baseLength,
			const char *indexPath, uint32_t indexLength, PathRelation *relation)
{
	while (bson_iter_next(iter))
	{
		pathBuffer->len = baseLength;
		pathBuffer->data[baseLength] = '\0';
		if (baseLength > 0)
		{
			appendStringInfoChar(pathBuffer, '.');
		}
		appendBinaryStringInfo(pathBuffer, bson_iter_key(iter),
							   bson_iter_key_len(iter));

		*relation = GetPathRelation(pathBuffer->data, pathBuffer->len,
									indexPath, indexLength);
		if (*relation != PathRelation_Unrelated)
		{
			return true;
		}
	}

	return false;
}


/*
 * Do two documents (at path "base" in their top-level documents) have the
 * same bytes in every element whose path reaches the index path?  An
 * element above the index path is descended into when both are documents;
 * otherwise (an array, or a scalar) it is compared whole, since term
 * generation walks arrays by position and by value.
 */
static bool
LevelsEqualAtPath(bson_iter_t *oldIter, bson_iter_t *newIter,
				  StringInfo oldPath, StringInfo newPath, uint32_t baseLength,
				  const char *indexPath, uint32_t indexLength)
{
	PathRelation oldRelation, newRelation;

	check_stack_depth();
	for (;;)
	{
		bool oldMore = NextRelated(oldIter, oldPath, baseLength, indexPath,
								   indexLength, &oldRelation);
		bool newMore = NextRelated(newIter, newPath, baseLength, indexPath,
								   indexLength, &newRelation);

		if (!oldMore || !newMore)
		{
			return oldMore == newMore;
		}

		if (oldPath->len != newPath->len ||
			memcmp(oldPath->data, newPath->data, oldPath->len) != 0)
		{
			return false;
		}

		if (oldRelation == PathRelation_Ancestor &&
			BSON_ITER_HOLDS_DOCUMENT(oldIter) && BSON_ITER_HOLDS_DOCUMENT(newIter))
		{
			bson_iter_t oldChild, newChild;
			uint32_t childBase = oldPath->len;

			if (!bson_iter_recurse(oldIter, &oldChild) ||
				!bson_iter_recurse(newIter, &newChild) ||
				!LevelsEqualAtPath(&oldChild, &newChild, oldPath, newPath,
								   childBase, indexPath, indexLength))
			{
				return false;
			}
		}
		else if (!ElementBytesEqual(oldIter, newIter))
		{
			return false;
		}
	}
}


/*
 * The SubattrCompareFunc for DocumentDB's RUM indexes.  Each path is a
 * single SUBATTR_ELEM_OPAQUE element holding a dotted index path.  *cache
 * keeps the detoasted documents for the row, for the other indexes.
 */
typedef struct BsonCompareCache
{
	pgbson *oldDocument;
	pgbson *newDocument;
} BsonCompareCache;

static bool
BsonRumCompareAtPaths(Datum oldValue, Datum newValue, List *paths, void **cache)
{
	BsonCompareCache *documents = *cache;
	ListCell *cell;

	if (documents == NULL)
	{
		documents = palloc(sizeof(BsonCompareCache));
		documents->oldDocument = DatumGetPgBson(oldValue);
		documents->newDocument = DatumGetPgBson(newValue);
		*cache = documents;
	}

	foreach(cell, paths)
	{
		SubattrPathElem *elem = linitial((List *) lfirst(cell));
		bson_iter_t oldIter, newIter;
		StringInfoData oldPath, newPath;
		bool equal;

		Assert(elem->kind == SUBATTR_ELEM_OPAQUE);
		PgbsonInitIterator(documents->oldDocument, &oldIter);
		PgbsonInitIterator(documents->newDocument, &newIter);
		initStringInfo(&oldPath);
		initStringInfo(&newPath);
		equal = LevelsEqualAtPath(&oldIter, &newIter, &oldPath, &newPath, 0,
								  elem->key, strlen(elem->key));
		pfree(oldPath.data);
		pfree(newPath.data);
		if (!equal)
		{
			return false;
		}
	}

	return true;
}


static List *
AddPath(List *paths, const char *path, uint32_t length)
{
	SubattrPathElem *elem = palloc0(sizeof(SubattrPathElem));

	elem->kind = SUBATTR_ELEM_OPAQUE;
	elem->key = pnstrdup(path, length);
	return lappend(paths, list_make1(elem));
}


/*
 * The paths whose elements make an index column's terms, from its operator
 * class options, or NIL if they can't be named.
 */
static List *
IndexPathsFromOptions(bytea *options)
{
	BsonGinIndexOptionsBase *base = (BsonGinIndexOptionsBase *) options;
	uint32_t length;
	const char *path;

	switch (base->type)
	{
		case IndexOptionsType_SinglePath:
		{
			BsonGinSinglePathOptions *single = (BsonGinSinglePathOptions *) options;

			/* The root wildcard index ("$**") reads every path. */
			Get_Index_Path_Option(single, path, path, length);
			if (path == NULL || length == 0)
			{
				return NIL;
			}
			return AddPath(NIL, path, length);
		}

		case IndexOptionsType_Hashed:
		{
			BsonGinHashOptions *hashed = (BsonGinHashOptions *) options;

			Get_Index_Path_Option(hashed, path, path, length);
			return path == NULL || length == 0 ? NIL : AddPath(NIL, path, length);
		}

		case IndexOptionsType_Composite:
		{
			BsonGinCompositePathOptions *composite =
				(BsonGinCompositePathOptions *) options;
			List *paths = NIL;
			uint32_t pathCount;
			const char *spec;

			if (composite->wildcardPathIndex >= 0)
			{
				return NIL;
			}

			/* Laid out as GetIndexPathsFromOptions() reads it. */
			Get_Index_Path_Option(composite, compositePathSpec, spec, pathCount);
			for (uint32_t i = 0; i < pathCount; i++)
			{
				uint32_t pathLength;

				memcpy(&pathLength, spec, sizeof(uint32_t));
				if (pathLength == 0)
				{
					return NIL;
				}
				paths = AddPath(paths, spec + sizeof(uint32_t), pathLength);
				spec += sizeof(uint32_t) + pathLength + 1 + 1;
			}
			return paths;
		}

		default:
		{
			return NIL;
		}
	}
}


/*
 * amsubattrreads for the RUM indexes DocumentDB creates on its document
 * column.
 */
bool
DocumentDBRumSubattrReads(Relation index, int attnum, List **paths,
						  SubattrCompareFunc *compare)
{
	/* The operator class's input type; the index stores terms, not bson. */
	Oid typid = index->rd_opcintype[attnum - 1];
	bytea *options;

	if (typid != BsonTypeId() && typid != DocumentDBCoreBsonTypeId())
	{
		return false;
	}

	options = index->rd_opcoptions != NULL ? index->rd_opcoptions[attnum - 1] : NULL;
	if (options == NULL)
	{
		return false;
	}

	*paths = IndexPathsFromOptions(options);
	*compare = BsonRumCompareAtPaths;
	return *paths != NIL;
}


#endif
