import 'dart:io';
import 'dart:math';
import 'package:band_protocol/band_protocol.dart';
import 'package:test/test.dart';

// R10 gyro/accel decode, against a synthetic 1920-byte R10 record (HR 72).
void main() {
  final hex = File('test/r10_fixture.hex').readAsStringSync().trim();

  test('decodeR10Imu decodes an R10 record', () {
    final imu = decodeR10Imu(hex);
    expect(imu, isNotNull);
    final m = imu!;

    // header timestamp (device clock)
    expect(m.ts, 946684800);

    // 100 samples per axis
    for (final a in [m.accelX, m.accelY, m.accelZ, m.gyroX, m.gyroY, m.gyroZ]) {
      expect(a.length, 100);
    }

    // values pinned to the synthetic waveform
    expect(m.accelX[1], closeTo(0.0063, 1e-3));
    expect(m.gyroX[1], closeTo(0.3052, 1e-3));
    expect(m.gyroY[0], closeTo(2.9907, 1e-3));
    expect(m.gyroZ[1], closeTo(-0.2441, 1e-3));

    // physical sanity: accel sits at ~1 g (gravity); gyro within ±2000 dps and
    // motion-scale (not clipped, not constant) for a near-still wrist.
    double mag(List<double> x, List<double> y, List<double> z, int i) =>
        sqrt(x[i] * x[i] + y[i] * y[i] + z[i] * z[i]);
    final accelMags = [for (var i = 0; i < 100; i++) mag(m.accelX, m.accelY, m.accelZ, i)];
    final meanAccel = accelMags.reduce((a, b) => a + b) / 100;
    expect(meanAccel, closeTo(1.0, 0.2));

    final allGyro = [...m.gyroX, ...m.gyroY, ...m.gyroZ];
    expect(allGyro.every((v) => v.abs() <= 2000), isTrue);
    expect(allGyro.any((v) => v.abs() > 1.0), isTrue); // not flat/constant
  });

  test('decodeR10Imu rejects non-R10 input', () {
    expect(decodeR10Imu('2f1805f1'), isNull); // type-24 fragment
    expect(decodeR10Imu('2b0a'), isNull); // too short
  });
}
