#!/bin/bash
# Run inside a disposable, stock Ubuntu container. Installs real distro and Docker packages.
set -euo pipefail
cd "$(dirname "$0")/.."
. /etc/os-release
[[ $ID == ubuntu && -f /.dockerenv && $EUID == 0 && ! -d /run/systemd/system ]]
export DEBIAN_FRONTEND=noninteractive

bash ccc.sh --help > /tmp/ccc-help
grep -Fxq '  install_docker' /tmp/ccc-help
bash ccc.sh systeminfo > /tmp/ccc-info
grep -Fxq "VERSION_ID=\"$VERSION_ID\"" /tmp/ccc-info
if bash ccc.sh system_init </dev/null; then exit 1; fi
bash ccc.sh install_monitoring_tools --declare > /tmp/ccc-monitoring.sh
bash /tmp/ccc-monitoring.sh <<< y
htop --version
btop --version
ncdu --version

# CI uses the upstream repository. Regional runs can select the existing mirror prompt.
bash ccc.sh install_docker --declare > /tmp/ccc-docker.sh
printf 'y\n%s\nn\n' "${CCC_TEST_DOCKER_MIRROR:-n}" | bash /tmp/ccc-docker.sh
grep -Fq "/linux/ubuntu $VERSION_CODENAME stable" /etc/apt/sources.list.d/docker.list
dockerd --version
docker compose version
docker buildx version

apt-get install -y --no-install-recommends nginx python3 openssl
# An ordinary user also exercises the tests for non-writable upgrade directories.
su -s /bin/bash nobody -c 'python3 -B -m unittest discover -s tests -v'
