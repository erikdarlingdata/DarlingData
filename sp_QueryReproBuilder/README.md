<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# sp_QueryReproBuilder

This procedure extracts queries and their parameters from SQL Server Query Store and generates executable reproduction scripts that you can run in a new query window.

It's designed to make it easy to reproduce query performance issues by capturing the query text, parameter values, and execution context (SET options, language, date format, etc.) from Query Store.

The big upside of using this stored procedure is that you get ready-to-run scripts that include:
* Query text with parameter declarations removed
* Actual parameter values from the query plan
* Context settings (ANSI options, language, date format, etc.)
* Warnings about potential reproduction obstacles (temp tables, OPTION(RECOMPILE), etc.)
* Embedded constants extracted from plans using parameter embedding optimization

You can filter queries by plan_id or query_id, and optionally specify a date range.

## Parameters

| parameter_name         | data_type          | description                                                           | valid_inputs                                       | defaults                         |
|------------------------|--------------------|-----------------------------------------------------------------------|----------------------------------------------------|----------------------------------|
| @database_name         | sysname            | the name of the database you want to look at query store in           | a database name with query store enabled           | NULL; current database if NULL   |
| @start_date            | datetimeoffset(7)  | the begin date of your search. No offset (or +00:00) means server local time. Any other offset is used as given. Converted to UTC internally.    | January 1, 1753, through December 31, 9999         | the last seven days, or the seven days before @end_date if you set only @end_date |
| @end_date              | datetimeoffset(7)  | the end date of your search. No offset (or +00:00) means server local time. Any other offset is used as given. Converted to UTC internally.      | January 1, 1753, through December 31, 9999         | NULL                             |
| @include_plan_ids      | nvarchar(4000)     | a list of plan ids to search for                                      | a string; comma separated for multiple ids         | NULL                             |
| @include_query_ids     | nvarchar(4000)     | a list of query ids to search for                                     | a string; comma separated for multiple ids         | NULL                             |
| @include_query_hashes  | nvarchar(4000)     | a list of query hashes to search for                                  | a string; comma separated for multiple hashes      | NULL                             |
| @include_plan_hashes   | nvarchar(4000)     | a list of query plan hashes to search for                             | a string; comma separated for multiple hashes      | NULL                             |
| @include_sql_handles   | nvarchar(4000)     | a list of statement or batch sql handles to search for                                   | a string; comma separated for multiple handles     | NULL                             |
| @ignore_plan_ids       | nvarchar(4000)     | a list of plan ids to ignore                                          | a string; comma separated for multiple ids         | NULL                             |
| @ignore_query_ids      | nvarchar(4000)     | a list of query ids to ignore                                         | a string; comma separated for multiple ids         | NULL                             |
| @ignore_query_hashes   | nvarchar(4000)     | a list of query hashes to ignore                                      | a string; comma separated for multiple hashes      | NULL                             |
| @ignore_plan_hashes    | nvarchar(4000)     | a list of query plan hashes to ignore                                 | a string; comma separated for multiple hashes      | NULL                             |
| @ignore_sql_handles    | nvarchar(4000)     | a list of statement or batch sql handles to ignore                                       | a string; comma separated for multiple handles     | NULL                             |
| @procedure_schema      | sysname            | the schema of the procedure you're searching for                      | a valid schema in your database                    | NULL; dbo if NULL and procedure name is not NULL |
| @procedure_name        | sysname            | the name of the programmable object you're searching for              | a valid programmable object in your database       | NULL                             |
| @query_text_search     | nvarchar(4000)     | query text to search for; matched with LIKE, so % is always a wildcard, and _ [ ] are wildcards unless @escape_brackets = 1                            | a string; leading and trailing wildcards will be added if missing | NULL                             |
| @query_text_search_not | nvarchar(4000)     | query text to exclude; matched with LIKE, so % is always a wildcard, and _ [ ] are wildcards unless @escape_brackets = 1                               | a string; leading and trailing wildcards will be added if missing | NULL                             |
| @escape_brackets | bit | set to 1 to treat [, ], and _ as literal characters in @query_text_search and @query_text_search_not | 0 or 1 | 0 |
| @escape_character | nchar(1) | the escape character for @escape_brackets | one character; SQL standard is backslash | \ |
| @top                   | bigint             | the number of plans you want to pull back, most recently executed first | a positive integer between 1 and 9,223,372,036,854,775,807 | 10, or every matching plan when an @include_ list or @procedure_name is given |
| @include_maintenance   | bit                | set this bit to 1 to keep index and statistics maintenance plans (index builds, online index plans, statistics updates, StatMan, DBCC) in the result set | 0 or 1 | 0 |
| @query_plan_xml | xml                | a single query plan XML to process directly, bypassing Query Store    | a valid ShowPlanXML document; when supplied, all Query Store filters are ignored | NULL                             |
| @help                  | bit                | return available parameter details, etc.                              | 0 or 1                                             | 0                                |
| @debug                 | bit                | prints dynamic sql, statement length, parameter and variable values   | 0 or 1                                             | 0                                |
| @version               | varchar(30)        | OUTPUT; for support                                                   | none; OUTPUT                                       | none; OUTPUT                     |
| @version_date          | datetime           | OUTPUT; for support                                                   | none; OUTPUT                                       | none; OUTPUT                     |

