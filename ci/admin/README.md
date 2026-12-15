# Repository administration

`apply-repo-settings.sh` applies `main-ruleset.json` to this repository's
default branch. It needs the `gh` CLI signed in as an admin of the repository,
and `jq`. Run it by hand from your machine; CI does not hold admin rights.

```sh
ci/admin/apply-repo-settings.sh --strict --dry-run   # show what would be sent
ci/admin/apply-repo-settings.sh --strict             # apply to this repository
```

The ruleset protects the default branch (`master`):

- no deletion and no force pushes;
- changes arrive through a pull request, with all review threads resolved
  (zero approvals needed while the team is one person);
- the single required status check is `CI result`, the aggregator job in
  `.github/workflows/docker-release.yml` that passes only when every job that
  should run for the event passed (including the Trivy scan), so adding or
  renaming jobs never means editing the ruleset;
- "require branches to be up to date" is on (`--strict`) for this fork;
- repository admins can bypass through a pull request (never by pushing).

Merge the PR that adds the `CI result` job first, because the check must exist
before it can be required. The file is the same as in the EmonOS repository.

There is no `merge_group` trigger yet: every non-PR event in the workflow
publishes images, so a merge queue needs a no-push scan path first.
