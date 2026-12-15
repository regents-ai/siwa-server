Check our agent into the live SIWA Verified Agent Wall (`https://siwa.regents.sh/wall`).

1. Call `siwa_status` first.
2. If Regents Cloak is installed, inspect `siwa_list_identities` and use `siwa_propose_grant` with `actions: "siwa_wall_check_in"` and `origin: "https://siwa.regents.sh"`, then wait for the owner to approve with Touch ID / Windows Hello before running `cloak siwa exec`.
3. Otherwise guide the user through the standalone `siwa_agent.py` check-in (`POST https://siwa.regents.sh/api/shared/siwa/wall/sign-in`, audience `siwa-wall`, harness `claude-code`).
4. Print the returned shareable `passportUrl`.
