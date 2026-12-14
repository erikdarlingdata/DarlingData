<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# Install-All

This directory contains tools to merge all the Darling Data stored procedures into a single installation file.

## Overview

Instead of installing each stored procedure individually, you can use the DarlingData.sql file to install all procedures at once. A GitHub Action builds this file with the Merge-All.ps1 PowerShell script after each merge to the main branch.

## Components

1. **DarlingData.sql**: A merged file containing all stored procedures from the repository
2. **Merge-All.ps1**: PowerShell script that generates the DarlingData.sql file. The GitHub Action runs it. You can also run it on your own machine.

## Included Stored Procedures

The DarlingData.sql file includes all of the following stored procedures:

| Procedure | Description | Source |
|-----------|-------------|--------|
| [sp_CompareQueryVariants](../sp_CompareQueryVariants) | Compares rewrites of a query for the same results and for speed | [Link](../sp_CompareQueryVariants) |
| [sp_HealthParser](../sp_HealthParser) | Analyzes the system health extended event for performance information | [Link](../sp_HealthParser) |
| [sp_HumanEvents](../sp_HumanEvents) | Makes extended events easy to use for common scenarios | [Link](../sp_HumanEvents) |
| [sp_HumanEventsBlockViewer](../sp_HumanEvents) | Analyzes blocked process reports | [Link](../sp_HumanEvents) |
| [sp_IndexCleanup](../sp_IndexCleanup) | Identifies unused and duplicate indexes | [Link](../sp_IndexCleanup) |
| [sp_LogHunter](../sp_LogHunter) | Searches SQL Server error logs for important messages | [Link](../sp_LogHunter) |
| [sp_PerfCheck](../sp_PerfCheck) | Comprehensive SQL Server performance health check | [Link](../sp_PerfCheck) |
| [sp_PressureDetector](../sp_PressureDetector) | Detects CPU and memory pressure in SQL Server | [Link](../sp_PressureDetector) |
| [sp_QueryReproBuilder](../sp_QueryReproBuilder) | Generates executable reproduction scripts from Query Store data | [Link](../sp_QueryReproBuilder) |
| [sp_QuickieCache](../sp_QuickieCache) | High-impact query detection from the plan cache using Pareto analysis | [Link](../sp_QuickieCache) |
| [sp_QuickieStore](../sp_QuickieStore) | Fast and configurable way to navigate Query Store data | [Link](../sp_QuickieStore) |

## Usage

### Using the Pre-Generated File

Simply run the DarlingData.sql script in SQL Server Management Studio to install all stored procedures at once.

The monthly releases are the stable way to install. The copy of DarlingData.sql on the main branch is current as of the last merge to main. The copy on the dev branch is out of date on purpose.

To try a fix before the next release, download DarlingData.sql from the [dev-latest pre-release](https://github.com/erikdarlingdata/DarlingData/releases/tag/dev-latest). It is rebuilt on every push to dev that changes a .sql file, and it holds the current dev build.

### Generating a Fresh Copy

You only need this to test local changes before the GitHub Action runs. The GitHub Action rebuilds DarlingData.sql on main, so a pull request must not change this file. Do not commit the result of this script.

The script overwrites Install-All/DarlingData.sql in your clone. Before you commit, undo that change with `git checkout -- Install-All/DarlingData.sql`.

To generate a fresh copy of the DarlingData.sql file on your machine:

1. Make sure you have PowerShell installed
2. Navigate to the Install-All directory in PowerShell
3. Run the script:

```powershell
.\Merge-All.ps1
```

The script will:
1. Find all sp_* directories
2. Skip sp_WhoIsActive and sp_QueryStoreCleanup directories
3. Get all sp_* files (skipping agent job files)
4. Combine them into a single file
5. Add a compile date header
6. Save as DarlingData.sql

## Note

The WhoIsActive Logging procedures are not included in this file, as they have a different installation process and depend on Adam Machanic's sp_WhoIsActive.

sp_QueryStoreCleanup is also not included, as it is a destructive procedure that removes queries from Query Store. Install it separately from the [sp_QueryStoreCleanup](../sp_QueryStoreCleanup) directory.

Copyright 2027 Darling Data, LLC  
Released under MIT license