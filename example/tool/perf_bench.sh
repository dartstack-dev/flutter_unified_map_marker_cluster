#!/usr/bin/env bash
# Runs the cluster perf bench (integration_test/cluster_perf_test.dart) in profile mode on one device; the driver
# keeps its report as build/perf/cluster_perf_<platform>_<time>.json. Profile mode needs a real device on iOS (no simulator); the table is
# also printed in the log.
#
#   example/tool/perf_bench.sh <device> [extra flutter drive arguments]
set -eu
cd "$(dirname "$0")/.." || exit 1
device=${1:?usage: tool/perf_bench.sh <device> [flutter drive arguments]}
shift
mkdir -p build/perf
# --no-dds: the bench reads its own timeline through the VM service, which DDS would hold.
flutter drive --profile --no-dds --endless-trace-buffer \
  --driver test_driver/perf_driver.dart --target integration_test/cluster_perf_test.dart \
  -d "$device" "$@"
echo "reports: example/build/perf/"
