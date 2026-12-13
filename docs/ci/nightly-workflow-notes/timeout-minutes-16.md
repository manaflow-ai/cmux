# nightly.yml: timeout-minutes: ${{ 16 }}

At least its steps' own bounds (8 for the pick + 6 one-minute token and marker steps + 2 for the zero-network cmux-infra
overlay step): tests/test_nightly_sign_runner.py. It was 14 before the overlay step joined the job.
