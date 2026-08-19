#!/usr/bin/env bash
# apt-get install for CI, with the two things a hosted runner needs.
#
# The images run their own apt on boot (unattended-upgrades), and an
# apt-get that starts while that holds the dpkg lock waits for it in
# silence -- no message, no timeout, until the job's own limit. That is
# what this exists for: DPkg::Lock::Timeout turns the wait into a bounded
# one that reports, and the retry covers the ordinary case where the
# background job simply had not finished yet. Measured on ubuntu-24.04:
# 40 seconds on one runner, 15 minutes and counting on another, for the
# same package list.
#
# The two environment variables are the other half of the same problem: a
# package that wants to ask something (debconf) or to restart a service
# (needrestart) also waits forever with nobody to answer it.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

lock_timeout=300
attempts=3

for attempt in $(seq 1 "$attempts")
do
    if sudo -E apt-get -o "DPkg::Lock::Timeout=$lock_timeout" update && \
       sudo -E apt-get -o "DPkg::Lock::Timeout=$lock_timeout" \
           install -y --no-install-recommends "$@"
    then
        exit 0
    fi
    echo "apt-get failed (attempt $attempt of $attempts)" >&2
    sleep 30
done

echo "ci_apt_install.sh: apt-get did not succeed in $attempts attempts." >&2
exit 1
