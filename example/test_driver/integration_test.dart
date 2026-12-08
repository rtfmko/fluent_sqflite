// The driver of `flutter drive` (profile runs of integration_test/benchmark_test.dart); the data the test reports
// is written to build/integration_response_data.json.
import 'package:integration_test/integration_test_driver.dart';

Future<void> main() => integrationDriver();
