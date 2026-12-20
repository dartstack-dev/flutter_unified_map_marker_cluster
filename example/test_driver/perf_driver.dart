import 'package:integration_test/integration_test_driver.dart';

/// Writes the cluster bench report (`reportData`) to `build/perf/cluster_perf_<platform>_<time>.json`, so runs on
/// several devices at once keep their own file.
Future<void> main() => integrationDriver(
  responseDataCallback: (data) async {
    if (data == null) return;
    final report = data['cluster_perf'];
    final platform = report is Map ? '${report['platform']}' : 'unknown';
    final time = DateTime.now().toIso8601String().replaceAll(RegExp('[^0-9]'), '').substring(0, 14);
    await writeResponseData(
      data,
      testOutputFilename: 'cluster_perf_${platform}_$time',
      destinationDirectory: 'build/perf',
    );
  },
);
