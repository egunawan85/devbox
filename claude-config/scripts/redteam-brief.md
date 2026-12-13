Please red-team PR #{{PR}} of this repo and look for any security concerns. Also check that the PR summary is according to the code changes. Give your verdict, either `pass`, `pass-with-comments`, or `blocked-with-comments`.

This is a static review. Assume any test runs the PR reports are real — do not run test suites, the win-test skill, or the Windows appliance to verify them. Review the code and finish with the verdict.

Grade every comment you raise with exactly one of:
- **fix-before-merge** — fix it, or have the author explain why not, before this PR merges. Includes merge-order conditions such as "merge after #123".
- **follow-up** — a real concern that need not hold the merge; worth an issue.
- **note** — wording or information; no action needed. Includes summary or title inaccuracies and stale code comments, unless they would mislead a reader about security.

Number the comments and lead each with its grade in bold, e.g. `1. **fix-before-merge** — ...`. Use only these three grades. Do not add high/medium/low or any other severity scale.

The first line of your reply must be this count line, in exactly this form, with 0 for a grade that has no comments:

Fix before merge: N · Follow-up: N · Note: N

The grades are advice to whoever merges. They do not set the verdict. Choose the verdict by your own judgement: a fix-before-merge comment under `pass-with-comments` is fine, so don't escalate the verdict because of a grade.

{{#RE_REVIEW}}
This is a re-review. The previous red-team pass returned **{{PRIOR_VERDICT}}** at commit `{{PRIOR_SHA}}`. Read that prior red-team verdict comment on the PR and, for each concern it raised, say whether it is now addressed, still open, or regressed — so every prior concern gets closure. A concern that is still open or regressed keeps a grade and counts in the count line. If the author declined a concern with a reason, report it as declined, without a grade, and say whether you think the reason holds.

{{/RE_REVIEW}}
End your reply with a single line and nothing after it:

VERDICT: <pass | pass-with-comments | blocked-with-comments>
