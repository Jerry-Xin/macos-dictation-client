# HeyType development guidelines

- Add automated tests for every feature change. For each bug fix, include a regression test that reproduces the original failure.
- Run the full test suite with `./scripts/test.sh` after every code change. Fix any failures, then rerun the entire suite. Confirm that all tests pass before packaging or releasing the app.
- After a UI change, check the interface in the running Mac app. Report automated test results, checks performed on a real Mac, and any unverified behavior separately.
- Use fictional inputs and mocked network responses in offline tests. Never commit credentials or real user dictation to the repository.
