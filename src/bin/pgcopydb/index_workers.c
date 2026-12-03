/*
 * src/bin/pgcopydb/index_workers.c
 *   Share a table's CPU budget as parallel workers across its index builds.
 *
 * Licensed under the PostgreSQL License.
 *
 */
#include <stdlib.h>
#include <string.h>

#include "defaults.h"
#include "index_workers.h"
#include "log.h"


/*
 * index_workers_allocate shares workersFree parallel workers across the
 * eligible index builds in proportion to their size, at most maxPerBuild each,
 * and writes each build's share to workersOut (0 for builds not eligible).
 *
 * Each pass shares what is left across the builds that are not capped yet:
 * the floor of each proportional share first, then one more worker to the
 * largest remainders. Workers that a cap leaves unused go to the other builds
 * in the next pass. When no eligible build has a known size, they all count
 * as the same size.
 */
bool
index_workers_allocate(const int64_t *bytes,
					   const bool *eligible,
					   int count,
					   int workersFree,
					   int maxPerBuild,
					   int *workersOut)
{
	memset(workersOut, 0, count * sizeof(int));

	if (count == 0 || workersFree <= 0 || maxPerBuild <= 0)
	{
		return true;
	}

	bool anySize = false;

	for (int i = 0; i < count; i++)
	{
		if (eligible[i] && bytes[i] > 0)
		{
			anySize = true;
		}
	}

	bool *open = (bool *) calloc(count, sizeof(bool));
	double *remainder = (double *) calloc(count, sizeof(double));

	if (open == NULL || remainder == NULL)
	{
		log_error(ALLOCATION_FAILED_ERROR);
		free(open);
		free(remainder);
		return false;
	}

	for (int i = 0; i < count; i++)
	{
		open[i] = eligible[i] && (!anySize || bytes[i] > 0);
	}

	int remaining = workersFree;

	while (remaining > 0)
	{
		double weight = 0;

		for (int i = 0; i < count; i++)
		{
			if (open[i])
			{
				weight += anySize ? (double) bytes[i] : 1.0;
			}
		}

		if (weight == 0)
		{
			break;
		}

		int given = 0;

		for (int i = 0; i < count; i++)
		{
			remainder[i] = -1;

			if (open[i])
			{
				double share =
					remaining * (anySize ? (double) bytes[i] : 1.0) / weight;
				int floorShare = (int) share;

				workersOut[i] += floorShare;
				remainder[i] = share - floorShare;
				given += floorShare;
			}
		}

		/* hand the rest out one by one, largest remainder (then size) first */
		for (int left = remaining - given; left > 0; left--)
		{
			int best = -1;

			for (int i = 0; i < count; i++)
			{
				if (remainder[i] < 0)
				{
					continue;
				}

				if (best == -1 ||
					remainder[i] > remainder[best] ||
					(remainder[i] == remainder[best] && bytes[i] > bytes[best]))
				{
					best = i;
				}
			}

			if (best == -1)
			{
				break;
			}

			workersOut[best] += 1;
			remainder[best] = -1;
		}

		/* cap the builds over maxPerBuild, and share again what they free */
		bool capped = false;

		for (int i = 0; i < count; i++)
		{
			if (open[i] && workersOut[i] >= maxPerBuild)
			{
				capped = capped || workersOut[i] > maxPerBuild;
				workersOut[i] = maxPerBuild;
				open[i] = false;
			}
		}

		int assigned = 0;

		for (int i = 0; i < count; i++)
		{
			assigned += workersOut[i];
		}

		remaining = workersFree - assigned;

		if (!capped)
		{
			break;
		}
	}

	free(open);
	free(remainder);

	return true;
}