On SQL Server 2022 and later and Azure a local date gets the UTC offset in effect on that date. Older versions do the same when they can read the time zone name from the Windows registry with `xp_regread`. With daylight saving turned off in Windows, today's offset is right for every date, and they use it. On Linux, or without permission for `xp_regread`, they use today's offset too, so a date on the other side of a daylight saving change can be an hour off. When that can matter, a message says so. A date with its UTC offset, like `'2026-07-01 09:00 -07:00'`, is always exact.

## Examples

```sql
-- Basic execution: repro scripts for the 10 most recently executed plans in the last 7 days
EXECUTE dbo.sp_QueryReproBuilder;

-- Generate repro scripts for specific plan IDs
EXECUTE dbo.sp_QueryReproBuilder
    @include_plan_ids = '12345,67890';

-- Generate repro scripts for specific query IDs
EXECUTE dbo.sp_QueryReproBuilder
    @include_query_ids = '100,200,300';

-- Exclude specific plan IDs
EXECUTE dbo.sp_QueryReproBuilder
    @ignore_plan_ids = '999,888';

-- Search by query hash, query plan hash, or sql handle
EXECUTE dbo.sp_QueryReproBuilder
    @include_query_hashes = '0x2D3C7F502BA2AEE9';

-- Include filters intersect (AND across filters, OR within a list): this
-- returns only plan 12345 when it belongs to query 100, not every plan for
-- that query
EXECUTE dbo.sp_QueryReproBuilder
    @include_query_ids = '100',
    @include_plan_ids = '12345';

-- Exclude by plan hash or sql handle (ignore filters exclude/union)
EXECUTE dbo.sp_QueryReproBuilder
    @ignore_plan_hashes = '0xEF890B52AACFA367';

-- Filter by date range
EXECUTE dbo.sp_QueryReproBuilder
    @start_date = '2025-01-01',
    @end_date = '2025-01-31';

-- Search for queries from a specific procedure
EXECUTE dbo.sp_QueryReproBuilder
    @procedure_schema = 'dbo',
    @procedure_name = 'usp_GetCustomerOrders';

-- Search for queries containing specific text
EXECUTE dbo.sp_QueryReproBuilder
    @query_text_search = 'SELECT * FROM Orders';

-- Exclude queries containing specific text
EXECUTE dbo.sp_QueryReproBuilder
    @query_text_search_not = 'temp table';

-- Combine multiple filters
EXECUTE dbo.sp_QueryReproBuilder
    @include_query_ids = '500',
    @start_date = '2025-01-15',
    @end_date = '2025-01-20',
    @query_text_search = 'Products';
```

## Output

The procedure returns multiple result sets:

### Main Results
The primary result set contains:
* **table_name**: Always `results`
* **database_name**: The database the query came from
* **executable_query**: Clickable XML containing the ready-to-run query script (click to view formatted)
* **embedded_constants**: For queries with OPTION(RECOMPILE), shows literal values embedded in the plan
* **parameter_values**: The compiled parameter values from the plan
* **query_id/plan_id**: Identifiers to correlate back to Query Store
* **all_plan_ids**: All of the plan ids for the query
* **compatibility_level**: The database compatibility level of the plan
* **object_name**: The name of the object that the query belongs to, if any
* **query_sql_text_clickable**: The original query text from Query Store (clickable XML)
* **query_plan**: The query execution plan (clickable XML)
* Runtime statistics: duration, CPU, degree of parallelism, memory, row counts, logical reads, logical writes, physical reads (MB) and the number of physical reads (SQL Server 2017 and later). The numbers are those of whole Query Store intervals: an interval that overlaps the search window counts in full
* Wait statistics broken down by category

