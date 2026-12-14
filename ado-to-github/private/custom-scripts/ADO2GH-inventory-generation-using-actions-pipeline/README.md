# Azure DevOps Inventory Report Generator

This GitHub Actions workflow uses the `gh ado2gh inventory-report` command to generate an Azure DevOps inventory report, capturing both **raw/unmodified** outputs and **transformed/enriched** CSV files into separate workflow artifacts.

## Features
- Generates Azure DevOps inventory using the `github/gh-ado2gh` CLI extension.
- Supports organization-wide and optional project-scoped inventory generation via runtime inputs.
- Preserves **raw** output CSVs directly from `ado2gh` as a dedicated artifact.
- Reliably transforms and enriches `repos.csv` and `pipelines.csv` using Python (`csv.DictReader`/`DictWriter`) to safely handle commas, special characters, and quotes.
- Publishes transformed CSV files as a separate artifact ready for downstream migration workflows.

---

## Prerequisites

### GitHub Secrets
Configure the following repository or organization secrets:

| Secret | Required | Description |
| :--- | :--- | :--- |
| `ADO_ORG` | **Yes** | Azure DevOps organization name |
| `ADO_PAT` | **Yes** | Azure DevOps Personal Access Token (stored as `AZURE_DEVOPS_EXT_PAT`) |
| `GH_PAT` | **Yes** | GitHub Personal Access Token for CLI authentication (used only to update output CSV Files) |
| `GH_ORG` | **Yes** | Target GitHub organization name (used only to update output CSV Files) |
| `SERVICE_CONNECTION_ID` | **Yes** | Azure DevOps GitHub Service Connection ID (used only to update output CSV Files) |

---

## Workflow Inputs

When triggering the workflow manually via `workflow_dispatch`:

| Input Name | Required | Default | Description |
| :--- | :--- | :--- | :--- |
| `ado_project` | No | *Empty* | Azure DevOps project name. Leave empty to inventory the entire organization. |

> **Note:** `GH_REPO_VISIBILITY` is hardcoded to `private` inside the workflow environment defaults.

---

## Workflow Execution & CLI Behavior

### Organization Inventory (Default)
If `ado_project` input is left empty, the command executes at the organization level:
```bash
gh ado2gh inventory-report --ado-org "$ADO_ORG"
```

### Project-Scoped Inventory
If `ado_project` input is specified at runtime:
```bash
gh ado2gh inventory-report --ado-org "$ADO_ORG" --ado-team-project "$ADO_PROJECT"
```

---

## CSV Transformations

The `ado2gh` extension natively generates four files: `orgs.csv`, `team-projects.csv`, `repos.csv`, and `pipelines.csv`.

### 1. `repos.csv` Transformation
- **Raw Header:** `org,teamproject,repo,...`
- **Transformed Header:** `org,teamproject,repo,github_org,github_repo,gh_repo_visibility`

#### Column Mapping
| Field | Value Source |
| :--- | :--- |
| `org` | Retained from raw output |
| `teamproject` | Retained from raw output |
| `repo` | Retained from raw output |
| `github_org` | Evaluated from `GH_ORG` secret |
| `github_repo` | Mapped to match `repo` |
| `gh_repo_visibility` | Evaluated from `GH_REPO_VISIBILITY` (`private`) |

---

### 2. `pipelines.csv` Transformation
- **Raw Header:** `org,teamproject,repo,pipeline,url,...`
- **Transformed Header:** `org,teamproject,repo,pipeline,url,serviceConnection,github_org,github_repo`

#### Column Mapping
| Field | Value Source |
| :--- | :--- |
| `org` | Retained from raw output |
| `teamproject` | Retained from raw output |
| `repo` | Retained from raw output |
| `pipeline` | Retained from raw output |
| `url` | Retained from raw output |
| `serviceConnection` | Evaluated from `SERVICE_CONNECTION_ID` secret |
| `github_org` | Evaluated from `GH_ORG` secret |
| `github_repo` | Mapped to match `repo` |

---

## Artifact Outputs

The workflow publishes **two separate artifact packages**:

```text
├── raw-inventory-artifacts/           # (1st Artifact - Unmodified Outputs)
│   ├── orgs.csv
│   ├── team-projects.csv
│   ├── repos.csv
│   └── pipelines.csv
│
└── transformed-inventory-artifacts/   # (2nd Artifact - Migration Ready)
    ├── orgs.csv
    ├── team-projects.csv
    ├── repos.csv                      # Enriched with target GH metadata
    └── pipelines.csv                  # Enriched with service connection & GH metadata
```

---

## Running the Workflow

1. Navigate to **Actions** → **Generate ADO Inventory**.
2. Click **Run workflow**.
3. *(Optional)* Provide an **ADO Team Project** name to target a specific project, or leave blank to inventory the whole org.
4. Click **Run workflow**.

### Steps Executed
1. Authenticate GitHub CLI via `GH_PAT`.
2. Install/update `github/gh-ado2gh` extension.
3. Run inventory report using dynamic argument arrays.
4. Upload untouched initial files to `raw-inventory-artifacts`.
5. Execute Python-based CSV transformations in-place for `repos.csv` and `pipelines.csv`.
6. Upload modified files to `transformed-inventory-artifacts`.
