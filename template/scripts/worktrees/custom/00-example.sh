#!/usr/bin/env bash
#
# Example custom worktree hook. Delete or replace with your own logic.
#
# See ./README.md for the env vars provided to scripts and ordering rules.

echo "[custom-hook] hello from 00-example.sh"
echo "[custom-hook]   branch     = ${WORKTREE_BRANCH}"
echo "[custom-hook]   safe name  = ${WORKTREE_SAFE_NAME}"
echo "[custom-hook]   project    = ${WORKTREE_PROJECT}"
echo "[custom-hook]   URL        = http://${WORKTREE_URL}"
echo "[custom-hook]   worktree   = ${WORKTREE_PATH}"
