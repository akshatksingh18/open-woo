import 'dart:io';

// Optional local regression evidence. Never fetch or publish a real recording.
File? privateCapture(String name) {
  final dir = Platform.environment['BAND_CAPTURE_DIR'];
  if (dir == null) return null;
  final file = File('$dir/$name');
  return file.existsSync() ? file : null;
}

final privateParityCapture = privateCapture('decode_parity_cases.json');
final privateCaptureSkip = privateParityCapture == null
    ? 'Private capture corpus absent; synthetic checks cannot replace hardware evidence'
    : null;
