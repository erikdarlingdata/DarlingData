<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# sp_WhoIsActive Logging

This toolkit automates the collection and management of SQL Server activity data using Adam Machanic's popular sp_WhoIsActive stored procedure. It creates a comprehensive logging framework that captures server activity in daily tables and provides useful views for analysis.

## Overview

The sp_WhoIsActive Logging toolkit consists of several components:

1. **Daily Table Creation**: Automatically creates tables named WhoIsActive_YYYYMMDD to store server activity data
2. **Data Collection**: Executes sp_WhoIsActive and logs output to the daily tables
3. **Data Retention**: Automatically manages retention by removing tables older than a specified period
4. **Analysis Views**: Creates views for querying across all tables and analyzing blocking chains
5. **Automated Collection**: Includes an Agent job for scheduling regular collection (default: every minute)

## Prerequisites

- Adam Machanic's sp_WhoIsActive stored procedure must be installed
  - If you need to get or update: [https://github.com/amachanic/sp_whoisactive](https://github.com/amachanic/sp_whoisactive)
  - If you get an error about @get_memory_info parameter, you need to update sp_WhoIsActive

## Components

The toolkit includes four scripts that should be executed in order, all in the same database:

1. **01 sp_WhoIsActive Logging Views.sql**: Creates the stored procedure that manages the views
2. **02 sp_WhoIsActiveLogging Main.sql**: Creates the main logging procedure
3. **03 sp_WhoIsActiveLogging_Retention.sql**: Creates the data retention procedure
4. **04 sp_WhoIsActive Logging Agent Job.sql**: Creates the SQL Agent job for automated collection

## Stored Procedures

### sp_WhoIsActiveLogging_Main

The main procedure that handles data collection and table management.

| Parameter Name | Data Type | Default Value | Description |
|----------------|-----------|---------------|-------------|
| @RetentionPeriod | integer | 10 | Number of days to keep data. Must be 1 or more: 0 or a negative number raises an error and drops nothing |

### sp_WhoIsActiveLogging_Retention

Handles the removal of tables older than the specified retention period.

- Only tables in the dbo schema named exactly WhoIsActive_YYYYMMDD, where YYYYMMDD is a valid date, are dropped. A copy with another name (for example WhoIsActive_20260101_archive) or in another schema is kept
- The day in the table name decides, not the date the table was created. A table is kept until its whole day is outside the retention period, so with 10 days you have the current day and the 10 days before it
- When tables are dropped, the views are refreshed

| Parameter Name | Data Type | Default Value | Description |
|----------------|-----------|---------------|-------------|
| @RetentionPeriod | integer | 10 | Number of days to keep data. Must be 1 or more: 0 or a negative number raises an error and drops nothing |

### sp_WhoIsActiveLogging_CreateViews

Creates two views for data analysis (no parameters):
- **dbo.WhoIsActive**: UNION ALL of all tables with a name that starts with WhoIsActive_YYYYMMDD, which includes copies such as WhoIsActive_20260101_archive
- **dbo.WhoIsActive_blocking**: Recursive CTE that traverses blocking chains, indented by blocking depth

If there are no logging tables, the views can't be created or refreshed, and the procedure prints a message that says so. Views that were there before can't be queried until sp_WhoIsActiveLogging_Main runs again.

## Usage Examples

```sql
-- Run the main logging procedure with default retention (10 days)
EXECUTE dbo.sp_WhoIsActiveLogging_Main;

-- Run the main logging procedure with custom retention (30 days)
EXECUTE dbo.sp_WhoIsActiveLogging_Main
    @RetentionPeriod = 30;

-- Manually run the retention procedure to clean up old tables
EXECUTE dbo.sp_WhoIsActiveLogging_Retention
    @RetentionPeriod = 15;

-- Recreate the views (useful after adding new tables)
EXECUTE dbo.sp_WhoIsActiveLogging_CreateViews;
```

## Notes

- The procedures, tables, views, and Agent job all use the database that you run the scripts in. To use a database other than master, select it before you run each of the four scripts. There is nothing to edit
- SQL Server runs a copy of these procedures in master before a copy in another database. To move from master to another database, drop the procedures in master first
- If the Agent job is already there, delete it before you run script 04 again. Script 04 sets the database that the job runs in
- New tables are created daily with the format WhoIsActive_YYYYMMDD
- The Agent job runs on a one-minute schedule by default
- Views are automatically refreshed when new tables are created
- Old tables are automatically dropped based on the retention period

Copyright 2027 Darling Data, LLC  
Released under MIT license