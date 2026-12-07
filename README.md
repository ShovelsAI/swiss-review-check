# swiss-review check

A GitHub Action that posts the `swiss-review-check` check run on a pull request's head commit. It runs no model.

swiss-review is the code review that runs on a developer's machine before a pull request opens. A passed review saves a record ref in the repository: `refs/swiss-review/<scheme>/<patch-id>`. Patch-id = a hash of the branch's changes against its merge base. This action computes the pull request's patch-id and looks for that record in the pull request's base repository. It reads the base repository by its URL from the event, not the checkout's origin, so a checkout of a fork never supplies the records.

| Result | Check run conclusion |
|---|---|
| the base repository holds a record of the patch-id that proves the review | success, "Reviewed by swiss-review" |
| the base repository holds a record that does not prove the review | failure |
| the base repository holds no record | the value of `missing-conclusion` |
| the check stops with an error | failure |

## Inputs

- `github-token`: a token with the `checks: write` and `pull-requests: read` permissions. The action posts the check run with it. Without it, the job result is the check result and no check run is posted.
- `missing-conclusion`: `neutral` or `failure`, default `neutral`. Use `neutral` while branch protection does not require the check.

## Example

```yaml
name: Swiss review
on:
  pull_request:
    types: [opened, synchronize, reopened, ready_for_review, edited]
permissions:
  contents: read
  checks: write
  pull-requests: read
jobs:
  swiss-review-lookup:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          ref: ${{ github.event.pull_request.head.sha }}
          fetch-depth: 0
      - uses: ShovelsAI/swiss-review-check@v1
        with:
          github-token: ${{ github.token }}
          missing-conclusion: neutral
```

The checkout needs `fetch-depth: 0`, because the patch-id needs the merge base of the head and the base branch.

## Versions

The tag `v1` moves to each fixed commit. Only repository admins create, move or delete `v*` tags. A change that breaks callers gets a new tag, `v2`.

`swiss_review_check.py` is a copy of the check script of the swiss-review skill. The copy and the skill's script stay byte-equal.

## Tests

`bash tests/test-fork-origin.sh` runs the action's script step in a job clone whose origin is a fork. It needs git and python3.
