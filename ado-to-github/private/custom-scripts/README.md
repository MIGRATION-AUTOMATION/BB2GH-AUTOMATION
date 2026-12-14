# 📁 Custom Scripts 

## 📝 Script Name
`post_migration_repos_team_mapping.sh`

## 📌 Description
This script is used **post‑migration** to **associate migrated repositories with existing GitHub teams**.

After repositories are migrated to GitHub, they are not automatically linked to teams. This script ensures that the required repositories are added to the appropriate **pre-existing teams**, enabling correct access control and collaboration.

## ⚙️ Prerequisites

Ensure the following env vars setup done

- GH_PAT
- TARGET_API_URL eg: https://api.github.com (for NON-DR) or https://api.SUBDOMAIN.com (for DR)
- repos.csv with the update column team_name
_____________________________________________________________________________________________________________________________________________________


