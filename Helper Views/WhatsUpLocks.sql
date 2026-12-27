SET ANSI_NULLS ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET QUOTED_IDENTIFIER ON;
SET NUMERIC_ROUNDABORT OFF;
SET IMPLICIT_TRANSACTIONS OFF;
SET STATISTICS TIME, IO OFF;
GO

/*
This is a helper function I use in some of my presentations to look at locks taken.
It's definitely not a replacement for sp_WhoIsActive, it just gives me what I care about at the moment.

https://code.erikdarling.com

Copyright (c) 2027 Darling Data, LLC
https://www.erikdarling.com/

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction,
including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:
The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
*/

IF OBJECT_ID(N'dbo.WhatsUpLocks', N'IF') IS NULL
BEGIN
    DECLARE
        @fsql nvarchar(MAX) = N'
    CREATE FUNCTION
        dbo.WhatsUpLocks()
    RETURNS TABLE
    AS
    RETURN
    SELECT
        x = 138;';

    PRINT @fsql;
    EXECUTE (@fsql);
END;
GO

ALTER FUNCTION
    dbo.WhatsUpLocks
(
    @spid integer,
    @outsider bit = 'false'
)
RETURNS
    table
AS
RETURN
SELECT TOP (9223372036854775807)
      dtl.request_session_id,
      blocked_by =
          ISNULL
          (
              der.blocking_session_id,
              0
          ),
      dtl.request_mode,
      l.locked_object,
      index_name = ISNULL(i.name, N'OBJECT'),
      dtl.resource_type,
      dtl.request_status,
      dtl.request_owner_type,
      hobt_lock_count =
          SUM
          (
              CASE
                  WHEN p.hobt_id IS NOT NULL
                  THEN dtl.lock_count
                  ELSE 0
              END
          ),
      object_locks =
          SUM
          (
              CASE
                  WHEN dtl.resource_type = N'OBJECT'
                  THEN dtl.lock_count
                  ELSE 0
              END
          ),
      page_locks =
          SUM
          (
              CASE
                  WHEN dtl.resource_type = N'PAGE'
                  THEN dtl.lock_count
                  ELSE 0
              END
          ),
      row_locks =
          SUM
          (
              CASE
                  WHEN dtl.resource_type IN (N'RID', N'KEY')
                  THEN dtl.lock_count
                  ELSE 0
              END
          ),
      total_locks = SUM(dtl.lock_count),
      der.request_id
  FROM
  (
      SELECT
          dtl.request_session_id,
          dtl.request_request_id,
          dtl.request_mode,
          dtl.resource_type,
          dtl.request_status,
          dtl.request_owner_type,
          dtl.resource_associated_entity_id,
          lock_count = COUNT_BIG(*)
      FROM sys.dm_tran_locks AS dtl
          WITH(NOLOCK)
      WHERE (dtl.request_session_id = @spid OR @spid IS NULL)
      AND   (dtl.request_request_id = CURRENT_REQUEST_ID() OR @spid IS NULL OR @outsider = 'true')
      AND   (dtl.request_owner_id = CURRENT_TRANSACTION_ID() OR @spid IS NULL OR @outsider = 'true')
      AND    dtl.resource_type <> N'DATABASE'
      /*sys.dm_tran_locks is server-wide, but the joins below use this database's catalog*/
      AND    dtl.resource_database_id = DB_ID()
      GROUP BY
          dtl.request_session_id,
          dtl.request_request_id,
          dtl.request_mode,
          dtl.resource_type,
          dtl.request_status,
          dtl.request_owner_type,
          dtl.resource_associated_entity_id
  ) AS dtl
  /*a session can have several requests, so match the one that owns the lock*/
  LEFT JOIN sys.dm_exec_requests AS der
      WITH(NOLOCK)
    ON  der.session_id = dtl.request_session_id
    AND der.request_id = dtl.request_request_id
  LEFT JOIN sys.partitions AS p
      WITH(NOLOCK)
    ON dtl.resource_associated_entity_id = p.hobt_id
  OUTER APPLY
  (
      SELECT TOP (1)
          locked_object = ao.name
      FROM sys.all_objects AS ao
          WITH(NOLOCK)
      WHERE dtl.resource_type = N'OBJECT'
      AND   dtl.resource_associated_entity_id = ao.object_id

      UNION ALL

      SELECT TOP (1)
          locked_object = ao.name
      FROM sys.all_objects AS ao
          WITH(NOLOCK)
      WHERE dtl.resource_type <> N'OBJECT'
      AND   p.object_id = ao.object_id
  ) AS l
  OUTER APPLY
  (
      SELECT TOP (1)
          i.name
      FROM sys.indexes AS i
          WITH(NOLOCK)
      WHERE i.object_id = p.object_id
      AND   i.index_id = p.index_id
  ) AS i
  /*locks that do not resolve to an object (APPLICATION, METADATA) have a NULL locked_object, keep them*/
  WHERE ISNULL(l.locked_object, N'') <> N'WhatsUpLocks'
  GROUP BY
      dtl.request_session_id,
      der.request_id,
      der.blocking_session_id,
      dtl.resource_type,
      dtl.request_mode,
      dtl.request_status,
      dtl.request_owner_type,
      l.locked_object,
      i.name
  ORDER BY
      dtl.request_session_id,
      l.locked_object,
      index_name,
      total_locks DESC;
