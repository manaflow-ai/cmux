#!/usr/bin/env bash
# cmux-next-dev-landing.yml dev-landing-compile. The shared step builds a missed acpmux at 16 codegen units (cmux#77081,
# imported by 83a43a7d6ffe).
exec bash scripts/ci/cmux-next-steps/build-in-tree-acpmux-for-the-app-bundle.sh