### Warnings
Warnings are displayed in the executable_query script header and indicate potential issues with reproduction:
* **temp table**: Query uses temporary tables that may need to be created
* **table variable**: Query uses table variables that may need to be created
* **IF or WHILE condition**: Query Store keeps only the condition, so the repro adds `SELECT 1;` after it and writes `IF` in place of `WHILE`
* **RETURN statement**: The repro uses `SELECT` in place of `RETURN`
* **cursor declaration**: The repro only declares the cursor. Run its `SELECT` by itself, or add `OPEN` and `FETCH`
* **cursor variable and WHERE CURRENT OF**: The repro does not declare or open the cursor that the statement needs
* **trigger tables**: The query reads `inserted` or `deleted`, which exist only inside a trigger
* **parameter embedding optimization**: Query uses OPTION(RECOMPILE) with embedded constants
* **multiple statements in plan**: A plan passed in `@query_plan_xml` holds more than one statement with a query plan. The repro is the first one
* **object header in statement text**: A plan passed in `@query_plan_xml` has a statement text that starts with `CREATE PROCEDURE`, `CREATE FUNCTION`, or `CREATE TRIGGER`. Running the repro would create the object, so remove the header up to the `AS`
* **plan too large for XML parsing**: Query plan couldn't be cast to XML
* **encrypted module**: Query is from an encrypted module
* **restricted text**: Query text is restricted (contains passwords or sensitive information)
* **missing parameter values**: Parameters declared in the query text were not found in the plan. Their value is set to ? and must be filled in by hand
* **truncated parameter value**: A compiled parameter value is as long as a plan keeps, and its type can hold more. It was probably cut off
* **parameter value not in plan**: The plan holds no usable value: one too long for the plan or encrypted, an image value, or a cut vector value. It is ? and must be typed in
* **OPTIMIZE FOR value**: The query has OPTIMIZE FOR with a value for this parameter, so the repro has the hint's value. Query Store does not keep the one that the query ran with
* **changed parameter value**: The procedure or other module assigns to this parameter, so the query may have run with another value than the one in the repro. For a plan passed in `@query_plan_xml`, a statement in the plan does. Modules over 1 MB of text (1,048,576 characters) are not checked. Modules with a definition that your login can't see are not checked either: a message names each one, and VIEW DEFINITION on it, or in the database, fixes that. A module that was dropped is not checked and not named
* **spatial parameter SRID**: A geography or geometry parameter value is in the plan as text with no SRID. The repro uses the type default (4326 for geography, 0 for geometry). If the original was different, set the SRID by hand
* **sql_variant parameter**: A sql_variant parameter value is in the plan as text with no base type. The repro binds it as nvarchar. If the original was another type, such as int or datetime, change it by hand
* **dispatcher plan**: The plan is a dispatcher plan for parameter sensitive plan optimization. No executable query can be made for it, so the warning lists the variant query ids to use
* **no usable plan**: No statement in a plan passed in `@query_plan_xml` has a query plan that the script can use, so it holds the first statement. Pass the plan of the statement you want
* **dispatcher statement**: A statement of a plan passed in `@query_plan_xml` is a parameter sensitive plan dispatcher with no query plan, so the script is not of it. Pass the plan of one of its variants
* **local variables**: A plan passed in `@query_plan_xml` has no parameter list, and its statement text uses variables. Declare them by hand
* **parameters not in plan**: A statement of a module uses parameters that its plan does not list. The repro declares them with their types from the module. Their value is ? and must be filled in by hand
* **undeclared variables**: The statement uses variables that the script does not declare. The warning names them. Declare them by hand
* **PSP variant**: The query is a parameter sensitive plan variant. The PLAN PER VALUE hint in the query text was removed from the repro
* **control characters**: The query text has control characters or other characters that XML cannot show (U+FFFE, U+FFFF, half of a surrogate pair). They were replaced with ? in the repro
* **end mark**: The query text or a parameter value has `?>`, which would end the clickable XML. It was written as `? >` in the repro
* **default schema**: Names of tables, views, synonyms, or table functions without a schema were read in a default schema other than `dbo`
* **rowcount**: The query ran under `SET ROWCOUNT`. Query Store does not keep the number
* **hints and plan guides**: The original had a Query Store hint, a plan guide, or a forced plan, which the repro gets only when SQL Server sees it as the same query with the same settings. Compare the plans, and add the hints by hand if they are missing
* **internal query**: The query is an internal statistics update (StatMan), a full-text index population query, or a statement that SQL Server runs itself while it changes a table (its text starts with `(Dummy int)`). The repro fails, because only SQL Server can run it
* **declarations from plan**: The query text has no parameter declarations, so the repro declares the parameters from the plan. Local variables must be declared by hand

