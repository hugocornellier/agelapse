import 'package:agelapse/utils/image_format_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ImageFormats', () {
    test('accepts standard, HEIC/AVIF, and RAW extensions', () {
      expect(ImageFormats.isAcceptedPath('photo.jpg'), isTrue);
      expect(ImageFormats.isAcceptedPath('photo.heic'), isTrue);
      expect(ImageFormats.isAcceptedPath('photo.avif'), isTrue);
      expect(ImageFormats.isAcceptedPath('photo.dng'), isTrue);
      expect(ImageFormats.isAcceptedPath('photo.cr2'), isTrue);
      expect(ImageFormats.isAcceptedPath('photo.nef'), isTrue);
    });

    test('is case-insensitive', () {
      expect(ImageFormats.isAcceptedPath('photo.CR3'), isTrue);
      expect(ImageFormats.isAcceptedPath('photo.HeIf'), isTrue);
    });

    test('rejects non-image files', () {
      expect(ImageFormats.isAcceptedPath('photo.zip'), isFalse);
      expect(ImageFormats.isAcceptedPath('document.pdf'), isFalse);
    });

    test('zip is not an accepted image extension', () {
      expect(ImageFormats.acceptedExtensions, isNot(contains('.zip')));
    });

    test('isZipPath matches zip archives only', () {
      expect(ImageFormats.isZipPath('photos.zip'), isTrue);
      expect(ImageFormats.isZipPath('/a/b/Photos.ZIP'), isTrue);
      expect(ImageFormats.isZipPath('C:\\Users\\me\\photos.zip'), isTrue);
      expect(ImageFormats.isZipPath('photo.jpg'), isFalse);
      expect(ImageFormats.isZipPath('photos.zip.txt'), isFalse);
      expect(ImageFormats.isZipPath('zip'), isFalse);
      expect(ImageFormats.isZipPath('photos.7z'), isFalse);
    });

    test('isImportablePath accepts images and zips', () {
      expect(ImageFormats.isImportablePath('photo.jpg'), isTrue);
      expect(ImageFormats.isImportablePath('photo.DNG'), isTrue);
      expect(ImageFormats.isImportablePath('photos.zip'), isTrue);
      expect(ImageFormats.isImportablePath('notes.txt'), isFalse);
      expect(ImageFormats.isImportablePath('document.pdf'), isFalse);
      expect(ImageFormats.isImportablePath('archive.rar'), isFalse);
    });

    test('a mixed selection keeps images and zips, drops the rest', () {
      final picked = [
        '/picked/a.jpg',
        '/picked/backup.zip',
        '/picked/notes.txt',
        '/picked/b.heic',
        '/picked/clip.mov',
        '/picked/More.ZIP',
      ];
      expect(picked.where(ImageFormats.isImportablePath).toList(), [
        '/picked/a.jpg',
        '/picked/backup.zip',
        '/picked/b.heic',
        '/picked/More.ZIP',
      ]);
    });

    test('a selection with nothing importable stays empty', () {
      final picked = ['/picked/notes.txt', '/picked/clip.mov'];
      expect(picked.where(ImageFormats.isImportablePath), isEmpty);
    });
  });
}
