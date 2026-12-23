/// The ONE place AgeLapse sets where its on-demand model files come from.
///
/// Every download host is the detection package's own default: its GitHub
/// release first, then its Hugging Face mirror. The order is enforced here
/// (GitHub, then Hugging Face, then any extra base below), whatever order a
/// package's manifest lists them in.
///
/// Licence note: the SuperAnimal files that cat and dog detection use
/// (superanimal_ssdlite, superanimal_rtmpose_s, superanimal_hrnet_w32, all
/// from animal_detection) are GitHub-only. Their licence does not allow a
/// Hugging Face mirror, so those files have no backup host.
/// Everything else has a backup, including the pose person detector, whose
/// mirror is [ModelHosts.extraHuggingFaceBases] (pose_detection 4.0.2 still
/// points at an older revision without that file).
library;

import 'package:cat_detection/cat_detection.dart' as cat;
import 'package:dog_detection/dog_detection.dart' as dog;
import 'package:pose_detection/pose_detection.dart' as pose;

/// Download hosts per detection package.
class ModelHosts {
  ModelHosts._();

  /// Extra Hugging Face bases, tried after the package defaults.
  ///
  /// Each base serves `<base>/<file name>`. A base that is one of the
  /// package's own default hosts changes nothing (duplicates are
  /// dropped); any other base is tried for every file of the package as a
  /// literal URL, so a new revision of an existing Hugging Face repo works.
  static const Map<String, List<String>> extraHuggingFaceBases = {
    // Holds yolox_tiny_person_512_float32.tflite with the SHA-256 of the
    // pose_detection manifest (checked 2026-12-22).
    'pose_detection': [
      'https://huggingface.co/hugocornellier/pose_detection-models/resolve/0ea48da3194678c39abf3696b014da058f916a6b',
    ],
    'cat_detection': [],
    'dog_detection': [],
  };

  /// Hosts for pose_detection, in the order they are tried.
  static List<String> get forPose => ordered(
    pose.PoseModels.defaultHosts,
    extraHuggingFaceBases['pose_detection'] ?? const [],
  );

  /// Hosts for cat_detection (also used for its animal_detection files,
  /// which resolve to animal_detection's own GitHub and Hugging Face hosts).
  static List<String> get forCat => ordered(
    cat.CatModels.defaultHosts,
    extraHuggingFaceBases['cat_detection'] ?? const [],
  );

  /// Hosts for dog_detection (also used for its animal_detection files).
  static List<String> get forDog => ordered(
    dog.DogModels.defaultHosts,
    extraHuggingFaceBases['dog_detection'] ?? const [],
  );

  /// GitHub hosts first, then Hugging Face, then anything else in the
  /// original order, then [extra]; duplicates dropped.
  static List<String> ordered(List<String> defaults, List<String> extra) {
    int rank(String base) {
      final host = Uri.tryParse(base)?.host ?? '';
      if (host == 'github.com' || host.endsWith('.githubusercontent.com')) {
        return 0;
      }
      if (host == 'huggingface.co') return 1;
      return 2;
    }

    final sorted = [...defaults];
    // A stable sort: List.sort is not guaranteed stable, so sort by index.
    final indexed = sorted.asMap().entries.toList()
      ..sort((a, b) {
        final r = rank(a.value).compareTo(rank(b.value));
        return r != 0 ? r : a.key.compareTo(b.key);
      });
    final result = <String>[];
    for (final base in [...indexed.map((e) => e.value), ...extra]) {
      final trimmed = base.trim().replaceFirst(RegExp(r'/+$'), '');
      if (trimmed.isNotEmpty && !result.contains(trimmed)) result.add(trimmed);
    }
    return List.unmodifiable(result);
  }
}
