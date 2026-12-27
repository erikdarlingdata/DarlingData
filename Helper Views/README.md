<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# Helper Views

This directory contains helper views and functions for diagnosing various SQL Server performance issues. These scripts are particularly useful for presentations and educational purposes, but can also be used in troubleshooting scenarios.

## Overview

The collection includes:
- Views for analyzing index sizes
- Functions for examining lock information
- Views for examining memory usage
- Procedures for testing tempdb performance

## Components

### WhatsUpIndexes View

A view that provides detailed information about index sizes in the current database.

**Functionality**:
- Displays database, schema, table, and index names
- Shows in-row pages size in MB
- Shows LOB (Large Object) pages size in MB
- Shows row-overflow pages size in MB
- Reports number of in-row used pages
- Displays row count for each partition of an index
- Shows the partition number in the last column. A partitioned index has one row per partition, so add up the rows of an index to get its total. An index that is not partitioned has one row, with partition number 1
- Filters out system objects and table-valued functions

Usage:
```sql
SELECT
    w.*
FROM dbo.WhatsUpIndexes AS w
ORDER BY
    w.in_row_pages_mb DESC;
```

### WhatsUpLocks Function

A table-valued function that provides information about locks taken by specific sessions.

| Parameter Name | Data Type | Default Value | Description |
|----------------|-----------|---------------|-------------|
| @spid | integer | none | Session ID to examine. Pass NULL to return information for all sessions |
| @outsider | bit | 'false' | Applies only when @spid is not NULL. If 'false', returns only the locks that belong to the current request and transaction of the calling session. If 'true', also returns locks for @spid from other requests and transactions |

**Functionality**:
- Shows only locks held in the current database, so run it in the database you want to look at
- Displays session ID and blocking session ID information
- Shows lock modes, resource types, and lock status
- Identifies locked objects and associated index names
- Lists locks that do not belong to an object (for example APPLICATION and METADATA locks) with a NULL locked_object
- Counts different lock types (HOBT, object, page, and row locks)
- Reports total lock count
- Shows the active request that sys.dm_tran_locks reports as the owner of the locks in the last column (request_id). A session with several active requests (MARS) can have rows for more than one request, and blocked_by is for the request in the row. request_id is NULL and blocked_by is 0 when the owning request is no longer active, for example for a sleeping session with an open transaction

Usage:
```sql
-- Check locks for a specific session
-- A function call has no parameter names, so use DEFAULT to take the default for @outsider
SELECT
    wul.*
FROM dbo.WhatsUpLocks(51, DEFAULT) AS wul;

-- Check locks for a specific session, including locks from its other requests and transactions
SELECT
    wul.*
FROM dbo.WhatsUpLocks(51, 'true') AS wul;

-- Check locks for all sessions
SELECT
    wul.*
FROM dbo.WhatsUpLocks(NULL, DEFAULT) AS wul;
```

### WhatsUpMemory View

A view that examines what's in SQL Server memory.

**Functionality**:
- Shows database, schema, object, and index information
- Counts only the pages cached for the current database
- Calculates in-row pages in MB (for data types 1 and 3)
- Calculates LOB pages in MB (for data type 2)
- Reports total buffer cache pages

Usage:
```sql
SELECT
    wum.*
FROM dbo.WhatsUpMemory AS wum
ORDER BY
    wum.buffer_cache_pages_total DESC;
```

### tempdb_tester Procedure

A stored procedure that generates semi-random tempdb activity, useful for testing and demonstration purposes.

**Functionality**:
- Creates a temporary table with approximately 10,000 rows
- Performs various DML operations (UPDATE, DELETE, INSERT)
- Uses RECOMPILE hint for optimal execution plans

Usage:
```sql
EXECUTE dbo.tempdb_tester;
```

## Warning

Some of these scripts (particularly WhatsUpMemory) may cause performance issues if run on busy production servers. Use with caution, especially on servers with large amounts of memory.

Copyright 2027 Darling Data, LLC  
Released under MIT license