### Additional Result Sets (only with @debug = 1)
* **#query_parameters**: Extracted parameters with names, data types, and compiled values
* **#embedded_constants**: Constants extracted from plans using parameter embedding
* **#reproduction_warnings**: All warnings for all plans
* All Query Store tables populated during execution (runtime stats, plans, queries, context settings, wait stats, etc.)

## Notes

* `@include_sql_handles` and `@ignore_sql_handles` take a `statement_sql_handle`, or the `sql_handle` of a batch or module, as in `sys.dm_exec_query_stats`. A batch handle matches every statement of the batch or module. Query Store keeps only the batch handle of the last compile of a query. When the same statement was compiled later in another batch, or the module was changed, the older handle matches nothing: use the `statement_sql_handle`.
* By default the procedure returns 10 plans (set @top to change that). When you name plans or queries with an @include_ list or @procedure_name, every match comes back. A message names the plan and query ids from your lists that are in Query Store but have no runtime stats in the time window. Index and statistics maintenance plans, and the procedure's own statements, are left out unless you name plans or queries or set @include_maintenance = 1.
* The **executable_query** column is displayed as XML with a processing instruction wrapper (`<?_ ... ?>`). Click on it in SSMS to view the formatted, executable script.
* For queries with parameters, the script generates `EXECUTE sys.sp_executesql` statements with proper parameter declarations and values.
* For queries without parameters, the script contains just the query text with context settings.
* Context settings (SET options) are decoded from binary and included in the script to match the original execution environment.
* For queries using OPTION(RECOMPILE), parameter values are embedded in the plan as constants. These are extracted separately and displayed in the **embedded_constants** column.
* Plans too large to cast to XML will have parameters extracted using string parsing on the ParameterList fragment.
* SQL Server writes a control character in a parameter value as ? in the plan, so check a string value that has a ? in it.
* With `@query_plan_xml`, the repro is the first statement that has a query plan, so the `CREATE PROCEDURE` header and `SET` statements at the top of a cached procedure plan are skipped. The `SET` options come from the plan. A plan does not carry the language, date format, or first day of the week, so the repro leaves those out.

## Plans passed in @query_plan_xml

- The script is built for the first statement with its own query plan that is not an IF or WHILE condition or a cursor, with that statement's parameters.
- A parameter with no compiled value gets its runtime value when the plan has one (actual plans), with a warning. With neither, it is ?.
- A plan holds only the first 3,999 characters of a statement. A warning says so when the text is that long.
- With the whole plan of a procedure or batch, a warning names each parameter that an earlier statement assigns to. In a WHILE loop, a later statement of the same loop counts too. An assignment after the first 3,999 characters of a statement is not seen.
- There is no such warning for the plan of one statement, which holds nothing about the statements before it, or for dynamic SQL that assigns to its own parameter when it comes from Query Store or from the plan of one statement.
- A BEGIN that opens a block, BEGIN TRY, BEGIN CATCH, END, END TRY, END CATCH, or ELSE before the statement is left out of the script.
- Without `@database_name`, the script uses the database that the objects in the plan are in, when that is one database that can be used here, and the statement names one of its tables or the current database is a system database. Otherwise it uses the current database. A warning names both databases when they differ, and says that the database is a guess when the plan does not give one. On Azure SQL Database there is no `USE`, only the warning.
- `embedded_constants` holds the constants of the statement that the script is for, not of the other statements.
- The numbers in the row come from an actual plan (elapsed and CPU time, degree of parallelism, memory, rows, one execution) and are NULL when the plan does not hold them, as are the execution times.

## Resources
* [Blog post](https://www.erikdarling.com/sp_queryreprobuilder/)
