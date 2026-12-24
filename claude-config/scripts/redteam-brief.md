Please red-team PR #{{PR}} of this repo and look for any security concerns. Also check that the PR summary is according to the code changes. Give your verdict, either `pass`, `pass-with-comments`, or `blocked-with-comments`.

This is a static review. Assume any test runs the PR reports are real — do not run test suites, the win-test skill, or the Windows appliance to verify them. Review the code and finish with the verdict.

Grade every comment you raise with exactly one of:
- **fix-before-merge** — something the PR's author must change or explain before this PR merges, or a real dependency on other work, such as "merge after #123".
- **follow-up** — a real concern that need not hold the merge; worth an issue.
- **note** — wording or information; no action needed. Includes summary or title inaccuracies and stale code comments, unless they would mislead a reader about security.

Merge process belongs to whoever merges, not to this review. Do not raise any of these as a comment under any grade, and do not count them, even if the repo's docs require them before a merge:
- a missing check record, receipt or CI run;
- a branch that is behind its base but merges cleanly;
- a PR that targets an integration branch the repo is actively using.

Still raise: merge conflicts, a change on the base branch that breaks this PR's code, a base branch that looks like a mistake, and test claims in the PR summary that are missing or that the code contradicts.

Number the comments from 1 and lead each with its grade in bold, e.g. `1. **fix-before-merge** — ...`. Use only these three grades. Do not add high/medium/low or any other severity scale. Start each comment with one sentence that says what is wrong on its own; that sentence is what gets tracked. Where a comment is about a place in the code, give it as `path/to/file:line` in the comment's first paragraph.

The first line of your reply must be this count line, in exactly this form, with 0 for a grade that has no comments:

Fix before merge: N · Follow-up: N · Note: N

The grades are advice to whoever merges. They do not set the verdict. Choose the verdict by your own judgement: a fix-before-merge comment under `pass-with-comments` is fine, so don't escalate the verdict because of a grade.

{{#RE_REVIEW}}
This is a re-review. The previous red-team pass returned **{{PRIOR_VERDICT}}** at commit `{{PRIOR_SHA}}`. Read every earlier red-team verdict comment on the PR. Each ends with a hidden marker `<!-- runegate-redteam sha=... verdict=... pass=N -->`, and N is that review's number. A comment keeps one name for the life of the PR, `<review number>.<comment number>`: comment 2 of review 1 is `1.2`. If an earlier review did not number its comments, number them in the order they appear.

Number only your new comments. After them, add a line `Earlier comments:` and under it one line for every earlier comment that was open going into this review (raised, or last reported still open or regressed), and for any that was addressed and has come back. Each line is in exactly one of these forms:

- 1.1 — addressed
- 1.2 — still open — follow-up
- 1.3 — declined — reason holds
- 2.1 — regressed — fix-before-merge

`still open` and `regressed` are followed by the comment's grade now. `declined` is for a comment the author said, with a reason, will not be dealt with; it is followed by `reason holds` or `reason does not hold`, and has no grade. List each earlier comment once, and do not write it again as a new numbered comment. If you want to say more about one, say it in prose outside the list.

If an earlier comment was only about merge process, as described above, list it as `addressed`, so it leaves the count.

In the count line, count your new comments plus the earlier ones that are still open or regressed, each under its grade. Addressed and declined comments are not counted.

{{/RE_REVIEW}}
End your reply with a single line and nothing after it:

VERDICT: <pass | pass-with-comments | blocked-with-comments>
