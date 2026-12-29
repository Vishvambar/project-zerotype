# Android photo capture reliability

The phone pilot previously called the external Android camera and relied only
on the direct image-picker return. It also decoded the entire original into a
Dart bitmap to generate a small preview. A physical Android test reported that
captured photos did not appear. The exact device-side cause was not isolated.

Changes:
- Request camera permission explicitly on Android; denied access, canceled
  capture and unreadable/unsupported files receive distinct guidance.
- Before opening the picker, persist the local draft ID, namespace and
  revision. On a recreated activity, use image_picker's retrieveLostData
  contract to restore the result to that exact draft. A newer saved revision
  cannot be overwritten or imported twice. Do not attach unassociated media.
- Identify JPEG, PNG and WebP by encoded bytes instead of assuming the camera's
  temporary filename is useful. Preserve the original file byte-for-byte;
  generate a bounded 400-pixel preview with Flutter's native image decoder.
  Unsupported formats and inputs over 20 MiB are rejected explicitly.
- The recovered photo opens in the capture screen for user review. No
  automatic upload, and no changes to AI quality thresholds or server API.

References: https://pub.dev/packages/image_picker and
https://api.flutter.dev/flutter/dart-ui/ImageDescriptor-class.html .
Tests simulate Android camera callbacks and activity loss, canceled
feedback, namespace/revision isolation, correct original file and preview.
The physical OnePlus camera must still be manually tested, including Android
developer option "Don't keep activities" on a non-sensitive test product.
