---
description: Bring in changes from git, and say what's new
argument-hint: [anything to look out for]
---
Bring this project up to date and say what was found. $ARGUMENTS

1. **This project, from git.** `git fetch`, then say what GitHub has that this copy doesn't (`git log --stat HEAD..@{u}`), and `git pull --ff-only`, whatever is uncommitted. Say what was uncommitted, so it can be told apart from what came in.
   - Anything that stops it - a change here to a file that is coming in, or the branch gone its own way from GitHub's - stop and ask rather than stash, merge or rebase.
   - **Other branches.** Flag any branch on GitHub with commits that this copy or `main` doesn't have (`git fetch --prune`, then `git log main..<branch>` for each of `git branch -r`): say which, and what is on it, so work done elsewhere isn't missed. It only says; bringing one in is asked for.
2. **Issues and pull requests.** `gh issue list` and `gh pr list`: say what's open that's new since the last commit here, briefly.
3. **Check it**: `lua5.4 tests/harness.lua`, if anything came in.
4. **Say what was found**: what came in from git, what's open on GitHub, and anything that needs a decision. Don't commit; `/commit` does that.
