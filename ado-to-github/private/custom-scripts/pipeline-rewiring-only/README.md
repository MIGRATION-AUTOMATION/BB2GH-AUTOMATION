# 🚀 Azure DevOps pipeline rewiring with github repository

## Stage Execution Details

There are 2 stages. First stage gathers pre-requisites and Second stage performs rewiring.

### Stage 1️⃣: Prerequisite Validation
Performs validation checks to:

- Verify `bash/repos_with_status.csv` or `bash/pipelines.csv` exist.

### Stage 2️⃣: Pipeline Rewiring
Executes `4_rewire_pipeline.sh` (operates on successfully migrated repos only) to:

- Rewire Azure DevOps pipelines to point to GitHub repositories via service connection

###  CSV Configuration Files

Edit two CSV template files in the `bash/` directory to define your migration scope:

**`bash/pipelines.csv`** - Pipelines to rewire 

| Column | Description |
|--------|-------------|
| `org` | Azure DevOps organization name |
| `teamproject` | Azure DevOps project name |
| `repo` | Azure DevOps repository name (cross-references with repos.csv) |
| `pipeline` | Pipeline name/path (e.g., `\my-pipeline-ci`) |
| `url` | Pipeline URL (for reference) |
| `serviceConnection` | GitHub service connection ID (see Prerequisite #1) |
| `github_org` | Target GitHub organization |
| `github_repo` | Target GitHub repository name |

**`bash/repos_with_status.csv`** - Repositories to migrate

* You can place the repos_with_status.csv file generated during repo migration phaese
* File takes repos_with_status.csv as priority and performs migration of repos present in this file.

## 3️⃣ 🔐 Authentication Tokens

Create **2 PAT tokens** with the following scopes:

**GitHub PAT #1 - Migration :**
- ✅ `repo` (Full control of private repositories)
- ✅ `workflow` (Update GitHub Action workflows)
- ✅ `admin:org` (Full control of orgs and teams)
- ✅ `read:user` (Read user profile data)

**Azure DevOps PAT:**
- **Recommended**: `Full access` / Admin scope (simplest option)
- **Alternative**: Use minimum required scopes (see below)

<details>
<summary>📋 Minimum Required ADO PAT Scopes (click to expand)</summary>

- ✅ `Analytics` (Read)
- ✅ `Build` (Read)
- ✅ `Code` (Read, Full, Status)
- ✅ `GitHub Connections` (Read & manage)
- ✅ `Graph` (Read)
- ✅ `Identity` (Read)
- ✅ `Pipeline Resources` (Use)
- ✅ `User Profile` (Read)
- ✅ `Project and Team` (Read)
- ✅ `Release` (Read)
- ✅ `Security` (Manage)
- ✅ `Service Connections` (Read & query)
- ✅ `Work Items` (Read)

</details>

#### 4️⃣ 🔐 Variable Groups

Store your PAT tokens (from Prerequisite #3) in two Azure DevOps Variable Groups:

**Variable Group #1:** `core-entauto-github-migration-secrets` (Stages 1-6)

| Variable | Value | Used In |
|----------|-------|---------|
| `GH_PAT` | GitHub PAT #1 (migration scopes) | 
| `ADO_PAT` | Azure DevOps PAT |

## Step-by-Step Instructions

### 1️⃣ **Clone this pipeline repository**

   ```bash
   # Clone the pipeline-rewiring-only repository
   git clone <your-repo-url>
   cd pipeline-rewiring-only

### 2️⃣ **Prepare CSV configuration files**
   ```bash
   
   # Edit pipelines.csv - Optional for Demo Mode, required for production
   code bash/pipelines.csv
   ```

   **Example pipelines.csv:**
   ```csv
   org,teamproject,repo,pipeline,url,serviceConnection,github_org,github_repo
   v-biradarm,TestRepo2,fixpipeline1,\fixpipeline1,https://dev.azure.com/v-biradarm/TestRepo2/_build?definitionId=39,9WRONG9bc1d24-177c-4cdc-9457-45caa069c04d,ADO-migration-test,fixpipeline11
   v-biradarm,TestRepo2,fixpipeline2,\fixpipeline2,https://dev.azure.com/v-biradarm/TestRepo2/_build?definitionId=44,99bc1d24-177c-4cdc-9457-45caa069c04d,ADO-migration-test,fixpipeline21
   ```
### 3️⃣ **Monitor pipeline execution**
   | Stage | Key Actions |
   |-------|-------------|
   | **Stage 1: Prerequisite Validation** | View logs to verify CSV validation |
   | **Stage 5: Pipeline Rewiring** | Download `rewiring-logs`, verify GitHub connection | 

### 4️⃣ **Verify rewiring success**
- check source of pipeline pointed to github
